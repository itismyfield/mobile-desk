import XCTest

struct Look {
    let language: String
    let dark: Bool
    let largestText: Bool

    static let all: [Look] = ["ko", "en"].flatMap { language in
        [false, true].flatMap { dark in
            [false, true].map { Look(language: language, dark: dark, largestText: $0) }
        }
    }

    var name: String { "\(language)-\(dark ? "dark" : "light")-\(largestText ? "max" : "std")" }

    var launchArguments: [String] {
        [
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", language == "ko" ? "ko_KR" : "en_US",
            "-language", language,
            "-UIPreferredContentSizeCategoryName",
            largestText ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
            "-appearance-demo", dark ? "dark" : "light"
        ]
    }
}

struct Pixels {
    let width: Int
    let height: Int
    let colors: [UInt32]

    var all: Area { Area(x: 0..<width, y: 0..<height) }
}

struct Area: Equatable {
    let x: Range<Int>
    let y: Range<Int>
}

extension XCTestCase {
    @MainActor
    func openTab(_ names: [String], in app: XCUIApplication) -> Bool {
        let tab = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@ OR identifier IN %@", names, names)).firstMatch
        guard tab.waitForExistence(timeout: 10) else { return false }
        let nextPage = app.buttons.matching(NSPredicate(format: "label IN %@", ["Next Page", "다음 페이지"])).firstMatch
        if nextPage.exists, tab.frame.intersects(nextPage.frame) { nextPage.tap() }
        tab.tap()
        return true
    }

    @MainActor
    func reveal(_ element: XCUIElement, in app: XCUIApplication, above cover: XCUIElement? = nil) {
        func isVisible() -> Bool {
            element.isHittable && element.frame.maxY <= (cover?.frame.minY ?? app.frame.maxY)
        }
        for _ in 0..<5 {
            if (element.exists || element.waitForExistence(timeout: 1)) && isVisible() { return }
            let screen = app.frame
            let offset = element.exists ? screen.midY - element.frame.midY : -screen.height
            let limit = screen.height * 0.35
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = start.withOffset(CGVector(dx: 0, dy: min(max(offset, -limit), limit)))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(isVisible())
    }

    @MainActor
    func attach(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func pixels(of screenshot: XCUIScreenshot) throws -> Pixels {
        try pixels(of: XCTUnwrap(screenshot.image.cgImage))
    }

    func pixels(of image: CGImage) throws -> Pixels {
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

    func counts(of pixels: Pixels, in area: Area) -> [UInt32: Int] {
        var counts: [UInt32: Int] = [:]
        for y in area.y { for x in area.x { counts[pixels.colors[y * pixels.width + x], default: 0] += 1 } }
        return counts
    }

    func background(of counts: [UInt32: Int]) -> UInt32 {
        counts.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key ?? 0
    }

    func ratio(_ first: Double, _ second: Double) -> Double {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    func luminance(_ color: UInt32) -> Double {
        let channels = [16, 8, 0].map { shift -> Double in
            let value = Double(color >> UInt32(shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }
}
