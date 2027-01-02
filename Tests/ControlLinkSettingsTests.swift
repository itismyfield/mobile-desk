import XCTest

final class ControlLinkSettingsTests: XCTestCase {
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<15 {
            if element.exists && element.isHittable { return }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.05)
        }
    }

    @MainActor
    private func openVPNSettings(language: String, locale: String, expectedStatus: String, expectedLastEnd: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", locale, "-language", language, "-vpn-link-demo"]
        app.launch()
        defer { app.terminate() }

        let settingsLabels = NSPredicate(format: "label IN %@", ["Settings", "설정"])
        let settingsTab = app.descendants(matching: .any).matching(settingsLabels).firstMatch
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 8))
        let nextPage = app.buttons.matching(NSPredicate(format: "label IN %@", ["Next Page", "다음 페이지"])).firstMatch
        if nextPage.exists, settingsTab.frame.intersects(nextPage.frame) {
            nextPage.tap()
        }
        settingsTab.tap()

        let vpnLink = app.descendants(matching: .any)["settingsTailscaleLink"].firstMatch
        reveal(vpnLink, in: app)
        XCTAssertTrue(vpnLink.waitForExistence(timeout: 5))
        vpnLink.tap()

        let agent = app.descendants(matching: .any)["controlTurnAgent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 5))
        XCTAssertTrue("\(agent.label) \(agent.value as? String ?? "")".contains("Desk"))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "turn-\(language)"
        shot.lifetime = .keepAlways
        add(shot)

        let lastEnd = app.descendants(matching: .any)["proxyLastLinkEndValue"].firstMatch
        reveal(lastEnd, in: app)
        XCTAssertTrue(lastEnd.waitForExistence(timeout: 5))

        let statusRow = app.descendants(matching: .any)["proxyRelayStatusValue"].firstMatch
        XCTAssertTrue(statusRow.exists)
        let statusText = "\(statusRow.label) \(statusRow.value as? String ?? "")"
        XCTAssertTrue(statusText.contains(expectedStatus), "unexpected status text: \(statusText)")

        let lastEndText = "\(lastEnd.label) \(lastEnd.value as? String ?? "")"
        XCTAssertTrue(lastEndText.contains(expectedLastEnd), "unexpected last link end text: \(lastEndText)")

        if let outDir = ProcessInfo.processInfo.environment["CONTROL_LINK_SHOT_DIR"], !outDir.isEmpty {
            let name = ProcessInfo.processInfo.environment["CONTROL_LINK_SHOT_NAME"] ?? "vpn-\(language)"
            let url = URL(fileURLWithPath: outDir).appendingPathComponent("\(name)-\(language).png")
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: outDir), withIntermediateDirectories: true)
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
        }
    }

    @MainActor
    func testLastDisconnectRowInKoreanAndEnglish() {
        openVPNSettings(language: "ko", locale: "ko_KR", expectedStatus: "연결됨", expectedLastEnd: "VPN 꺼짐")
        openVPNSettings(language: "en", locale: "en_US", expectedStatus: "Connected", expectedLastEnd: "VPN stopped")
    }
}
