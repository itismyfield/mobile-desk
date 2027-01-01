#if SKYDIVE_LIVE_BRIDGE_CHECK
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private struct Failure: Error {
    let check: String
    let line: Int
}

private func expect(_ passed: Bool, _ check: String, line: Int = #line) throws {
    guard passed else { throw Failure(check: check, line: line) }
}

private func require<T>(_ value: T?, line: Int = #line) throws -> T {
    guard let value else { throw Failure(check: "Missing value", line: line) }
    return value
}

private struct SessionOnlyKeychain: SkydiveKeychainBox {
    func read(account: String) -> Data? { nil }
    func save(_ data: Data, account: String) {}
    func delete(account: String) {}
}

@MainActor
private final class Pause {
    private var arrival: CheckedContinuation<Void, Never>?
    private var suspended: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation {
            suspended = $0
            arrival?.resume()
            arrival = nil
        }
    }

    func waitForArrival() async {
        if suspended == nil { await withCheckedContinuation { arrival = $0 } }
    }

    func resume() {
        suspended?.resume()
        suspended = nil
    }
}

@MainActor
private final class Devices: CallAudioActivator, TunnelControlMessenger, ControlActionDriver {
    enum Fault: Error {
        case activation, offer, answer, send
    }

    static let offer = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
    static let answer = "v=0\r\ns=answer\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
    var fault: Fault?
    var trace: [String] = []
    var policies: [CallAudioPolicy] = []
    var audioActive = false
    var requests: [URLRequest] = []
    var statuses: [Int] = []
    var answerSDP = Devices.answer
    var refreshes = 0
    var holdAnswer: Pause?
    var holdIngest: Pause?
    var holdDeactivation: Pause?
    var sent: [Data] = []
    var senders: [Int] = []
    var armed: [UUID] = []
    var disarmed: [UUID] = []
    var inputs: [ControlStep] = []

    func activate(policy: CallAudioPolicy) async throws {
        trace.append("activate")
        policies.append(policy)
        audioActive = true
        if fault == .activation { throw Fault.activation }
    }

    func deactivate(policy: CallAudioPolicy) async {
        await holdDeactivation?.suspend()
        trace.append("deactivate")
        policies.append(policy)
        audioActive = false
    }

    func refresh(_ session: SkydiveAuthSession) throws -> SkydiveAuthSession {
        refreshes += 1
        guard session.refreshToken == "fixture-refresh" else { throw SkydiveAuthError.refreshFailed }
        return SkydiveAuthSession(accessToken: "renewed", refreshToken: nil, accountID: session.accountID, expiresAt: nil)
    }

    func exchange(_ request: URLRequest) throws -> (Data, URLResponse) {
        trace.append("post")
        requests.append(request)
        let status = statuses.isEmpty ? 200 : statuses.removeFirst()
        let response = try require(HTTPURLResponse(url: require(request.url), statusCode: status,
                                                  httpVersion: nil, headerFields: nil))
        let body = try JSONSerialization.data(withJSONObject: ["transport": ["sdp": answerSDP]])
        return (body, response)
    }

    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
        armed.append(grantID)
    }

    func disarm(grantID: UUID) async {
        disarmed.append(grantID)
    }

    func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
        inputs.append(step)
        return .init(stepID: stepID, outcome: .accepted, reason: nil)
    }
}

private struct Peer: SkydivePeerConnection {
    let id: Int
    let devices: Devices

    @MainActor func createAudioOnlyOffer() async throws -> String {
        devices.trace.append("offer-\(id)")
        if devices.fault == .offer { throw Devices.Fault.offer }
        return Devices.offer
    }

    @MainActor func applyRemoteAnswer(_ sdp: String) async throws {
        devices.trace.append("answer-\(id)")
        try expect(sdp == Devices.answer, "Applied server SDP")
        await devices.holdAnswer?.suspend()
        if devices.fault == .answer { throw Devices.Fault.answer }
    }

    @MainActor func sendDataChannelMessage(_ data: Data) async throws {
        if devices.fault == .send { throw Devices.Fault.send }
        devices.senders.append(id)
        devices.sent.append(data)
    }

