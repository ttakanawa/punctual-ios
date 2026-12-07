import Foundation
import NotificationManagerDomain
import SwiftData

public struct ReminderSyncSession: Sendable, Equatable {
    public let account: String
    public let mirror: UUID

    public init(account: String, mirror: UUID = UUID()) {
        self.account = account
        self.mirror = mirror
    }
}

extension SwiftDataReminderRepository {
    public nonisolated func syncSession() throws -> ReminderSyncSession? {
        try storeCoordinator.withCriticalSection {
            let state = try migrationState(in: makeContext())
            guard let account = state.syncAccount, let mirror = state.syncMirror else { return nil }
            return ReminderSyncSession(account: account, mirror: mirror)
        }
    }

    /// Changes the sync session and optionally replaces the complete local dataset in one save.
    public nonisolated func commitSyncSession(
        _ session: ReminderSyncSession?,
        replacing snapshot: CompleteReminderSnapshot? = nil
    ) throws {
        try storeCoordinator.withCriticalSection {
            let context = makeContext()
            let state = try migrationState(in: context)
            if let snapshot {
                try replaceRows(with: snapshot, in: context)
            }
            state.syncAccount = session?.account
            state.syncMirror = session?.mirror
            try injectSaveFailureIfNeeded()
            try context.save()
        }
    }

    private nonisolated func migrationState(in context: ModelContext) throws
        -> LocalReminderStoreMigration
    {
        let states = try context.fetch(FetchDescriptor<LocalReminderStoreMigration>())
        guard states.count == 1, let state = states.first, state.completed else {
            throw PersistenceError.storeFailure
        }
        return state
    }

    private nonisolated func replaceRows(
        with snapshot: CompleteReminderSnapshot, in context: ModelContext
    ) throws {
        for reminder in try context.fetch(FetchDescriptor<ReminderRecordV1>()) {
            context.delete(reminder)
        }
        for tag in try context.fetch(FetchDescriptor<TagRecordV1>()) {
            context.delete(tag)
        }

        var tags: [UUID: TagRecordV1] = [:]
        for tag in snapshot.tags {
            guard tags[tag.id] == nil else { throw PersistenceError.duplicateTagID(tag.id) }
            let record = TagRecordV1(
                id: tag.id, name: tag.name, normalizedName: tag.normalizedName,
                normalizationVersion: tag.normalizationVersion,
                createdAt: tag.createdAt, updatedAt: tag.updatedAt
            )
            context.insert(record)
            tags[tag.id] = record
        }
        var reminderIDs = Set<UUID>()
        for reminder in snapshot.reminders {
            guard reminderIDs.insert(reminder.id).inserted else {
                throw PersistenceError.duplicateReminderID(reminder.id)
            }
            let linkedTags = try reminder.tagIDs.map { id in
                guard let tag = tags[id] else { throw PersistenceError.tagNotFound(id) }
                return tag
            }
            guard let scheduleData = ReminderDraft(snapshot: reminder).originalScheduleData else {
                throw PersistenceError.storeFailure
            }
            context.insert(
                ReminderRecordV1(
                    id: reminder.id, title: reminder.title, notes: reminder.notes,
                    urlString: reminder.urlString, enabled: reminder.enabled,
                    scheduleData: scheduleData, createdAt: reminder.createdAt,
                    updatedAt: reminder.updatedAt, tags: linkedTags
                ))
        }
    }
}
