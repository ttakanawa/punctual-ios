import CloudKit
import Foundation
import NotificationManagerDomain
import NotificationManagerPersistence

enum ReminderSyncError: Error {
    case unavailable
    case accountChanged
    case incomplete
    case invalidRecord
    case mirrorMismatch
}

struct ICloudReminderSnapshot {
    let rows: CompleteReminderSnapshot
    // The domain UUID is an attribute and does not identify the CloudKit record.
    let records: [String: SyncRecordIdentity]

    func matches(_ mirror: ICloudReminderSnapshot) -> Bool {
        records == mirror.records && rows == mirror.rows
    }
}

enum SyncRecordIdentity: Equatable {
    case reminder(UUID)
    case tag(UUID)
}

@MainActor
struct ICloudReminderSnapshotReader {
    static let zoneName = "com.apple.coredata.cloudkit.zone"

    let container: CKContainer

    func account() async throws -> String {
        switch try await container.accountStatus() {
        case .available:
            return try await container.userRecordID().recordName
        case .noAccount, .restricted:
            throw ReminderSyncError.accountChanged
        default:
            throw ReminderSyncError.unavailable
        }
    }

    func read(account: String) async throws -> ICloudReminderSnapshot {
        guard try await self.account() == account else { throw ReminderSyncError.accountChanged }
        let zone = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: account)
        let result = try await Self.collect(zone: zone) { token in
            let page = try await container.privateCloudDatabase.recordZoneChanges(
                inZoneWith: zone, since: token, desiredKeys: nil
            )
            return SyncZonePage(
                records: try page.modificationResultsByID.mapValues { try $0.get().record },
                deletions: page.deletions.map(\.recordID),
                token: page.changeToken, moreComing: page.moreComing
            )
        }
        guard try await self.account() == account else { throw ReminderSyncError.accountChanged }
        return result
    }

    static func collect<Token: Equatable>(
        zone: CKRecordZone.ID,
        fetch: (Token?) async throws -> SyncZonePage<Token>
    ) async throws -> ICloudReminderSnapshot {
        var token: Token?
        var records: [String: SyncRecord] = [:]
        while true {
            try Task.checkCancellation()
            let page = try await fetch(token)
            for (id, record) in page.records {
                guard record.recordID == id, belongs(id, to: zone) else {
                    throw ReminderSyncError.invalidRecord
                }
                // CloudKit assets are temporary. Copy the bytes before fetching another page.
                records[id.recordName] = try decodeRecord(record)
            }
            for id in page.deletions {
                guard belongs(id, to: zone), page.records[id] == nil else {
                    throw ReminderSyncError.invalidRecord
                }
                records.removeValue(forKey: id.recordName)
            }
            if !page.moreComing { return try assemble(records) }
            guard page.token != token else { throw ReminderSyncError.incomplete }
            token = page.token
        }
    }

    static func belongs(_ id: CKRecord.ID, to zone: CKRecordZone.ID) -> Bool {
        id.zoneID.zoneName == zone.zoneName
            && (id.zoneID.ownerName == zone.ownerName
                || id.zoneID.ownerName == CKCurrentUserDefaultName)
    }

    private static func decodeRecord(_ record: CKRecord) throws -> SyncRecord {
        switch record.recordType {
        case "CD_TagRecordV1":
            return .tag(try decodeTag(record))
        case "CD_ReminderRecordV1":
            return .reminder(try decodeReminder(record))
        case "CDMR":
            let names = (try required(record, "CD_recordNames") as String).split(
                separator: ":", omittingEmptySubsequences: false
            ).map(String.init)
            guard names.count == 2,
                (try required(record, "CD_entityNames") as String)
                    == "ReminderRecordV1:TagRecordV1",
                (try required(record, "CD_relationships") as String) == "tags:reminders"
            else { throw ReminderSyncError.invalidRecord }
            return .relationship(reminder: names[0], tag: names[1])
        default:
            throw ReminderSyncError.invalidRecord
        }
    }

    private static func assemble(_ records: [String: SyncRecord]) throws -> ICloudReminderSnapshot {
        var tags: [String: TagSnapshot] = [:]
        var reminders: [String: ReminderSnapshot] = [:]
        var relationships: [String: Set<String>] = [:]
        var identities: [String: SyncRecordIdentity] = [:]
        for (name, record) in records {
            switch record {
            case .tag(let tag):
                tags[name] = tag
                identities[name] = .tag(tag.id)
            case .reminder(let reminder):
                reminders[name] = reminder
                identities[name] = .reminder(reminder.id)
            case .relationship(let reminder, let tag):
                guard relationships[reminder, default: []].insert(tag).inserted else {
                    throw ReminderSyncError.invalidRecord
                }
            }
        }
        guard relationships.keys.allSatisfy({ reminders[$0] != nil }) else {
            throw ReminderSyncError.invalidRecord
        }
        let rows = try reminders.map { name, reminder in
            let tagIDs = try Set(
                relationships[name, default: []].map { name in
                    guard let tag = tags[name] else { throw ReminderSyncError.invalidRecord }
                    return tag.id
                })
            return ReminderSnapshot(
                id: reminder.id, title: reminder.title, notes: reminder.notes,
                urlString: reminder.urlString, enabled: reminder.enabled,
                schedule: reminder.schedule,
                tagIDs: tagIDs, createdAt: reminder.createdAt, updatedAt: reminder.updatedAt
            )
        }
        return ICloudReminderSnapshot(
            rows: try validatedSyncSnapshot(reminders: rows, tags: Array(tags.values)),
            records: identities
        )
    }

    private static func decodeTag(_ record: CKRecord) throws -> TagSnapshot {
        guard let name = try string(record, "CD_name"),
            let normalized = try string(record, "CD_normalizedName")
        else { throw ReminderSyncError.invalidRecord }
        return try TagSnapshot(
            id: uuid(record), name: name, normalizedName: normalized,
            normalizationVersion: required(record, "CD_normalizationVersion"),
            createdAt: required(record, "CD_createdAt"), updatedAt: required(record, "CD_updatedAt")
        )
    }

    private static func decodeReminder(_ record: CKRecord) throws -> ReminderSnapshot {
        guard let title = try string(record, "CD_title"),
            let scheduleData = try bytes(record, "CD_scheduleData")
        else { throw ReminderSyncError.invalidRecord }
        let enabled: NSNumber = try required(record, "CD_enabled")
        guard enabled == 0 || enabled == 1 else { throw ReminderSyncError.invalidRecord }
        return try ReminderSnapshot(
            id: uuid(record), title: title, notes: string(record, "CD_notes"),
            urlString: string(record, "CD_urlString"), enabled: enabled.boolValue,
            schedule: SchedulePayloadCodec().decode(scheduleData), tagIDs: [],
            createdAt: required(record, "CD_createdAt"), updatedAt: required(record, "CD_updatedAt")
        )
    }

    private static func uuid(_ record: CKRecord) throws -> UUID {
        let value: String = try required(record, "CD_id")
        guard let id = UUID(uuidString: value) else { throw ReminderSyncError.invalidRecord }
        return id
    }

    private static func required<Value>(_ record: CKRecord, _ key: String) throws -> Value {
        guard let value = field(record, key) as? Value else {
            throw ReminderSyncError.invalidRecord
        }
        return value
    }

    private static func field(_ record: CKRecord, _ key: String) -> (any CKRecordValueProtocol)? {
        record[key] ?? record.encryptedValues[key]
    }

    private static func asset(_ record: CKRecord, _ key: String) throws -> Data? {
        guard let stored = field(record, key + "_ckAsset") else { return nil }
        guard let file = (stored as? CKAsset)?.fileURL else {
            throw ReminderSyncError.invalidRecord
        }
        return try Data(contentsOf: file)
    }

    private static func bytes(_ record: CKRecord, _ key: String) throws -> Data? {
        let stored = field(record, key)
        if let stored, !(stored is Data) { throw ReminderSyncError.invalidRecord }
        let inline = stored as? Data
        if let inline, !inline.isEmpty { return inline }
        return try asset(record, key) ?? inline
    }

    private static func string(_ record: CKRecord, _ key: String) throws -> String? {
        let stored = field(record, key)
        if let stored, !(stored is String) { throw ReminderSyncError.invalidRecord }
        let inline = stored as? String
        if let inline, !inline.isEmpty { return inline }
        guard let data = try asset(record, key) else { return inline }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw ReminderSyncError.invalidRecord
        }
        return decoded
    }
}

struct SyncZonePage<Token> {
    let records: [CKRecord.ID: CKRecord]
    let deletions: [CKRecord.ID]
    let token: Token
    let moreComing: Bool
}

private enum SyncRecord {
    case tag(TagSnapshot)
    case reminder(ReminderSnapshot)
    case relationship(reminder: String, tag: String)
}

func validatedSyncSnapshot(reminders: [ReminderSnapshot], tags: [TagSnapshot]) throws
    -> CompleteReminderSnapshot
{
    let tagIDs = Set(tags.map(\.id))
    guard Set(reminders.map(\.id)).count == reminders.count, tagIDs.count == tags.count,
        Set(tags.map(\.normalizedName)).count == tags.count,
        reminders.allSatisfy({ $0.tagIDs.isSubset(of: tagIDs) }),
        tags.allSatisfy({ !$0.name.isEmpty && !$0.normalizedName.isEmpty })
    else { throw ReminderSyncError.invalidRecord }
    return CompleteReminderSnapshot(
        reminders: reminders.sorted { $0.id.uuidString < $1.id.uuidString },
        tags: tags.sorted { $0.id.uuidString < $1.id.uuidString }
    )
}