    func setMicrophoneIsolated(_ isolated: Bool) async {}
    func microphoneLevel() async -> Double? { nil }
    func receivedPacketCount() async -> Int? { nil }

    @MainActor func close() async {
        devices.trace.append("close-\(id)")
    }
}

@MainActor
private final class Events: SkydiveTransportEvents, SkydiveCommandHost {
    weak var call: CallCoordinator?
    weak var transport: SkydiveTransport?
    let devices: Devices
    var received: [SkydiveInboundEvent] = []
    var ingested: [SkydiveHistoryIngestResult] = []
    var results: [ControlExecutionResult] = []
    lazy var adapter = SkydiveCommandAdapter(host: self, layout: ScreenVideoLayout(screenWidth: 400, screenHeight: 800))
    func confirm(_ question: String) async -> Bool { false }
    private var rejections = [SkydiveRejectionReason]()
    func recordRejection(_ reason: SkydiveRejectionReason) { rejections.append(reason) }
    func cancelConfirmation() {}
    func stopControl() async { await call?.stopControl() }
    func showInk(_ text: String?) async {}
    func clearAnnotations() {}
    var agentActions: (any AgentActionHost)? { nil }
    private let unused = CallActionResult(succeeded: false, lines: [])
    func rememberMemory(topic: String, content: String, callID: Int?) async -> CallActionResult { unused }
    func rememberMemoryAuto(topic: String, content: String, callID: Int?) -> CallActionResult { unused }
    func lookUpMemory(query: String, callID: Int?) async -> CallActionResult { unused }
    func deliverResult(of request: CallActionRequest, label: String, callID: Int?) -> Bool { false }
    func execute(_ step: ControlStep) async -> ControlExecutionResult {
        guard let call else { return .rejected(.notArmed) }
        guard (try? await call.prepareRoute()) != nil else { return .rejected(.routeLost) }
        let executor = ControlExecutor(coordinator: call, driver: devices)
        let result = await executor.execute([step])
        results.append(result)
        return result
    }

    init(devices: Devices) {
        self.devices = devices
    }

    func snapshot() -> SkydiveHistorySnapshot {
        devices.trace.append("history")
        return call?.historySnapshot ?? .empty
    }

    func ingest(_ data: Data, connectionID: Int) async -> SkydiveHistoryIngestResult {
        let result = call?.ingestHistory(data, connectionID: connectionID) ?? .rejected
        ingested.append(result)
        await devices.holdIngest?.suspend()
        return result
    }

    func onComputer(_ event: SkydiveInboundEvent, connectionID: Int) async {
        received.append(event)
        if let batch = adapter.receive(event) {
            await transport?.sendResults(batch.value, connectionID: connectionID)
        }
    }

    func onTurnCompleted(connectionID: Int) async {
        received.append(.turnCompleted)
        if case .live(let live) = call?.state { call?.turnCompleted(connectionID: connectionID, turn: live.turn) }
    }

    func onBargeIn(connectionID: Int) async {
        received.append(.bargeIn)
        if call?.connectionID == connectionID { call?.bargeIn() }
    }

    func onRemoteError(connectionID: Int, code: String, param: String?) async {
        received.append(.remoteError(code: code, param: param))
    }
}

