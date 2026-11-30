import Foundation
import NotificationManagerApplication
import NotificationManagerDomain

extension RetainedReminderRepository {
    func accountState(_ account: String) -> CurrentAccountState {
        archive.accounts[account] ?? CurrentAccountState()
    }

    func markSyncFailed() {
        guard currentAccount != nil || phase == .checking else { return }
        hasFreshCloud = false
        phase = .failed
        notify()
    }

    /// Used only after the last page and the account have been verified.
    func receiveCloud(
        _ remote: [String: RemoteCurrent], account: String, zoneExists: Bool
    ) throws -> [String: CurrentIntent] {
        guard currentAccount == account else { throw RetainedStoreError.staleAccount }
        var next = archive
        var state = accountState(account)
        if !zoneExists && state.zonePresent {
            state.reviewAll = true
            state.intents = [:]
        }
        state.zonePresent = zoneExists
        state.zoneSeen = state.zoneSeen || zoneExists
        state.fetched = remote
        let keys = Set(next.values.keys).union(remote.keys).union(state.intents.keys)
        var unresolved: Set<String> = []
        let hasLegacy = !next.legacy.isEmpty || !state.legacy.isEmpty
        for key in keys.sorted(by: Self.syncOrder) {
            let local = next.values[key]
            let cloud = remote[key]
            let versions = SyncVersions(local: local?.version, remote: cloud?.changeTag)
            if let intent = state.intents[key] {
                if CurrentValue.equivalent(intent.value, cloud?.value) {
                    state.baseline[key] = cloud?.value
                    state.intents[key] = nil
                } else if intent.expectedRemote == cloud?.changeTag
                    && intent.localVersion == local?.version
                {
                    continue
                } else {
                    state.reviewAll = true
                    state.intents[key] = nil
                }
            }
            if CurrentValue.equivalent(local?.value, cloud?.value) {
                state.baseline[key] = cloud?.value
                state.skipped[key] = nil
                continue
            }
            if state.skipped[key] == versions { continue }
            unresolved.insert(key)
        }

        if !hasLegacy {
            applyUncontestedChanges(unresolved: &unresolved, state: &state, next: &next)
        }

        if unresolved.isEmpty && !hasLegacy { state.reviewAll = false }
        next.accounts[account] = state
        phase = .syncing
        hasFreshCloud = true
        try commit(next)
        notify()
        return hasLegacy ? [:] : state.intents
    }

    private func applyUncontestedChanges(
        unresolved: inout Set<String>, state: inout CurrentAccountState, next: inout CurrentArchive
    ) {
        guard !state.reviewAll else { return }
        for key in unresolved.sorted(by: Self.syncOrder) {
            let entry = next.values[key]
            let local = entry?.value
            let cloud = state.fetched[key]?.value
            let baseline = state.baseline[key]
            // Missing after an agreement is ambiguous (for example, an external
            // physical deletion). A tombstone is positive evidence of deletion.
            if let entry, CurrentValue.equivalent(cloud, baseline) {
                if cloud == nil && state.zoneSeen && !state.zonePresent { continue }
                guard (try? validate(entry.value, key: key, in: next)) != nil else { continue }
                state.intents[key] = .init(
                    value: entry.value, expectedRemote: state.fetched[key]?.changeTag,
                    localVersion: entry.version
                )
                unresolved.remove(key)
            } else if let cloud, CurrentValue.equivalent(local, baseline) {
                guard (try? validate(cloud, key: key, in: next)) != nil else { continue }
                put(to: &next, entityKey: key, value: cloud)
                state.baseline[key] = cloud
                unresolved.remove(key)
            }
        }
    }

    func saveLegacyCandidates(
        account: String, backup: LegacyCloudBackup
    ) throws {
        guard currentAccount == account else { throw RetainedStoreError.staleAccount }
        var next = archive
        var state = accountState(account)
        guard !state.legacyCaptured else { return }
        try Self.write(
            backup, to: url.appendingPathExtension("legacy-" + backup.accountDigest + ".json"))

        state.legacy = try backup.candidates()
        state.legacyCaptured = true
        state.reviewAll = true
        next.accounts[account] = state
        try commit(next)
    }

