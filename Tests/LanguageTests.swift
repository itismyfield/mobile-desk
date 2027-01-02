import XCTest

final class LanguageTests: XCTestCase {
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

    @MainActor
    func testSelectedLanguageStandsOut() throws {
        for look in Look.all where look.language == "en" {
            let app = XCUIApplication()
            app.launchArguments = look.launchArguments
            app.launch()
            defer { app.terminate() }
            XCTAssertTrue(openTab(["Settings"], in: app), look.name)

            func fill(of button: XCUIElement) throws -> Double {
                reveal(button, in: app)
                let pixels = try pixels(of: button.screenshot())
                return luminance(background(of: counts(of: pixels, in: pixels.all)))
            }

            let track = try fill(of: app.buttons["System"])
            let english = app.buttons["English"]
            let selected = try fill(of: english)
            XCTAssertTrue(english.isSelected, look.name)
            let screenshot = app.screenshot()
            attach(screenshot, named: "language \(look.name)")
            let screen = try pixels(of: screenshot)
            let margin = Area(x: 0..<8, y: 0..<screen.height)
            let behind = luminance(background(of: counts(of: screen, in: margin)))

            XCTAssertGreaterThan(selected, track, look.name)
            XCTAssertGreaterThan(ratio(selected, track), look.dark ? 3 : 1.1, look.name)
            if look.dark { XCTAssertGreaterThan(ratio(selected, behind), 3, look.name) }
        }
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
            revealToggle()
        }

        func revealToggle() {
            reveal(toggle, in: app, above: app.buttons["dictate"])
        }

        func checkSpokenEnglish(_ name: String) {
            let picker = app.descendants(matching: .any)["dictationLanguage"]
            XCTAssertTrue(picker.waitForExistence(timeout: 4))
            let displayed = picker.label + (picker.value as? String ?? "")
            XCTAssertTrue(displayed.contains(name), displayed)
        }

        func setFinishOnPause(_ value: String) {
            revealToggle()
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
            reveal(draft, in: app)
            XCTAssertEqual(draft.value as? String, "Unsent")
            XCTAssertTrue(draft.isEnabled)
            reveal(app.buttons["dictate"], in: app)
            XCTAssertEqual(app.buttons["dictate"].label, dictate)
            XCTAssertEqual(app.buttons["send"].label, send)
            XCTAssertFalse(app.buttons["send"].isEnabled)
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
        revealToggle()
        XCTAssertEqual(toggle.value as? String, changed)
        setFinishOnPause("1")

        reveal(draft, in: app)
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
