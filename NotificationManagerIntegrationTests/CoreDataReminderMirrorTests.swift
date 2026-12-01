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

        try editUsingCoreData(at: url, original: original, changed: changed)

        let repository = try SwiftDataReminderRepository(
            container: ModelContainerFactory.makeContainer(
                configuration: ModelConfiguration(
                    schema: ModelContainerFactory.schema, url: url, cloudKitDatabase: .none)
            ))
        #expect(try await repository.fetchCompleteSnapshot() == changed)
    }

    private func editUsingCoreData(
        at url: URL, original: CompleteReminderSnapshot, changed: CompleteReminderSnapshot
    ) throws {
        let mirror = try CoreDataReminderMirror(url: url, containerIdentifier: nil)
        #expect(throws: ReminderSyncError.mirrorMismatch) {
            _ = try mirror.read(account: "fixture")
        }
        try mirror.apply(from: original, to: changed)
        #expect(throws: ReminderSyncError.mirrorMismatch) {
            try mirror.apply(from: CompleteReminderSnapshot(reminders: [], tags: []), to: changed)
        }
        mirror.close()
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
