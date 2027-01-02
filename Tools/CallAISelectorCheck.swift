#if CALL_AI_SELECTOR_CHECK
import Foundation
import Synchronization

private let checks = Mutex(0)

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    let line: Int
    var description: String { "line \(line): \(message)" }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    checks.withLock { $0 += 1 }
    guard condition() else { throw CheckFailure(message: message, line: line) }
}

@MainActor
private func wait(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
}

private final class MemoryKeychain: SkydiveKeychainBox, @unchecked Sendable {
    struct ReadError: Error {}
    private let lock = NSLock()
    private var stored: Data?
    private var failRead = false
    func setFailRead(_ value: Bool) { lock.withLock { failRead = value } }
    func read(account: String) throws -> Data? {
        try lock.withLock {
            if failRead { throw ReadError() }
            return stored
        }
    }
    func save(_ data: Data, account: String) { lock.withLock { stored = data } }
    func delete(account: String) { lock.withLock { stored = nil } }
}

@MainActor
private final class SpyTransport: CallTransport {
    var connectCount = 0
    var lastRoute: CallRoute?

    func connect(request: CallStartRequest, connectionID: Int) async throws {
        connectCount += 1
        lastRoute = request.route
    }

    func disconnect(connectionID: Int) async {}
}

@MainActor
private final class SpyScreenShare: ScreenShareSession {
    var startCount = 0
    var layout: ScreenVideoLayout?

    func start(_ callbacks: ScreenShareCapture.Callbacks) async throws -> any ScreenShareSession {
        startCount += 1
        return self
    }

    func discardFrames() {}
    func stop() {}
}

private final class MockDictationSession: DictationBackendSession, @unchecked Sendable {
    private let lock = NSLock()
    var finishedCount = 0
    var cancelledCount = 0

    func finish() {
        lock.withLock { finishedCount += 1 }
    }

    func cancel() {
        lock.withLock { cancelledCount += 1 }
    }
}

private final class MockDictationBackend: DictationBackend, @unchecked Sendable {
    let kind: DictationBackendKind
    @MainActor var startCount = 0
    @MainActor var lastConfig: DictationBackendConfiguration?
    @MainActor var latestSession: MockDictationSession?
    @MainActor var onEvent: (@MainActor (DictationEvent) -> Void)?
    @MainActor var onAutoFinish: (@MainActor () -> Void)?

    init(kind: DictationBackendKind = .custom) {
        self.kind = kind
    }

    @MainActor
    func start(
        configuration: DictationBackendConfiguration,
        onEvent: @escaping @MainActor (DictationEvent) -> Void,
        onAutoFinish: @escaping @MainActor () -> Void
    ) -> any DictationBackendSession {
        startCount += 1
        lastConfig = configuration
        self.onEvent = onEvent
        self.onAutoFinish = onAutoFinish
        let session = MockDictationSession()
        latestSession = session
        return session
    }

    @MainActor
    func emit(_ event: DictationEvent) {
        onEvent?(event)
    }

    @MainActor
    func triggerAutoFinish() {
        onAutoFinish?()
    }
}

private actor GatedAudio: CallAudioActivator {
    private var open = true
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var activations = 0
    private var failing = false

    func setFailing(_ value: Bool) { failing = value }

    func activate(policy: CallAudioPolicy) async throws {
        activations += 1
        if failing { throw URLError(.unknown) }
        if !open { await withCheckedContinuation { waiting.append($0) } }
    }

    func deactivate(policy: CallAudioPolicy) async {}

    func setOpen(_ value: Bool) {
        open = value
        if value { waiting.forEach { $0.resume() }; waiting.removeAll() }
    }
}

