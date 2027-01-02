import XCTest

final class AccessibilityAuditTests: XCTestCase {
    private struct Look {
        let language: String
        let dark: Bool
        let largestText: Bool

        var name: String { "\(language)-\(dark ? "dark" : "light")-\(largestText ? "max" : "std")" }
    }

    private struct TextItem: Equatable {
        let label: String
        let frame: CGRect
        let clip: CGRect
        let enabled: Bool
        let inBar: Bool
    }

    private struct FixedText {
        let label: String
        let height: CGFloat
        let message: String
    }

    private struct ElementKey: Hashable {
        let type: XCUIElement.ElementType.RawValue
        let identifier: String
        let label: String
        let frame: String

        @MainActor init(_ element: any XCUIElementAttributes) {
            type = element.elementType.rawValue
            identifier = element.identifier
            label = element.label
            frame = "\(element.frame.integral)"
        }
    }

    private struct Pixels {
        let width: Int
        let height: Int
        let colors: [UInt32]
    }

    private struct Area: Equatable {
        let x: Range<Int>
        let y: Range<Int>
    }

    private struct Accepted {
        let audit: XCUIAccessibilityAuditType
        let screens: [String]
        let elements: [String]
        let reason: String
    }

    private static let audits: [XCUIAccessibilityAuditType] = [
        .hitRegion, .elementDetection, .sufficientElementDescription, .trait, .dynamicType, .textClipped
    ]

    private static let replacedAudits: [(audit: XCUIAccessibilityAuditType, reason: String)] = [
        (.contrast, "It fails black text on white on iOS 27.3, such as the Close button. checkContrast measures every visible text instead.")
    ]

    private static let behindDeckReason =
        "XCUITest still lists the screen behind the open deck, which is hidden from VoiceOver. Findings inside the deck, without a name or from an unknown place still fail."

    private static let pinned = ["draft", "catchUpReplyTextField", "automationsCreateButton", "callAISelectorConfirmButton"]

    private static let wrapsInPhotos = "The largest-text screenshots in this test show the whole text, wrapped over several lines."

    private static let accepted: [Accepted] = [
        Accepted(
            audit: .dynamicType,
            screens: ["agent-picker", "ai-chatgpt", "ai-pc-reachable", "ai-pc-unreachable", "auto-editor", "auto-trigger"],
            elements: ["닫기", "Close", "취소", "Cancel", "저장", "Save"],
            reason: "iOS fixes the text size of buttons in a navigation bar."
        ),
        Accepted(
            audit: .dynamicType, screens: ["card-empty", "chat"],
            elements: ["Mobile Desk", "알파 비서", "Alpha 01"],
            reason: "iOS limits the text size of a title in a navigation bar."
        ),
        Accepted(
            audit: .dynamicType, screens: ["auto-editor", "call"], elements: [""],
            reason: "The audit names no element, and all text below the bars grows in the largest-text screenshots."
        ),
        Accepted(
            audit: .dynamicType,
            screens: [
                "auto-list", "card-done", "card-empty", "card-needs-reply", "card-skipped", "card-summary", "chat",
                "settings", "skills"
            ],
            elements: ["UILabel"],
            reason: "iPadOS fixes the text size of the five tabs at the top. The app itself draws no UILabel."
        ),
        Accepted(
            audit: .hitRegion, screens: ["card-done", "card-needs-reply", "card-skipped"],
            elements: [
                "변경 6건이 검증됐습니다", "6 changes passed", "여유 공간을 확보하려", "Skipped freeing disk space"
            ],
            reason: "This is body text, not a control. It fits on one line on an iPad."
        ),
        Accepted(
            audit: .textClipped, screens: ["auto-trigger"], elements: ["Cancel", "취소"],
            reason: "iOS fixes the text size of buttons in a navigation bar, so the word always fits."
        ),
        Accepted(
            audit: .textClipped, screens: ["ai-pc-reachable", "ai-pc-unreachable"],
            elements: ["claude-sonnet-5-6", "Mac에 연결되지 않습니다", "Cannot reach your Mac"], reason: wrapsInPhotos
        ),
        Accepted(
            audit: .textClipped, screens: ["auto-editor", "auto-trigger"],
            elements: ["예정 시각", "Upcoming", "실행 조건을 고르세요", "Pick when this runs"], reason: wrapsInPhotos
        ),
        Accepted(
            audit: .textClipped, screens: ["card-empty", "card-skipped", "skills"],
            elements: [
                "Mac 브리지를 연결하면", "Connect Mac Bridge", "여유 공간을 확보하려", "파일 앱에서 Markdown", "Import Markdown"
            ],
            reason: wrapsInPhotos
        ),
        Accepted(
            audit: .textClipped, screens: ["auto-editor", "call", "card-done", "card-needs-reply", "chat"], elements: [""],
            reason: "The audit names no element, and no text on these screens is cut in the largest-text screenshots."
        )
    ]

