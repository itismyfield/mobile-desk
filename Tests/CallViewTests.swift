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
                guard tab.waitForExistence(timeout: 8) else { return XCTFail("Missing tab \(label)") }
                tab.tap()
                XCTAssertTrue(element.waitForExistence(timeout: 5))
                XCTAssertEqual(app.state, .runningForeground)
            }

            func checkCall() {
                let status = app.staticTexts["callStatus"]
                open(korean ? "통화" : "Call", showing: status)
                XCTAssertEqual(status.label, korean ? "WebRTC 미연결 · 오프라인 미리보기" : "WebRTC not linked · Offline preview")
                let start = app.buttons["callStartButton"]
                XCTAssertTrue(start.waitForExistence(timeout: 5))
                XCTAssertEqual(start.label, korean ? "통화 시작" : "Start call")
                XCTAssertFalse(start.isEnabled)
                XCTAssertFalse(app.buttons["callStopButton"].exists)
                let account = app.staticTexts["callSignInRequired"]
                if !account.exists { app.swipeUp(velocity: .slow) }
                XCTAssertTrue(account.waitForExistence(timeout: 5))
                XCTAssertEqual(account.label, korean ? "ChatGPT 로그인 필요" : "ChatGPT sign-in required")
                let login = app.buttons["callSignInButton"]
                XCTAssertTrue(login.waitForExistence(timeout: 5))
                XCTAssertEqual(login.label, korean ? "로그인" : "Sign in")
                XCTAssertFalse(app.buttons["callSignOutButton"].exists)

                func row(_ identifier: String) -> String {
                    let element = app.descendants(matching: .any)[identifier].firstMatch
                    if !element.waitForExistence(timeout: 2) { app.swipeUp() }
                    XCTAssertTrue(element.waitForExistence(timeout: 5), identifier)
                    return element.label + " " + (element.value as? String ?? "")
                }

                XCTAssertTrue(row("callAudioMode").contains("A2DP"))
                XCTAssertTrue(row("callSkillCount").contains(korean ? "활성 스킬" : "Active skills"))
                for _ in 0..<3 where !status.isHittable { app.swipeDown() }
                XCTAssertTrue(status.isHittable)
                XCTAssertEqual(app.state, .runningForeground)
            }

            checkCall()
            open(korean ? "대화" : "Chat", showing: app.textFields["bridgeAddress"])
            checkCall()
            open(korean ? "스킬" : "Skills", showing: app.buttons["profilePrompt"])
            checkCall()
            open(korean ? "설정" : "Settings", showing: app.buttons["preview"])
            checkCall()
        }
    }
}
