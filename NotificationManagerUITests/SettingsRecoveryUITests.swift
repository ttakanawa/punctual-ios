import XCTest

final class SettingsRecoveryUITests: XCTestCase {
    @MainActor
    func testListShowsICloudStatusBesideSettingsAndOpensSettings() {
        let app = launch(scenario: "icloud-status")
        let status = app.buttons["reminder-list.icloud-status"]
        let settings = app.buttons["reminder-list.settings"]

        XCTAssertTrue(status.waitForExistence(timeout: 2))
        XCTAssertEqual(status.label, "iCloud")
        XCTAssertEqual(status.value as? String, "Last operation succeeded")
        XCTAssertGreaterThan(status.frame.minX, settings.frame.maxX)
        XCTAssertEqual(status.frame.midY, settings.frame.midY, accuracy: 2)

        status.tap()

        XCTAssertTrue(app.otherElements["settings.root"].waitForExistence(timeout: 2))
    }

    @MainActor
    func testSettingsExposeDevicePreferenceAuthorizationTagsAndPrivacy() {
        let app = launch(scenario: "settings")

        XCTAssertTrue(app.otherElements["settings.root"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.switches["settings.notifications-this-device"].exists)
        XCTAssertTrue(app.staticTexts["settings.authorization-status"].exists)
        XCTAssertTrue(app.staticTexts["settings.authorization-raw-value"].exists)
        XCTAssertTrue(app.buttons["settings.open-os-settings"].exists)

        app.buttons["settings.tags"].tap()
        XCTAssertTrue(app.otherElements["tags.management.root"].waitForExistence(timeout: 1))
        XCTAssertTrue(app.staticTexts["Travel"].exists)
    }

    @MainActor
    func testSettingsShowsBoundedICloudAccountAndSyncActivityStatus() {
        let app = launch(scenario: "settings")
        let section = app.otherElements["settings.icloud.section"]
        let activityStatus = app.staticTexts["settings.icloud.activity-status"]
        var remainingScrolls = 3
        while !activityStatus.isHittable, remainingScrolls > 0 {
            app.swipeUp()
            remainingScrolls -= 1
        }

        XCTAssertTrue(section.waitForExistence(timeout: 2))
        XCTAssertEqual(
            app.staticTexts["settings.icloud.account-status"].label,
            "Available"
        )
        XCTAssertEqual(
            activityStatus.label,
            "Last operation succeeded"
        )
        XCTAssertTrue(app.staticTexts["settings.icloud.explanation"].exists)
    }

    @MainActor
    func testICloudSwitchStaysOffUntilConfirmedAndCanBeDisabled() {
        let app = launch(scenario: "icloud-sync")
        let toggle = app.switches["settings.icloud.sync-toggle"]
        for _ in 0..<3 where !toggle.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(toggle.waitForExistence(timeout: 2))
        XCTAssertEqual(toggle.value as? String, "0")

        let switchControl = toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
        switchControl.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(alert.staticTexts["Use your iCloud reminders on this device?"].exists)
        alert.buttons["Not Now"].tap()
        XCTAssertEqual(toggle.value as? String, "0")

        switchControl.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["Use iCloud Reminders"].tap()
        let enabled = expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: toggle)
        wait(for: [enabled], timeout: 3)
        switchControl.tap()
        XCTAssertEqual(toggle.value as? String, "0")
    }

