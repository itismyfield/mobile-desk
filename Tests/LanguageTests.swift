import XCTest

final class LanguageTests: XCTestCase {
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, swipeDown: Bool = false) {
        for _ in 0..<5 {
            if element.waitForExistence(timeout: 1) && element.isHittable { return }
            if swipeDown {
                app.swipeDown(velocity: .slow)
            } else {
                app.swipeUp(velocity: .slow)
            }
        }
        XCTAssertTrue(element.isHittable)
    }

    @MainActor
    private func selectTab(_ labels: [String], in app: XCUIApplication) {
        let names = NSPredicate(format: "label IN %@", labels)
        let tab = app.descendants(matching: .any).matching(names).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.tap()
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        selectTab(["Settings", "설정"], in: app)
        reveal(app.buttons["English"], in: app)
    }

    @MainActor
    func testLanguageSwitchAndRelaunch() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openSettings(app)
        app.buttons["English"].tap()
        XCTAssertEqual(app.buttons["preview"].label, "Play sample")
        let field = app.descendants(matching: .any)["sample"]
        let original = field.value as? String
        XCTAssertNotNil(original)
        app.buttons["한국어"].tap()
        XCTAssertEqual(app.buttons["preview"].label, "미리 듣기")
        XCTAssertEqual(field.value as? String, original)
        app.terminate()
        app.launch()
        openSettings(app)
        XCTAssertEqual(app.buttons["preview"].label, "미리 듣기")
        app.buttons["English"].tap()
        XCTAssertEqual(app.buttons["preview"].label, "Play sample")
        app.buttons["System"].tap()
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testFinishOnPausePersistsAndKeepsDraftIdleAcrossLanguages() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-speechLocale", "en"]
        let toggle = app.switches.matching(identifier: "finishOnPause").firstMatch
        let draft = app.descendants(matching: .any)["draft"]

        func openChat() {
            selectTab(["Chat", "대화"], in: app)
            reveal(toggle, in: app)
        }

        func checkSpokenEnglish(_ name: String) {
            let picker = app.descendants(matching: .any)["dictationLanguage"]
            XCTAssertTrue(picker.waitForExistence(timeout: 4))
            let displayed = picker.label + (picker.value as? String ?? "")
            XCTAssertTrue(displayed.contains(name), displayed)
        }

        func setFinishOnPause(_ value: String) {
            reveal(toggle, in: app)
            guard toggle.isHittable, toggle.value as? String != value else { return }
            let control = toggle.switches.firstMatch
            if control.exists {
                control.tap()
            } else {
                let trailing = toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                trailing.withOffset(CGVector(dx: -30, dy: 0)).tap()
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }

        func assertIdleDraft(_ dictate: String, send: String) {
            reveal(draft, in: app, swipeDown: true)
            XCTAssertEqual(draft.value as? String, "Unsent")
            XCTAssertTrue(draft.isEnabled)
            reveal(app.buttons["dictate"], in: app)
            XCTAssertEqual(app.buttons["dictate"].label, dictate)
            XCTAssertEqual(app.buttons["send"].label, send)
            XCTAssertFalse(app.buttons["send"].isEnabled)
            XCTAssertFalse(app.buttons["cancelWait"].exists)
            XCTAssertFalse(app.buttons["resume"].exists)
            XCTAssertFalse(app.staticTexts["answer"].exists)
        }

        app.launch()
        openSettings(app)
        let system = app.buttons.matching(NSPredicate(format: "label IN %@", ["System", "시스템"])).firstMatch
        let languages = [system, app.buttons["English"], app.buttons["한국어"]]
        let originalLanguage = try XCTUnwrap(languages.first { $0.isSelected })
        app.buttons["English"].tap()
        openChat()
        defer {
            openSettings(app)
            originalLanguage.tap()
        }

        XCTAssertEqual(toggle.label, "Stop dictation after a pause")
        checkSpokenEnglish("English")
        let original = try XCTUnwrap(toggle.value as? String)
        guard original == "0" || original == "1" else { return XCTFail("Unexpected switch value") }
        defer { setFinishOnPause(original) }
        let changed = original == "0" ? "1" : "0"
        setFinishOnPause(changed)
        app.terminate()
        app.launch()
        reveal(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, changed)
        setFinishOnPause("1")

        reveal(draft, in: app, swipeDown: true)
        draft.tap()
        draft.typeText("Unsent")
        app.navigationBars.buttons["Done"].tap()
        assertIdleDraft("Dictate", send: "Send")
        openSettings(app)
        app.buttons["한국어"].tap()
        openChat()
        XCTAssertEqual(toggle.label, "말이 끝나면 받아쓰기 중지")
        checkSpokenEnglish("영어")
        XCTAssertEqual(toggle.value as? String, "1")
        assertIdleDraft("받아쓰기", send: "보내기")
    }
    #endif
}
