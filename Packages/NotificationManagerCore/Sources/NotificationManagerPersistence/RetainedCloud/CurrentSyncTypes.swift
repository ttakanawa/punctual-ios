import Foundation
import NotificationManagerDomain

enum CurrentValue: Codable, Sendable, Equatable {
    case reminder(RetainedReminderValue)
    case tag(RetainedTagValue)
    case customization(Data)
    case deleted

    init(legacy: RetainedCloudRevision) throws {
        guard legacy.schemaVersion == 1 else { throw RetainedStoreError.invalidRevision }
        if let payload = legacy.payload {
            let decoder = JSONDecoder()
            if legacy.entityKey.hasPrefix("reminder/") {
                self = .reminder(try decoder.decode(RetainedReminderValue.self, from: payload))
            } else if legacy.entityKey.hasPrefix("tag/") {
                self = .tag(try decoder.decode(RetainedTagValue.self, from: payload))
            } else {
                self = .customization(payload)
            }
        } else {
            self = .deleted
        }
        guard matches(legacy.entityKey) else { throw RetainedStoreError.invalidRevision }
    }

    func matches(_ key: String) -> Bool {
        switch self {
        case .reminder(let value): key == "reminder/\(value.id.uuidString)"
        case .tag(let value): key == "tag/\(value.id.uuidString)"
        case .customization: key == "customization/global"
        case .deleted:
            key == "customization/global"
                || ["reminder/", "tag/"].contains { prefix in
                    guard key.hasPrefix(prefix),
                        let id = UUID(uuidString: String(key.dropFirst(prefix.count)))
                    else { return false }
                    return key == prefix + id.uuidString
                }
        }
    }

    var reminder: RetainedReminderValue? {
        if case .reminder(let value) = self { return value }
        return nil
    }

    var tag: RetainedTagValue? {
        if case .tag(let value) = self { return value }
        return nil
    }

    var customization: Data? {
        if case .customization(let value) = self { return value }
        return nil
    }

    static func equivalent(_ lhs: Self?, _ rhs: Self?) -> Bool {
        switch (lhs, rhs) {
        case (.reminder(let left), .reminder(let right)):
            return left.comparisonFields(with: right).isEmpty
        case (.tag(let left), .tag(let right)):
            return left.id == right.id && left.name == right.name
                && left.normalizedName == right.normalizedName
                && left.normalizationVersion == right.normalizationVersion
        default: return lhs == rhs
        }
    }
}

struct LocalCurrent: Codable, Sendable, Equatable {
    let value: CurrentValue
    var version = UUID()
}

struct RemoteCurrent: Codable, Sendable, Equatable {
    let value: CurrentValue
    let changeTag: String
}

struct SyncVersions: Codable, Sendable, Equatable {
    let local: UUID?
    let remote: String?
}

struct CurrentIntent: Codable, Sendable, Equatable {
    let value: CurrentValue
    let expectedRemote: String?
    let localVersion: UUID
}

struct CurrentAccountState: Codable, Sendable, Equatable {
    var baseline: [String: CurrentValue] = [:]
    var fetched: [String: RemoteCurrent] = [:]
    var intents: [String: CurrentIntent] = [:]
    var skipped: [String: SyncVersions] = [:]
    var legacy: [LegacyCandidate] = []
    var legacyCaptured = false
    var zoneSeen = false
    var zonePresent = false
    var reviewAll = true
}

struct LegacyCandidate: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let key: String
    let value: CurrentValue
}

struct CurrentArchive: Codable, Sendable, Equatable {
    var schemaVersion = 2
    var values: [String: LocalCurrent] = [:]
    var syncPreference: RetainedSyncPreference = .unspecified
    var acceptedAccount: String?
    var accounts: [String: CurrentAccountState] = [:]
    var legacy: [LegacyCandidate] = []
    var selections: [String: SavedSyncChoices] = [:]

