import Foundation
#if canImport(AVFAudio) && os(iOS)
import AVFAudio
#endif
#if canImport(CoreHaptics)
import CoreHaptics
#endif
#if canImport(UIKit)
import UIKit
#endif

public enum KitSwipeDirection: String, Sendable, Codable, Equatable {
    case right
    case left
    case up
}

public enum AppHapticEvent: Equatable, Sendable {
    case deckOpened
    case swipeThresholdCrossed
    case swipeThresholdRetreated
    case swipeCommitRight
    case swipeCommitLeft
    case swipeCommitUp
    case swipeExitStarted
    case gestureModeChanged
    case swipeBlocked
    case undo
    case replySent
    case replyFailed
    case holdBegan
    case holdProgressed(Int)
    case holdCompleted
    case holdCancelled
    case tap
    case selectionChanged
}

@MainActor
public final class AppHaptics {
    public static let shared = AppHaptics()

    public static let discreteUsesSystemFeedbackGenerator = true
    public static let holdContinuousBaseIntensity: Float = 1.0
    public static let holdUsesLooping = true
    public static let allowsHapticsDuringRecording = true

    #if canImport(AVFAudio) && os(iOS)
    nonisolated public static func enableDuringRecording(on session: AVAudioSession = .sharedInstance()) {
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
    }
    #endif

    public static func holdRampIntensity(for progress: Double) -> Float {
        let clamped = max(0.0, min(1.0, progress))
        return Float(0.15 + 0.85 * clamped)
    }

    public static func holdRampSharpness(for progress: Double) -> Float {
        let clamped = max(0.0, min(1.0, progress))
        return Float(0.25 + 0.55 * clamped)
    }

    public private(set) var recordedEvents: [AppHapticEvent] = []
    public var onEvent: ((AppHapticEvent) -> Void)?

    #if canImport(CoreHaptics) && os(iOS)
    private var engine: CHHapticEngine?
    private var holdPlayer: CHHapticAdvancedPatternPlayer?
    private var holdActive = false
    private var lastHoldBucket = -1
    #else
    private var holdActive = false
    private var lastHoldBucket = -1
    #endif

    public init() {}

    private static let hardwareSupportsHaptics: Bool = {
        #if canImport(CoreHaptics) && os(iOS) && !targetEnvironment(simulator)
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
        #else
        false
        #endif
    }()

    public var supportsHardwareHaptics: Bool {
        Self.hardwareSupportsHaptics
    }

    public func resetRecordedEvents() {
        recordedEvents.removeAll()
        holdActive = false
        lastHoldBucket = -1
    }

    public func tapFeedback() {
        record(.tap)
        playSystemImpact(.light, intensity: 0.58)
    }

    public func selectionChanged() {
        record(.selectionChanged)
        #if canImport(UIKit) && os(iOS)
        guard supportsHardwareHaptics else { return }
        let generator = UISelectionFeedbackGenerator()
        generator.prepare()
        generator.selectionChanged()
        #endif
    }

    public func deckOpened() {
        record(.deckOpened)
        playSystemImpact(.light, intensity: 0.60)
    }

    public func swipeThresholdCrossed() {
        record(.swipeThresholdCrossed)
        playSystemImpact(.medium, intensity: 0.82)
    }

    public func swipeThresholdRetreated() {
        record(.swipeThresholdRetreated)
        playSystemImpact(.soft, intensity: 0.55)
    }

    public func swipeCommitted(direction: KitSwipeDirection) {
        switch direction {
        case .right:
            record(.swipeCommitRight)
            playSystemImpact(.rigid, intensity: 1.0)
        case .left:
            record(.swipeCommitLeft)
            playSystemImpact(.heavy, intensity: 0.92)
        case .up:
            record(.swipeCommitUp)
            playSystemImpact(.light, intensity: 0.72)
        }
    }

    public func swipeExitStarted() {
        record(.swipeExitStarted)
        playSystemImpact(.light, intensity: 0.52)
    }

    public func gestureModeChanged() {
        record(.gestureModeChanged)
        playSystemImpact(.light, intensity: 0.45)
    }

    public func swipeBlocked() {
        record(.swipeBlocked)
        playSystemNotification(.warning)
    }

    public func undo() {
        record(.undo)
        playSystemImpact(.soft, intensity: 0.75)
    }

    public func replySent() {
        record(.replySent)
        playSystemNotification(.success)
    }

    public func replyFailed() {
        record(.replyFailed)
        playSystemNotification(.error)
    }

    public func finished(_ accepted: Bool) {
        accepted ? replySent() : replyFailed()
    }

    public func reporting<Value>(_ action: @MainActor () async throws -> Value) async rethrows -> Value {
        do {
            let value = try await action()
            if !Task.isCancelled { replySent() }
            return value
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { replyFailed() }
            throw error
        }
    }

