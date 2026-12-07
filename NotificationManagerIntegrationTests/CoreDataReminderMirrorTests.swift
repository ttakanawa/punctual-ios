import Foundation
import NotificationManagerDomain
import NotificationManagerPersistence
import SwiftData
import Testing

@testable import NotificationManager

@MainActor
struct CoreDataReminderMirrorTests {
    @Test func generatedV1ModelReadsSwiftDataRowsAndPreservesRelationshipsAndBytes()
        async throws
    {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mirror.store")
        let original = try await seedV1Store(at: url)
        let reminder = try #require(original.reminders.first)
        let edited = ReminderSnapshot(
            id: reminder.id, title: "Edited", notes: reminder.notes,
            urlString: reminder.urlString, enabled: false, schedule: reminder.schedule,
            tagIDs: reminder.tagIDs, createdAt: reminder.createdAt, updatedAt: reminder.updatedAt
        )
        let changed = CompleteReminderSnapshot(reminders: [edited], tags: original.tags)

        try await editUsingCoreData(at: url, original: original, changed: changed)

        let repository = try SwiftDataReminderRepository(
            container: ModelContainerFactory.makeContainer(
                configuration: ModelConfiguration(
                    schema: ModelContainerFactory.schema, url: url, cloudKitDatabase: .none)
            ))
        #expect(try await repository.fetchCompleteSnapshot() == changed)
    }

    @Test(arguments: [false, true])
    func removingLocalLastReferencePreservesRemoteReferenceUnlessExplicitlyDeleting(
        explicitlyDeleting: Bool
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("mirror.store")
        let mirror = try await CoreDataReminderMirror.open(url: url, containerIdentifier: nil)
        let date = Date(timeIntervalSince1970: 42)
        let tag = TagSnapshot(
            id: UUID(), name: "Work", normalizedName: "work",
            createdAt: date, updatedAt: date)
        let otherTag = TagSnapshot(
            id: UUID(), name: "work", normalizedName: "work",
            createdAt: date, updatedAt: date)
        let local = reminder(id: UUID(), tags: [tag.id], date: date)
        let remote = reminder(id: UUID(), tags: [tag.id, otherTag.id], date: date)
        try await mirror.apply(
            from: CompleteReminderSnapshot(reminders: [], tags: []),
            to: CompleteReminderSnapshot(reminders: [local, remote], tags: [tag, otherTag])
        )
        try await mirror.apply(
            from: CompleteReminderSnapshot(reminders: [local], tags: [tag, otherTag]),
            to: CompleteReminderSnapshot(
                reminders: [reminder(id: local.id, tags: [], date: date)], tags: [otherTag]
            ),
            explicitlyDeletingTag: explicitlyDeleting ? tag.id : nil
        )
        await mirror.close()
        let repository = try SwiftDataReminderRepository(
            container: ModelContainerFactory.makeContainer(
                configuration: ModelConfiguration(
                    schema: ModelContainerFactory.schema, url: url, cloudKitDatabase: .none
                ))
        )
        let snapshot = try await repository.fetchCompleteSnapshot()
        #expect(
            Set(snapshot.tags.map(\.id))
                == (explicitlyDeleting ? [otherTag.id] : [tag.id, otherTag.id]))
        #expect(snapshot.reminders.first { $0.id == local.id }?.tagIDs == [])
        #expect(
            snapshot.reminders.first { $0.id == remote.id }?.tagIDs
                == (explicitlyDeleting ? [otherTag.id] : [tag.id, otherTag.id]))
    }

    @Test func mainActorContinuesWhilePrivateRecordLookupIsBlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let mirror = try await CoreDataReminderMirror.open(
            url: directory.appendingPathComponent("mirror.store"), containerIdentifier: nil,
            beforeRecordLookup: {
                #expect(!Thread.isMainThread)
                started.signal()
                #expect(release.wait(timeout: .now() + 3) == .success)
            }
        )
        let reading = Task { try await mirror.read(account: "fixture") }
        let startedLookup = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: started.wait(timeout: .now() + 3) == .success)
            }
        }
        #expect(startedLookup)
        let empty = CompleteReminderSnapshot(reminders: [], tags: [])
        let date = Date(timeIntervalSince1970: 42)
        let new = CompleteReminderSnapshot(
            reminders: [reminder(id: UUID(), tags: [], date: date)], tags: [])
        let queuedWrite = Task { try await mirror.apply(from: empty, to: new) }
        mirror.invalidate()
        release.signal()
        #expect(try await reading.value.rows.reminders.isEmpty)
        await #expect(throws: CancellationError.self) { try await queuedWrite.value }
        await mirror.close()
    }

    private func reminder(id: UUID, tags: Set<UUID>, date: Date) -> ReminderSnapshot {
        ReminderSnapshot(
            id: id, title: "Fixture", notes: nil, urlString: nil, enabled: false,
            schedule: .corrupt(originalData: Data([0xAE, 0xFE])),
            tagIDs: tags, createdAt: date, updatedAt: date
        )
    }

    private func editUsingCoreData(
        at url: URL, original: CompleteReminderSnapshot, changed: CompleteReminderSnapshot
    ) async throws {
        let mirror = try await CoreDataReminderMirror.open(url: url, containerIdentifier: nil)
        await #expect(throws: ReminderSyncError.mirrorMismatch) {
            _ = try await mirror.read(account: "fixture")
        }
        try await mirror.apply(from: original, to: changed)
        await #expect(throws: ReminderSyncError.mirrorMismatch) {
            try await mirror.apply(
                from: CompleteReminderSnapshot(reminders: [], tags: []), to: changed)
        }
        await mirror.close()
    }

    private func seedV1Store(at url: URL) async throws -> CompleteReminderSnapshot {
        let configuration = ModelConfiguration(
            schema: ModelContainerFactory.schema, url: url, cloudKitDatabase: .none)
        let container = try ModelContainerFactory.makeContainer(configuration: configuration)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let date = Date(timeIntervalSince1970: 42)
        let tag = TagRecordV1(
            id: UUID(), name: "Legacy tag", normalizedName: "legacy tag",
            normalizationVersion: TagLimits.normalizationVersion, createdAt: date, updatedAt: date
        )
        context.insert(tag)
        context.insert(
            ReminderRecordV1(
                id: UUID(), title: "Legacy", notes: "Keep", urlString: nil, enabled: true,
                scheduleData: Data([0xAE, 0xFE]), createdAt: date, updatedAt: date, tags: [tag]
            ))
        try context.save()
        let repository = SwiftDataReminderRepository(container: container)
        return try await repository.fetchCompleteSnapshot()
    }
}
