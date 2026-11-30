import CryptoKit
import NotificationManagerDomain
import NotificationManagerPersistence
import SwiftUI

struct ICloudComparisonPresentation: ViewModifier {
    let model: ICloudSyncStatusModel?

    func body(content: Content) -> some View {
        content.sheet(
            isPresented: Binding(
                get: { model?.comparisons.isEmpty == false && model?.reviewDeferred == false },
                set: { if !$0 { model?.reviewDeferred = true } }
            )
        ) {
            if let model, let comparison = model.comparisons.first {
                ICloudComparisonView(model: model, comparison: comparison).id(comparison.id)
            }
        }
    }
}

private struct ICloudComparisonView: View {
    let model: ICloudSyncStatusModel
    let comparison: SyncComparison
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(heading)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    if comparison.isLegacy {
                        Text(resource("settings.icloud.review.legacy")).font(.subheadline)
                    }
                    if !comparison.isLegacy, comparison.fields == [.presence],
                        comparison.presence(.local) == .missing
                            || comparison.presence(.cloud) == .missing
                    {
                        Text(resource("settings.icloud.review.missing-help")).font(.subheadline)
                    }
                    columns {
                        Text(resource("settings.icloud.review.local")).font(.headline)
                    } right: {
                        Text(resource("settings.icloud.review.cloud")).font(.headline)
                    }
                    ForEach(comparison.fields, id: \.self) { field in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(fieldLabel(field))
                                .font(.subheadline.bold())
                                .accessibilityAddTraits(.isHeader)
                            columns {
                                option(.local, field: field)
                            } right: {
                                option(.cloud, field: field)
                            }
                        }
                    }
                    if model.reviewFailed {
                        Text(resource("settings.icloud.review.error"))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("settings.icloud.review.error")
                    }
                }
                .padding()
            }
            .navigationTitle(resource("settings.icloud.review.open"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(resource("settings.icloud.review.later")) { model.reviewDeferred = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await model.confirm(comparison) }
                } label: {
                    Text(
                        resource(
                            confirmsDeletion
                                ? "settings.icloud.review.confirm-delete"
                                : "settings.icloud.review.confirm")
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding()
                .frame(maxWidth: .infinity)
                .background(.bar)
                .disabled(
                    model.confirmingComparison
                        || !comparison.fields.allSatisfy { comparison.choices[$0] != nil }
                )
                .accessibilityIdentifier("settings.icloud.review.confirm")
            }
            .disabled(model.confirmingComparison)
            .interactiveDismissDisabled(model.confirmingComparison)
        }
    }

    private var confirmsDeletion: Bool {
        guard let side = comparison.choices[.presence] else { return false }
        return comparison.presence(side) == .deleted
    }

    private var heading: String {
        if let reminder = comparison.reminder { return reminder.title }
        if let tag = comparison.localTagName ?? comparison.cloudTagName { return tag }
        return localized("settings.icloud.review.shared-display")
    }

    private func columns<L: View, R: View>(
        @ViewBuilder _ left: () -> L, @ViewBuilder right: () -> R
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            left().fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            right().fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func option(_ side: SyncChoice, field: SyncField) -> some View {
        let selected = comparison.choices[field] == side
        let text = value(field, side: side)
        return Button {
            Task { await model.select(side, field: field, in: comparison) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .accessibilityHidden(true)
                Text(verbatim: text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(fieldLabel(field)))
        .accessibilityValue(
            Text(
                verbatim: localized(
                    side == .local
                        ? "settings.icloud.review.local" : "settings.icloud.review.cloud") + ", "
                    + text)
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.icloud.review.\(field.rawValue).\(side.rawValue)")
    }

    private func value(_ field: SyncField, side: SyncChoice) -> String {
        let local = side == .local
        let reminder = local ? comparison.localReminder : comparison.cloudReminder
        let tag = local ? comparison.localTagName : comparison.cloudTagName
        let display = local ? comparison.localDisplayData : comparison.cloudDisplayData
        if field == .presence {
            switch comparison.presence(side) {
            case .missing: return localized("settings.icloud.review.missing")
            case .deleted: return localized("settings.icloud.review.deleted")
            case .present:
                if let reminder {
                    return [reminder.title, scheduleSummary(reminder)].joined(separator: "\n")
                }
                return tag ?? customization(display)
            }
        }
        if field == .sharedTag { return tag ?? empty }
        if field == .sharedDisplay { return customization(display) }
        guard let reminder else { return empty }
        let schedule = reminder.scheduleDefinition
        switch field {
        case .title: return reminder.title
        case .notes: return reminder.notes ?? empty
        case .url: return reminder.urlString ?? empty
        case .enabled:
            return localized(
                reminder.enabled ? "settings.icloud.review.on" : "settings.icloud.review.off")
        case .date:
            return schedule.map { date($0.source.year, $0.source.month, $0.source.day) } ?? empty
        case .time: return schedule.map { time($0.source) } ?? empty
        case .timeZone: return schedule?.source.timeZoneIdentifier ?? empty
        case .repeatRule:
            return schedule.map { LocalizedRepeatFormatter().summary(for: $0, locale: locale) }
                ?? empty
        case .end:
            if case .onDate(let end) = schedule?.end { return date(end.year, end.month, end.day) }
            return localized("settings.icloud.review.no-end")
        case .early:
            guard let early = schedule?.early else { return empty }
            var components = DateComponents()
            switch early.unit {
            case .seconds: components.second = early.value
            case .minutes: components.minute = early.value
            case .hours: components.hour = early.value
            case .days: components.day = early.value
            case .weeks: components.weekOfMonth = early.value
            }
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .full
            let length = formatter.string(from: components) ?? String(early.value)
            let main = localized(
                early.mainEnabled
                    ? "settings.icloud.review.main-on" : "settings.icloud.review.main-off")
            return "\(length)\n\(main)"
        case .duration: return schedule?.durationSeconds.map(duration) ?? empty
        case .liveActivity:
            guard let window = schedule?.liveActivityWindow else { return empty }
            return localized("settings.icloud.review.before") + " " + duration(window.beforeSeconds)
                + "\n" + localized("settings.icloud.review.after") + " "
                + duration(window.afterSeconds)
        case .schedule:
            return schedule == nil ? opaque(reminder.scheduleData) : scheduleSummary(reminder)
        case .tags:
            let names = local ? comparison.localTagNames : comparison.cloudTagNames
            let fallback = local ? comparison.cloudTagNames : comparison.localTagNames
            return reminder.tagIDs.isEmpty
                ? empty
                : reminder.tagIDs.map { names[$0] ?? fallback[$0] ?? $0.uuidString }
                    .sorted().joined(separator: "\n")
        case .display: return customization(reminder.displayCustomizationData)
        case .presence, .sharedTag, .sharedDisplay: return empty
        }
    }

    private func scheduleSummary(_ reminder: RetainedReminderValue) -> String {
        guard let schedule = reminder.scheduleDefinition else {
            return opaque(reminder.scheduleData)
        }
        let source = schedule.source
        return [
            date(source.year, source.month, source.day), time(source), source.timeZoneIdentifier,
            LocalizedRepeatFormatter().summary(for: schedule, locale: locale)
        ].joined(separator: "\n")
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    private func time(_ source: SourceWallClock) -> String {
        String(format: "%02d:%02d", source.hour, source.minute)
    }

    private func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
    }

    private func customization(_ data: Data?) -> String {
        guard let data else { return empty }
        guard let display = DisplayCustomization.decodeSupported(data) else { return opaque(data) }
        let sections = [
            (localized("settings.icloud.review.notification-template"), display.notification),
            (localized("settings.icloud.review.activity-template"), display.liveActivity)
        ]
        return sections.map { title, template in
            title + "\n" + (template.map { $0.title + "\n" + $0.body } ?? empty)
        }.joined(separator: "\n")
    }

    private func opaque(_ data: Data) -> String {
        let digest = SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
        return localized("settings.icloud.review.opaque") + "\n" + digest
    }

    private var empty: String { localized("settings.icloud.review.empty") }

    private func fieldLabel(_ field: SyncField) -> LocalizedStringResource {
        let key =
            switch field {
            case .timeZone: "time-zone"
            case .repeatRule: "repeat-rule"
            case .liveActivity: "live-activity"
            case .sharedDisplay: "shared-display"
            case .sharedTag: "shared-tag"
            default: field.rawValue
            }
        return resource("settings.icloud.review.\(key)")
    }

    private func localized(_ key: String) -> String { String(localized: resource(key)) }

    private func resource(_ key: String) -> LocalizedStringResource {
        LocalizedStringResource(String.LocalizationValue(key), table: "Settings", locale: locale)
    }
}
