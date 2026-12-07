import CloudKit
import CoreData
import Foundation
import NotificationManagerApplication
import NotificationManagerDomain
import NotificationManagerPersistence
import Observation

@MainActor
@Observable
final class ReminderSyncCoordinator {
    enum State: Equatable {
        case off
        case identifying
        case confirm
        case restoring
        case enabled
    }

    private(set) var state: State
    private(set) var hasError = false
    private(set) var disablePersistenceFailed = false

    @ObservationIgnored private let local: SwiftDataReminderRepository
    @ObservationIgnored private let activation: ReminderSyncActivation
    @ObservationIgnored private let account: @MainActor () async throws -> String
    @ObservationIgnored private let readCloud:
        @MainActor (String) async throws -> ICloudReminderSnapshot
    @ObservationIgnored private let openMirror:
        @MainActor (ReminderSyncSession) async throws -> any ReminderSyncMirror
    @ObservationIgnored private let retryImport: @MainActor () async throws -> Void
    @ObservationIgnored private var session: ReminderSyncSession?
    @ObservationIgnored private var openingMirror: Task<any ReminderSyncMirror, Error>?
    @ObservationIgnored private var activeMirror: (any ReminderSyncMirror)?
    @ObservationIgnored private var confirmedAccount: String?
    @ObservationIgnored private var candidate: (ReminderSyncSession, any ReminderSyncMirror)?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var editInProgress = false
    @ObservationIgnored private var updatesDuringEdit: [CheckedContinuation<Void, Never>] = []

    @ObservationIgnored var didImport: @MainActor () async -> Void = {}