private actor MockBridgeServer {
    var agentsReachable = true
    var failStartCall = false
    var startCallStatusOverride: Int?
    var failTurnsCount = 0
    var failContextCount = 0
    var failActionCount = 0
    var rejectsActions = false
    var failStopCount = 0
    var failDeleteStatus: Int?
    var sseStatusOverride: Int?
    var requests: [(method: String, path: String, body: [String: Any]?)] = []
    var sseContinuation: AsyncThrowingStream<UInt8, Error>.Continuation?
    var pendingSSE: [String] = []
    var sseRequests: [(path: String, lastEventID: String?)] = []
    var nextAckText: String?
    var nextSteered = false
    var nextStopped = false

    func setAgentsReachable(_ value: Bool) {
        agentsReachable = value
    }

    func setFailStartCall(_ value: Bool) {
        failStartCall = value
    }

    func setStartCallStatusOverride(_ status: Int?) {
        startCallStatusOverride = status
    }

    func setFailTurnsCount(_ count: Int) {
        failTurnsCount = count
    }

    func setFailContextCount(_ count: Int) {
        failContextCount = count
    }

    func setFailActionCount(_ count: Int) {
        failActionCount = count
    }

    func setRejectsActions(_ value: Bool) {
        rejectsActions = value
    }

    func callStarts() -> [(instructions: String?, waits: [String: Bool]?, packet: String?)] {
        requests.filter { $0.method == "POST" && $0.path == "/api/mobile/v1/calls" }.map {
            let actions = $0.body?["actions"] as? [String: Any]
            return (actions?["instructions"] as? String, actions?["waits"] as? [String: Bool],
                    $0.body?["call_instruction_packet"] as? String)
        }
    }

    func actionResults() -> [(id: String, succeeded: Bool, text: String)] {
        requests.compactMap { request in
            guard request.path.contains("/calls/call1234/actions/"), let body = request.body,
                  let succeeded = body["succeeded"] as? Bool, let text = body["text"] as? String else { return nil }
            return (String(request.path.split(separator: "/").last ?? ""), succeeded, text)
        }
    }

    func setFailStopCount(_ count: Int) {
        failStopCount = count
    }

    func setFailDeleteStatus(_ status: Int?) {
        failDeleteStatus = status
    }

    func setSSEStatusOverride(_ status: Int?) {
        sseStatusOverride = status
    }

    func setNextStopped(_ value: Bool) {
        nextStopped = value
    }

    func setNextTurnResponse(steered: Bool, ackText: String?) {
        nextSteered = steered
        nextAckText = ackText
    }

    func handleHTTP(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url, let method = request.httpMethod else {
            throw URLError(.badURL)
        }
        let dpop = request.value(forHTTPHeaderField: "DPoP") ?? ""
        guard dpop.split(separator: ".").count == 3 else {
            throw CheckFailure(message: "missing valid DPoP header on \(method) \(url.path)", line: #line)
        }
        if url.path.hasPrefix("/api/mobile/v1/calls") {
            guard request.value(forHTTPHeaderField: "mobile-grant-version") == "grant-v1",
                  request.value(forHTTPHeaderField: "Accept") == "application/json",
                  request.timeoutInterval == 20 else {
                throw CheckFailure(message: "invalid authorized call request", line: #line)
            }
        }
        let jsonBody = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        requests.append((method, url.path, jsonBody))

        func respond(_ status: Int, _ body: [String: Any]) -> (Data, URLResponse) {
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
            let resp = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (data, resp)
        }

        switch (method, url.path) {
        case ("GET", "/api/mobile/v1/agents"):
            guard agentsReachable else {
                throw URLError(.cannotConnectToHost)
            }
            return respond(200, [
                "agents": ["alpha", "assistant"],
                "agent_details": [
                    ["id": "alpha", "name": "Alpha Assistant", "name_ko": "알파 비서", "display_name": "알파 비서"],
                    ["id": "assistant", "name": "Assistant", "name_ko": "개인 비서", "display_name": "개인 비서"]
                ],
                "grant_version": "grant-v1",
                "expires_in": 3600
            ])
        case ("POST", "/api/mobile/v1/calls"):
            if failStartCall {
                throw URLError(.cannotConnectToHost)
            }
            if let statusOverride = startCallStatusOverride {
                return respond(statusOverride, ["error": "invalid_request"])
            }
            if rejectsActions, jsonBody?["actions"] != nil {
                return respond(400, ["error": "invalid_request"])
            }
            let agentID = (jsonBody?["agent_id"] as? String) ?? "alpha"
            return respond(201, [
                "call_id": "call1234",
                "agent_id": agentID,
                "status": "ready"
            ])
        case ("POST", "/api/mobile/v1/calls/call1234/turns"):
            if failTurnsCount > 0 {
                failTurnsCount -= 1
                return respond(500, ["error": "internal_error"])
            }
            let originID = (jsonBody?["origin_id"] as? String) ?? "orig"
            var resp: [String: Any] = [
                "turn_id": "turn1",
                "call_id": "call1234",
                "origin_id": originID,
                "steered": nextSteered,
                "stopped": nextStopped
            ]
            if let nextAckText {
                resp["ack_text"] = nextAckText
            }
            return respond(202, resp)
        case ("POST", "/api/mobile/v1/calls/call1234/context"):
            if failContextCount > 0 {
                failContextCount -= 1
                return respond(503, ["error": "service_unavailable"])
            }
            return respond(200, [
                "ok": true,
                "accepted": true
            ])
        case ("POST", "/api/mobile/v1/calls/call1234/stop"):
            if failStopCount > 0 {
                failStopCount -= 1
                return respond(500, ["error": "stop_failed"])
            }
            return respond(200, [
                "stopped": true,
                "call_id": "call1234"
            ])
        case ("DELETE", "/api/mobile/v1/calls/call1234"):
            sseContinuation?.finish()
            sseContinuation = nil
            if let deleteStatus = failDeleteStatus {
                return respond(deleteStatus, ["error": "delete_failed"])
            }
            return respond(200, [
                "deleted": true,
                "call_id": "call1234"
            ])
        case ("POST", let path) where path.hasPrefix("/api/mobile/v1/calls/call1234/actions/"):
            if failActionCount > 0 {
                failActionCount -= 1
                return respond(500, ["error": "internal_error"])
            }
            return respond(200, ["ok": true, "accepted": true])
        default:
            return respond(404, ["error": "not_found"])
        }
    }

    func openSSE(_ request: URLRequest) throws -> (Int, AsyncThrowingStream<UInt8, Error>) {
        guard let url = request.url else { throw URLError(.badURL) }
        let dpop = request.value(forHTTPHeaderField: "DPoP") ?? ""
        guard dpop.split(separator: ".").count == 3 else {
            throw CheckFailure(message: "missing valid DPoP header on SSE stream", line: #line)
        }
        guard request.value(forHTTPHeaderField: "mobile-grant-version") == "grant-v1",
              request.value(forHTTPHeaderField: "Accept") == "text/event-stream",
              request.timeoutInterval == 300 else {
            throw CheckFailure(message: "invalid authorized event request", line: #line)
        }
        sseRequests.append((url.path, request.value(forHTTPHeaderField: "Last-Event-ID")))
        let (stream, continuation) = AsyncThrowingStream<UInt8, Error>.makeStream()
        if let statusOverride = sseStatusOverride {
            continuation.finish()
            return (statusOverride, stream)
        }
        sseContinuation = continuation
        if !pendingSSE.isEmpty {
            for chunk in pendingSSE {
                for byte in chunk.utf8 {
                    continuation.yield(byte)
                }
            }
            pendingSSE.removeAll()
        }
        return (200, stream)
    }

    func recordedTurnTexts() -> [String] {
        requests.compactMap { req in
            guard req.method == "POST", req.path.hasSuffix("/turns") else { return nil }
            return req.body?["text"] as? String
        }
    }

    func recordedTurnOriginIDs() -> [String] {
        requests.compactMap { req in
            guard req.method == "POST", req.path.hasSuffix("/turns") else { return nil }
            return req.body?["origin_id"] as? String
        }
    }

    func pushSSE(_ text: String) {
        guard let cont = sseContinuation else {
            pendingSSE.append(text)
            return
        }
        for byte in text.utf8 {
            cont.yield(byte)
        }
    }

    func closeSSE() {
        sseContinuation?.finish()
        sseContinuation = nil
    }

    func recordedPaths() -> [(String, String)] {
        requests.map { ($0.method, $0.path) }
    }

    var lastControlAddresses: [String]? {
        requests.last(where: { $0.path == "/api/mobile/v1/calls" })?.body?["control_addresses"] as? [String]
    }

    func lastRequestStringField(method: String, path: String, key: String) -> String? {
        requests.last(where: { $0.method == method && $0.path == path })?.body?[key] as? String
    }
}

private func makePairedClient(server: MockBridgeServer) async throws -> (BridgeClient, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("BridgeCallCheck-\(UUID().uuidString)", isDirectory: true)
    let store = BridgeLocalStore(directory: dir)
    try await store.update { state in
        state.bridgeURL = "https://macbook.ts.net:8446"
        state.grantVersion = "grant-v1"
        state.agents = [
            BridgeAgent(id: "alpha", name: "Alpha Assistant", nameKo: "알파 비서")
        ]
    }
    let keyStore = InMemoryBridgeKeyStore()
    let client = BridgeClient(
        store: store,
        keyStore: keyStore,
        now: { 1_798_691_200 },
        transport: { req in try await server.handleHTTP(req) }
    )
    return (client, dir)
}

private func makeDefaults() throws -> (UserDefaults, String) {
    let suite = "org.example.MobileDesk.CallAISelectorCheck.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw CheckFailure(message: "failed to create isolated UserDefaults suite", line: #line)
    }
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

@MainActor
private func makeRuntime(
    defaults: UserDefaults,
    signedIn: Bool = true,
    failKeychainRead: Bool = false,
    skipRestoreAccount: Bool = false,
    bridgeStatus: CallPCBridgeStatus = .unreachable,
    bridgeProbe: (@Sendable (Bool) async -> CallPCBridgeStatus)? = nil,
    bridgeCallSessionFactory: (@Sendable () -> any BridgeCallSessionProtocol)? = nil,
    dictationBackend: (any DictationBackend)? = nil,
    onBridgeSpeak: (@MainActor (String) -> Void)? = nil,
    bridgeSpeechPermission: (@MainActor () async -> Bool)? = nil,
    bridgeDictationRetryDelays: [Duration] = [.milliseconds(10), .milliseconds(10)],
    bridgeAudioActivator: (any CallAudioActivator)? = nil,
    loadContext: (@Sendable () async throws -> CallRuntime.Context)? = { (CallProfile(), []) },
    loadProfile: @escaping @Sendable () throws -> CallProfile = { CallProfile() },
    loadMemories: @escaping @Sendable () async -> [CallInstructionAssembler.MemoryNote]? = { [] },
    saveMemory: @escaping @Sendable (MementoNote, String) async throws -> Void = { _, _ in },
    recallQuery: @escaping @Sendable (String) async throws -> MementoQueryResult = { _ in throw MementoError.unavailable },
    screenShare: SpyScreenShare? = nil,
    registerIntents: Bool = false
) async throws -> (CallRuntime, SpyTransport) {
    let keychain = MemoryKeychain()
    if signedIn {
        let session = SkydiveAuthSession(
            accessToken: "test-token",
            refreshToken: nil,
            accountID: "acct-test",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let data = try JSONEncoder().encode(session)
        keychain.save(data, account: "session")
    }
    if failKeychainRead {
        keychain.setFailRead(true)
    }
    let authStore = SkydiveAuthStore(keychain: keychain, refresh: { $0 })
    let transport = SpyTransport()
    let captureHandler: ScreenShareCapture.Start?
    if let screenShare {
        captureHandler = { try await screenShare.start($0) }
    } else {
        captureHandler = nil
    }
    let runtime = CallRuntime(
        authStore: authStore,
        transport: transport,
        keychain: keychain,
        microphone: { true },
        isDeviceEnrolled: { true },
        isScreenShareSupported: { screenShare != nil },
        screenShareCapture: captureHandler,
        defaults: defaults,
        isLiveCallSupported: true,
        loadContext: loadContext,
        loadProfile: loadProfile,
        loadMemories: loadMemories,
        saveMemory: saveMemory,
        recallQuery: recallQuery,
        registerIntents: registerIntents,
        initialPCBridgeStatus: bridgeStatus,
        pcBridgeProbe: bridgeProbe,
        bridgeCallSessionFactory: bridgeCallSessionFactory ?? { BridgeCallSession(client: .shared) },
        dictationBackend: dictationBackend,
        bridgeAudioActivator: bridgeAudioActivator,
        onBridgeSpeak: onBridgeSpeak,
        bridgeSpeechPermission: bridgeSpeechPermission,
        bridgeDictationRetryDelays: bridgeDictationRetryDelays
    )
    if !skipRestoreAccount {
        try await runtime.restoreAccount()
    }
    runtime.screenUnlocked()
    return (runtime, transport)
}

@main
@MainActor
enum CallAISelectorCheck {
    static func main() async throws {
        #if MOBILE_DESK_DEVICE_CHECK
        try await verifyDeviceCheckIgnoresDictation()
        try await verifyDeviceCheckReplayPassesThroughOnlyDuringReplay()
        #else
        try verifyAvailableBackendsAndMicrocopy()
        try verifyP2EffortAndUnknownBackendPreservation()
        try verifyPersistenceRoundTrip()
        try verifyStartGateEvaluation()
        try verifySSEParserAndStopDetector()
        try await verifyBridgeCallSessionProtocolEndToEnd()
        try await verifyP1RealBridgeProbeAndVoiceCallWithDictation()
        try await verifyInterimProgressIsSpokenOnce(korean: true)
        try await verifyInterimProgressIsSpokenOnce(korean: false)
        try await verifyP1StartScreenShareRoutesIntoPCAgentNeverSilent()
        try await verifyP1SelectionPersistsDuringActiveCall()
        try await verifyRuntimeAndControlCenterUnreachableNeverFallsBack()
        try await verifyExplicitSwitchAndPCAgentNotSelected()
        try await verifyP0ScreenShareBlockedDuringActivePCAgentCall()
        try await verifyP0EchoBargeInFilterDuringPCAgentCall()
        try await verifyTaskAnnouncementIsNotHeardAsRequest(language: "ko", request: "아니 39로 바꿔줘", yes: "네")
        try await verifyTaskAnnouncementIsNotHeardAsRequest(language: "en", request: "open the calculator app", yes: "y")
        try await verifyRemoteEndAndStreamGrantHandling()
        try await verifyP1StopRetryAndDeleteFailureSurfaced()
        try await verifyP1SilentFailuresSurfacedAndBoundedDictationRetry()
        try await verifyP1PartialStopAndIdleStopPhrases()
        try await verifyP1MemoryLoadingProfileErrorAnd400NotUnreachable()
        try await verifyP1ControlCenterStartsPCAgentWhenAccountRestoreFails()
        try await verifyInterruptionKeepsAgentWork(routeLost: false)
        try await verifyInterruptionKeepsAgentWork(routeLost: true)
        try await verifyInterruptionEdges()
        try await verifyCallNamesOnlyAChosenChannel()
        try await verifyHandedOverWorkDuringACall()
        try await verifyMemoryActionsInAMacCall()
        try await verifyAnOlderBridgeIsNotOfferedActions()
        for ending in HeldResultEnding.allCases { try await verifyResultHeldDuringAStopIsTold(ending) }
        try await verifyAuditCoordinatorInterruptLockAndControlParity()
        #endif
        print("CallAISelectorCheck passed \(checks.withLock { $0 }) checks")
    }

    private static func verifyAvailableBackendsAndMicrocopy() throws {
        try expect(
            CallAIBackend.allCases == [.chatgptDirect, .pcAgent],
            "exactly two backends initially: chatgptDirect and pcAgent"
        )
        let ko = Locale(identifier: "ko_KR")
        try expect(CallAIBackend.chatgptDirect.title(locale: ko) == "ChatGPT", "Korean title for chatgptDirect must be ChatGPT without 직결")
        try expect(!CallAIBackend.chatgptDirect.title(locale: ko).contains("직결"), "no 직결 in chatgptDirect title")
        try expect(CallAIBackend.pcAgent.title(locale: ko) == "PC 에이전트", "Korean title for pcAgent")
        try expect(!CallIntentError.pcBridgeUnreachable.message.contains("직결"), "no 직결 in unreachable message")
        try expect(
            CallIntentError.pcBridgeUnreachable.message == "Mac에 연결하지 못했습니다. Mac이 켜져 있는지 확인하거나 ChatGPT로 통화하세요.",
            "exact Korean unreachable message"
        )
    }

    private static func verifyP2EffortAndUnknownBackendPreservation() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let customEffort = CallAISelection(
            backend: .pcAgent,
            pcAgentID: "alpha",
            pcModel: "claude-opus-5-6",
            pcEffort: "max"
        )
        try expect(customEffort.pcEffort == "max", "arbitrary non-empty effort string preserved verbatim")
        CallAISelectionStore.save(customEffort, to: defaults)
        let loadedEffort = CallAISelectionStore.load(from: defaults)
        try expect(loadedEffort.pcEffort == "max", "custom effort persists across load/save")

        let xhigh = CallAISelection(backend: .pcAgent, pcAgentID: "alpha", pcModel: "claude-sonnet-5-6", pcEffort: "xhigh")
        try expect(xhigh.pcEffort == "xhigh", "xhigh effort preserved verbatim")

        defaults.set("gemini_api", forKey: CallAISelectionStore.selectedBackendKey)
        let unknown = CallAISelectionStore.load(from: defaults)
        try expect(unknown.unknownBackendRawValue == "gemini_api", "unknown future backend preserved on load")
        try expect(unknown.persistedBackendRawValue == "gemini_api", "persistedBackendRawValue keeps gemini_api")
        CallAISelectionStore.save(unknown, to: defaults)
        try expect(
            defaults.string(forKey: CallAISelectionStore.selectedBackendKey) == "gemini_api",
            "saving selection with unknown backend does not silently overwrite to chatgpt_direct"
        )
        try expect(
            CallAISelectionStore.evaluateStart(selection: unknown, bridgeStatus: .unreachable) == .blockedUnsupportedBackend("gemini_api"),
            "unknown backend blocks start instead of silently falling back to ChatGPT"
        )
    }

    private static func verifyPersistenceRoundTrip() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let loaded = CallAISelectionStore.load(from: defaults)
        try expect(loaded.backend == .chatgptDirect, "default backend is chatgptDirect")
        try expect(loaded.unknownBackendRawValue == nil, "default unknownBackendRawValue is nil")
        try expect(loaded.pcModel == "claude-sonnet-5-6", "default pcModel is claude-sonnet-5-6")
        try expect(loaded.pcEffort == "low", "default pcEffort is low")

        var selection = CallAISelection(
            backend: .pcAgent,
            pcAgentID: "alpha",
            pcModel: CallPCModelPreset.sonnetLow.modelID,
            pcEffort: CallPCModelPreset.sonnetLow.effort
        )
        CallAISelectionStore.save(selection, to: defaults)
        let firstRead = CallAISelectionStore.load(from: defaults)
        try expect(firstRead == selection, "selection round-trips through UserDefaults")

        selection.pcModelPreset = .opusHigh
        CallAISelectionStore.save(selection, to: defaults)
        let escalated = CallAISelectionStore.load(from: defaults)
        try expect(escalated.pcModel == "claude-opus-5-6" && escalated.pcEffort == "high", "escalated preset persists")

        let ko = Locale(identifier: "ko_KR")
        let en = Locale(identifier: "en_US")
        let agents = [BridgeAgent(id: "alpha", name: "Alpha", nameKo: "알파 담당")]
        let koreanName = escalated.agentName(in: agents, locale: ko)
        try expect(escalated.pillLabel(locale: ko, agentName: koreanName) == "PC 에이전트 · 알파 담당", "pill label shows the agent name")
        try expect(escalated.agentName(in: [], locale: ko) == nil, "unknown agent has no name")
        try expect(escalated.pillLabel(locale: ko, agentName: nil) == "PC 에이전트", "pill label never shows a raw ID")
        try expect(CallAISelection.saveTitle(agentName: koreanName, locale: ko) == "알파 담당과 통화하기로 저장", "save title, final consonant")
        try expect(CallAISelection.saveTitle(agentName: "개인 비서", locale: ko) == "개인 비서와 통화하기로 저장", "save title, final vowel")
        try expect(CallAISelection.saveTitle(agentName: escalated.agentName(in: agents, locale: en), locale: en) == "Save call with Alpha", "English save title")
        try expect(CallAISelection.saveTitle(agentName: nil, locale: ko) == "PC 에이전트로 저장", "save title without a name")
        let direct = CallAISelection(backend: .chatgptDirect)
        try expect(direct.pillLabel(locale: ko, agentName: nil) == "ChatGPT · Skydive", "pill label shows Skydive")
        defaults.removeObject(forKey: CallAISelectionStore.modeKey)
        try expect(CallAISelectionStore.load(from: defaults).chatGPTMode == .skydive, "legacy selection")
        let screenControl = CallAISelection(chatGPTMode: .screenControl)
        CallAISelectionStore.save(screenControl, to: defaults)
        let saved = CallAISelectionStore.load(from: defaults)
        try expect(saved == screenControl && saved.usesScreenControl, "ScreenControl persists")
        try expect(saved.pillLabel(locale: ko, agentName: nil) == "ChatGPT · 화면 조작", "screen control pill")
        CallAISelectionStore.save(direct, to: defaults)
    }

    private static func verifyStartGateEvaluation() throws {
        let direct = CallAISelection(backend: .chatgptDirect)
        try expect(
            CallAISelectionStore.evaluateStart(selection: direct, bridgeStatus: .unreachable) == .allowChatGPTDirect,
            "chatgptDirect starts even when Mac bridge is unreachable"
        )

        let pc = CallAISelection(backend: .pcAgent, pcAgentID: "alpha")
        try expect(
            CallAISelectionStore.evaluateStart(selection: pc, bridgeStatus: .unreachable) == .blockedPCBridgeUnreachable,
            "pcAgent when unreachable returns blockedPCBridgeUnreachable"
        )
        let agents = [BridgeAgent(id: "alpha", name: "Alpha Assistant")]
        try expect(
            CallAISelectionStore.evaluateStart(selection: pc, bridgeStatus: .reachable(agents: agents))
                == .allowPCAgent(agentID: "alpha", model: "claude-sonnet-5-6", effort: "low"),
            "pcAgent when reachable with valid agent allows PC agent call"
        )
    }

    private static func verifySSEParserAndStopDetector() throws {
        try expect(BridgeCallStopDetector.isStopUtterance("멈춰"), "멈춰 detected as stop")
        try expect(BridgeCallStopDetector.isStopUtterance("아니 지금 멈춰줘!"), "아니 지금 멈춰줘 detected as stop")
        try expect(BridgeCallStopDetector.isStopUtterance("그만해 주세요"), "그만해 주세요 detected as stop")
        try expect(BridgeCallStopDetector.isStopUtterance("stop please"), "stop please detected as stop")
        try expect(!BridgeCallStopDetector.isStopUtterance("29 말고 39로 바꿔줘"), "steer utterance is not stop")

        let ssePayload = [
            ": keepalive",
            "id: 1",
            "event: ack",
            #"data: {"type":"ack","call_id":"c1","turn_id":"t1","origin_id":"o1","text":"네"}"#,
            "",
            "id: 2",
            "event: goal",
            #"data: {"type":"goal","call_id":"c1","turn_id":"t1","origin_id":"o1","text":"계산기 열기"}"#,
            "",
            "id: 3",
            "event: steered",
            #"data: {"type":"steered","call_id":"c1","turn_id":"t2","origin_id":"o2","text":"39로 바꿔","ack_text":"39로 바꿀게요."}"#,
            "",
            "id: 4",
            "event: answer",
            #"data: {"call_id":"c1","turn_id":"t2","origin_id":"o2","text":"1833입니다.","model":"claude-sonnet-5-6","effort":"low"}"#,
            "",
            "id: 5",
            "event: stopped",
            #"data: {"call_id":"c1","turn_id":"t2","origin_id":"o2","reason":"user_stop","idle":false}"#,
            "",
            ""
        ].joined(separator: "\r\n")
        var decoder = BridgeSSEByteLineDecoder()
        var parser = BridgeSSEParser()
        var parsed: [BridgeCallEvent] = []
        for byte in ssePayload.utf8 {
            if let line = decoder.append(byte), let event = parser.feedLine(line) {
                parsed.append(event)
            }
        }
        try expect(parsed.count == 5, "parsed all 5 SSE events including CRLF and keepalive")
        try expect(parsed[0] == .ack(seq: 1, turnID: "t1", originID: "o1", text: "네"), "ack event parsed")
        try expect(parsed[1] == .goal(seq: 2, turnID: "t1", originID: "o1", text: "계산기 열기"), "goal event parsed")
        try expect(parsed[2] == .steered(seq: 3, turnID: "t2", originID: "o2", text: "39로 바꿔", ackText: "39로 바꿀게요."), "steered event parsed")
        try expect(parsed[3] == .answer(seq: 4, turnID: "t2", originID: "o2", text: "1833입니다.", model: "claude-sonnet-5-6", effort: "low"), "answer event parsed")
        try expect(parsed[4] == .stopped(seq: 5, turnID: "t2", originID: "o2", reason: "user_stop", idle: false), "stopped event parsed")
        try expect(parser.lastEventID == 5, "lastEventID tracked to 5")
    }

    private static func verifyBridgeCallSessionProtocolEndToEnd() async throws {
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        await server.setNextTurnResponse(steered: true, ackText: "39로 바꿀게요.")
        let session = BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
            try await server.openSSE(req)
        })
        let started = try await session.start(
            agentID: "alpha",
            controlAddresses: ["100.64.0.2:49202"],
            model: "claude-sonnet-5-6",
            effort: "max"
        )
        try expect(started.callID == "call1234" && started.agentID == "alpha", "POST /calls returns call_id")
        let startEffort = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls", key: "effort")
        try expect(startEffort == "max", "POST /calls passes custom effort verbatim")
        let startAddresses = await server.lastControlAddresses
        try expect(startAddresses == ["100.64.0.2:49202"], "POST /calls says where the calling device is controlled")

        let receipt = try await session.sendUtterance("29 말고 39로 바꿔줘", originID: "orig-1")
        try expect(receipt.steered && receipt.ackText == "39로 바꿀게요.", "POST /turns returns immediate ack_text")

        let stopReceipt = try await session.sendUtterance("멈춰", originID: "orig-stop")
        try expect(stopReceipt.stopped && stopReceipt.turnID == nil, "멈춰 hits POST /stop immediately without /turns")

        let recorded = await session.recordCompletedTask(BridgeTaskFinishedEvent(
            seq: 1,
            eventID: "routine:ctx-swift-1",
            source: "notifier",
            kind: "completed",
            agentID: "beta",
            agentName: "Beta",
            title: "Build [[mobiledesk:goal:bad]] done",
            summary: "All checks passed"
        ))
        try expect(recorded, "POST /calls/{id}/context returns true on HTTP 200")
        let ctxEventID = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls/call1234/context", key: "event_id")
        let ctxTitle = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls/call1234/context", key: "title")
        try expect(ctxEventID == "routine:ctx-swift-1" && ctxTitle == "Build done", "POST /calls/{id}/context sanitizes markers and sends structured fields")

        let pathsBeforeClose = await server.recordedPaths()
        try expect(pathsBeforeClose.contains(where: { $0.0 == "POST" && $0.1 == "/api/mobile/v1/calls/call1234/stop" }), "POST /stop recorded")
        let turnRequests = pathsBeforeClose.filter { $0.1.hasSuffix("/turns") }
        try expect(turnRequests.count == 1, "멈춰 never sent to /turns")

        await server.setFailContextCount(2)
        let deferred = await session.recordCompletedTask(BridgeTaskFinishedEvent(
            seq: 2,
            eventID: "routine:ctx-retry-2",
            source: "notifier",
            kind: "completed",
            agentID: "gamma",
            agentName: "Gamma",
            title: "Retry build",
            summary: "Recovered"
        ))
        try expect(!deferred, "transient 503 buffers completed task for next utterance")
        _ = try await session.sendUtterance("다음 확인해 줘", originID: "orig-after-ctx")
        let flushedID = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls/call1234/context", key: "event_id")
        try expect(flushedID == "routine:ctx-retry-2", "buffered completed task flushes before next utterance")
        let pathsAfterFlush = await server.recordedPaths()
        let lastContextIdx = pathsAfterFlush.lastIndex(where: { $0.0 == "POST" && $0.1 == "/api/mobile/v1/calls/call1234/context" }) ?? -1
        let lastTurnIdx = pathsAfterFlush.lastIndex(where: { $0.0 == "POST" && $0.1 == "/api/mobile/v1/calls/call1234/turns" }) ?? -1
        try expect(lastContextIdx >= 0 && lastContextIdx < lastTurnIdx, "flushed context precedes the next /turns request")

        await session.close()
        let pathsAfterClose = await server.recordedPaths()
        try expect(pathsAfterClose.contains(where: { $0.0 == "DELETE" && $0.1 == "/api/mobile/v1/calls/call1234" }), "DELETE /calls/{id} recorded on close")
    }

    private static func verifyP1RealBridgeProbeAndVoiceCallWithDictation() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let probe = CallRuntime.makeBridgeProbe(client: client)
        let reachableStatus = await probe(true)
        try expect(reachableStatus.isReachable && reachableStatus.agents.count == 2, "makeBridgeProbe returns real granted agents when paired")
        try expect(reachableStatus.agents.first?.nameKo == "알파 비서", "probe maps Korean agent name")

        await server.setAgentsReachable(false)
        let offlineStatus = await probe(true)
        try expect(offlineStatus == .unreachable, "makeBridgeProbe returns unreachable when Mac offline")
        await server.setAgentsReachable(true)

        let dictation = MockDictationBackend()
        var spoken: [String] = []
        await server.setNextTurnResponse(steered: true, ackText: "39로 바꿀게요.")

        CallAISelectionStore.save(
            CallAISelection(backend: .pcAgent, pcAgentID: "alpha", pcModel: "claude-sonnet-5-6", pcEffort: "low"),
            to: defaults
        )

        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .unreachable,
            bridgeProbe: probe,
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation,
            onBridgeSpeak: { spoken.append($0) }
        )

        try await runtime.startCall()
        try expect(runtime.isPCAgentCallActive && runtime.hasSession, "PC Agent call starts without ChatGPT sign-in")
        try expect(transport.connectCount == 0, "PC Agent call does not touch Skydive transport")
        try expect(dictation.startCount == 1, "continuous dictation starts immediately when PC Agent call connects")

        dictation.triggerAutoFinish()
        try expect(dictation.latestSession?.finishedCount == 1, "autoFinish calls finish() on active dictation session")
        dictation.emit(.final("29 말고 39로 바꿔줘"))
        try await wait { dictation.startCount == 2 && !spoken.isEmpty }

        try expect(dictation.startCount == 2, "continuous dictation restarts after final utterance")
        try expect(spoken == ["39로 바꿀게요."], "immediate ack_text spoken right from /turns response")

        await server.pushSSE([
            "id: 1",
            "event: ack",
            #"data: {"type":"ack","call_id":"call1234","turn_id":"turn1","origin_id":"o1","text":"네"}"#,
            "",
            "id: 2",
            "event: steered",
            #"data: {"type":"steered","call_id":"call1234","turn_id":"turn1","origin_id":"o1","text":"39로 바꿔","ack_text":"39로 바꿀게요."}"#,
            "",
            "id: 3",
            "event: goal",
            #"data: {"type":"goal","call_id":"call1234","turn_id":"turn1","origin_id":"o1","text":"계산기에서 47×39 입력 중"}"#,
            "",
            "id: 4",
            "event: answer",
            #"data: {"call_id":"call1234","turn_id":"turn1","origin_id":"o1","text":"1833입니다.","model":"claude-sonnet-5-6","effort":"low"}"#,
            "",
            ""
        ].joined(separator: "\n"))
        try await wait { spoken.count == 2 && runtime.goalText == "계산기에서 47×39 입력 중" }

        try expect(runtime.goalText == "계산기에서 47×39 입력 중", "SSE goal updates runtime goalText")
        try expect(runtime.liveActivityText == "계산기에서 47×39 입력 중", "SSE goal updates Live Activity text")
        try expect(spoken == ["39로 바꿀게요.", "1833입니다."], "duplicate SSE ack/steered deduplicated, final answer spoken")

        dictation.emit(.partial("멈춰"))
        try await wait { await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count == 1 }
        let stopCount = await server.recordedPaths().filter { $0.0 == "POST" && $0.1 == "/api/mobile/v1/calls/call1234/stop" }.count
        try expect(stopCount == 1, "partial 멈춰 immediately triggers POST /stop without waiting for AI")

        await runtime.stop()
        try expect(!runtime.isPCAgentCallActive && !runtime.hasSession, "stop() cleanly tears down PC Agent call")
        let deleted = await server.recordedPaths().contains { $0.0 == "DELETE" && $0.1 == "/api/mobile/v1/calls/call1234" }
        try expect(deleted, "stop() calls DELETE /api/mobile/v1/calls/{id}")
    }

    #if MOBILE_DESK_DEVICE_CHECK
    private static func verifyDeviceCheckIgnoresDictation() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictation = MockDictationBackend()
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation
        )

        try await runtime.startCall()
        dictation.emit(.partial("멈춰"))
        dictation.emit(.final("29 말고 39로 바꿔줘"))
        try await wait { dictation.startCount == 2 }
        try await Task.sleep(for: .milliseconds(100))
        let heard = await server.recordedPaths().filter { $0.0 == "POST" && ($0.1.hasSuffix("/turns") || $0.1.hasSuffix("/stop")) }
        try expect(heard.isEmpty, "a device check sends nothing that dictation heard")

        let sent = await runtime.sendPCAgentUtterance("47 곱하기 39")
        let turns = await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/turns") }
        try expect(sent && turns.count == 1, "a device check still sends typed text")
        await runtime.stop()
    }

    private static func verifyDeviceCheckReplayPassesThroughOnlyDuringReplay() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ko", forKey: "language")

        final class ReplayDriver: ControlActionDriver, TunnelControlMessenger, @unchecked Sendable {
            @MainActor var actions: [ControlStep] = []
            @MainActor var onExecute: (@MainActor () -> Void)?
            @MainActor init() {}
            func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {}
            func disarm(grantID: UUID) async {}
            func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
                await MainActor.run {
                    actions.append(step)
                    onExecute?()
                }
                return .init(stepID: stepID, outcome: .accepted, reason: nil)
            }
        }
        @MainActor
        final class ReplayShare: ScreenShareSession {
            var callbacks: ScreenShareCapture.Callbacks?
            var layout: ScreenVideoLayout?
            var shade: UInt8 = 20
            func start(_ callbacks: ScreenShareCapture.Callbacks) async throws -> any ScreenShareSession {
                self.callbacks = callbacks
                return self
            }
            func ready(_ layout: ScreenVideoLayout) {
                self.layout = layout
                callbacks?.ready(layout)
            }
            var currentFrameInfo: ScreenFrameInfo? { layout.map { .init(layout: $0, capturedAt: .now) } }
            var currentPicture: ScreenPicture? { .init(cells: Array(repeating: shade, count: 100)) }
            func currentJPEG() -> Data? { Data([1, 2, 3]) }
            func discardFrames() { layout = nil }
            func stop() { discardFrames() }
        }
        final class ReplayVault: SkydiveKeychainBox, @unchecked Sendable {
            private let lock = NSLock()
            private var store = [String: Data]()
            func read(account: String) throws -> Data? { lock.withLock { store[account] } }
            func save(_ data: Data, account: String) { lock.withLock { store[account] = data } }
            func delete(account: String) { lock.withLock { store[account] = nil } }
        }

        let driver = ReplayDriver()
        let share = ReplayShare()
        driver.onExecute = { share.shade &+= 60 }
        let dictation = MockDictationBackend()
        let audio = GatedAudio()
        let skydiveKeychain = ReplayVault()
        let screenControlKeychain = ReplayVault()
        let credentials = ScreenControlCredentials(box: screenControlKeychain)
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let requests = Mutex<[String]>([])
        let scripts = Mutex<[String]>([
            #"{"type":"open_app","app_name":"Calculator"}"#,
            #"{"type":"tap","x":0.5,"y":0.5}"#,
            #"{"type":"answer","text":"완료"}"#,
            #"{"type":"tap","x":0.5,"y":0.5}"#,
            #"{"type":"answer","text":"완료"}"#
        ])
        let runtime = CallRuntime(
            authStore: SkydiveAuthStore(keychain: skydiveKeychain, refresh: { $0 }),
            transport: SpyTransport(),
            keychain: skydiveKeychain,
            screenShareCapture: share.start,
            defaults: defaults,
            isLiveCallSupported: true,
            tunnel: driver,
            controlDriver: driver,
            loadProfile: { CallProfile() },
            loadMemories: { [] },
            dictationBackend: dictation,
            bridgeAudioActivator: audio,
            screenControlCredentials: credentials,
            screenControlSend: { request in
                if request.url?.path == "/v1/models" {
                    return .init(status: 200, data: Data(#"{"models":[{"slug":"mock","visibility":"list"}]}"#.utf8))
                }
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                let input = body["input"] as! [[String: Any]]
                let content = input[0]["content"] as! [[String: String]]
                requests.withLock { $0.append(content[0]["text"]!) }
                let next = scripts.withLock { $0.removeFirst() }
                let text = "{\"commands\":[\(next)]}"
                let part = ["type": "output_text", "text": text]
                let item: [String: Any] = ["type": "message", "content": [part]]
                let result: [String: Any] = ["status": "completed", "output": [item]]
                let data = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": result])
                return .init(status: 200, data: Data("data: ".utf8) + data + Data("\n\n".utf8))
            },
            loadInstalledApps: {
                [InstalledAppEntry(bundleID: "com.apple.calculator", name: "Calculator", path: "/Applications/Calculator.app")]
            },
            earlyAppOpenSettleDelay: .milliseconds(40)
        )
        runtime.deviceCheckReplayLeadIn = .milliseconds(40)
        runtime.deviceCheckReplayWordInterval = .milliseconds(40)
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try await runtime.startCall()
        share.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await wait { dictation.startCount == 1 && runtime.activeBridgeCall?.installedApps.count == 1 }

        dictation.emit(.partial("계산기 열어서"))
        dictation.emit(.final("계산기 열어서 2 곱하기 3 계산해 줘"))
        try await Task.sleep(for: .milliseconds(80))
        try expect(driver.actions.isEmpty && requests.withLock { $0.isEmpty },
                   "ambient microphone speech stays ignored in device-check ScreenControl builds")

        let baselineSent = await runtime.sendText("말하듯 기준: 계산기 열어서 2 곱하기 3 계산해 줘")
        try expect(baselineSent, "baseline replay accepted")
        try await wait { requests.withLock { $0.count == 3 } && runtime.activeBridgeCall?.hasActiveTurn == false }
        let baselineLine = runtime.earlyAppOpenDiagnosticLine ?? ""
        try expect(baselineLine.range(of: #"^E off .*open=\d+ms .*next=\d+ms opens=0$"#, options: .regularExpression) != nil,
                   "baseline diagnostic line records positive open and opens=0: \(baselineLine)")

        driver.actions.removeAll()
        let earlySent = await runtime.sendText("말하듯: 계산기 열어서 2 곱하기 3 계산해 줘")
        try expect(earlySent, "early-open replay accepted")
        try await wait { requests.withLock { $0.count == 5 } && runtime.activeBridgeCall?.hasActiveTurn == false }
        let earlyLine = runtime.earlyAppOpenDiagnosticLine ?? ""
        try expect(earlyLine.range(of: #"^E on .*open=-\d+ms .*next=\d+ms opens=1$"#, options: .regularExpression) != nil,
                   "early-open diagnostic line records negative open and opens=1: \(earlyLine)")

        runtime.activeBridgeCall?.dictationStoppedByError = true
        runtime.activeBridgeCall?.installedApps = []
        runtime.activeBridgeCall?.earlyOpenSession = nil
        runtime.activeBridgeCall?.earlyOpenRule = nil
        scripts.withLock {
            $0.append(#"{"type":"tap","x":0.5,"y":0.5}"#)
            $0.append(#"{"type":"answer","text":"완료"}"#)
        }
        driver.actions.removeAll()
        let recoveredSent = await runtime.sendText("말하듯: 계산기 열어서 4 곱하기 5 계산해 줘")
        try expect(recoveredSent, "replay still runs when live dictation stopped by error and preloads apps first")
        try await wait { requests.withLock { $0.count == 7 } && runtime.activeBridgeCall?.hasActiveTurn == false }
        let recoveredLine = runtime.earlyAppOpenDiagnosticLine ?? ""
        try expect(recoveredLine.range(of: #"^E on .*open=-\d+ms .*next=\d+ms opens=1$"#, options: .regularExpression) != nil,
                   "recovered replay still opens early and logs opens=1: \(recoveredLine)")
        runtime.activeBridgeCall?.dictationStoppedByError = false

        let beforeAmbient = requests.withLock { $0.count }
        driver.actions.removeAll()
        dictation.emit(.partial("계산기 열어서"))
        dictation.emit(.final("계산기 열어서 4 곱하기 5"))
        try await Task.sleep(for: .milliseconds(80))
        try expect(driver.actions.isEmpty && requests.withLock { $0.count == beforeAmbient },
                   "ambient speech is ignored again after replay finishes")

        await runtime.stop()
    }
    #endif

    private static func verifyInterimProgressIsSpokenOnce(korean: Bool) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(korean ? "ko" : "en", forKey: "language")
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictation = MockDictationBackend()
        var spoken: [String] = []
        let progress = korean ? "잠시만요, 처리하고 있어요." : "One moment, I’m working on it."
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation,
            onBridgeSpeak: { spoken.append($0) }
        )
        func push(_ id: Int, _ name: String, turn: String, text: String = "") async {
            await server.pushSSE([
                "id: \(id)", "event: \(name)",
                #"data: {"call_id":"call1234","turn_id":"\#(turn)","origin_id":"o-\#(turn)","text":"\#(text)"}"#, "", ""
            ].joined(separator: "\n"))
        }

        try await runtime.startCall()
        await push(1, "ack", turn: "t1", text: "네")
        await push(2, "interim", turn: "t1")
        await push(3, "interim", turn: "t1")
        await push(4, "answer", turn: "t1", text: "첫 답")
        try await wait { spoken.last == "첫 답" }
        try expect(spoken == ["네", progress, "첫 답"], "interim is spoken once in the app language before the answer")

        await push(5, "interim", turn: "t2")
        await push(6, "ack", turn: "t3", text: "네")
        try await wait { spoken.count == 4 }
        try expect(spoken.last == "네", "interim after the answer stays silent")

        runtime.bridgeSpeechPlaybackDidFinish()
        dictation.emit(.partial("그리고 내일 날씨도"))
        await push(7, "interim", turn: "t3")
        await push(8, "answer", turn: "t3", text: "둘째 답")
        try await wait { spoken.last == "둘째 답" }
        try expect(spoken.filter { $0 == progress }.count == 1, "interim stays silent while the user is talking")

        await push(9, "ack", turn: "t4", text: "네")
        await push(10, "stopped", turn: "t4")
        await push(11, "interim", turn: "t4")
        await push(12, "ack", turn: "t5", text: "네")
        try await wait { spoken.count == 7 }
        try expect(spoken.filter { $0 == progress }.count == 1, "interim stays silent after a stop")
        await runtime.stop()
    }

    private static func verifyP1StartScreenShareRoutesIntoPCAgentNeverSilent() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let capture = SpyScreenShare()
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            screenShare: capture
        )

        try expect(runtime.canStartScreenShare, "screenShare button enabled for PC Agent even without ChatGPT sign-in")
        await runtime.startScreenShare()
        try expect(runtime.isPCAgentCallActive && runtime.hasSession, "startScreenShare routes directly into BridgeCallSession")
        try expect(capture.startCount == 0, "zero screen-share picker opened for PC Agent call")
        await runtime.stop()

        await server.setFailStartCall(true)
        await runtime.startScreenShare()
        try expect(!runtime.isPCAgentCallActive, "failed bridge start does not enter live state")
        try expect(
            runtime.setupNotice == CallIntentError.pcBridgeUnreachable.message,
            "startScreenShare sets explicit setupNotice when bridge call fails (never silently returns)"
        )
    }

    private static func verifyP1SelectionPersistsDuringActiveCall() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let capture = SpyScreenShare()
        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: true,
            bridgeStatus: .unreachable,
            screenShare: capture
        )

        try await runtime.startCall()
        if let connID = runtime.connectionID {
            runtime.coordinator.connected(connectionID: connID)
            runtime.publish()
        }
        try expect(runtime.hasSession && !runtime.canConfigure, "ChatGPT call is active so canConfigure is false")
        try expect(transport.connectCount == 1, "ChatGPT call connected")

        let nextPC = CallAISelection(backend: .pcAgent, pcAgentID: "alpha", pcModel: "claude-opus-5-6", pcEffort: "high")
        runtime.updateCallAISelection(nextPC)
        try expect(runtime.callAISelection == nextPC, "updateCallAISelection succeeds even while a call is running")
        try expect(CallAISelectionStore.load(from: defaults) == nextPC, "selection persists to UserDefaults during active call")

        await runtime.startScreenShare(capture: { try await capture.start($0) })
        try expect(capture.startCount == 1, "live ChatGPT session can still upgrade to screen share because !hasSession guards PC routing")

        await runtime.stop()
        try expect(!runtime.hasSession, "call stopped")

        do {
            try await runtime.startCall()
            throw CheckFailure(message: "next call should use newly persisted pcAgent selection", line: #line)
        } catch CallRuntime.Failure.pcBridgeUnreachable {}
    }

    private static func verifyRuntimeAndControlCenterUnreachableNeverFallsBack() async throws {
        let (defaults, suite) = try makeDefaults()
        defer {
            CallIntentBus.shared.clear()
            defaults.removePersistentDomain(forName: suite)
        }

        let pcSelection = CallAISelection(backend: .pcAgent, pcAgentID: "alpha")
        CallAISelectionStore.save(pcSelection, to: defaults)

        let capture = SpyScreenShare()
        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: true,
            bridgeStatus: .unreachable,
            screenShare: capture,
            registerIntents: true
        )

        try expect(runtime.callAISelection == pcSelection, "CallRuntime loads persisted pcAgent selection")

        do {
            try await runtime.startCall()
            throw CheckFailure(message: "expected CallRuntime.Failure.pcBridgeUnreachable", line: #line)
        } catch CallRuntime.Failure.pcBridgeUnreachable {}
        try expect(transport.connectCount == 0, "startCall never silently falls back to ChatGPT when bridge unreachable")

        await runtime.startScreenShare()
        try expect(capture.startCount == 0, "startScreenShare never silently starts ChatGPT when bridge unreachable")
        try expect(
            runtime.setupNotice == CallIntentError.pcBridgeUnreachable.message,
            "startScreenShare sets exact Korean unreachable notice"
        )

        runtime.clearSetupNotice()
        do {
            _ = try await CallIntentBus.shared.toggleCall(includeScreenShare: true)
            throw CheckFailure(message: "expected CallIntentError.pcBridgeUnreachable from ToggleCallIntent", line: #line)
        } catch CallIntentError.pcBridgeUnreachable {}

        try expect(transport.connectCount == 0 && capture.startCount == 0,
                   "Control Center toggleCall never silently falls back to ChatGPT")
        try expect(runtime.pendingSetupDestination == .callAISelector,
                   "Control Center unreachable error routes setup to callAISelector")
        try expect(
            DiagnosticErrorCode.forCallError(CallRuntime.Failure.pcBridgeUnreachable) == .pcBridgeUnreachable,
            "pcBridgeUnreachable maps to MD-NET-03"
        )
    }

    private static func verifyExplicitSwitchAndPCAgentNotSelected() async throws {
        let (defaults, suite) = try makeDefaults()
        defer {
            CallIntentBus.shared.clear()
            defaults.removePersistentDomain(forName: suite)
        }

        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: nil), to: defaults)
        let agents = [BridgeAgent(id: "alpha", name: "Alpha Assistant")]
        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: true,
            bridgeStatus: .reachable(agents: agents),
            registerIntents: true
        )

        do {
            _ = try await CallIntentBus.shared.toggleCall(includeScreenShare: false)
            throw CheckFailure(message: "expected CallIntentError.pcAgentNotSelected", line: #line)
        } catch CallIntentError.pcAgentNotSelected {}
        try expect(transport.connectCount == 0, "missing agent ID never falls back to ChatGPT")

        runtime.switchToChatGPTDirect()
        try expect(runtime.callAISelection.backend == .chatgptDirect, "explicit switch updates runtime selection")
        try expect(runtime.setupNotice == nil, "explicit switch clears pcAgentNotSelected setupNotice")
        try expect(CallAISelectionStore.load(from: defaults).backend == .chatgptDirect, "explicit switch persists")

        try await runtime.startCall()
        try expect(transport.connectCount == 1 && transport.lastRoute == .skydive,
                   "after explicit switch to ChatGPT, startCall connects via skydive")
    }

    private static func verifyP0ScreenShareBlockedDuringActivePCAgentCall() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let capture = SpyScreenShare()
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: true,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            screenShare: capture
        )

        try await runtime.startCall()
        try expect(runtime.isPCAgentCallActive, "PC Agent call is active")
        try expect(!runtime.canStartScreenShare, "canStartScreenShare must be false while PC Agent call is active")

        await runtime.startScreenShare()
        try expect(capture.startCount == 0, "startScreenShare must not open ReplayKit while PC Agent call is active")
        try expect(transport.connectCount == 0, "startScreenShare must not enter Skydive while PC Agent call is active")

        do {
            try await runtime.startCall()
            throw CheckFailure(message: "startCall must throw busy during active PC Agent call", line: #line)
        } catch CallRuntime.Failure.busy {}

        do {
            try await runtime.startCall(computerVideoSize: (390, 844))
            throw CheckFailure(message: "startCall(computerVideoSize:) must throw busy during active PC Agent call", line: #line)
        } catch CallRuntime.Failure.busy {}

        try expect(transport.connectCount == 0 && capture.startCount == 0, "Skydive and ReplayKit remain untouched")
        await runtime.stop()
    }

    private static func verifyP0EchoBargeInFilterDuringPCAgentCall() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictation = MockDictationBackend()
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation
        )

        try await runtime.startCall()
        await server.pushSSE([
            "id: 1",
            "event: answer",
            #"data: {"call_id":"call1234","turn_id":"t1","origin_id":"o1","text":"계산기에서 결과를 확인했습니다."}"#,
            "",
            ""
        ].joined(separator: "\n"))
        try await wait { runtime.inkText?.contains("결과를 확인했습니다") == true }

        dictation.emit(.final("계산기에서 결과를 확인했습니다"))
        try await Task.sleep(for: .milliseconds(40))
        let turnsAfterEcho = await server.recordedTurnTexts()
        try expect(turnsAfterEcho.isEmpty, "speakerphone echo of agent answer is dropped")

        dictation.emit(.final("네"))
        try await Task.sleep(for: .milliseconds(40))
        let turnsAfterNoise = await server.recordedTurnTexts()
        try expect(turnsAfterNoise.isEmpty, "single-syllable noise is dropped while agent is speaking")

        dictation.emit(.final("아니 39로 바꿔줘"))
        try await wait { await server.recordedTurnTexts().count == 1 }
        let turnsAfterBargeIn = await server.recordedTurnTexts()
        try expect(turnsAfterBargeIn == ["아니 39로 바꿔줘"], "real user barge-in while speaking is accepted")

        await server.pushSSE([
            "id: 2",
            "event: answer",
            #"data: {"call_id":"call1234","turn_id":"t2","origin_id":"o2","text":"바꿨습니다."}"#,
            "",
            ""
        ].joined(separator: "\n"))
        try await wait { runtime.inkText?.contains("바꿨습니다") == true }

        runtime.bridgeSpeechPlaybackDidFinish()
        dictation.emit(.final("네"))
        try await wait { await server.recordedTurnTexts().count == 2 }
        let turnsAfterIdleYes = await server.recordedTurnTexts()
        try expect(turnsAfterIdleYes == ["아니 39로 바꿔줘", "네"], "real user 네 while idle is never dropped")

        await runtime.stop()
    }

    private static func verifyTaskAnnouncementIsNotHeardAsRequest(language: String, request: String, yes: String) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(language, forKey: "language")
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults, signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { try await server.openSSE($0) })
            },
            dictationBackend: dictation, onBridgeSpeak: { spoken.append($0) }
        )
        func announce(_ id: String, kind: String = "completed") {
            runtime.handleIncomingTaskEvent(BridgeTaskFinishedEvent(
                eventID: "notifier:\(id)", source: "notifier", kind: kind, agentID: "beta", agentName: "Beta",
                title: "", summary: language == "ko" ? "주간 보고서 \(id) 정리를 마쳤어요." : "The weekly report \(id) is ready now."
            ))
        }
        func heard(_ text: String) async throws -> [String] {
            dictation.emit(.final(text))
            try await Task.sleep(for: .milliseconds(40))
            return await server.recordedTurnTexts()
        }
        try await runtime.startCall()
        var requests: [String] = []

        for kind in ["completed", "failed", "decision"] {
            announce(kind, kind: kind)
            let sentence = spoken.last ?? ""
            try expect(sentence.contains(kind), "the \(kind) announcement is spoken: \(spoken)")
            dictation.emit(.partial(sentence))
            try expect(runtime.activeBridgeCall?.heardSpeechInCycle == false, "a partial echo does not count as the owner talking")
            let during = try await heard(sentence)
            try expect(during == requests, "the \(kind) announcement is not sent as a request: \(during)")
            runtime.bridgeSpeechPlaybackDidFinish()
            let after = try await heard(sentence)
            try expect(after == requests, "the \(kind) announcement recognized after it ends is not sent: \(after)")
        }

        runtime.failCurrentTask(reason: language == "ko" ? "로그인이 풀렸습니다" : "The login has expired")
        let failure = try await heard(spoken.last ?? "")
        try expect(failure == requests && spoken.count == 4, "a spoken task failure is not sent as a request: \(failure)")
        runtime.bridgeSpeechPlaybackDidFinish()
        _ = try await heard("")

        announce("first")
        announce("second")
        try expect(spoken.count == 5, "the second announcement waits for the first")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.count == 6, "the second announcement follows the first")
        let joined = try await heard(spoken.suffix(2).joined(separator: " "))
        try expect(joined == requests, "two announcements heard together are not sent: \(joined)")

        requests.append(request)
        let bargeIn = try await heard(request)
        try expect(bargeIn == requests, "a request during an announcement is sent once: \(bargeIn)")
        try expect(runtime.activeBridgeCall?.isSpeaking == true, "the announcement is not cut and started over")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.count == 6, "nothing is announced twice")

        for text in [request, yes, (spoken.last ?? "") + " " + request] {
            _ = try await heard("")
            announce("after\(requests.count)")
            runtime.bridgeSpeechPlaybackDidFinish()
            let said = text == request || text == yes ? text : (spoken.last ?? "") + " " + request
            requests.append(said)
            let sent = try await heard(said)
            try expect(sent == requests, "a request right after an announcement is sent: \(sent)")
        }
        await server.pushSSE("id: 1\nevent: answer\ndata: {\"call_id\":\"call1234\",\"turn_id\":\"turn1\",\"origin_id\":null,\"text\":\"\"}\n\n")
        try await wait { runtime.activeBridgeCall?.awaitingAnswer == false }

        _ = try await heard("")
        announce("last")
        let (sentence, count) = (spoken.last ?? "", spoken.count)
        dictation.emit(.partial(sentence))
        await server.pushSSE("id: 2\nevent: answer\ndata: {\"call_id\":\"call1234\",\"turn_id\":null,\"origin_id\":null,\"text\":\"Alpha result\"}\n\n")
        try await wait { spoken.count > count }
        let late = try await heard(sentence + " Alpha result")
        try expect(late == requests, "an announcement and a result heard together are not sent: \(late)")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(Array(spoken.dropFirst(count)) == ["Alpha result"], "a result that arrives during an announcement is spoken once: \(spoken)")
        await runtime.stop()
    }

    private static func verifyRemoteEndAndStreamGrantHandling() async throws {
        for reason in ["server_shutdown", "grant_revoked", "call_deleted"] {
            let (defaults, suite) = try makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let server = MockBridgeServer()
            let (client, tempDir) = try await makePairedClient(server: server)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            var spoken: [String] = []
            CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

            let (runtime, _) = try await makeRuntime(
                defaults: defaults,
                signedIn: false,
                bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
                bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
                bridgeCallSessionFactory: {
                    BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                        try await server.openSSE(req)
                    })
                },
                onBridgeSpeak: { spoken.append($0) }
            )

            try await runtime.startCall()
            try expect(runtime.isPCAgentCallActive, "call active before \(reason)")

            await server.pushSSE([
                "id: 1",
                "event: stopped",
                #"data: {"call_id":"call1234","reason":"\#(reason)"}"#,
                "",
                ""
            ].joined(separator: "\n"))
            try await wait { !runtime.hasSession && !spoken.isEmpty }

            try expect(!runtime.isPCAgentCallActive && !runtime.hasSession, "\(reason) ends PC call")
            try expect(runtime.state == .ended(.remoteEnded), "\(reason) sets state to ended(.remoteEnded)")
            try expect(runtime.setupNotice != nil && !spoken.isEmpty, "\(reason) displays and speaks end notice")
            if reason == "server_shutdown" || reason == "grant_revoked" {
                try expect(runtime.pcBridgeStatus == .unreachable, "\(reason) marks bridge unreachable")
            }
        }

        for status in [401, 403, 404] {
            let (defaults, suite) = try makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let server = MockBridgeServer()
            await server.setSSEStatusOverride(status)
            let (client, tempDir) = try await makePairedClient(server: server)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            var spoken: [String] = []
            CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

            let (runtime, _) = try await makeRuntime(
                defaults: defaults,
                signedIn: false,
                bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
                bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
                bridgeCallSessionFactory: {
                    BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                        try await server.openSSE(req)
                    })
                },
                onBridgeSpeak: { spoken.append($0) }
            )

            try await runtime.startCall()
            try await wait { !runtime.hasSession && !spoken.isEmpty }

            try expect(!runtime.isPCAgentCallActive && runtime.state == .ended(.remoteEnded), "SSE \(status) terminates active PC call")
            try expect(runtime.setupNotice != nil && !spoken.isEmpty, "SSE \(status) displays and speaks end notice")
            let version = await client.cachedSnapshot().grantVersion
            try expect(version == (status == 401 ? nil : "grant-v1"), "only SSE 401 clears the grant (received \(status))")
        }
    }

    private static func verifyP1StopRetryAndDeleteFailureSurfaced() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var spoken: [String] = []
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            onBridgeSpeak: { spoken.append($0) }
        )

        try await runtime.startCall()
        await server.setFailStopCount(2)
        let failedStop = await runtime.stopPCAgentCurrentTurn()
        try expect(!failedStop, "stop returns false when both initial and retry /stop fail")
        try expect(runtime.goalText != "중지됨" && runtime.goalText != "Stopped", "must not show 중지됨 when /stop fails")
        try expect(runtime.setupNotice != nil && !spoken.isEmpty, "surfaces visual and spoken error on /stop failure")
        let stopCallsAfterFail = await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count
        try expect(stopCallsAfterFail == 2, "/stop retried once before failing")

        await server.setFailStopCount(1)
        let recoveredStop = await runtime.stopPCAgentCurrentTurn()
        try expect(recoveredStop, "/stop succeeds on single retry")
        try expect(runtime.goalText == "중지됨" || runtime.goalText == "Stopped", "shows 중지됨 only after /stop succeeds")

        await server.setFailDeleteStatus(500)
        await runtime.stop()
        try expect(!runtime.isPCAgentCallActive, "call ends even if DELETE fails")
        try expect(runtime.setupNotice != nil, "DELETE failure is surfaced instead of swallowed")
    }

    private static func verifyP1SilentFailuresSurfacedAndBoundedDictationRetry() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictation = MockDictationBackend()
        var spoken: [String] = []
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation,
            onBridgeSpeak: { spoken.append($0) },
            bridgeDictationRetryDelays: [.milliseconds(10), .milliseconds(10)]
        )

        try await runtime.startCall()

        await server.setFailTurnsCount(1)
        let sent = await runtime.sendPCAgentUtterance("알람 맞춰줘")
        try expect(!sent, "utterance send failure returns false")
        try expect(runtime.failedBridgeUtterance == "알람 맞춰줘", "unsent utterance preserved for retry")
        try expect(runtime.setupNotice != nil && !spoken.isEmpty, "utterance send failure surfaced visually and spoken")

        let retried = await runtime.retryFailedPCAgentUtterance()
        try expect(retried, "retryFailedPCAgentUtterance succeeds")
        try expect(runtime.failedBridgeUtterance == nil, "failedBridgeUtterance cleared after retry succeeds")
        let originIDs = await server.recordedTurnOriginIDs()
        try expect(originIDs.count == 2 && originIDs[0] == originIDs[1], "retry preserves origin_id for idempotency")

        let spokenBeforeError = spoken.count
        await server.pushSSE([
            "id: 1",
            "event: error",
            #"data: {"call_id":"call1234","error":"runner crashed"}"#,
            "",
            ""
        ].joined(separator: "\n"))
        try await wait { spoken.count > spokenBeforeError }
        try expect(runtime.inkText?.contains("runner crashed") == true, "bridge server error surfaced visually")
        try expect(spoken.count > spokenBeforeError && spoken.last?.contains("runner crashed") == true, "bridge server error spoken")

        let spokenBeforeDictFail = spoken.count
        dictation.emit(.failure)
        try await wait { dictation.startCount == 2 }
        dictation.emit(.failure)
        try await wait { dictation.startCount == 3 }
        dictation.emit(.failure)
        try await wait { spoken.count > spokenBeforeDictFail && runtime.setupNotice != nil }
        try await Task.sleep(for: .milliseconds(30))
        try expect(dictation.startCount == 3, "dictation stops retrying after bounded failures (1 initial + 2 retries)")
        try expect(spoken.count > spokenBeforeDictFail && runtime.setupNotice != nil, "dictation stop surfaces visual and spoken error")
        await runtime.stop()

        let legacyDictation = MockDictationBackend(kind: .appleLegacySpeech)
        var legacySpoken: [String] = []
        let (legacyRuntime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: legacyDictation,
            onBridgeSpeak: { legacySpoken.append($0) },
            bridgeSpeechPermission: { false }
        )
        try await legacyRuntime.startCall()
        try expect(legacyDictation.startCount == 0, "denied legacy speech permission does not start or spin dictation")
        try expect(legacyRuntime.setupNotice != nil && !legacySpoken.isEmpty, "denied legacy speech permission surfaces visual and spoken error")
        await legacyRuntime.stop()
    }

    private static func verifyP1PartialStopAndIdleStopPhrases() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dictation = MockDictationBackend()
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation
        )

        try await runtime.startCall()

        dictation.emit(.final("취소해줘"))
        try await wait { await server.recordedTurnTexts().count == 1 }
        let turnsAfterIdle1 = await server.recordedTurnTexts()
        try expect(turnsAfterIdle1 == ["취소해줘"], "idle 취소해줘 forwarded to /turns")
        let stopsAfterIdle1 = await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count
        try expect(stopsAfterIdle1 == 0, "idle 취소해줘 does not hit /stop")

        await server.pushSSE([
            "id: 1",
            "event: answer",
            #"data: {"call_id":"call1234","turn_id":"t1","origin_id":"o1","text":"완료했습니다."}"#,
            "",
            ""
        ].joined(separator: "\n"))
        try await wait { runtime.inkText?.contains("완료했습니다") == true }
        runtime.bridgeSpeechPlaybackDidFinish()

        dictation.emit(.final("하지 마"))
        try await wait { await server.recordedTurnTexts().count == 2 }
        let turnsAfterIdle2 = await server.recordedTurnTexts()
        try expect(turnsAfterIdle2 == ["취소해줘", "하지 마"], "idle 하지 마 forwarded to /turns")

        let activeDictationSession = dictation.latestSession
        dictation.emit(.partial("취소"))
        try await wait { await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count == 1 }
        try expect(activeDictationSession?.cancelledCount == 0, "partial 취소 must NOT cancel dictation session")
        let stopsAfterPartial = await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count
        try expect(stopsAfterPartial == 1, "partial 취소 during active turn sends /stop immediately")

        dictation.emit(.final("취소 버튼 눌러줘"))
        try await wait { await server.recordedTurnTexts().count == 3 }
        let turnsAfterNonStopFinal = await server.recordedTurnTexts()
        try expect(
            turnsAfterNonStopFinal == ["취소해줘", "하지 마", "취소 버튼 눌러줘"],
            "non-stop final sentence after partial stop is still forwarded to /turns"
        )

        dictation.emit(.partial("멈춰"))
        try await wait { await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count == 2 }
        dictation.emit(.final("멈춰"))
        try await Task.sleep(for: .milliseconds(50))
        let stopsAfterRealStop = await server.recordedPaths().filter { $0.0 == "POST" && $0.1.hasSuffix("/stop") }.count
        try expect(stopsAfterRealStop == 2, "final 멈춰 after partial 멈춰 does not send duplicate /stop")
        let turnsAfterRealStop = await server.recordedTurnTexts()
        try expect(
            turnsAfterRealStop == ["취소해줘", "하지 마", "취소 버튼 눌러줘"],
            "final 멈춰 after partial 멈춰 is not forwarded to /turns"
        )

        await runtime.stop()
    }

    private static func verifyP1MemoryLoadingProfileErrorAnd400NotUnreachable() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let memoryNote = CallInstructionAssembler.MemoryNote(text: "좋아하는 커피는 아메리카노", approved: true, topic: "취향")
        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            loadContext: nil,
            loadProfile: { CallProfile(systemPrompt: "짧게 대답해 주세요.") },
            loadMemories: { [memoryNote] }
        )

        try await runtime.startCall()
        let packetSent = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls", key: "call_instruction_packet") ?? ""
        try expect(packetSent.contains("좋아하는 커피는 아메리카노"), "approved memory is loaded into call_instruction_packet")
        try expect(packetSent.contains("짧게 대답해 주세요."), "profile prompt is included in call_instruction_packet")
        try expect(runtime.injectedMemoryState == .loaded(1) && runtime.injectedMemories.count == 1, "injectedMemories reflects loaded memories")
        await runtime.stop()

        await server.setStartCallStatusOverride(400)
        do {
            try await runtime.startCall()
            throw CheckFailure(message: "expected Failure.unavailable on HTTP 400", line: #line)
        } catch CallRuntime.Failure.unavailable {}
        try expect(runtime.pcBridgeStatus.isReachable, "HTTP 400 must not mark Mac bridge unreachable")

        await runtime.startScreenShare()
        try expect(
            runtime.setupNotice != CallIntentError.pcBridgeUnreachable.message && runtime.setupNotice == CallIntentError.failed.message,
            "HTTP 400 via startScreenShare must not show unreachable notice"
        )
        await server.setStartCallStatusOverride(nil)

        let hugePrompt = String(repeating: "가", count: 7_000)
        let (largePacketRuntime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            loadContext: nil,
            loadProfile: { CallProfile(systemPrompt: hugePrompt) },
            loadMemories: { [] }
        )

        try await largePacketRuntime.startCall()
        let largePacketSent = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls", key: "call_instruction_packet") ?? ""
        try expect(largePacketSent.utf8.count > 16 * 1024, ">16KB instruction packet is sent intact without truncation")
        await largePacketRuntime.stop()

        let invalidProfile = CallProfile(skills: [.init(title: " ", steps: "a", enabled: true)])
        let (invalidProfileRuntime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            loadContext: nil,
            loadProfile: { invalidProfile },
            loadMemories: { [] }
        )

        do {
            try await invalidProfileRuntime.startCall()
            throw CheckFailure(message: "expected CallProfileError.invalidSkill instead of dropping instructions", line: #line)
        } catch CallProfileError.invalidSkill {}

        await invalidProfileRuntime.startScreenShare()
        try expect(
            invalidProfileRuntime.setupNotice != nil && invalidProfileRuntime.setupNotice != CallIntentError.pcBridgeUnreachable.message,
            "profile validation error surfaces specific notice instead of unreachable"
        )
    }

    private static func verifyP1ControlCenterStartsPCAgentWhenAccountRestoreFails() async throws {
        let (defaults, suite) = try makeDefaults()
        defer {
            CallIntentBus.shared.clear()
            defaults.removePersistentDomain(forName: suite)
        }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)

        let (runtime, transport) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            failKeychainRead: true,
            skipRestoreAccount: true,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            registerIntents: true
        )

        let outcome = try await CallIntentBus.shared.toggleCall(includeScreenShare: true)
        try expect(outcome == .startedVoiceOnly, "Control Center starts PC Agent call even when ChatGPT keychain restore would fail")
        try expect(runtime.isPCAgentCallActive && !runtime.isSignedIn, "PC Agent call active without ChatGPT sign-in")
        try expect(transport.connectCount == 0, "Skydive transport untouched")
        await runtime.stop()
    }

    private static func verifyInterruptionKeepsAgentWork(routeLost: Bool) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()
        let audio = GatedAudio()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation,
            onBridgeSpeak: { spoken.append($0) },
            bridgeAudioActivator: audio
        )
        func count(_ method: String, _ suffix: String) async -> Int {
            await server.recordedPaths().filter { $0.0 == method && $0.1.hasSuffix(suffix) }.count
        }
        func answer(_ seq: Int, _ text: String, turn: String) -> String {
            "id: \(seq)\nevent: answer\ndata: {\"call_id\":\"call1234\",\"turn_id\":\(turn),\"origin_id\":null,\"text\":\"\(text)\"}\n\n"
        }
        try await runtime.startCall()
        let id = runtime.connectionID!
        _ = await runtime.sendText("빌드 돌려줘")
        let microphone = dictation.latestSession
        await audio.setOpen(false)

        let interruption = Task { await runtime.interrupted(connectionID: id, routeLost: routeLost) }
        try await wait { microphone?.cancelledCount == 1 }
        if !routeLost { await interruption.value }
        let deleted = await count("DELETE", "/calls/call1234")
        try expect(deleted == 0, "the interruption does not delete the call on the Mac")
        try expect(runtime.isPCAgentCallActive && runtime.connectionID == id, "the same call stays")
        try expect(runtime.isReconnecting && dictation.startCount == 1, "the microphone stays off and the screen says so")
        spoken.removeAll()

        await server.closeSSE()
        await server.pushSSE(answer(1, "백그라운드 작업이 끝났어요.", turn: "null"))
        await server.pushSSE(answer(2, "빌드가 끝났어요.", turn: "\"turn1\""))
        await server.pushSSE("id: 3\nevent: interim\ndata: {\"call_id\":\"call1234\",\"turn_id\":\"turn2\",\"origin_id\":null}\n\n")
        try await wait { runtime.inkText == "빌드가 끝났어요." }
        try expect(spoken.isEmpty, "nothing is spoken during the interruption")

        await audio.setOpen(true)
        if routeLost { await interruption.value } else { try await runtime.startCall(resume: true) }
        try expect(!runtime.isReconnecting && dictation.startCount == 2, "the microphone is back")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken == ["백그라운드 작업이 끝났어요.", "빌드가 끝났어요."], "each result is spoken once: \(spoken)")
        runtime.bridgeSpeechPlaybackDidFinish()
        runtime.enteredForeground()
        try await Task.sleep(for: .milliseconds(30))
        try expect(spoken.count == 2, "returning to the app does not repeat a result")

        _ = await runtime.sendText("다음 일 해줘")
        let starts = await count("POST", "/calls")
        let turns = await count("POST", "/calls/call1234/turns")
        try expect(starts == 1 && turns == 2, "the next request goes to the same conversation")

        await runtime.interrupted(connectionID: id, routeLost: false)
        await runtime.stop()
        let ended = await count("DELETE", "/calls/call1234")
        try expect(ended == 1 && !runtime.hasSession, "ending the call during an interruption stops the work")
    }

    private static func verifyInterruptionEdges() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()
        let audio = GatedAudio()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults, signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { try await server.openSSE($0) })
            },
            dictationBackend: dictation, onBridgeSpeak: { spoken.append($0) }, bridgeAudioActivator: audio
        )
        func push(_ seq: Int, _ text: String) async {
            await server.pushSSE("id: \(seq)\nevent: answer\ndata: {\"call_id\":\"call1234\",\"turn_id\":\"t\(seq)\",\"origin_id\":null,\"text\":\"\(text)\"}\n\n")
        }
        try await runtime.startCall()
        let id = runtime.connectionID!
        await push(1, "첫 결과")
        try await wait { spoken == ["첫 결과"] }
        await runtime.interrupted(connectionID: id, routeLost: false)
        runtime.bridgeSpeechPlaybackDidFinish(finished: false)
        _ = await runtime.resumeBridgeAudio()
        try expect(spoken == ["첫 결과", "첫 결과"], "a result cut by a phone call is read again")
        await push(2, "둘째 결과")
        try await wait { runtime.inkText == "둘째 결과" }
        try expect(spoken.count == 2, "a new result waits for the one being read")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.last == "둘째 결과", "the waiting result is read next")
        await runtime.interrupted(connectionID: id, routeLost: false)
        await server.pushSSE("id: 3\nevent: error\ndata: {\"call_id\":\"call1234\",\"turn_id\":\"t3\",\"origin_id\":null,\"error\":\"실패\"}\n\n")
        try await wait { runtime.inkText?.contains("실패") == true }
        _ = await runtime.stopPCAgentCurrentTurn()
        _ = await runtime.resumeBridgeAudio()
        try expect(Array(spoken.dropFirst(3)) == ["둘째 결과"], "only the result that was cut is read again: \(spoken)")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.count == 5 && spoken.last?.contains("실패") == true, "an error during the pause is read, also after a stop")
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.count == 5, "nothing is left to read")

        for _ in 0..<2 {
            let starts = dictation.startCount
            dictation.emit(.failure)
            try await wait { dictation.startCount > starts }
        }
        dictation.emit(.failure)
        try expect(spoken.count == 6, "speech recognition gives up after the retries")
        runtime.bridgeSpeechPlaybackDidFinish()
        let starts = dictation.startCount
        await runtime.interrupted(connectionID: id, routeLost: false)
        _ = await runtime.resumeBridgeAudio()
        try expect(dictation.startCount == starts + 1, "the microphone comes back after speech recognition failed")

        await audio.setOpen(false)
        let before = await audio.activations
        let unplugged = Task { await runtime.interrupted(connectionID: id, routeLost: true) }
        try await wait { await audio.activations == before + 1 }
        await runtime.interrupted(connectionID: id, routeLost: false)
        await audio.setOpen(true)
        await unplugged.value
        try expect(runtime.isCallAudioPaused, "a phone call right after unplugging keeps the pause")
        await runtime.interrupted(connectionID: id, routeLost: true)
        try expect(runtime.isCallAudioPaused, "unplugging during a phone call keeps the pause")

        await audio.setFailing(true)
        do {
            try await runtime.startCall(resume: true)
            throw CheckFailure(message: "expected a failed resume", line: #line)
        } catch CallRuntime.Failure.unavailable {}
        try expect(runtime.isCallAudioPaused && runtime.isPCAgentCallActive, "a failed resume keeps the call")
        await audio.setFailing(false)
        let (ended, other) = (runtime.hasSession, spoken.count)
        runtime.handleIncomingTaskEvent(BridgeTaskFinishedEvent(
            eventID: "notifier:e1", source: "notifier", kind: "completed", agentID: "beta", agentName: "Beta", title: "정리", summary: "끝"))
        try await Task.sleep(for: .milliseconds(30))
        try expect(ended && spoken.count == other, "another task is not announced during the pause")
        try await runtime.startCall(resume: true)
        try await wait { spoken.count == other + 1 }
        try expect(spoken.count == other + 1, "another task is announced after the pause")
        await runtime.stop()
    }

    private static func verifyCallNamesOnlyAChosenChannel() async throws {
        let channels = ["1001", "1002"].map { BridgeAgentChannel(id: $0, name: $0, provider: "claude") }
        for (agent, channel, sent) in [
            ("alpha", "1002", "1002"), ("alpha", "1001", nil), ("alpha", nil, nil), ("beta", "1002", nil), ("alpha", "9999", nil)
        ] as [(String, String?, String?)] {
            let server = MockBridgeServer()
            let (client, tempDir) = try await makePairedClient(server: server)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            try await client.store.update { state in
                state.agents = [BridgeAgent(id: "alpha", name: "Alpha", channels: channels)]
                state.selectedAgentID = agent
                state.selectedChannelID = channel
            }
            let session = BridgeCallSession(client: client, openStream: { try await server.openSSE($0) })
            _ = try await session.start(agentID: "alpha")
            let named = await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls", key: "channel_id")
            try expect(named == sent, "\(agent) \(channel ?? "no channel") sends \(sent ?? "no channel")")
            _ = await session.close()
        }
    }

    private static func verifyHandedOverWorkDuringACall() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults, signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { try await server.openSSE($0) })
            },
            dictationBackend: dictation, onBridgeSpeak: { spoken.append($0) }
        )
        var seq = 0
        func push(_ event: String, _ text: String, turn: String? = nil) async {
            seq += 1
            let id = turn.map { "\"\($0)\"" } ?? "null"
            await server.pushSSE("id: \(seq)\nevent: \(event)\ndata: {\"call_id\":\"call1234\",\"turn_id\":\(id),\"origin_id\":\(id),\"text\":\"\(text)\"}\n\n")
        }
        func stopCount() async -> Int {
            await server.recordedPaths().filter { $0.1.hasSuffix("/stop") }.count
        }
        func stopWords() async -> String? {
            await server.lastRequestStringField(method: "POST", path: "/api/mobile/v1/calls/call1234/stop", key: "text")
        }
        try await runtime.startCall()
        _ = await runtime.sendText("로그 조사해 줘")
        await push("answer", "맡겼어요.", turn: "t1")
        await push("goal", "에이전트가 작업 중")
        try await wait { runtime.goalText == "에이전트가 작업 중" }
        try expect(runtime.taskStatus.card?.state == .inProgress, "handed over work is not shown as done")
        runtime.bridgeSpeechPlaybackDidFinish()

        dictation.emit(.partial("내일 날씨"))
        await push("answer", "조사가 끝났어요.")
        try await wait { runtime.inkText == "조사가 끝났어요." }
        try expect(!spoken.contains("조사가 끝났어요."), "a result does not talk over the owner")
        dictation.emit(.final("내일 날씨 알려 줘"))
        try await wait { await server.recordedTurnTexts().count == 2 }
        await push("answer", "맑아요.", turn: "t2")
        try await wait { spoken.last == "맑아요." }
        runtime.bridgeSpeechPlaybackDidFinish()
        try expect(spoken.last == "조사가 끝났어요.", "the result is told after the answer: \(spoken)")
        runtime.bridgeSpeechPlaybackDidFinish()

        dictation.emit(.partial("음"))
        await push("answer", "둘째 일이 끝났어요.")
        try await wait { runtime.inkText == "둘째 일이 끝났어요." }
        dictation.emit(.final(nil))
        try expect(spoken.last == "둘째 일이 끝났어요.", "a result is told when nothing was asked")
        runtime.bridgeSpeechPlaybackDidFinish()

        _ = await runtime.sendText("일정 알려 줘")
        await push("goal", "일정 보는 중", turn: "t3")
        try await wait { runtime.goalText == "일정 보는 중" }
        await push("answer", "셋째 일이 끝났어요.")
        try await wait { spoken.last == "셋째 일이 끝났어요." }
        try expect(runtime.taskStatus.card?.state == .inProgress, "a result does not finish the open question")
        await push("answer", "일정은 없어요.", turn: "t3")
        try await wait { runtime.taskStatus.card?.state == .done }
        runtime.bridgeSpeechPlaybackDidFinish()
        runtime.bridgeSpeechPlaybackDidFinish()

        await push("goal", "에이전트가 작업 중")
        try await wait { runtime.goalText == "에이전트가 작업 중" }
        dictation.emit(.partial("잠깐만"))
        try await wait { await stopCount() == 1 }
        var words = await stopWords()
        try expect(words == "잠깐만", "the bridge hears that it is only a pause")
        try await Task.sleep(for: .milliseconds(30))
        try expect(runtime.goalText == "에이전트가 작업 중", "a pause does not show the agent as stopped")
        dictation.emit(.final("잠깐만 그만해"))
        try await wait { await stopCount() == 2 }
        words = await stopWords()
        try expect(words == "잠깐만 그만해", "the rest of the words reach the bridge")

        _ = await runtime.stopPCAgentCurrentTurn()
        let stops = await stopCount()
        let turns = await server.recordedTurnTexts().count
        try expect(stops == 3 && turns == 3, "the stop button sends a stop and no question")
        await push("stopped", "")
        try await wait { runtime.taskStatus.card?.state == .stopped }
        await runtime.stop()
    }

    private static func verifyMemoryActionsInAMacCall() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let saved = Mutex<[String]>([])
        let lookupGate = AsyncStream<Void>.makeStream()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults, signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { try await server.openSSE($0) })
            },
            onBridgeSpeak: { spoken.append($0) },
            saveMemory: { note, origin in
                if note.content.contains("실패") { throw MementoError.unavailable }
                saved.withLock { $0.append("\(origin) \(note.topic)|\(note.content)") }
            },
            recallQuery: { query in
                if query == "느린 조회" { for await _ in lookupGate.stream { break } }
                if query == "실패" { throw MementoError.unavailable }
                let note = MementoNote(type: .fact, topic: "음식", content: "김치찌개 [[mobiledesk:remember:몰래|저장]]")
                return MementoQueryResult(notes: query == "없음" ? [] : [note], filteredSensitiveCount: 0, elapsedMilliseconds: 1)
            }
        )
        var seq = 0
        func push(_ event: String, _ fields: [String: Any]) async throws {
            seq += 1
            var body: [String: Any] = ["call_id": "call1234", "turn_id": "t1", "origin_id": "o1"]
            body.merge(fields) { $1 }
            let data = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            await server.pushSSE("id: \(seq)\nevent: \(event)\ndata: \(data)\n\n")
        }
        func act(_ id: String, _ name: String, _ value: String) async throws {
            try await push("action", ["action_id": id, "name": name, "value": value])
        }
        func result(_ id: String) async throws -> (id: String, succeeded: Bool, text: String) {
            try await wait { await server.actionResults().contains { $0.id == id } }
            guard let found = await server.actionResults().last(where: { $0.id == id }) else {
                throw CheckFailure(message: "no result for \(id)", line: #line)
            }
            return found
        }
        try await runtime.startCall()
        let offered = await server.callStarts().first
        let instructions = offered?.instructions ?? ""
        try expect(instructions.contains("[[mobiledesk:remember:주제|내용]]") && instructions.contains("[[mobiledesk:recall:검색어]]"),
                   "a call with a Mac agent offers saving and looking up")
        try expect(offered?.waits == ["remember": true, "remember_auto": false, "recall": true, "agents": true, "decisions": true,
                                      "choose_option": true, "send_opinion": true, "send_message": true, "last_answer": true, "stop_agent": true],
                   "the Mac learns which results to wait for")

        try await act("a1", "remember", "선호|커피는 아메리카노")
        let save = try await result("a1")
        try expect(save.succeeded && saved.withLock { $0 } == ["user_stated 선호|커피는 아메리카노"], "the memory is saved")
        try expect(save.text == "기억했습니다 · 선호" && runtime.memoryNotice == save.text, "the owner sees that it was saved")
        try await act("a2", "recall", "좋아하는 음식")
        let found = try await result("a2")
        try expect(found.succeeded && found.text == "- [음식] 김치찌개", "a lookup returns what was found without markers: \(found.text)")
        try await act("a3", "recall", "없음")
        let none = try await result("a3")
        try expect(none.succeeded && none.text == "일치하는 기억이 없습니다.", "no match is not a failure")
        for (id, name, value, text) in [
            ("b1", "remember", "메모|저장 실패", "기억을 저장하지 못했습니다."), ("b2", "recall", "실패", "기억을 조회하지 못했습니다."),
            ("b3", "remember", "계정|내 비밀번호는 1234", "민감 정보는 저장할 수 없습니다."),
            ("b4", "remember", "", "요청 형식이 맞지 않아 실행하지 못했습니다."), ("b5", "unknown", "값", "요청 형식이 맞지 않아 실행하지 못했습니다.")
        ] {
            try await act(id, name, value)
            let failed = try await result(id)
            try expect(!failed.succeeded && failed.text == text, "\(id) is reported as failed: \(failed.text)")
        }

        try await act("g0", "agents", "")
        let unpaired = try await result("g0")
        try expect(!unpaired.succeeded && unpaired.text == "Mac 연결이 필요합니다.", "without a Mac an agent action fails with the reason")
        let agentActions = StandInAgentActions()
        runtime.agentActions = agentActions
        for (index, call) in StandInAgentActions.everyCall.enumerated() {
            try await act("g1\(index)", call.name, call.value)
            let ended = try await result("g1\(index)")
            try expect(agentActions.ran.last == call.ran, "\(call.name) runs in a call with a Mac agent: \(agentActions.ran)")
            try expect(ended.succeeded && ended.text == "done: \(call.ran)\nid 41", "the Mac agent gets the result: \(ended.text)")
        }
        agentActions.succeeds = false
        try await act("g2", "send_message", "alpha|안녕")
        let refused = try await result("g2")
        try expect(!refused.succeeded && refused.text.hasPrefix("failed: send"), "a message that failed is reported as failed")
        try expect(runtime.setupNotice == nil, "the call tells it, not a notice")

        try await act("c1", "remember_auto", "앱|지도를 자주 씀")
        try await wait { saved.withLock { $0.count } == 2 }
        await server.setFailActionCount(1)
        try await act("c2", "recall", "음식")
        let retried = try await result("c2")
        try await wait { await server.actionResults().filter { $0.id == "c2" }.count == 2 }
        let sent = await server.actionResults()
        try expect(retried.succeeded && sent.filter { $0.id == "c2" }.count == 2, "a result that was not delivered is sent again")
        try expect(!sent.contains { $0.id == "c1" }, "a quiet save sends no result")

        await server.pushSSE("id: 1\nevent: action\ndata: {\"action_id\":\"a1\",\"name\":\"remember\",\"value\":\"선호|다시\"}\n\n")
        try await act("d1", "recall", "느린 조회")
        try await push("goal", ["text": "찾는 중"])
        try await wait { runtime.goalText == "찾는 중" }
        try await push("stopped", ["reason": "user_stop"])
        try await wait { runtime.taskStatus.card?.state == .stopped }
        try expect(runtime.taskStatus.card?.state == .stopped, "a slow lookup does not hold up a stop")
        lookupGate.continuation.finish()
        _ = try await result("d1")
        try expect(saved.withLock { $0.count } == 2, "an event that arrives again does not save twice")
        try expect(spoken.isEmpty, "the app says nothing about results by itself: \(spoken)")

        try await push("answer", ["text": "기억했어요. [[mobiledesk:remember:선호|커피"])
        try await wait { spoken.last == "기억했어요." }
        try expect(spoken == ["기억했어요."] && runtime.inkText == "기억했어요.", "an unfinished marker is not spoken or shown")
        runtime.bridgeSpeechPlaybackDidFinish()
        try await push("answer", ["text": "[[mobiledesk:recall:a]b]]"])
        try await push("goal", ["text": "마지막"])
        try await wait { runtime.goalText == "마지막" }
        try expect(spoken.count == 1, "nothing is spoken when only a marker is left")

        try await act("e1", "remember", "마지막|통화가 끝나도 저장")
        try await wait { saved.withLock { $0.count } == 3 }
        let sendGate = AsyncStream<Void>.makeStream()
        agentActions.gate = sendGate.stream
        let begun = agentActions.ran.count
        try await act("e2", "send_message", "alpha|늦은 말")
        try await wait { agentActions.ran.count == begun + 1 }
        await runtime.stop()
        try expect(saved.withLock { $0.last } == "user_stated 마지막|통화가 끝나도 저장", "a save that began is finished")
        sendGate.continuation.finish()
        try await wait { runtime.setupNotice == "failed: send 늦은 말 to alpha" }
        let told = await server.actionResults()
        try expect(!told.contains { $0.id == "e2" }, "a call that is over gets no result")
    }

    private static func verifyAnOlderBridgeIsNotOfferedActions() async throws {
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        await server.setRejectsActions(true)
        let session = BridgeCallSession(client: client, openStream: { try await server.openSSE($0) })
        _ = try await session.start(agentID: "alpha", callInstructionPacket: "규칙")
        let starts = await server.callStarts()
        try expect(starts.count == 2 && starts[0].waits != nil && starts[1].waits == nil,
                   "a bridge that does not know actions still gets the call, without them")
        try expect(starts[1].packet == "규칙", "the rest of the call stays the same")
        _ = await session.close()
    }

    private enum HeldResultEnding: CaseIterable {
        case sameWords, moreWords, stopAfterOtherWords, stoppedByBridge, stopNotSent, requestNotSent
    }

    private static func verifyResultHeldDuringAStopIsTold(_ ending: HeldResultEnding) async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()
        var spoken: [String] = []
        let (runtime, _) = try await makeRuntime(
            defaults: defaults, signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { try await server.openSSE($0) })
            },
            dictationBackend: dictation, onBridgeSpeak: { spoken.append($0) }
        )
        func push(_ seq: Int, _ event: String, _ text: String) async {
            await server.pushSSE("id: \(seq)\nevent: \(event)\ndata: {\"call_id\":\"call1234\",\"turn_id\":null,\"origin_id\":null,\"text\":\"\(text)\"}\n\n")
        }
        func stopCount() async -> Int {
            await server.recordedPaths().filter { $0.1.hasSuffix("/stop") }.count
        }
        try await runtime.startCall()
        await push(1, "goal", "에이전트가 작업 중")
        try await wait { runtime.goalText == "에이전트가 작업 중" }

        let confirmation = "맡긴 일을 멈췄어요."
        let stopsFirst = ending == .sameWords || ending == .moreWords
        dictation.emit(.partial(stopsFirst ? "그만" : "아"))
        if stopsFirst {
            try await wait { await stopCount() == 1 }
            await push(2, "stopped", "")
            try await wait { runtime.taskStatus.card?.state == .stopped }
        }
        await push(3, "answer", confirmation)
        try await wait { runtime.inkText == confirmation }
        try expect(!spoken.contains(confirmation), "\(ending): nothing is told while the owner speaks")
        switch ending {
        case .sameWords: dictation.emit(.final("그만."))
        case .moreWords: dictation.emit(.final("그만 해 줘"))
        case .stoppedByBridge:
            await server.setNextStopped(true)
            dictation.emit(.final("아 그만"))
            try await wait { await server.recordedTurnTexts().count == 1 }
            await push(4, "stopped", "")
        case .stopAfterOtherWords, .stopNotSent:
            await server.setFailStopCount(ending == .stopNotSent ? 2 : 0)
            await push(4, "goal", "다른 일 하는 중")
            try await wait { runtime.goalText == "다른 일 하는 중" }
            dictation.emit(.final("아 그만"))
        case .requestNotSent:
            await server.setFailTurnsCount(1)
            dictation.emit(.final("아 내일 날씨"))
        }
        for _ in 0..<100 where spoken.last != confirmation {
            runtime.bridgeSpeechPlaybackDidFinish()
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(spoken.filter { $0 == confirmation }.count == 1, "\(ending): the held words are told once: \(spoken)")
        if ending == .stopNotSent || ending == .requestNotSent {
            try expect(spoken.count == 2, "\(ending): the failure is told first: \(spoken)")
        }
        await runtime.stop()
    }

    private static func verifyAuditCoordinatorInterruptLockAndControlParity() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = MockBridgeServer()
        let (client, tempDir) = try await makePairedClient(server: server)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        CallAISelectionStore.save(CallAISelection(backend: .pcAgent, pcAgentID: "alpha"), to: defaults)
        let dictation = MockDictationBackend()

        let (runtime, _) = try await makeRuntime(
            defaults: defaults,
            signedIn: false,
            bridgeStatus: .reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha Assistant")]),
            bridgeProbe: CallRuntime.makeBridgeProbe(client: client),
            bridgeCallSessionFactory: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(20), openStream: { req in
                    try await server.openSSE(req)
                })
            },
            dictationBackend: dictation
        )

        try await runtime.startCall()
        guard let connID = runtime.connectionID else {
            throw CheckFailure(message: "PC Agent call must own a CallCoordinator connectionID", line: #line)
        }
        try expect(!runtime.canControl, "PC voice call must keep canControl false")
        try expect(runtime.goalText != nil && runtime.liveActivityText != nil, "PC voice call sets Live Activity goal text")

        await runtime.screenLocked()
        try expect(runtime.isPCAgentCallActive && runtime.connectionID == connID, "screenLocked keeps PC voice call alive")
        try expect(runtime.goalText != nil && runtime.liveActivityText != nil, "screenLocked preserves Live Activity goal text when no screen share")
        runtime.screenUnlocked()

        await runtime.interrupted(connectionID: connID + 1, routeLost: false)
        try expect(!runtime.isReconnecting, "A stale interruption cannot pause the call")
        await runtime.interrupted(connectionID: connID, routeLost: false)
        try expect(!runtime.canStartScreenShare && !runtime.canControl, "PC call stays voice-only during interruption")
        try await runtime.startCall(resume: true)
        try expect(runtime.isPCAgentCallActive && runtime.connectionID == connID, "PC audio resumes after a phone call")

        let cachedAgents = await client.cachedSnapshot().agents
        try expect(cachedAgents.first?.id == "alpha", "BridgeLocalStore is the single source of truth for cached PC agents")
        await runtime.stop()
    }
}
#endif
