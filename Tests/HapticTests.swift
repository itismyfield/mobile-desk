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
    private func expect(_ expected: [String], _ message: String, timeout: TimeInterval = 20) {
        let deadline = Date().addingTimeInterval(timeout)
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
    func testAutomationDeliveryStatus() {
        let app = launch(["-automations-demo", "list"])
        tap(app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch)
        let grabber = app.buttons["SheetGrabber"]
        if grabber.waitForExistence(timeout: 1) { grabber.swipeUp() }
        XCTAssertTrue(app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Sent to agent", "Sent to agent")
        ).firstMatch.waitForExistence(timeout: 4))
    }

    @MainActor
    private func stageDeletion() -> XCUIApplication {
        let app = launch(["-automations-demo", "list"])
        let refresh = app.buttons["automationsRefresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))
        let row = app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeLeft()
        tap(app.buttons["swipeDelete-demo-rtn-1"])
        return app
    }

    @MainActor
    func testDeletedAutomationReportsOneSuccess() {
        _ = stageDeletion()
        expect(["gestureModeChanged", "replySent"], "a deleted automation")
    }

    @MainActor
    func testUndoRestoresAutomation() {
        let app = stageDeletion()
        tap(app.buttons["automationsUndoDelete"])
        XCTAssertTrue(app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch.waitForExistence(timeout: 3))
        tap(app.buttons["automationsRefresh"])
        XCTAssertTrue(app.descendants(matching: .any)["automationRow-demo-rtn-1"].firstMatch.exists)
        expect(["gestureModeChanged", "undo", "replySent"], "only refreshing reports success")
    }

    @MainActor
    func testBackgroundFlushesDeletion() {
        let app = stageDeletion()
        XCUIDevice.shared.press(.home)
        defer { app.activate() }
        expect(["gestureModeChanged", "replySent"], "leaving the app commits the pending deletion", timeout: 1)
    }
}
