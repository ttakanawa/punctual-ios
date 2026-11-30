import CloudKit
import Foundation
import NotificationManagerApplication
import NotificationManagerDomain
import SwiftData
import Testing

@testable import NotificationManagerPersistence

@Suite struct RetainedReminderRepositoryTests {
    private let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
    private let accountA = "container/development/account-a"
    private let accountB = "container/development/account-b"

    @Test func unknownOriginRequiresConsentAndRefusalPersistsAcrossLaunch() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let saved = try await fixture.repository.save(mutation())
        #expect(try await !fixture.repository.checkAccount(accountA))
        #expect(await fixture.repository.status().phase == .confirmationRequired)
        #expect(await fixture.repository.comparisons().isEmpty)
        try await fixture.repository.confirmAccount(false)
        let reopened = try RetainedReminderRepository(url: fixture.url)
        #expect(await !reopened.status().isEnabled)
        #expect(try await !reopened.checkAccount(accountA))
        #expect(try await reopened.reminder(id: saved.id) == saved)
    }

    @Test func offlineIdentityDoesNotImplySwitchOrGrantUploadConsent() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        #expect(try await fixture.repository.checkAccount(accountA))
        let saved = try await fixture.repository.save(mutation())
        #expect(try await !fixture.repository.checkAccount(nil))
        #expect(await fixture.repository.status().phase == .unavailable)
        #expect(try await fixture.repository.reminder(id: saved.id) == saved)
        #expect(try await fixture.repository.checkAccount(accountA))
        #expect(try await !fixture.repository.checkAccount(accountB))
        #expect(await fixture.repository.status().phase == .confirmationRequired)
    }

    @Test func globalAndIndividualFutureCustomizationSurviveMetadataEditsAndRestart() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        try await fixture.repository.setSyncEnabled(false)
        let saved = try await fixture.repository.save(mutation())
        let future = Data(#"{ "schemaVersion":700, "unknown":{"keep":true} }"#.utf8)
        try await fixture.repository.saveGlobalDisplayCustomizationData(future)
        _ = try await fixture.repository.saveDisplayCustomizationData(future, reminderID: saved.id)
        let edited = try await fixture.repository.save(
            mutation(
                id: saved.id, title: "New title", command: .updateMetadataPreservingCurrentSchedule)
        )
        #expect(edited.displayCustomization == nil)
        #expect(edited.displayCustomizationData == future)
        let reopened = try RetainedReminderRepository(url: fixture.url)
        #expect(await reopened.globalDisplayCustomizationData() == future)
        #expect(try await reopened.reminder(id: saved.id)?.displayCustomizationData == future)
    }

    @Test @MainActor func migrationPreservesUUIDRelationshipsCorruptBytesAndOriginalStore()
        async throws
    {
        let container = try ModelContainerFactory.inMemory()
        let context = ModelContext(container)
        let tag = TagRecordV1(
            id: UUID(), name: "Tag", normalizedName: "tag",
            normalizationVersion: TagLimits.normalizationVersion, createdAt: timestamp,
            updatedAt: timestamp)
        context.insert(tag)
        let raw = Data([0, 255, 2, 254])
        let record = ReminderRecordV1(
            id: UUID(), title: "Legacy", notes: nil, urlString: nil, enabled: true,
            scheduleData: raw, createdAt: timestamp, updatedAt: timestamp, tags: [tag])
        context.insert(record)
        try context.save()
        let fixture = try fixture(legacy: RetainedLegacySnapshot(container: container))
        defer { fixture.clean() }
        let snapshot = try #require(await fixture.repository.reminder(id: record.id))
        #expect(snapshot.tagIDs == [tag.id])
        #expect(RetainedReminderValue(snapshot).scheduleData == raw)
        #expect(try await !fixture.repository.checkAccount(accountA))
        #expect(try context.fetch(FetchDescriptor<ReminderRecordV1>()).count == 1)
        let reopened = try RetainedReminderRepository(
            url: fixture.url, legacy: RetainedLegacySnapshot(container: container))
        #expect(try await reopened.fetchCompleteSnapshot().reminders.count == 1)
        #expect(await reopened.comparisons().isEmpty)
    }

    @Test func corruptArchiveIsNeverReplacedWithAnEmptyStore() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([255, 0, 1])
        try bytes.write(to: url)
        #expect(throws: (any Error).self) { try RetainedReminderRepository(url: url) }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func failedLocalWriteDoesNotReleaseUnsavedMutation() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        try await fixture.repository.setSyncEnabled(false)
        let saved = try await fixture.repository.save(mutation())
        try FileManager.default.removeItem(at: fixture.url)
        try FileManager.default.createDirectory(at: fixture.url, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            try await fixture.repository.save(
                mutation(
                    id: saved.id, title: "Unsaved",
                    command: .updateMetadataPreservingCurrentSchedule))
        }
        #expect(try await fixture.repository.reminder(id: saved.id) == saved)
    }

    @Test func sharedProductionOpenSerializesMultipleScenes() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let first = try RetainedReminderRepository.open(url: fixture.url)
        let second = try RetainedReminderRepository.open(url: fixture.url)
        #expect(first === second)
        try await first.setSyncEnabled(false)
        let saved = try await first.save(mutation())
        #expect(try await second.reminder(id: saved.id) == saved)
    }

    @Test func legacyCloudImporterReadsCDMRAndEncryptedAssetContents() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        #expect(try await fixture.repository.checkAccount(accountA))
        let id = UUID()
        let tagID = UUID()
        let raw = Data([255, 254, 0, 1])
        let reminder = LegacyCloudRecord(
            name: "reminder", type: "CD_ReminderRecordV1",
            fields: [
                "CD_id": .string(id.uuidString), "CD_title": .string("Cloud legacy"),
                "CD_enabled": .number(1),
                "CD_scheduleData_ckAsset": .data(raw), "CD_createdAt": .date(timestamp),
                "CD_updatedAt": .date(timestamp)
            ])
        let tag = LegacyCloudRecord(
            name: "tag", type: "CD_TagRecordV1",
            fields: [
                "CD_id": .string(tagID.uuidString), "CD_name": .string("Tag"),
                "CD_normalizedName": .string("tag"),
                "CD_normalizationVersion": .string(TagLimits.normalizationVersion),
                "CD_createdAt": .date(timestamp), "CD_updatedAt": .date(timestamp)
            ])
        let relation = LegacyCloudRecord(
            name: "relation", type: "CDMR", fields: ["CD_recordNames": .string("reminder:tag")])
        let backup = LegacyCloudBackup(
            accountDigest: "test", revisions: [], records: [reminder, tag, relation])
        try await fixture.repository.saveLegacyCandidates(account: accountA, backup: backup)
        _ = try await fixture.repository.receiveCloud([:], account: accountA, zoneExists: false)
        #expect(try await fixture.repository.reminder(id: id) == nil)
        let comparisons = await fixture.repository.comparisons()
        #expect(comparisons.first?.localTagName == nil)
        #expect(comparisons.first?.cloudTagName == "Tag")
        let value = try #require(comparisons.last?.cloudReminder)
        #expect(value.tagIDs == [tagID])
        #expect(value.scheduleData == raw)
        let saved = try Data(contentsOf: fixture.url.appendingPathExtension("legacy-test.json"))
        #expect(
            try JSONDecoder().decode(LegacyCloudBackup.self, from: saved).records == backup.records)
        let ckRecord = CKRecord(recordType: "CD_ReminderRecordV1")
        ckRecord.encryptedValues["CD_title"] = "Private"
        ckRecord["CD_scheduleData"] = raw
        let portable = try LegacyCloudRecord(record: ckRecord)
        #expect(portable.string("title") == "Private")
        #expect(portable.bytes("scheduleData") == raw)
    }

    @Test func resumeComparesFieldsAndKeepsChoicesAndLocalValuesAcrossRestart() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        let original = try await repository.save(mutation(title: "Local title"))
        let key = "reminder/\(original.id.uuidString)"
        let remote = try cloud(original, title: "Cloud title", hour: 15, tag: "server-1")
        try await repository.setSyncEnabled(false)
        try await repository.setSyncEnabled(true)
        #expect(try await repository.checkAccount(accountA))
        #expect(
            try await repository.receiveCloud([key: remote], account: accountA, zoneExists: true)
                .isEmpty)
        #expect(try await repository.reminder(id: original.id) == original)
        let first = try #require(await repository.comparisons().first)
        #expect(first.fields == [.title, .time])
        try await repository.select(.local, field: .title, comparisonID: first.id)

        let reopened = try RetainedReminderRepository(url: fixture.url)
        #expect(try await reopened.checkAccount(accountA))
        _ = try await reopened.receiveCloud([key: remote], account: accountA, zoneExists: true)
        let comparison = try #require(await reopened.comparisons().first)
        #expect(comparison.choices == [.title: .local])
        try await reopened.confirm(
            comparison, choices: [.title: .local, .time: .cloud], account: accountA,
            verifiedCloud: remote
        )
        let result = try #require(await reopened.reminder(id: original.id))
        #expect(result.title == "Local title")
        #expect(RetainedReminderValue(result).scheduleDefinition?.source.hour == 15)
        #expect(await reopened.comparisons().isEmpty)
        let pending = try await reopened.receiveCloud(
            [key: remote], account: accountA, zoneExists: true)
        #expect(pending[key]?.expectedRemote == "server-1")
        let received = RemoteCurrent(
            value: .reminder(RetainedReminderValue(result)), changeTag: "saved")
        #expect(
            try await reopened.receiveCloud([key: received], account: accountA, zoneExists: true)
                .isEmpty)
        #expect(await reopened.comparisons().isEmpty)
    }

    @Test func normalSyncSendsNewLocalValuesAndAcceptsKnownRemoteEdits() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        _ = try await repository.receiveCloud([:], account: accountA, zoneExists: false)
        let saved = try await repository.save(mutation())
        let key = "reminder/\(saved.id.uuidString)"
        let pending = try await repository.receiveCloud([:], account: accountA, zoneExists: false)
        let intent = try #require(pending[key])
        #expect(intent.expectedRemote == nil)
        let ack = RemoteCurrent(value: intent.value, changeTag: "saved")
        try await repository.acknowledge(intent, key: key, remote: ack, account: accountA)
        let updated = try cloud(saved, title: "Updated on second device", hour: 12, tag: "remote-2")
        let intents = try await repository.receiveCloud(
            [key: updated], account: accountA, zoneExists: true)
        #expect(intents.isEmpty)
        #expect(await repository.comparisons().isEmpty)
        #expect(try await repository.reminder(id: saved.id)?.title == "Updated on second device")
    }

    @Test func changedServerTagDoesNotResendAConfirmedIntentOrLoseNewerLocalEdit() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        let saved = try await repository.save(mutation())
        let key = "reminder/\(saved.id.uuidString)"
        let original = try cloud(saved, title: "Remote title", hour: 14, tag: "original")
        _ = try await repository.receiveCloud([key: original], account: accountA, zoneExists: true)
        let comparison = try #require(await repository.comparisons().first)
        try await repository.confirm(
            comparison, choices: [.title: .local, .time: .cloud], account: accountA,
            verifiedCloud: original
        )
        _ = try await repository.save(
            mutation(
                id: saved.id, title: "Edited again",
                command: .updateMetadataPreservingCurrentSchedule
            ))
        let changed = try cloud(saved, title: "Concurrent remote update", hour: 14, tag: "new tag")
        let intents = try await repository.receiveCloud(
            [key: changed], account: accountA, zoneExists: true)
        #expect(intents.isEmpty)
        let fresh = try #require(await repository.comparisons().first)
        #expect(fresh.localReminder?.title == "Edited again")
        #expect(fresh.cloudReminder?.title == "Concurrent remote update")
        #expect(fresh.choices.isEmpty)
        #expect(try await repository.reminder(id: saved.id)?.title == "Edited again")
        _ = try await repository.checkAccount(accountB)
        #expect(await repository.comparisons().isEmpty)
        await #expect(throws: RetainedStoreError.staleAccount) {
            _ = try await repository.receiveCloud(
                [key: changed], account: accountA, zoneExists: true)
        }
    }

    @Test func confirmingReminderNeverAppliesSharedDifferences() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        let tagID = UUID()
        let tag = try await repository.saveTag(
            .init(
                id: tagID, name: "Local tag", normalizedName: "local tag",
                normalizationVersion: TagLimits.normalizationVersion,
                createdAt: timestamp, updatedAt: timestamp, command: .create
            ))
        let saved = try await repository.save(mutation(tagIDs: [tagID]))
        let key = "reminder/\(saved.id.uuidString)"
        let cloudTag = TagSnapshot(
            id: tagID, name: "Cloud tag", normalizedName: "cloud tag",
            normalizationVersion: tag.normalizationVersion,
            createdAt: timestamp, updatedAt: timestamp
        )
        let display = Data([42])
        try await repository.saveGlobalDisplayCustomizationData(display)
        let remote = try cloud(saved, title: "Cloud title", hour: 12, tag: "reminder")
        _ = try await repository.receiveCloud(
            [
                key: remote,
                "tag/\(tagID.uuidString)": .init(value: .tag(.init(cloudTag)), changeTag: "tag"),
                "customization/global": .init(value: .customization(Data([7])), changeTag: "global")
            ], account: accountA, zoneExists: true)
        let diff = try #require(await repository.comparisons().first(where: { $0.key == key }))
        try await repository.confirm(
            diff, choices: [.title: .cloud], account: accountA, verifiedCloud: remote)
        #expect(try await repository.reminder(id: saved.id)?.title == "Cloud title")
        #expect(try await repository.fetchCompleteSnapshot().tags == [tag])
        #expect(await repository.globalDisplayCustomizationData() == display)
    }

    @Test func missingCloudRecordCanBeSkippedWithoutRemovingLocalCopy() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        let saved = try await repository.save(mutation())
        let key = "reminder/\(saved.id.uuidString)"
        let remote = RemoteCurrent(
            value: .reminder(RetainedReminderValue(saved)), changeTag: "agreed")
        _ = try await repository.receiveCloud([key: remote], account: accountA, zoneExists: true)
        #expect(
            try await repository.receiveCloud([:], account: accountA, zoneExists: false).isEmpty)
        let diff = try #require(await repository.comparisons().first)
        #expect(diff.fields == [.presence])
        #expect(diff.presence(.cloud) == .missing)
        try await repository.confirm(
            diff, choices: [.presence: .cloud], account: accountA, verifiedCloud: nil)
        #expect(try await repository.reminder(id: saved.id) == saved)
        #expect(
            try await repository.receiveCloud([:], account: accountA, zoneExists: false).isEmpty)
        #expect(await repository.comparisons().isEmpty)
    }

    @Test func deletionAndConcurrentEditsRequireFreshExplicitChoice() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let repository = fixture.repository
        #expect(try await repository.checkAccount(accountA))
        let saved = try await repository.save(mutation())
        let key = "reminder/\(saved.id.uuidString)"
        let remote = RemoteCurrent(
            value: .reminder(RetainedReminderValue(saved)), changeTag: "agreed")
        _ = try await repository.receiveCloud([key: remote], account: accountA, zoneExists: true)
        _ = try await repository.save(
            mutation(
                id: saved.id, title: "First edit", command: .updateMetadataPreservingCurrentSchedule
            ))
        let deletion = RemoteCurrent(value: .deleted, changeTag: "deletion")
        _ = try await repository.receiveCloud([key: deletion], account: accountA, zoneExists: true)
        let beforeEdit = try #require(await repository.comparisons().first)
        #expect(beforeEdit.presence(.cloud) == .deleted)
        _ = try await repository.save(
            mutation(
                id: saved.id, title: "Second edit",
                command: .updateMetadataPreservingCurrentSchedule))
        await #expect(throws: RetainedStoreError.staleComparison) {
            try await repository.confirm(
                beforeEdit, choices: [.presence: .cloud], account: accountA, verifiedCloud: deletion
            )
        }
        let beforeRemoteUpdate = try #require(await repository.comparisons().first)
        await #expect(throws: RetainedStoreError.staleComparison) {
            try await repository.confirm(
                beforeRemoteUpdate, choices: [.presence: .cloud], account: accountA,
                verifiedCloud: remote)
        }
        #expect(try await repository.reminder(id: saved.id)?.title == "Second edit")
        try await repository.confirm(
            beforeRemoteUpdate, choices: [.presence: .cloud], account: accountA,
            verifiedCloud: deletion)
        #expect(try await repository.reminder(id: saved.id) == nil)
    }

    @Test func legacyArchiveKeepsVisibleHeadAndExposesUnsentAlternate() async throws {
        let fixture = try fixture()
        defer { fixture.clean() }
        let id = UUID()
        let saved = try await fixture.repository.save(
            mutation(id: id, title: "Visible local value"))
        let key = "reminder/\(id.uuidString)"
        let alternate = try cloud(saved, title: "Unsent edit", hour: 16, tag: "old")
        let visibleID = try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let old = [
            RetainedCloudRevision(
                id: visibleID, entityKey: key,
                payload: try RetainedCoding.encode(RetainedReminderValue(saved))),
            RetainedCloudRevision(
                entityKey: key,
                payload: try RetainedCoding.encode(#require(alternate.value.reminder)))
        ]
        let archive = RetainedArchive(
            revisions: Dictionary(uniqueKeysWithValues: old.map { ($0.id.uuidString, $0) }),
            syncPreference: .off, acceptedAccount: accountA
        )
        let oldURL = fixture.url.appendingPathExtension("v1")
        let data = try RetainedCoding.encode(archive)
        try data.write(to: oldURL)
        let currentURL = fixture.url.appendingPathExtension("v2")
        let migrated = try RetainedReminderRepository(url: currentURL, previousURL: oldURL)
        #expect(await !migrated.status().isEnabled)
        #expect(try await migrated.reminder(id: id) == saved)
        try await migrated.setSyncEnabled(true)
        #expect(try await migrated.checkAccount(accountA))
        _ = try await migrated.receiveCloud([:], account: accountA, zoneExists: false)
        let comparison = try #require(await migrated.comparisons().first)
        #expect(comparison.isLegacy)
        #expect(comparison.cloudReminder?.title == "Unsent edit")
        #expect(try Data(contentsOf: oldURL) == data)
    }

    @Test func incompatibleScheduleChoicesAreRejectedAndOpaqueBytesRemainSelectable() throws {
        let id = UUID()
        let earlier = ScheduleDefinition(
            source: .init(
                year: 2030, month: 5, day: 1, hour: 9, minute: 0, timeZoneIdentifier: "Asia/Tokyo"),
            rule: .daily(interval: 1), end: .onDate(.init(year: 2030, month: 5, day: 2)), early: nil
        )
        let later = ScheduleDefinition(
            source: .init(
                year: 2030, month: 5, day: 3, hour: 9, minute: 0, timeZoneIdentifier: "Asia/Tokyo"),
            rule: .daily(interval: 1), end: .onDate(.init(year: 2030, month: 5, day: 4)), early: nil
        )
        var lhs = opaqueValue(
            schedule: try SchedulePayloadCodec().encodeCurrent(earlier).data, id: id)
        var rhs = opaqueValue(
            schedule: try SchedulePayloadCodec().encodeCurrent(later).data, id: id)
        #expect(throws: (any Error).self) { try lhs.merged(with: rhs, choices: [.date: .cloud]) }
        lhs.scheduleData = Data([254, 1, 2])
        rhs.scheduleData = Data([255, 3, 4])
        #expect(lhs.comparisonFields(with: rhs) == [.schedule])
        #expect(
            try lhs.merged(with: rhs, choices: [.schedule: .cloud]).scheduleData == rhs.scheduleData
        )
    }

    private func cloud(_ base: ReminderSnapshot, title: String, hour: Int, tag: String) throws
        -> RemoteCurrent
    {
        var value = RetainedReminderValue(base)
        value.title = title
        let schedule = ScheduleDefinition(
            source: .init(
                year: 2030, month: 1, day: 2, hour: hour, minute: 0,
                timeZoneIdentifier: "Asia/Tokyo"),
            rule: .none, end: .never, early: nil
        )
        value.scheduleData = try SchedulePayloadCodec().encodeCurrent(schedule).data
        return .init(value: .reminder(value), changeTag: tag)
    }

    private func mutation(
        id: UUID = UUID(), title: String = "Reminder", tagIDs: Set<UUID> = [],
        command: ReminderMutationCommand? = nil
    ) throws -> EncodedReminderMutation {
        let schedule = ScheduleDefinition(
            source: SourceWallClock(
                year: 2030, month: 1, day: 2, hour: 12, minute: 0, timeZoneIdentifier: "Asia/Tokyo"),
            rule: .none, end: .never, early: nil)
        return EncodedReminderMutation(
            id: id, title: title, notes: nil, urlString: nil, enabled: true, tagIDs: tagIDs,
            createdAt: timestamp, updatedAt: timestamp,
            command: try command
                ?? .create(scheduleData: SchedulePayloadCodec().encodeCurrent(schedule).data)
        )
    }

    private func opaqueValue(schedule: Data, id: UUID) -> RetainedReminderValue {
        RetainedReminderValue(
            ReminderSnapshot(
                id: id, title: "Opaque", notes: nil, urlString: nil, enabled: true,
                schedule: SchedulePayloadCodec().decode(schedule), tagIDs: [], createdAt: timestamp,
                updatedAt: timestamp
            ))
    }

    private func fixture(legacy: RetainedLegacySnapshot? = nil) throws -> RetainedTestFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "retained-tests-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("archive.json")
        return RetainedTestFixture(
            directory: directory, url: url,
            repository: try RetainedReminderRepository(url: url, legacy: legacy))
    }
}

private struct RetainedTestFixture {
    let directory: URL
    let url: URL
    let repository: RetainedReminderRepository
    func clean() { try? FileManager.default.removeItem(at: directory) }
}
