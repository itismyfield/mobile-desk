import Foundation

struct ControlLandingPoint {
    let x: String
    let y: String

    init?(_ point: CGPoint, in bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(point),
              point.y - bounds.minY > 100 else { return nil }
        x = String(format: "%.2f", Double((point.x - bounds.minX) / bounds.width))
        y = String(format: "%.2f", Double((point.y - bounds.minY) / bounds.height))
    }
}

#if canImport(SwiftUI)
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ControlTargetTestView: View {
    var onLanding: @MainActor (ControlLandingPoint) -> Void = { _ in }
    @State private var tapCount = 0
    @State private var resetAt = ContinuousClock.now
    @State private var lastTap: ContinuousClock.Instant?
    @State private var lastPoint: ControlLandingPoint?

    private var status: String {
        switch tapCount {
        case 0: "탭 대기 중"
        case 1: "한 번 수신"
        default: "중복 수신"
        }
    }

    private func recordTap() {
        lastTap = .now
        tapCount += 1
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            VStack(spacing: 6) {
                Text("Mobile Desk · 1회 탭 시험")
                    .font(.headline)
                Text("탭 횟수 \(tapCount)")
                    .font(.title.bold().monospacedDigit())
                    .accessibilityIdentifier("controlSelfTestCount")
            }
            .position(x: size.width * 0.5, y: size.height * 0.15)

            Text(verbatim: status)
                .font(.title2.bold())
                .foregroundStyle(.white)
                .frame(width: size.width * 0.66, height: size.height * 0.46)
                .background(tapCount == 0 ? Color.indigo : tapCount == 1 ? Color.green : Color.red,
                            in: RoundedRectangle(cornerRadius: 24))
                #if canImport(UIKit)
                .accessibilityHidden(true)
                .overlay {
                    ControlTapSurface(status: status, recordTap: recordTap) { point in
                        lastPoint = point
                        onLanding(point)
                    }
                    .id(resetAt)
                }
                #else
                .contentShape(Rectangle())
                .onTapGesture(perform: recordTap)
                .accessibilityIdentifier("controlSelfTestTarget")
                #endif
                .position(x: size.width * 0.5, y: size.height * 0.5)

            VStack(spacing: 8) {
                #if canImport(UIKit)
                Text(verbatim: lastPoint.map { "마지막 닿은 좌표 (\($0.x), \($0.y))" } ?? "마지막 닿은 좌표 없음")
                    .monospacedDigit()
                    .accessibilityIdentifier("controlSelfTestPoint")
                #endif
                if let lastTap {
                    let elapsed = resetAt.duration(to: lastTap)
                    let time = elapsed.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 3)))
                    Text("마지막 탭 · 초기화 후 \(time)")
                        .monospacedDigit()
                } else {
                    Text("마지막 탭 없음")
                }
                Button("초기화") {
                    tapCount = 0
                    lastTap = nil
                    lastPoint = nil
                    resetAt = .now
                }
                .buttonStyle(.bordered)
            }
            .position(x: size.width * 0.5, y: size.height * 0.85)
        }
        .ignoresSafeArea()
    }
}

#if canImport(UIKit)
private struct ControlTapSurface: UIViewRepresentable {
    let status: String
    let recordTap: @MainActor () -> Void
    let recordLanding: @MainActor (ControlLandingPoint) -> Void

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var recordTap: (@MainActor () -> Void)?
        var recordLanding: (@MainActor (ControlLandingPoint) -> Void)?
        private let probe = UITapGestureRecognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            probe.view?.removeGestureRecognizer(probe)
            guard let window else { return }
            probe.delegate = self
            probe.cancelsTouchesInView = false
            probe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            window.addGestureRecognizer(probe)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === probe, touch.type == .direct, let window, touch.window === window,
               let point = ControlLandingPoint(touch.location(in: window), in: window.bounds) {
                recordLanding?(point)
            }
            return false
        }

        @objc func received(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, bounds.contains(gesture.location(in: self)) else { return }
            recordTap?()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        surface.isAccessibilityElement = true
        surface.accessibilityIdentifier = "controlSelfTestTarget"
        let tap = UITapGestureRecognizer(target: surface, action: #selector(Surface.received(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        surface.addGestureRecognizer(tap)
        return surface
    }

    func updateUIView(_ surface: Surface, context: Context) {
        surface.accessibilityLabel = status
        surface.recordTap = recordTap
        surface.recordLanding = recordLanding
    }
}
#endif
#endif
