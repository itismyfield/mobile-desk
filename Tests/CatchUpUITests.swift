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

    @MainActor
    func testTopSwipeHintsActAsAccessibleButtons() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-language", "en",
            "-catchup-demo", "needs-reply"
        ]
        app.launch()
        XCTAssertTrue(app.buttons["catchUpCloseButton"].waitForExistence(timeout: 8))

        let leftHint = app.buttons["catchUpSwipeLeftButton"]
        let deferHint = app.buttons["catchUpDeferButton"]
        let rightHint = app.buttons["catchUpSwipeRightButton"]

        XCTAssertTrue(leftHint.waitForExistence(timeout: 5))
        XCTAssertTrue(deferHint.waitForExistence(timeout: 5))
        XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
        XCTAssertTrue(leftHint.isHittable)
        XCTAssertTrue(deferHint.isHittable)
        XCTAssertTrue(rightHint.isHittable)
        XCTAssertEqual(leftHint.label, "Tomorrow at 9:00")
        XCTAssertEqual(deferHint.label, "Later")
        XCTAssertEqual(rightHint.label, "Recommended · Upload now")

        rightHint.tap()
        let secondCardOption = app.buttons["catchUpChoiceOption-opt-note"]
        XCTAssertTrue(secondCardOption.waitForExistence(timeout: 5))
        XCTAssertEqual(leftHint.label, "Reject all")
        XCTAssertEqual(deferHint.label, "Later")
        XCTAssertEqual(rightHint.label, "Recommended · Add to shared note")

        deferHint.tap()
        XCTAssertTrue(secondCardOption.waitForNonExistence(timeout: 5))
        XCTAssertFalse(deferHint.exists)
        XCTAssertTrue(leftHint.waitForExistence(timeout: 5))
        XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
        XCTAssertEqual(leftHint.label, "Later")
        XCTAssertEqual(rightHint.label, "Got it")

        rightHint.tap()
        XCTAssertTrue(app.buttons["catchUpReopenRemainingButton"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["catchUpCloseButton"].waitForExistence(timeout: 8))
        XCTAssertTrue(leftHint.waitForExistence(timeout: 5))
        XCTAssertTrue(leftHint.isHittable)
        XCTAssertEqual(leftHint.label, "Tomorrow at 9:00")

        leftHint.tap()
        XCTAssertTrue(secondCardOption.waitForExistence(timeout: 5))
        XCTAssertEqual(leftHint.label, "Reject all")

        leftHint.tap()
        XCTAssertTrue(secondCardOption.waitForNonExistence(timeout: 5))
        XCTAssertFalse(deferHint.exists)
        XCTAssertTrue(leftHint.waitForExistence(timeout: 5))
        XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
        XCTAssertEqual(leftHint.label, "Later")
        XCTAssertEqual(rightHint.label, "Got it")
    }

    @MainActor
    func testProgressDotsMatchCounterAfterSendingQuestion() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-language", "en",
            "-catchup-demo", "needs-reply"
        ]
        app.launch()
        XCTAssertTrue(app.buttons["catchUpCloseButton"].waitForExistence(timeout: 8))

        let counter = app.staticTexts["catchUpProgressCounter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        XCTAssertEqual(counter.label, "1/3")
        let initialDots = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(initialDots.count, 3)
        XCTAssertEqual(initialDots.highlightedIndex, 0)

        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)

        let secondCardOption = app.buttons["catchUpChoiceOption-opt-note"]
        XCTAssertTrue(secondCardOption.waitForExistence(timeout: 6))

        let composer = app.textFields["catchUpReplyTextField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Any updates?")
        let sendButton = app.buttons["catchUpSendReplyButton"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 3))
        sendButton.tap()

        let threeOfFour = NSPredicate(format: "label == '3/4'")
        let expectThreeOfFour = XCTNSPredicateExpectation(predicate: threeOfFour, object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [expectThreeOfFour], timeout: 10), .completed)
        Thread.sleep(forTimeInterval: 0.5)

        let dotsAtThreeOfFour = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(dotsAtThreeOfFour.count, 4, "3/4 counter must render 4 progress dots")
        XCTAssertEqual(dotsAtThreeOfFour.highlightedIndex, 2, "3/4 counter must highlight the 3rd dot")

        start.press(forDuration: 0.05, thenDragTo: end)

        let fourOfFour = NSPredicate(format: "label == '4/4'")
        let expectFourOfFour = XCTNSPredicateExpectation(predicate: fourOfFour, object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [expectFourOfFour], timeout: 6), .completed)
        Thread.sleep(forTimeInterval: 0.5)

        let dotsAtFourOfFour = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(dotsAtFourOfFour.count, 4, "4/4 counter must render 4 progress dots")
        XCTAssertEqual(dotsAtFourOfFour.highlightedIndex, 3, "4/4 counter must highlight the last dot")
    }

    @MainActor
    func testProgressDotsMatchCounterWithMoreThanTwelveCards() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-language", "en",
            "-catchup-demo", "many-cards"
        ]
        app.launch()
        XCTAssertTrue(app.buttons["catchUpCloseButton"].waitForExistence(timeout: 8))

        let counter = app.staticTexts["catchUpProgressCounter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        XCTAssertEqual(counter.label, "1/12")

        let rightHint = app.buttons["catchUpSwipeRightButton"]
        XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
        rightHint.tap()

        let secondCardOption = app.buttons["catchUpChoiceOption-opt-note"]
        XCTAssertTrue(secondCardOption.waitForExistence(timeout: 6))

        let composer = app.textFields["catchUpReplyTextField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Any updates?")
        let sendButton = app.buttons["catchUpSendReplyButton"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 3))
        sendButton.tap()

        func waitForCounter(_ expected: String, timeout: TimeInterval = 10) {
            let predicate = NSPredicate(format: "label == %@", expected)
            let expectation = XCTNSPredicateExpectation(predicate: predicate, object: counter)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, "expected counter \(expected)")
        }

        func attachShot(_ name: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        waitForCounter("3/13", timeout: 10)
        Thread.sleep(forTimeInterval: 0.5)
        attachShot("progress-3-of-13")
        let dotsAtThreeOfThirteen = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(dotsAtThreeOfThirteen.count, 13, "3/13 counter must render all 13 progress dots")
        XCTAssertEqual(dotsAtThreeOfThirteen.highlightedIndex, 2, "3/13 counter must highlight the 3rd dot")

        for step in 4...8 {
            XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
            rightHint.tap()
            waitForCounter("\(step)/13", timeout: 6)
        }
        Thread.sleep(forTimeInterval: 0.5)
        attachShot("progress-8-of-13")
        let dotsAtEightOfThirteen = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(dotsAtEightOfThirteen.count, 13, "8/13 counter must render all 13 progress dots")
        XCTAssertEqual(dotsAtEightOfThirteen.highlightedIndex, 7, "8/13 counter must highlight the 8th dot")

        for step in 9...13 {
            XCTAssertTrue(rightHint.waitForExistence(timeout: 5))
            rightHint.tap()
            waitForCounter("\(step)/13", timeout: 6)
        }
        Thread.sleep(forTimeInterval: 0.5)
        attachShot("progress-13-of-13")
        let dotsAtThirteenOfThirteen = try measureProgressDots(in: app, counter: counter)
        XCTAssertEqual(dotsAtThirteenOfThirteen.count, 13, "13/13 counter must render all 13 progress dots")
        XCTAssertEqual(dotsAtThirteenOfThirteen.highlightedIndex, 12, "13/13 counter must highlight the 13th dot")
    }

    private struct RenderedProgressDots {
        let count: Int
        let highlightedIndex: Int
    }

    @MainActor
    private func measureProgressDots(in app: XCUIApplication, counter: XCUIElement) throws -> RenderedProgressDots {
        let close = app.buttons["catchUpCloseButton"]
        let screenshot = XCUIScreen.main.screenshot()
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let windowFrame = app.windows.firstMatch.frame
        let scale = CGFloat(image.width) / windowFrame.width

        let minX = close.frame.maxX + 4
        let maxX = counter.frame.minX - 2
        let midY = counter.frame.midY
        let band = CGRect(x: minX, y: midY - 5, width: max(1, maxX - minX), height: 10)
        let cropRect = band.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let crop = try XCTUnwrap(image.cropping(to: cropRect))

        let width = crop.width
        let height = crop.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        let bgR = Int(bytes[0])
        let bgG = Int(bytes[1])
        let bgB = Int(bytes[2])

        var activeColumns = [Bool](repeating: false, count: width)
        for x in 0..<width {
            for y in 0..<height {
                let offset = (y * width + x) * 4
                let dr = abs(Int(bytes[offset]) - bgR)
                let dg = abs(Int(bytes[offset + 1]) - bgG)
                let db = abs(Int(bytes[offset + 2]) - bgB)
                if max(dr, max(dg, db)) > 15 {
                    activeColumns[x] = true
                    break
                }
            }
        }

        var spans: [Range<Int>] = []
        var start: Int?
        for x in 0..<width {
            if activeColumns[x] {
                if start == nil { start = x }
            } else if let s = start {
                spans.append(s..<x)
                start = nil
            }
        }
        if let s = start { spans.append(s..<width) }

        let minSpanWidth = max(2, Int(scale * 3))
        let dots = spans.filter { $0.count >= minSpanWidth }
        let highlighted = try XCTUnwrap(dots.enumerated().max(by: { $0.element.count < $1.element.count })?.offset)
        return RenderedProgressDots(count: dots.count, highlightedIndex: highlighted)
    }
}
