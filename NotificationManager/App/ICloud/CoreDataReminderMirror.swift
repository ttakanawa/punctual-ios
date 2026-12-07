import CloudKit
import CoreData
import Foundation
import NotificationManagerDomain
import NotificationManagerPersistence
import SwiftData
import _SwiftData_CoreData

protocol ReminderSyncMirror: AnyObject, Sendable {
    func read(account: String) async throws -> ICloudReminderSnapshot
    func apply(
        from before: CompleteReminderSnapshot, to after: CompleteReminderSnapshot,
        explicitlyDeletingTag: UUID?
    ) async throws
    func invalidate()
    func close() async
}

extension ReminderSyncMirror {
    func invalidate() {}
    func close() async {}
}

actor CoreDataReminderMirror: ReminderSyncMirror {
    private let queue = DispatchSerialQueue(label: "org.tknw.punctual.mirror")

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var container: NSPersistentCloudKitContainer?
    private var context: NSManagedObjectContext?
    private let beforeRecordLookup: @Sendable () -> Void
    private let access = MirrorAccess()

    private init(beforeRecordLookup: @escaping @Sendable () -> Void) {
        self.beforeRecordLookup = beforeRecordLookup
    }

    static func open(
        url: URL, containerIdentifier: String?,
        beforeRecordLookup: @escaping @Sendable () -> Void = {}
    ) async throws -> CoreDataReminderMirror {
        let mirror = CoreDataReminderMirror(beforeRecordLookup: beforeRecordLookup)
        try await mirror.load(url: url, containerIdentifier: containerIdentifier)
        return mirror
    }

    private func load(url: URL, containerIdentifier: String?) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard
            let model = NSManagedObjectModel.makeManagedObjectModel(
                for: NotificationManagerSchemaV1.models
            )
        else { throw ReminderSyncError.unavailable }

        let container = NSPersistentCloudKitContainer(
            name: "PunctualMirror", managedObjectModel: model)
        let description = NSPersistentStoreDescription(url: url)
        description.shouldAddStoreAsynchronously = false
        description.shouldMigrateStoreAutomatically = false
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        description.setOption(
            true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        if let containerIdentifier {
            description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
                containerIdentifier: containerIdentifier
            )
        }
        container.persistentStoreDescriptions = [description]
        // The store is loaded synchronously, using the same model generator as schema bootstrap.
        let result = MirrorStoreLoad()
        container.loadPersistentStores { _, error in result.finish(error) }
        try result.check()
        self.container = container
        context = container.newBackgroundContext()
    }

    func read(account: String) throws -> ICloudReminderSnapshot {
        guard let container, let context else { throw ReminderSyncError.unavailable }
        return try context.performAndWait { [beforeRecordLookup] in
            try Self.read(
                account: account, container: container, context: context,
                beforeRecordLookup: beforeRecordLookup)
        }
    }

    private static func read(
        account: String, container: NSPersistentCloudKitContainer,
        context: NSManagedObjectContext, beforeRecordLookup: () -> Void
    ) throws -> ICloudReminderSnapshot {
        context.reset()
        try context.setQueryGenerationFrom(.current)
        let contents = try MirrorRows(context: context)
        var identities: [String: SyncRecordIdentity] = [:]
        let objects = contents.reminders + contents.tags
        beforeRecordLookup()
        let records = container.recordIDs(for: objects.map(\.objectID))
        let zone = CKRecordZone.ID(
            zoneName: ICloudReminderSnapshotReader.zoneName, ownerName: account)
        for object in objects {
            guard let record = records[object.objectID],
                ICloudReminderSnapshotReader.belongs(record, to: zone)
            else { throw ReminderSyncError.mirrorMismatch }
            let id: UUID = try object.field("id")
            let identity: SyncRecordIdentity =
                object.entity.name == "TagRecordV1" ? .tag(id) : .reminder(id)
            guard identities.updateValue(identity, forKey: record.recordName) == nil else {
                throw ReminderSyncError.mirrorMismatch
            }
        }
        return ICloudReminderSnapshot(rows: contents.snapshot, records: identities)
    }

    func apply(
        from before: CompleteReminderSnapshot, to after: CompleteReminderSnapshot,
        explicitlyDeletingTag: UUID? = nil
    ) throws {
        guard let context else { throw ReminderSyncError.unavailable }
        try context.performAndWait {
            try access.check()
            try Self.apply(
                from: before, to: after, explicitlyDeletingTag: explicitlyDeletingTag,
                context: context, access: access)
        }
    }

    private static func apply(
        from before: CompleteReminderSnapshot, to after: CompleteReminderSnapshot,
        explicitlyDeletingTag: UUID?, context: NSManagedObjectContext, access: MirrorAccess
    ) throws {
        context.reset()
        try context.setQueryGenerationFrom(.current)
        let contents = try MirrorRows(context: context)
        guard
            !contents.reminders.isEmpty || !contents.tags.isEmpty
                || (before.reminders.isEmpty && before.tags.isEmpty)
        else { throw ReminderSyncError.mirrorMismatch }
        defer { context.reset() }

        // Apply only the ordinary edit. Unrelated remote rows and fields stay in the mirror
        // and Apple handles its own export and conflict policy.
        let previousTags = Dictionary(uniqueKeysWithValues: before.tags.map { ($0.id, $0) })
        var tags = try contents.tagsByID
        for tag in after.tags where previousTags[tag.id] != tag {
            let old = previousTags[tag.id]
            let object = try editableObject(
                tags[tag.id], existsLocally: old != nil,
                entity: "TagRecordV1", in: context)
            object.write(tag, previously: old)
            tags[tag.id] = object
        }

        let previousReminders = Dictionary(
            uniqueKeysWithValues: before.reminders.map { ($0.id, $0) })
        let reminders = try contents.remindersByID
        for reminder in after.reminders where previousReminders[reminder.id] != reminder {
            let old = previousReminders[reminder.id]
            let object = try editableObject(
                reminders[reminder.id], existsLocally: old != nil,
                entity: "ReminderRecordV1", in: context)
            try object.write(reminder, previously: old)
            try object.updateTags(from: old?.tagIDs ?? [], to: reminder.tagIDs, available: tags)
        }
        for id in Set(previousReminders.keys).subtracting(after.reminders.map(\.id)) {
            if let object = reminders[id] { context.delete(object) }
        }
        for id in Set(previousTags.keys).subtracting(after.tags.map(\.id)) {
            guard let object = tags[id] else { continue }
            let references = object.value(forKey: "reminders") as? Set<NSManagedObject> ?? []
            if id == explicitlyDeletingTag || references.isEmpty { context.delete(object) }
        }
        if context.hasChanges {
            _ = try MirrorRows(context: context)
            try access.check()
            try context.save()
        }
    }

    nonisolated func invalidate() { access.invalidate() }

    func close() async {
        if let context { context.performAndWait { context.reset() } }
        self.context = nil
        guard let container else { return }
        self.container = nil
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            try? coordinator.remove(store)
        }
    }

    private static func editableObject(
        _ existing: NSManagedObject?, existsLocally: Bool, entity: String,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObject {
        if let existing, existsLocally { return existing }
        guard existing == nil, !existsLocally else { throw ReminderSyncError.mirrorMismatch }
        return NSEntityDescription.insertNewObject(forEntityName: entity, into: context)
    }
}