    public func comparisons() -> [SyncComparison] {
        guard let account = currentAccount, hasFreshCloud else { return [] }
        let state = accountState(account)
        let legacy = (archive.legacy + state.legacy).filter {
            !CurrentValue.equivalent(archive.values[$0.key]?.value, $0.value)
        }
        let pending: [(String, LegacyCandidate?)]
        if archive.legacy.isEmpty && state.legacy.isEmpty {
            pending = Set(archive.values.keys).union(state.fetched.keys).sorted(by: Self.syncOrder)
                .map { ($0, nil) }
        } else {
            pending = legacy.sorted {
                $0.key == $1.key
                    ? $0.id.uuidString < $1.id.uuidString : Self.syncOrder($0.key, $1.key)
            }.map { ($0.key, $0) }
        }
        let localTags = Self.tagNames(archive.values.values.map(\.value))
        let cloudTags = Self.tagNames(state.fetched.values.map(\.value) + legacy.map(\.value))
        let comparisons: [SyncComparison] = pending.compactMap { key, legacy in
            let local = archive.values[key]
            let fetched = state.fetched[key]
            let cloud = legacy?.value ?? fetched?.value
            let versions = SyncVersions(local: local?.version, remote: fetched?.changeTag)
            guard !CurrentValue.equivalent(local?.value, cloud),
                legacy != nil || (state.intents[key] == nil && state.skipped[key] != versions)
            else { return nil }
            let id = [
                account, key, legacy?.id.uuidString ?? "",
                versions.local?.uuidString ?? "", versions.remote ?? ""
            ].joined(separator: "|")
            return SyncComparison(
                id: id, key: key, local: local?.value, cloud: cloud, versions: versions,
                legacyID: legacy?.id, choices: archive.selections[id]?.choices ?? [:],
                localTagNames: localTags, cloudTagNames: cloudTags
            )
        }
        let tagDeletions = comparisons.filter {
            $0.key.hasPrefix("tag/") && ($0.local == .deleted || $0.cloud == .deleted)
        }
        return comparisons.filter { !tagDeletions.contains($0) } + tagDeletions
    }

    func discardEqualLegacyCandidates(account: String) throws {
        guard currentAccount == account else { throw RetainedStoreError.staleAccount }
        var next = archive
        next.legacy.removeAll { candidate in
            CurrentValue.equivalent(archive.values[candidate.key]?.value, candidate.value)
        }
        next.accounts[account]?.legacy.removeAll { candidate in
            CurrentValue.equivalent(archive.values[candidate.key]?.value, candidate.value)
        }
        try commit(next)
    }

    public func select(_ side: SyncChoice, field: SyncField, comparisonID: String) throws {
        guard let comparison = comparisons().first(where: { $0.id == comparisonID }),
            comparison.fields.contains(field)
        else { throw RetainedStoreError.staleComparison }
        var next = archive
        var saved = next.selections[comparisonID] ?? .init(id: comparisonID, choices: [:])
        saved.choices[field] = side
        next.selections[comparisonID] = saved
        let activeIDs = Set(comparisons().map(\.id))
        next.selections = next.selections.filter { activeIDs.contains($0.key) }
        try commit(next)
    }

