import Foundation
import NotificationManagerApplication
import NotificationManagerDomain
import NotificationManagerPersistence
import Testing

@testable import NotificationManager

@MainActor
struct ReminderSyncCoordinatorTests {
    @Test func declineAndOffEditsKeepTheIndependentStore() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        await fixture.sync.requestEnable()
        #expect(fixture.sync.state == .confirm)
        fixture.sync.decline()

        #expect(fixture.sync.state == .off)
        #expect(fixture.cloud.opened.isEmpty)
        #expect(fixture.cloud.reads == 0)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.map(\.name) == ["Local"])
    }

    @Test func aCompleteMatchedEmptyCloudEnablesSyncAndDiscardsOnlyLocalEdits() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        await fixture.sync.requestEnable()
        #expect(fixture.sync.state != .enabled)
        await fixture.sync.resume()

        #expect(fixture.sync.state == .enabled)
        let session = try #require(try fixture.local.syncSession())
        #expect(session == fixture.cloud.opened.first)
        #expect(try fixture.reopen().syncSession() == session)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.isEmpty)
        #expect(fixture.cloud.mirror.writes == 0)

        _ = try await fixture.repository.saveTag(tagMutation())
        #expect(fixture.cloud.mirror.writes == 1)
        fixture.sync.disable()
        _ = try await fixture.repository.saveTag(tagMutation(name: "Local after off"))
        #expect(fixture.cloud.mirror.writes == 1)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.count == 2)
    }

    @Test func resumedCloudRowsReplaceLocalRowsOnlyOnce() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        let cloud = taggedCloud()
        fixture.cloud.snapshot = cloud
        fixture.cloud.mirror.snapshot = cloud

        await fixture.sync.requestEnable()
        await fixture.sync.resume()

        #expect(fixture.sync.state == .enabled)
        #expect(try await fixture.reopen().fetchCompleteSnapshot() == cloud.rows)
        #expect(fixture.cloud.mirror.writes == 0)
    }

    @Test func emptyMirrorAndCloudReadFailureDoNotReplaceLocalData() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        fixture.cloud.error = .incomplete
        await fixture.sync.requestEnable()
        await fixture.sync.resume()

        #expect(fixture.sync.state == .off)
        #expect(fixture.sync.hasError)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.count == 1)
    }

    @Test func equalPayloadWithoutTheSameCloudRecordIDCannotEnableSync() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        let cloud = taggedCloud()
        let id = try #require(cloud.rows.tags.first?.id)
        fixture.cloud.snapshot = cloud
        fixture.cloud.mirror.snapshot = ICloudReminderSnapshot(
            rows: cloud.rows, records: ["old": .tag(id)])

        await fixture.sync.requestEnable()
        await fixture.sync.resume()

        #expect(fixture.sync.state == .off)
        #expect(fixture.sync.hasError)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.map(\.name) == ["Local"])
    }

    @Test func accountChangeDuringReadCannotApplyEvenALateSuccessfulResult() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        await fixture.sync.requestEnable()
        fixture.cloud.onRead = { [weak sync = fixture.sync] in sync?.accountDidChange() }
        await fixture.sync.resume()

        #expect(fixture.sync.state == .off)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.count == 1)

        fixture.cloud.onRead = {}
        fixture.cloud.account = "another-account"
        await fixture.sync.requestEnable()
        await fixture.sync.resume()

        #expect(fixture.sync.state == .enabled)
        #expect(fixture.cloud.opened.map(\.account) == ["account", "another-account"])
        #expect(Set(fixture.cloud.opened.map(\.mirror)).count == 2)
        #expect(fixture.cloud.mirror.writes == 0)
    }

    @Test func networkFailureDuringEnabledEditKeepsLocalEditAndDisarmsCrossAccountWrites()
        async throws
    {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        await fixture.sync.requestEnable()
        await fixture.sync.resume()
        #expect(fixture.sync.state == .enabled)

        fixture.cloud.accountError = .unavailable
        _ = try await fixture.repository.saveTag(tagMutation())

        #expect(fixture.sync.state == .off)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.count == 1)
        #expect(fixture.cloud.mirror.writes == 0)
    }

    @Test func transientRefreshFailureAndVerifiedCloudDeletionAreDifferent() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        let cloud = taggedCloud()
        fixture.cloud.snapshot = cloud
        fixture.cloud.mirror.snapshot = cloud
        await fixture.sync.requestEnable()
        await fixture.sync.resume()

        let empty = ICloudReminderSnapshot(
            rows: CompleteReminderSnapshot(reminders: [], tags: []), records: [:]
        )
        fixture.cloud.mirror.snapshot = empty
        fixture.cloud.error = .unavailable
        await fixture.sync.refresh()
        #expect(fixture.sync.state == .enabled)
        #expect(try await fixture.local.fetchCompleteSnapshot() == cloud.rows)

        fixture.cloud.error = nil
        fixture.cloud.snapshot = empty
        await fixture.sync.refresh()
        #expect(fixture.sync.state == .enabled)
        #expect(try await fixture.local.fetchCompleteSnapshot() == empty.rows)

        fixture.sync.accountDidChange()
        #expect(fixture.sync.state == .off)
        await fixture.cloud.mirror.waitForClose()
        #expect(fixture.cloud.mirror.closed)
        #expect(try fixture.reopen().syncSession() == nil)
    }

    @Test func restoreSaveFailureKeepsRowsAndLeavesSyncOff() async throws {
        let fixture = try SyncFixture(failSyncSave: true)
        defer { fixture.remove() }
        _ = try await fixture.reopen().saveTag(tagMutation())
        await fixture.sync.requestEnable()
        await fixture.sync.resume()
        #expect(fixture.sync.state == .off)
        #expect(fixture.sync.hasError)
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.map(\.name) == ["Local"])
    }

    @Test(arguments: [false, true])
    func failedDisableCannotRestoreTheOldSessionAfterRestart(accountChange: Bool) async throws {
        let fixture = try SyncFixture(failSyncSave: true)
        defer { fixture.remove() }
        let local = try fixture.reopen()
        _ = try await local.saveTag(tagMutation())
        let saved = ReminderSyncSession(account: "account")
        try local.commitSyncSession(saved)
        try ReminderSyncActivation(directory: fixture.directory).authorize(saved)
        let running = try fixture.makeCoordinator(local: fixture.local)
        #expect(running.state == .enabled)

        if accountChange { running.accountDidChange() } else { running.disable() }

        #expect(running.state == .off)
        #expect(running.disablePersistenceFailed)
        #expect(try local.syncSession() == saved)
        let restarted = try fixture.makeCoordinator(local: fixture.reopen())
        await restarted.refresh()
        #expect(restarted.state == .off)
        #expect(fixture.cloud.opened.isEmpty)
        #expect(fixture.cloud.reads == 0)
        #expect(try await local.fetchCompleteSnapshot().tags.map(\.name) == ["Local"])
    }

    enum Invalidation: CaseIterable {
        case disable
        case accountChange
        case edit
    }

    @Test(arguments: [false, true], Invalidation.allCases)
    func lateMirrorResultsCannotReplaceDeviceData(
        refreshing: Bool, invalidation: Invalidation
    ) async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        let initial = taggedCloud()
        fixture.cloud.snapshot = initial
        fixture.cloud.mirror.snapshot = initial
        if refreshing {
            await fixture.sync.requestEnable()
            await fixture.sync.resume()
        } else {
            _ = try await fixture.repository.saveTag(tagMutation(name: "Cloud"))
            await fixture.sync.requestEnable()
        }

        let cloud = ICloudReminderSnapshot(
            rows: CompleteReminderSnapshot(reminders: [], tags: []), records: [:])
        fixture.cloud.snapshot = cloud
        fixture.cloud.mirror.snapshot = cloud
        let gate = MirrorReadGate()
        // Stop at the final parity check, after the first comparison has succeeded.
        fixture.cloud.mirror.beforeRead = {
            await gate.pauseSecondRead()
        }
        let task = Task {
            if refreshing { await fixture.sync.refresh() } else { await fixture.sync.resume() }
        }
        await gate.waitUntilPaused()
        #expect(fixture.sync.state == (refreshing ? .enabled : .restoring))
        var imports = 0
        fixture.sync.didImport = { imports += 1 }
        switch invalidation {
        case .disable: fixture.sync.disable()
        case .accountChange: fixture.sync.accountDidChange()
        case .edit: _ = try await fixture.repository.saveTag(tagMutation(name: "Edited meanwhile"))
        }
        gate.release()
        await task.value
        let expectedNames = invalidation == .edit ? ["Cloud", "Edited meanwhile"] : ["Cloud"]
        let localNames = try await fixture.local.fetchCompleteSnapshot().tags.map(\.name).sorted()
        #expect(localNames == expectedNames)
        #expect(imports == 0)
        if invalidation != .edit || !refreshing {
            #expect(fixture.sync.state == .off)
        }
    }

    @Test func sameNormalizedNameTagsSurviveResumeAndEdits() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        let date = Date(timeIntervalSince1970: 200)
        let tags = ["Work", "work"].map {
            TagSnapshot(
                id: UUID(), name: $0, normalizedName: "work", createdAt: date, updatedAt: date)
        }
        let cloud = ICloudReminderSnapshot(
            rows: try validatedSyncSnapshot(reminders: [], tags: tags),
            records: ["one": .tag(tags[0].id), "two": .tag(tags[1].id)]
        )
        fixture.cloud.snapshot = cloud
        fixture.cloud.mirror.snapshot = cloud
        await fixture.sync.requestEnable()
        await fixture.sync.resume()
        _ = try await fixture.repository.saveTag(tagMutation(name: "Unrelated"))
        let local = try await fixture.local.fetchCompleteSnapshot()
        #expect(fixture.sync.state == .enabled)
        #expect(
            Set(local.tags.filter { $0.normalizedName == "work" }.map(\.id)) == Set(tags.map(\.id)))
        #expect(fixture.cloud.mirror.writes == 1)
    }

    @Test func failedAtomicReplacementLeavesBothRowsAndEnabledMarkerUnchanged() async throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        _ = try await fixture.repository.saveTag(tagMutation())
        let cloud = taggedCloud()
        let invalid = CompleteReminderSnapshot(
            reminders: [], tags: cloud.rows.tags + cloud.rows.tags)
        #expect(throws: PersistenceError.self) {
            try fixture.local.commitSyncSession(
                ReminderSyncSession(account: "account"), replacing: invalid
            )
        }
        #expect(try fixture.reopen().syncSession() == nil)
        #expect(try await fixture.reopen().fetchCompleteSnapshot().tags.map(\.name) == ["Local"])
    }
}

