import Foundation
import NotificationManagerApplication
import NotificationManagerDomain

/// The account-independent archive is authoritative for notifications and widgets.
public actor RetainedReminderRepository: ReminderRepository,
    DisplayCustomizationRepository
{
    let url: URL
    var archive: CurrentArchive
    var currentAccount: String?
    private var proposedAccount: String?
    var phase: RetainedSyncPhase = .checking
    var hasFreshCloud = false
    private(set) var localChangeStamp = UUID()
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    public static func open(
        url: URL, legacy: RetainedLegacySnapshot? = nil, previousURL: URL? = nil
    ) throws -> RetainedReminderRepository {
        try RetainedRepositoryRegistry.shared.open(
            url: url, legacy: legacy, previousURL: previousURL)
    }

    public init(
        url: URL, legacy: RetainedLegacySnapshot? = nil, previousURL: URL? = nil
    ) throws {
        self.url = url
        let files = FileManager.default
        let decoder = JSONDecoder()
        if files.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            let version = try decoder.decode(ArchiveVersion.self, from: data).schemaVersion
            guard version == 2 else { throw RetainedStoreError.unsupportedArchive(version) }
            archive = try decoder.decode(CurrentArchive.self, from: data)
        } else {
            var previous: RetainedArchive?
            if let previousURL, files.fileExists(atPath: previousURL.path) {
                let data = try Data(contentsOf: previousURL)
                let version = try decoder.decode(ArchiveVersion.self, from: data).schemaVersion
                guard version == 1 else { throw RetainedStoreError.unsupportedArchive(version) }
                previous = try decoder.decode(RetainedArchive.self, from: data)
            }
            archive = try CurrentArchive.migrate(previous, sqlite: legacy)
            try Self.write(archive, to: url)
        }
        if archive.syncPreference == .off { phase = .off }
    }

    private struct ArchiveVersion: Decodable { let schemaVersion: Int }

    public func fetchCompleteSnapshot() throws -> CompleteReminderSnapshot {
        CompleteReminderSnapshot(
            reminders: archive.values.values.compactMap { $0.value.reminder?.snapshot() }.sorted {
                $0.createdAt == $1.createdAt
                    ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
            },
            tags: archive.values.values.compactMap { $0.value.tag?.snapshot() }.sorted {
                $0.createdAt == $1.createdAt
                    ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
            }
        )
    }

    public func reminder(id: UUID) throws -> ReminderSnapshot? {
        value(id: id)?.snapshot()
    }

    public func save(_ mutation: EncodedReminderMutation) throws -> ReminderSnapshot {
        let existing = value(id: mutation.id)
        let data: Data
        switch mutation.command {
        case .create(let proposed):
            guard existing == nil else { throw PersistenceError.duplicateReminderID(mutation.id) }
            data = proposed
        case .updateMetadataPreservingCurrentSchedule:
            guard let existing else { throw PersistenceError.reminderNotFound(mutation.id) }
            data = existing.scheduleData
        case .replaceSchedule(let proposed):
            guard let existing else { throw PersistenceError.reminderNotFound(mutation.id) }
            switch SchedulePayloadCodec().decode(existing.scheduleData) {
            case .unsupportedFuture:
                throw PersistenceError.scheduleReplacementNotAllowed(
                    mutation.id, currentState: .unsupportedFuture)
            case .corrupt:
                throw PersistenceError.scheduleReplacementNotAllowed(
                    mutation.id, currentState: .corrupt)
            case .valid, .domainInvalid: break
            }
            data = proposed
        }
        let draft = ReminderDraft(
            id: mutation.id, title: mutation.title, notes: mutation.notes,
            urlString: mutation.urlString,
            enabled: mutation.enabled, originalScheduleData: data, tagIDs: mutation.tagIDs,
            createdAt: mutation.createdAt, updatedAt: mutation.updatedAt
        )
        let validated: ValidatedReminderAggregate
        do {
            validated = try ReminderAggregateValidator().validate(draft)
        } catch let issue as ReminderValidationIssue {
            throw PersistenceError.invalidReminder(issue)
        }
        switch mutation.command {
        case .create, .replaceSchedule:
            guard case .valid = SchedulePayloadCodec().decode(data) else {
                throw PersistenceError.invalidReminder(.invalidSchedule)
            }
        case .updateMetadataPreservingCurrentSchedule: break
        }
        for tagID in validated.tagIDs {
            guard archive.values["tag/\(tagID.uuidString)"]?.value.tag != nil else {
                throw PersistenceError.tagNotFound(tagID)
            }
        }
        let snapshot = ReminderSnapshot(
            id: validated.id, title: validated.title, notes: validated.notes,
            urlString: validated.urlString,
            enabled: validated.enabled, schedule: SchedulePayloadCodec().decode(data),
            tagIDs: validated.tagIDs,
            createdAt: validated.createdAt, updatedAt: validated.updatedAt,
            displayCustomizationData: existing?.displayCustomizationData
        )
        try append(
            entityKey: reminderKey(mutation.id),
            value: .reminder(RetainedReminderValue(snapshot)))
        return snapshot
    }

    public func delete(id: UUID) throws {
        guard value(id: id) != nil else { throw PersistenceError.reminderNotFound(id) }
        try append(entityKey: reminderKey(id), value: .deleted)
    }

    public func saveTag(_ mutation: EncodedTagMutation) throws -> TagSnapshot {
        let key = "tag/\(mutation.id.uuidString)"
        let exists = archive.values[key]?.value.tag != nil
        switch mutation.command {
        case .create: if exists { throw TagRepositoryError.duplicateID(mutation.id) }
        case .update: if !exists { throw TagRepositoryError.notFound(mutation.id) }
        }
        let normalized: String
        do {
            normalized = try TagNameNormalizerV1().normalize(mutation.name)
        } catch let issue as TagValidationIssue {
            throw TagRepositoryError.invalid(issue)
        }
        guard normalized == mutation.normalizedName else {
            throw TagRepositoryError.invalid(.normalizedNameMismatch)
        }
        guard mutation.normalizationVersion == TagLimits.normalizationVersion else {
            throw TagRepositoryError.invalid(.unsupportedNormalizationVersion)
        }
        guard Self.integral(mutation.createdAt) else {
            throw TagRepositoryError.invalid(.invalidCreatedAt)
        }
        guard Self.integral(mutation.updatedAt) else {
            throw TagRepositoryError.invalid(.invalidUpdatedAt)
        }
        let tags = try fetchCompleteSnapshot().tags
        let displayName = TagNameNormalizerV1.trimmedDisplayName(mutation.name)
        guard
            !tags.contains(where: {
                $0.id != mutation.id
                    && TagNameNormalizerV1.trimmedDisplayName($0.name) == displayName
            })
        else { throw TagRepositoryError.duplicateName(displayName) }
        let snapshot = TagSnapshot(
            id: mutation.id, name: mutation.name, normalizedName: normalized,
            normalizationVersion: mutation.normalizationVersion, createdAt: mutation.createdAt,
            updatedAt: mutation.updatedAt
        )
        try append(entityKey: key, value: .tag(RetainedTagValue(snapshot)))
        return snapshot
    }

    public func deleteTag(id: UUID) throws {
        guard archive.values["tag/\(id.uuidString)"]?.value.tag != nil else {
            throw TagRepositoryError.notFound(id)
        }
        var next = archive
        for snapshot in try fetchCompleteSnapshot().reminders where snapshot.tagIDs.contains(id) {
            var reminder = RetainedReminderValue(snapshot)
            reminder.tagIDs.removeAll { $0 == id }
            put(
                to: &next, entityKey: reminderKey(snapshot.id),
                value: .reminder(reminder))
        }
        put(to: &next, entityKey: "tag/\(id.uuidString)", value: .deleted)
        try commit(next)
    }

    public func removeTagAssociation(tagID: UUID, from reminderID: UUID?) throws
        -> TagAssociationRemovalOutcome
    {
        guard archive.values["tag/\(tagID.uuidString)"]?.value.tag != nil else {
            throw TagRepositoryError.notFound(tagID)
        }
        var next = archive
        if let reminderID {
            guard var reminder = value(id: reminderID) else {
                throw PersistenceError.reminderNotFound(reminderID)
            }
            reminder.tagIDs.removeAll { $0 == tagID }
            put(
                to: &next, entityKey: reminderKey(reminderID),
                value: .reminder(reminder))
        }
        let hasReference = try fetchCompleteSnapshot().reminders.contains {
            $0.id != reminderID && $0.tagIDs.contains(tagID)
        }
        if !hasReference {
            put(to: &next, entityKey: "tag/\(tagID.uuidString)", value: .deleted)
        }
        try commit(next)
        return hasReference ? .tagRetained : .tagDeleted
    }

    public func globalDisplayCustomizationData() -> Data? {
        archive.values["customization/global"]?.value.customization
    }

    public func saveGlobalDisplayCustomizationData(_ data: Data?) throws {
        try append(
            entityKey: "customization/global",
            value: data.map(CurrentValue.customization) ?? .deleted)
    }

    public func saveDisplayCustomizationData(_ data: Data?, reminderID: UUID) throws
        -> ReminderSnapshot
    {
        guard var reminder = value(id: reminderID) else {
            throw PersistenceError.reminderNotFound(reminderID)
        }
        reminder.displayCustomizationData = data
        try append(entityKey: reminderKey(reminderID), value: .reminder(reminder))
        return reminder.snapshot()
    }

    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(())
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    public func status() -> RetainedSyncStatus {
        RetainedSyncStatus(
            isEnabled: archive.syncPreference != .off, phase: phase,
            pendingCount: comparisons().count
                + (currentAccount.flatMap { archive.accounts[$0] }?.intents.count ?? 0)
        )
    }

    public func setSyncEnabled(_ enabled: Bool) throws {
        var next = archive
        next.syncPreference = enabled ? .enabled : .off
        for account in next.accounts.keys {
            next.accounts[account]?.reviewAll = true
            if enabled { next.accounts[account]?.skipped.removeAll() }
        }
        try commit(next)
        currentAccount = nil
        proposedAccount = nil
        hasFreshCloud = false
        phase = enabled ? .checking : .off
        notify()
    }

    /// An unavailable identity never grants account consent.
    @discardableResult
    public func checkAccount(_ identity: String?) throws -> Bool {
        let previous = currentAccount
        currentAccount = nil
        proposedAccount = nil
        if previous != identity { hasFreshCloud = false }
        guard archive.syncPreference != .off else {
            phase = .off
            notify()
            return false
        }
        guard let identity else {
            phase = .unavailable
            notify()
            return false
        }
        if archive.acceptedAccount == identity {
            currentAccount = identity
            phase = .syncing
            notify()
            return true
        }
        // Empty installations have nothing to move. Every retained value without proven
        // account origin requires consent, including a migration from the old mirror.
        if archive.values.isEmpty && archive.acceptedAccount == nil {
            var next = archive
            next.acceptedAccount = identity
            try commit(next)
            currentAccount = identity
            phase = .syncing
            notify()
            return true
        }
        proposedAccount = identity
        phase = .confirmationRequired
        notify()
        return false
    }

    public func confirmAccount(_ accepted: Bool) throws {
        guard let identity = proposedAccount, phase == .confirmationRequired else {
            throw RetainedStoreError.confirmationRequired
        }
        var next = archive
        if accepted {
            next.acceptedAccount = identity
            next.accounts[identity, default: CurrentAccountState()].reviewAll = true
        } else {
            next.syncPreference = .off
        }
        try commit(next)
        currentAccount = accepted ? identity : nil
        proposedAccount = nil
        phase = accepted ? .syncing : .off
        notify()
    }

    public func account() -> String? { currentAccount }

    private func reminderKey(_ id: UUID) -> String { "reminder/\(id.uuidString)" }

    private func value(id: UUID) -> RetainedReminderValue? {
        archive.values[reminderKey(id)]?.value.reminder
    }

    private func append(entityKey: String, value: CurrentValue) throws {
        var next = archive
        put(to: &next, entityKey: entityKey, value: value)
        try commit(next)
    }

    func put(to next: inout CurrentArchive, entityKey: String, value: CurrentValue) {
        next.values[entityKey] = LocalCurrent(value: value)
    }

    func commit(_ next: CurrentArchive) throws {
        guard next != archive else { return }
        try Self.write(next, to: url)
        if next.values != archive.values { localChangeStamp = UUID() }
        archive = next
        notify()
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".punctual-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try RetainedCoding.encode(value).write(to: temporary, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        // Rename is the commit point. All fallible preparation precedes replacement.
        if rename(temporary.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func integral(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite
            && date.timeIntervalSince1970.rounded(.towardZero) == date.timeIntervalSince1970
    }

    func notify() { for observer in observers.values { observer.yield(()) } }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
}

private final class RetainedRepositoryRegistry: @unchecked Sendable {
    static let shared = RetainedRepositoryRegistry()
    private let lock = NSLock()
    private var repositories: [URL: RetainedReminderRepository] = [:]

    func open(url: URL, legacy: RetainedLegacySnapshot?, previousURL: URL?) throws
        -> RetainedReminderRepository
    {
        try lock.withLock {
            let key = url.standardizedFileURL.resolvingSymlinksInPath()
            if let repository = repositories[key] { return repository }
            let repository = try RetainedReminderRepository(
                url: key, legacy: legacy, previousURL: previousURL)
            repositories[key] = repository
            return repository
        }
    }
}
