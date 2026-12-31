import Foundation

private struct CheckFailure: Error {
    let scenario: String
    let line: Int
}

private final class MutableNow: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant

    init(_ start: ContinuousClock.Instant = .now) {
        current = start
    }

    func now() -> ContinuousClock.Instant {
        lock.withLock { current }
    }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}

private actor ControlledClock {
    private struct Waiter {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private var waiters: [Waiter] = []
    private(set) var requestedDurations: [Duration] = []
    private(set) var cancellations = 0

    func sleep(_ duration: Duration) async throws {
        requestedDurations.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cancellations += 1
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func cancel(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            cancellations += 1
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    func activeWaiterCount() -> Int {
        waiters.count
    }

    func fireOldest() -> Duration? {
        guard !waiters.isEmpty else { return nil }
        let waiter = waiters.removeFirst()
        waiter.continuation.resume()
        return waiter.duration
    }
}

@main
@MainActor
enum CallIdleMonitorCheck {
    private static var count = 0

    private static func check(_ condition: Bool, _ scenario: String, line: Int = #line) throws {
        guard condition else { throw CheckFailure(scenario: scenario, line: line) }
        count += 1
    }

    private static func eventually(_ name: String, _ done: @escaping @MainActor () async -> Bool, line: Int = #line) async throws {
        let limit = ContinuousClock.now + .seconds(2)
        while !(await done()) {
            guard ContinuousClock.now < limit else { throw CheckFailure(scenario: name, line: line) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    static func main() async throws {
        try check(CallIdleMonitor.defaultTimeout == .seconds(120), "default idle timeout is 120 seconds")
        try check(CallIdleMonitor.defaultGracePeriod == .seconds(10), "default grace period is 10 seconds")
        try await firesAt120SecondsIdle()
        try await pausesDuringPendingResponseAndCommands()
        try await staleTurnCompletedTokenIgnored()
        try await pausesDuringInkPlaybackWithoutClearingNewRequest()
        try await resetsOnUserActivity()
        try await microphoneRMSAndTenSecondGracePeriod()
        try await suspendAndResume()
        print("CallIdleMonitorCheck passed \(count) scenarios")
    }

    private static func firesAt120SecondsIdle() async throws {
        let clock = ControlledClock()
        var expiredConnections = [Int]()
        let monitor = CallIdleMonitor(
            timeout: CallIdleMonitor.defaultTimeout,
            sleep: { try await clock.sleep($0) },
            onTimeout: { expiredConnections.append($0) }
        )
        monitor.start(connectionID: 7)
        try await eventually("armed waiter") { await clock.activeWaiterCount() == 1 }
        let requested = await clock.requestedDurations
        try check(requested == [.seconds(120)], "requests exact 120s sleep")
        let fired = await clock.fireOldest()
        try check(fired == .seconds(120), "fires 120s timer")
        try await eventually("timeout callback fired") { expiredConnections == [7] }
        try check(!monitor.isTimerRunning, "timer cleared after firing")
    }

    private static func pausesDuringPendingResponseAndCommands() async throws {
        let clock = ControlledClock()
        var expiredConnections = [Int]()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            sleep: { try await clock.sleep($0) },
            onTimeout: { expiredConnections.append($0) }
        )
        monitor.start(connectionID: 1)
        try await eventually("initial timer armed") { await clock.activeWaiterCount() == 1 }

        _ = monitor.markAwaitingResponse(connectionID: 1)
        try await eventually("paused while awaiting AI response") { await clock.activeWaiterCount() == 0 }
        try check(monitor.isPaused && monitor.awaitingResponse && expiredConnections.isEmpty, "awaiting response pauses timer")

        monitor.beginCommandExecution(connectionID: 1)
        monitor.beginCommandExecution(connectionID: 1)
        try check(monitor.activeCommandCount == 2 && monitor.isPaused, "nested commands tracked")

        monitor.turnCompleted(connectionID: 1)
        try check(!monitor.awaitingResponse && monitor.isPaused, "turn completion keeps paused while commands run")
        try check(await clock.activeWaiterCount() == 0, "no timer armed while commands active")

        monitor.endCommandExecution(connectionID: 1)
        try check(monitor.activeCommandCount == 1 && monitor.isPaused, "still paused with 1 command left")
        try check(await clock.activeWaiterCount() == 0, "still no timer armed")

        monitor.endCommandExecution(connectionID: 1)
        try check(monitor.activeCommandCount == 0 && !monitor.isPaused, "resumed when all commands finish")
        try await eventually("fresh 120s timer armed after command finish") { await clock.activeWaiterCount() == 1 }
        try check(expiredConnections.isEmpty, "never fired while busy")

        _ = await clock.fireOldest()
        try await eventually("fires after fresh idle window") { expiredConnections == [1] }

        monitor.start(connectionID: 2)
        try await eventually("conn 2 armed") { await clock.activeWaiterCount() == 1 }
        _ = monitor.markAwaitingResponse(connectionID: 1)
        try check(!monitor.isPaused && monitor.activeConnectionID == 2, "stale connectionID events ignored")
        monitor.beginCommandExecution(connectionID: 2)
        try await eventually("paused on standalone command") { await clock.activeWaiterCount() == 0 }
        monitor.endCommandExecution(connectionID: 2)
        try await eventually("rearmed after standalone command") { await clock.activeWaiterCount() == 1 }
        monitor.stop()
        try await eventually("stop cancels timer") { await clock.activeWaiterCount() == 0 }
    }

    private static func staleTurnCompletedTokenIgnored() async throws {
        let clock = ControlledClock()
        var expired = [Int]()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            sleep: { try await clock.sleep($0) },
            onTimeout: { expired.append($0) }
        )
        monitor.start(connectionID: 3)
        try await eventually("armed") { await clock.activeWaiterCount() == 1 }

        let firstToken = monitor.markAwaitingResponse(connectionID: 3)
        let secondToken = monitor.markAwaitingResponse(connectionID: 3)
        try check(firstToken != nil && secondToken != nil && firstToken != secondToken, "distinct turn tokens issued")
        try await eventually("paused") { await clock.activeWaiterCount() == 0 }

        monitor.turnCompleted(connectionID: 3, token: firstToken)
        try check(monitor.awaitingResponse && monitor.isPaused && monitor.awaitingResponseToken == secondToken,
                  "stale turn completion token does not clear newer awaiting response")
        try check(await clock.activeWaiterCount() == 0 && expired.isEmpty, "still paused for newer turn")

        monitor.turnCompleted(connectionID: 3, token: secondToken)
        try check(!monitor.awaitingResponse && !monitor.isPaused, "matching turn token clears awaiting response")
        try await eventually("rearmed after matching turn completion") { await clock.activeWaiterCount() == 1 }
        monitor.stop()
    }

    private static func pausesDuringInkPlaybackWithoutClearingNewRequest() async throws {
        let clock = ControlledClock()
        var expired = [Int]()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            sleep: { try await clock.sleep($0) },
            onTimeout: { expired.append($0) }
        )
        monitor.start(connectionID: 10)
        try await eventually("armed") { await clock.activeWaiterCount() == 1 }

        _ = monitor.markAwaitingResponse(connectionID: 10)
        monitor.beginInkPlayback(connectionID: 10)
        monitor.turnCompleted(connectionID: 10)
        try check(monitor.isPaused && monitor.speakingInk && !monitor.awaitingResponse, "stays paused while TTS speaks")
        try await eventually("no timer while speaking ink") { await clock.activeWaiterCount() == 0 }

        monitor.endInkPlayback(connectionID: 10, finished: true)
        try await eventually("timer resumes after TTS finishes") { await clock.activeWaiterCount() == 1 }

        _ = monitor.markAwaitingResponse(connectionID: 10)
        monitor.beginInkPlayback(connectionID: 10)
        monitor.endInkPlayback(connectionID: 10, finished: true)
        try check(!monitor.awaitingResponse && !monitor.isPaused, "ink natural finish clears awaitingResponse")
        try await eventually("timer armed after natural ink finish") { await clock.activeWaiterCount() == 1 }

        monitor.beginInkPlayback(connectionID: 10)
        _ = monitor.markAwaitingResponse(connectionID: 10)
        monitor.endInkPlayback(connectionID: 10, finished: false)
        try check(monitor.awaitingResponse && monitor.isPaused, "cancelled ink does not clear newer user request")
        monitor.endInkPlayback(connectionID: 10, finished: true)
        try check(monitor.awaitingResponse && monitor.isPaused, "late finish from older ink does not clear newer user request")
        try await eventually("remains paused for newer request") { await clock.activeWaiterCount() == 0 }
        try check(expired.isEmpty, "never expired during newer request")
        monitor.stop()
    }

    private static func resetsOnUserActivity() async throws {
        let clock = ControlledClock()
        var expired = [Int]()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            sleep: { try await clock.sleep($0) },
            onTimeout: { expired.append($0) }
        )
        monitor.start(connectionID: 5)
        try await eventually("first timer") { await clock.activeWaiterCount() == 1 }

        monitor.recordUserRequest(connectionID: 5, expectsResponse: false)
        try await eventually("timer reset replaces previous waiter") {
            let cancelled = await clock.cancellations
            let active = await clock.activeWaiterCount()
            return cancelled >= 1 && active == 1
        }
        try check(!monitor.awaitingResponse && expired.isEmpty, "activity reset keeps call unlocked and prevented early expiration")
        _ = await clock.fireOldest()
        try await eventually("fires after reset window") { expired == [5] }
    }

    private static func microphoneRMSAndTenSecondGracePeriod() async throws {
        let silentFloats: [Float] = [0.001, -0.002, 0.001, 0.0]
        let speechFloats: [Float] = [0.1, -0.1, 0.1, -0.1]
        let silentRMS = silentFloats.withUnsafeBufferPointer { CallIdleMonitor.pcmRMS(floatSamples: $0) }
        let speechRMS = speechFloats.withUnsafeBufferPointer { CallIdleMonitor.pcmRMS(floatSamples: $0) }
        try check(silentRMS < CallIdleMonitor.speechRMSThreshold && speechRMS >= CallIdleMonitor.speechRMSThreshold,
                  "float PCM RMS distinguishes silence from speech")

        let silentInt16: [Int16] = [10, -10, 5, 0]
        let speechInt16: [Int16] = [3000, -3000, 3000, -3000]
        let silentIntRMS = silentInt16.withUnsafeBufferPointer { CallIdleMonitor.pcmRMS(int16Samples: $0) }
        let speechIntRMS = speechInt16.withUnsafeBufferPointer { CallIdleMonitor.pcmRMS(int16Samples: $0) }
        try check(silentIntRMS < CallIdleMonitor.speechRMSThreshold && speechIntRMS >= CallIdleMonitor.speechRMSThreshold,
                  "int16 PCM RMS distinguishes silence from speech")

        let now = MutableNow()
        let tracker = MicrophoneActivityTracker(threshold: CallIdleMonitor.speechRMSThreshold, throttle: .seconds(1))
        try check(!tracker.record(rms: 0.005, at: now.now()), "tracker ignores below-threshold noise")
        try check(!tracker.hasRecentSpeech(within: .seconds(10), at: now.now()), "noise does not mark recent speech")
        try check(tracker.record(rms: 0.08, at: now.now()), "first speech sample notifies")
        try check(!tracker.record(rms: 0.09, at: now.now().advanced(by: .milliseconds(200))), "throttles rapid repeats")
        try check(tracker.hasRecentSpeech(within: .seconds(10), at: now.now().advanced(by: .seconds(5))), "tracks recent speech within 10s")
        try check(!tracker.hasRecentSpeech(within: .seconds(10), at: now.now().advanced(by: .seconds(11))), "expires speech after 10s")

        final class FlagBox: @unchecked Sendable {
            var value = false
        }
        let clock = ControlledClock()
        var expired = [Int]()
        let micLiveNow = FlagBox()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            gracePeriod: .seconds(10),
            micResetThrottle: .seconds(1),
            sleep: { try await clock.sleep($0) },
            now: { now.now() },
            isMicrophoneActive: { micLiveNow.value },
            onTimeout: { expired.append($0) }
        )
        monitor.start(connectionID: 11)
        try await eventually("initial 120s armed") { await clock.activeWaiterCount() == 1 }

        now.advance(by: .seconds(40))
        monitor.recordMicrophoneActivity(rms: 0.005, connectionID: 11)
        try check(await clock.cancellations == 0, "below-threshold mic sample does not reset timer")

        monitor.recordMicrophoneActivity(rms: 0.06, connectionID: 11)
        try await eventually("speech mic sample resets 120s timer") {
            let cancelled = await clock.cancellations
            let active = await clock.activeWaiterCount()
            return cancelled == 1 && active == 1
        }

        now.advance(by: .seconds(120))
        micLiveNow.value = true
        _ = await clock.fireOldest()
        try await eventually("extends by 10s grace period when mic is active at expiry") {
            let waiters = await clock.activeWaiterCount()
            return monitor.inGracePeriod && waiters == 1
        }
        try check(expired.isEmpty, "does not hang up immediately when mic is active")
        let requestedAfterGrace = await clock.requestedDurations
        try check(requestedAfterGrace.last == .seconds(10), "grace timer uses exact 10s duration")

        monitor.recordMicrophoneActivity(rms: 0.08, connectionID: 11)
        try await eventually("speech during grace period cancels grace and resets full 120s") {
            let last = (await clock.requestedDurations).last
            return !monitor.inGracePeriod && last == .seconds(120)
        }

        now.advance(by: .seconds(120))
        micLiveNow.value = true
        _ = await clock.fireOldest()
        try await eventually("enters grace again on next active-mic expiry") {
            let last = (await clock.requestedDurations).last
            return monitor.inGracePeriod && last == .seconds(10)
        }
        micLiveNow.value = false
        now.advance(by: .seconds(10))
        _ = await clock.fireOldest()
        try await eventually("hangs up when 10s grace period completes quietly") { expired == [11] }
    }

    private static func suspendAndResume() async throws {
        let clock = ControlledClock()
        var expired = [Int]()
        let monitor = CallIdleMonitor(
            timeout: .seconds(120),
            sleep: { try await clock.sleep($0) },
            onTimeout: { expired.append($0) }
        )
        monitor.start(connectionID: 9)
        try await eventually("armed") { await clock.activeWaiterCount() == 1 }
        monitor.setSuspended(true)
        try await eventually("suspended cancels timer") { await clock.activeWaiterCount() == 0 }
        try check(monitor.isPaused && expired.isEmpty, "suspended pauses monitor")
        monitor.setSuspended(false)
        try await eventually("resumed rearms timer") { await clock.activeWaiterCount() == 1 }
        _ = await clock.fireOldest()
        try await eventually("fires after unsuspending") { expired == [9] }
    }
}
