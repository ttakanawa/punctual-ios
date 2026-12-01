import Foundation
import SwiftData

/// Opens a device-only store and imports the legacy store once, before a
/// CloudKit-backed container is opened. The legacy store must be closed.
@MainActor
public enum LocalReminderStore {
    public static func open(migrating legacyURL: URL) throws -> ModelContainer {
        let localURL = legacyURL.deletingLastPathComponent()
            .appendingPathComponent("PunctualLocal.store")
        guard localURL.standardizedFileURL != legacyURL.standardizedFileURL else {
            throw PersistenceError.storeFailure
        }

        let schema = Schema([
            ReminderRecordV1.self, TagRecordV1.self, LocalReminderStoreMigration.self
        ])
        let configuration = ModelConfiguration(
            "PunctualLocal", schema: schema, url: localURL, cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: configuration)
        let destination = ModelContext(container)
        destination.autosaveEnabled = false
        let migrationCount = try destination.fetchCount(
            FetchDescriptor<LocalReminderStoreMigration>())
        if migrationCount == 1 {
            return container
        }
        guard
            migrationCount == 0,
            try destination.fetchCount(FetchDescriptor<ReminderRecordV1>()) == 0,
            try destination.fetchCount(FetchDescriptor<TagRecordV1>()) == 0
        else {
            throw PersistenceError.storeFailure
        }

        try copyLegacyStore(at: legacyURL, to: destination)
        destination.insert(LocalReminderStoreMigration())
        // Persist the copy and the completion marker together. A retry after
        // an interrupted transaction starts from the original legacy store.
        try destination.save()
        return container
    }

    private static func copyLegacyStore(at url: URL, to destination: ModelContext) throws {
        guard try legacyFileExists(at: url) else {
            // A sidecar without its database is an incomplete store, not a fresh install.
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: url.path + suffix)
                guard try !legacyFileExists(at: sidecar) else {
                    throw PersistenceError.storeFailure
                }
            }
            return
        }

        let configuration = ModelConfiguration(
            "NotificationManager", schema: ModelContainerFactory.schema, url: url,
            allowsSave: false, cloudKitDatabase: .none
        )
        let legacy = try ModelContainerFactory.makeContainer(configuration: configuration)
        let source = ModelContext(legacy)

        var tags: [UUID: TagRecordV1] = [:]
        for tag in try source.fetch(FetchDescriptor<TagRecordV1>()) {
            guard tags[tag.id] == nil else { throw PersistenceError.duplicateTagID(tag.id) }
            let copy = TagRecordV1(
                id: tag.id, name: tag.name, normalizedName: tag.normalizedName,
                normalizationVersion: tag.normalizationVersion,
                createdAt: tag.createdAt, updatedAt: tag.updatedAt
            )
            tags[tag.id] = copy
            destination.insert(copy)
        }

        var reminderIDs = Set<UUID>()
        for reminder in try source.fetch(FetchDescriptor<ReminderRecordV1>()) {
            guard reminderIDs.insert(reminder.id).inserted else {
                throw PersistenceError.duplicateReminderID(reminder.id)
            }
            let copiedTags = try reminder.tags?.map { tag in
                guard let copy = tags[tag.id] else { throw PersistenceError.tagNotFound(tag.id) }
                return copy
            }
            destination.insert(
                ReminderRecordV1(
                    id: reminder.id, title: reminder.title, notes: reminder.notes,
                    urlString: reminder.urlString, enabled: reminder.enabled,
                    scheduleData: reminder.scheduleData, createdAt: reminder.createdAt,
                    updatedAt: reminder.updatedAt, tags: copiedTags
                )
            )
        }
    }

    private static func legacyFileExists(at url: URL) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { throw PersistenceError.storeFailure }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }
}

@Model
final class LocalReminderStoreMigration {
    var completed: Bool = true
    var syncAccount: String?
    var syncMirror: UUID?

    init() {}
}