    private static let resizingAudits: XCUIAccessibilityAuditType = [.dynamicType, .textClipped]

    private static let looks: [Look] = ["ko", "en"].flatMap { language in
        [false, true].flatMap { dark in
            [false, true].map { Look(language: language, dark: dark, largestText: $0) }
        }
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
    }

    @MainActor func testChat() throws { try audit("chat", ["-chat-demo"]) { $0.buttons["selectAgent"] } }
    @MainActor func testAgentPicker() throws { try audit("agent-picker", ["-chat-demo"], tab: ["selectAgent"]) {
        $0.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'agent.'")).firstMatch
    } }
    @MainActor func testCardNeedsReply() throws { try auditDeck("needs-reply") }
    @MainActor func testCardDone() throws { try auditDeck("done") }
    @MainActor func testCardSkipped() throws { try auditDeck("skipped") }
    @MainActor func testCardSummary() throws { try auditDeck("summary") }
    @MainActor func testCardEmpty() throws { try audit("card-empty", ["-catchup-demo", "empty"]) { $0.textFields["bridgeAddress"] } }
    @MainActor func testAutomationList() throws { try audit("auto-list", ["-automations-demo", "list"]) { $0.cells.firstMatch } }
    @MainActor func testAutomationTrigger() throws { try audit("auto-trigger", ["-automations-demo", "trigger-sheet"]) { $0.buttons["triggerSheetClose"] } }
    @MainActor func testAutomationEditor() throws { try audit("auto-editor", ["-automations-demo", "editor"]) { $0.buttons["editorSave"] } }
    @MainActor func testCallAIChatGPT() throws { try auditSelector("chatgpt") }
    @MainActor func testCallAIMacReachable() throws { try auditSelector("pc-reachable") }
    @MainActor func testCallAIMacUnreachable() throws { try auditSelector("pc-unreachable") }
    @MainActor func testCall() throws { try audit("call", [], tab: ["Call", "통화"]) { $0.staticTexts["callStatus"] } }
    @MainActor func testSkills() throws { try audit("skills", [], tab: ["Skills", "스킬"]) { $0.buttons["profilePrompt"] } }
    @MainActor func testSettings() throws { try audit("settings", [], tab: ["Settings", "설정"]) { $0.buttons["preview"] } }

    @MainActor
    private func auditDeck(_ state: String) throws {
        try audit("card-\(state)", ["-catchup-demo", state]) { $0.buttons["catchUpCloseButton"] }
    }

    @MainActor
    private func auditSelector(_ state: String) throws {
        try audit("ai-\(state)", ["-model-sheet-demo", state]) {
            $0.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'callAIBackendOption'")).firstMatch
        }
    }

