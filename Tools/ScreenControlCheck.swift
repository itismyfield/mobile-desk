import Network
import Foundation
import Synchronization

private let fullScreen = ScreenVideoLayout(screenWidth: 100, screenHeight: 100)!
private let desk = ScreenLook(front: .init(pid: 10, isMobileDesk: true), picture: nil)
private let calculator = ScreenLook(front: .init(pid: 20, isMobileDesk: false), picture: nil)
private let checks = Mutex(0)

private func check(_ passed: Bool, line: UInt = #line) {
    precondition(passed, "ScreenControl check failed", line: line)
    checks.withLock { $0 += 1 }
}

private typealias Events = AsyncThrowingStream<ScreenControlEvent, any Error>

private func arriving(_ commands: [ScreenControlCommand]) -> Events {
    Events { stream in
        for command in commands { stream.yield(.command(command)) }
        stream.yield(.completed(.now))
        stream.finish()
    }
}

private extension ScreenControlFrame {
    init(format: Format, bytes: Data, layout: ScreenVideoLayout) {
        self.init(format: format, bytes: bytes, layout: layout, look: desk, settled: true)
    }
}

private extension OpenAIResponsesScreenControlClient {
    func commands(_ input: ScreenControlTurn) async throws -> [ScreenControlCommand] {
        var result: [ScreenControlCommand] = []
        for try await event in try await turn(input) {
            if case .command(let command) = event { result.append(command) }
        }
        return result
    }
}

private final class Vault: ScreenControlKeychain {
    private let value = Mutex<ScreenControlTokens?>(.init(clientID: "issued", subject: "mock", access: "first",
                                                      refresh: "old+", expiresAt: Date().addingTimeInterval(3600)))
    func load() throws -> ScreenControlTokens {
        try value.withLock {
            guard let tokens = $0 else { throw ScreenControlError.unauthorized }
            return tokens
        }
    }
    func save(_ tokens: ScreenControlTokens) { value.withLock { $0 = tokens } }
    func clear() { value.withLock { $0 = nil } }
}

private actor Script {
    var requests: [URLRequest] = []
    var replies: [ScreenControlHTTPResponse]

    init(_ replies: [ScreenControlHTTPResponse]) { self.replies = replies }

    func send(_ request: URLRequest) throws -> ScreenControlHTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw ScreenControlError.invalidResponse }
        return replies.removeFirst()
    }
}

private actor SlowModel: ScreenControlModelClient {
    let started: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>
    init(_ started: AsyncStream<Void>.Continuation, _ release: AsyncStream<Void>) {
        self.started = started
        self.release = release
    }
    func turn(_ input: ScreenControlTurn) async throws -> Events {
        let wait = Task { for await _ in release { break } }
        started.yield()
        await wait.value
        check(Task.isCancelled)
        return arriving([.act(.key(.escape)), .answer("late")])
    }
}

private actor PausingModel: ScreenControlModelClient {
    var turns: [ScreenControlTurn] = []
    let paused = AsyncStream<Void>.makeStream()
    func turn(_ input: ScreenControlTurn) async throws -> Events {
        turns.append(input)
        if turns.count == 1 { return arriving([.goal("send a photo"), .act(.home)]) }
        if input.prompt == "send yesterday's photo" || input.prompt == "no, the blue one" {
            paused.continuation.yield()
            try await Task.sleep(for: .seconds(30))
        }
        return arriving([.answer("done")])
    }
}

private actor ScriptedModel: ScreenControlModelClient {
    var turns: [ScreenControlTurn] = []
    var batches: [[ScreenControlCommand]]
    init(_ batches: [[ScreenControlCommand]]) { self.batches = batches }
    func turn(_ input: ScreenControlTurn) throws -> Events {
        turns.append(input)
        guard !batches.isEmpty else { throw ScreenControlError.invalidResponse }
        return arriving(batches.count == 1 ? batches[0] : batches.removeFirst())
    }
}

private final class Recorder: Sendable {
    let log = Mutex<[String]>([])
    let frozen: Bool
    let failing: ControlStep?
    let result: CallActionResult
    init(failing: ControlStep? = nil, frozen: Bool = false, result: CallActionResult = .init(succeeded: true, lines: ["ok"])) {
        self.failing = failing
        self.frozen = frozen
        self.result = result
    }
    var entries: [String] { log.withLock { $0 } }
    func add(_ entry: String) { log.withLock { $0.append(entry) } }
    var hooks: ScreenControlCallLoop.Hooks {
        .init(capture: { _ in
            self.add("frame")
            return .init(format: .png, bytes: Data([UInt8(truncatingIfNeeded: self.frozen ? 0 : self.entries.count)]), layout: fullScreen)
        }, look: { desk }, dispatch: { step in
            if case .press = step { throw ScreenControlError.nameNotUnique }
            self.add(step.screenControlSummary)
            return step != self.failing
        }, speak: { self.add("say " + $0) }, goal: { self.add("goal " + $0) }, act: { request in
            self.add(request.action.name + " " + request.action.fields.map { request[$0.name] }.joined(separator: "|"))
            return self.result
        },
              hardStop: { self.add("stop") }, teardown: { self.add("close") },
              onFail: { self.add("fail " + $0) })
    }
}

private final class Live: Sendable {
    typealias Body = AsyncThrowingStream<UInt8, any Error>
    private let state = Mutex<(requests: [URLRequest], bodies: [Body.Continuation], dropped: Int)>(([], [], 0))

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var dropped: Int { state.withLock { $0.dropped } }

    func message(_ index: Int) throws -> String {
        let body = try JSONSerialization.jsonObject(with: requests[index].httpBody!) as! [String: Any]
        let content = (body["input"] as! [[String: Any]])[0]["content"] as! [[String: String]]
        return content[0]["text"]!
    }