    static func migrate(_ old: RetainedArchive?, sqlite: RetainedLegacySnapshot?) throws -> Self {
        var result = Self()
        result.syncPreference = old?.syncPreference ?? .unspecified
        result.acceptedAccount = old?.acceptedAccount
        var revisions = Array(old?.revisions.values ?? [:].values)
        if old?.legacyImported != true { revisions += sqlite?.revisions ?? [] }
        for (_, heads) in try revisionHeads(revisions) {
            guard let visible = heads.last else { throw RetainedStoreError.invalidRevision }
            let value = try CurrentValue(legacy: visible)
            result.values[visible.entityKey] = LocalCurrent(value: value)
            for alternate in heads.dropLast() {
                let candidate = try CurrentValue(legacy: alternate)
                guard !CurrentValue.equivalent(candidate, value) else { continue }
                result.legacy.append(
                    .init(id: alternate.id, key: alternate.entityKey, value: candidate))
            }
        }
        return result
    }

    static func revisionHeads(
        _ revisions: [RetainedCloudRevision]
    ) throws -> [String: [RetainedCloudRevision]] {
        var records: [UUID: RetainedCloudRevision] = [:]
        for revision in revisions {
            guard revision.schemaVersion == 1, records[revision.id] == nil,
                Set(revision.parents).count == revision.parents.count
            else { throw RetainedStoreError.invalidRevision }
            records[revision.id] = revision
        }
        var childCounts: [UUID: Int] = [:]
        for revision in revisions {
            for parent in revision.parents {
                guard let record = records[parent] else { continue }
                guard record.entityKey == revision.entityKey else {
                    throw RetainedStoreError.invalidRevision
                }
                childCounts[parent, default: 0] += 1
            }
        }
        let heads = revisions.filter { childCounts[$0.id] == nil }
        var walk = heads
        var visited = 0
        while let revision = walk.popLast() {
            visited += 1
            for parent in revision.parents {
                guard let count = childCounts[parent], let record = records[parent] else {
                    continue
                }
                childCounts[parent] = count - 1
                if count == 1 { walk.append(record) }
            }
        }
        guard visited == records.count else { throw RetainedStoreError.invalidRevision }
        return Dictionary(grouping: heads, by: \.entityKey).mapValues {
            $0.sorted { $0.id.uuidString < $1.id.uuidString }
        }
    }
}

public enum SyncChoice: String, Codable, Sendable, Equatable {
    case local, cloud
}

public enum SyncField: String, CaseIterable, Codable, Sendable {
    case presence, title, notes, url, enabled, date, time, timeZone, repeatRule, end, early,
        duration, liveActivity, schedule, tags, display, sharedTag, sharedDisplay
}

struct SavedSyncChoices: Codable, Sendable, Equatable {
    let id: String
    var choices: [SyncField: SyncChoice]
}

public enum SyncPresence: Sendable, Equatable {
    case missing, deleted, present
}

public struct SyncComparison: Equatable, Sendable, Identifiable {
    public let id: String
    public let key: String
    let local: CurrentValue?
    let cloud: CurrentValue?
    let versions: SyncVersions
    let legacyID: UUID?
    public let choices: [SyncField: SyncChoice]
    public let localTagNames: [UUID: String]
    public let cloudTagNames: [UUID: String]

    public var isLegacy: Bool { legacyID != nil }
    public var isReminder: Bool { key.hasPrefix("reminder/") }
    public var reminder: RetainedReminderValue? { localReminder ?? cloudReminder }
    public var localReminder: RetainedReminderValue? { local?.reminder }
    public var cloudReminder: RetainedReminderValue? { cloud?.reminder }
    public var localTagName: String? { local?.tag?.name }
    public var cloudTagName: String? { cloud?.tag?.name }
    public var localDisplayData: Data? { local?.customization }
    public var cloudDisplayData: Data? { cloud?.customization }

    public func presence(_ side: SyncChoice) -> SyncPresence {
        switch side == .local ? local : cloud {
        case nil: .missing
        case .deleted: .deleted
        default: .present
        }
    }

    public var fields: [SyncField] {
        if let lhs = localReminder, let rhs = cloudReminder {
            return lhs.comparisonFields(with: rhs)
        }
        if presence(.local) != .present || presence(.cloud) != .present { return [.presence] }
        return key.hasPrefix("tag/") ? [.sharedTag] : [.sharedDisplay]
    }