    @MainActor
    private func audit(
        _ screen: String, _ arguments: [String], tab: [String] = [], ready: (XCUIApplication) -> XCUIElement
    ) throws {
        var fixedText: [FixedText] = []
        let only = ProcessInfo.processInfo.environment["A11Y_LOOKS"]
        for look in Self.looks {
            if let only, look.name.range(of: only, options: .regularExpression) == nil { continue }
            let app = XCUIApplication()
            app.launchArguments = arguments + [
                "-AppleLanguages", "(\(look.language))",
                "-AppleLocale", look.language == "ko" ? "ko_KR" : "en_US",
                "-language", look.language,
                "-UIPreferredContentSizeCategoryName",
                look.largestText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
                "-appearance-demo", look.dark ? "dark" : "light"
            ]
            app.launch()
            defer {
                app.terminate()
                if look.largestText { fixedText.removeAll() }
            }
            if !tab.isEmpty {
                let item = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@ OR identifier IN %@", tab, tab)).firstMatch
                guard item.waitForExistence(timeout: 10) else {
                    XCTFail("\(screen) \(look.name) could not find \(tab)")
                    continue
                }
                let nextPage = app.buttons.matching(NSPredicate(format: "label IN %@", ["Next Page", "다음 페이지"])).firstMatch
                if nextPage.exists, item.frame.intersects(nextPage.frame) {
                    nextPage.tap()
                }
                item.tap()
            }
            guard ready(app).waitForExistence(timeout: 10) else {
                XCTFail("\(screen) \(look.name) did not open")
                continue
            }
            let permission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            if screen == "call", permission.waitForExistence(timeout: 2) { permission.buttons.firstMatch.tap() }
            Thread.sleep(forTimeInterval: 1)

            var previous: [TextItem] = []
            var heights: [String: CGFloat] = [:]
            for page in 0..<20 {
                if page > 0 {
                    if screen == "chat" { app.swipeDown(velocity: .slow) } else { app.swipeUp(velocity: .slow) }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                let deck = app.otherElements["catchUpDeck"]
                let texts = texts(in: try (deck.exists ? deck : app).snapshot())
                if texts == previous { break }
                previous = texts
                for text in texts { heights[text.label] = max(heights[text.label, default: 0], text.frame.height) }

                let place = "\(screen) \(look.name) p\(page)"
                let screenshot = XCUIScreen.main.screenshot()
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = place
                attachment.lifetime = .keepAlways
                add(attachment)
                if page == 0 { XCTAssertEqual(try isDark(screenshot), look.dark, "\(place) has the wrong appearance") }
                let window = app.windows.firstMatch.frame
                for text in texts where text.frame.minX < window.minX - 1 || text.frame.maxX > window.maxX + 1 {
                    XCTFail("\(place)\tText runs off the side\t\(text.label)\t\(text.frame)")
                }
                try checkContrast(texts, in: clearArea(of: app), on: screenshot, place: place)
                if !look.dark {
                    fixedText += try runAudit(
                        on: app, screen: screen, look: look, place: place,
                        behindDeck: deck.exists ? elementsBehindDeck(in: try app.snapshot()) : []
                    )
                }
            }
            if look.largestText {
                for text in fixedText where heights[text.label, default: 0] < text.height * 1.3 { XCTFail(text.message) }
            }
        }
    }

    @MainActor
    private func runAudit(
        on app: XCUIApplication, screen: String, look: Look, place: String, behindDeck: Set<ElementKey>
    ) throws -> [FixedText] {
        var fixedText: [FixedText] = []
        for audit in Self.audits where !look.largestText || !Self.resizingAudits.contains(audit) {
            try app.performAccessibilityAudit(for: audit) { issue in
                let element = issue.element
                let label = element?.label ?? ""
                let name = element.map { "\($0.identifier)|\($0.label)" } ?? ""
                let message = "\(place)\t\(issue.compactDescription)\t\(name)\t\(element.map { "\($0.frame)" } ?? "-")\t\(issue.detailedDescription)"
                if Self.accepted.contains(where: {
                    $0.audit == issue.auditType && $0.screens.contains(screen) && $0.elements.contains {
                        $0.isEmpty ? name.isEmpty : (name.isEmpty ? issue.detailedDescription : name).contains($0)
                    }
                }) { return true }
                if let element, behindDeck.contains(ElementKey(element)) {
                    print("\(message)\tSkipped: \(Self.behindDeckReason)")
                    return true
                }
                if issue.auditType == .dynamicType, let element, !label.isEmpty {
                    fixedText.append(FixedText(label: label, height: element.frame.height, message: message))
                } else {
                    XCTFail(message)
                }
                return true
            }
        }
        return fixedText
    }

    @MainActor
    private func checkContrast(_ texts: [TextItem], in area: CGRect, on screenshot: XCUIScreenshot, place: String) throws {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.width) / area.width
        for text in texts where text.enabled && text.clip.contains(text.frame) && (text.inBar || area.contains(text.frame)) {
            let frame = text.frame.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            guard let crop = image.cropping(to: frame) else { continue }
            let pixels = try self.pixels(of: crop)
            let whole = Area(x: 0..<pixels.width, y: 0..<pixels.height)
            let lines = pieces(of: pixels, in: whole, scale: scale).filter {
                let isRoundedCorner = ($0.x.lowerBound == 0 || $0.x.upperBound == pixels.width)
                    && ($0.y.lowerBound == 0 || $0.y.upperBound == pixels.height)
                let isSymbol = Double($0.x.count) <= 1.5 * Double($0.y.count)
                return CGFloat($0.y.count) >= 6 * scale && !isRoundedCorner && !isSymbol
            }
            for line in lines.isEmpty ? [whole] : lines {
                let ratio = contrast(of: pixels, in: line)
                guard ratio < 4.5 else { continue }
                let frame = CGRect(
                    x: text.frame.minX + CGFloat(line.x.lowerBound) / scale, y: text.frame.minY + CGFloat(line.y.lowerBound) / scale,
                    width: CGFloat(line.x.count) / scale, height: CGFloat(line.y.count) / scale
                )
                XCTFail("\(place)\tContrast \(String(format: "%.2f", ratio))\t\(text.label)\t\(frame)")
            }
        }
    }

    @MainActor
    private func isDark(_ screenshot: XCUIScreenshot) throws -> Bool {
        let pixels = try pixels(of: XCTUnwrap(screenshot.image.cgImage))
        return luminance(background(of: counts(of: pixels, in: Area(x: 0..<pixels.width, y: 0..<pixels.height)))) < 0.2
    }

