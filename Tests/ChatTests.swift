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

        func pickAgent(id: String) {
            selectAgent.tap()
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

        let latestAlphaText = scrollView.staticTexts["먼저 할 일을 골라 주시면 이어서 진행하겠습니다."]
        XCTAssertTrue(
            waitUntilVisible(latestAlphaText, timeout: 2.0),
            "latest message must be visible within 2 seconds of opening Chat without scrolling"
        )

        pickAgent(id: "beta")

        let latestBetaText = scrollView.staticTexts["어제 요청한 회의록 요약을 문서 폴더에 정리해 두었습니다."]
        XCTAssertTrue(
            waitUntilVisible(latestBetaText, timeout: 2.0),
            "switching agents must show the latest message without scrolling"
        )
        XCTAssertTrue(
            app.buttons["scrollToBottom"].waitForNonExistence(timeout: 2),
            "switching agents must open the conversation at its end"
        )

        pickAgent(id: "alpha")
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

        XCTAssertTrue(text("배포가 끝나면 알려 줘.").waitForExistence(timeout: 5), "a turn without an origin stays a bubble")

        for (label, hidden, answer) in [
            ("결정 답", "배포 시각", "오늘 저녁에 배포하겠습니다."),
            ("다른 에이전트", "고칠 곳은 두 곳입니다.", "두 곳을 고치겠습니다."),
            ("자동 작업,", "저장 공간을 확인해 줘.", "저장 공간은 넉넉합니다."),
            ("자동 작업 · 아침 점검", "밤사이 쌓인 로그를", "실패한 작업은 없습니다.")
        ] {
            let row = line(label)
            for _ in 0..<6 where !(row.exists && row.isHittable) {
                app.scrollViews.firstMatch.swipeDown(velocity: .slow)
            }
            XCTAssertTrue(row.isHittable, label)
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

    @MainActor
    func testOfflineSendShowsNoticeNearComposerWithoutScrolling() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-chat-demo",
            "-chat-demo-offline-send"
        ]
        app.launch()

        let selectAgent = app.buttons["selectAgent"]
        XCTAssertTrue(selectAgent.waitForExistence(timeout: 8))
        let scrollView = app.scrollViews["chatScroll"].firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))

        let composer = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Offline draft check")

        let sendButton = app.buttons["send"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        XCTAssertTrue(sendButton.isEnabled)
        sendButton.tap()

        let notice = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Couldn’t send your message")
        ).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "offline send failure notice must appear")
        XCTAssertGreaterThanOrEqual(
            notice.frame.minY,
            scrollView.frame.minY,
            "failure notice must be visible on screen without scrolling to the top (notice: \(notice.frame), scrollView: \(scrollView.frame))"
        )
        XCTAssertLessThanOrEqual(
            notice.frame.maxY,
            composer.frame.minY + 4,
            "failure notice must sit above the composer (notice: \(notice.frame), composer: \(composer.frame))"
        )
        XCTAssertLessThan(
            composer.frame.minY - notice.frame.maxY,
            120,
            "failure notice must be near the composer (notice: \(notice.frame), composer: \(composer.frame))"
        )
        XCTAssertEqual(composer.value as? String, "Offline draft check", "draft must stay in composer after failed send")
    }

    @MainActor
    func testTappingMessageInputNearBottomKeepsLatestReplyAboveKeyboard() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-chat-demo", "-chat-demo-origins"]
        app.launch()

        let selectAgent = app.buttons["selectAgent"]
        XCTAssertTrue(selectAgent.waitForExistence(timeout: 8))
        let scrollView = app.scrollViews["chatScroll"].firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))

        let latestMessage = scrollView.staticTexts["끝나면 바로 알려 드리겠습니다."]
        XCTAssertTrue(latestMessage.waitForExistence(timeout: 5))
        XCTAssertTrue(latestMessage.frame.intersects(scrollView.frame), "latest message should start visible")
        XCTAssertFalse(app.buttons["scrollToBottom"].exists, "chat should start at bottom")

        let composer = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        let composerMinYBefore = composer.frame.minY

        composer.tap()

        let keyboardOpenedDeadline = Date().addingTimeInterval(5)
        while Date() < keyboardOpenedDeadline && composer.frame.minY >= composerMinYBefore - 100 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertLessThan(
            composer.frame.minY,
            composerMinYBefore - 100,
            "software keyboard must lift the composer (before: \(composerMinYBefore), after: \(composer.frame.minY))"
        )

        let navBarMaxY = app.navigationBars.firstMatch.frame.maxY
        let visibleDeadline = Date().addingTimeInterval(3)
        var visibleAboveComposer = false
        while Date() < visibleDeadline {
            if latestMessage.exists
                && latestMessage.frame.minY >= navBarMaxY
                && latestMessage.frame.maxY <= composer.frame.minY + 4 {
                visibleAboveComposer = true
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(
            visibleAboveComposer,
            "latest reply must stay visible above the keyboard and composer (latest: \(latestMessage.frame), composer: \(composer.frame), navBarMaxY: \(navBarMaxY))"
        )
        XCTAssertFalse(
            app.buttons["scrollToBottom"].exists,
            "scrollToBottom should not appear when keyboard opens at bottom"
        )

        let doneButton = app.buttons["완료"]
        if doneButton.exists {
            doneButton.tap()
        }
        let scrollDownButton = app.buttons["scrollToBottom"]
        for _ in 0..<8 where !scrollDownButton.exists {
            let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(scrollDownButton.waitForExistence(timeout: 5), "scrolling up should show scrollToBottom")

        composer.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(
            scrollDownButton.exists,
            "tapping composer while scrolled up must keep the user's reading position instead of jumping to bottom"
        )
    }

    @MainActor
    func testUnreachableBridgeAddressShowsClearUnclippedError() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let addressField = app.descendants(matching: .any)["bridgeAddress"].firstMatch
        XCTAssertTrue(addressField.waitForExistence(timeout: 8))
        addressField.tap()
        addressField.typeText("https://nope.invalid:8446")

        let beginButton = app.buttons["beginPairing"]
        XCTAssertTrue(beginButton.waitForExistence(timeout: 5))
        XCTAssertTrue(beginButton.isEnabled)
        beginButton.tap()

        let status = app.staticTexts["status"]
        XCTAssertTrue(status.waitForExistence(timeout: 12), "unreachable bridge address must show an error notice")
        XCTAssertTrue(
            status.label.localizedCaseInsensitiveContains("could not reach"),
            "error must clearly state the server could not be reached, got: \(status.label)"
        )
        XCTAssertFalse(
            status.label.localizedCaseInsensitiveContains("check pairing"),
            "error must not show the generic pairing status-check message, got: \(status.label)"
        )

        let composer = app.descendants(matching: .any)["draft"].firstMatch
        let scrollView = app.scrollViews["connectionScroll"].firstMatch
        XCTAssertTrue(composer.exists && scrollView.exists)
        XCTAssertGreaterThanOrEqual(
            status.frame.minY,
            scrollView.frame.minY,
            "error text must not be clipped at the top (status: \(status.frame), scrollView: \(scrollView.frame))"
        )
        XCTAssertLessThanOrEqual(
            status.frame.maxY,
            composer.frame.minY,
            "error text must not be covered by the composer input field (status: \(status.frame), composer: \(composer.frame))"
        )
        XCTAssertGreaterThanOrEqual(
            status.frame.height,
            28,
            "multi-line error text must not be clipped to a single line (status: \(status.frame))"
        )
        XCTAssertTrue(status.isHittable, "error text must be unobstructed and visible")
        let window = app.windows.firstMatch
        XCTAssertGreaterThanOrEqual(
            composer.frame.minY,
            window.frame.maxY - 180,
            "requesting a pairing code should dismiss the address keyboard (composer: \(composer.frame), window: \(window.frame))"
        )
    }
}
