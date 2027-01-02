import XCTest

final class VPNRelayStatusUITests: XCTestCase {
    @MainActor
    func testPausedWinsOverConnectedAndResumesWithoutRefresh() throws {
        continueAfterFailure = false
        let looks = [
            Look(language: "ko", dark: false, largestText: false),
            Look(language: "ko", dark: false, largestText: true),
            Look(language: "en", dark: false, largestText: false),
            Look(language: "en", dark: true, largestText: true)
        ]
        for look in looks {
            let app = XCUIApplication()
            app.launchArguments = look.launchArguments + ["-vpn-relay-demo", "paused"]
            app.launch()
            defer { app.terminate() }
            let korean = look.language == "ko"

            openVPNSettings(in: app, korean: korean)

            let status = app.descendants(matching: .any)["proxyRelayStatusValue"].firstMatch
            scrollTo(status, in: app)
            let pausedLabel = status.label
            XCTAssertTrue(
                pausedLabel.contains(korean ? "Mac 조작 멈춤" : "Mac control paused"),
                "\(look.name): expected paused state in VoiceOver label, got \(pausedLabel)"
            )
            XCTAssertTrue(
                pausedLabel.contains(korean ? "재개" : "Resume"),
                "\(look.name): expected resume guidance in VoiceOver label, got \(pausedLabel)"
            )
            XCTAssertFalse(
                pausedLabel.contains(korean ? "연결됨" : "Connected"),
                "\(look.name): paused must win over Connected, got \(pausedLabel)"
            )
            attach(app.screenshot(), named: "vpn-paused-\(look.name)")

            let peerRow = app.descendants(matching: .any)["proxyMacPeerRow.100.64.0.10"].firstMatch
            scrollTo(peerRow, in: app)
            XCTAssertTrue(
                peerRow.label.contains(korean ? "허용됨 · 멈춤" : "Allowed · Paused"),
                "\(look.name): expected paused peer state, got \(peerRow.label)"
            )

            let resumeButton = app.buttons["proxyResumeControlButton"]
            scrollTo(resumeButton, in: app)
            XCTAssertEqual(resumeButton.label, korean ? "Mac 조작 재개" : "Resume Mac Control")
            resumeButton.tap()

            let resumedPredicate = NSPredicate(
                format: "label CONTAINS %@",
                korean ? "Mac 조작 가능" : "Mac control ready"
            )
            let resumedExpectation = XCTNSPredicateExpectation(predicate: resumedPredicate, object: status)
            XCTAssertEqual(
                XCTWaiter.wait(for: [resumedExpectation], timeout: 5),
                .completed,
                "\(look.name): status did not update immediately after Resume without Refresh; label=\(status.label)"
            )
            XCTAssertTrue(
                status.label.contains(korean ? "허용한 Mac이 지금 이 기기를 조작할 수 있습니다." : "Allowed Macs can control this device now."),
                "\(look.name): expected ready guidance, got \(status.label)"
            )
            XCTAssertFalse(resumeButton.exists, "\(look.name): Resume button should disappear once resumed")
            scrollTo(status, in: app)
            attach(app.screenshot(), named: "vpn-ready-\(look.name)")
            scrollTo(peerRow, in: app)
            XCTAssertTrue(
                peerRow.label.contains(korean ? "조작할 수 있음" : "Ready to control"),
                "\(look.name): expected ready peer state after resume, got \(peerRow.label)"
            )
        }
    }

    @MainActor
    func testLinkNotOpenShowsAirplaneModeGuidanceWhenNeeded() throws {
        continueAfterFailure = false
        let cases: [(mode: String, look: Look, koExpected: String, enExpected: String)] = [
            ("cellular", Look(language: "ko", dark: false, largestText: false), "비행기 모드를 잠깐 켰다 끄세요.", "Turn Airplane Mode on briefly, then off."),
            ("cellular", Look(language: "ko", dark: false, largestText: true), "비행기 모드를 잠깐 켰다 끄세요.", "Turn Airplane Mode on briefly, then off."),
            ("cellular", Look(language: "en", dark: false, largestText: false), "비행기 모드를 잠깐 켰다 끄세요.", "Turn Airplane Mode on briefly, then off."),
            ("wifi", Look(language: "ko", dark: false, largestText: false), "제어 연결", "control link"),
            ("wifi", Look(language: "en", dark: false, largestText: false), "제어 연결", "control link")
        ]
        for item in cases {
            let app = XCUIApplication()
            app.launchArguments = item.look.launchArguments + ["-vpn-relay-demo", item.mode]
            app.launch()
            defer { app.terminate() }
            let korean = item.look.language == "ko"

            openVPNSettings(in: app, korean: korean)

            let status = app.descendants(matching: .any)["proxyRelayStatusValue"].firstMatch
            scrollTo(status, in: app)
            let label = status.label
            XCTAssertTrue(
                label.contains(korean ? "연결 아직 안 열림" : "Link not open yet"),
                "\(item.mode) \(item.look.name): expected not-open status, got \(label)"
            )
            XCTAssertTrue(
                label.contains(korean ? item.koExpected : item.enExpected),
                "\(item.mode) \(item.look.name): expected next step guidance, got \(label)"
            )
            attach(app.screenshot(), named: "vpn-\(item.mode)-\(item.look.name)")
        }
    }

    @MainActor
    private func openVPNSettings(in app: XCUIApplication, korean: Bool) {
        XCTAssertTrue(openTab(korean ? ["설정", "Settings"] : ["Settings", "설정"], in: app))
        let link = app.buttons["settingsTailscaleLink"]
        scrollTo(link, in: app)
        link.tap()
        XCTAssertTrue(app.navigationBars["Mobile Desk VPN"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        let tabBar = app.tabBars.firstMatch
        let coverMinY = tabBar.exists && tabBar.frame.minY > app.frame.midY ? tabBar.frame.minY : app.frame.maxY
        let navBar = app.navigationBars.firstMatch
        let topLimit = navBar.exists ? navBar.frame.maxY : app.frame.minY
        let visibleMidY = (topLimit + coverMinY) / 2
        func isVisible() -> Bool {
            guard element.exists && element.isHittable else { return false }
            let frame = element.frame
            let visibleTop = max(frame.minY, topLimit)
            let visibleBottom = min(frame.maxY, coverMinY)
            let visibleHeight = max(0, visibleBottom - visibleTop)
            let required = min(frame.height * 0.7, (coverMinY - topLimit) * 0.45)
            return visibleHeight >= required
        }
        for _ in 0..<25 {
            if isVisible() { return }
            if element.exists {
                let offset = visibleMidY - element.frame.midY
                let limit = app.frame.height * 0.35
                let delta = min(max(offset, -limit), limit)
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let end = start.withOffset(CGVector(dx: 0, dy: delta))
                start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.05)
            } else {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
                start.press(forDuration: 0, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.05)
            }
        }
        XCTAssertTrue(
            isVisible(),
            "Could not reveal \(element.identifier) frame=\(element.frame) top=\(topLimit) bottom=\(coverMinY)"
        )
    }
}
