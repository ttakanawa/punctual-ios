import XCTest

final class ICloudComparisonUITests: XCTestCase {
    @MainActor
    func testFieldsCanBeMixedAndReviewResumesWithChoices() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-testing", "-ui-scenario", "icloud-comparison",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()

        let local = app.buttons["settings.icloud.review.title.local"]
        let cloud = app.buttons["settings.icloud.review.title.cloud"]
        let confirm = app.buttons["settings.icloud.review.confirm"]
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["On this device"].exists)
        XCTAssertTrue(app.staticTexts["iCloud"].exists)
        XCTAssertLessThan(local.frame.midX, cloud.frame.midX)
        XCTAssertFalse(confirm.isEnabled)

        local.tap()
        XCTAssertTrue(local.isSelected)
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["Later"].tap()
        app.buttons["settings.icloud.review.open"].tap()
        XCTAssertTrue(local.waitForExistence(timeout: 3))
        XCTAssertTrue(local.isSelected)

        app.buttons["settings.icloud.review.time.cloud"].tap()
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Second reminder"].waitForExistence(timeout: 3))
        XCTAssertFalse(local.exists)
        app.buttons["settings.icloud.review.time.local"].tap()
        confirm.tap()
        XCTAssertTrue(app.buttons["settings.icloud.review.open"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Unchanged"].exists)
    }
}