    func result(_ selections: [SyncField: SyncChoice]) throws -> CurrentValue? {
        guard fields.allSatisfy({ selections[$0] != nil }) else {
            throw RetainedStoreError.confirmationRequired
        }
        if let lhs = localReminder, let rhs = cloudReminder {
            return .reminder(try lhs.merged(with: rhs, choices: selections))
        }
        return selections[fields[0]] == .cloud ? cloud : local
    }
}

extension RetainedReminderValue {
    public var scheduleDefinition: ScheduleDefinition? {
        if case .valid(let schedule, _, _) = SchedulePayloadCodec().decode(scheduleData) {
            return schedule
        }
        return nil
    }

    func comparisonFields(with rhs: Self) -> [SyncField] {
        var result: [SyncField] = []
        if title != rhs.title { result.append(.title) }
        if notes != rhs.notes { result.append(.notes) }
        if urlString != rhs.urlString { result.append(.url) }
        if enabled != rhs.enabled { result.append(.enabled) }
        result += scheduleFields(with: rhs)
        if Set(tagIDs) != Set(rhs.tagIDs) { result.append(.tags) }
        if displayCustomizationData != rhs.displayCustomizationData { result.append(.display) }
        return result
    }

    private func scheduleFields(with rhs: Self) -> [SyncField] {
        var result: [SyncField] = []
        if let left = scheduleDefinition, let right = rhs.scheduleDefinition {
            if (left.source.year, left.source.month, left.source.day) != (
                right.source.year, right.source.month, right.source.day
            ) {
                result.append(.date)
            }
            if (left.source.hour, left.source.minute) != (right.source.hour, right.source.minute) {
                result.append(.time)
            }
            if left.source.timeZoneIdentifier != right.source.timeZoneIdentifier {
                result.append(.timeZone)
            }
            if left.rule != right.rule { result.append(.repeatRule) }
            if left.end != right.end { result.append(.end) }
            if left.early != right.early { result.append(.early) }
            if left.durationSeconds != right.durationSeconds { result.append(.duration) }
            if left.liveActivityWindow != right.liveActivityWindow { result.append(.liveActivity) }
        } else if scheduleData != rhs.scheduleData {
            result.append(.schedule)
        }
        return result
    }

    func merged(with rhs: Self, choices: [SyncField: SyncChoice]) throws -> Self {
        func pick<T>(_ field: SyncField, _ local: T, _ cloud: T) -> T {
            choices[field] == .cloud ? cloud : local
        }
        var result = self
        result.title = pick(.title, title, rhs.title)
        result.notes = pick(.notes, notes, rhs.notes)
        result.urlString = pick(.url, urlString, rhs.urlString)
        result.enabled = pick(.enabled, enabled, rhs.enabled)
        result.tagIDs = pick(.tags, tagIDs, rhs.tagIDs)
        result.displayCustomizationData = pick(
            .display, displayCustomizationData, rhs.displayCustomizationData)
        if let left = scheduleDefinition, let right = rhs.scheduleDefinition, left != right {
            let date = pick(.date, left.source, right.source)
            let time = pick(.time, left.source, right.source)
            let schedule = ScheduleDefinition(
                source: .init(
                    year: date.year, month: date.month, day: date.day,
                    hour: time.hour, minute: time.minute,
                    timeZoneIdentifier: pick(
                        .timeZone, left.source.timeZoneIdentifier, right.source.timeZoneIdentifier)
                ),
                rule: pick(.repeatRule, left.rule, right.rule),
                end: pick(.end, left.end, right.end),
                early: pick(.early, left.early, right.early),
                durationSeconds: pick(.duration, left.durationSeconds, right.durationSeconds),
                liveActivityWindow: pick(
                    .liveActivity, left.liveActivityWindow, right.liveActivityWindow)
            )
            if schedule == right {
                result.scheduleData = rhs.scheduleData
            } else if schedule != left {
                result.scheduleData = try SchedulePayloadCodec().encodeCurrent(schedule).data
            }
        } else {
            result.scheduleData = pick(.schedule, scheduleData, rhs.scheduleData)
        }
        return result
    }
}
