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

    @MainActor
    func testScrolledUpIncomingReplyPreservesPositionAndDismissesPill() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-chat-demo",
            "-chat-demo-incoming-reply"
        ]
        app.launch()

        let deliverButton = app.buttons["demoDeliverReply"]
        XCTAssertTrue(deliverButton.waitForExistence(timeout: 8))

        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))

        let scrollDownButton = app.buttons["scrollToBottom"]
        for _ in 0..<8 where !scrollDownButton.exists {
            let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(scrollDownButton.waitForExistence(timeout: 5), "scrolling up should expose scrollToBottom")

        let incomingText = app.staticTexts["Incoming test reply #14"]
        XCTAssertFalse(incomingText.exists && incomingText.frame.intersects(scrollView.frame))

        let anchorElement = try XCTUnwrap(
            scrollView.staticTexts.allElementsBoundByIndex.first {
                $0.exists && $0.label.count > 12 && $0.frame.intersects(scrollView.frame)
            },
            "expected a visible older message while scrolled up"
        )
        let anchorLabel = anchorElement.label
        let anchorMinYBefore = anchorElement.frame.minY

        deliverButton.tap()

        let newReplyPill = app.buttons["newReplyPill"]
        XCTAssertTrue(newReplyPill.waitForExistence(timeout: 5), "newReplyPill should appear when scrolled up")

        let anchorAfter = scrollView.staticTexts[anchorLabel].firstMatch
        XCTAssertTrue(anchorAfter.exists, "older message should stay on screen when incoming reply arrives")
        XCTAssertLessThan(
            abs(anchorAfter.frame.minY - anchorMinYBefore),
            40,
            "viewport should not jump when incoming reply arrives"
        )
        XCTAssertFalse(
            incomingText.exists && incomingText.frame.intersects(scrollView.frame),
            "incoming reply should stay below viewport until pill is tapped"
        )

        newReplyPill.tap()

        let visibleDeadline = Date().addingTimeInterval(6)
        var reachedIncoming = false
        while Date() < visibleDeadline {
            if incomingText.exists && incomingText.frame.intersects(scrollView.frame) {
                reachedIncoming = true
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertTrue(reachedIncoming, "tapping newReplyPill should scroll incoming reply into view")
        XCTAssertTrue(
            newReplyPill.waitForNonExistence(timeout: 5),
            "newReplyPill should disappear after reaching bottom"
        )
    }
}
