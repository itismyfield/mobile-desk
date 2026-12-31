import Foundation
#if canImport(AVFAudio) && canImport(CoreMedia)
import AVFAudio
import CoreMedia
#endif

final class MicrophoneActivityTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let threshold: Double
    private let throttle: Duration
    private var lastSpeechAt: ContinuousClock.Instant?
    private var lastNotifiedAt: ContinuousClock.Instant?

    init(threshold: Double = CallIdleMonitor.speechRMSThreshold, throttle: Duration = CallIdleMonitor.defaultMicResetThrottle) {
        self.threshold = threshold
        self.throttle = throttle
    }

    func record(rms: Double, at instant: ContinuousClock.Instant = .now) -> Bool {
        guard rms.isFinite, rms >= threshold else { return false }
        return lock.withLock {
            lastSpeechAt = instant
            if let last = lastNotifiedAt, instant - last < throttle {
                return false
            }
            lastNotifiedAt = instant
            return true
        }
    }

    func hasRecentSpeech(within window: Duration, at instant: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            guard let lastSpeechAt else { return false }
            return instant - lastSpeechAt < window
        }
    }

    func reset() {
        lock.withLock {
            lastSpeechAt = nil
            lastNotifiedAt = nil
        }
    }
}

@MainActor
final class CallIdleMonitor {
    nonisolated static let defaultTimeout: Duration = .seconds(120)
    nonisolated static let defaultGracePeriod: Duration = .seconds(10)
    nonisolated static let defaultMicResetThrottle: Duration = .seconds(1)
    nonisolated static let speechRMSThreshold: Double = 0.02

    let timeout: Duration
    let gracePeriod: Duration
    let micResetThrottle: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private var isMicrophoneActive: (@MainActor () -> Bool)?
    private var onTimeout: (@MainActor (Int) async -> Void)?

    private(set) var activeConnectionID: Int?
    private(set) var awaitingResponse = false
    private(set) var awaitingResponseToken: UInt64?
    private(set) var activeCommandCount = 0
    private(set) var speakingInk = false
    private(set) var suspended = false
    private(set) var inGracePeriod = false

    private var activityToken: UInt64 = 0
    private var inkActivityToken: UInt64 = 0
    private var lastMicActivityAt: ContinuousClock.Instant?
    private var lastTimerArmedAt: ContinuousClock.Instant?
    private var timerTask: Task<Void, Never>?

    var isPaused: Bool {
        awaitingResponse || activeCommandCount > 0 || speakingInk || suspended
    }

    var isTimerRunning: Bool {
        timerTask != nil
    }

    init(
        timeout: Duration = CallIdleMonitor.defaultTimeout,
        gracePeriod: Duration = CallIdleMonitor.defaultGracePeriod,
        micResetThrottle: Duration = CallIdleMonitor.defaultMicResetThrottle,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        isMicrophoneActive: (@MainActor () -> Bool)? = nil,
        onTimeout: (@MainActor (Int) async -> Void)? = nil
    ) {
        self.timeout = timeout
        self.gracePeriod = gracePeriod
        self.micResetThrottle = micResetThrottle
        self.sleep = sleep
        self.now = now
        self.isMicrophoneActive = isMicrophoneActive
        self.onTimeout = onTimeout
    }

    func setTimeoutHandler(_ handler: @escaping @MainActor (Int) async -> Void) {
        onTimeout = handler
    }

    func setMicrophoneActiveChecker(_ checker: @escaping @MainActor () -> Bool) {
        isMicrophoneActive = checker
    }

