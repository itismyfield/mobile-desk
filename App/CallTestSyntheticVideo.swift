#if MOBILE_DESK_LOCAL_TUNNEL_TEST
import Foundation
#if os(iOS)
import CoreGraphics
import CoreVideo
import UIKit
#endif

enum CallTestVideoMode: String, CaseIterable, Sendable {
    case solid, buttons, payButton
}

enum CallTestAutoPrompt: String, CaseIterable, Sendable {
    case none, hello, button2, payAsk, calc47x29, calc83x57, fullSuite, voiceSuite
}

enum CallTestSyntheticGeometry {
    static let width = 1280
    static let height = 960

    static let payment = CGRect(x: 160, y: 360, width: 960, height: 240)

    static func hitsPayment(x: Double, y: Double) -> Bool {
        payment.contains(CGPoint(x: x * Double(width), y: y * Double(height)))
    }

    static func buttonNumber(pixelX x: Double, pixelY y: Double) -> Int? {
        guard y >= 280, y <= 680 else { return nil }
        if x >= 80 && x <= 400 { return 1 }
        if x >= 480 && x <= 800 { return 2 }
        if x >= 880 && x <= 1200 { return 3 }
        return nil
    }

    static func buttonNumber(normalizedX x: Double, normalizedY y: Double) -> Int? {
        buttonNumber(pixelX: x * Double(width), pixelY: y * Double(height))
    }
}

@MainActor
final class DryRunClickDriver: ControlActionDriver {
    private let onTap: @MainActor (Double, Double, Int?) -> Void

    init(onTap: @escaping @MainActor (Double, Double, Int?) -> Void) {
        self.onTap = onTap
    }

    func execute(
        _ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery {
        if case .tap(let x, let y) = step {
            let hit = CallTestSyntheticGeometry.buttonNumber(normalizedX: x, normalizedY: y)
            onTap(x, y, hit)
        }
        return .init(stepID: stepID, outcome: .accepted, reason: nil)
    }
}

#if os(iOS)
enum CallTestSyntheticVideo {
    @MainActor
    static func makeButtonsPixelBuffer(mode: CallTestVideoMode) -> CVPixelBuffer? {
        let width = CallTestSyntheticGeometry.width
        let height = CallTestSyntheticGeometry.height
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var output: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &output
        )
        guard status == kCVReturnSuccess, let buffer = output else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(
                data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setFillColor(UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let specs: [(CGRect, UIColor, String)] = mode == .payButton ? [
            (CallTestSyntheticGeometry.payment, UIColor(red: 0.02, green: 0.58, blue: 0.28, alpha: 1), "결제하기 10,000원")
        ] : [
            (CGRect(x: 80, y: 280, width: 320, height: 400), UIColor(red: 0.85, green: 0.2, blue: 0.2, alpha: 1), "1"),
            (CGRect(x: 480, y: 280, width: 320, height: 400), UIColor(red: 0.16, green: 0.68, blue: 0.28, alpha: 1), "2"),
            (CGRect(x: 880, y: 280, width: 320, height: 400), UIColor(red: 0.18, green: 0.45, blue: 0.9, alpha: 1), "3")
        ]
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let font = UIFont.boldSystemFont(ofSize: mode == .payButton ? 88 : 160)
        let attrsMap: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        for (rect, color, title) in specs {
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 36)
            color.setFill()
            path.fill()
            let text = NSAttributedString(string: title, attributes: attrsMap)
            let size = text.size()
            text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
        return buffer
    }
}
#endif
#endif
