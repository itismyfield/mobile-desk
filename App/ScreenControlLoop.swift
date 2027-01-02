import Foundation
import CryptoKit

struct ScreenControlStepLog: Sendable {
    let step: Int
    let captureMs: Int
    let settled: Bool
    let knowsFrontApp: Bool
    let firstMs: Int?
    let fullMs: Int?
    let dispatchMs: Int
    let summary: String

    var line: String {
        func text(_ milliseconds: Int?) -> String { milliseconds.map { "\($0)ms" } ?? "-" }
        return "T\(step) cap=\(captureMs)ms \(settled ? "still" : "moving") front=\(knowsFrontApp ? "pid" : "app") first=\(text(firstMs)) full=\(text(fullMs)) disp=\(dispatchMs)ms \(summary)"
    }
}

private extension ScreenControlCommand {
    var summary: String {
        switch self {
        case .act(let step): step.screenControlSummary
        case .action(let request): request.action.name
        case .goal: "goal"
        case .ask: "ask"
        case .answer: "answer"
        case .fail: "fail"
        case .malformed: "malformed"
        }
    }

    var waitsForResult: Bool {
        if case .action(let request) = self { return request.action.waits }
        return false
    }
}

private extension Duration {
    var milliseconds: Int { Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000) }
}

actor ScreenControlCallLoop {
    struct Hooks: Sendable {
        let capture: @Sendable (LastAction?) async throws -> ScreenControlFrame
        let look: @Sendable () async -> ScreenLook
        let dispatch: @Sendable (ControlStep) async throws -> Bool
        let speak: @Sendable (String) async -> Void
        let goal: @Sendable (String) async -> Void
        let act: @Sendable (CallActionRequest) async -> CallActionResult
        let hardStop: @Sendable () -> Void
        let teardown: @Sendable () -> Void
        let onTurn: (@Sendable (ScreenControlStepLog) async -> Void)?
        let onFinish: (@Sendable (String, Int, Int) async -> Void)?
        let onAsk: (@Sendable (String) async -> Void)?
        let onFail: (@Sendable (String) async -> Void)?

        init(
            capture: @escaping @Sendable (LastAction?) async throws -> ScreenControlFrame,
            look: @escaping @Sendable () async -> ScreenLook,
            dispatch: @escaping @Sendable (ControlStep) async throws -> Bool,
            speak: @escaping @Sendable (String) async -> Void,
            goal: @escaping @Sendable (String) async -> Void,
            act: @escaping @Sendable (CallActionRequest) async -> CallActionResult,
            hardStop: @escaping @Sendable () -> Void,
            teardown: @escaping @Sendable () -> Void,
            onTurn: (@Sendable (ScreenControlStepLog) async -> Void)? = nil,
            onFinish: (@Sendable (String, Int, Int) async -> Void)? = nil,
            onAsk: (@Sendable (String) async -> Void)? = nil,
            onFail: (@Sendable (String) async -> Void)? = nil
        ) {
            self.capture = capture
            self.look = look
            self.dispatch = dispatch
            self.speak = speak
            self.goal = goal
            self.act = act
            self.hardStop = hardStop
            self.teardown = teardown
            self.onTurn = onTurn
            self.onFinish = onFinish
            self.onAsk = onAsk
            self.onFail = onFail
        }
    }

    private let model: any ScreenControlModelClient
    private let instructions: String
    private var lateMemories: [String] = []
    private var lastAction: LastAction?
    private let hooks: Hooks
    private var active: Task<Void, Error>?
    private var closed = false
    private var pending: Context
    private var working: Work?

    struct EarlyOpenResult: Sendable {
        let before: ScreenLook?
        let completed: ContinuousClock.Instant
        let succeeded: Bool
        let failure: String?
    }

    struct EarlyOpen: Sendable {
        let appName: String
        let heard: String
        let step: ControlStep
        let wait: @Sendable () async -> EarlyOpenResult
        let cancel: @Sendable () -> Void
    }

    struct Context: Sendable {
        var dialogue: [ScreenControlExchange] = []
        var completed: [ControlStep] = []
        var actions: [ScreenControlActionRecord] = []
        var failure: String?
    }

    private struct Work {
        let id: UUID
        let prompt: String
        let prior: Context
        var completed: [ControlStep]
        var actions: [ScreenControlActionRecord]
        var failure: String?

        init(id: UUID, prompt: String, prior: Context) {
            self.id = id
            self.prompt = prompt
            self.prior = prior
            completed = prior.completed
            actions = prior.actions
        }

        var interrupted: Context {
            .init(dialogue: prior.dialogue + [.init(request: prompt, question: nil)], completed: completed, actions: actions,
                  failure: failure)
        }

        var failed: Context {
            completed.count > prior.completed.count || actions.count > prior.actions.count || failure != nil ? interrupted : prior
        }
    }

    private struct Turn {
        let index: Int
        let frame: ScreenControlFrame
        let captureMs: Int
        let start = ContinuousClock.now
        var repeated: [ScreenControlCommand]?
        var commands: [ScreenControlCommand] = []
        var next = 0
        var completed: [ControlStep]
        var failure: String?
        var first: ContinuousClock.Instant?
        var full: ContinuousClock.Instant?
        var dispatched = Duration.zero

        func log(_ summary: String? = nil) -> ScreenControlStepLog {
            .init(step: index, captureMs: captureMs, settled: frame.settled, knowsFrontApp: frame.look.front.pid != nil,
                  firstMs: first.map { ($0 - start).milliseconds },
                  fullMs: full.map { ($0 - start).milliseconds }, dispatchMs: dispatched.milliseconds,
                  summary: summary ?? commands.map(\.summary).joined(separator: ","))
        }
    }

    private enum Outcome { case next, stuck, ask(String), answer(String), fail(String) }

    init(model: any ScreenControlModelClient, instructions: String, context: Context = .init(), hooks: Hooks) {
        self.model = model
        self.instructions = instructions
        pending = context
        self.hooks = hooks
    }

    func appendMemory(_ text: String) -> Bool {
        guard !closed else { return false }
        lateMemories.append(text)
        return true
    }

    func isAcknowledgementDuringWork(_ text: String) -> Bool {
        working != nil && CallAcknowledgement.matches(text)
    }

    func receive(_ event: DictationEvent, early: EarlyOpen? = nil, onSent: @escaping @Sendable () -> Void = {}) async throws {
        guard !closed else { return }
        if let text = event.draftText, BridgeCallStopDetector.isStopUtterance(text) {
            early?.cancel()
            stop()
            if case .final = event { pending = Context() }
            return
        }
        if case .failure = event { throw ScreenControlError.dictationFailed }
        guard case .final = event, let prompt = event.draftText else { return }
        let prior = working?.interrupted ?? pending
        if active != nil { stop() }
        pending = Context()
        let id = UUID()
        working = Work(id: id, prompt: prompt, prior: prior)
        let task = Task {
            defer { endWork(id) }
            do {
                try await run(prompt, after: prior, early: early, id: id, onSent: onSent)
            } catch let error where !(error is CancellationError) {
                if let working, working.id == id { pending = working.failed }
                throw error
            }
        }
        active = task
        defer { if active == task { active = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            early?.cancel()
            task.cancel()
        }
    }

    private func updateWork(_ id: UUID, completed: [ControlStep], failure: String? = nil) {
        guard working?.id == id else { return }
        working?.completed = completed
        working?.failure = failure
    }

    private func endWork(_ id: UUID) {
        if working?.id == id { working = nil }
    }

    private static func hasRemainingWork(in commands: [ScreenControlCommand], after index: Int) -> Bool {
        commands[(index + 1)...].contains { next in
            switch next {
            case .act, .ask, .fail: return true
            case .action(let request): return request.action.waits
            case .goal, .answer, .malformed: return false
            }
        }
    }

    private static func hasAwaitedAction(in turn: Turn) -> Bool {
        turn.commands[(turn.next + 1)...].contains(where: \.waitsForResult)
    }

    private static func normalized(_ commands: [ScreenControlCommand]) -> [ScreenControlCommand] {
        var result: [ScreenControlCommand] = []
        for (index, command) in commands.enumerated() {
            switch command {
            case .goal: continue
            case .action(let request) where !request.action.waits: continue
            case .answer:
                if hasRemainingWork(in: commands, after: index) {
                    continue
                }
                return result + [command]
            case .act(.openApp(let name, let bundleID)):
                let app = name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
                return result + [.act(.openApp(name: app, bundleID: bundleID))]
            case .act(.openSetting), .act(.openURL), .malformed, .ask, .fail, .action:
                return result + [command]
            case .act: result.append(command)
            }
        }
        return result
    }

    private static func mayRepeat(_ arrived: [ScreenControlCommand], _ last: [ScreenControlCommand]) -> Bool {
        var actions = normalized(arrived)
        if case .answer = actions.last { actions.removeLast() }
        return last.starts(with: actions)
    }

    private func run(_ prompt: String, after prior: Context, early: EarlyOpen?, id: UUID, onSent: @Sendable () -> Void) async throws {
        var completed = prior.completed
        var actions = prior.actions
        var failure = prior.failure
        var activeEarlyOpen: ScreenControlEarlyOpen?
        var lastDigest: SHA256.Digest?
        var lastCommands = [ScreenControlCommand]()
        var repeats = 0
        var turnIndex = 0
        let runStart = ContinuousClock.now
        func finished(_ outcome: String) async {
            await hooks.onFinish?(outcome, turnIndex, (ContinuousClock.now - runStart).milliseconds)
        }
        if let early {
            updateWork(id, completed: completed, failure: "\(early.step.screenControlSummary) may have partly run.")
            let outcome = await withTaskCancellationHandler {
                await early.wait()
            } onCancel: {
                early.cancel()
            }
            try Task.checkCancellation()
            if outcome.succeeded {
                completed.append(early.step)
                lastAction = .init(before: outcome.before, opensApp: true, completed: outcome.completed)
                activeEarlyOpen = .init(appName: early.appName, heard: early.heard)
            } else {
                failure = outcome.failure ?? "\(early.step.screenControlSummary) failed and may have partly run."
                if let before = outcome.before {
                    lastAction = .init(before: before, opensApp: true, completed: outcome.completed)
                }
            }
            updateWork(id, completed: completed, failure: failure)
        }
        while true {
            try Task.checkCancellation()
            turnIndex += 1
            let captureStart = ContinuousClock.now
            let frame = try await hooks.capture(lastAction)
            try Task.checkCancellation()
            lastAction = nil
            let digest = SHA256.hash(data: frame.bytes)
            var turn = Turn(index: turnIndex, frame: frame, captureMs: (ContinuousClock.now - captureStart).milliseconds,
                            repeated: digest == lastDigest && repeats == 2 ? lastCommands : nil, completed: completed)
            let outcome: Outcome
            do {
                outcome = try await respond(to: .init(instructions: instructions, prompt: prompt, frame: frame,
                                                      completed: completed, actions: actions, dialogue: prior.dialogue,
                                                      earlyOpen: activeEarlyOpen, failure: failure,
                                                      lateMemories: lateMemories), in: &turn, id: id, onSent: onSent)
            } catch {
                try Task.checkCancellation()
                await hooks.onTurn?(turn.log())
                await finished("error:\(error)")
                throw error
            }
            completed = turn.completed
            failure = turn.failure
            if let working, working.id == id { actions = working.actions }
            let sent = Self.normalized(turn.commands)
            repeats = digest == lastDigest && sent == lastCommands ? repeats + 1 : 1
            lastDigest = digest
            lastCommands = sent
            if case .stuck = outcome { await hooks.onTurn?(turn.log("repeat3")) }
            else { await hooks.onTurn?(turn.log()) }
            switch outcome {
            case .next: continue
            case .stuck:
                let korean = prompt.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
                let notice = korean ? "더 진행되지 않아요. 어떻게 할까요?"
                    : "I'm not making progress. How should I proceed?"
                await finished("stuck")
                await ask(notice, about: prompt, after: prior, completed: completed, actions: actions)
            case .ask(let text):
                await finished("ask")
                await ask(text, about: prompt, after: prior, completed: completed, actions: actions)
            case .answer(let text):
                await finished("answer")
                await hooks.speak(text)
            case .fail(let reason):
                await finished("fail")
                await hooks.onFail?(reason)
                await hooks.speak(reason)
            }
            return
        }
    }

    private func respond(to input: ScreenControlTurn, in turn: inout Turn, id: UUID,
                         onSent: @Sendable () -> Void) async throws -> Outcome {
        let events = try await model.turn(input)
        onSent()
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .command(let command): turn.commands.append(command)
            case .completed(let instant): turn.full = instant
            }
            let start = ContinuousClock.now
            defer { turn.dispatched += ContinuousClock.now - start }
            if let outcome = try await execute(&turn, id: id) { return outcome }
        }
        try Task.checkCancellation()
        throw ScreenControlError.invalidResponse
    }

    private func execute(_ turn: inout Turn, id: UUID) async throws -> Outcome? {
        let isFull = turn.full != nil
        let unfinished: Outcome? = isFull ? .next : nil
        if turn.failure != nil { return unfinished }
        if let repeated = turn.repeated {
            if isFull {
                if Self.normalized(turn.commands) == repeated { return .stuck }
            } else if Self.mayRepeat(turn.commands, repeated) {
                return nil
            }
            turn.repeated = nil
        }
        while turn.next < turn.commands.count {
            try Task.checkCancellation()
            let command = turn.commands[turn.next]
            switch command {
            case .act(let step):
                do {
                    guard let mapped = try? turn.frame.normalized(step) else {
                        throw ScreenControlError.notSent("it points outside the screen")
                    }
                    let before = step.isWait ? lastAction?.before : await hooks.look()
                    try Task.checkCancellation()
                    if step.usesCoordinates, let before, !before.front.isSame(as: turn.frame.look.front) {
                        turn.failure = "\(step.screenControlSummary) was not sent because another app came to the front. Later commands were skipped."
                        lastAction = .init(before: turn.frame.look, opensApp: true, completed: .now)
                        return .next
                    }
                    updateWork(id, completed: turn.completed,
                               failure: "\(step.screenControlSummary) may have partly run.")
                    if turn.first == nil { turn.first = .now }
                    defer {
                        if !step.isWait || lastAction == nil {
                            lastAction = .init(before: before, opensApp: step.opensApp, completed: .now)
                        }
                    }
                    guard try await hooks.dispatch(mapped) else { throw ScreenControlError.actionFailed }
                } catch ScreenControlError.notSent(let reason) {
                    turn.failure = "\(step.screenControlSummary) was not sent because \(reason). Later commands were skipped."
                    updateWork(id, completed: turn.completed, failure: turn.failure)
                    return unfinished
                } catch ScreenControlError.textUnconfirmed(let sent) {
                    turn.failure = sent
                        ? "type was sent, but the text did not show up on the screen. Check the field before typing again. Later commands, including return, were skipped."
                        : "type was not sent because the field lost its focus. Tap the field and type again. Later commands were skipped."
                    updateWork(id, completed: turn.completed, failure: turn.failure)
                    return unfinished
                } catch let error where !(error is CancellationError) {
                    turn.failure = "\(step.screenControlSummary) failed (\(error)) and may have partly run. Later commands were skipped."
                    return unfinished
                }
                turn.completed.append(step)
                updateWork(id, completed: turn.completed)
                switch step {
                case .openApp, .openSetting, .openURL: return .next
                default: break
                }
            case .action(let request):
                guard request.action.waits else {
                    _ = await hooks.act(request)
                    break
                }
                let record = ScreenControlActionRecord(request)
                if working?.id == id { working?.actions.append(record) }
                let act = hooks.act
                await Task { record.finish(await act(request)) }.value
                try Task.checkCancellation()
                return .next
            case .goal(let text): await hooks.goal(text)
            case .malformed(let reason):
                turn.failure = reason
                return .next
            case .ask(let text): return .ask(text)
            case .answer where Self.hasAwaitedAction(in: turn), .fail where Self.hasAwaitedAction(in: turn): break
            case .answer(let text) where Self.hasRemainingWork(in: turn.commands, after: turn.next):
                await hooks.speak(text)
            case .answer(let text), .fail(let text):
                guard isFull else { return nil }
                working = nil
                for later in turn.commands[(turn.next + 1)...] {
                    if case .goal(let goal) = later { await hooks.goal(goal) }
                    if case .action(let request) = later { _ = await hooks.act(request) }
                }
                if case .fail = command { return .fail(text) }
                return .answer(text)
            }
            turn.next += 1
        }
        return unfinished
    }

    private func ask(_ question: String, about prompt: String, after prior: Context, completed: [ControlStep],
                     actions: [ScreenControlActionRecord]) async {
        guard !Task.isCancelled else { return }
        working = nil
        pending = Context(dialogue: prior.dialogue + [.init(request: prompt, question: question)], completed: completed, actions: actions)
        await hooks.onAsk?(question)
        await hooks.speak(question)
    }

    func stop(clearContext: Bool = false) {
        if clearContext { pending = Context() }
        active?.cancel()
        active = nil
        working = nil
        hooks.hardStop()
    }

    @discardableResult
    func close() -> Context {
        let context = working?.interrupted ?? pending
        guard !closed else { return context }
        closed = true
        stop()
        hooks.teardown()
        return context
    }
}