    init(
        local: SwiftDataReminderRepository,
        activation: ReminderSyncActivation,
        account: @escaping @MainActor () async throws -> String,
        readCloud: @escaping @MainActor (String) async throws -> ICloudReminderSnapshot,
        openMirror:
            @escaping @MainActor (ReminderSyncSession) async throws -> any ReminderSyncMirror,
        retryImport: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: .seconds(1))
        }
    ) throws {
        self.local = local
        self.activation = activation
        self.account = account
        self.readCloud = readCloud
        self.openMirror = openMirror
        self.retryImport = retryImport
        if let saved = try local.syncSession(), activation.matches(saved) { session = saved }
        state = session == nil ? .off : .enabled
    }

    static func production(local: SwiftDataReminderRepository, directory: URL) throws
        -> ReminderSyncCoordinator
    {
        let identifier = "iCloud.org.tknw.punctual"
        let reader = ICloudReminderSnapshotReader(container: CKContainer(identifier: identifier))
        return try ReminderSyncCoordinator(
            local: local,
            activation: ReminderSyncActivation(directory: directory),
            account: { try await reader.account() },
            readCloud: { try await reader.read(account: $0) },
            openMirror: { session in
                let mirrors = directory.appendingPathComponent("PunctualMirrors", isDirectory: true)
                let url = mirrors.appendingPathComponent(session.mirror.uuidString + ".store")
                return try await CoreDataReminderMirror.open(
                    url: url, containerIdentifier: identifier)
            }
        )
    }

    func requestEnable() async {
        guard state == .off else { return }
        hasError = false
        disablePersistenceFailed = false
        state = .identifying
        let attempt = generation
        do {
            let scope = try await account()
            guard isCurrent(attempt), state == .identifying else { return }
            confirmedAccount = scope
            state = .confirm
        } catch {
            failRestore(attempt: attempt)
        }
    }

    func decline() {
        guard state == .confirm else { return }
        confirmedAccount = nil
        state = .off
    }

    func resume() async {
        guard state == .confirm, let scope = confirmedAccount else { return }
        confirmedAccount = nil
        state = .restoring
        let attempt = generation
        do {
            try await verifyAccount(scope, attempt: attempt)
            let (newSession, mirror) = try await mirrorForResuming(account: scope, attempt: attempt)
            let cloud = try await readAfterSetup(account: scope, attempt: attempt)
            for retry in 0..<12 {
                try checkCurrent(attempt)
                let imported = try? await mirror.read(account: scope)
                try checkCurrent(attempt)
                if let imported, cloud.matches(imported) {
                    try await waitForEdits(attempt: attempt)
                    let current = try await mirror.read(account: scope)
                    try await verifyAccount(scope, attempt: attempt)
                    guard !editInProgress, cloud.matches(current)
                    else { throw ReminderSyncError.mirrorMismatch }
                    try activation.authorize(newSession)
                    try local.commitSyncSession(newSession, replacing: cloud.rows)
                    session = newSession
                    activeMirror = mirror
                    candidate = nil
                    state = .enabled
                    await didImport()
                    return
                }
                if retry < 11 { try await retryImport() }
            }
            throw ReminderSyncError.mirrorMismatch
        } catch ReminderSyncError.accountChanged {
            if isCurrent(attempt) { accountDidChange() }
        } catch {
            failRestore(attempt: attempt)
        }
    }

    func disable() {
        invalidate()
        // Revoke the independent launch authorization even if SQLite cannot save.
        do { try activation.revoke() } catch { disablePersistenceFailed = true }
        do { try local.commitSyncSession(nil) } catch { disablePersistenceFailed = true }
        if disablePersistenceFailed { hasError = true }
    }

    func accountDidChange() {
        let wasRestoring = state == .identifying || state == .confirm || state == .restoring
        let wasEnabled = session != nil
        disable()
        if wasRestoring || wasEnabled { hasError = true }
    }

    func requestRefresh() {
        guard session != nil else { return }
        refreshRequested = true
        guard refreshTask == nil, !editInProgress else { return }
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.refreshTask = nil
                if self.refreshRequested { self.requestRefresh() }
            }
            while self.refreshRequested, !self.editInProgress, !Task.isCancelled {
                self.refreshRequested = false
                await self.refresh()
            }
        }
    }

    func refresh() async {
        guard let session, !editInProgress else { return }
        let attempt = generation
        do {
            try await verifyAccount(session.account, attempt: attempt)
            guard !editInProgress, self.session == session else { return }
            let mirror = try await activeOrOpen(session, attempt: attempt)
            let old = try await localRows()
            guard !editInProgress, isCurrent(attempt) else { return }
            let imported = try await mirror.read(account: session.account)
            try checkCurrent(attempt)
            guard imported.rows != old else { return }
            let cloud = try await readCloud(session.account)
            try checkCurrent(attempt)
            let current = try await mirror.read(account: session.account)
            try await verifyAccount(session.account, attempt: attempt)
            guard !editInProgress, self.session == session, cloud.matches(current) else { return }
            try local.commitSyncSession(session, replacing: cloud.rows)
            await didImport()
        } catch ReminderSyncError.accountChanged {
            if isCurrent(attempt) { accountDidChange() }
        } catch {
            // Transient failures and incomplete imports keep the last local snapshot.
        }
    }

    func edit<Result: Sendable>(
        explicitlyDeletingTag: UUID? = nil,
        _ operation: @MainActor () async throws -> Result
    ) async throws -> Result {
        while editInProgress {
            await withCheckedContinuation { updatesDuringEdit.append($0) }
        }
        editInProgress = true
        generation &+= 1
        let attempt = generation
        if state == .identifying || state == .confirm || state == .restoring {
            // An edit during restore cannot be silently overwritten after the confirmation.
            failRestore(attempt: attempt)
        }
        defer {
            editInProgress = false
            let waiters = updatesDuringEdit
            updatesDuringEdit.removeAll()
            for waiter in waiters { waiter.resume() }
            requestRefresh()
        }

        guard let session else { return try await operation() }
        // A crash between these two databases must retain the local edit and leave sync off.
        try local.commitSyncSession(nil)
        let old = try? await localRows()
        let outcome: Result
        do {
            outcome = try await operation()
        } catch {
            if isCurrent(attempt) {
                do { try local.commitSyncSession(session) } catch {
                    invalidate()
                    hasError = true
                }
            }
            throw error
        }
        guard isCurrent(attempt) else { return outcome }

        do {
            guard let old else { throw ReminderSyncError.incomplete }
            let new = try await localRows()
            try await verifyAccount(session.account, attempt: attempt)
            let mirror = try await activeOrOpen(session, attempt: attempt)
            try await verifyAccount(session.account, attempt: attempt)
            try await mirror.apply(from: old, to: new, explicitlyDeletingTag: explicitlyDeletingTag)
            try await verifyAccount(session.account, attempt: attempt)
            try local.commitSyncSession(session)
        } catch {
            if isCurrent(attempt) {
                disable()
                hasError = true
            }
        }
        return outcome
    }

    private func waitForEdits(attempt: UInt64) async throws {
        while editInProgress {
            await withCheckedContinuation { updatesDuringEdit.append($0) }
        }
        try checkCurrent(attempt)
    }

    private func readAfterSetup(account scope: String, attempt: UInt64) async throws
        -> ICloudReminderSnapshot
    {
        for retry in 0..<12 {
            try checkCurrent(attempt)
            do {
                let snapshot = try await readCloud(scope)
                try await verifyAccount(scope, attempt: attempt)
                return snapshot
            } catch let error as CKError where error.code == .zoneNotFound && retry < 11 {
                // The automatic mirror may still be setting up the zone.
                // A missing zone is never evidence that the server is empty.
                try await retryImport()
            }
        }
        throw ReminderSyncError.incomplete
    }

    private func localRows() async throws -> CompleteReminderSnapshot {
        let snapshot = try await local.fetchCompleteSnapshot()
        return try validatedSyncSnapshot(reminders: snapshot.reminders, tags: snapshot.tags)
    }

    private func activeOrOpen(_ session: ReminderSyncSession, attempt: UInt64) async throws
        -> any ReminderSyncMirror
    {
        try checkCurrent(attempt)
        if let activeMirror { return activeMirror }

        let task: Task<any ReminderSyncMirror, Error>
        if let openingMirror {
            task = openingMirror
        } else {
            task = Task {
                defer { if self.session == session { self.openingMirror = nil } }
                let opened = try await self.openMirror(session)
                guard self.session == session, !Task.isCancelled else {
                    await opened.close()
                    throw CancellationError()
                }
                self.activeMirror = opened
                return opened
            }
            openingMirror = task
        }
        let opened = try await task.value
        try checkCurrent(attempt)
        return opened
    }

    private func mirrorForResuming(account: String, attempt: UInt64) async throws
        -> (ReminderSyncSession, any ReminderSyncMirror)
    {
        if let candidate, candidate.0.account == account { return candidate }
        let session = ReminderSyncSession(account: account)
        let mirror = try await openMirror(session)
        guard isCurrent(attempt) else {
            await mirror.close()
            throw CancellationError()
        }
        let previous = candidate?.1
        candidate = (session, mirror)
        closeMirrors(active: nil, candidate: previous)
        return (session, mirror)
    }

    private func verifyAccount(_ expected: String, attempt: UInt64) async throws {
        try checkCurrent(attempt)
        guard try await account() == expected else { throw ReminderSyncError.accountChanged }
        try checkCurrent(attempt)
    }

    private func isCurrent(_ attempt: UInt64) -> Bool {
        attempt == generation && !Task.isCancelled
    }

    private func checkCurrent(_ attempt: UInt64) throws {
        guard isCurrent(attempt) else { throw CancellationError() }
    }

    private func failRestore(attempt: UInt64) {
        guard attempt == generation else { return }
        confirmedAccount = nil
        state = .off
        hasError = true
    }

    private func invalidate() {
        generation &+= 1
        refreshTask?.cancel()
        refreshRequested = false
        openingMirror?.cancel()
        openingMirror = nil
        let active = activeMirror
        let pending = candidate?.1
        activeMirror = nil
        session = nil
        confirmedAccount = nil
        candidate = nil
        state = .off
        hasError = false
        disablePersistenceFailed = false
        closeMirrors(active: active, candidate: pending)
    }

    private func closeMirrors(
        active: (any ReminderSyncMirror)?, candidate: (any ReminderSyncMirror)?
    ) {
        active?.invalidate()
        candidate?.invalidate()
        Task {
            await active?.close()
            await candidate?.close()
        }
    }
}