    func confirm(
        _ comparison: SyncComparison, choices: [SyncField: SyncChoice],
        account: String, verifiedCloud: RemoteCurrent?
    ) throws {
        guard currentAccount == account, hasFreshCloud,
            let latest = comparisons().first(where: { $0.id == comparison.id }),
            latest.versions.remote == verifiedCloud?.changeTag
        else { throw RetainedStoreError.staleComparison }
        var next = archive
        var state = accountState(account)
        let value = try latest.result(choices)
        if let value {
            try validate(value, key: latest.key, in: next)
            if !CurrentValue.equivalent(value, next.values[latest.key]?.value) {
                put(to: &next, entityKey: latest.key, value: value)
            }
        }
        if let legacyID = latest.legacyID {
            next.legacy.removeAll { $0.id == legacyID }
            state.legacy.removeAll { $0.id == legacyID }
        }
        if let value, latest.legacyID == nil || verifiedCloud == nil {
            if CurrentValue.equivalent(value, verifiedCloud?.value) {
                state.baseline[latest.key] = verifiedCloud?.value
            } else {
                guard let entry = next.values[latest.key] else {
                    throw RetainedStoreError.staleComparison
                }
                state.intents[latest.key] = .init(
                    value: value, expectedRemote: verifiedCloud?.changeTag,
                    localVersion: entry.version
                )
            }
        } else if value == nil && latest.legacyID == nil {
            // Selecting a missing side skips synchronization of this pair. The local
            // copy is retained, and a version change makes the pair eligible again.
            state.skipped[latest.key] = latest.versions
        }
        next.selections[comparison.id] = nil
        next.accounts[account] = state
        try commit(next)
    }

    func acknowledge(
        _ intent: CurrentIntent, key: String, remote: RemoteCurrent, account: String
    ) throws {
        guard currentAccount == account else { throw RetainedStoreError.staleAccount }
        var next = archive
        var state = accountState(account)
        guard state.intents[key] == intent, CurrentValue.equivalent(remote.value, intent.value)
        else {
            throw RetainedStoreError.staleComparison
        }
        state.intents[key] = nil
        state.baseline[key] = remote.value
        state.fetched[key] = remote
        state.zoneSeen = true
        state.zonePresent = true
        next.accounts[account] = state
        try commit(next)
    }

    private func validate(_ value: CurrentValue, key: String, in archive: CurrentArchive) throws {
        guard value.matches(key) else { throw RetainedStoreError.invalidRevision }
        switch value {
        case .reminder(let value):
            try ReminderAggregateValidator().validate(
                ReminderDraft(
                    id: value.id, title: value.title, notes: value.notes,
                    urlString: value.urlString,
                    enabled: value.enabled, originalScheduleData: value.scheduleData,
                    tagIDs: Set(value.tagIDs), createdAt: value.createdAt,
                    updatedAt: value.updatedAt
                ))
            for id in value.tagIDs where archive.values["tag/\(id.uuidString)"]?.value.tag == nil {
                throw PersistenceError.tagNotFound(id)
            }
        case .tag(let tag):
            guard try TagNameNormalizerV1().normalize(tag.name) == tag.normalizedName,
                tag.normalizationVersion == TagLimits.normalizationVersion
            else { throw RetainedStoreError.invalidRevision }
            guard
                !archive.values.values.contains(where: {
                    guard let other = $0.value.tag, other.id != tag.id else { return false }
                    return TagNameNormalizerV1.trimmedDisplayName(other.name)
                        == TagNameNormalizerV1.trimmedDisplayName(tag.name)
                })
            else { throw TagRepositoryError.duplicateName(tag.name) }
        case .deleted where key.hasPrefix("tag/"):
            // Shared tag deletion is a separate decision and never drops reminder links.
            guard
                !archive.values.values.contains(where: {
                    $0.value.reminder?.tagIDs.contains(where: { key == "tag/\($0.uuidString)" })
                        == true
                })
            else { throw RetainedStoreError.tagInUse }
        case .customization, .deleted: break
        }
    }

    static func syncOrder(_ lhs: String, _ rhs: String) -> Bool {
        // Put shared tag dependencies first. They are confirmed on their own screen.
        let leftTag = lhs.hasPrefix("tag/")
        let rightTag = rhs.hasPrefix("tag/")
        return leftTag == rightTag ? lhs < rhs : leftTag
    }

    private static func tagNames(_ values: [CurrentValue]) -> [UUID: String] {
        Dictionary(
            values.compactMap { $0.tag.map { ($0.id, $0.name) } },
            uniquingKeysWith: { first, _ in first })
    }
}
