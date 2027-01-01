import Foundation
import Synchronization

@main
@MainActor
struct CallReconnectControllerCheck {
    struct Failure: Error, CustomStringConvertible {
        let scenario: String
        let line: Int
        var description: String { "\(scenario) (line \(line))" }
    }

    static func check(_ condition: Bool, _ scenario: String, line: Int = #line) throws {
        if !condition { throw Failure(scenario: scenario, line: line) }
    }

    static func eventually(
        _ scenario: String,
        timeout: Duration = .seconds(3),
        line: Int = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw Failure(scenario: scenario, line: line)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func main() async throws {
        try await defaultWindowAndDelays()
        try await returnBeforeWindowAndSecondDrop()
        try await slowEarlierAttemptsStillReachFinalScheduledRetry()
        try await giveUpAfterDelaysExhausted()
        try await deadlineCutsOffSlowAttempt()
        try await cancelWhileWaiting()
        try await duplicateScheduleIgnoredWhileWaiting()
        try await terminalSignInStopsWithoutTimeout()
        try await transientRefreshContinuesRetrying()
        try await streamReconnectingAndAnnouncements()
        try await networkChangeBeforeFirstWait()
        try await networkChangeKeepsScheduledAttempts()
        try await networkChangeKeepsDeadline()
        try await networkChangeDuringLastAttempt()
        try await silenceAfterNetworkChange()
        try await pausesBetweenPackets()
        try await endedCallStopsReconnecting()
        print("call-reconnect-controller-check passed")
    }

    private static func defaultWindowAndDelays() async throws {
        let defaults = CallReconnectController()
        try check(defaults.delays == [.seconds(1), .seconds(2), .seconds(3), .seconds(4), .seconds(4), .seconds(4)],
                  "default delays schedule retries through 18s inside 20s window")
        try check(defaults.window == .seconds(20), "default window is 20s")
        let short = CallReconnectController(delays: [.milliseconds(10), .milliseconds(10)])
        try check(short.window == .milliseconds(20) + .seconds(2), "short delays expand window to cover last attempt")
    }

    private static func slowEarlierAttemptsStillReachFinalScheduledRetry() async throws {
        let controller = CallReconnectController(
            delays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)],
            window: .seconds(3)
        )
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                if attempts < 3 {
                    try await Task.sleep(for: .milliseconds(12))
                    throw URLError(.notConnectedToInternet)
                }
                return true
            },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("final scheduled retry succeeds despite slow earlier attempts") { !controller.isWaiting }
        try check(attempts == 3 && !gaveUp && !controller.timedOut, "slow earlier attempts did not skip final retry")
    }

    private static func returnBeforeWindowAndSecondDrop() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(5), .milliseconds(5), .milliseconds(5)])
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                if attempts == 1 { throw URLError(.notConnectedToInternet) }
                return true
            },
            onGiveUp: { gaveUp = true }
        )
        try check(controller.isWaiting && controller.isAutoReconnectActive, "waiting starts immediately")
        try await eventually("first recovery completes") { !controller.isWaiting }
        try check(attempts == 2 && !gaveUp && !controller.timedOut, "recovered on second attempt")

        attempts = 0
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                return true
            },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("second drop recovers") { !controller.isWaiting }
        try check(attempts == 1 && !gaveUp && !controller.timedOut, "second drop reconnects cleanly")
    }

    private static func giveUpAfterDelaysExhausted() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(5), .milliseconds(5)])
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                throw URLError(.notConnectedToInternet)
            },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("give-up runs after delays") { gaveUp }
        try check(attempts == 2 && controller.timedOut && !controller.isWaiting, "timedOut set on give-up")
    }

    private static func deadlineCutsOffSlowAttempt() async throws {
        let controller = CallReconnectController(
            delays: [.milliseconds(5), .milliseconds(5)],
            window: .seconds(1)
        )
        var attemptTimedOut = false
        var gaveUp = false
        var attemptCancelled = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                do {
                    try await Task.sleep(for: .seconds(30))
                    return true
                } catch {
                    attemptCancelled = true
                    throw error
                }
            },
            onAttemptTimedOut: { attemptTimedOut = true },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("deadline cancels stuck attempt and gives up") { gaveUp }
        try check(attemptTimedOut && attemptCancelled && controller.timedOut && !controller.isWaiting,
                  "slow attempt cut off at deadline")
    }

    private static func cancelWhileWaiting() async throws {
        let controller = CallReconnectController(delays: [.seconds(5), .seconds(5)])
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                return true
            },
            onGiveUp: { gaveUp = true }
        )
        try check(controller.isWaiting, "waiting before cancel")
        controller.cancel(resetTimedOut: true)
        try check(!controller.isWaiting && !controller.isAutoReconnectActive && !controller.timedOut && attempts == 0 && !gaveUp,
                  "cancel stops loop immediately without timeout")
    }

    private static func duplicateScheduleIgnoredWhileWaiting() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(15), .milliseconds(15)])
        var firstAttempts = 0
        var secondAttempts = 0
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                firstAttempts += 1
                return true
            },
            onGiveUp: {}
        )
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                secondAttempts += 1
                return true
            },
            onGiveUp: {}
        )
        try await eventually("first schedule finishes") { !controller.isWaiting }
        try check(firstAttempts == 1 && secondAttempts == 0, "duplicate schedule ignored while waiting")
    }

    private static func terminalSignInStopsWithoutTimeout() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(5), .milliseconds(5)])
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                throw SkydiveAuthError.unauthorized
            },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("terminal auth error stops loop") { !controller.isWaiting }
        try check(attempts == 1 && !gaveUp && !controller.timedOut,
                  "terminal sign-in error does not retry or mark timedOut")
        try check(CallReconnectController.isTerminalSignInFailure(SkydiveAuthError.unauthorized), "auth unauthorized")
        try check(CallReconnectController.isTerminalSignInFailure(SkydiveAuthError.accountChanged), "auth accountChanged")
        try check(CallReconnectController.isTerminalSignInFailure(SkydiveAccountError.unauthorized), "account unauthorized")
        try check(CallReconnectController.isTerminalSignInFailure(ScreenControlError.unauthorized), "screen control unauthorized")
        try check(!CallReconnectController.isTerminalSignInFailure(SkydiveAuthError.refreshFailed), "refreshFailed is transient")
        try check(!CallReconnectController.isTerminalSignInFailure(URLError(.notConnectedToInternet)), "URLError is transient")
    }

    private static func transientRefreshContinuesRetrying() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(5), .milliseconds(5)])
        var attempts = 0
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                if attempts == 1 { throw SkydiveAuthError.refreshFailed }
                return true
            },
            onGiveUp: {}
        )
        try await eventually("transient refresh failure retries and recovers") { !controller.isWaiting }
        try check(attempts == 2 && !controller.timedOut, "refreshFailed retried cleanly")
    }

    private static func networkChangeBeforeFirstWait() async throws {
        let controller = CallReconnectController(delays: [.seconds(5)])
        var attempts = 0
        controller.networkChanged()
        controller.scheduleIfNeeded(canContinue: { true }, attempt: { attempts += 1; return true }, onGiveUp: {})
        try await Task.sleep(for: .milliseconds(100))
        try check(attempts == 0 && controller.isWaiting, "change before the schedule does not skip its wait")
        controller.cancel()
        controller.scheduleIfNeeded(canContinue: { true }, attempt: { attempts += 1; return true }, onGiveUp: {})
        for _ in 0..<5 { controller.networkChanged() }
        try await eventually("change before the first wait starts an attempt") { !controller.isWaiting }
        try check(attempts == 1, "several changes cause one attempt")
    }

    private static func networkChangeKeepsScheduledAttempts() async throws {
        let delays = [Duration](repeating: .milliseconds(150), count: 6)
        let controller = CallReconnectController(delays: delays)
        let startedAt = ContinuousClock.now
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                throw URLError(.notConnectedToInternet)
            },
            onGiveUp: { gaveUp = true }
        )
        for extra in 1...3 {
            controller.networkChanged()
            try await eventually("extra attempt \(extra)", timeout: .milliseconds(100)) { attempts == extra }
        }
        try await eventually("gives up after every scheduled attempt") { gaveUp }
        try check(attempts == 9 && ContinuousClock.now - startedAt >= .milliseconds(900),
                  "extra attempts do not use up scheduled ones")
    }

    private static func networkChangeKeepsDeadline() async throws {
        let controller = CallReconnectController(delays: [.seconds(5)], window: .milliseconds(300))
        let startedAt = ContinuousClock.now
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                throw URLError(.notConnectedToInternet)
            },
            onGiveUp: { gaveUp = true }
        )
        while !gaveUp, ContinuousClock.now - startedAt < .seconds(2) {
            controller.networkChanged()
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(gaveUp && attempts > 1 && ContinuousClock.now - startedAt < .seconds(1),
                  "network changes do not extend the reconnect window")
    }

    private static func networkChangeDuringLastAttempt() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(10)])
        var attempts = 0
        var gaveUp = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                attempts += 1
                guard attempts == 1 else { return true }
                controller.networkChanged()
                throw URLError(.notConnectedToInternet)
            },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("change during the last attempt gets one more") { !controller.isWaiting }
        try check(attempts == 2 && !gaveUp, "last attempt is followed by the changed network")
    }

    private static func silenceAfterNetworkChange() async throws {
        let controller = CallReconnectController(silenceLimit: .milliseconds(300), watchWindow: .seconds(1))
        var silent = [Int]()
        final class Packets { var count: Int? = 100 }
        let packets = Packets()
        controller.watchAfterNetworkChange(connectionID: 1, received: { packets.count }, onSilent: { silent.append(1) })
        try await Task.sleep(for: .milliseconds(100))
        packets.count = 40
        try await eventually("a falling total counts as silence") { silent == [1] }
        controller.watchAfterNetworkChange(connectionID: 1, received: { packets.count }, onSilent: { silent.append(2) })
        controller.watchAfterNetworkChange(connectionID: 2, received: { packets.count }, onSilent: { silent.append(3) })
        try await eventually("a new connection replaces the old check") { silent == [1, 3] }
        packets.count = nil
        controller.watchAfterNetworkChange(connectionID: 2, received: { packets.count }, onSilent: { silent.append(4) })
        try await Task.sleep(for: .milliseconds(800))
        try check(silent == [1, 3], "a closed connection is not silent")
    }

    private static func pausesBetweenPackets() async throws {
        func watch(again: Duration? = nil, times: Int = 1, packets: @escaping (Double) -> Int) async throws -> (silentAt: Double?, endedAt: Double) {
            let start = ContinuousClock.now
            let clock = Mutex(Duration.zero)
            func seconds() -> Double { clock.withLock { $0 } / .seconds(1) }
            let controller = CallReconnectController(sleep: { duration in
                try Task.checkCancellation()
                clock.withLock { $0 += duration }
            }, now: { start + clock.withLock { $0 } })
            var silentAt: Double?
            var again = again
            func begin() {
                controller.watchAfterNetworkChange(connectionID: 1, received: {
                    if let time = again, clock.withLock({ $0 }) >= time {
                        again = nil
                        begin()
                    }
                    return packets(seconds())
                }, onSilent: { silentAt = seconds() })
            }
            for _ in 0..<times {
                begin()
                var last = -1.0
                while last != seconds() {
                    last = seconds()
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            return (silentAt, seconds())
        }
        let paused = try await watch { 100 + Int($0 / 2.5) }
        try check(paused.silentAt == nil && paused.endedAt == 10, "a call with short pauses is kept, got \(paused)")
        let stopped = try await watch { 100 + Int(min($0, 4) * 4) }
        try check(stopped.silentAt == 7, "a call that goes silent later is noticed after 3 seconds, got \(stopped)")
        let changedAgain = try await watch(again: .seconds(8)) { 100 + Int(min($0, 11) * 4) }
        try check(changedAgain.silentAt == 14, "another network change keeps the check going, got \(changedAgain)")
        let changedLater = try await watch(times: 2) { 100 + Int(min($0, 12) * 4) }
        try check(changedLater.silentAt == 15, "a network change after the check ended starts a new one, got \(changedLater)")
    }

    private static func endedCallStopsReconnecting() async throws {
        let controller = CallReconnectController(delays: [.milliseconds(5)], window: .seconds(20))
        var inCall = true
        var attempts = 0
        var cancelled = false
        var gaveUp = false
        func schedule() {
            controller.scheduleIfNeeded(
                canContinue: { inCall },
                attempt: {
                    attempts += 1
                    do { try await Task.sleep(for: .seconds(30)) } catch { cancelled = true }
                    return true
                },
                onGiveUp: { gaveUp = true }
            )
        }
        schedule()
        try await eventually("the attempt starts") { attempts == 1 }
        controller.cancel()
        try await eventually("ending the call cancels the running attempt") { cancelled }
        schedule()
        inCall = false
        try await eventually("a call that ended while waiting stops the schedule") { !controller.isWaiting }
        try check(attempts == 1 && !gaveUp && !controller.timedOut, "a call that ended while waiting is not dialled again")
    }

    private static func streamReconnectingAndAnnouncements() async throws {
        let packet = try CallInstructionAssembler.assemble(
            baseRules: "rules",
            ownerPrompt: "",
            enabledSkills: [],
            memoryNotes: []
        )
        let request = CallStartRequest(route: .agentDesk, packet: packet)
        let live = CallLiveState(request: request)
        let controller = CallReconnectController()
        try check(controller.syncPhase(sessionState: .live(live)) == nil, "initial live does not announce reconnected")
        try check(controller.setStreamReconnecting(true), "stream reconnecting transitions to true")
        try check(controller.isReconnecting(sessionState: .live(live)) && controller.isAutoReconnectActive,
                  "stream reconnecting surfaces as reconnecting")
        try check(controller.syncPhase(sessionState: .live(live)) == .reconnecting, "announces reconnecting once")
        try check(controller.syncPhase(sessionState: .live(live)) == nil, "no duplicate reconnecting announcement")
        try check(controller.setStreamReconnecting(false), "stream reconnecting transitions to false")
        try check(controller.syncPhase(sessionState: .live(live)) == .reconnected, "announces reconnected")
        try check(controller.syncPhase(sessionState: .live(live)) == nil, "no duplicate reconnected announcement")

        let lostController = CallReconnectController(delays: [.milliseconds(5)])
        try check(lostController.syncPhase(sessionState: .reconnecting(live, attempt: 0)) == .reconnecting, "reconnecting state announces")
        var gaveUp = false
        lostController.scheduleIfNeeded(
            canContinue: { true },
            attempt: { throw URLError(.notConnectedToInternet) },
            onGiveUp: { gaveUp = true }
        )
        try await eventually("timeout sets lost") { gaveUp }
        try check(lostController.syncPhase(sessionState: .ended(.connectionFailed)) == .connectionLost,
                  "timeout announces connection lost")
        lostController.clearTimedOut()
        try check(lostController.syncPhase(sessionState: .idle) == nil, "idle after clearTimedOut emits nothing")
    }
}