    @MainActor
    func testAppIconPickerChangesDeterministicSelection() {
        let app = launch(scenario: "settings")
        let row = app.buttons["settings.app-icon"]
        XCTAssertTrue(row.waitForExistence(timeout: 2))
        row.tap()

        let root = app.otherElements["settings.app-icon.root"]
        XCTAssertTrue(root.waitForExistence(timeout: 1))
        let optionButtons = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "settings.app-icon.option."
            )
        )
        XCTAssertEqual(optionButtons.count, 3)
        XCTAssertTrue(app.buttons["settings.app-icon.option.primary"].exists)
        XCTAssertTrue(app.buttons["settings.app-icon.option.ocean"].exists)
        XCTAssertTrue(app.buttons["settings.app-icon.option.sunset"].exists)
        XCTAssertEqual(root.value as? String, "primary")
        XCTAssertTrue(app.buttons["settings.app-icon.option.primary"].isSelected)

        app.buttons["settings.app-icon.option.ocean"].tap()

        XCTAssertEqual(root.value as? String, "ocean")
        XCTAssertTrue(app.buttons["settings.app-icon.option.ocean"].isSelected)
    }

    @MainActor
    func testAppIconPickerExplainsUnsupportedDevice() {
        let app = launch(
            scenario: "settings",
            extraArguments: ["-ui-app-icon-mode", "unsupported"]
        )
        app.buttons["settings.app-icon"].tap()

        XCTAssertTrue(
            app.staticTexts["settings.app-icon.unsupported"]
                .waitForExistence(timeout: 1)
        )
        XCTAssertFalse(app.buttons["settings.app-icon.option.ocean"].isEnabled)
    }

    @MainActor
    func testAppIconPickerPreservesSelectionAfterFailure() {
        let app = launch(
            scenario: "settings",
            extraArguments: ["-ui-app-icon-mode", "failure"]
        )
        app.buttons["settings.app-icon"].tap()
        app.buttons["settings.app-icon.option.sunset"].tap()

        XCTAssertTrue(
            app.staticTexts["settings.app-icon.error"].waitForExistence(timeout: 1)
        )
        XCTAssertEqual(
            app.otherElements["settings.app-icon.root"].value as? String,
            "primary"
        )
    }

    @MainActor
    func testTagCreateKeepsUserNameVerbatimAndDeleteExplainsRelationshipBehavior() {
        let app = launch(scenario: "settings")
        let tagsButton = app.buttons["settings.tags"]
        XCTAssertTrue(tagsButton.waitForExistence(timeout: 2))
        tagsButton.tap()

        let name = app.textFields["tags.management.new-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 1))
        name.tap()
        name.typeText("日本 Travel")
        app.buttons["tags.management.create"].tap()

        XCTAssertTrue(app.staticTexts["日本 Travel"].waitForExistence(timeout: 1))
        app.buttons["tags.management.delete.11111111-1111-1111-1111-111111111111"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 1))
        XCTAssertTrue(
            alert.buttons["tags.management.delete-confirm"].firstMatch
                .waitForExistence(timeout: 1)
        )
        XCTAssertTrue(
            app.staticTexts[
                "Deleting this tag removes it from reminders but does not delete any reminder."
            ].exists
        )
    }

    @MainActor
    func testDataUnavailablePreservesStoreByDefaultAndOffersIndependentActions() {
        let app = launch(scenario: "data-unavailable")

        XCTAssertTrue(app.otherElements["data-unavailable.root"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["data-unavailable.notifications-may-continue"].exists)
        XCTAssertTrue(app.switches["data-unavailable.notifications-this-device"].exists)
        XCTAssertTrue(app.buttons["data-unavailable.remove-pending"].exists)
        XCTAssertTrue(app.buttons["data-unavailable.open-os-settings"].exists)
        XCTAssertTrue(app.buttons["data-unavailable.retry"].exists)
        XCTAssertFalse(app.buttons["data-unavailable.delete-store"].exists)
    }

    @MainActor
    func testNotificationUnavailableScreenNeverDisplaysReminderContentOrLink() {
        let app = launch(scenario: "notification-unavailable")

        XCTAssertTrue(
            app.otherElements["notification-unavailable.root"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.staticTexts["Sensitive Visa Title"].exists)
        XCTAssertFalse(app.staticTexts["Sensitive Notes"].exists)
        XCTAssertFalse(app.links["https://sensitive.example"].exists)
    }

    @MainActor
    private func launch(
        scenario: String,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-ui-testing", "-ui-scenario", scenario,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launchArguments += extraArguments
        app.launch()
        return app
    }
}
