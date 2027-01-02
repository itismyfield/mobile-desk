import XCTest

#if targetEnvironment(simulator)
final class CallProfileTests: XCTestCase {
    @MainActor
    private func openSkills(_ app: XCUIApplication, arguments: [String] = []) {
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-language", "en"] + arguments
        app.launch()
        let labels = NSPredicate(format: "label IN %@", ["Skills", "스킬"])
        let tab = app.descendants(matching: .any).matching(labels).firstMatch
        XCTAssertTrue(tab.exists || tab.waitForExistence(timeout: 8))
        tab.tap()
        let prompt = app.buttons["profilePrompt"]
        XCTAssertTrue(prompt.exists || prompt.waitForExistence(timeout: 5))
    }

    @MainActor
    private func save(_ app: XCUIApplication) {
        let save = app.buttons["profileSave"]
        let close = app.buttons["profileCancel"]
        save.tap()
        let doneLabel = NSPredicate(format: "label IN %@", ["Done", "완료"])
        let saved = XCTNSPredicateExpectation(predicate: doneLabel, object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 5), .completed)
        close.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
    }

    @MainActor
    func testPromptCancelProtectsUnsavedChanges() {
        let app = XCUIApplication(bundleIdentifier: "org.example.MobileDesk")
        defer { app.terminate() }
        openSkills(app)
        let field = app.descendants(matching: .any)["profilePromptText"]
        let close = app.buttons["profileCancel"]
        app.buttons["profilePrompt"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let original = field.value as? String
        let draft = "Draft \(Int.random(in: 100000...999999))"
        field.tap()
        field.typeText(draft)
        close.tap()
        guard app.alerts.firstMatch.waitForExistence(timeout: 5) else {
            return XCTFail("Cancel should ask before discarding the draft")
        }
        app.alerts.buttons["Keep editing"].tap()
        XCTAssertTrue((field.value as? String)?.contains(draft) == true)
        close.tap()
        app.alerts.buttons["Discard"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        app.buttons["profilePrompt"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, original)
        close.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMemoryReturnSubmitsSearch() {
        let app = XCUIApplication(bundleIdentifier: "org.example.MobileDesk")
        defer { app.terminate() }
        openSkills(app)
        app.buttons["profileMemento"].tap()
        let endpoint = app.textFields["mementoEndpoint"]
        XCTAssertTrue(endpoint.waitForExistence(timeout: 5))
        endpoint.tap()
        endpoint.typeText("invalid")
        let query = app.textFields["mementoQuery"]
        query.tap()
        query.typeText("example\n")
        let status = app.staticTexts["mementoStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Check the HTTPS MCP address.")
    }

    @MainActor
    func testPromptPersistsAndClears() throws {
        let app = XCUIApplication(bundleIdentifier: "org.example.MobileDesk")
        let field = app.descendants(matching: .any)["profilePromptText"]
        let prompt = "Desk \(Int.random(in: 100000...999999))"
        func openPrompt() {
            openSkills(app)
            app.buttons["profilePrompt"].tap()
            XCTAssertTrue(field.exists || field.waitForExistence(timeout: 5))
        }
        defer { app.terminate() }
        openPrompt()
        let original = field.value as? String
        let blank = original?.isEmpty == true || (original != nil && original == field.placeholderValue)
        try XCTSkipUnless(blank, "Requires a blank test prompt")
        field.tap()
        field.typeText(prompt)
        guard field.value as? String == prompt else { return XCTFail("Incomplete test prompt") }
        save(app)
        openPrompt()
        guard field.value as? String == prompt else { return XCTFail("Missing saved prompt") }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.95)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: prompt.count + 4))
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == '' OR value == %@", original ?? ""), object: field
        )
        guard XCTWaiter.wait(for: [cleared], timeout: 5) == .completed else {
            return XCTFail("Incomplete test prompt removal: \(field.value as? String ?? "")")
        }
        save(app)
        openPrompt()
        XCTAssertTrue(field.value as? String == original)
    }

    @MainActor
    func testMemoryRejectsSecretsAndDeletes() throws {
        let app = XCUIApplication(bundleIdentifier: "org.example.MobileDesk")
        defer { app.terminate() }
        openSkills(app, arguments: ["-memory-demo", "sample"])
        app.buttons["profileMemento"].tap()
        let saved = app.staticTexts["Bike rack"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))

        app.buttons["New memory"].tap()
        let topic = app.textFields["mementoTopic"]
        XCTAssertTrue(topic.waitForExistence(timeout: 5))
        topic.tap()
        topic.typeText("Note")
        let content = app.descendants(matching: .any)["mementoContent"]
        let status = app.staticTexts["mementoStatus"]
        for secret in ["password is test1234", "verification code 482913", "card 4111 1111 1111 1111"] {
            for _ in 0..<5 where !content.exists || content.frame.minY < app.buttons["mementoClose"].frame.maxY {
                app.swipeDown(velocity: .slow)
            }
            content.tap()
            if let old = content.value as? String, old != content.placeholderValue {
                content.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.95)).tap()
                content.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
            }
            content.typeText(secret)
            XCTAssertEqual(content.value as? String, secret)
            app.buttons["mementoRemember"].tap()
            XCTAssertTrue(status.waitForExistence(timeout: 5), secret)
            XCTAssertTrue(status.label.hasPrefix("Sensitive information"), secret)
            XCTAssertTrue(status.isHittable, secret)
            if app.keyboards.firstMatch.exists {
                XCTAssertLessThanOrEqual(status.frame.maxY, app.keyboards.firstMatch.frame.minY, secret)
            }
        }

        for _ in 0..<5 where !(saved.exists && saved.isHittable) { app.swipeDown() }
        XCTAssertTrue(saved.exists && saved.isHittable)
        XCTAssertFalse(app.staticTexts["Note"].exists)
        saved.tap()
        let delete = app.buttons["mementoDelete-sample"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.alerts.buttons["Delete sample memory"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["mementoCallStartEmpty"].waitForExistence(timeout: 5))
        XCTAssertFalse(saved.exists)
    }

    @MainActor
    func testSkillValidationPersistenceAndDeletion() throws {
        let app = XCUIApplication(bundleIdentifier: "org.example.MobileDesk")
        let title = "Desk \(Int.random(in: 100000...999999))"
        let row = app.buttons["profileSkill-0"]
        let name = app.textFields["profileSkillTitle"]
        let steps = app.descendants(matching: .any)["profileSkillSteps"]
        let toggle = app.switches.matching(identifier: "profileSkillEnabled").firstMatch

        func changeToggle(to expected: String) {
            let control = toggle.switches.firstMatch
            if control.exists {
                control.tap()
            } else {
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                    .withOffset(CGVector(dx: -30, dy: 0)).tap()
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }

        func openFixture() -> Bool {
            openSkills(app)
            guard row.exists || row.waitForExistence(timeout: 5) else { return false }
            row.tap()
            return (name.exists || name.waitForExistence(timeout: 5)) && name.value as? String == title
        }

        func removeFixture() {
            guard (name.exists && name.value as? String == title) || openFixture() else {
                return XCTFail("Cannot identify the test skill for cleanup")
            }
            app.buttons["profileDelete"].tap()
            let confirm = NSPredicate(format: "label IN %@", ["Delete skill", "스킬 삭제"])
            let button = app.alerts.buttons.matching(confirm).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
            openSkills(app)
            XCTAssertFalse(row.exists)
        }

        defer { app.terminate() }
        openSkills(app)
        try XCTSkipIf(row.exists, "Requires an empty test skill list")
        app.buttons["profileAdd"].tap()
        app.buttons["profileSave"].tap()
        let done = app.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Done", "완료"])).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        name.tap()
        name.typeText(title)
        steps.tap()
        steps.typeText("Read once")
        guard name.value as? String == title else { return XCTFail("Incomplete test title") }
        save(app)
        defer { removeFixture() }

        guard openFixture() else { return XCTFail("Missing saved skill") }
        XCTAssertTrue(steps.value as? String == "Read once")
        XCTAssertEqual(toggle.value as? String, "1")
        changeToggle(to: "0")
        save(app)

        guard openFixture() else { return XCTFail("Missing disabled skill") }
        XCTAssertEqual(toggle.value as? String, "0")
    }
}
#endif
