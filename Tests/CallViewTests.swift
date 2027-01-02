import XCTest

final class CallViewTests: XCTestCase {
    @MainActor
    func testOfflineCallAcrossTabs() {
        continueAfterFailure = false
        for language in ["en", "ko"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-AppleLanguages", "(\(language))", "-language", language,
                "-callAudioRouteMode", "a2dp"
            ]
            app.launch()
            defer { app.terminate() }
            let korean = language == "ko"

            func open(_ label: String, showing element: XCUIElement) {
                let name = NSPredicate(format: "label == %@", label)
                let tab = app.descendants(matching: .any).matching(name).firstMatch
                guard tab.exists || tab.waitForExistence(timeout: 8) else { return XCTFail("Missing tab \(label)") }
                tab.tap()
                XCTAssertTrue(element.exists || element.waitForExistence(timeout: 5))
                XCTAssertEqual(app.state, .runningForeground)
            }

            let status = app.staticTexts["callStatus"]
            let start = app.buttons["callStartButton"]

            func openCall() {
                open(korean ? "통화" : "Call", showing: status)
                XCTAssertEqual(status.label, korean ? "WebRTC 미연결 · 오프라인 미리보기" : "WebRTC not linked · Offline preview")
                XCTAssertTrue(start.exists || start.waitForExistence(timeout: 5))
                XCTAssertEqual(start.label, korean ? "통화 시작" : "Start call")
                XCTAssertFalse(start.isEnabled)
            }

            func checkDetails() {
                let account = app.staticTexts["callSignInRequired"]
                XCTAssertTrue(account.exists || account.waitForExistence(timeout: 5))
                XCTAssertEqual(account.label, korean ? "ChatGPT 로그인 필요" : "ChatGPT sign-in required")
                let login = app.buttons["callSignInButton"]
                XCTAssertTrue(login.exists || login.waitForExistence(timeout: 5))
                XCTAssertEqual(login.label, korean ? "로그인" : "Sign in")
                XCTAssertFalse(app.buttons["callSignOutButton"].exists)
                XCTAssertFalse(app.buttons["callStopButton"].exists)

                let notifications = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
                func row(_ identifier: String) -> String {
                    let element = app.descendants(matching: .any)[identifier].firstMatch
                    let deadline = Date().addingTimeInterval(30)
                    while !element.exists && Date() < deadline {
                        if notifications.exists { notifications.buttons.firstMatch.tap() } else { app.swipeUp() }
                    }
                    XCTAssertTrue(element.exists, identifier)
                    return element.label + " " + (element.value as? String ?? "")
                }

                XCTAssertTrue(row("callAudioMode").contains("A2DP"))
                XCTAssertTrue(row("callSkillCount").contains(korean ? "활성 스킬" : "Active skills"))
                for _ in 0..<3 where !status.isHittable { app.swipeDown() }
                XCTAssertTrue(status.isHittable)
                XCTAssertFalse(app.staticTexts["diagnosticErrorCode"].exists, "Opening the Call tab showed an error")
            }

            openCall()
            checkDetails()
            open(korean ? "대화" : "Chat", showing: app.textFields["bridgeAddress"])
            openCall()
            open(korean ? "스킬" : "Skills", showing: app.buttons["profilePrompt"])
            openCall()
            open(korean ? "설정" : "Settings", showing: app.buttons["preview"])
            openCall()
        }
    }

    @MainActor
    func testStartButtonShowsWholeLabel() throws {
        for look in Look.all {
            let app = XCUIApplication()
            app.launchArguments = look.launchArguments
            app.launch()
            defer { app.terminate() }
            XCTAssertTrue(openTab(["Call", "통화"], in: app), look.name)
            let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            if permission.waitForExistence(timeout: 2) { permission.buttons.firstMatch.tap() }

            let start = app.buttons["callStartButton"]
            let tabBar = app.tabBars.firstMatch
            reveal(start, in: app, above: tabBar.exists && tabBar.frame.minY > app.frame.midY ? tabBar : nil)
            attach(app.screenshot(), named: "start \(look.name)")
            XCTAssertFalse(hasEllipsis(try pixels(of: start.screenshot())), "\(look.name) cuts the start label short")
        }
    }

    @MainActor
    func testTypedCallReplyAndMemoryNoticeAppearOnScreen() {
        continueAfterFailure = false
        for large in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR", "-language", "ko",
                "-UIPreferredContentSizeCategoryName",
                large ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
                "-memory-demo", "sample", "-call-reply-demo"
            ]
            app.launch()
            defer { app.terminate() }
            if UIDevice.current.userInterfaceIdiom == .pad {
                XCUIDevice.shared.orientation = .landscapeLeft
            }

            func bringIntoView(_ element: XCUIElement, searchUpFirst: Bool = false) {
                let tabBar = app.tabBars.firstMatch
                let bottomLimit = tabBar.exists && tabBar.frame.minY > app.frame.midY ? tabBar.frame.minY : app.frame.maxY
                func visible() -> Bool {
                    element.exists && element.isHittable && element.frame.maxY <= bottomLimit
                }
                if visible() { return }
                if searchUpFirst {
                    for _ in 0..<8 where !visible() {
                        if element.exists { break }
                        app.swipeDown()
                    }
                }
                for _ in 0..<8 where !visible() {
                    if element.exists {
                        let offset = app.frame.midY - element.frame.midY
                        let limit = app.frame.height * 0.35
                        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                        let end = start.withOffset(CGVector(dx: 0, dy: min(max(offset, -limit), limit)))
                        start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.1)
                    } else {
                        app.swipeUp()
                    }
                }
                XCTAssertTrue(visible(), "could not reveal element (large=\(large))")
            }

            let memoriesButton = app.buttons["callInjectedMemoriesButton"]
            bringIntoView(memoriesButton)
            memoriesButton.tap()
            let closeMemories = app.buttons["injectedMemoriesClose"]
            XCTAssertTrue(closeMemories.waitForExistence(timeout: 5), "memories sheet did not open")
            let bikeRack = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Bike rack")).firstMatch
            XCTAssertTrue(bikeRack.waitForExistence(timeout: 5), "missing Bike rack in memories sheet")
            closeMemories.tap()

            func send(_ text: String, searchUpFirst: Bool = false) {
                let field = app.textFields["callTextInput"]
                bringIntoView(field, searchUpFirst: searchUpFirst)
                field.tap()
                field.typeText(text)
                let button = app.buttons["callTextSendButton"]
                XCTAssertTrue(button.waitForExistence(timeout: 5), "missing send button (large=\(large))")
                XCTAssertTrue(button.isHittable, "send button covered by keyboard (large=\(large))")
                button.tap()
            }

            func assertVisible(_ element: XCUIElement, _ label: String) {
                XCTAssertTrue(element.waitForExistence(timeout: 8), "missing \(label) (large=\(large))")
                let keyboardFrame = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame : .zero
                let navFrame = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame : .zero
                XCTAssertTrue(
                    element.isHittable,
                    "off-screen \(label) (large=\(large)): frame=\(element.frame) keyboard=\(keyboardFrame) nav=\(navFrame)"
                )
                if app.keyboards.firstMatch.exists {
                    XCTAssertLessThanOrEqual(
                        element.frame.maxY, keyboardFrame.minY,
                        "covered by keyboard \(label) (large=\(large)): frame=\(element.frame) keyboard=\(keyboardFrame)"
                    )
                }
                if app.navigationBars.firstMatch.exists {
                    XCTAssertGreaterThanOrEqual(
                        element.frame.minY, navFrame.maxY - 2,
                        "above nav bar \(label) (large=\(large)): frame=\(element.frame) nav=\(navFrame)"
                    )
                }
            }

            send("sample check 157", searchUpFirst: true)
            let reply = app.descendants(matching: .any)["callInkText"].firstMatch
            assertVisible(reply, "call reply 751")
            XCTAssertTrue(reply.label.contains("751"), "unexpected reply label: \(reply.label)")
            attach(app.screenshot(), named: "call-reply-\(large ? "large" : "normal")")

            send("remember 258")
            let notice = app.descendants(matching: .any)["callMemoryNotice"].firstMatch
            assertVisible(notice, "memory notice")
            XCTAssertTrue(notice.label.contains("기억했습니다 ·"), "unexpected memory notice: \(notice.label)")
            attach(app.screenshot(), named: "call-memory-notice-\(large ? "large" : "normal")")
        }
    }

    private func hasEllipsis(_ pixels: Pixels) -> Bool {
        let counts = counts(of: pixels, in: pixels.all)
        let background = luminance(background(of: counts))
        let inks = Set(counts.keys.filter { ratio(luminance($0), background) > 1.3 })
        var unseen = pixels.colors.map { inks.contains($0) }
        var dots: [Area] = []
        for first in unseen.indices where unseen[first] {
            unseen[first] = false
            var queue = [first]
            var x = first % pixels.width..<first % pixels.width + 1
            var y = first / pixels.width..<first / pixels.width + 1
            while let index = queue.popLast() {
                let (column, row) = (index % pixels.width, index / pixels.width)
                x = min(x.lowerBound, column)..<max(x.upperBound, column + 1)
                y = min(y.lowerBound, row)..<max(y.upperBound, row + 1)
                for (nextColumn, nextRow) in [(column - 1, row), (column + 1, row), (column, row - 1), (column, row + 1)]
                where (0..<pixels.width).contains(nextColumn) && (0..<pixels.height).contains(nextRow) {
                    let next = nextRow * pixels.width + nextColumn
                    if unseen[next] {
                        unseen[next] = false
                        queue.append(next)
                    }
                }
            }
            if x.count > 2, abs(x.count - y.count) <= 2 { dots.append(Area(x: x, y: y)) }
        }
        return dots.contains { dot in
            dots.filter {
                abs($0.y.lowerBound - dot.y.lowerBound) <= 1 && abs($0.x.count - dot.x.count) <= 2
                    && abs($0.x.lowerBound - dot.x.lowerBound) <= 8 * dot.x.count
            }.count >= 3
        }
    }
}
