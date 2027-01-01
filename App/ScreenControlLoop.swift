import Foundation
import CryptoKit

actor ScreenControlCallLoop {
    struct Hooks: Sendable {
        let capture: @Sendable (ContinuousClock.Instant?) async throws -> ScreenControlFrame
        let dispatch: @Sendable (ControlStep) async throws -> Bool
        let speak: @Sendable (String) async -> Void
        let goal: @Sendable (String) async -> Void
        let hardStop: @Sendable () -> Void
        let teardown: @Sendable () -> Void
        let onTurn: (@Sendable (Int, Int, Int, Int, String) async -> Void)?
        let onFinish: (@Sendable (String, Int, Int) async -> Void)?
        let onAsk: (@Sendable (String) async -> Void)?
        let onFail: (@Sendable (String) async -> Void)?

        init(
            capture: @escaping @Sendable (ContinuousClock.Instant?) async throws -> ScreenControlFrame,
            dispatch: @escaping @Sendable (ControlStep) async throws -> Bool,
            speak: @escaping @Sendable (String) async -> Void,
            goal: @escaping @Sendable (String) async -> Void,
            hardStop: @escaping @Sendable () -> Void,
            teardown: @escaping @Sendable () -> Void,
            onTurn: (@Sendable (Int, Int, Int, Int, String) async -> Void)? = nil,
            onFinish: (@Sendable (String, Int, Int) async -> Void)? = nil,
            onAsk: (@Sendable (String) async -> Void)? = nil,
            onFail: (@Sendable (String) async -> Void)? = nil
        ) {
            self.capture = capture
            self.dispatch = dispatch
            self.speak = speak
            self.goal = goal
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
    private var lastActionCompletion: ContinuousClock.Instant?
    private let hooks: Hooks
    private var active: Task<Void, Error>?
    private var closed = false
    private var pending = Pending()
    private var working: Work?

    private struct Pending {
        var dialogue: [ScreenControlExchange] = []
        var completed: [ControlStep] = []
        var failure: String?
    }

    private struct Work {
        let id: UUID
        let prompt: String
        let dialogue: [ScreenControlExchange]
        var completed: [ControlStep]
        var dispatching: ControlStep?

        var interrupted: Pending {
            .init(dialogue: dialogue + [.init(request: prompt, question: nil)], completed: completed,
                  failure: dispatching.map { "\($0.screenControlSummary) may have partly run." })
        }
    }

    init(model: any ScreenControlModelClient, instructions: String, hooks: Hooks) {
        self.model = model
        self.instructions = instructions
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

    func receive(_ event: DictationEvent) async throws {
        guard !closed else { return }
        if let text = event.draftText, BridgeCallStopDetector.isStopUtterance(text) {
            stop()
            if case .final = event { pending = Pending() }
            return
        }
        if case .failure = event { throw ScreenControlError.dictationFailed }
        guard case .final = event, let prompt = event.draftText else { return }
        let prior = working?.interrupted ?? pending
        if active != nil { stop() }
        pending = Pending()
        let id = UUID()
        working = Work(id: id, prompt: prompt, dialogue: prior.dialogue, completed: prior.completed)
        let task = Task {
            defer { endWork(id) }
            try await run(prompt, after: prior, id: id)
        }
        active = task
        defer { if active == task { active = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func updateWork(_ id: UUID, completed: [ControlStep], dispatching: ControlStep? = nil) {
        guard working?.id == id else { return }
        working?.completed = completed
        working?.dispatching = dispatching
    }

    private func endWork(_ id: UUID) {
        if working?.id == id { working = nil }
    }

    private static func hasRemainingWork(in commands: [ScreenControlCommand], after index: Int) -> Bool {
        commands[(index + 1)...].contains { next in
            switch next {
            case .act, .ask, .fail: return true
            case .goal, .answer, .malformed: return false
            }
        }
    }

    private static func normalized(_ commands: [ScreenControlCommand]) -> [ScreenControlCommand] {
        var result: [ScreenControlCommand] = []
        for (index, command) in commands.enumerated() {
            switch command {
            case .goal: continue
            case .answer:
                if hasRemainingWork(in: commands, after: index) {
                    continue
                }
                return result + [command]
            case .act(.openApp(let name, let bundleID)):
                let app = name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
                return result + [.act(.openApp(name: app, bundleID: bundleID))]
            case .act(.openSetting), .act(.openURL), .malformed, .ask, .fail:
                return result + [command]
            case .act: result.append(command)
            }
        }
        return result
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func run(_ prompt: String, after prior: Pending, id: UUID) async throws {
        var completed = prior.completed
        var failure = prior.failure
        var lastDigest: SHA256.Digest?
        var lastCommands = [ScreenControlCommand]()
        var repeats = 0
        var turnIndex = 0
        let runStart = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            turnIndex += 1
            let captureStart = ContinuousClock.now
            let frame = try await hooks.capture(lastActionCompletion)
            try Task.checkCancellation()
            let captureMs = Self.milliseconds(since: captureStart)
            lastActionCompletion = nil
            let modelStart = ContinuousClock.now
            let commands: [ScreenControlCommand]
            do {
                commands = try await model.turn(.init(instructions: instructions, prompt: prompt, frame: frame,
                                                      completed: completed, dialogue: prior.dialogue, failure: failure,
                                                      lateMemories: lateMemories))
            } catch let error as ScreenControlError {
                try Task.checkCancellation()
                switch error {
                case .rateLimited, .usageUnavailable, .http(429), .http(503):
                    working = nil
                    pending = Pending(dialogue: prior.dialogue, completed: completed)
                default: break
                }
                await hooks.onFinish?("error:\(error)", turnIndex, Self.milliseconds(since: runStart))
                throw error
            }
            let modelMs = Self.milliseconds(since: modelStart)
            try Task.checkCancellation()
            let digest = SHA256.hash(data: frame.bytes)
            let actions = Self.normalized(commands)
            repeats = digest == lastDigest && actions == lastCommands ? repeats + 1 : 1
            lastDigest = digest
            lastCommands = actions
            if repeats == 3 {
                let korean = prompt.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
                let notice = korean ? "더 진행되지 않아요. 어떻게 할까요?"
                    : "I'm not making progress. How should I proceed?"
                await hooks.onTurn?(turnIndex, captureMs, modelMs, 0, "repeat3")
                await hooks.onFinish?("stuck", turnIndex, Self.milliseconds(since: runStart))
                await ask(notice, about: prompt, after: prior, completed: completed)
                return
            }
            failure = nil
            let dispatchStart = ContinuousClock.now
            let summary = commands.map { cmd -> String in
                switch cmd {
                case .act(let s): return s.screenControlSummary
                case .goal: return "goal"
                case .ask: return "ask"
                case .answer: return "answer"
                case .fail: return "fail"
                case .malformed: return "malformed"
                }
            }.joined(separator: ",")
            batch: for (index, command) in commands.enumerated() {
                try Task.checkCancellation()
                switch command {
                case .act(let step):
                    do {
                        let mapped = try frame.normalized(step)
                        updateWork(id, completed: completed, dispatching: step)
                        defer { lastActionCompletion = .now }
                        guard try await hooks.dispatch(mapped) else { throw ScreenControlError.actionFailed }
                    } catch let error where !(error is CancellationError) {
                        failure = "\(step.screenControlSummary) failed (\(error)) and may have partly run. Later commands were skipped."
                        break batch
                    }
                    completed.append(step)
                    updateWork(id, completed: completed)
                    switch step {
                    case .openApp, .openSetting, .openURL: break batch
                    default: break
                    }
                case .goal(let text): await hooks.goal(text)
                case .malformed(let reason):
                    failure = reason
                    break batch
                case .ask(let text):
                    await hooks.onTurn?(turnIndex, captureMs, modelMs, Self.milliseconds(since: dispatchStart), summary)
                    await hooks.onFinish?("ask", turnIndex, Self.milliseconds(since: runStart))
                    await ask(text, about: prompt, after: prior, completed: completed)
                    return
                case .answer(let text):
                    if Self.hasRemainingWork(in: commands, after: index) {
                        await hooks.speak(text)
                        continue batch
                    }
                    working = nil
                    for next in commands[(index + 1)...] {
                        if case .goal(let g) = next {
                            await hooks.goal(g)
                        }
                    }
                    await hooks.onTurn?(turnIndex, captureMs, modelMs, Self.milliseconds(since: dispatchStart), summary)
                    await hooks.onFinish?("answer", turnIndex, Self.milliseconds(since: runStart))
                    await hooks.speak(text)
                    return
                case .fail(let reason):
                    working = nil
                    for next in commands[(index + 1)...] {
                        if case .goal(let g) = next {
                            await hooks.goal(g)
                        }
                    }
                    await hooks.onTurn?(turnIndex, captureMs, modelMs, Self.milliseconds(since: dispatchStart), summary)
                    await hooks.onFinish?("fail", turnIndex, Self.milliseconds(since: runStart))
                    await hooks.onFail?(reason)
                    await hooks.speak(reason)
                    return
                }
            }
            await hooks.onTurn?(turnIndex, captureMs, modelMs, Self.milliseconds(since: dispatchStart), summary)
        }
    }

    private func ask(_ question: String, about prompt: String, after prior: Pending, completed: [ControlStep]) async {
        guard !Task.isCancelled else { return }
        working = nil
        pending = Pending(dialogue: prior.dialogue + [.init(request: prompt, question: question)], completed: completed)
        await hooks.onAsk?(question)
        await hooks.speak(question)
    }

    func stop(clearContext: Bool = false) {
        if clearContext { pending = Pending() }
        active?.cancel()
        active = nil
        working = nil
        hooks.hardStop()
    }

    func close() {
        guard !closed else { return }
        closed = true
        stop()
        hooks.teardown()
    }
}
