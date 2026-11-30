import CloudKit
import CryptoKit
import Foundation
import Network

public actor RetainedCloudSyncService {
    public static let zoneName = "PunctualCurrentV1"
    private static let legacyRevisionZone = "PunctualRetainedV1"
    private static let legacyCoreDataZone = "com.apple.coredata.cloudkit.zone"
    private let repository: RetainedReminderRepository
    private let container: CKContainer
    private let accountScope: String
    private let zoneID = CKRecordZone.ID(zoneName: zoneName)
    private let networkMonitor = NWPathMonitor()
    private var observation: Task<Void, Never>?
    private var subscribedAccount: String?
    private var generation: UInt64 = 0
    private var busy = false
    private var refreshRequested = false

    public init(
        repository: RetainedReminderRepository, container: CKContainer, accountScope: String
    ) {
        self.repository = repository
        self.container = container
        self.accountScope = accountScope
    }

    public func start() async {
        if observation == nil {
            networkMonitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied else { return }
                Task { await self?.refresh() }
            }
            networkMonitor.start(queue: DispatchQueue(label: "org.tknw.punctual.cloud-network"))
            observation = Task { [weak self, repository] in
                var stamp = await repository.localChangeStamp
                for await _ in await repository.changes() {
                    guard let self, !Task.isCancelled else { return }
                    let latest = await repository.localChangeStamp
                    guard stamp != latest else { continue }
                    stamp = latest
                    await self.refresh()
                }
            }
        }
        await refresh()
    }

    public func setEnabled(_ enabled: Bool) async throws {
        generation &+= 1
        try await repository.setSyncEnabled(enabled)
        if enabled { await refresh() }
    }

    public func confirmAccount(_ accepted: Bool) async throws {
        generation &+= 1
        try await repository.confirmAccount(accepted)
        if accepted { await refresh() }
    }

    public func suspendForAccountChange() async {
        generation &+= 1
        subscribedAccount = nil
        _ = try? await repository.checkAccount(nil)
        await refresh()
    }

    public func confirm(
        _ comparison: SyncComparison, choices: [SyncField: SyncChoice]
    ) async throws {
        guard !busy, let account = await repository.account(), !busy else {
            throw RetainedStoreError.staleComparison
        }
        busy = true
        let attempt = generation
        do {
            let database = container.privateCloudDatabase
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            let id = CKRecord.ID(recordName: comparison.key, zoneID: zoneID)
            let remote: RemoteCurrent?
            do {
                remote = try CurrentCloudRecord.decode(await database.record(for: id))
            } catch let error as CKError where Self.isAbsence(error) {
                remote = nil
            }
            if remote == nil {
                let expectedZone = await repository.accountState(account).zonePresent
                let zones = try await database.allRecordZones()
                guard expectedZone == zones.contains(where: { $0.zoneID == zoneID }) else {
                    throw RetainedStoreError.staleComparison
                }
            }
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            try await repository.confirm(
                comparison, choices: choices, account: account, verifiedCloud: remote)
        } catch {
            finishOperation()
            if error as? RetainedStoreError == .staleComparison { await refresh() }
            throw error
        }
        finishOperation()
        await refresh()
    }

    public func refresh() async {
        guard !busy else {
            refreshRequested = true
            return
        }
        busy = true
        defer { finishOperation() }
        let attempt = generation
        do {
            guard await repository.status().isEnabled, attempt == generation else { return }
            guard let account = try await verifiedAccount() else {
                guard attempt == generation else { return }
                _ = try await repository.checkAccount(nil)
                return
            }
            guard attempt == generation, try await repository.checkAccount(account) else { return }
            let database = container.privateCloudDatabase
            let zones = try await database.allRecordZones()
            let zoneExists = zones.contains { $0.zoneID == zoneID }
            if !zoneExists { subscribedAccount = nil }
            let state = await repository.accountState(account)
            if !state.legacyCaptured {
                let backup = try await captureLegacy(account: account, zones: zones)
                try await verify(account: account, attempt: attempt)
                try requireGeneration(attempt)
                try await repository.saveLegacyCandidates(account: account, backup: backup)
            }
            var records: [CKRecord.ID: CKRecord] = [:]
            if zoneExists { records = try await fetchZone(zoneID) }
            let remote = try Dictionary(
                uniqueKeysWithValues: records.values.map {
                    ($0.recordID.recordName, try CurrentCloudRecord.decode($0))
                })
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            try await repository.discardEqualLegacyCandidates(account: account)
            let intents = try await repository.receiveCloud(
                remote, account: account, zoneExists: zoneExists)
            try await send(
                intents, records: records, zoneExists: zoneExists, account: account,
                attempt: attempt)
            if zoneExists || !intents.isEmpty {
                try await subscribe(account: account, attempt: attempt)
            }
        } catch let error as CKError where Self.shouldRefetch(error) {
            if attempt == generation {
                await repository.markSyncFailed()
                refreshRequested = true
            }
        } catch {
            if attempt == generation { await repository.markSyncFailed() }
        }
    }

    private func send(
        _ intents: [String: CurrentIntent], records: [CKRecord.ID: CKRecord],
        zoneExists: Bool, account: String, attempt: UInt64
    ) async throws {
        let database = container.privateCloudDatabase
        if !zoneExists && !intents.isEmpty {
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
        }
        for key in intents.keys.sorted(by: RetainedReminderRepository.syncOrder) {
            guard let intent = intents[key] else { continue }
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            let id = CKRecord.ID(recordName: key, zoneID: zoneID)
            let record =
                records[id] ?? CKRecord(recordType: CurrentCloudRecord.recordType, recordID: id)
            guard record.recordChangeTag == intent.expectedRemote else {
                throw RetainedStoreError.staleComparison
            }
            CurrentCloudRecord.apply(intent.value, to: record)
            let result = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged,
                atomically: true
            )
            guard let saved = try result.saveResults[id]?.get() else {
                throw RetainedStoreError.invalidRevision
            }
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            try await repository.acknowledge(
                intent, key: key, remote: CurrentCloudRecord.decode(saved), account: account
            )
        }
    }

    private static func isAbsence(_ error: CKError) -> Bool {
        error.code == .unknownItem || error.code == .zoneNotFound
    }

    private static func shouldRefetch(_ error: CKError) -> Bool {
        error.code == .serverRecordChanged || error.code == .zoneNotFound
    }

    private func subscribe(account: String, attempt: UInt64) async throws {
        let database = container.privateCloudDatabase
        if subscribedAccount != account {
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            let subscription = CKRecordZoneSubscription(
                zoneID: zoneID, subscriptionID: Self.zoneName)
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            _ = try await database.save(subscription)
            try await verify(account: account, attempt: attempt)
            try requireGeneration(attempt)
            subscribedAccount = account
        }
    }

    private func finishOperation() {
        busy = false
        if refreshRequested {
            refreshRequested = false
            Task { await refresh() }
        }
    }

    private func requireGeneration(_ attempt: UInt64) throws {
        guard attempt == generation else { throw RetainedStoreError.staleAccount }
    }

    private func verifiedAccount() async throws -> String? {
        guard try await container.accountStatus() == .available else { return nil }
        let user = try await container.userRecordID()
        return "\(accountScope)/\(user.recordName)"
    }

    private func verify(account: String, attempt: UInt64) async throws {
        guard attempt == generation, try await verifiedAccount() == account,
            attempt == generation, await repository.account() == account, attempt == generation
        else { throw RetainedStoreError.staleAccount }
    }

    private func fetchZone(_ zone: CKRecordZone.ID) async throws -> [CKRecord.ID: CKRecord] {
        let database = container.privateCloudDatabase
        var records: [CKRecord.ID: CKRecord] = [:]
        var token: CKServerChangeToken?
        var more = true
        while more {
            let page = try await database.recordZoneChanges(inZoneWith: zone, since: token)
            for (id, change) in page.modificationResultsByID {
                records[id] = try change.get().record
            }
            for deletion in page.deletions { records[deletion.recordID] = nil }
            token = page.changeToken
            more = page.moreComing
        }
        return records
    }

    private func captureLegacy(
        account: String, zones: [CKRecordZone]
    ) async throws -> LegacyCloudBackup {
        var revisions: [RetainedCloudRevision] = []
        var records: [LegacyCloudRecord] = []
        for zone in zones {
            switch zone.zoneID.zoneName {
            case Self.legacyRevisionZone:
                for record in try await fetchZone(zone.zoneID).values {
                    guard record.recordType == "PunctualRevisionV1",
                        let data = record.encryptedValues["payload"] as? Data
                    else { throw RetainedStoreError.invalidRevision }
                    let revision = try JSONDecoder().decode(RetainedCloudRevision.self, from: data)
                    guard revision.id.uuidString == record.recordID.recordName else {
                        throw RetainedStoreError.invalidRevision
                    }
                    revisions.append(revision)
                }
            case Self.legacyCoreDataZone:
                records += try await fetchZone(zone.zoneID).values.map(LegacyCloudRecord.init)
            default: break
            }
        }
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }
            .joined()
        return LegacyCloudBackup(accountDigest: digest, revisions: revisions, records: records)
    }
}
