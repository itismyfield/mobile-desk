import Foundation
import Observation

@MainActor
@Observable
final class CallReconnectController {
    enum Phase: Sendable, Equatable {
        case idle
        case reconnecting
        case live
        case lost
    }

    enum Announcement: Sendable, Equatable {
        case reconnecting
        case reconnected
        case connectionLost
    }

    static let defaultDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(3), .seconds(4), .seconds(4), .seconds(4)
    ]
    static let defaultWindow: Duration = .seconds(20)
    static let defaultSilenceLimit: Duration = .seconds(3)
    static let defaultWatchWindow: Duration = .seconds(10)
    private static let watchInterval: Duration = .milliseconds(250)

    let delays: [Duration]
    let window: Duration
    private let silenceLimit: Duration
    private let watchWindow: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeTaskID: UUID?
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private(set) var networkChangePending = false
    @ObservationIgnored private var watch: (connectionID: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var watchUntil = ContinuousClock.now

    private(set) var isWaiting = false
    private(set) var isAttemptInFlight = false
    private(set) var isStreamReconnecting = false
    private(set) var timedOut = false
    private(set) var phase: Phase = .idle

    var isAutoReconnectActive: Bool {
        isWaiting || isStreamReconnecting
    }

    init(
        delays: [Duration] = CallReconnectController.defaultDelays,
        window: Duration? = nil,
        silenceLimit: Duration = CallReconnectController.defaultSilenceLimit,
        watchWindow: Duration = CallReconnectController.defaultWatchWindow,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.delays = delays
        self.silenceLimit = silenceLimit
        self.watchWindow = watchWindow
        let summed = delays.reduce(.zero, +)
        if let window {
            self.window = window
        } else if summed >= .seconds(15) {
            self.window = Self.defaultWindow
        } else {
            self.window = summed + .seconds(2)
        }
        self.sleep = sleep
        self.now = now
    }

    func isReconnecting(sessionState: CallSessionState) -> Bool {
        if isStreamReconnecting {
            return true
        }
        if case .reconnecting = sessionState {
            return true
        }
        return false
    }

    @discardableResult
    func setStreamReconnecting(_ reconnecting: Bool) -> Bool {
        guard isStreamReconnecting != reconnecting else { return false }
        isStreamReconnecting = reconnecting
        return true
    }

    func clearTimedOut() {
        timedOut = false
    }

    func cancel(resetTimedOut: Bool = false) {
        task?.cancel()
        task = nil
        activeTaskID = nil
        isWaiting = false
        if resetTimedOut {
            timedOut = false
        }
    }

    func networkChanged() {
        guard task != nil else { return }
        networkChangePending = true
        waitTask?.cancel()
    }

    func watchAfterNetworkChange(
        connectionID: Int,
        received: @escaping @MainActor () async -> Int?,
        onSilent: @escaping @MainActor () async -> Void
    ) {
        watchUntil = now() + watchWindow
        guard watch?.connectionID != connectionID else { return }
        stopWatching()
        watch = (connectionID, Task { @MainActor [weak self] in
            guard let silent = await self?.goesSilent(received), !Task.isCancelled else { return }
            self?.watch = nil
            if silent { await onSilent() }
        })
    }

    func stopWatching() {
        watch?.task.cancel()
        watch = nil
    }

    private func goesSilent(_ received: @MainActor () async -> Int?) async -> Bool {
        var lastReceivedAt = now()
        guard var count = await received() else { return false }
        while now() < watchUntil {
            do { try await sleep(Self.watchInterval) } catch { return false }
            guard let next = await received() else { return false }
            if next > count {
                lastReceivedAt = now()
            } else if now() - lastReceivedAt >= silenceLimit {
                return true
            }
            count = next
        }
        return false
    }

    func syncPhase(sessionState: CallSessionState) -> Announcement? {
        let next: Phase
        if isReconnecting(sessionState: sessionState) {
            next = .reconnecting
        } else if case .live = sessionState {
            next = .live
        } else if timedOut {
            next = .lost
        } else {
            next = .idle
        }
        let previous = phase
        phase = next
        guard next != previous else { return nil }
        switch next {
        case .reconnecting:
            return .reconnecting
        case .live where previous == .reconnecting:
            return .reconnected
        case .lost:
            return .connectionLost
        default:
            return nil
        }
    }

    static func isTerminalSignInFailure(_ error: Error) -> Bool {
        if let authError = error as? SkydiveAuthError {
            return authError == .unauthorized || authError == .accountChanged
        }
        if let accountError = error as? SkydiveAccountError {
            return accountError == .unauthorized
        }
        if let screenError = error as? ScreenControlError {
            return screenError == .unauthorized
        }
        return false
    }

    func scheduleIfNeeded(
        canContinue: @escaping @MainActor () -> Bool,
        attempt: @escaping @MainActor () async throws -> Bool,
        onAttemptTimedOut: @escaping @MainActor () async -> Void = {},
        onGiveUp: @escaping @MainActor () async -> Void
    ) {
        guard task == nil else { return }
        let delays = self.delays
        let startedAt = now()
        let deadline = startedAt + window
        let taskID = UUID()
        activeTaskID = taskID
        isWaiting = true
        timedOut = false
        networkChangePending = false
        task = Task { @MainActor [weak self] in
            defer {
                if self?.activeTaskID == taskID {
                    self?.task = nil
                    self?.activeTaskID = nil
                    self?.isWaiting = false
                }
            }
            var scheduledOffset: Duration = .zero
            var targets = delays.map { delay in
                scheduledOffset += delay
                return startedAt + scheduledOffset
            }[...]
            while let self, let target = targets.first ?? (self.networkChangePending ? deadline : nil) {
                let current = self.now()
                let remainingBeforeSleep = deadline - current
                guard remainingBeforeSleep > .zero else { break }
                let wait = target - current
                if wait > .zero, !self.networkChangePending {
                    let sleep = self.sleep
                    let waiting = Task { _ = try? await sleep(min(wait, remainingBeforeSleep)) }
                    self.waitTask = waiting
                    await withTaskCancellationHandler { await waiting.value } onCancel: { waiting.cancel() }
                }
                guard !Task.isCancelled, self.activeTaskID == taskID, canContinue() else {
                    return
                }
                if !self.networkChangePending || self.now() >= target { targets = targets.dropFirst() }
                self.networkChangePending = false
                let remainingBeforeAttempt = deadline - self.now()
                guard remainingBeforeAttempt > .zero else { break }
                enum RaceOutcome: Sendable {
                    case succeeded
                    case retryable
                    case failed(Error)
                    case timedOut
                }
                @MainActor
                final class RaceGate {
                    var continuation: CheckedContinuation<RaceOutcome, Never>?
                    var resolved: RaceOutcome?

                    func wait(_ c: CheckedContinuation<RaceOutcome, Never>) {
                        if let resolved {
                            c.resume(returning: resolved)
                            return
                        }
                        continuation = c
                    }

                    func finish(_ value: RaceOutcome) {
                        guard resolved == nil else { return }
                        resolved = value
                        let c = continuation
                        continuation = nil
                        c?.resume(returning: value)
                    }
                }
                let sleepFn = self.sleep
                let attemptTask = Task { @MainActor [weak self] () -> RaceOutcome in
                    guard let self else { return .failed(CancellationError()) }
                    self.isAttemptInFlight = true
                    defer { self.isAttemptInFlight = false }
                    do {
                        return try await attempt() ? .succeeded : .retryable
                    } catch {
                        return .failed(error)
                    }
                }
                let gate = RaceGate()
                let timerTask = Task { @MainActor in
                    do {
                        try await sleepFn(remainingBeforeAttempt)
                    } catch {
                        return
                    }
                    attemptTask.cancel()
                    gate.finish(.timedOut)
                }
                let waiterTask = Task { @MainActor in
                    let value = await attemptTask.value
                    timerTask.cancel()
                    gate.finish(value)
                }
                let outcome = await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<RaceOutcome, Never>) in
                        gate.wait(continuation)
                    }
                } onCancel: {
                    attemptTask.cancel()
                    timerTask.cancel()
                    waiterTask.cancel()
                    Task { @MainActor in gate.finish(.failed(CancellationError())) }
                }
                switch outcome {
                case .succeeded:
                    if self.activeTaskID == taskID {
                        self.task = nil
                        self.activeTaskID = nil
                        self.isWaiting = false
                    }
                    return
                case .timedOut:
                    await onAttemptTimedOut()
                case .retryable, .failed:
                    if Task.isCancelled || self.activeTaskID != taskID || !canContinue() { return }
                    if case .failed(let error) = outcome, Self.isTerminalSignInFailure(error) { return }
                }
                if case .timedOut = outcome { break }
            }
            guard let self, !Task.isCancelled, self.activeTaskID == taskID, canContinue() else {
                return
            }
            self.task = nil
            self.activeTaskID = nil
            self.isWaiting = false
            self.timedOut = true
            await onGiveUp()
        }
    }
}