    func send(_ request: URLRequest) -> ScreenControlHTTPResponse {
        check(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        let (body, continuation) = Body.makeStream()
        continuation.onTermination = { [self] reason in
            if case .cancelled = reason { state.withLock { $0.dropped += 1 } }
        }
        state.withLock {
            $0.requests.append(request)
            $0.bodies.append(continuation)
        }
        return .init(status: 200, data: Data(), retryAfter: 7, body: body)
    }

    func raw(_ text: String) {
        let body = state.withLock { $0.bodies.last! }
        for byte in text.utf8 { body.yield(byte) }
    }

    func delta(_ text: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": text])
        raw("event: response.output_text.delta\ndata: " + String(decoding: data, as: UTF8.self) + "\n\n")
    }

    func complete(_ text: String) throws { raw(String(decoding: try ScreenControlCheck.completion(text).data, as: UTF8.self) + "\n\n") }

    func end(_ error: (any Error)? = nil) { state.withLock { $0.bodies.last! }.finish(throwing: error) }

    func client() -> OpenAIResponsesScreenControlClient {
        .init(model: "fixture", keychain: Vault()) { self.send($0) }
    }
}

@main
struct ScreenControlCheck {
    static func eventually(line: UInt = #line, _ ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !ready() {
            precondition(ContinuousClock.now < deadline, "ScreenControl wait timed out", line: line)
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    static func expect(_ expected: ScreenControlError, _ operation: @Sendable () async throws -> Void) async throws {
        do { try await operation(); fatalError("missing rejection") }
        catch let error as ScreenControlError { check(error == expected) }
    }

    static func completed(_ commands: String) throws -> ScreenControlHTTPResponse {
        try completion("{\"commands\":[\(commands)]}")
    }

    static func completion(_ text: String) throws -> ScreenControlHTTPResponse {
        let part = ["type": "output_text", "text": text]
        let item: [String: Any] = ["type": "message", "content": [part]]
        let result: [String: Any] = ["status": "completed", "output": [item]]
        let data = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": result])
        return .init(status: 200, data: Data("data: {\"type\":\"response.created\"}\n\ndata: ".utf8) + data)
    }

    static func auth() async throws {
        check(ScreenControlAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        for json in [#""issued""#, #"["other","issued"]"#] {
            check(try JSONDecoder().decode(ScreenControlAudience.self, from: Data(json.utf8)).values.contains("issued"))
        }
        let auth = ScreenControlAuth(host: UUID(), port: 1455)
        let query = URLComponents(url: auth.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
        func parameter(_ name: String) -> String? { query.first { $0.name == name }?.value }
        check(parameter("code_challenge_method") == "S256" && parameter("client_id") == "dynamic_agent_client")
        check(parameter("redirect_uri") == auth.redirect && parameter("nonce") == auth.nonce)
        let prefix = auth.redirect + "?code=a%2Bb&client_id=issued&state="
        for state in ["wrong", auth.state + "&state=again"] {
            try await expect(.invalidCallback) { _ = try auth.exchange(callback: URL(string: prefix + state)!) }
        }
        let denied = auth.redirect + "?error=access_denied&state="
        try await expect(.accessDenied) { _ = try auth.exchange(callback: URL(string: denied + auth.state)!) }
        try await expect(.invalidCallback) { _ = try auth.exchange(callback: URL(string: denied + "wrong")!) }
        try await expect(.invalidCallback) {
            _ = try auth.exchange(callback: URL(string: auth.redirect + "?error=server_error&state=" + auth.state)!)
        }
        let exchange = try auth.exchange(callback: URL(string: prefix + auth.state)!)
        let body = String(decoding: exchange.request.httpBody!, as: UTF8.self)
        let verifier = URLComponents(string: "?" + body)!.queryItems!.first { $0.name == "code_verifier" }!.value!
        check(verifier.count == 43 && ScreenControlAuth.challenge(verifier) == parameter("code_challenge"))
        check(body.contains("code=a%2Bb") && body.contains("client_id=issued"))
        let grant = Data(#"{"access_token":"mock","refresh_token":"mock","expires_in":600,"scope":"chatgpt.tokens.use.direct","id_token":"fixture"}"#.utf8)
        try await expect(.invalidIdentity) { _ = try exchange.accept(grant) { _, _ in ("mock", "wrong") } }
        let valid = try exchange.accept(grant) { id, client in
            check(id == "fixture" && client == "issued")
            return ("mock", auth.nonce)
        }
        check(valid.subject == "mock")
        try await expect(.invalidResponse) { _ = try exchange.accept(Data("{}".utf8)) { _, _ in ("mock", auth.nonce) } }
        let tokens = ScreenControlTokens(clientID: "hidden-client", subject: "hidden-subject", access: "hidden-access",
                                    refresh: "hidden-refresh", expiresAt: Date())
        var dumped = ""
        dump(tokens, to: &dumped)
        dump(auth, to: &dumped)
        dump(exchange, to: &dumped)
        for text in [dumped, "\(tokens) \(auth) \(exchange)", String(reflecting: [tokens]), String(reflecting: auth), String(reflecting: exchange)] {
            check(text.contains("redacted"))
            for secret in ["hidden", verifier, auth.state, auth.nonce, "a%2Bb"] { check(!text.contains(secret)) }
        }
        let vault = Vault()
        let bad = Script([.init(status: 200, data: Data("{}".utf8))])
        try await expect(.invalidResponse) { _ = try await ScreenControlAuth.refresh(vault.load(), using: { try await bad.send($0) }) }
    }

    static func stream(_ events: String, retryAfter: TimeInterval? = nil) -> ScreenControlHTTPResponse {
        .init(status: 200, data: Data(events.utf8), retryAfter: retryAfter)
    }

    static func responses() async throws {
        let input = ScreenControlTurn(instructions: "", prompt: "find", frame: .init(format: .jpeg, bytes: Data([1]), layout: fullScreen))
        let created = "data: {\"type\":\"response.created\"}\n\n"
        func failed(_ code: String) -> String {
            created + "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"\(code)\"}}}\n\n"
        }
        let unavailable = Data(#"{"error":{"code":"subscription_sharing_usage_unavailable"}}"#.utf8)
        let cases: [(ScreenControlHTTPResponse, ScreenControlError)] = [
            (stream(failed("subscription_sharing_usage_limit_exceeded"), retryAfter: 9), .rateLimited(retryAfter: 9, planLimit: true)),
            (stream(failed("subscription_sharing_usage_unavailable")), .usageUnavailable(retryAfter: nil)),
            (stream(failed("rate_limit_exceeded")), .rateLimited(retryAfter: nil, planLimit: false)),
            (stream(failed("server_error")), .invalidResponse),
            (stream("data: {\"type\":\"error\",\"code\":\"subscription_sharing_usage_limit_exceeded\"}\n\n"), .rateLimited(retryAfter: nil, planLimit: true)),
            (.init(status: 503, data: unavailable, retryAfter: 30), .usageUnavailable(retryAfter: 30)),
            (.init(status: 503, data: Data()), .http(503)),
            (.init(status: 429, data: Data()), .rateLimited(retryAfter: nil, planLimit: false)),
            (stream("data: {broken\n\n"), .invalidResponse),
        ]
        for (reply, error) in cases {
            let script = Script([reply])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            try await expect(error) { _ = try await client.commands(input) }
        }
        let text = "a\u{2028}b\u{2029}c\u{85}d"
        for newline in ["\n", "\r", "\r\n"] {
            let reply = try completed("{\"type\":\"answer\",\"text\":\"\(text)\"}")
            let raw = String(decoding: reply.data, as: UTF8.self)
            check(raw.contains("\u{2028}"))
            let script = Script([stream(raw.replacingOccurrences(of: "\n", with: newline) + newline + newline)])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            let commands = try await client.commands(input)
            check(commands == [.answer(text)])
        }
    }

    static func reasoning() async throws {
        let input = ScreenControlTurn(instructions: "", prompt: "find", frame: .init(format: .jpeg, bytes: Data([1]), layout: fullScreen))
        func efforts(_ script: Script) async throws -> [String?] {
            try await script.requests.filter { $0.url?.path == "/v1/responses" }.map {
                let body = try JSONSerialization.jsonObject(with: $0.httpBody!) as! [String: Any]
                return (body["reasoning"] as? [String: String])?["effort"]
            }
        }
        func rejected(_ param: String) -> ScreenControlHTTPResponse {
            .init(status: 400, data: Data(#"{"error":{"code":"unsupported_parameter","param":"\#(param)"}}"#.utf8))
        }
        let done = try completed(#"{"type":"answer","text":"done"}"#)
        let unauthorized = ScreenControlHTTPResponse(status: 401, data: Data())
        let grant = ScreenControlHTTPResponse(status: 200, data: Data(#"{"access_token":"second","refresh_token":"new","expires_in":600}"#.utf8))

        for param in ["reasoning", "reasoning.effort"] {
            let script = Script([done, rejected(param), done, done, done])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            for _ in 0..<3 { check(try await client.commands(input) == [.answer("done")]) }
            check(try await efforts(script) == ["low", "low", nil, nil])
            await client.beginCall()
            check(try await client.commands(input) == [.answer("done")])
            check(try await efforts(script) == ["low", "low", nil, nil, "low"])
        }

        let twice = Script([rejected("reasoning.effort"), rejected("reasoning.effort")])
        let stuck = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await twice.send($0) }
        try await expect(.http(400)) { _ = try await stuck.commands(input) }
        check(try await efforts(twice) == ["low", nil])

        for replies in [[rejected("reasoning.effort"), unauthorized, grant, done], [unauthorized, grant, rejected("reasoning.effort"), done]] {
            let script = Script(replies)
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            check(try await client.commands(input) == [.answer("done")])
            check(try await efforts(script).last == .some(nil))
        }

        let others: [(ScreenControlHTTPResponse, ScreenControlError)] = [
            (rejected("input"), .http(400)), (.init(status: 400, data: Data()), .http(400)),
            (.init(status: 500, data: rejected("reasoning.effort").data), .http(500)),
        ]
        for (reply, error) in others {
            let script = Script([reply, done])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            try await expect(error) { _ = try await client.commands(input) }
            check(try await client.commands(input) == [.answer("done")])
            check(try await efforts(script) == ["low", "low"])
        }
    }

    static func commands() {
        func one(_ json: String) -> ScreenControlCommand {
            let parsed = ScreenControlCommand.parse("{\"commands\":[\(json)]}")
            check(parsed.count == 1)
            return parsed[0]
        }
        func malformed(_ command: ScreenControlCommand?) -> Bool {
            if case .malformed = command { return true }
            return false
        }
        let keys: [(String, ControlStep)] = [
            ("home", .home), ("Home", .home), ("Return", .enter(field: "focused")), ("ENTER", .enter(field: "focused")),
            ("Backspace", .delete(count: 1, field: "focused")), ("Escape", .key(.escape)), ("ArrowLeft", .key(.left)),
            ("Spotlight", .key(.spotlight)), ("app_switcher", .key(.appSwitcher)), ("Cmd+C", .key(.init(rawValue: "command+c")))
        ]
        for (name, step) in keys { check(one("{\"type\":\"key\",\"name\":\"\(name)\"}") == .act(step)) }
        check(malformed(one(#"{"type":"key","name":"nonsense"}"#)))
        check(one(#"{"type":"long_press","x":0.5,"y":0.2,"duration_ms":600}"#) == .act(.longPress(x: 0.5, y: 0.2, durationMilliseconds: 600)))
        check(one(#"{"type":"drag","from_x":0,"from_y":0,"to_x":1,"to_y":1,"duration_ms":500}"#)
            == .act(.drag(fromX: 0, fromY: 0, toX: 1, toY: 1, durationMilliseconds: 500)))
        check(one(#"{"type":"wait","milliseconds":250}"#) == .act(.wait(milliseconds: 250)))
        let long = String(repeating: "목표", count: 20)
        check(one("{\"type\":\"goal\",\"text\":\"\(long)\"}") == .goal(long))
        for bad in [#"{"type":"tap","x":2,"y":0}"#, #"{"type":"unknown"}"#, #"{"type":"tap","x":0}"#, #"{"type":"wait","milliseconds":0}"#, "7"] {
            check(malformed(one(bad)))
        }
        for text in ["", "sorry", "{}", #"{"commands":[]}"#, #"{"commands":[{"type":"goal"#] {
            let parsed = ScreenControlCommand.parse(text)
            check(parsed.count == 1 && malformed(parsed.first))
        }
        let partial = ScreenControlCommand.parse(#"{"commands":[{"type":"wait","milliseconds":1},{"type":"tap","x":0},{"type":"answer","text":"no"}]}"#)
        check(partial.count == 2 && partial[0] == .act(.wait(milliseconds: 1)) && malformed(partial[1]))
        check(ScreenControlCommand.rules.contains("only once right before a payment") && !ScreenControlCommand.rules.contains("clarification"))
        check(!ScreenControlCommand.rules.contains("15"))
    }

    static func rotatedFrame() async throws {
        var layout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800)!
        layout.contentRect(forScreenWidth: 800, height: 400)
        let frame = ScreenControlFrame(format: .jpeg, bytes: Data([1]), layout: layout)
        let tap = ControlStep.tap(x: 0.5, y: 0.4375)
        let bar = ControlStep.tap(x: 0.5, y: 0.25)
        check(try frame.normalized(tap) == .tap(x: 0.5, y: 0.25))
        check(try frame.normalized(.longPress(x: 0.5, y: 0.5625, durationMilliseconds: 500)) ==
              .longPress(x: 0.5, y: 0.75, durationMilliseconds: 500))
        check(try frame.normalized(.swipe(fromX: 0.1, fromY: 0.4375, toX: 0.9, toY: 0.5625, durationMilliseconds: 300)) ==
              .swipe(fromX: 0.1, fromY: 0.25, toX: 0.9, toY: 0.75, durationMilliseconds: 300))
        check((try? frame.normalized(.drag(fromX: 0.5, fromY: 0.5, toX: 0.5, toY: 0.9, durationMilliseconds: 300))) == nil)
        let model = ScriptedModel([[.act(tap), .act(bar), .act(.home)], [.answer("done")]])
        let dispatched = Mutex<[ControlStep]>([])
        let hooks = ScreenControlCallLoop.Hooks(capture: { _ in frame }, look: { desk }, dispatch: { step in
            dispatched.withLock { $0.append(step) }
            return true
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: hooks).receive(.final("go"))
        check(dispatched.withLock { $0 } == [.tap(x: 0.5, y: 0.25)])
        let outside = await model.turns.last?.failure ?? ""
        check(outside.contains("was not sent") && !outside.contains("may have"))
    }

    static func nothingSent() async throws {
        let recorder = Recorder(), base = recorder.hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { _ in
            throw ScreenControlError.notSent("the image is missing")
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown, onFail: base.onFail)
        let expected = "home was not sent because the image is missing. Later commands were skipped."
        let model = ScriptedModel([[.act(.home), .act(.home)], [.fail("no image")]])
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: hooks).receive(.final("go"))
        let turns = await model.turns
        check(turns.count == 2 && turns[1].failure == expected && turns[1].completed.isEmpty)
        check(recorder.entries.suffix(2) == ["fail no image", "say no image"])

        for interruption in ["why not?", nil] {
            let live = Live()
            let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: hooks)
            let turn = Task { try await loop.receive(.final("go")) }
            try await eventually { live.requests.count == 1 }
            try live.complete("{\"commands\":[{\"type\":\"key\",\"name\":\"home\"}]}")
            live.end()
            try await eventually { live.requests.count == 2 }
            if let interruption {
                let next = Task { try await loop.receive(.final(interruption)) }
                try await eventually { live.requests.count == 3 }
                check(try live.message(2).contains(expected) && !live.message(2).contains("may have"))
                next.cancel()
                _ = try? await next.value
            } else {
                check(await loop.close().failure == expected)
            }
            _ = try? await turn.value
        }

        let live = Live()
        let unfocused = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { _ in
            throw ScreenControlError.textUnconfirmed(sent: false)
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: unfocused)
        let turn = Task { try await loop.receive(.final("go")) }
        try await eventually { live.requests.count == 1 }
        try live.complete("{\"commands\":[{\"type\":\"type\",\"text\":\"hi\",\"field\":\"focused\"}]}")
        live.end()
        try await eventually { live.requests.count == 2 }
        let dropped = await loop.close().failure ?? ""
        check(dropped.hasPrefix("type was not sent") && !dropped.contains("may have"))
        _ = try? await turn.value
    }

    static func recovery() async throws {
        let tap = ControlStep.tap(x: 0.5, y: 0.2)
        let wait = ControlStep.wait(milliseconds: 1)
        let app = ControlStep.openApp(name: "Maps", bundleID: nil)
        let failing = Recorder(failing: tap)
        let model = ScriptedModel([[.act(wait), .act(tap), .act(.home)], [.act(wait), .malformed("bad json"), .answer("skipped")],
                                   [.act(app), .act(.home), .answer("early")], [.goal("standalone")], [.answer("done")]])
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: failing.hooks).receive(.final("go"))
        check(failing.entries == ["frame", wait.screenControlSummary, tap.screenControlSummary, "frame", wait.screenControlSummary,
                                         "frame", app.screenControlSummary, "frame", "goal standalone", "frame", "say done"])
        let turns = await model.turns
        check(turns[1].failure!.contains(tap.screenControlSummary) && turns[1].failure!.contains("actionFailed"))
        check(turns[1].message.contains("Previous batch stopped: tap") && turns[1].completed == [wait])
        check(turns[1].frame.bytes != turns[0].frame.bytes)
        check(turns[2].failure == "bad json" && turns[2].completed == [wait, wait] && turns[3].failure == nil)

        let typed = ControlStep.typeText(text: "서울 날씨", field: "search")
        for (outcome, expected) in [
            (ControlDeliveryOutcome.failed, "type was sent, but the text did not show up on the screen. Check the field before typing again. Later commands, including return, were skipped."),
            (.notSent, "type was not sent because the field lost its focus. Tap the field and type again. Later commands were skipped.")
        ] {
            let lost = Recorder()
            let base = lost.hooks
            let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { step in
                guard try await base.dispatch(step), step == typed else { return true }
                let delivery = ControlStepDelivery(stepID: UUID(), outcome: outcome, reason: .textUnconfirmed)
                return try ControlExecutionResult.blocked(reason: .textUnconfirmed, report: .init(
                    executedSteps: 0, stoppedStepID: delivery.stepID, lastDelivery: delivery, effect: .unconfirmed, screenRevision: 0
                )).deliveredToScreen()
            }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
            let retyping = ScriptedModel([[.act(tap), .act(typed), .act(.key(.init(rawValue: "return")))], [.answer("done")]])
            try await ScreenControlCallLoop(model: retyping, instructions: "", hooks: hooks).receive(.final("go"))
            check(lost.entries == ["frame", tap.screenControlSummary, "type", "frame", "say done"])
            let told = await retyping.turns[1]
            check(told.failure == expected && told.completed == [tap] && !told.message.contains("서울"))
        }

        let fixed = Recorder(frozen: true)
        let varied = ScriptedModel([[.act(wait)], [.act(wait)], [.act(.home)], [.act(wait)],
                                    [.act(wait)], [.answer("done")]])
        try await ScreenControlCallLoop(model: varied, instructions: "", hooks: fixed.hooks).receive(.final("go"))
        check(fixed.entries.last == "say done")
        let names = ["Maps", " MAPS ", "maps"]
        let same = ScriptedModel(names.map { [.goal($0), .act(.openApp(name: $0, bundleID: nil)), .answer($0)] })
        try await ScreenControlCallLoop(model: same, instructions: "", hooks: fixed.hooks).receive(.final("지도 열어"))
        check(fixed.entries.last == "say 더 진행되지 않아요. 어떻게 할까요?")
        let progress = ScriptedModel(Array(repeating: [.act(wait)], count: 60) + [[.answer("done")]])
        let moving = Recorder()
        try await ScreenControlCallLoop(model: progress, instructions: "", hooks: moving.hooks).receive(.final("go"))
        check(moving.entries.last == "say done" && moving.entries.filter { $0 == "frame" }.count == 61)
        for (prompt, expected) in [("계속 눌러", "더 진행되지 않아요"), ("keep tapping", "I'm not making progress.")] {
            let recorder = Recorder(frozen: true)
            let model = ScriptedModel(Array(repeating: [.act(wait)], count: 3) + [[.answer("done")]])
            let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks)
            try await loop.receive(.final(prompt))
            check(recorder.entries.last!.hasPrefix("say " + expected) && recorder.entries.last!.hasSuffix("?"))
            try await loop.receive(.final("continue"))
            let used = await model.turns
            check(used.count == 4 && used.last?.dialogue.first?.request == prompt && used.last?.completed == [wait, wait])
        }
    }

    static func answerOrderingAndFail() async throws {
        let app = ControlStep.openApp(name: "Calculator", bundleID: nil)
        let tap = ControlStep.tap(x: 0.5, y: 0.5)

        let r1 = Recorder()
        let m1 = ScriptedModel([[.answer("계산기를 열게요"), .goal("계산하기"), .act(app)], [.answer("406입니다")]])
        try await ScreenControlCallLoop(model: m1, instructions: "", hooks: r1.hooks).receive(.final("14x29"))
        check(r1.entries == ["frame", "say 계산기를 열게요", "goal 계산하기", app.screenControlSummary, "frame", "say 406입니다"])

        let r2 = Recorder()
        let m2 = ScriptedModel([[.answer("완료했어요"), .goal("계산하기")]])
        try await ScreenControlCallLoop(model: m2, instructions: "", hooks: r2.hooks).receive(.final("done"))
        check(r2.entries == ["frame", "goal 계산하기", "say 완료했어요"])

        let r3 = Recorder()
        let m3 = ScriptedModel([[.answer("첫째"), .answer("둘째")]])
        try await ScreenControlCallLoop(model: m3, instructions: "", hooks: r3.hooks).receive(.final("two"))
        check(r3.entries == ["frame", "say 첫째"])

        let r4 = Recorder()
        let m4 = ScriptedModel([[.answer("눌러 볼게요"), .act(tap), .answer("다 눌렀어요")]])
        try await ScreenControlCallLoop(model: m4, instructions: "", hooks: r4.hooks).receive(.final("tap"))
        check(r4.entries == ["frame", "say 눌러 볼게요", tap.screenControlSummary, "say 다 눌렀어요"])

        let parsedFail = ScreenControlCommand.parse(#"{"commands":[{"type":"fail","text":"버튼이 화면에 없음"}]}"#)
        check(parsedFail == [.fail("버튼이 화면에 없음")])
        let r5 = Recorder()
        let m5 = ScriptedModel([[.goal("버튼 찾기"), .fail("버튼이 화면에 없음")]])
        try await ScreenControlCallLoop(model: m5, instructions: "", hooks: r5.hooks).receive(.final("없는 버튼 눌러"))
        check(r5.entries == ["frame", "goal 버튼 찾기", "fail 버튼이 화면에 없음", "say 버튼이 화면에 없음"])
        check(ScreenControlCommand.rules.contains("Start every new request with goal(text), and put at most one answer(text) or fail(text) last."))
    }

    static func context() async throws {
        let transient = Script([try completed(#"{"type":"ask","text":"which?"}"#),
                                .init(status: 429, data: Data()), .init(status: 503, data: Data()),
                                try completed(#"{"type":"answer","text":"done"}"#)])
        let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await transient.send($0) }
        let retry = ScreenControlCallLoop(model: client, instructions: "", hooks: Recorder().hooks)
        try await retry.receive(.final("find"))
        try await expect(.rateLimited(retryAfter: nil, planLimit: false)) { try await retry.receive(.final("first")) }
        try await expect(.http(503)) { try await retry.receive(.final("first")) }
        try await retry.receive(.final("first"))
        let requests = await transient.requests
        check(requests.count == 4 && String(decoding: requests[3].httpBody!, as: UTF8.self).contains("You asked: which?"))
        let recorder = Recorder()
        let type = ControlStep.typeText(text: "private words", field: "message")
        let model = ScriptedModel([[.act(type), .ask("보낼까요?"), .act(.home)], [.ask("정말요?")], [.answer("보냈어요")],
                                   [.ask("결제할까요?")], [.answer("새 일")]])
        let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks)
        try await loop.receive(.final("엄마에게 문자 써 줘"))
        check(recorder.entries == ["frame", "type", "say 보낼까요?"])
        try await loop.receive(.final("응"))
        try await loop.receive(.final("그래"))
        try await loop.receive(.final("다른 일"))
        try await loop.receive(.final("그만해"))
        check(recorder.entries.last == "stop")
        try await loop.receive(.final("새로"))
        let turns = await model.turns
        check(turns.count == 5)
        let first = ScreenControlExchange(request: "엄마에게 문자 써 줘", question: "보낼까요?")
        check(turns[1].prompt == "응" && turns[1].dialogue == [first] && turns[1].completed == [type])
        let message = turns[1].message
        for part in [first.request, "You asked: 보낼까요?", "User now: 응", "Actions already dispatched: type"] { check(message.contains(part)) }
        check(!message.contains("private words"))
        check(turns[2].dialogue == [first, .init(request: "응", question: "정말요?")] && turns[2].completed == [type])
        check(turns[3].dialogue.isEmpty && turns[3].completed.isEmpty && turns[4].dialogue.isEmpty)
    }

    private static let save = CallActionRequest(name: "remember", markerValue: "선호|커피는 아메리카노")!
    private static let quiet = CallActionRequest(name: "remember_auto", markerValue: "앱|지도 사용")!
    private static let lookup = CallActionRequest(name: "recall", markerValue: "좋아하는 음식")!

    static func actionCommands() {
        func one(_ json: String) -> ScreenControlCommand? { ScreenControlCommand.parse("{\"commands\":[\(json)]}").first }
        check(one(#"{"type":"remember","topic":"선호","content":"커피는 아메리카노"}"#) == .action(save))
        check(one(#"{"type":"recall","query":" 좋아하는 음식 "}"#) == .action(lookup))
        if case .action(let request) = one(#"{"type":"remember","content":"내용만"}"#) {
            check(request["topic"].isEmpty && request["content"] == "내용만")
        } else { check(false) }
        check(one(#"{"type":"agents"}"#) == .action(CallActionRequest(name: "agents", markerValue: "")!))
        check(one(#"{"type":"decisions"}"#) == .action(CallActionRequest(name: "decisions", markerValue: "")!))
        check(one(#"{"type":"choose_option","decision":"d-1","options":"1,3"}"#) == .action(CallActionRequest(name: "choose_option", markerValue: "d-1|1,3")!))
        for bad in [#"{"type":"send_message","to":"alpha"}"#, #"{"type":"stop_agent"}"#,
                    #"{"type":"remember","topic":"주제"}"#, #"{"type":"recall","query":" "}"#,
                    #"{"type":"answer","text":"기억했어요 [[mobiledesk:remember:a|b]]"}"#,
                    #"{"type":"ask","text":"[[mobiledesk:recall:a"}"#, #"{"type":"goal","text":"[[mobiledesk:goal:a]]"}"#,
                    #"{"type":"type","text":"[[mobiledesk:remember:a|b]]","field":"message"}"#] {
            if case .malformed = one(bad) { check(true) } else { check(false) }
        }
    }

    static func actions() async throws {
        for (command, entry, result) in [
            (save, "remember 선호|커피는 아메리카노", CallActionResult(succeeded: true, lines: ["기억했습니다 · 선호"])),
            (save, "remember 선호|커피는 아메리카노", CallActionResult(succeeded: false, lines: ["기억을 저장하지 못했습니다."])),
            (lookup, "recall 좋아하는 음식", CallActionResult(succeeded: true, lines: ["- [음식] 김치찌개"])),
            (CallActionRequest(name: "agents", markerValue: "")!, "agents ", CallActionResult(succeeded: true, lines: [#"id alpha"#])),
            (CallActionRequest(name: "decisions", markerValue: "")!, "decisions ", CallActionResult(succeeded: true, lines: ["d-1 배포"])),
            (CallActionRequest(name: "choose_option", markerValue: "d-1|2")!, "choose_option d-1|2", CallActionResult(succeeded: true, lines: ["선택을 반영했습니다."])),
            (CallActionRequest(name: "send_opinion", markerValue: "d-1|싸게")!, "send_opinion d-1|싸게", CallActionResult(succeeded: true, lines: ["의견을 전달했습니다."])),
            (CallActionRequest(name: "send_message", markerValue: "alpha|안녕")!, "send_message alpha|안녕", CallActionResult(succeeded: false, lines: ["알파에게 보내지 못했습니다."])),
            (CallActionRequest(name: "last_answer", markerValue: "alpha")!, "last_answer alpha", CallActionResult(succeeded: true, lines: ["끝났습니다."])),
            (CallActionRequest(name: "stop_agent", markerValue: "alpha")!, "stop_agent alpha", CallActionResult(succeeded: true, lines: ["답변을 중지했습니다."]))
        ] {
            let recorder = Recorder(result: result)
            let model = ScriptedModel([[.answer("기억했어요"), .action(command), .act(.home)], [.answer("결과대로 답")]])
            try await ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks).receive(.final("부탁"))
            check(recorder.entries == ["frame", entry, "frame", "say 결과대로 답"])
            let message = await model.turns[1].message
            check(message.contains("\"state\":\"\(result.succeeded ? "succeeded" : "failed")\"") && message.contains(result.text))
        }

        let failing = Recorder()
        let given = ScriptedModel([[.fail("못 했어요"), .action(save)], [.answer("저장했어요")]])
        try await ScreenControlCallLoop(model: given, instructions: "", hooks: failing.hooks).receive(.final("go"))
        check(failing.entries == ["frame", "remember 선호|커피는 아메리카노", "frame", "say 저장했어요"])

        for batch in [[.action(quiet), .act(.home), .answer("끝")], [.act(.home), .answer("끝"), .action(quiet)]] as [[ScreenControlCommand]] {
            let recorder = Recorder()
            let model = ScriptedModel([batch])
            try await ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks).receive(.final("go"))
            check(await model.turns.count == 1 && recorder.entries.last == "say 끝")
            check(recorder.entries.filter { $0 == "remember_auto 앱|지도 사용" }.count == 1)
        }

        let asked = ScriptedModel([[.action(lookup)], [.ask("어느 쪽?")], [.answer("네")]])
        let askLoop = ScreenControlCallLoop(model: asked, instructions: "", hooks: Recorder().hooks)
        try await askLoop.receive(.final("저녁 골라 줘"))
        try await askLoop.receive(.final("첫째"))
        check(await asked.turns[2].message.contains("좋아하는 음식"))

        let live = Live(), streamed = Recorder()
        let streamLoop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: streamed.hooks)
        let turn = Task { try await streamLoop.receive(.final("기억해 줘")) }
        try await eventually { live.requests.count == 1 }
        try live.delta(#"{"commands":[{"type":"answer","text":"기억했어요"}"#)
        try await Task.sleep(for: .milliseconds(20))
        try live.delta(#",{"type":"remember","topic":"선호","content":"커피"}"#)
        try await eventually { live.requests.count == 2 }
        check(!streamed.entries.contains("say 기억했어요"))
        try live.complete(#"{"commands":[{"type":"answer","text":"저장했어요"}]}"#)
        try await turn.value
        check(streamed.entries.filter { $0.hasPrefix("say") } == ["say 저장했어요"])
    }

    static func wordsDuringAnAction() async throws {
        func begin(_ batches: [[ScreenControlCommand]], _ recorder: Recorder) async
            -> (ScreenControlCallLoop, ScriptedModel, Task<Void, any Error>, AsyncStream<Void>.Continuation) {
            let entered = AsyncStream<Void>.makeStream(), gate = AsyncStream<Void>.makeStream()
            let base = recorder.hooks
            let hooks = ScreenControlCallLoop.Hooks(
                capture: base.capture, look: base.look, dispatch: base.dispatch, speak: base.speak, goal: base.goal,
                act: { request in
                    entered.continuation.yield()
                    for await _ in gate.stream { break }
                    check(!Task.isCancelled)
                    return await base.act(request)
                }, hardStop: base.hardStop, teardown: base.teardown)
            let model = ScriptedModel(batches)
            let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: hooks)
            let task = Task { try await loop.receive(.final("기억해 줘")) }
            for await _ in entered.stream { break }
            return (loop, model, task, gate.continuation)
        }

        let replaced = Recorder(result: .init(succeeded: true, lines: ["기억했습니다 · 선호"]))
        let (loop, model, first, gate) = await begin([[.action(save)], [.ask("무슨 날씨?")], [.answer("맑아요")]], replaced)
        try await loop.receive(.final("날씨도 알려 줘"))
        check(await model.turns[1].message.contains("\"state\":\"running\""))
        gate.finish()
        do { try await first.value; fatalError("not cancelled") } catch is CancellationError {}
        try await loop.receive(.final("서울"))
        let message = await model.turns[2].message
        check(message.contains("\"state\":\"succeeded\"") && !message.contains("\"running\""))
        check(replaced.entries.filter { $0.hasPrefix("remember") }.count == 1)
        check(replaced.entries.filter { $0.hasPrefix("say") } == ["say 무슨 날씨?", "say 맑아요"])

        let stopped = Recorder()
        let (stopLoop, stopModel, work, release) = await begin([[.action(save)], [.answer("새 일")]], stopped)
        try await stopLoop.receive(.final("그만해"))
        release.finish()
        do { try await work.value; fatalError("not cancelled") } catch is CancellationError {}
        check(stopped.entries.filter { $0.hasPrefix("say") }.isEmpty && stopped.entries.contains { $0.hasPrefix("remember") })
        try await stopLoop.receive(.final("새로"))
        check(await stopModel.turns[1].message == "새로")

        let dropped = Recorder()
        let (closing, _, call, open) = await begin([[.action(lookup)]], dropped)
        let context = await closing.close()
        open.finish()
        do { try await call.value; fatalError("not cancelled") } catch is CancellationError {}
        let resumed = ScriptedModel([[.answer("이어서")]])
        try await ScreenControlCallLoop(model: resumed, instructions: "", context: context, hooks: Recorder().hooks).receive(.final("계속"))
        check(await resumed.turns[0].message.contains("\"state\":\"succeeded\""))
    }

    static func speakingDuringWork() async throws {
        for text in ["그래", "응, 알겠어.", "네네", "오케이!", "계속 해 줘", "OK", "got it"] { check(CallAcknowledgement.matches(text)) }
        for text in ["", "아니", "그래 그거 말고", "좋아 보내", "파란 걸로", "멈춰", "no"] { check(!CallAcknowledgement.matches(text)) }

        let model = PausingModel(), recorder = Recorder()
        let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks)
        check(!(await loop.isAcknowledgementDuringWork("응")))
        var paused = model.paused.stream.makeAsyncIterator()
        let first = Task { try await loop.receive(.final("send yesterday's photo")) }
        await paused.next()
        check(await loop.isAcknowledgementDuringWork("응"))
        check(!(await loop.isAcknowledgementDuringWork("no, the blue one")))
        let second = Task { try await loop.receive(.final("no, the blue one")) }
        await paused.next()
        try await loop.receive(.final("and send it to Dad"))
        for task in [first, second] {
            do { try await task.value; fatalError("not cancelled") } catch is CancellationError {}
        }
        check(!(await loop.isAcknowledgementDuringWork("응")))
        try await loop.receive(.final("something else"))
        let turns = await model.turns
        check(turns.count == 5)
        let original = ScreenControlExchange(request: "send yesterday's photo", question: nil)
        let change = ScreenControlExchange(request: "no, the blue one", question: nil)
        check(turns[2].dialogue == [original] && turns[2].completed == [.home])
        check(turns[3].dialogue == [original, change] && turns[3].completed == [.home])
        for part in [original.request, change.request, "User now: and send it to Dad", "Actions already dispatched: home"] {
            check(turns[3].message.contains(part))
        }
        check(turns[4].dialogue.isEmpty && turns[4].completed.isEmpty && turns[4].message == "something else")

        let stopped = PausingModel(), stopRecorder = Recorder()
        let stopLoop = ScreenControlCallLoop(model: stopped, instructions: "", hooks: stopRecorder.hooks)
        var stopPaused = stopped.paused.stream.makeAsyncIterator()
        let work = Task { try await stopLoop.receive(.final("send yesterday's photo")) }
        await stopPaused.next()
        try await stopLoop.receive(.final("그만해"))
        do { try await work.value; fatalError("not cancelled") } catch is CancellationError {}
        try await stopLoop.receive(.final("something else"))
        check(await stopped.turns.last!.dialogue.isEmpty)

        let partial = Recorder(), base = partial.hooks
        let entered = AsyncStream<Void>.makeStream()
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { _ in
            entered.continuation.yield()
            try await Task.sleep(for: .seconds(30))
            return true
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
        let partialModel = ScriptedModel([[.act(.home)], [.answer("done")]])
        let partialLoop = ScreenControlCallLoop(model: partialModel, instructions: "", hooks: hooks)
        let acting = Task { try await partialLoop.receive(.final("go")) }
        for await _ in entered.stream { break }
        try await partialLoop.receive(.final("no, back"))
        do { try await acting.value; fatalError("not cancelled") } catch is CancellationError {}
        let last = await partialModel.turns.last!
        check(last.completed.isEmpty && last.failure == "home may have partly run." && last.dialogue.count == 1)

        let asking = Recorder()
        let askLoop = ScreenControlCallLoop(model: ScriptedModel([[.ask("보낼까요?")]]), instructions: "", hooks: asking.hooks)
        try await askLoop.receive(.final("사진 보내"))
        check(!(await askLoop.isAcknowledgementDuringWork("응")))
    }

    static func interruption() async throws {
        for phrase in ["멈춰", "멈춰 줘", "그만해", "stop please"] {
            for event in [DictationEvent.partial(phrase), .final(phrase)] {
                let recorder = Recorder()
                let started = AsyncStream<Void>.makeStream()
                let release = AsyncStream<Void>.makeStream()
                let loop = ScreenControlCallLoop(model: SlowModel(started.continuation, release.stream), instructions: "", hooks: recorder.hooks)
                let turn = Task { try await loop.receive(.final("start")) }
                for await _ in started.stream { break }
                try await expect(.dictationFailed) { try await loop.receive(.failure) }
                check(recorder.entries == ["frame"])
                try await loop.receive(event)
                release.continuation.finish()
                do { try await turn.value; fatalError("not cancelled") } catch is CancellationError {}
                check(recorder.entries == ["frame", "stop"])
            }
        }
        let recorder = Recorder()
        let gate = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        let base = recorder.hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { step in
            entered.continuation.yield()
            for await _ in gate.stream { break }
            check(!Task.isCancelled)
            return try await base.dispatch(step)
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
        let loop = ScreenControlCallLoop(model: ScriptedModel([[.act(.home)], [.answer("done")]]), instructions: "", hooks: hooks)
        let turn = Task { try await loop.receive(.final("start")) }
        for await _ in entered.stream { break }
        try await expect(.dictationFailed) { try await loop.receive(.failure) }
        gate.continuation.finish()
        try await turn.value
        check(recorder.entries == ["frame", "home", "frame", "say done"])
    }

    @MainActor
    static func loopback() async throws {
        var attempt: ScreenControlAuth?
        let url: URL
        do {
            url = try await CallLogin.receive { port, result in
                let auth = ScreenControlAuth(host: UUID(), port: port)
                attempt = auth
                Task {
                    do {
                        let callback = URL(string: auth.redirect + "?code=mock&client_id=issued&state=" + auth.state)!
                        let (_, response) = try await URLSession.shared.data(from: callback)
                        check((response as? HTTPURLResponse)?.statusCode == 200)
                    } catch { result.finish(throwing: error) }
                }
                return auth.validate
            }
        } catch Network.NWError.posix(.EPERM) {
            print("Loopback socket denied, using in-memory HTTP callback")
            let auth = ScreenControlAuth(host: UUID(), port: 1455)
            attempt = auth
            let line = "GET /auth/callback?code=mock&client_id=issued&state=\(auth.state) HTTP/1.1"
            url = try CallLogin.callback(line[...], base: URL(string: auth.redirect)!, validate: auth.validate)
        }
        let exchange = try attempt!.exchange(callback: url)
        let server = Script([.init(status: 200, data: Data(#"{"access_token":"mock","refresh_token":"mock","expires_in":600,"scope":"chatgpt.tokens.use.direct","id_token":"fixture"}"#.utf8))])
        let reply = try await server.send(exchange.request)
        let tokens = try exchange.accept(reply.data) { _, _ in ("mock", attempt!.nonce) }
        check(tokens.clientID == "issued" && tokens.subject == "mock")
    }

    static let home = #"{"type":"key","name":"home"}"#
    static let escape = #"{"type":"key","name":"escape"}"#

    static func arrival() async throws {
        let parts = [
            #"{"type":"goal","text":"a } b ]} \" \\ 🙂"}"#, #"{"type":"type","text":"{\"commands\":[{}]}","field":"}"}"#,
            home, #" { "type" : "wait", "milliseconds" : 5 } "#, #"{"type":"answer","text":"끝}]} 👩‍👩‍👧"}"#
        ]
        let text = "{\"commands\":[" + parts.joined(separator: ",") + "]}"
        let expected = ScreenControlCommand.parse(text)
        check(expected.count == parts.count)
        let scalars = Array(text.unicodeScalars)
        var ends: [Int] = []
        var end = "{\"commands\":[".unicodeScalars.count
        for part in parts {
            let trailing = part.reversed().prefix { $0 == " " }.count
            ends.append(end + part.unicodeScalars.count - trailing)
            end += part.unicodeScalars.count + 1
        }
        func chunks(_ size: Int) -> [String] {
            stride(from: 0, to: scalars.count, by: size).map { start in
                var chunk = String.UnicodeScalarView()
                chunk.append(contentsOf: scalars[start..<min(start + size, scalars.count)])
                return String(chunk)
            }
        }
        for size in 1...scalars.count {
            var arrivals = ScreenControlCommand.Arrivals()
            var received: [ScreenControlCommand] = []
            var position = 0
            for chunk in chunks(size) {
                received += arrivals.append(chunk)
                position += chunk.unicodeScalars.count
                check(received == Array(expected.prefix(ends.filter { $0 <= position }.count)))
            }
            check(arrivals.finish(text).isEmpty)
        }
        for size in [1, 7, scalars.count] {
            let live = Live()
            let stream = try await live.client().turn(.init(instructions: "", prompt: "", frame: .init(
                format: .png, bytes: Data([1]), layout: fullScreen)))
            for chunk in chunks(size) { try live.delta(chunk) }
            try live.complete(text)
            var events: [ScreenControlEvent] = []
            for try await event in stream { events.append(event) }
            check(events.dropLast() == expected.map { .command($0) }[...])
            guard case .completed = events.last else { fatalError("missing completion") }
        }

        var broken = ScreenControlCommand.Arrivals()
        check(broken.append("{\"commands\":[" + home + #",{"type":"tap","x":"#) == [.act(.home)])
        let rest = broken.finish("{\"commands\":[" + home + #",{"type":"tap","x":"#)
        guard case .malformed(let reason) = rest.first else { fatalError("missing malformed") }
        check(rest.count == 1 && reason.contains("after the first 1") && !reason.contains("Nothing was executed"))

        let live = Live(), recorder = Recorder()
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: recorder.hooks)
        let turn = Task { try await loop.receive(.final("go")) }
        try await eventually { live.requests.count == 1 }
        try live.delta("{\"commands\":[" + home + "," + escape.dropLast())
        try await eventually { recorder.entries.contains("home") }
        try live.delta("}")
        try await eventually { recorder.entries.contains(ControlStep.key(.escape).screenControlSummary) }
        try live.delta("," + #"{"type":"wait","milliseconds":5"#)
        live.end()
        try await expect(.invalidResponse) { try await turn.value }
        check(recorder.entries == ["frame", "home", ControlStep.key(.escape).screenControlSummary])

        let opening = Live(), opened = Recorder()
        let openLoop = ScreenControlCallLoop(model: opening.client(), instructions: "", hooks: opened.hooks)
        let open = Task { try await openLoop.receive(.final("go")) }
        try await eventually { opening.requests.count == 1 }
        try opening.delta(#"{"commands":[{"type":"open_app","app_name":"Maps"},"# + home)
        try await eventually { opening.requests.count == 2 && opening.dropped == 1 }
        try opening.complete(#"{"commands":[{"type":"answer","text":"done"}]}"#)
        try await open.value
        check(!opened.entries.contains("home") && opened.entries.last == "say done")
    }

    static func cutResponses() async throws {
        let failed = #"data: {"type":"response.failed","response":{"status":"failed","error":{"code":"server_error"}}}"#
        let limited = #"data: {"type":"error","code":"subscription_sharing_usage_limit_exceeded"}"#
        let cuts: [(@Sendable (Live) -> Void, ScreenControlError?)] = [
            ({ $0.end() }, .invalidResponse), ({ $0.end(URLError(.networkConnectionLost)) }, nil),
            ({ $0.raw(failed + "\n\n") }, .invalidResponse),
            ({ $0.raw(limited + "\n\n") }, .rateLimited(retryAfter: 7, planLimit: true)),
        ]
        for (cut, expected) in cuts {
            for reconnects in [false, true] {
                let live = Live(), recorder = Recorder(), model = live.client()
                var loop = ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks)
                let turn = Task { [loop] in try await loop.receive(.final("send the photo")) }
                try await eventually { live.requests.count == 1 }
                try live.delta("{\"commands\":[" + home + "," + escape.dropLast())
                try await eventually { recorder.entries.contains("home") }
                cut(live)
                do { try await turn.value; fatalError("missing failure") }
                catch let error as ScreenControlError { check(error == expected) }
                catch is URLError { check(expected == nil) }
                check(live.requests.count == 1)
                if reconnects {
                    let context = await loop.close()
                    loop = ScreenControlCallLoop(model: model, instructions: "", context: context, hooks: recorder.hooks)
                }
                let next = Task { [loop] in try await loop.receive(.final("continue")) }
                try await eventually { live.requests.count == 2 }
                let message = try live.message(1)
                for part in ["User: send the photo", "User now: continue", "Actions already dispatched: home"] { check(message.contains(part)) }
                check(!message.contains("escape"))
                try live.complete(#"{"commands":[{"type":"answer","text":"done"}]}"#)
                try await next.value
                check(recorder.entries.filter { $0 == "home" }.count == 1 && recorder.entries.last == "say done")
            }
        }

        let entered = AsyncStream<Void>.makeStream()
        let live = Live(), base = Recorder().hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { _ in
            entered.continuation.yield()
            try await Task.sleep(for: .seconds(30))
            return true
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: hooks)
        let turn = Task { try await loop.receive(.final("go")) }
        try await eventually { live.requests.count == 1 }
        try live.delta("{\"commands\":[" + home)
        for await _ in entered.stream { break }
        let context = await loop.close()
        do { try await turn.value; fatalError("not cancelled") } catch is CancellationError {}
        check(context.failure == "home may have partly run." && context.dialogue == [.init(request: "go", question: nil)])
    }

    static func stoppingDuringResponse() async throws {
        let interruptions: [DictationEvent] = [.partial("그만해"), .final("멈춰"), .final("no, the blue one")]
        for event in interruptions {
            for answer in [false, true] {
                let live = Live(), recorder = Recorder()
                let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: recorder.hooks)
                let turn = Task { try await loop.receive(.final("go")) }
                try await eventually { live.requests.count == 1 }
                try live.delta("{\"commands\":[" + home + (answer ? #",{"type":"answer","text":"late"}"# : ""))
                try await eventually { recorder.entries.contains("home") }
                let interruption = Task { try await loop.receive(event) }
                try await eventually { recorder.entries.contains("stop") }
                do { try await turn.value; fatalError("not cancelled") } catch is CancellationError {}
                try await eventually { live.dropped == 1 }
                let replaces = event == .final("no, the blue one")
                if replaces {
                    try await eventually { live.requests.count == 2 }
                    check(try live.message(1).contains("Actions already dispatched: home"))
                    try live.complete(#"{"commands":[{"type":"answer","text":"done"}]}"#)
                }
                try await interruption.value
                check(live.requests.count == (replaces ? 2 : 1))
                check(recorder.entries == ["frame", "home", "stop"] + (replaces ? ["frame", "say done"] : []))
            }
        }

        let gate = AsyncStream<Void>.makeStream(), entered = AsyncStream<Void>.makeStream()
        let live = Live(), recorder = Recorder(), base = recorder.hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { step in
            let result = try await base.dispatch(step)
            entered.continuation.yield()
            let wait = Task { for await _ in gate.stream { break } }
            await wait.value
            return result
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown)
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: hooks)
        let turn = Task { try await loop.receive(.final("go")) }
        try await eventually { live.requests.count == 1 }
        try live.complete("{\"commands\":[" + home + "," + escape + "]}")
        for await _ in entered.stream { break }
        try await loop.receive(.final("stop"))
        gate.continuation.finish()
        do { try await turn.value; fatalError("not cancelled") } catch is CancellationError {}
        check(recorder.entries == ["frame", "home", "stop"])
    }

    static func repeatedWhileArriving() async throws {
        let wait = ControlStep.wait(milliseconds: 1)
        func run(_ third: [ScreenControlCommand], before: [ScreenControlCommand], failing: ControlStep? = nil) async throws -> [String] {
            let recorder = Recorder(failing: failing, frozen: true)
            let model = ScriptedModel([before, before, third, [.answer("done")]])
            try await ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks).receive(.final("go"))
            return recorder.entries
        }
        let waiting = wait.screenControlSummary, notice = "say I'm not making progress. How should I proceed?"
        let pair: [ScreenControlCommand] = [.act(.home), .act(wait)]
        let twice = ["frame", "home", waiting, "frame", "home", waiting, "frame"]
        check(try await run([.goal("new words")] + pair, before: pair) == twice + [notice])
        check(try await run([.answer("trying"), .goal("g")] + pair, before: pair) == twice + [notice])
        check(try await run([.goal("g"), .act(.home), .act(.home)], before: pair)
            == twice + ["goal g", "home", "home", "frame", "say done"])
        check(try await run([.act(.home)], before: pair) == twice + ["home", "frame", "say done"])
        check(try await run(pair + [.act(.home)], before: pair) == twice + ["home", waiting, "home", "frame", "say done"])
        check(try await run([.act(.home), .answer("finished")], before: pair) == twice + ["home", "say finished"])
        check(try await run(pair, before: pair, failing: .home) == ["frame", "home", "frame", "home", "frame", notice])
        check(try await run([.act(.home), .answer("b")], before: [.act(.home), .answer("a")], failing: .home)
            == ["frame", "home", "frame", "home", "frame", "home", "frame", "say done"])

        let live = Live(), recorder = Recorder(frozen: true)
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: recorder.hooks)
        let turn = Task { try await loop.receive(.final("go")) }
        for count in 1...2 {
            try await eventually { live.requests.count == count }
            try live.complete("{\"commands\":[" + home + "," + escape + "]}")
        }
        try await eventually { live.requests.count == 3 }
        try live.delta("{\"commands\":[" + home)
        try await Task.sleep(for: .milliseconds(50))
        check(recorder.entries.filter { $0 == "home" }.count == 2)
        try live.delta("," + home)
        try await eventually { recorder.entries.filter { $0 == "home" }.count == 4 }
        try live.complete("{\"commands\":[" + home + "," + home + #",{"type":"answer","text":"done"}]}"#)
        try await turn.value
        check(recorder.entries.last == "say done" && recorder.entries.filter { $0 == "home" }.count == 4)
    }

    static func heldAnswers() async throws {
        for type in ["answer", "fail"] {
            let live = Live(), recorder = Recorder()
            let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: recorder.hooks)
            let turn = Task { try await loop.receive(.final("go")) }
            try await eventually { live.requests.count == 1 }
            let text = "{\"commands\":[" + home + ",{\"type\":\"\(type)\",\"text\":\"done\"}"
            try live.delta(text)
            try await eventually { recorder.entries.contains("home") }
            try await Task.sleep(for: .milliseconds(20))
            check(recorder.entries == ["frame", "home"])
            try live.complete(text + #",{"type":"goal","text":"last"}]}"#)
            try await turn.value
            check(recorder.entries == ["frame", "home", "goal last"] + (type == "fail" ? ["fail done"] : []) + ["say done"])
        }
        let recorder = Recorder()
        let model = ScriptedModel([[.act(.home), .answer("done"), .malformed("bad")]])
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks).receive(.final("go"))
        check(recorder.entries == ["frame", "home", "say done"])
    }

    static func appChangeDuringResponse() async throws {
        let first = #"{"type":"tap","x":0.1,"y":0.1}"#, second = #"{"type":"tap","x":0.9,"y":0.9}"#
        func play(
            line: UInt = #line, _ front: @escaping @Sendable (Int) -> ScreenLook
        ) async throws -> (recorder: Recorder, messages: [String], actions: [LastAction?]) {
            let live = Live(), recorder = Recorder(), base = recorder.hooks
            let actions = Mutex<[LastAction?]>([])
            let hooks = ScreenControlCallLoop.Hooks(capture: { action in
                actions.withLock { $0.append(action) }
                return try await base.capture(action)
            }, look: { front(recorder.entries.count) }, dispatch: base.dispatch, speak: base.speak, goal: base.goal, act: base.act,
               hardStop: base.hardStop, teardown: base.teardown, onAsk: { recorder.add("ask " + $0) }, onFail: base.onFail)
            let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: hooks)
            let turn = Task { try await loop.receive(.final("go")) }
            try await eventually(line: line) { live.requests.count == 1 }
            try live.delta("{\"commands\":[" + first)
            try await eventually(line: line) { recorder.entries.count == 2 }
            try live.delta("," + second)
            try await eventually(line: line) { recorder.entries.count == 3 }
            if live.requests.count == 1 { try live.complete("{\"commands\":[" + first + "," + second + "]}") }
            try await eventually(line: line) { live.requests.count == 2 }
            try live.complete(#"{"commands":[{"type":"answer","text":"done"}]}"#)
            try await turn.value
            return (recorder, try [live.message(0), live.message(1)], actions.withLock { $0 })
        }
        let sent = ["tap(x: 0.1, y: 0.1)", "tap(x: 0.9, y: 0.9)"]
        let changed = try await play { $0 < 2 ? desk : calculator }
        check(changed.recorder.entries == ["frame", sent[0], "frame", "say done"])
        check(changed.messages[1].contains(sent[1] + " was not sent because another app came to the front."))
        check(changed.messages[1].contains("Actions already dispatched: " + sent[0] + "\n"))
        check(changed.actions[0] == nil && changed.actions[1]?.opensApp == true && changed.actions[1]?.before == desk)
        let same = try await play { _ in desk }
        check(same.recorder.entries == ["frame"] + sent + ["frame", "say done"])
        check(!same.messages[1].contains("Previous batch stopped") && same.actions[1]?.opensApp == false)
        let unknown = ScreenLook(front: .init(pid: nil, isMobileDesk: true), picture: nil)
        check(try await play { _ in unknown }.recorder.entries == same.recorder.entries)
        let left = ScreenLook(front: .init(pid: nil, isMobileDesk: false), picture: nil)
        check(try await play { $0 < 2 ? unknown : left }.recorder.entries == changed.recorder.entries)
    }

    static func lastActions() async throws {
        let seen = Mutex<[LastAction?]>([])
        let wait = ControlStep.wait(milliseconds: 1)
        let model = ScriptedModel([[.act(.key(.escape)), .act(wait)], [.act(wait)], [.act(.home)], [.answer("done")]])
        let base = Recorder().hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: { action in
            seen.withLock { $0.append(action) }
            return try await base.capture(action)
        }, look: base.look, dispatch: base.dispatch, speak: base.speak, goal: base.goal, act: base.act,
           hardStop: base.hardStop, teardown: base.teardown)
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: hooks).receive(.final("go"))
        let actions = seen.withLock { $0 }
        check(actions.count == 4 && actions[0] == nil)
        check(actions[1]?.before == desk && actions[1]?.opensApp == false)
        check(actions[2] != nil && actions[2]?.before == nil && actions[2]?.opensApp == false)
        check(actions[3]?.before == desk && actions[3]?.opensApp == true)
        let steps: [ControlStep] = [.openApp(name: "Maps", bundleID: nil), .openSetting(.wifi), .home,
                                    .openURL(url: "https://example.com", receiverName: "Safari", receiverBundleID: nil)]
        check(steps.allSatisfy(\.opensApp) && !ControlStep.tap(x: 0, y: 0).opensApp)
        for settled in [true, false] {
            let frame = ScreenControlFrame(format: .jpeg, bytes: Data([1]), layout: fullScreen, look: desk, settled: settled)
            let message = ScreenControlTurn(instructions: "", prompt: "go", frame: frame).message
            check(message.contains("The screen was still moving when this was captured.") == !settled)
        }
    }

    static func changedScreenIsProgress() async throws {
        func run(_ screens: [UInt8]) async throws -> [String] {
            let recorder = Recorder(), base = recorder.hooks
            let hooks = ScreenControlCallLoop.Hooks(capture: { _ in
                recorder.add("frame")
                let shown = recorder.entries.filter { $0 == "frame" }.count
                return .init(format: .png, bytes: Data([screens[shown - 1]]), layout: fullScreen)
            }, look: base.look, dispatch: base.dispatch, speak: base.speak, goal: base.goal, act: base.act,
               hardStop: base.hardStop, teardown: base.teardown)
            let model = ScriptedModel(Array(repeating: [.act(.key(.right))], count: screens.count - 1) + [[.answer("done")]])
            try await ScreenControlCallLoop(model: model, instructions: "", hooks: hooks).receive(.final("go"))
            return recorder.entries
        }
        for screens: [UInt8] in [[0, 0, 1, 2], [0, 1, 1, 2]] {
            let entries = try await run(screens)
            check(entries.last == "say done" && entries.filter { $0 == "frame" }.count == 4)
        }
    }

    static func cancelledRequest() async throws {
        let model = PausingModel(), recorder = Recorder()
        let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: recorder.hooks)
        var paused = model.paused.stream.makeAsyncIterator()
        let ended = Mutex(false)
        let turn = Task {
            defer { ended.withLock { $0 = true } }
            try await loop.receive(.final("send yesterday's photo"))
        }
        await paused.next()
        turn.cancel()
        try await eventually { ended.withLock { $0 } }
        check(recorder.entries.filter { $0 == "frame" }.count == 2 && !recorder.entries.contains { $0.hasPrefix("say") })
    }

    static func stepLog() async throws {
        check(ScreenControlStepLog(step: 1, captureMs: 120, settled: true, knowsFrontApp: true, firstMs: 900, fullMs: 2100, dispatchMs: 1500, summary: "goal,tap,tap").line
            == "T1 cap=120ms still front=pid first=900ms full=2100ms disp=1500ms goal,tap,tap")
        check(ScreenControlStepLog(step: 2, captureMs: 1, settled: false, knowsFrontApp: false, firstMs: nil, fullMs: nil, dispatchMs: 0, summary: "ask").line
            == "T2 cap=1ms moving front=app first=- full=- disp=0ms ask")
        let logs = Mutex<[ScreenControlStepLog]>([])
        let live = Live(), recorder = Recorder(), base = recorder.hooks
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, look: base.look, dispatch: { step in
            if step == .key(.escape) { try await Task.sleep(for: .milliseconds(400)) }
            return try await base.dispatch(step)
        }, speak: base.speak, goal: base.goal, act: base.act, hardStop: base.hardStop, teardown: base.teardown,
           onTurn: { log in logs.withLock { $0.append(log) } })
        let loop = ScreenControlCallLoop(model: live.client(), instructions: "", hooks: hooks)
        let turn = Task { try await loop.receive(.final("go")) }
        try await eventually { live.requests.count == 1 }
        try live.delta("{\"commands\":[" + home)
        try await eventually { recorder.entries.contains("home") }
        try await Task.sleep(for: .milliseconds(60))
        try live.complete("{\"commands\":[" + home + "," + escape + "]}")
        try await eventually { live.requests.count == 2 }
        let slow = logs.withLock { $0[0] }
        check(slow.firstMs! + 50 <= slow.fullMs! && slow.dispatchMs >= 400 && slow.summary.hasPrefix("home,"))
        check(slow.fullMs! < slow.firstMs! + slow.dispatchMs)
        try live.delta(#"{"commands":[{"type":"open_app","app_name":"Maps"}"#)
        try await eventually { live.requests.count == 3 }
        try live.delta(#"{"commands":[{"type":"goal","text":"g"}"#)
        try await eventually { recorder.entries.contains("goal g") }
        live.end()
        try await expect(.invalidResponse) { try await turn.value }
        let rest = logs.withLock { $0.dropFirst() }
        check(rest.count == 2 && rest.first!.firstMs != nil && rest.first!.fullMs == nil)
        check(rest.last!.firstMs == nil && rest.last!.fullMs == nil && rest.last!.summary == "goal")
    }

    static func transport() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let (ports, bound) = AsyncThrowingStream<UInt16, any Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: bound.yield(listener.port!.rawValue)
            case .waiting(let error), .failed(let error): bound.finish(throwing: error)
            default: break
            }
        }
        let (connections, accepted) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in accepted.yield(connection) }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        var port: UInt16 = 0
        do { for try await value in ports { port = value; break } }
        catch NWError.posix(.EPERM) { return print("Loopback socket denied, skipping the streaming transport check") }
        var request = URLRequest(url: URL(string: "http:" + "/" + "/127.0.0.1:\(port)/")!)
        func reply(_ text: String, to connection: NWConnection, closes: Bool = true) {
            connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in if closes { connection.cancel() } })
        }
        var clients = connections.makeAsyncIterator()

        let plainRequest = request
        async let plain = ScreenControlCredentials.send(plainRequest)
        reply("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndata", to: await clients.next()!)
        let collected = try await plain
        check(collected.status == 200 && collected.data == Data("data".utf8) && collected.body == nil)

        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let streamRequest = request
        async let limited = ScreenControlCredentials.send(streamRequest)
        reply("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 9\r\nContent-Length: 4\r\n\r\nbusy", to: await clients.next()!)
        let rejected = try await limited
        check(rejected.status == 429 && rejected.retryAfter == 9 && rejected.data == Data("busy".utf8) && rejected.body == nil)

        async let opened = ScreenControlCredentials.send(streamRequest)
        let server = await clients.next()!
        let event = "data: {\"type\":\"response.created\"}\n\n"
        reply("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 4096\r\n\r\n" + event, to: server, closes: false)
        let live = try await opened
        var bytes = live.body!.makeAsyncIterator()
        for expected in event.utf8 { check(try await bytes.next() == expected) }
        reply("data", to: server)
        do {
            while try await bytes.next() != nil {}
            fatalError("missing connection loss")
        } catch is URLError { check(live.status == 200) }
    }

    static func main() async throws {
        try await loopback()
        try await auth()
        try await responses()
        try await reasoning()
        commands()
        try await rotatedFrame()
        try await nothingSent()
        try await recovery()
        try await answerOrderingAndFail()
        try await context()
        try await speakingDuringWork()
        actionCommands()
        try await actions()
        try await wordsDuringAnAction()
        try await interruption()
        try await transport()
        try await arrival()
        try await cutResponses()
        try await stoppingDuringResponse()
        try await repeatedWhileArriving()
        try await heldAnswers()
        try await appChangeDuringResponse()
        try await lastActions()
        try await changedScreenIsProgress()
        try await cancelledRequest()
        try await stepLog()
        try pressRequestTable()
        try await directPress()
        let vault = Vault()
        let unauthorized = ScreenControlHTTPResponse(status: 401, data: Data())
        let grant = ScreenControlHTTPResponse(status: 200, data: Data(#"{"access_token":"second","refresh_token":"new","expires_in":600}"#.utf8))
        let ask = try completed(#"{"type":"ask","text":"confirm?"}"#)
        let limit = Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#.utf8)
        let script = Script([unauthorized, grant, ask, .init(status: 429, data: limit, retryAfter: 18000),
                             unauthorized, grant, unauthorized, .init(status: 200, data: Data())])
        let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: vault, send: { try await script.send($0) })
        let input = ScreenControlTurn(instructions: "personal", prompt: "find", frame: .init(format: .jpeg, bytes: Data([1,2,3]), layout: fullScreen))
        let result = try await client.commands(input)
        check(result == [.ask("confirm?")])
        let requests = await script.requests
        check(requests.count == 3 && requests[0].httpBody == requests[2].httpBody)
        check(requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer second")
        let refresh = String(decoding: requests[1].httpBody!, as: UTF8.self)
        let saved = try vault.load()
        check(refresh.contains("refresh_token=old%2B") && refresh.contains("grant_type=refresh_token") && saved.refresh == "new")
        let body = try JSONSerialization.jsonObject(with: requests[0].httpBody!) as! [String: Any]
        check(body["stream"] as? Bool == true && body["store"] as? Bool == false && body["tools"] == nil)
        check((body["instructions"] as! String).contains("personal"))
        let message = (body["input"] as! [[String: Any]])[0]
        let content = message["content"] as! [[String: String]]
        check(content[0]["text"] == "find" && content[1]["image_url"] == "data:image/jpeg;base64,AQID")
        try await expect(.rateLimited(retryAfter: 18000, planLimit: true)) { _ = try await client.commands(input) }
        try await expect(.unauthorized) { _ = try await client.commands(input) }
        try await expect(.invalidResponse) { _ = try await client.commands(input) }
        let other = ScreenControlCommand.parse("""
        {"commands":[{"type":"swipe","from_x":0,"from_y":0,"to_x":1,"to_y":1,"duration_ms":100},
        {"type":"type","field":"search","text":"x"},{"type":"key","name":"escape"},
        {"type":"open_url","url":"https:\\/\\/example.org","receiver_name":"Safari"}]}
        """)
        let app = ScreenControlCommand.parse(#"{"commands":[{"type":"open_app","app_name":"Maps"}]}"#)
        check(other.count == 4 && app == [.act(.openApp(name: "Maps", bundleID: nil))])
        try await loop(vault, ask)
        let expired = Script([unauthorized, .init(status: 400, data: Data(#"{"error":"invalid_grant"}"#.utf8))])
        let disconnected = OpenAIResponsesScreenControlClient(model: "fixture", keychain: vault) { try await expired.send($0) }
        try await expect(.unauthorized) { _ = try await disconnected.commands(input) }
        try await expect(.unauthorized) { _ = try vault.load() }
        print("ScreenControlCheck passed \(checks.withLock { $0 }) checks")
    }

    private static func loop(_ vault: Vault, _ ask: ScreenControlHTTPResponse) async throws {
        let actions = try completed(#"{"type":"goal","text":"search"},{"type":"tap","x":0.5,"y":0.2},{"type":"open_setting","name":"wifi"}"#)
        let script = Script([actions, try completed(#"{"type":"answer","text":"done"}"#), ask])
        let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: vault, send: { try await script.send($0) })
        let events = Mutex<[String]>([])
        let hooks = ScreenControlCallLoop.Hooks(capture: { _ in
            let count = events.withLock { $0.append("frame"); return $0.count }
            return .init(format: .png, bytes: Data([UInt8(count)]), layout: fullScreen)
        }, look: { desk }, dispatch: { step in
            events.withLock { log in
                switch step {
                case .openSetting(.wifi): log.append("wifi")
                case .tap(x: 0.5, y: 0.2): log.append("tap")
                default: fatalError("unexpected step")
                }
                return true
            }
        }, speak: { text in events.withLock { $0.append(text) } },
           goal: { text in events.withLock { $0.append(text) } },
           act: { _ in .init(succeeded: true, lines: []) },
           hardStop: { events.withLock { $0.append("stop") } },
           teardown: { events.withLock { $0.append("close") } })
        let loop = ScreenControlCallLoop(model: client, instructions: "", hooks: hooks)
        try await loop.receive(.partial("go"))
        try await loop.receive(.final("go"))
        check(events.withLock { $0 } == ["frame","search","tap","wifi","frame","done"])
        let requests = await script.requests
        check(requests[0].httpBody != requests[1].httpBody)
        try await loop.receive(.final("check"))
        check(events.withLock { $0.last } == "confirm?")
        await loop.close()
        await loop.close()
        try await loop.receive(.final("ignore"))
        check(events.withLock { $0.suffix(2) } == ["stop","close"])
    }

    private static func pressRequestTable() throws {
        let matches: [(String, [String])] = [
            ("확인 눌러", ["확인"]),
            ("확인 눌러요", ["확인"]),
            ("확인 눌러 줘", ["확인"]),
            ("확인 눌러줘", ["확인"]),
            ("확인 눌러 줘요", ["확인"]),
            ("확인 눌러줘요", ["확인"]),
            ("확인 눌러 주세요.", ["확인"]),
            ("확인 눌러주세요!", ["확인"]),
            ("확인 눌러 줄래?", ["확인"]),
            ("확인 눌러줄래요?", ["확인"]),
            ("확인 좀 눌러 줘", ["확인"]),
            ("확인 버튼 좀 눌러", ["확인 버튼", "확인"]),
            ("확인 버튼을 좀 눌러 줘", ["확인 버튼을", "확인 버튼", "확인"]),
            ("확인 단추를 눌러", ["확인 단추를", "확인 단추", "확인"]),
            ("7 키 눌러 줘", ["7 키", "7"]),
            ("가을 눌러 줘", ["가을", "가"]),
            ("가을 버튼을 눌러 줘", ["가을 버튼을", "가을 버튼", "가을"]),
            ("취소 눌러 줘", ["취소"]),
            ("tap Done", ["Done"]),
            ("Press 설정", ["설정"]),
            ("click Save please.", ["Save"]),
            ("Please press the OK button!", ["OK button", "OK"]),
            ("please tap the 7 key please", ["7 key", "7"]),
            ("press Monkey", ["Monkey"]),
            ("tap Cancel", ["Cancel"]),
            ("Press +1", ["+1"]),
            ("Press -1", ["-1"]),
            ("Press C++", ["C++"]),
            ("Press 100%", ["100%"]),
            ("tap Wi-Fi", ["Wi-Fi"])
        ]
        for (phrase, expected) in matches {
            check(PressRequest.names(in: phrase) == expected)
        }
        check(!BridgeCallStopDetector.isStopUtterance("취소 눌러 줘"))
        check(!BridgeCallStopDetector.isStopUtterance("tap Cancel"))

        let rejected = [
            "",
            "   ",
            "확인",
            "확인 누르지 마",
            "확인 누르지 마세요",
            "don't press OK",
            "do not tap Done",
            "눌러",
            "눌러 줘",
            "좀 눌러 줘",
            "press",
            "tap please",
            "press the",
            "please tap the please",
            "설정 열고, 확인 눌러 줘",
            "확인 눌러 줘. 그리고 저장해",
            "Tap OK, please",
            "Press OK? Now!",
            "Press 1.5",
            "… 눌러 줘",
            "확인… 그리고 저장 눌러 줘",
            "확인\n눌러 줘",
            "확인 눌러 보고 알려 줘",
            "지금 화면에 보이는 설정 탭을 한 번만 눌러 줄 수 있어?",
            "open Settings and tap Wi-Fi",
            "pressing OK"
        ]
        for phrase in rejected {
            check(PressRequest.names(in: phrase) == nil)
        }
        check(ControlStep.press(names: ["비밀 이름"]).screenControlSummary == "press")
        let aiPress = ScreenControlCommand.parse(#"{"commands":[{"type":"press_named","names":["OK"]}]}"#)
        if case .malformed = aiPress.first {
            check(aiPress.count == 1)
        } else {
            check(false)
        }
    }

    private static func directPress() async throws {
        let model = ScriptedModel([[.answer("ai-done")]])
        let dispatched = Mutex<[ControlStep]>([])
        let captures = Mutex<[LastAction?]>([])
        let finished = Mutex<[(String, Int)]>([])
        let spoken = Mutex<[String]>([])
        let sentCount = Mutex(0)
        let hooks = ScreenControlCallLoop.Hooks(capture: { action in
            captures.withLock { $0.append(action) }
            return ScreenControlFrame(format: .jpeg, bytes: Data([1]), layout: fullScreen)
        }, look: { desk }, dispatch: { step in
            dispatched.withLock { $0.append(step) }
            return true
        }, speak: { text in
            spoken.withLock { $0.append(text) }
        }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {},
           onFinish: { outcome, turns, _ in finished.withLock { $0.append((outcome, turns)) } })
        let loop = ScreenControlCallLoop(model: model, instructions: "", hooks: hooks)
        try await loop.receive(.final("확인 눌러 줘")) {
            check(finished.withLock { $0.count == 1 && $0[0].0 == "press" })
            sentCount.withLock { $0 += 1 }
        }
        try await loop.receive(.final("tap Done")) {
            check(finished.withLock { $0.count == 2 && $0[1].0 == "press" })
            sentCount.withLock { $0 += 1 }
        }
        check(dispatched.withLock { $0 } == [.press(names: ["확인"]), .press(names: ["Done"])])
        check(captures.withLock { $0.isEmpty } && spoken.withLock { $0.isEmpty } && sentCount.withLock { $0 == 2 })
        check(finished.withLock { $0.map(\.0) } == ["press", "press"] && finished.withLock { $0.map(\.1) } == [0, 0])
        check(await model.turns.isEmpty)
        try await loop.receive(.final("지금 화면 설명해 줘"))
        check(captures.withLock { $0.count == 1 && $0[0] != nil })
        check(await model.turns.count == 1 && spoken.withLock { $0 } == ["ai-done"])

        let fallbackModel = ScriptedModel([[.answer("handled")]])
        let fallbackCaptures = Mutex<[LastAction?]>([])
        let fallbackHooks = ScreenControlCallLoop.Hooks(capture: { action in
            fallbackCaptures.withLock { $0.append(action) }
            return ScreenControlFrame(format: .jpeg, bytes: Data([2]), layout: fullScreen)
        }, look: { desk }, dispatch: { step in
            if case .press = step { throw ScreenControlError.nameNotUnique }
            return true
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        let fallbackLoop = ScreenControlCallLoop(model: fallbackModel, instructions: "", hooks: fallbackHooks)
        try await fallbackLoop.receive(.final("비밀버튼 눌러 줘"))
        let fallbackTurns = await fallbackModel.turns
        check(fallbackTurns.count == 1 && fallbackTurns[0].failure == nil && fallbackCaptures.withLock { $0.count == 1 && $0[0] == nil })

        let dialogueModel = ScriptedModel([[.ask("어떤 버튼?")], [.answer("알겠어요")]])
        let dialogueDispatched = Mutex<[ControlStep]>([])
        let dialogueHooks = ScreenControlCallLoop.Hooks(capture: { _ in
            ScreenControlFrame(format: .jpeg, bytes: Data([3]), layout: fullScreen)
        }, look: { desk }, dispatch: { step in
            dialogueDispatched.withLock { $0.append(step) }
            return true
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        let dialogueLoop = ScreenControlCallLoop(model: dialogueModel, instructions: "", hooks: dialogueHooks)
        try await dialogueLoop.receive(.final("작업해 줘"))
        try await dialogueLoop.receive(.final("확인 눌러 줘"))
        check(dialogueDispatched.withLock { $0.isEmpty })
        let dialogueTurns = await dialogueModel.turns
        check(dialogueTurns.count == 2 && dialogueTurns[1].dialogue.first?.question == "어떤 버튼?")

        let notSentModel = ScriptedModel([[.fail("no image")]])
        let notSentHooks = ScreenControlCallLoop.Hooks(capture: { _ in
            ScreenControlFrame(format: .jpeg, bytes: Data([4]), layout: fullScreen)
        }, look: { desk }, dispatch: { _ in
            throw ScreenControlError.notSent("the developer disk image is not mounted")
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        try await ScreenControlCallLoop(model: notSentModel, instructions: "", hooks: notSentHooks).receive(.final("비밀이름 눌러 줘"))
        let notSentFailure = await notSentModel.turns.first?.failure ?? ""
        check(notSentFailure == "press was not sent because the developer disk image is not mounted." && !notSentFailure.contains("비밀이름"))

        let uncertainModel = ScriptedModel([[.answer("checked")]])
        let uncertainCaptures = Mutex<[LastAction?]>([])
        let uncertainHooks = ScreenControlCallLoop.Hooks(capture: { action in
            uncertainCaptures.withLock { $0.append(action) }
            return ScreenControlFrame(format: .jpeg, bytes: Data([5]), layout: fullScreen)
        }, look: { desk }, dispatch: { _ in false }, speak: { _ in }, goal: { _ in },
           act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        try await ScreenControlCallLoop(model: uncertainModel, instructions: "", hooks: uncertainHooks).receive(.final("비밀이름 눌러 줘"))
        let uncertainFailure = await uncertainModel.turns.first?.failure ?? ""
        check(uncertainFailure == "press failed and may have partly run." && !uncertainFailure.contains("비밀이름"))
        check(uncertainCaptures.withLock { $0.count == 1 && $0[0] != nil })

        let stoppedModel = ScriptedModel([[.answer("never")]])
        let stoppedFinished = Mutex(0)
        let entered = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let started = Mutex(false)
        let stoppedHooks = ScreenControlCallLoop.Hooks(capture: { _ in
            ScreenControlFrame(format: .jpeg, bytes: Data([6]), layout: fullScreen)
        }, look: { desk }, dispatch: { _ in
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    started.withLock { $0 = true }
                    entered.withLock { $0 = continuation }
                }
            } onCancel: {
                entered.withLock { $0.take() }?.resume()
            }
            try Task.checkCancellation()
            return true
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {},
           onFinish: { _, _, _ in stoppedFinished.withLock { $0 += 1 } })
        let stoppedLoop = ScreenControlCallLoop(model: stoppedModel, instructions: "", hooks: stoppedHooks)
        let inflight = Task { try await stoppedLoop.receive(.final("확인 눌러 줘")) }
        try await eventually { started.withLock { $0 } }
        try await stoppedLoop.receive(.final("멈춰"))
        do {
            try await inflight.value
            check(false)
        } catch is CancellationError {}
        check(await stoppedModel.turns.isEmpty && stoppedFinished.withLock { $0 == 0 })

        let interruptedModel = ScriptedModel([[.answer("after interrupt")]])
        let started2 = Mutex(false)
        let entered2 = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let interruptedHooks = ScreenControlCallLoop.Hooks(capture: { _ in
            ScreenControlFrame(format: .jpeg, bytes: Data([7]), layout: fullScreen)
        }, look: { desk }, dispatch: { _ in
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    started2.withLock { $0 = true }
                    entered2.withLock { $0 = continuation }
                }
            } onCancel: {
                entered2.withLock { $0.take() }?.resume()
            }
            try Task.checkCancellation()
            return true
        }, speak: { _ in }, goal: { _ in }, act: { _ in .init(succeeded: true, lines: []) }, hardStop: {}, teardown: {})
        let interruptedLoop = ScreenControlCallLoop(model: interruptedModel, instructions: "", hooks: interruptedHooks)
        let firstReq = Task { try await interruptedLoop.receive(.final("확인 눌러 줘")) }
        try await eventually { started2.withLock { $0 } }
        try await interruptedLoop.receive(.final("취소 눌러 줘"))
        _ = try? await firstReq.value
        let interruptedTurns = await interruptedModel.turns
        check(interruptedTurns.count == 1 && interruptedTurns[0].dialogue.first?.request == "확인 눌러 줘"
              && interruptedTurns[0].failure == "press may have partly run.")
    }
}
