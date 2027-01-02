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

    @MainActor
    func testOfflineSendShowsNoticeNearComposerWithoutScrolling() {
        checkOfflineSend()
    }

    @MainActor
    func testOfflineSendKeepsDraftVisibleAtLargestTextSize() {
        checkOfflineSend(largestText: true)
    }

    @MainActor
    private func checkOfflineSend(largestText: Bool = false) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-chat-demo",
            "-chat-demo-offline-send"
        ]
        launch(app, largestText: largestText)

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
            max(scrollView.frame.minY, app.navigationBars.firstMatch.frame.maxY),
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
        attach(XCUIScreen.main.screenshot(), named: "Offline send failure")
        let tabs = app.tabBars.firstMatch
        let bottom = tabs.exists && tabs.frame.minY > app.frame.midY ? tabs.frame.minY : app.frame.maxY
        XCTAssertLessThanOrEqual(max(composer.frame.maxY, sendButton.frame.maxY), bottom, "the draft and send button must stay above the tab bar")
        XCTAssertEqual(composer.value as? String, "Offline draft check", "draft must stay in composer after failed send")
    }

    @MainActor
    private func launch(_ app: XCUIApplication, largestText: Bool) {
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
    }

    @MainActor
    func testTappingMessageInputNearBottomKeepsLatestReplyAboveKeyboard() {
        checkKeyboardAtBottom()
    }

    @MainActor
    func testLatestReplyAboveKeyboardAtLargestTextSize() {
        checkKeyboardAtBottom(largestText: true)
    }

    @MainActor
    private func checkKeyboardAtBottom(largestText: Bool = false) {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-chat-demo", "-chat-demo-origins"]
        launch(app, largestText: largestText)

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
        attach(XCUIScreen.main.screenshot(), named: "Latest reply above keyboard")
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
        checkUnreachableBridge()
    }

    @MainActor
    func testUnreachableBridgeAtLargestTextSize() {
        checkUnreachableBridge(largestText: true)
    }

    @MainActor
    private func checkUnreachableBridge(largestText: Bool = false) {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        launch(app, largestText: largestText)

        let addressField = app.descendants(matching: .any)["bridgeAddress"].firstMatch
        XCTAssertTrue(addressField.waitForExistence(timeout: 8))
        let scrollView = app.scrollViews["connectionScroll"].firstMatch
        let composer = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(composer.exists && scrollView.exists)
        let restingComposerY = composer.frame.minY
        if addressField.frame.maxY > restingComposerY || !addressField.isHittable {
            scrollView.swipeUp(velocity: .slow)
        }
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

        attach(XCUIScreen.main.screenshot(), named: "Bridge address error")
        XCTAssertGreaterThanOrEqual(
            status.frame.minY,
            max(scrollView.frame.minY, app.navigationBars.firstMatch.frame.maxY),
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
        XCTAssertEqual(
            composer.frame.minY,
            restingComposerY,
            accuracy: 1,
            "requesting a pairing code should dismiss the address keyboard"
        )
    }

    @MainActor
    func testMarkdownTablesRenderStructuredWithoutRawSyntax() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-appearance-demo", "light",
            "-chat-demo",
            "-chat-demo-markdown-tables"
        ]
        app.launch()

        XCTAssertTrue(app.buttons["selectAgent"].waitForExistence(timeout: 8))
        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))

        func reveal(_ element: XCUIElement) {
            for _ in 0..<6 where !(element.exists && element.frame.minY > scrollView.frame.minY + 90 && element.frame.maxY < scrollView.frame.maxY - 40) {
                scrollView.swipeDown(velocity: .slow)
            }
        }

        let nameHeader = app.staticTexts["Name"].firstMatch
        XCTAssertTrue(nameHeader.waitForExistence(timeout: 5), "Name header must render")
        reveal(nameHeader)

        let rawPipePredicate = NSPredicate(format: "label CONTAINS '|---|---|' OR label CONTAINS '| --- | ---: |' OR label CONTAINS '| Name | Count |' OR label CONTAINS '| :--- | :---: |'")
        XCTAssertFalse(app.staticTexts.matching(rawPipePredicate).firstMatch.exists, "raw Markdown table syntax must not appear")

        let countHeader = app.staticTexts["Count"].firstMatch
        let applesCell = app.staticTexts["Name, Apples"].firstMatch
        let threeCell = app.staticTexts["Count, 3"].firstMatch
        let bananasCell = app.staticTexts["Name, Bananas"].firstMatch
        let twelveCell = app.staticTexts["Count, 12"].firstMatch

        XCTAssertTrue(countHeader.exists, "Count header must render")
        XCTAssertTrue(applesCell.exists, "Apples cell must render with column context")
        XCTAssertTrue(threeCell.exists, "3 cell must render with column context")
        XCTAssertTrue(bananasCell.exists, "Bananas cell must render with column context")
        XCTAssertTrue(twelveCell.exists, "12 cell must render with column context")

        XCTAssertLessThan(abs(nameHeader.frame.midY - countHeader.frame.midY), 16, "headers must align on one row")
        XCTAssertGreaterThan(countHeader.frame.minX, nameHeader.frame.maxX - 1, "Count header must sit to the right of Name")
        XCTAssertGreaterThan(applesCell.frame.minY, nameHeader.frame.minY + 20, "first body row must sit below headers")
        XCTAssertLessThan(abs(applesCell.frame.minX - nameHeader.frame.minX), 16, "Name column cells must align")
        XCTAssertLessThan(abs(applesCell.frame.midY - threeCell.frame.midY), 16, "row 1 cells must align horizontally")
        XCTAssertGreaterThan(bananasCell.frame.minY, applesCell.frame.minY + 20, "row 2 must sit below row 1")
        XCTAssertLessThan(abs(bananasCell.frame.midY - twelveCell.frame.midY), 16, "row 2 cells must align horizontally")
        XCTAssertGreaterThan(threeCell.frame.minX, applesCell.frame.maxX - 1, "Count column must sit to the right of Name")

        let itemHeader = app.staticTexts["Item"].firstMatch
        reveal(itemHeader)
        let statusHeader = app.staticTexts["Status"].firstMatch
        let parserCell = app.staticTexts["Item, Parser"].firstMatch
        let doneCell = app.staticTexts["Status, Done"].firstMatch
        let layoutCell = app.staticTexts["Item, Layout"].firstMatch
        let allDone = app.staticTexts["All checks finished."]

        XCTAssertTrue(itemHeader.exists)
        XCTAssertTrue(statusHeader.exists)
        XCTAssertTrue(parserCell.exists)
        XCTAssertTrue(doneCell.exists)
        XCTAssertTrue(layoutCell.exists)
        XCTAssertTrue(allDone.exists)
        XCTAssertLessThan(abs(itemHeader.frame.midY - statusHeader.frame.midY), 16, "wide table headers must align on one row")
        XCTAssertGreaterThan(statusHeader.frame.minX, itemHeader.frame.maxX - 1, "Status column must sit to the right of Item")
        XCTAssertGreaterThan(parserCell.frame.minY, itemHeader.frame.minY + 20, "body row must sit below header row")
        XCTAssertLessThan(abs(parserCell.frame.minY - doneCell.frame.minY), 16, "body cells in the same row must align")
        XCTAssertGreaterThan(layoutCell.frame.minY, parserCell.frame.minY + 20, "second wide table row must sit below first")
        XCTAssertGreaterThan(allDone.frame.minY, layoutCell.frame.minY + 20, "trailing paragraph must sit below table")
    }

    @MainActor
    func testMarkdownTablesStayReadableAtLargestTextInDarkMode() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-appearance-demo", "dark",
            "-chat-demo",
            "-chat-demo-markdown-tables"
        ]
        app.launch()

        XCTAssertTrue(app.buttons["selectAgent"].waitForExistence(timeout: 8))
        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))

        let rawPipePredicate = NSPredicate(format: "label CONTAINS '|---|---|' OR label CONTAINS '| --- | ---: |' OR label CONTAINS '| Name | Count |'")
        XCTAssertFalse(app.staticTexts.matching(rawPipePredicate).firstMatch.exists, "raw Markdown table syntax must not appear at largest text size")

        let applesCell = app.staticTexts["Name, Apples"].firstMatch
        XCTAssertTrue(applesCell.waitForExistence(timeout: 5), "Apples cell must exist at largest text size")
        XCTAssertGreaterThan(applesCell.frame.height, 24, "compact table cell height must scale for accessibility text")

        let window = app.windows.firstMatch.frame
        let visibleTop = scrollView.frame.minY + 100
        let visibleBottom = min(scrollView.frame.maxY - 80, window.height * 0.55)

        let parserCell = app.staticTexts["Item, Parser"].firstMatch
        let layoutCell = app.staticTexts["Item, Layout"].firstMatch
        for _ in 0..<12 where !(parserCell.exists && parserCell.frame.midY >= visibleTop && parserCell.frame.midY <= visibleBottom) {
            if parserCell.exists && parserCell.frame.midY > visibleBottom {
                scrollView.swipeUp(velocity: .slow)
            } else {
                scrollView.swipeDown(velocity: .default)
            }
        }
        XCTAssertTrue(parserCell.exists, "Parser cell must exist at largest text size")
        XCTAssertTrue(layoutCell.exists, "Layout cell must exist at largest text size")
        XCTAssertGreaterThan(parserCell.frame.height, 24, "cell height must scale for accessibility text")
        XCTAssertGreaterThan(layoutCell.frame.minY, parserCell.frame.minY + 24, "rows must not overlap at largest text size")
        XCTAssertLessThanOrEqual(parserCell.frame.width, window.width, "a single cell must wrap within screen width")

        let notesCell = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Notes, Handles pipes")).firstMatch
        XCTAssertTrue(notesCell.exists, "Notes cell must exist in the horizontal scroll container")
        if notesCell.frame.maxX > window.maxX {
            let dragY = max(visibleTop, min(parserCell.frame.midY, visibleBottom))
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: window.width * 0.85, dy: dragY))
            let end = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: window.width * 0.15, dy: dragY))
            for _ in 0..<6 where !notesCell.frame.intersects(window) {
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            XCTAssertTrue(notesCell.frame.intersects(window), "wide table must scroll horizontally to reveal rightmost column")
        }
        XCTAssertLessThanOrEqual(notesCell.frame.width, window.width, "wrapped Notes cell must not exceed screen width")
    }
}
