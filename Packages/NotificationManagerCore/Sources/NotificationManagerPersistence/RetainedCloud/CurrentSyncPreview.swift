#if DEBUG
    import NotificationManagerDomain

    extension RetainedReminderRepository {
        /// Supplies a completed fetch to the isolated UI-test store without a CloudKit account.
        public func stageComparisonFixture(_ cloud: [ReminderSnapshot]) throws {
            _ = try checkAccount(Self.fixtureAccount)
            if currentAccount == nil { try confirmAccount(true) }
            let current = Dictionary(
                uniqueKeysWithValues: cloud.map {
                    (
                        "reminder/\($0.id.uuidString)",
                        RemoteCurrent(
                            value: .reminder(RetainedReminderValue($0)), changeTag: "fixture")
                    )
                })
            _ = try receiveCloud(current, account: Self.fixtureAccount, zoneExists: true)
        }

        public func confirmComparisonFixture(_ comparison: SyncComparison) throws {
            let account = Self.fixtureAccount
            let remote = accountState(account).fetched[comparison.key]
            try confirm(
                comparison, choices: comparison.choices, account: account, verifiedCloud: remote)
        }

        private static let fixtureAccount = "ui-test-fixture"
    }
#endif