    public func beginHold(expectedDuration: TimeInterval = 0.70) {
        holdActive = true
        lastHoldBucket = 0
        record(.holdBegan)
        playSystemImpact(.light, intensity: 0.50)
        #if canImport(CoreHaptics) && os(iOS)
        guard supportsHardwareHaptics, let engine = ensureEngine() else { return }
        stopHoldPlayer()
        let loopSegmentDuration = max(1.0, expectedDuration + 1.0)
        let continuous = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: Self.holdContinuousBaseIntensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: Self.holdRampSharpness(for: 0))
            ],
            relativeTime: 0.0,
            duration: loopSegmentDuration
        )
        do {
            let pattern = try CHHapticPattern(events: [continuous], parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            player.loopEnabled = Self.holdUsesLooping
            let initialParams = [
                CHHapticDynamicParameter(
                    parameterID: .hapticIntensityControl,
                    value: Self.holdRampIntensity(for: 0),
                    relativeTime: 0
                ),
                CHHapticDynamicParameter(
                    parameterID: .hapticSharpnessControl,
                    value: Self.holdRampSharpness(for: 0),
                    relativeTime: 0
                )
            ]
            try player.start(atTime: CHHapticTimeImmediate)
            try player.sendParameters(initialParams, atTime: CHHapticTimeImmediate)
            holdPlayer = player
        } catch {
            holdPlayer = nil
        }
        #endif
    }

    public func updateHold(progress: Double) {
        guard holdActive else { return }
        let clamped = max(0.0, min(1.0, progress))
        let bucket = Int((clamped * 10).rounded(.down))
        if bucket != lastHoldBucket {
            lastHoldBucket = bucket
            record(.holdProgressed(bucket * 10))
        }
        #if canImport(CoreHaptics) && os(iOS)
        guard supportsHardwareHaptics, let player = holdPlayer else { return }
        let intensity = Self.holdRampIntensity(for: clamped)
        let sharpness = Self.holdRampSharpness(for: clamped)
        let params = [
            CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
            CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness, relativeTime: 0)
        ]
        try? player.sendParameters(params, atTime: CHHapticTimeImmediate)
        #endif
    }

    public func completeHold() {
        guard holdActive else { return }
        holdActive = false
        lastHoldBucket = -1
        #if canImport(CoreHaptics) && os(iOS)
        stopHoldPlayer()
        #endif
        record(.holdCompleted)
        playSystemImpact(.rigid, intensity: 1.0)
    }

    public func cancelHold(progressAtRelease: Double) {
        guard holdActive else { return }
        holdActive = false
        lastHoldBucket = -1
        #if canImport(CoreHaptics) && os(iOS)
        stopHoldPlayer()
        #endif
        record(.holdCancelled)
        let clamped = max(0.0, min(1.0, progressAtRelease))
        playSystemImpact(.soft, intensity: CGFloat(max(0.28, 0.55 * clamped)))
    }

    private func record(_ event: AppHapticEvent) {
        recordedEvents.append(event)
        onEvent?(event)
    }

    private enum SystemImpact {
        case light, medium, heavy, soft, rigid
    }

    private enum SystemNotification {
        case success, warning, error
    }

    private func playSystemImpact(_ impact: SystemImpact, intensity: CGFloat) {
        #if canImport(UIKit) && os(iOS)
        guard supportsHardwareHaptics else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        switch impact {
        case .light: style = .light
        case .medium: style = .medium
        case .heavy: style = .heavy
        case .soft: style = .soft
        case .rigid: style = .rigid
        }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred(intensity: intensity)
        #endif
    }

    private func playSystemNotification(_ kind: SystemNotification) {
        #if canImport(UIKit) && os(iOS)
        guard supportsHardwareHaptics else { return }
        let type: UINotificationFeedbackGenerator.FeedbackType
        switch kind {
        case .success: type = .success
        case .warning: type = .warning
        case .error: type = .error
        }
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
        #endif
    }

    #if canImport(CoreHaptics) && os(iOS)
    private func ensureEngine() -> CHHapticEngine? {
        guard supportsHardwareHaptics else { return nil }
        if let engine {
            try? engine.start()
            return engine
        }
        guard let created = try? CHHapticEngine() else { return nil }
        created.isAutoShutdownEnabled = true
        created.resetHandler = { @Sendable [weak self] in
            Task { @MainActor [weak self] in
                try? self?.engine?.start()
            }
        }
        created.stoppedHandler = { @Sendable _ in }
        try? created.start()
        engine = created
        return created
    }

    private func stopHoldPlayer() {
        if let player = holdPlayer {
            try? player.stop(atTime: CHHapticTimeImmediate)
            holdPlayer = nil
        }
    }
    #endif
}