private final class MirrorAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    func invalidate() {
        lock.withLock { valid = false }
    }

    func check() throws {
        guard lock.withLock({ valid }) else { throw CancellationError() }
    }
}

private struct MirrorRows {
    let reminders: [NSManagedObject]
    let tags: [NSManagedObject]
    let snapshot: CompleteReminderSnapshot

    init(context: NSManagedObjectContext) throws {
        reminders = try context.fetch(
            NSFetchRequest<NSManagedObject>(entityName: "ReminderRecordV1"))
        tags = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "TagRecordV1"))
        snapshot = try validatedSyncSnapshot(
            reminders: reminders.map { try $0.reminder() },
            tags: tags.map { try $0.tag() }
        )
    }

    var remindersByID: [UUID: NSManagedObject] {
        get throws { try index(reminders) }
    }

    var tagsByID: [UUID: NSManagedObject] {
        get throws { try index(tags) }
    }

    private func index(_ objects: [NSManagedObject]) throws -> [UUID: NSManagedObject] {
        try Dictionary(uniqueKeysWithValues: objects.map { (try $0.field("id"), $0) })
    }
}

extension NSManagedObject {
    fileprivate func field<Value>(_ key: String) throws -> Value {
        guard let result = value(forKey: key) as? Value else {
            throw ReminderSyncError.invalidRecord
        }
        return result
    }