@MainActor
private struct Fixture {
    static let rules = "Speak briefly."
    static let profile = CallProfile(systemPrompt: "한국어로 답해 줘 e\u{301}", skills: [
        CallSkill(title: "날씨", steps: "기온 확인", enabled: true),
        CallSkill(title: "disabled", steps: "ignored", enabled: false)
    ])
    static let memories: [CallInstructionAssembler.MemoryNote] = [
        .init(text: "서울", approved: true), .init(text: "private", approved: false)
    ]
    static let update = #"{"type":"memory.update","update":{"update_id":"u1","base_revision":0,"upsert_items":[{"id":"t1"}]}}"#
    static let prompt = #"""
    {"type":"computer.commands","updates":[{"op":"ready","command_id":"ask",
    "command":{"type":"computer.confirm","summary":"메모를 지울까요?"}}]}
    """#
    static let commands = """
    {"type":"computer.commands","updates":[{"op":"ready","command_id":"edit",
      "command":{"type":"computer.click","x":100,"y":400}}]}
    """
    static let steps: [ControlStep] = [.tap(x: 0.25, y: 0.5)]

    let devices: Devices
    let events: Events
    let transport: SkydiveTransport
    let call: CallCoordinator

    init(routeReady: Bool = true) async throws {
        let devices = Devices()
        let events = Events(devices: devices)
        let auth = SkydiveAuthStore(keychain: SessionOnlyKeychain()) { try await devices.refresh($0) }
        try await auth.signIn(session: SkydiveAuthSession(
            accessToken: "initial", refreshToken: "fixture-refresh", accountID: "owner", expiresAt: nil
        ))
        let account = SkydiveAccountClient(tokenProvider: auth) { try await devices.exchange($0) }
        let transport = SkydiveTransport(
            account: account, peerFactory: { id, _ in Peer(id: id, devices: devices) },
            audioActivator: devices, events: events,
            historyProvider: { await events.snapshot() },
            historyIngest: { await events.ingest($0, connectionID: $1) }
        )
        let adapter = CombinedTunnelControlAdapter(
            messenger: devices, consent: { events.call?.controlState ?? .disarmed },
            status: { routeReady ? .ready : .unavailable }
        )
        call = CallCoordinator(transport: transport, routeAdapter: adapter)
        self.devices = devices
        self.events = events
        self.transport = transport
        events.call = call
        events.transport = transport
    }

    func dial() async throws {
        try await call.startCall(route: .skydive, baseRules: Self.rules, profile: Self.profile, memories: Self.memories)
    }

    @discardableResult
    func start() async throws -> Int {
        try await dial()
        let id = try require(call.connectionID)
        try expect(call.acceptsResponse(connectionID: id, turn: 1), "Live voice connection")
        return id
    }

    func receive(_ json: String, on id: Int) async {
        await transport.receiveDataChannel(Data(json.utf8), connectionID: id)
    }

    func sharing() async throws -> Int {
        call.screenUnlocked()
        try await call.startCall(route: .skydive, baseRules: Self.rules, profile: Self.profile,
                                 memories: Self.memories, computerVideoSize: (400, 800))
        return try require(call.connectionID)
    }

    func checkPost(_ index: Int, resumed: Bool = false) throws -> [String: Any] {
        let post = devices.requests[index]
        try expect(post.url?.absoluteString == "https:" + "/" + "/chatgpt.com/realtime/sd" && post.httpMethod == "POST",
                   "Realtime endpoint")
        let body = try require(JSONSerialization.jsonObject(with: require(post.httpBody)) as? [String: Any])
        let session = try require(body["session"] as? [String: Any])
        let context = try require(session["context"] as? String)
        let media = try require(body["transport"] as? [String: Any])
        let loaded = try CallContextLoader.load(baseRules: Self.rules, profile: Self.profile, memories: Self.memories)
        let packet = resumed ? loaded.forReconnect() : loaded
        try expect(context.utf8.elementsEqual(packet.instructions.utf8), "Exact UTF-8 context")
        try expect(context.contains("기온 확인") && context.contains("서울") &&
                   !context.contains("private") && !context.contains("disabled"), "Approved context only")
        let keys: Set<String> = resumed ? ["type", "context", "computer", "history", "state_snapshot"] : ["type", "context", "computer"]
        try expect(Set(body.keys) == ["session", "transport"] && Set(session.keys) == keys &&
                   session["type"] as? String == "skydive", "Always include computer config")
        try expect(media.count == 3 && media["type"] as? String == "webrtc" && media["dcid"] as? Int == 0 &&
                   media["sdp"] as? String == Devices.offer, "Audio and data channel offer")
        return session
    }

    func checkResult(_ id: String, _ success: Bool) throws {
        let data = try require(devices.sent.last)
        let event = try require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let results = try require(event["results"] as? [[String: Any]])
        try expect(event["type"] as? String == "computer.command.results" && results.count == 1 &&
                   results[0]["command_id"] as? String == id &&
                   results[0]["status"] as? String == (success ? "succeeded" : "failed"), "Command outcome")
    }

    func checkSent(_ messages: [SkydiveOutboundEvent], line: Int = #line) throws {
        func normalize(_ data: Data) throws -> Data {
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
            if object["type"] as? String == "memory.updated" {
                try expect((object["event_id"] as? String).flatMap(UUID.init) != nil, "Valid memory.updated event_id", line: line)
                object["event_id"] = "normalized"
                return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
            }
            return data
        }
        let actual = try devices.sent.map(normalize)
        let expected = try messages.map { try normalize(try SkydiveChannelCodec.encode($0)) }
        try expect(actual == expected, "Outbound messages", line: line)
    }
}

@main
@MainActor
private enum SkydiveLiveBridgeCheck {
    static func main() async throws {
        let scenarios: [@MainActor () async throws -> Void] = [
            voiceOnly, refreshedLogin, repeatedUnauthorized, memoryUpdates, chunkedMemory, resumeHistory,
            confirmation, audioOnlyControl, immediateControl, unavailableRoute, revokedControl,
            speech, channelEvents, textInput, ownerStop, interruptedNegotiation, interruptedIngest, sendFailure,
            overlappingCleanup, cancelledSetup,
            { try await failedConnection(.activation) },
            { try await failedConnection(.offer) },
            { try await failedConnection(.answer) },
            invalidAnswer
        ]
        for scenario in scenarios { try await scenario() }
        print("SkydiveLiveBridgeCheck passed \(scenarios.count) scenarios")
    }

    private static func voiceOnly() async throws {
        let f = try await Fixture(routeReady: false)
        let id = try await f.start()
        try expect(f.devices.trace == ["activate", "offer-\(id)", "history", "post", "answer-\(id)"], "Connect order")
        try expect(f.devices.audioActive && f.devices.policies == [CallAudioPolicy()] &&
                   f.devices.policies.first?.options == [.mixWithOthers, .allowBluetoothA2DP], "Default A2DP policy")
        try expect(f.call.controlState == .disarmed && f.devices.armed.isEmpty &&
                   f.devices.inputs.isEmpty, "Call without control prerequisites")
        try expect(f.devices.requests.count == 1 && f.devices.refreshes == 0, "One login exchange")
        _ = try f.checkPost(0)
        await f.call.ownerStop()
        try expect(f.devices.policies == [CallAudioPolicy(), CallAudioPolicy()] && !f.devices.audioActive,
                   "Matching deactivation policy")
    }

    private static func refreshedLogin() async throws {
        let f = try await Fixture()
        f.devices.statuses = [401, 200]
        try await f.start()
        let posts = f.devices.requests
        try expect(posts.count == 2 && f.devices.refreshes == 1, "One refresh")
        try expect(posts[0].httpBody == posts[1].httpBody, "Unchanged retry body")
        for (index, token) in ["initial", "renewed"].enumerated() {
            _ = try f.checkPost(index)
            try expect(posts[index].value(forHTTPHeaderField: "Authorization") == "Bearer " + token &&
                       posts[index].value(forHTTPHeaderField: "ChatGPT-Account-Id") == "owner", "Same account")
        }
        try expect(f.devices.trace == ["activate", "offer-1", "history", "post", "post", "answer-1"],
                   "No second offer or history snapshot")
        await f.call.ownerStop()
    }

    private static func repeatedUnauthorized() async throws {
        let f = try await Fixture()
        f.devices.statuses = [401, 401]
        do {
            try await f.dial()
            throw Failure(check: "Second 401 accepted", line: #line)
        } catch SkydiveAccountError.unauthorized {}
        try expect(f.devices.refreshes == 1 && f.devices.requests.count == 2, "Bounded retry")
        try checkCleanup(f)
    }

    private static func memoryUpdates() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        await f.receive(Fixture.update, on: id)
        await f.receive(Fixture.update, on: id)
        await f.receive(#"{"type":"memory.update","update":{"update_id":"old","base_revision":0}}"#, on: id)
        try expect(f.events.ingested == [.applied(revision: 1, updateID: "u1"), .duplicate(revision: 1, updateID: "u1"), .rejected],
                   "Deduplicate and reject stale updates")
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1"), .memoryUpdated(revision: 1, updateID: "u1")])
        await f.call.ownerStop()
    }

    private static func chunkedMemory() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        await f.receive(Fixture.update, on: id)
        let update = Data(#"{"update_id":"u2","base_revision":1,"upsert_items":[{"id":"t2"}]}"#.utf8)
        let split = update.count / 2
        func chunk(_ index: Int) -> String {
            let bytes = index == 0 ? update.prefix(split) : update.dropFirst(split)
            return """
            {"type":"memory.chunk","chunk":{"update_id":"u2","count":2,"index":\(index),"data":"\(bytes.base64EncodedString())"}}
            """
        }
        await f.receive(chunk(1), on: id)
        try expect(f.events.ingested.last == .buffered, "Out-of-order chunk buffered")
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1")])
        await f.receive(chunk(0), on: id)
        try expect(f.events.ingested.last == .applied(revision: 2, updateID: "u2"), "Chunked update committed")
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1"), .memoryUpdated(revision: 2, updateID: "u2")])
        await f.call.ownerStop()
    }

    private static func resumeHistory() async throws {
        let f = try await Fixture()
        let first = try await f.start()
        await f.receive(Fixture.update, on: first)
        await f.call.audioInterrupted()
        try expect(f.call.connectionID == nil && !f.devices.audioActive && f.devices.requests.count == 1,
                   "Wait for owner resume")
        try await f.call.ownerResume()
        let current = try require(f.call.connectionID)
        try expect(first != current && f.devices.requests.count == 2, "Fresh connection")
        let session = try f.checkPost(1, resumed: true)
        let history = try require(session["history"] as? [String: Any])
        let state = try require(session["state_snapshot"] as? [String: Any])
        try expect(history["remaining_items"] as? Int == 1 && state["revision"] as? Int == 1 &&
                   state["last_update_id"] as? String == "u1", "Committed memory in resume offer")
        await f.transport.disconnect(connectionID: first)
        await f.receive(Fixture.update, on: current)
        try expect(f.devices.senders == [first, current] && f.devices.audioActive, "ACK sent on current peer")
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1"), .memoryUpdated(revision: 1, updateID: "u1")])
        await f.call.ownerStop()
        try expect(f.call.historySnapshot == .empty && f.call.history == SkydiveHistory(), "Discard resume snapshot")
    }

    private static func confirmation() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        await f.receive(Fixture.prompt, on: id)
        try f.checkResult("ask", false)
        try expect(f.devices.sent.count == 1, "One result for denied confirmation")
        try expect(f.call.controlState == .disarmed && f.devices.armed.isEmpty, "Questions do not open routes")
        await f.call.ownerStop()
    }

    private static func audioOnlyControl() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        await f.receive(Fixture.commands, on: id)
        guard case .commands(let decoded)? = f.events.received.first else { throw Failure(check: "request", line: #line) }
        try expect(decoded.map(\.id) == ["edit"], "Ready command forwarded")
        try expect(f.devices.inputs.isEmpty && f.devices.armed.isEmpty, "Voice only")
        try f.checkResult("edit", false)
        await f.call.ownerStop()
    }

    private static func immediateControl() async throws {
        let f = try await Fixture()
        let id = try await f.sharing()
        await f.receive(Fixture.commands, on: id)
        let grant = try require(f.devices.armed.first)
        try expect(f.devices.inputs == Fixture.steps, "Exactly one immediate input")
        guard case .completed(let report)? = f.events.results.first else { throw Failure(check: "completion", line: #line) }
        try expect(report.executedSteps == 1 && report.lastDelivery?.outcome == .accepted, "accepted inputs")
        try f.checkResult("edit", true)
        await f.receive(Fixture.commands, on: id)
        try expect(f.devices.inputs == Fixture.steps && f.devices.sent.count == 2, "Duplicate replays result")
        try f.checkResult("edit", true)
        await f.call.ownerStop()
        try expect(f.devices.disarmed == [grant], "Release authorized route")
    }

    private static func unavailableRoute() async throws {
        let f = try await Fixture(routeReady: false)
        let id = try await f.sharing()
        await f.receive(Fixture.commands, on: id)
        try expect(f.call.controlState == .disarmed && f.devices.inputs.isEmpty &&
                   f.call.acceptsResponse(connectionID: id, turn: 1), "Voice survives route failure")
        try f.checkResult("edit", false)
        await f.call.ownerStop()
    }

    private static func revokedControl() async throws {
        let f = try await Fixture()
        let id = try await f.sharing()
        let grant = try await f.call.prepareRoute()
        await f.call.stopControl()
        await f.receive(Fixture.commands, on: id)
        try expect(f.devices.disarmed == [grant] && f.devices.inputs.isEmpty &&
                   f.call.acceptsResponse(connectionID: id, turn: 1), "Revoke queued control without ending voice")
        try f.checkResult("edit", false)
        await f.call.ownerStop()
    }

    private static func speech() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        let playback = "오늘 서울 날씨는 맑아요"
        let echo = await f.transport.classifySpeech(playback, currentPlayback: playback, connectionID: id)
        try expect(echo == .echo && f.events.received.isEmpty, "Suppress echo")
        let interruption = await f.transport.classifySpeech("오늘 서울 날씨는 맑아요 아니", currentPlayback: playback, connectionID: id)
        try expect(interruption == .bargeIn && f.events.received == [.bargeIn] &&
                   f.call.acceptsResponse(connectionID: id, turn: 2), "Immediate barge-in")
        await f.call.ownerStop()
    }

    private static func channelEvents() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        for json in ["{", #"{"type":"unsupported"}"#, #"{"type":"control.steps","steps":[]}"#,
                     #"{"type":"turn.completed"}"#, #"{"type":"barge.in"}"#,
                     #"{"type":"error","error":{"code":"audio.unavailable"}}"#] {
            await f.receive(json, on: id)
        }
        try expect(f.events.received == [.turnCompleted, .bargeIn, .remoteError(code: "audio.unavailable")] &&
                   f.call.acceptsResponse(connectionID: id, turn: 3), "Forward valid events and advance turns")
        try f.checkSent([])
        await f.call.ownerStop()
    }

    private static func ownerStop() async throws {
        let f = try await Fixture()
        let id = try await f.sharing()
        let grant = try await f.call.prepareRoute()
        await f.receive(Fixture.update, on: id)
        try expect(f.call.history != SkydiveHistory(), "History exists before stop")
        await f.call.ownerStop()
        try expect(f.call.state == .ended(.ownerStop) && f.call.controlState == .disarmed &&
                   f.call.history == SkydiveHistory() && f.call.historySnapshot == .empty, "Stop clears state")
        try expect(f.devices.trace.suffix(2) == ["close-\(id)", "deactivate"] &&
                   !f.devices.audioActive && f.devices.disarmed == [grant], "Stop releases all resources")
        let current = try await f.start()
        try expect(current != id, "New call ID")
        _ = try f.checkPost(1)
        for json in [Fixture.update, Fixture.prompt, Fixture.commands, #"{"type":"turn.completed"}"#,
                     #"{"type":"barge.in"}"#, #"{"type":"error","code":"late"}"#] {
            await f.receive(json, on: id)
        }
        let late = await f.transport.classifySpeech("잠깐만", currentPlayback: "날씨", connectionID: id)
        try expect(late == .noise && f.events.received.isEmpty && f.events.ingested.count == 1, "Drop late callbacks")
        await f.transport.sendResults([.init(commandID: "ask", succeeded: true, timestamp: 0)], connectionID: id)
        await f.transport.disconnect(connectionID: id)
        try expect(f.devices.audioActive && f.call.acceptsResponse(connectionID: current, turn: 1) &&
                   f.devices.inputs.isEmpty && f.call.history == SkydiveHistory(), "Isolate stale cleanup")
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1")])
        await f.call.ownerStop()
    }

    private static func interruptedNegotiation() async throws {
        let f = try await Fixture()
        let pause = Pause()
        f.devices.holdAnswer = pause
        let pending = Task { try await f.dial() }
        await pause.waitForArrival()
        let id = try require(f.call.connectionID)
        await f.receive(Fixture.prompt, on: id)
        await f.receive(Fixture.update, on: id)
        try expect(f.events.received.isEmpty && f.events.ingested.isEmpty, "Inactive before SDP application")
        await f.call.ownerStop()
        f.devices.holdAnswer = nil
        let current = try await f.start()
        pause.resume()
        try await pending.value
        await f.receive(Fixture.update, on: current)
        try expect(f.devices.senders == [current] && f.devices.audioActive &&
                   f.call.acceptsResponse(connectionID: current, turn: 1), "Old answer cannot replace new peer")
        try expect(f.devices.trace.filter { $0 == "deactivate" }.count == 1, "No second deactivation")
        await f.call.ownerStop()
    }

    private static func interruptedIngest() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        let pause = Pause()
        f.devices.holdIngest = pause
        let ingest = Task { await f.receive(Fixture.update, on: id) }
        await pause.waitForArrival()
        try expect(f.events.ingested == [.applied(revision: 1, updateID: "u1")], "Committed before stop")
        await f.call.ownerStop()
        let current = try await f.start()
        pause.resume()
        await ingest.value
        try f.checkSent([])
        try expect(f.call.history == SkydiveHistory() && f.call.acceptsResponse(connectionID: current, turn: 1),
                   "No stale acknowledgement after suspended ingest")
        await f.call.ownerStop()
    }

    private static func overlappingCleanup() async throws {
        let f = try await Fixture()
        let first = try await f.start()
        let pause = Pause()
        f.devices.holdDeactivation = pause
        let stopping = Task { await f.call.ownerStop() }
        await pause.waitForArrival()
        let restarting = Task { try await f.start() }
        while f.call.connectionID == nil { await Task.yield() }
        f.devices.holdDeactivation = nil
        pause.resume()
        await stopping.value
        let current = try await restarting.value
        try expect(f.devices.trace.suffix(7) == ["close-\(first)", "deactivate", "activate", "offer-\(current)",
                                               "history", "post", "answer-\(current)"] && f.devices.audioActive,
                   "Old audio released before next activation")
        await f.call.ownerStop()
    }

    private static func cancelledSetup() async throws {
        let f = try await Fixture()
        let pause = Pause()
        f.devices.holdAnswer = pause
        let pending = Task { try await f.dial() }
        await pause.waitForArrival()
        pending.cancel()
        pause.resume()
        do {
            try await pending.value
            throw Failure(check: "Cancelled call became live", line: #line)
        } catch is CancellationError {}
        try checkCleanup(f)
    }

    private static func sendFailure() async throws {
        let f = try await Fixture()
        let id = try await f.start()
        f.devices.fault = .send
        await f.receive(Fixture.update, on: id)
        try f.checkSent([])
        f.devices.fault = nil
        await f.receive(Fixture.update, on: id)
        try f.checkSent([.memoryUpdated(revision: 1, updateID: "u1")])
        try expect(f.call.acceptsResponse(connectionID: id, turn: 1), "Duplicate ACK after channel recovery")
        await f.call.ownerStop()
    }

    private static func checkCleanup(_ f: Fixture, line: Int = #line) throws {
        let releases = f.devices.trace.filter { $0.hasPrefix("close-") || $0 == "deactivate" }
        try expect(f.call.state == .ended(.connectionFailed) && f.call.connectionID == nil &&
                   !f.devices.audioActive && releases == ["close-1", "deactivate"], "Clean up exactly once", line: line)
    }

    private static func failedConnection(_ fault: Devices.Fault) async throws {
        let f = try await Fixture()
        f.devices.fault = fault
        do {
            try await f.dial()
            throw Failure(check: "Expected connection failure", line: #line)
        } catch let error as Devices.Fault {
            try expect(error == fault, "Propagate setup failure")
        }
        try expect(f.devices.requests.count == (fault == .answer ? 1 : 0), "Abort subsequent setup stages")
        try checkCleanup(f)
        await f.receive(Fixture.prompt, on: 1)
        try expect(f.events.received.isEmpty, "Failed peer is inactive")
    }

    private static func invalidAnswer() async throws {
        let f = try await Fixture()
        f.devices.answerSDP = "invalid"
        do {
            try await f.dial()
            throw Failure(check: "Invalid answer accepted", line: #line)
        } catch SkydiveAccountError.invalidSDP {}
        try expect(!f.devices.trace.contains("answer-1"), "Reject malformed SDP before peer")
        try checkCleanup(f)
    }

    private static func textInput() async throws {
        try expect(SkydiveChannelCodec.sanitizedTextInput("   \n\t ") == nil, "Reject blank text")
        try expect(SkydiveChannelCodec.sanitizedTextInput("  안녕  \n") == "안녕", "Trim surrounding whitespace")
        let exactASCII = String(repeating: "a", count: SkydiveChannelCodec.maxTextInputUTF8Bytes)
        try expect(SkydiveChannelCodec.sanitizedTextInput(exactASCII) == exactASCII, "Accept 4000 utf8 bytes")
        try expect(SkydiveChannelCodec.sanitizedTextInput(exactASCII + "b") == nil, "Reject 4001 utf8 bytes")
        let koreanExact = String(repeating: "가", count: 1333) + "a"
        try expect(koreanExact.utf8.count == 4000 && SkydiveChannelCodec.sanitizedTextInput(koreanExact) == koreanExact,
                   "Accept multibyte 4000 utf8 bytes")
        try expect(SkydiveChannelCodec.sanitizedTextInput(koreanExact + "b") == nil, "Reject multibyte 4001 utf8 bytes")
        var rejectedUntrimmed = false
        do {
            _ = try SkydiveChannelCodec.encode(.textInput(text: " 안녕 ", eventID: UUID(), submissionID: UUID()))
        } catch SkydiveChannelCodecError.invalidTextInput {
            rejectedUntrimmed = true
        }
        try expect(rejectedUntrimmed, "Codec rejects untrimmed text")

        let f = try await Fixture(routeReady: false)
        try expect(await !f.transport.sendText("안녕", connectionID: 1), "Reject text before open")
        let id = try await f.start()
        try expect(await !f.transport.sendText("   ", connectionID: id), "Reject blank sendText")
        try expect(await !f.transport.sendText(exactASCII + "b", connectionID: id), "Reject oversized sendText")
        try expect(await f.transport.sendText("  안녕  \n", connectionID: id), "Send trimmed text")
        try expect(await f.transport.sendText("안녕", connectionID: id), "Send second text")
        try expect(f.devices.sent.count == 2, "Two text payloads sent")
        let first = try require(JSONSerialization.jsonObject(with: f.devices.sent[0]) as? [String: Any])
        let second = try require(JSONSerialization.jsonObject(with: f.devices.sent[1]) as? [String: Any])
        try expect(first["type"] as? String == "input.text.append" && first["source"] as? String == "typed" &&
                   first["text"] as? String == "안녕", "First text payload fields")
        let e1 = try require(first["event_id"] as? String)
        let s1 = try require(first["submission_id"] as? String)
        let e2 = try require(second["event_id"] as? String)
        let s2 = try require(second["submission_id"] as? String)
        try expect(UUID(uuidString: e1) != nil && UUID(uuidString: s1) != nil && e1 != s1 &&
                   e1 != e2 && s1 != s2, "Distinct UUIDs per send")
        f.devices.fault = .send
        try expect(await !f.transport.sendText("실패", connectionID: id), "Propagate send failure")
        f.devices.fault = nil
        await f.call.ownerStop()
        try expect(await !f.transport.sendText("닫힘", connectionID: id), "Reject text after stop")
    }
}
#endif