@MainActor
private struct SyncFixture {
    let directory: URL
    let local: SwiftDataReminderRepository
    let sync: ReminderSyncCoordinator
    let cloud: SyncCloudStub

    init(failSyncSave: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try LocalReminderStore.open(
            migrating: directory.appendingPathComponent("legacy.store"))
        local = SwiftDataReminderRepository(
            container: container, saveFailure: failSyncSave ? .diskFull : nil)
        let cloud = SyncCloudStub()
        self.cloud = cloud
        sync = try Self.makeCoordinator(local: local, directory: directory, cloud: cloud)
    }

    func makeCoordinator(local: SwiftDataReminderRepository) throws -> ReminderSyncCoordinator {
        try Self.makeCoordinator(local: local, directory: directory, cloud: cloud)
    }

    private static func makeCoordinator(
        local: SwiftDataReminderRepository, directory: URL, cloud: SyncCloudStub
    ) throws -> ReminderSyncCoordinator {
        try ReminderSyncCoordinator(
            local: local,
            activation: ReminderSyncActivation(directory: directory),
            account: {
                if let error = cloud.accountError { throw error }
                return cloud.account
            },
            readCloud: { _ in
                cloud.reads += 1
                cloud.onRead()
                if let error = cloud.error { throw error }
                return cloud.snapshot
            },
            openMirror: { session in
                cloud.opened.append(session)
                return cloud.mirror
            },
            retryImport: {}
        )
    }

