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

    @MainActor
    private func pickAgent(_ id: String, in app: XCUIApplication) {
        app.buttons["selectAgent"].tap()
        let button = app.buttons["agent.\(id)"].firstMatch
        func isUncovered() -> Bool {
            button.exists && button.isHittable && button.frame.maxY < app.frame.height * 0.8
        }
        if !button.waitForExistence(timeout: 2) || !isUncovered() {
            let list = app.tables.firstMatch.exists ? app.tables.firstMatch : app.collectionViews.firstMatch
            for _ in 0..<4 where !isUncovered() {
                list.swipeUp()
            }
            for _ in 0..<4 where !isUncovered() {
                list.swipeDown()
            }
        }
        XCTAssertTrue(isUncovered(), "agent.\(id) must be reachable in picker")
        button.tap()
        XCTAssertTrue(button.waitForNonExistence(timeout: 5), "choosing agent.\(id) must close the picker")
    }

    @MainActor
    func testLargestTextOpensEachChatAtItsEnd() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-chat-demo",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()
        XCTAssertTrue(app.buttons["selectAgent"].waitForExistence(timeout: 8))

        func assertAtEnd(_ last: XCUIElement, _ step: String) {
            XCTAssertTrue(last.waitForExistence(timeout: 5), step)
            Thread.sleep(forTimeInterval: 1)
            XCTAssertTrue(last.isHittable, step)
            XCTAssertFalse(app.buttons["scrollToBottom"].exists, step)
        }

        let alpha = app.scrollViews.buttons["고른 일부터 시작"].firstMatch
        let beta = app.scrollViews.buttons["읽어 주기"].firstMatch
        assertAtEnd(alpha, "opening Chat")
        pickAgent("beta", in: app)
        assertAtEnd(beta, "switching to a short conversation")
        pickAgent("alpha", in: app)
        assertAtEnd(alpha, "switching back to a long conversation")
    }

    @MainActor
    func testChatOpensWithLatestMessageVisibleWithoutScrolling() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-chat-demo"]
        app.launch()

        let selectAgent = app.buttons["selectAgent"]
        XCTAssertTrue(selectAgent.waitForExistence(timeout: 8))

        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 2))

        func waitUntilVisible(_ element: XCUIElement, timeout: TimeInterval = 2.0) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if element.exists && element.frame.intersects(scrollView.frame) {
                    return true
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            return element.exists && element.frame.intersects(scrollView.frame)
        }

        let latestAlphaText = scrollView.staticTexts["먼저 할 일을 골라 주시면 이어서 진행하겠습니다."]
        XCTAssertTrue(
            waitUntilVisible(latestAlphaText, timeout: 2.0),
            "latest message must be visible within 2 seconds of opening Chat without scrolling"
        )

        pickAgent("beta", in: app)

        let latestBetaText = scrollView.staticTexts["어제 요청한 회의록 요약을 문서 폴더에 정리해 두었습니다."]
        XCTAssertTrue(
            waitUntilVisible(latestBetaText, timeout: 2.0),
            "switching agents must show the latest message without scrolling"
        )
        XCTAssertTrue(
            app.buttons["scrollToBottom"].waitForNonExistence(timeout: 2),
            "switching agents must open the conversation at its end"
        )

        pickAgent("alpha", in: app)
        XCTAssertTrue(
            waitUntilVisible(latestAlphaText, timeout: 2.0),
            "switching back to a long conversation must show the latest message without scrolling"
        )
        XCTAssertTrue(
            app.buttons["scrollToBottom"].waitForNonExistence(timeout: 2),
            "switching agents must open the conversation at its end"
        )

        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 0.6)
        app.activate()
        XCTAssertTrue(selectAgent.waitForExistence(timeout: 5))
        XCTAssertTrue(
            waitUntilVisible(latestAlphaText, timeout: 2.0),
            "returning to the app must keep the latest message visible without scrolling"
        )
    }

    @MainActor
    func testTurnsNotWrittenByTheUserFoldIntoOneLine() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-chat-demo", "-chat-demo-origins"]
        app.launch()
        XCTAssertTrue(app.buttons["selectAgent"].waitForExistence(timeout: 8))

        func text(_ part: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
        }
        func line(_ label: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
        }

        let header = app.navigationBars.firstMatch
        let composer = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(text("배포가 끝나면 알려 줘.").waitForExistence(timeout: 5), "a turn without an origin stays a bubble")

        for (label, hidden, answer) in [
            ("결정 답", "배포 시각", "오늘 저녁에 배포하겠습니다."),
            ("다른 에이전트", "고칠 곳은 두 곳입니다.", "두 곳을 고치겠습니다."),
            ("자동 작업,", "저장 공간을 확인해 줘.", "저장 공간은 넉넉합니다."),
            ("자동 작업 · 아침 점검", "밤사이 쌓인 로그를", "실패한 작업은 없습니다.")
        ] {
            let row = line(label)
            func isUncovered() -> Bool {
                row.exists && row.isHittable && row.frame.minY > header.frame.maxY && row.frame.maxY < composer.frame.minY
            }
            for _ in 0..<6 where !isUncovered() {
                app.drag(to: row, whenMissing: 1)
            }
            XCTAssertTrue(isUncovered(), label)
            XCTAssertEqual(row.value as? String, "접힘", label)
            XCTAssertTrue(text(answer).exists, answer)
            XCTAssertFalse(text(hidden).exists, hidden)
            let top = row.frame.minY
            row.tap()
            XCTAssertTrue(text(hidden).waitForExistence(timeout: 3), hidden)
            XCTAssertEqual(row.value as? String, "펼쳐짐", label)
            XCTAssertEqual(row.frame.minY, top, accuracy: 8, "the tapped line stays in place: \(label)")
            XCTAssertEqual(text("overnight-report.txt").exists, label.contains("아침 점검"), label)
            row.tap()
            XCTAssertTrue(text(hidden).waitForNonExistence(timeout: 3), hidden)
            XCTAssertEqual(row.value as? String, "접힘", label)
        }
    }
}
