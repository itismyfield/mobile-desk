import Foundation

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
            window: .milliseconds(70)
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
            window: .milliseconds(40)
        )
        var attemptTimedOut = false
        var gaveUp = false
        var attemptCancelled = false
        controller.scheduleIfNeeded(
            canContinue: { true },
            attempt: {
                do {
                    try await Task.sleep(for: .seconds(5))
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
