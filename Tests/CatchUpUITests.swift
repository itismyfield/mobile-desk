import XCTest

final class CatchUpUITests: XCTestCase {
    @MainActor
    func testCatchUpDeckRendersInLandscapeAndPortrait() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-language", "ko", "-catchup-demo", "needs-reply"]
        app.launch()
        let closeButton = app.buttons["catchUpCloseButton"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 8))

        XCUIDevice.shared.orientation = .landscapeRight
        Thread.sleep(forTimeInterval: 1.5)
        let landscapeShot = XCUIScreen.main.screenshot()
        let landscapeAttachment = XCTAttachment(screenshot: landscapeShot)
        landscapeAttachment.name = "ipad-landscape"
        landscapeAttachment.lifetime = .keepAlways
        add(landscapeAttachment)

        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 0.8)
        let deferButton = app.buttons["catchUpDeferButton"]
        XCTAssertTrue(deferButton.waitForExistence(timeout: 5))
        let composer = app.textFields["catchUpReplyTextField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
    }
}
