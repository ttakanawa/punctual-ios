import CloudKit
import Foundation
import Testing

@testable import NotificationManagerPersistence

@Suite struct RetainedCloudSyncServiceTests {
    @Test func currentRecordsUseTypedFieldsAndTombstonesClearContents() {
        let record = CKRecord(
            recordType: CurrentCloudRecord.recordType,
            recordID: .init(
                recordName: "customization/global",
                zoneID: .init(zoneName: RetainedCloudSyncService.zoneName)
            )
        )
        let bytes = Data([0, 255, 42])
        CurrentCloudRecord.apply(.customization(bytes), to: record)
        #expect(record.encryptedValues["display"] as? Data == bytes)
        #expect(record.encryptedValues["deleted"] as? NSNumber == 0)
        #expect(record.encryptedValues["payload"] == nil)
        CurrentCloudRecord.apply(.deleted, to: record)
        #expect(record.encryptedValues["display"] == nil)
        #expect(record.encryptedValues["deleted"] as? NSNumber == 1)
        #expect(record.recordID.recordName == "customization/global")
    }
}
