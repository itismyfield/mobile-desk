import Network
import Foundation
import Synchronization

private let fullScreen = ScreenVideoLayout(screenWidth: 100, screenHeight: 100)!
private let checks = Mutex(0)

private func check(_ passed: Bool, line: UInt = #line) {
    precondition(passed, "ScreenControl check failed", line: line)
    checks.withLock { $0 += 1 }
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
    func turn(_ input: ScreenControlTurn) async throws -> [ScreenControlCommand] {
        let wait = Task { for await _ in release { break } }
        started.yield()
        await wait.value
        check(Task.isCancelled)
        return [.act(.key(.escape)), .answer("late")]
    }
}

private actor PausingModel: ScreenControlModelClient {
    var turns: [ScreenControlTurn] = []
    let paused = AsyncStream<Void>.makeStream()
    func turn(_ input: ScreenControlTurn) async throws -> [ScreenControlCommand] {
        turns.append(input)
        if turns.count == 1 { return [.goal("send a photo"), .act(.home)] }
        if input.prompt == "send yesterday's photo" || input.prompt == "no, the blue one" {
            paused.continuation.yield()
            try await Task.sleep(for: .seconds(30))
        }
        return [.answer("done")]
    }
}

private actor ScriptedModel: ScreenControlModelClient {
    var turns: [ScreenControlTurn] = []
    var batches: [[ScreenControlCommand]]
    init(_ batches: [[ScreenControlCommand]]) { self.batches = batches }
    func turn(_ input: ScreenControlTurn) throws -> [ScreenControlCommand] {
        turns.append(input)
        guard !batches.isEmpty else { throw ScreenControlError.invalidResponse }
        return batches.count == 1 ? batches[0] : batches.removeFirst()
    }
}

private final class Recorder: Sendable {
    let log = Mutex<[String]>([])
    let frozen: Bool
    let failing: ControlStep?
    init(failing: ControlStep? = nil, frozen: Bool = false) { self.failing = failing; self.frozen = frozen }
    var entries: [String] { log.withLock { $0 } }
    func add(_ entry: String) { log.withLock { $0.append(entry) } }
    var hooks: ScreenControlCallLoop.Hooks {
        .init(capture: { _ in
            self.add("frame")
            return .init(format: .png, bytes: Data([UInt8(truncatingIfNeeded: self.frozen ? 0 : self.entries.count)]), layout: fullScreen)
        }, dispatch: { step in
            self.add(step.screenControlSummary)
            return step != self.failing
        }, speak: { self.add("say " + $0) }, goal: { self.add("goal " + $0) },
              hardStop: { self.add("stop") }, teardown: { self.add("close") },
              onFail: { self.add("fail " + $0) })
    }
}

@main
struct ScreenControlCheck {
    static func expect(_ expected: ScreenControlError, _ operation: @Sendable () async throws -> Void) async throws {
        do { try await operation(); fatalError("missing rejection") }
        catch let error as ScreenControlError { check(error == expected) }
    }

    static func completed(_ commands: String) throws -> ScreenControlHTTPResponse {
        let part = ["type": "output_text", "text": "{\"commands\":[\(commands)]}"]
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
            try await expect(error) { _ = try await client.turn(input) }
        }
        let text = "a\u{2028}b\u{2029}c\u{85}d"
        for newline in ["\n", "\r", "\r\n"] {
            let reply = try completed("{\"type\":\"answer\",\"text\":\"\(text)\"}")
            let raw = String(decoding: reply.data, as: UTF8.self)
            check(raw.contains("\u{2028}"))
            let script = Script([stream(raw.replacingOccurrences(of: "\n", with: newline) + newline + newline)])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            let commands = try await client.turn(input)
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
            for _ in 0..<3 { check(try await client.turn(input) == [.answer("done")]) }
            check(try await efforts(script) == ["low", "low", nil, nil])
            await client.beginCall()
            check(try await client.turn(input) == [.answer("done")])
            check(try await efforts(script) == ["low", "low", nil, nil, "low"])
        }

        let twice = Script([rejected("reasoning.effort"), rejected("reasoning.effort")])
        let stuck = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await twice.send($0) }
        try await expect(.http(400)) { _ = try await stuck.turn(input) }
        check(try await efforts(twice) == ["low", nil])

        for replies in [[rejected("reasoning.effort"), unauthorized, grant, done], [unauthorized, grant, rejected("reasoning.effort"), done]] {
            let script = Script(replies)
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            check(try await client.turn(input) == [.answer("done")])
            check(try await efforts(script).last == .some(nil))
        }

        let others: [(ScreenControlHTTPResponse, ScreenControlError)] = [
            (rejected("input"), .http(400)), (.init(status: 400, data: Data()), .http(400)),
            (.init(status: 500, data: rejected("reasoning.effort").data), .http(500)),
        ]
        for (reply, error) in others {
            let script = Script([reply, done])
            let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: Vault()) { try await script.send($0) }
            try await expect(error) { _ = try await client.turn(input) }
            check(try await client.turn(input) == [.answer("done")])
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
        let hooks = ScreenControlCallLoop.Hooks(capture: { _ in frame }, dispatch: { step in
            dispatched.withLock { $0.append(step) }
            return true
        }, speak: { _ in }, goal: { _ in }, hardStop: {}, teardown: {})
        try await ScreenControlCallLoop(model: model, instructions: "", hooks: hooks).receive(.final("go"))
        check(dispatched.withLock { $0 } == [.tap(x: 0.5, y: 0.25)])
        check(await model.turns.last?.failure != nil)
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
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, dispatch: { _ in
            entered.continuation.yield()
            try await Task.sleep(for: .seconds(30))
            return true
        }, speak: base.speak, goal: base.goal, hardStop: base.hardStop, teardown: base.teardown)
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
        let hooks = ScreenControlCallLoop.Hooks(capture: base.capture, dispatch: { step in
            entered.continuation.yield()
            for await _ in gate.stream { break }
            check(!Task.isCancelled)
            return try await base.dispatch(step)
        }, speak: base.speak, goal: base.goal, hardStop: base.hardStop, teardown: base.teardown)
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

    static func main() async throws {
        try await loopback()
        try await auth()
        try await responses()
        try await reasoning()
        commands()
        try await rotatedFrame()
        try await recovery()
        try await answerOrderingAndFail()
        try await context()
        try await speakingDuringWork()
        try await interruption()
        let vault = Vault()
        let unauthorized = ScreenControlHTTPResponse(status: 401, data: Data())
        let grant = ScreenControlHTTPResponse(status: 200, data: Data(#"{"access_token":"second","refresh_token":"new","expires_in":600}"#.utf8))
        let ask = try completed(#"{"type":"ask","text":"confirm?"}"#)
        let limit = Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#.utf8)
        let script = Script([unauthorized, grant, ask, .init(status: 429, data: limit, retryAfter: 18000),
                             unauthorized, grant, unauthorized, .init(status: 200, data: Data())])
        let client = OpenAIResponsesScreenControlClient(model: "fixture", keychain: vault, send: { try await script.send($0) })
        let input = ScreenControlTurn(instructions: "personal", prompt: "find", frame: .init(format: .jpeg, bytes: Data([1,2,3]), layout: fullScreen))
        let result = try await client.turn(input)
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
        try await expect(.rateLimited(retryAfter: 18000, planLimit: true)) { _ = try await client.turn(input) }
        try await expect(.unauthorized) { _ = try await client.turn(input) }
        try await expect(.invalidResponse) { _ = try await client.turn(input) }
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
        try await expect(.unauthorized) { _ = try await disconnected.turn(input) }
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
        }, dispatch: { step in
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
}