    var repository: DeviceReminderRepository {
        DeviceReminderRepository(local: local, sync: sync)
    }

    func reopen() throws -> SwiftDataReminderRepository {
        SwiftDataReminderRepository(
            container: try LocalReminderStore.open(
                migrating: directory.appendingPathComponent("legacy.store"))
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class SyncCloudStub {
    var account = "account"
    var accountError: ReminderSyncError?
    var snapshot = ICloudReminderSnapshot(
        rows: CompleteReminderSnapshot(reminders: [], tags: []), records: [:])
    var error: ReminderSyncError?
    var reads = 0
    var opened: [ReminderSyncSession] = []
    var onRead: () -> Void = {}
    let mirror = SyncMirrorStub()
}

@MainActor
private final class SyncMirrorStub: ReminderSyncMirror {
    var snapshot = ICloudReminderSnapshot(
        rows: CompleteReminderSnapshot(reminders: [], tags: []), records: [:])
    var writes = 0
    private(set) var closed = false

    private var closeWaiter: CheckedContinuation<Void, Never>?

    func close() async {
        closed = true
        closeWaiter?.resume()
        closeWaiter = nil
    }

    func waitForClose() async {
        if !closed { await withCheckedContinuation { closeWaiter = $0 } }
    }

    var beforeRead: () async -> Void = {}

    func read(account: String) async throws -> ICloudReminderSnapshot {
        let result = snapshot
        await beforeRead()
        return result
    }

    func apply(
        from before: CompleteReminderSnapshot, to after: CompleteReminderSnapshot,
        explicitlyDeletingTag: UUID?
    ) throws {
        writes += 1
        snapshot = ICloudReminderSnapshot(rows: after, records: snapshot.records)
    }
}

@MainActor
private final class MirrorReadGate {
    private var reads = 0
    private var reached: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?

    func pauseSecondRead() async {
        reads += 1
        guard reads == 2 else { return }
        await withCheckedContinuation {
            blocked = $0
            reached?.resume()
            reached = nil
        }
    }

    func waitUntilPaused() async {
        if blocked == nil { await withCheckedContinuation { reached = $0 } }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

private func tagMutation(name: String = "Local") -> EncodedTagMutation {
    let date = Date(timeIntervalSince1970: 100)
    return EncodedTagMutation(
        id: UUID(), name: name, normalizedName: name.lowercased(),
        normalizationVersion: TagLimits.normalizationVersion, createdAt: date, updatedAt: date,
        command: .create
    )
}

private func taggedCloud() -> ICloudReminderSnapshot {
    let date = Date(timeIntervalSince1970: 200)
    let tag = TagSnapshot(
        id: UUID(), name: "Cloud", normalizedName: "cloud", createdAt: date, updatedAt: date
    )
    return ICloudReminderSnapshot(
        rows: CompleteReminderSnapshot(reminders: [], tags: [tag]),
        records: ["record": .tag(tag.id)]
    )
}
