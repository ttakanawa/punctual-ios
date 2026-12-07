import Foundation
import NotificationManagerApplication
import NotificationManagerDomain
import NotificationManagerPersistence
import SwiftData
import Testing

@MainActor
struct LocalReminderStoreTests {
    @Test func migrationPreservesRawValuesAndDoesNotRestoreLegacyRowsAfterLocalDeletion()
        async throws
    {
        let legacyURL = try temporaryLegacyURL()
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }
        let reminderID = UUID()
        let tagID = UUID()
        let scheduleData = Data([0xCA, 0xFE])
        try writeLegacyStore(
            at: legacyURL, reminderID: reminderID, tagID: tagID, data: scheduleData)

        let original = try await migratedSnapshot(at: legacyURL)
        let reminder = try #require(original.reminders.first)
        #expect(original.reminders.count == 1)
        #expect(original.tags.count == 1)
        #expect(reminder.id == reminderID)
        #expect(reminder.title == "Legacy")
        #expect(reminder.notes == "Keep this note")
        #expect(reminder.urlString == "https://example.com")
        #expect(!reminder.enabled)
        #expect(reminder.tagIDs == [tagID])
        #expect(reminder.schedule == .corrupt(originalData: scheduleData))
        #expect(original.tags.first?.id == tagID)
        #expect(original.tags.first?.name == "Legacy Tag")

        try await deleteLocalRows(at: legacyURL, reminderID: reminderID, tagID: tagID)
        #expect(try await migratedSnapshot(at: legacyURL).reminders.isEmpty)
        #expect(try await migratedSnapshot(at: legacyURL).tags.isEmpty)
        #expect(try legacySnapshot(at: legacyURL).reminderCount == 1)
    }

    @Test func migrationPreservesSeparateTagsWithTheSameNormalizedName() async throws {
        let legacyURL = try temporaryLegacyURL()
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }
        let work = UUID()
        let lowerWork = UUID()
        let first = UUID()
        let second = UUID()
        try writeLegacyStore(
            at: legacyURL, reminderID: first, tagID: work, data: Data(), name: "Work")
        try writeLegacyStore(
            at: legacyURL, reminderID: second, tagID: lowerWork, data: Data(), name: "work")
        let rows = try await migratedSnapshot(at: legacyURL)
        #expect(Set(rows.tags.map(\.id)) == [work, lowerWork])
        #expect(Set(rows.tags.map(\.name)) == ["Work", "work"])
        #expect(rows.tags.allSatisfy { $0.normalizedName == "work" })
        #expect(rows.reminders.first { $0.id == first }?.tagIDs == [work])
        #expect(rows.reminders.first { $0.id == second }?.tagIDs == [lowerWork])
    }

    @Test func missingLegacyStoreStartsEmpty() async throws {
        let legacyURL = try temporaryLegacyURL()
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }

        let snapshot = try await migratedSnapshot(at: legacyURL)

        #expect(snapshot.reminders.isEmpty)
        #expect(snapshot.tags.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
    }

    @Test func orphanedLegacySidecarPreventsCompletingMigration() async throws {
        let legacyURL = try temporaryLegacyURL()
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }
        let sidecar = URL(fileURLWithPath: legacyURL.path + "-wal")
        try Data([0x01]).write(to: sidecar)

        #expect(throws: PersistenceError.storeFailure) {
            try LocalReminderStore.open(migrating: legacyURL)
        }

        try FileManager.default.removeItem(at: sidecar)
        let reminderID = UUID()
        try writeLegacyStore(at: legacyURL, reminderID: reminderID, tagID: UUID(), data: Data())
        #expect(try await migratedSnapshot(at: legacyURL).reminders.map(\.id) == [reminderID])
    }

    @Test func duplicateLegacyReminderRollsBackMigrationAndAllowsRetry() async throws {
        let legacyURL = try temporaryLegacyURL()
        defer { try? FileManager.default.removeItem(at: legacyURL.deletingLastPathComponent()) }
        let id = UUID()
        try writeLegacyStore(at: legacyURL, reminderID: id, tagID: UUID(), data: Data())
        try writeLegacyStore(at: legacyURL, reminderID: id, tagID: UUID(), data: Data())

        #expect(throws: PersistenceError.duplicateReminderID(id)) {
            try LocalReminderStore.open(migrating: legacyURL)
        }
        #expect(try legacySnapshot(at: legacyURL).reminderCount == 2)

        try deleteDuplicate(at: legacyURL)
        let snapshot = try await migratedSnapshot(at: legacyURL)
        #expect(snapshot.reminders.map(\.id) == [id])
        #expect(snapshot.tags.count == 2)
    }

    private func temporaryLegacyURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent("legacy.store")
    }

    private func legacyContext(at url: URL) throws -> ModelContext {
        let configuration = ModelConfiguration(
            schema: ModelContainerFactory.schema, url: url, cloudKitDatabase: .none
        )
        let context = try ModelContext(
            ModelContainerFactory.makeContainer(configuration: configuration))
        context.autosaveEnabled = false
        return context
    }

    private func writeLegacyStore(
        at url: URL, reminderID: UUID, tagID: UUID, data: Data, name: String = "Legacy Tag"
    ) throws {
        let context = try legacyContext(at: url)
        let date = Date(timeIntervalSince1970: 42)
        let tag = TagRecordV1(
            id: tagID, name: name, normalizedName: try TagNameNormalizerV1().normalize(name),
            normalizationVersion: TagLimits.normalizationVersion, createdAt: date, updatedAt: date
        )
        context.insert(tag)
        context.insert(
            ReminderRecordV1(
                id: reminderID, title: "Legacy", notes: "Keep this note",
                urlString: "https://example.com",
                enabled: false, scheduleData: data, createdAt: date, updatedAt: date, tags: [tag]
            )
        )
        try context.save()
    }

    private func legacySnapshot(at url: URL) throws -> (reminderCount: Int, tagCount: Int) {
        let context = try legacyContext(at: url)
        return (
            try context.fetchCount(FetchDescriptor<ReminderRecordV1>()),
            try context.fetchCount(FetchDescriptor<TagRecordV1>())
        )
    }

    private func deleteDuplicate(at url: URL) throws {
        let context = try legacyContext(at: url)
        let duplicate = try #require(context.fetch(FetchDescriptor<ReminderRecordV1>()).first)
        context.delete(duplicate)
        try context.save()
    }

    private func migratedSnapshot(at url: URL) async throws -> CompleteReminderSnapshot {
        let container = try LocalReminderStore.open(migrating: url)
        return try await SwiftDataReminderRepository(container: container).fetchCompleteSnapshot()
    }

    private func deleteLocalRows(at url: URL, reminderID: UUID, tagID: UUID) async throws {
        let container = try LocalReminderStore.open(migrating: url)
        let repository = SwiftDataReminderRepository(container: container)
        try await repository.delete(id: reminderID)
        try await repository.deleteTag(id: tagID)
    }
}
