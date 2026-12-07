import CloudKit
import Foundation
import NotificationManagerDomain
import Testing

@testable import NotificationManager

@MainActor
struct ICloudReminderSnapshotTests {
    private let zone = CKRecordZone.ID(
        zoneName: ICloudReminderSnapshotReader.zoneName, ownerName: "session-owner"
    )
    private let date = Date(timeIntervalSince1970: 100)

    @Test func allPagesValidateEncryptedFieldsAssetsAndRelationships() async throws {
        let tag = tagRecord()
        let reminder = reminderRecord()
        let link = association(reminder: reminder, tag: tag)
        let deleted = tagRecord()
        let assetFile = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        let data = Data([0xAB, 0xFE])
        try data.write(to: assetFile)
        defer { try? FileManager.default.removeItem(at: assetFile) }
        reminder["CD_scheduleData_ckAsset"] = CKAsset(fileURL: assetFile)

        let snapshot = try await ICloudReminderSnapshotReader.collect(zone: zone) { (token: Int?) in
            if token == nil {
                return page([tag, reminder, deleted], token: 1, more: true)
            }
            #expect(token == 1)
            try FileManager.default.removeItem(at: assetFile)
            return page([link], deletions: [deleted.recordID], token: 2)
        }

        let stored = try #require(snapshot.rows.reminders.first)
        let storedTag = try #require(snapshot.rows.tags.first)
        #expect(stored.title == "Legacy")
        #expect(stored.tagIDs == [storedTag.id])
        #expect(stored.schedule == .corrupt(originalData: data))
        #expect(snapshot.rows.tags.count == 1)
        #expect(
            snapshot.records == [
                reminder.recordID.recordName: .reminder(stored.id),
                tag.recordID.recordName: .tag(storedTag.id)
            ])
    }

    @Test func aFailedLaterPageAndARepeatedTokenNeverReturnAnEmptySnapshot() async {
        await #expect(throws: ReminderSyncError.incomplete) {
            _ = try await ICloudReminderSnapshotReader.collect(zone: zone) { (token: Int?) in
                if token == nil { return page([], token: 1, more: true) }
                throw ReminderSyncError.incomplete
            }
        }
        await #expect(throws: ReminderSyncError.incomplete) {
            _ = try await ICloudReminderSnapshotReader.collect(zone: zone) { (_: Int?) in
                page([], token: 1, more: true)
            }
        }
    }

    @Test func aCompletedEmptyZoneCanBeDistinguishedFromAnInvalidRelationship() async throws {
        let empty = try await ICloudReminderSnapshotReader.collect(zone: zone) { (_: Int?) in
            page([], token: 1)
        }
        #expect(empty.rows.reminders.isEmpty)
        #expect(empty.rows.tags.isEmpty)
        await #expect(throws: ReminderSyncError.invalidRecord) {
            _ = try await ICloudReminderSnapshotReader.collect(zone: zone) { (_: Int?) in
                page([association(reminder: reminderRecord(), tag: tagRecord())], token: 1)
            }
        }
    }

    @Test func aDifferentZoneOwnerCannotContributeRecords() async {
        let wrong = CKRecord(
            recordType: "CD_TagRecordV1",
            recordID: CKRecord.ID(
                recordName: "wrong",
                zoneID: CKRecordZone.ID(zoneName: zone.zoneName, ownerName: "other")
            )
        )
        await #expect(throws: ReminderSyncError.invalidRecord) {
            _ = try await ICloudReminderSnapshotReader.collect(zone: zone) { (_: Int?) in
                page([wrong], token: 1)
            }
        }
    }

    private func record(_ type: String) -> CKRecord {
        let record = CKRecord(
            recordType: type, recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone)
        )
        record["CD_id"] = UUID().uuidString as NSString
        record["CD_createdAt"] = date as NSDate
        record["CD_updatedAt"] = date as NSDate
        return record
    }

    private func tagRecord() -> CKRecord {
        let record = record("CD_TagRecordV1")
        let name = UUID().uuidString
        record.encryptedValues["CD_name"] = name as NSString
        record.encryptedValues["CD_normalizedName"] = name.lowercased() as NSString
        record["CD_normalizationVersion"] = TagLimits.normalizationVersion as NSString
        return record
    }

    private func reminderRecord() -> CKRecord {
        let record = record("CD_ReminderRecordV1")
        record.encryptedValues["CD_title"] = "Legacy" as NSString
        record.encryptedValues["CD_scheduleData"] = Data() as NSData
        record["CD_enabled"] = NSNumber(value: true)
        return record
    }

    private func association(reminder: CKRecord, tag: CKRecord) -> CKRecord {
        let record = record("CDMR")
        record["CD_entityNames"] = "ReminderRecordV1:TagRecordV1" as NSString
        record["CD_relationships"] = "tags:reminders" as NSString
        let names = [reminder.recordID.recordName, tag.recordID.recordName].joined(separator: ":")
        record["CD_recordNames"] = names as NSString
        return record
    }

    private func page(
        _ records: [CKRecord], deletions: [CKRecord.ID] = [], token: Int, more: Bool = false
    ) -> SyncZonePage<Int> {
        SyncZonePage(
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, $0) }),
            deletions: deletions, token: token, moreComing: more
        )
    }
}