    func start(connectionID: Int) {
        if activeConnectionID == connectionID {
            if !isPaused && timerTask == nil {
                armTimer(for: connectionID, duration: timeout)
            }
            return
        }
        stop()
        activeConnectionID = connectionID
        activityToken &+= 1
        armTimerIfReady()
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        activeConnectionID = nil
        awaitingResponse = false
        awaitingResponseToken = nil
        activeCommandCount = 0
        speakingInk = false
        inGracePeriod = false
        lastMicActivityAt = nil
        lastTimerArmedAt = nil
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            inGracePeriod = false
            cancelTimer()
        } else {
            armTimerIfReady()
        }
    }

    @discardableResult
    func markAwaitingResponse(connectionID: Int?) -> UInt64? {
        guard let connectionID, activeConnectionID == connectionID else { return nil }
        activityToken &+= 1
        awaitingResponse = true
        awaitingResponseToken = activityToken
        inGracePeriod = false
        cancelTimer()
        return activityToken
    }

    func recordUserRequest(connectionID: Int?, expectsResponse: Bool = false) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        if expectsResponse {
            _ = markAwaitingResponse(connectionID: connectionID)
            return
        }
        activityToken &+= 1
        inGracePeriod = false
        armTimerIfReady()
    }

    func recordMicrophoneActivity(rms: Double, connectionID: Int?) {
        guard rms.isFinite, rms >= Self.speechRMSThreshold,
              let connectionID, activeConnectionID == connectionID else { return }
        let current = now()
        lastMicActivityAt = current
        guard !isPaused else { return }
        if inGracePeriod {
            inGracePeriod = false
            activityToken &+= 1
            armTimer(for: connectionID, duration: timeout)
            return
        }
        if let armedAt = lastTimerArmedAt, current - armedAt < micResetThrottle {
            return
        }
        activityToken &+= 1
        armTimer(for: connectionID, duration: timeout)
    }

    func beginCommandExecution(connectionID: Int?) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        activityToken &+= 1
        activeCommandCount += 1
        inGracePeriod = false
        cancelTimer()
    }

    func endCommandExecution(connectionID: Int?) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        if activeCommandCount > 0 {
            activeCommandCount -= 1
        }
        armTimerIfReady()
    }

    func beginInkPlayback(connectionID: Int?) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        speakingInk = true
        inkActivityToken = activityToken
        inGracePeriod = false
        cancelTimer()
    }

    func endInkPlayback(connectionID: Int?, finished: Bool) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        speakingInk = false
        if finished && inkActivityToken == activityToken {
            awaitingResponse = false
            awaitingResponseToken = nil
        }
        armTimerIfReady()
    }

    func turnCompleted(connectionID: Int?, token: UInt64? = nil) {
        guard let connectionID, activeConnectionID == connectionID else { return }
        if let token, awaitingResponseToken != token {
            return
        }
        awaitingResponse = false
        awaitingResponseToken = nil
        armTimerIfReady()
    }

    nonisolated static func pcmRMS(floatSamples: UnsafeBufferPointer<Float>) -> Double {
        guard !floatSamples.isEmpty else { return 0 }
        var sumSquares = 0.0
        for sample in floatSamples {
            let value = Double(sample)
            if value.isFinite {
                sumSquares += value * value
            }
        }
        return (sumSquares / Double(floatSamples.count)).squareRoot()
    }

    nonisolated static func pcmRMS(int16Samples: UnsafeBufferPointer<Int16>) -> Double {
        guard !int16Samples.isEmpty else { return 0 }
        var sumSquares = 0.0
        for sample in int16Samples {
            let value = Double(sample) / 32768.0
            sumSquares += value * value
        }
        return (sumSquares / Double(int16Samples.count)).squareRoot()
    }

    #if canImport(AVFAudio) && canImport(CoreMedia)
    nonisolated static func pcmRMS(_ sample: CMSampleBuffer) -> Double? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: stream),
              let frames = Int32(exactly: CMSampleBufferGetNumSamples(sample)), frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)) else {
            return nil
        }
        buffer.frameLength = UInt32(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: frames, into: buffer.mutableAudioBufferList
        ) == noErr else {
            return nil
        }
        let count = Int(buffer.frameLength)
        if let floatChannel = buffer.floatChannelData?[0] {
            return pcmRMS(floatSamples: UnsafeBufferPointer(start: floatChannel, count: count))
        }
        if let int16Channel = buffer.int16ChannelData?[0] {
            return pcmRMS(int16Samples: UnsafeBufferPointer(start: int16Channel, count: count))
        }
        return nil
    }
    #endif

    private func hasRecentMicrophoneActivity() -> Bool {
        if isMicrophoneActive?() == true {
            return true
        }
        guard let lastMicActivityAt else { return false }
        return now() - lastMicActivityAt < gracePeriod
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func armTimerIfReady() {
        guard let connectionID = activeConnectionID else {
            cancelTimer()
            return
        }
        if isPaused {
            cancelTimer()
            return
        }
        inGracePeriod = false
        armTimer(for: connectionID, duration: timeout)
    }

    private func armTimer(for connectionID: Int, duration: Duration) {
        cancelTimer()
        let token = activityToken
        let isGrace = inGracePeriod
        let sleeper = sleep
        lastTimerArmedAt = now()
        timerTask = Task { @MainActor [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self,
                  self.activeConnectionID == connectionID,
                  !self.isPaused,
                  self.activityToken == token else { return }
            if !isGrace && self.hasRecentMicrophoneActivity() {
                self.inGracePeriod = true
                self.armTimer(for: connectionID, duration: self.gracePeriod)
                return
            }
            self.inGracePeriod = false
            self.timerTask = nil
            await self.onTimeout?(connectionID)
        }
    }
}
