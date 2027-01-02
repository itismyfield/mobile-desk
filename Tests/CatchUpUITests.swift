import XCTest

final class CatchUpUITests: XCTestCase {
    @MainActor
    func testClosingTheDeckReturnsToTheScreenBehindIt() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-language", "en", "-catchup-demo", "needs-reply"]
        app.launch()
        let close = app.buttons["catchUpCloseButton"]
        let address = app.descendants(matching: .any)["bridgeAddress"].firstMatch
        let callTab = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Call'")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertTrue(address.isHittable)
        callTab.tap()
        XCTAssertTrue(app.staticTexts["callStatus"].waitForExistence(timeout: 5))
        NotificationPrompt.dismissAfterOpeningCall()
    }

    @MainActor
    func testCatchUpDeckRendersInLandscapeAndPortrait() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-language", "en", "-catchup-demo", "needs-reply"]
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

        let window = app.windows.firstMatch
        let isPadLandscape = UIDevice.current.userInterfaceIdiom == .pad
            && window.frame.width > window.frame.height
            && window.frame.width >= 760
        if isPadLandscape {
            let title = app.staticTexts["catchUpCardTitle"]
            let firstOption = app.buttons["catchUpChoiceOption-opt-now"]
            let secondOption = app.buttons["catchUpChoiceOption-opt-tomorrow"]
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            XCTAssertTrue(firstOption.waitForExistence(timeout: 5))
            XCTAssertTrue(secondOption.waitForExistence(timeout: 5))
            XCTAssertTrue(firstOption.isHittable, "first answer should be visible without scrolling in landscape")
            XCTAssertTrue(secondOption.isHittable, "second answer should be visible without scrolling in landscape")
            XCTAssertGreaterThan(
                firstOption.frame.minX,
                title.frame.minX + 100,
                "answers should appear to the right of the story column in landscape iPad"
            )

            firstOption.tap()
            XCTAssertTrue(
                firstOption.waitForNonExistence(timeout: 5),
                "choosing an answer should settle the question in landscape"
            )

            let center = window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            let rightEdge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            center.press(forDuration: 0.05, thenDragTo: rightEdge)

            let secondCardOption = app.buttons["catchUpChoiceOption-opt-note"]
            XCTAssertTrue(
                secondCardOption.waitForExistence(timeout: 6),
                "swiping should advance to next card in landscape"
            )
        }

        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 0.8)
        let deferButton = app.buttons["catchUpDeferButton"]
        XCTAssertTrue(deferButton.waitForExistence(timeout: 5))
        let composer = app.textFields["catchUpReplyTextField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
    }

    @MainActor
    func testCatchUpLandscapeLargestTextScrollsToAnswers() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-language", "en", "-catchup-demo", "needs-reply"]
        app.launch()
        XCTAssertTrue(app.buttons["catchUpCloseButton"].waitForExistence(timeout: 8))

        XCUIDevice.shared.orientation = .landscapeRight
        Thread.sleep(forTimeInterval: 1.5)
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "ipad-landscape-max"
        attachment.lifetime = .keepAlways
        add(attachment)

        let scrollView = app.scrollViews["catchUpStoryScroll"].firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))
        let secondOption = app.buttons["catchUpChoiceOption-opt-tomorrow"].firstMatch
        for _ in 0..<10 where !(secondOption.exists && secondOption.isHittable) {
            let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(
            secondOption.exists && secondOption.isHittable,
            "scrolling at largest text size should reach all answers without clipping"
        )
        XCUIDevice.shared.orientation = .portrait
    }
}