    private func pixels(of image: CGImage) throws -> Pixels {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let colors = stride(from: 0, to: bytes.count, by: 4).map {
            UInt32(bytes[$0]) << 16 | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2])
        }
        return Pixels(width: image.width, height: image.height, colors: colors)
    }

    private func counts(of pixels: Pixels, in area: Area) -> [UInt32: Int] {
        var counts: [UInt32: Int] = [:]
        for y in area.y { for x in area.x { counts[pixels.colors[y * pixels.width + x], default: 0] += 1 } }
        return counts
    }

    private func background(of counts: [UInt32: Int]) -> UInt32 {
        counts.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key ?? 0
    }

    private func pieces(of pixels: Pixels, in area: Area, scale: CGFloat) -> [Area] {
        let counts = counts(of: pixels, in: area)
        let background = luminance(background(of: counts))
        let drawn = Set(counts.keys.filter { ratio(luminance($0), background) > 1.1 })
        func isDrawn(_ x: Int, _ y: Int) -> Bool { drawn.contains(pixels.colors[y * pixels.width + x]) }

        let rows = runs(in: area.y, gap: Int(2 * scale)) { y in area.x.contains { isDrawn($0, y) } }
        if rows.count > 1 { return rows.flatMap { pieces(of: pixels, in: Area(x: area.x, y: $0), scale: scale) } }
        guard let row = rows.first else { return [] }
        let columns = runs(in: area.x, gap: max(Int(5 * scale), row.count * 3 / 5)) { x in row.contains { isDrawn(x, $0) } }
        let found = columns.map { Area(x: $0, y: row) }
        return found == [area] ? found : found.flatMap { pieces(of: pixels, in: $0, scale: scale) }
    }

    private func runs(in range: Range<Int>, gap: Int, where isDrawn: (Int) -> Bool) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        for index in range where isDrawn(index) {
            if let last = runs.last, index - last.upperBound < gap {
                runs[runs.count - 1] = last.lowerBound..<index + 1
            } else {
                runs.append(index..<index + 1)
            }
        }
        return runs
    }

    private func contrast(of pixels: Pixels, in area: Area) -> Double {
        let counts = counts(of: pixels, in: area)
        let background = luminance(background(of: counts))
        var remaining = 6
        for entry in counts.map({ (ratio: ratio(luminance($0.key), background), count: $0.value) }).sorted(by: { $0.ratio > $1.ratio }) {
            remaining -= entry.count
            if remaining <= 0 { return entry.ratio }
        }
        return 1
    }

    private func ratio(_ first: Double, _ second: Double) -> Double {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    private func luminance(_ color: UInt32) -> Double {
        let channels = [16, 8, 0].map { shift -> Double in
            let value = Double(color >> UInt32(shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }

    @MainActor
    private func clearArea(of app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? window.minY
        let pinned = Self.pinned.map { app.descendants(matching: .any)[$0].firstMatch } + [app.tabBars.firstMatch]
        let bottom = pinned.filter(\.exists).map(\.frame.minY).filter { $0 > window.midY }.min() ?? window.maxY
        return CGRect(x: window.minX, y: top + 12, width: window.width, height: max(0, bottom - top - 24))
    }

    @MainActor
    private func elementsBehindDeck(in element: any XCUIElementSnapshot) -> Set<ElementKey> {
        func all(_ element: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] { [element] + element.children.flatMap(all) }
        var behind: Set<ElementKey> = []
        var deck: Set<ElementKey> = []
        func visit(_ element: any XCUIElementSnapshot) {
            if element.identifier == "catchUpDeck" {
                deck.formUnion(all(element).map { ElementKey($0) })
            } else if all(element).contains(where: { $0.identifier == "catchUpDeck" }) {
                element.children.forEach(visit)
            } else {
                behind.formUnion(all(element).map { ElementKey($0) })
            }
        }
        visit(element)
        return behind.subtracting(deck)
    }

    @MainActor
    private func texts(
        in element: any XCUIElementSnapshot, clip: CGRect = .infinite, enabled: Bool = true, inBar: Bool = false
    ) -> [TextItem] {
        let scrolls = [.scrollView, .collectionView, .table].contains(element.elementType)
        let clip = scrolls ? clip.intersection(element.frame) : clip
        let enabled = enabled && element.isEnabled
        let inBar = inBar || element.elementType == .navigationBar || Self.pinned.contains(element.identifier)
        let children = element.children.flatMap { texts(in: $0, clip: clip, enabled: enabled, inBar: inBar) }
        let isText = element.elementType == .staticText || element.elementType == .button && children.isEmpty
        return (isText && !element.label.isEmpty ? [
            TextItem(label: element.label, frame: element.frame, clip: clip, enabled: enabled, inBar: inBar)
        ] : []) + children
    }
}
