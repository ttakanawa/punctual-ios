#if DEBUG
    import Foundation
    import NotificationManagerApplication
    import NotificationManagerDomain
    import NotificationManagerPersistence
    import SwiftUI

    struct ICloudComparisonFixtureRoot: View {
        @State private var model: ICloudSyncStatusModel?
        @State private var fixtureFailed = false

        var body: some View {
            VStack {
                if let model {
                    Button {
                        model.reopenReview()
                    } label: {
                        Text(
                            LocalizedStringResource(
                                "settings.icloud.review.open", table: "Settings"))
                    }
                    .accessibilityIdentifier("settings.icloud.review.open")
                }
                if fixtureFailed { Text(verbatim: "Fixture failed") }
            }
            .modifier(ICloudComparisonPresentation(model: model))
            .task {
                do { model = try await makeModel() } catch { fixtureFailed = true }
            }
        }

        private func makeModel() async throws -> ICloudSyncStatusModel {
            let repository = try RetainedReminderRepository(
                url: FileManager.default.temporaryDirectory.appendingPathComponent(
                    "icloud-ui-\(UUID().uuidString).json")
            )
            let first = try await saveFixture("Local title", to: repository)
            let second = try await saveFixture("Second reminder", to: repository)
            let same = try await saveFixture("Unchanged", to: repository)
            try await repository.stageComparisonFixture([
                try altered(first, title: "Remote title", hour: 15),
                try altered(second, title: "Second reminder", hour: 16),
                same
            ])
            let model = ICloudSyncStatusModel(repository: repository, accountStatus: { .available })
            await model.refreshAccountAvailability()
            return model
        }

        private func saveFixture(_ title: String, to repository: RetainedReminderRepository)
            async throws
            -> ReminderSnapshot
        {
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let id =
                switch title {
                case "Local title": UUID(uuidString: "00000000-0000-0000-0000-000000000001")
                case "Second reminder": UUID(uuidString: "00000000-0000-0000-0000-000000000002")
                default: UUID(uuidString: "00000000-0000-0000-0000-000000000003")
                }
            guard let id else { throw RetainedStoreError.invalidRevision }
            return try await repository.save(
                .init(
                    id: id, title: title, notes: nil, urlString: nil, enabled: true,
                    tagIDs: [], createdAt: date, updatedAt: date,
                    command: .create(scheduleData: schedule(hour: 12))
                ))
        }

        private func altered(_ reminder: ReminderSnapshot, title: String, hour: Int) throws
            -> ReminderSnapshot
        {
            let data = try schedule(hour: hour)
            return ReminderSnapshot(
                id: reminder.id, title: title, notes: nil, urlString: nil, enabled: true,
                schedule: SchedulePayloadCodec().decode(data), tagIDs: [],
                createdAt: reminder.createdAt, updatedAt: reminder.updatedAt
            )
        }

        private func schedule(hour: Int) throws -> Data {
            try SchedulePayloadCodec().encodeCurrent(
                .init(
                    source: .init(
                        year: 2030, month: 1, day: 2, hour: hour, minute: 0,
                        timeZoneIdentifier: "Asia/Tokyo"),
                    rule: .none, end: .never, early: nil
                )
            ).data
        }
    }
#endif
