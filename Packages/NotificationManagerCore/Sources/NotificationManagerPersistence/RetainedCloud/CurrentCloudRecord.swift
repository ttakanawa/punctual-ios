import CloudKit
import Foundation
import NotificationManagerDomain

enum CurrentCloudRecord {
    static let recordType = "PunctualCurrentV1"
    private static let fields: Set<String> = [
        "deleted", "title", "notes", "url", "enabled", "schedule", "tags",
        "created", "updated", "display", "tagName", "tagNormalized", "tagNormalization"
    ]

    static func decode(_ record: CKRecord) throws -> RemoteCurrent {
        guard record.recordType == recordType, let changeTag = record.recordChangeTag,
            Set(record.encryptedValues.allKeys()).isSubset(of: fields),
            let marker = record.encryptedValues["deleted"] as? NSNumber,
            marker.intValue == 0 || marker.intValue == 1
        else { throw RetainedStoreError.invalidRevision }
        let key = record.recordID.recordName
        let value: CurrentValue
        if marker.boolValue {
            value = .deleted
        } else if key.hasPrefix("reminder/") {
            let fields = record.encryptedValues
            guard let id = UUID(uuidString: String(key.dropFirst("reminder/".count))),
                let title = fields["title"] as? String,
                let enabled = fields["enabled"] as? NSNumber,
                enabled.intValue == 0 || enabled.intValue == 1,
                let schedule = fields["schedule"] as? Data,
                let created = fields["created"] as? Date,
                let updated = fields["updated"] as? Date
            else { throw RetainedStoreError.invalidRevision }
            let tags = try optional("tags", in: fields, as: [String].self) ?? []
            let tagIDs = tags.compactMap(UUID.init(uuidString:))
            guard tagIDs.count == tags.count, Set(tagIDs).count == tags.count else {
                throw RetainedStoreError.invalidRevision
            }
            value = .reminder(
                .init(
                    ReminderSnapshot(
                        id: id, title: title,
                        notes: try optional("notes", in: fields, as: String.self),
                        urlString: try optional("url", in: fields, as: String.self),
                        enabled: enabled.boolValue,
                        schedule: SchedulePayloadCodec().decode(schedule), tagIDs: Set(tagIDs),
                        createdAt: created, updatedAt: updated,
                        displayCustomizationData: try optional("display", in: fields, as: Data.self)
                    )))
        } else if key.hasPrefix("tag/") {
            let fields = record.encryptedValues
            guard let id = UUID(uuidString: String(key.dropFirst("tag/".count))),
                let name = fields["tagName"] as? String,
                let normalized = fields["tagNormalized"] as? String,
                let version = fields["tagNormalization"] as? String,
                let created = fields["created"] as? Date,
                let updated = fields["updated"] as? Date
            else { throw RetainedStoreError.invalidRevision }
            value = .tag(
                .init(
                    TagSnapshot(
                        id: id, name: name, normalizedName: normalized,
                        normalizationVersion: version,
                        createdAt: created, updatedAt: updated
                    )))
        } else if let data = record.encryptedValues["display"] as? Data {
            value = .customization(data)
        } else {
            throw RetainedStoreError.invalidRevision
        }
        guard value.matches(key) else { throw RetainedStoreError.invalidRevision }
        return RemoteCurrent(value: value, changeTag: changeTag)
    }

    private static func optional<T>(
        _ key: String, in fields: any CKRecordKeyValueSetting, as type: T.Type
    ) throws -> T? {
        guard let value = fields[key] else { return nil }
        guard let typed = value as? T else { throw RetainedStoreError.invalidRevision }
        return typed
    }

    static func apply(_ value: CurrentValue, to record: CKRecord) {
        let fields = record.encryptedValues
        for field in Self.fields { fields[field] = nil }
        fields["deleted"] = NSNumber(value: value == .deleted)
        switch value {
        case .reminder(let reminder):
            fields["title"] = reminder.title
            fields["notes"] = reminder.notes
            fields["url"] = reminder.urlString
            fields["enabled"] = NSNumber(value: reminder.enabled)
            fields["schedule"] = reminder.scheduleData
            fields["tags"] = reminder.tagIDs.isEmpty ? nil : reminder.tagIDs.map(\.uuidString)
            fields["created"] = reminder.createdAt
            fields["updated"] = reminder.updatedAt
            fields["display"] = reminder.displayCustomizationData
        case .tag(let tag):
            fields["tagName"] = tag.name
            fields["tagNormalized"] = tag.normalizedName
            fields["tagNormalization"] = tag.normalizationVersion
            fields["created"] = tag.createdAt
            fields["updated"] = tag.updatedAt
        case .customization(let data): fields["display"] = data
        case .deleted: break
        }
    }
}