struct ReminderSyncActivation {
    private let file: URL

    init(directory: URL) {
        file = directory.appendingPathComponent("PunctualSyncAuthorization")
    }

    func matches(_ session: ReminderSyncSession) -> Bool {
        (try? Data(contentsOf: file)) == contents(for: session)
    }

    func authorize(_ session: ReminderSyncSession) throws {
        try contents(for: session).write(to: file, options: .atomic)
    }

    func revoke() throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as CocoaError {
            guard [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) else { throw error }
        }
    }

    private func contents(for session: ReminderSyncSession) -> Data {
        Data(session.mirror.uuidString.utf8)
    }
}

@MainActor
struct DeviceReminderRepository: ReminderRepository {
    let local: SwiftDataReminderRepository
    let sync: ReminderSyncCoordinator

    func fetchCompleteSnapshot() async throws -> CompleteReminderSnapshot {
        try await local.fetchCompleteSnapshot()
    }

    func reminder(id: UUID) async throws -> ReminderSnapshot? {
        try await local.reminder(id: id)
    }

    func save(_ mutation: EncodedReminderMutation) async throws -> ReminderSnapshot {
        try await sync.edit { try await local.save(mutation) }
    }

    func delete(id: UUID) async throws {
        try await sync.edit { try await local.delete(id: id) }
    }

    func saveTag(_ mutation: EncodedTagMutation) async throws -> TagSnapshot {
        try await sync.edit { try await local.saveTag(mutation) }
    }

    func deleteTag(id: UUID) async throws {
        try await sync.edit(explicitlyDeletingTag: id) { try await local.deleteTag(id: id) }
    }

    func removeTagAssociation(
        tagID: UUID,
        from reminderID: UUID?
    ) async throws -> TagAssociationRemovalOutcome {
        try await sync.edit { try await local.removeTagAssociation(tagID: tagID, from: reminderID) }
    }
}