    fileprivate func tag() throws -> TagSnapshot {
        try TagSnapshot(
            id: field("id"), name: field("name"), normalizedName: field("normalizedName"),
            normalizationVersion: field("normalizationVersion"),
            createdAt: field("createdAt"), updatedAt: field("updatedAt")
        )
    }

    fileprivate func reminder() throws -> ReminderSnapshot {
        let relatedTags = value(forKey: "tags") as? Set<NSManagedObject> ?? []
        let tagIDs = try Set(relatedTags.map { try $0.field("id") as UUID })
        return try ReminderSnapshot(
            id: field("id"), title: field("title"), notes: value(forKey: "notes") as? String,
            urlString: value(forKey: "urlString") as? String, enabled: field("enabled"),
            schedule: SchedulePayloadCodec().decode(field("scheduleData")),
            tagIDs: tagIDs, createdAt: field("createdAt"), updatedAt: field("updatedAt")
        )
    }

    fileprivate func write(_ tag: TagSnapshot, previously old: TagSnapshot?) {
        if old == nil { setValue(tag.id, forKey: "id") }
        if old?.name != tag.name { setValue(tag.name, forKey: "name") }
        if old?.normalizedName != tag.normalizedName {
            setValue(tag.normalizedName, forKey: "normalizedName")
        }
        if old?.normalizationVersion != tag.normalizationVersion {
            setValue(tag.normalizationVersion, forKey: "normalizationVersion")
        }
        if old?.createdAt != tag.createdAt { setValue(tag.createdAt, forKey: "createdAt") }
        if old?.updatedAt != tag.updatedAt { setValue(tag.updatedAt, forKey: "updatedAt") }
    }

    fileprivate func write(_ reminder: ReminderSnapshot, previously old: ReminderSnapshot?) throws {
        if old == nil { setValue(reminder.id, forKey: "id") }
        if old?.title != reminder.title { setValue(reminder.title, forKey: "title") }
        if old == nil || old?.notes != reminder.notes { setValue(reminder.notes, forKey: "notes") }
        if old == nil || old?.urlString != reminder.urlString {
            setValue(reminder.urlString, forKey: "urlString")
        }
        if old?.enabled != reminder.enabled { setValue(reminder.enabled, forKey: "enabled") }
        if old?.schedule != reminder.schedule {
            guard let data = ReminderDraft(snapshot: reminder).originalScheduleData else {
                throw ReminderSyncError.invalidRecord
            }
            setValue(data, forKey: "scheduleData")
        }
        if old?.createdAt != reminder.createdAt {
            setValue(reminder.createdAt, forKey: "createdAt")
        }
        if old?.updatedAt != reminder.updatedAt {
            setValue(reminder.updatedAt, forKey: "updatedAt")
        }
    }

    fileprivate func updateTags(
        from old: Set<UUID>, to new: Set<UUID>, available: [UUID: NSManagedObject]
    ) throws {
        guard old != new else { return }
        let additions = try new.subtracting(old).map { id in
            guard let tag = available[id] else { throw ReminderSyncError.mirrorMismatch }
            return tag
        }
        let removals = old.subtracting(new).compactMap { available[$0] }
        let relationship = mutableSetValue(forKey: "tags")
        relationship.minus(Set(removals))
        relationship.union(Set(additions))
    }
}

private final class MirrorStoreLoad: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?

    func finish(_ error: Error?) {
        lock.withLock { result = error.map(Result.failure) ?? .success(()) }
    }

    func check() throws {
        try lock.withLock {
            guard let result else { throw ReminderSyncError.unavailable }
            try result.get()
        }
    }
}
