import XCTest

@MainActor
enum NotificationPrompt {
    private static var checked = false

    static func dismissAfterOpeningCall() {
        guard !checked else { return }
        checked = true
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.waitForExistence(timeout: 15) else { return }
        alert.buttons.firstMatch.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
    }
}
