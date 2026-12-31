import XCTest

final class ChatTests: XCTestCase {
    @MainActor
    func testBridgePairingCardAndComposerStartIdle() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.textFields["bridgeAddress"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["beginPairing"].exists)
        XCTAssertFalse(app.buttons["beginPairing"].isEnabled)
        XCTAssertFalse(app.buttons["send"].isEnabled)
        XCTAssertTrue(app.buttons["dictate"].exists)
    }
}
