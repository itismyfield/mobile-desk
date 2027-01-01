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
}
