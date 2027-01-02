import XCTest

final class HapticTests: XCTestCase {
    private let log = FileManager.default.temporaryDirectory.appendingPathComponent("haptics-\(UUID().uuidString).txt")

    private var events: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-language", "en", "-AppleLanguages", "(en)"] + arguments
        app.launchEnvironment["HAPTIC_LOG"] = log.path
        app.launch()
        return app
    }

    @MainActor
    private func expect(_ expected: [String], _ message: String) {
        let deadline = Date().addingTimeInterval(20)
        while events.count < expected.count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(events, expected, message)
    }

    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element)")
        element.tap()
    }

    @MainActor
    func testCallThatCannotStartFeelsDifferentFromAcceptedSwitch() {
        let app = launch(["-selectedBackend", "pc_agent", "-selectedPCAgentID", "alpha"])
        tap(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Call")).firstMatch)
        XCTAssertTrue(app.buttons["callStartButton"].waitForExistence(timeout: 10))
        NotificationPrompt.dismissAfterOpeningCall()
        expect([], "opening the call screen checks the Mac without feedback")
        tap(app.buttons["callStartButton"])
        expect(["replyFailed"], "a call that cannot start")
        tap(app.buttons["Switch to ChatGPT"])
        expect(["replyFailed", "replySent"], "switching to ChatGPT")
    }

    @MainActor
    func testNewConversationReportsOneSuccess() {
        let app = launch(["-chat-demo", "-chat-demo-new-conversation"])
        tap(app.alerts.buttons["Start new conversation"])
        expect(["replySent"], "a new conversation")
    }

    @MainActor
    func testDeletedAutomationReportsOneSuccess() {
        let app = launch(["-automations-demo", "list"])
        let refresh = app.buttons["automationsRefresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))
        app.cells.element(boundBy: 1).swipeLeft()
        tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "swipeDelete-")).firstMatch)
        expect(["gestureModeChanged", "replySent"], "a deleted automation")
    }
}
