#if CALL_RUNTIME_CHECK
import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#else
import Synchronization
#endif

private struct Failure: Error {
    let scenario: String
    let line: Int
}

private final class Keychain: SkydiveKeychainBox {
    #if canImport(os)
    private let storage = OSAllocatedUnfairLock(initialState: (data: Data?.none, locked: false))
    #else
    private let storage = Mutex((data: Data?.none, locked: false))
    #endif
    func read(account: String) throws -> Data? {
        try storage.withLock {
            if $0.locked { throw SkydiveAuthError.storage }
            return $0.data
        }
    }
    func setLocked(_ locked: Bool) { storage.withLock { $0.locked = locked } }
    func save(_ data: Data, account: String) { storage.withLock { $0.data = data } }
    func delete(account: String) { storage.withLock { $0.data = nil } }
}

private struct Peer: SkydivePeerConnection {
    let devices: Devices
    let video: Bool
    let receive: @Sendable (Data) async -> Void
    let disconnect: @Sendable () async -> Void

    func createAudioOnlyOffer() async throws -> String {
        await devices.open(self)
        return "v=0\r\ns=offer\r\n"
    }

    func applyRemoteAnswer(_ sdp: String) async throws {
        guard sdp == "v=0\r\ns=answer\r\n" else { throw WebRTCPeerError.negotiationFailed }
    }

    func sendDataChannelMessage(_ data: Data) async throws {
        try await devices.sent(data)
    }
    func setMicrophoneIsolated(_ isolated: Bool) async { await devices.isolate(isolated) }
    func microphoneLevel() async -> Double? { await devices.microphoneLevel }
    func receivedPacketCount() async -> Int? { await devices.receivedPacketCount() }
    func close() async { await devices.closed() }
}

@MainActor
private final class Capture: ScreenShareSession {
    var callbacks: ScreenShareCapture.Callbacks?
    var layout: ScreenVideoLayout?
    private(set) var stops = 0

    func start(_ callbacks: ScreenShareCapture.Callbacks) async throws -> any ScreenShareSession {
        self.callbacks = callbacks
        return self
    }

    func ready(_ layout: ScreenVideoLayout) {
        self.layout = layout
        callbacks?.ready(layout)
    }

    var currentFrameInfo: ScreenFrameInfo? { layout.map { .init(layout: $0, capturedAt: .now) } }
    var shade: UInt8 = 20
    var currentPicture: ScreenPicture? { .init(cells: Array(repeating: shade, count: 100)) }
    private(set) var encoded: [UInt8] = []
    func currentJPEG() -> Data? {
        encoded.append(shade)
        return Data([1, 2, 3])
    }
    func discardFrames() { layout = nil }
    func stop() {
        stops += 1
        discardFrames()
        callbacks?.ended(.stopped)
    }
}

private final class DeviceEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var log = [String]()
    private var releasedSeeds = 0
    private var trustMissing = false
    var missingTrust: Bool {
        get { lock.withLock { trustMissing } }
        set { lock.withLock { trustMissing = newValue } }
    }
    var seedCloseCount: Int { lock.withLock { releasedSeeds } }
    private var requests = [ControlEngineBridge.Request]()
    private let generation = UUID()
    private let tailscaleIPs: [String]
    init(tailscaleIPs: [String] = []) { self.tailscaleIPs = tailscaleIPs }
    private var heldFrontApp: (@Sendable () -> Void)?
    private var holdsFrontApp = false
    private var failure: (status: ControlEngineBridge.Status, detail: String)?
    func failConnecting(_ status: ControlEngineBridge.Status, _ detail: String) {
        lock.withLock { failure = (status, detail) }
    }
    func allowConnecting() { lock.withLock { failure = nil } }
    private var textLoss: ControlDeliveryOutcome?
    func loseText(_ outcome: ControlDeliveryOutcome?) { lock.withLock { textLoss = outcome } }
    var isHoldingFrontApp: Bool { lock.withLock { heldFrontApp != nil } }
    func holdFrontApp() { lock.withLock { holdsFrontApp = true } }
    func releaseFrontApp() {
        let answer = lock.withLock {
            holdsFrontApp = false
            defer { heldFrontApp = nil }
            return heldFrontApp
        }
        answer?()
    }

    var events: [String] { lock.withLock { log } }
    var steps: [Data] { lock.withLock { requests.filter { $0.kind == .runStep }.map(\.input) } }

    private func record(_ event: String) {
        lock.withLock { log.append(event) }
    }

    func bind(_ endpoint: ControlRouteEndpoint) throws -> ControlEngineSocket {
        .init(fd: Int32(endpoint.port), localAddress: { (NetworkPlan.local, endpoint.port + 10) },
              establish: { _ in }, closeSocket: { [self] in
                  if endpoint.port == 49152 { lock.withLock { releasedSeeds += 1 } }
              })
    }

    @MainActor
    func ipc(ports: @escaping (UUID) -> TunnelPorts?) -> TunnelIPC {
        TunnelIPC(ports: ports) { [self] data in
            let reply = try exchange(JSONDecoder().decode(TunnelCommand.self, from: data))
            return try JSONEncoder().encode(reply)
        }
    }

    @MainActor
    func tunnel() -> ConnectedTunnel {
        ConnectedTunnel(bind: bind, discover: discover) { [self] ports in
            ipc(ports: ports)
        }
    }

    private func exchange(_ command: TunnelCommand) throws -> TunnelReply {
        switch command {
        case .setMacControlPaused(true):
            record("pauseMac")
            return .macControlUpdated
        case .status:
            return .status(.init(state: "ready", tailscaleIPs: tailscaleIPs, peers: 0, ready: true, armed: false,
                                 subnetConflict: false, txPackets: 0, rxPackets: 0, reflectedPackets: 0,
                                 footprint: 0, peakFootprint: 0))
        case .capabilities:
            return .capabilities(.init(version: 2, generation: generation, purposes: [.deviceControl],
                                       supportsDiscovery: true, supportsFollowUp: true))
        case .reflection(let request):
            let outcome: TunnelReflectionOutcome
            switch request.action {
            case .open(.deviceControl, let ports) where ports == TunnelPorts(client: 49162, service: 49152):
                record("open")
                outcome = .applied(purpose: .deviceControl, ports: ports)
            case .beginDiscovery:
                record("discover")
                outcome = .applied(purpose: .deviceControl, ports: nil)
            case .endDiscovery:
                record("identified")
                outcome = .applied(purpose: .deviceControl, ports: nil)
            case .selectPrimary(let ports) where ports.service == 50000:
                record("primary")
                outcome = .applied(purpose: .deviceControl, ports: ports)
            case .selectFollowUp(50000, _, let ports) where ports.service == 51000:
                record("followUp")
                outcome = .applied(purpose: .deviceControl, ports: ports)
            case .release:
                record("disarm")
                outcome = .released
            default: throw Failure(scenario: "reflection", line: #line)
            }
            return .reflection(.init(version: 2, generation: generation, grantID: request.grantID,
                                     requestID: request.requestID, sequence: request.sequence, outcome: outcome))
        default: throw Failure(scenario: "tunnel", line: #line)
        }
    }

    @MainActor
    func discover(_ channel: TunnelIPC, _ grant: UUID, _ expiry: ContinuousClock.Instant) async throws -> LiveControlDriver.Connection {
        if missingTrust { throw ControlTrustError.missing }
        let id = UUID()
        try await channel.reflect(.beginDiscovery(discoveryID: id, deadline: expiry), grantID: grant)
        try await channel.reflect(.endDiscovery(discoveryID: id), grantID: grant)
        let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion, start: start)
        let trust = ControlConnectionTrust(record: .init(bytes: Data([1]), m2Verified: true), store: .init())
        let session = ControlPairingSession(grant: grant, deadline: expiry)
        let wire = session.transport(panel: .init(width: 1488, height: 2266, rotation: 270),
                                     channel: channel, trust: trust, engine: engine, bind: bind)
        return .init(transport: wire, primaryPort: 50000, trust: trust)
    }

    private func start(
        _ request: ControlEngineBridge.Request, _ fd: Int32, _ trust: Data, _ callback: @escaping ControlEngineBridge.Callback
    ) -> Result<ControlEngineBridge.Handle, ControlEngineBridge.Status> {
        lock.withLock { requests.append(request) }
        @Sendable func finish(_ outcome: ControlDeliveryOutcome) {
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: outcome, acceptedCount: outcome == .accepted ? 1 : 0)))
        }
        switch request.kind {
        case .connect:
            guard fd == 50000, trust == Data([1]) else { return .failure(.invalidRequest) }
            record("connect")
            callback(.followUp(operationID: request.operationID, generation: generation, port: 51000))
        case .observe where request.input == Data(#"{"query":"front_app"}"#.utf8):
            let answer = { @Sendable in
                callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                          delivery: .notSent, acceptedCount: 0, payload: Data(#"{"pid":70}"#.utf8))))
            }
            let held = lock.withLock {
                if holdsFrontApp { heldFrontApp = answer }
                return holdsFrontApp
            }
            if !held { answer() }
        case .observe:
            let apps = Data(#"[{"bundle_id":"com.apple.mobilesafari","name":"Safari","path":"/Applications/Safari.app"},{"bundle_id":"com.apple.calculator","name":"Calculator","path":"/Applications/Calculator.app"}]"#.utf8)
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: .notSent, acceptedCount: 0, payload: apps)))
        case .runStep:
            record("run")
            if let loss = lock.withLock({ textLoss }) {
                callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .textUnconfirmed,
                                          delivery: loss, acceptedCount: 0, stage: 8)))
            } else {
                finish(.accepted)
            }
        case .close:
            record("close")
            finish(.notSent)
        }
        return .success(.init(supply: { [self, generation] id, port, fd in
            guard generation == id, port == 51000, fd == 51000 else { return .invalidRequest }
            if let failure = lock.withLock({ failure }) {
                callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: failure.status,
                                          delivery: .notSent, acceptedCount: 0, stage: 6, errorDetail: failure.detail)))
            } else {
                finish(.notSent)
            }
            return .ok
        }, cancel: { [self] in record("cancel") }, release: {}))
    }
}

@MainActor
private final class Devices: CallAudioActivator, TunnelControlMessenger, CallTransport, ControlActionDriver {
    let keychain = Keychain()
    lazy var auth = SkydiveAuthStore(keychain: keychain) { [weak self] _ in
        let error: Error? = await MainActor.run {
            self?.refresh()
            guard let self, !self.refreshErrors.isEmpty else { return nil }
            return self.refreshErrors.removeFirst()
        }
        if let error { throw error }
        return SkydiveAuthSession(accessToken: "renewed", accountID: nil, expiresAt: nil)
    }
    var browserCount = 0
    var exchanges = 0
    var refreshCount = 0
    var refreshErrors: [Error] = []
    var posts: [Data] = []
    var postErrors: [Error] = []
    var postStatuses: [Int] = []
    var onPost: (@MainActor () async -> Void)?
    var peers: [Peer] = []
    var replies: [Data] = []
    var failDataChannelSend = false
    var failNextMessage: String?
    var microphoneLevel: Double?
    var packetsFlow = true
    private var receivedPackets = 0
    func receivedPacketCount() -> Int {
        if packetsFlow { receivedPackets += 1 }
        return receivedPackets
    }
    var isolation: [Bool] = []
    func isolate(_ isolated: Bool) { isolation.append(isolated) }
    var actions: [ControlStep] = []
    var delivery = ControlDeliveryOutcome.accepted
    var policies: [CallAudioRouteMode] = []
    var deactivated: [CallAudioRouteMode] = []
    var armed: [UUID] = []
    var disarmed: [UUID] = []
    var duringArm: (() async -> Void)?
    var duringInput: (() async -> Void)?
    var injectedConnections = 0
    var micRequests = 0
    var micAllowed = true
    var invalidState = false
    var context: CallRuntime.Context = (
        CallProfile(systemPrompt: "차분하게", skills: [
            CallSkill(title: "날씨", steps: "기온 확인", enabled: true),
            CallSkill(title: "disabled", steps: "skip", enabled: false)
        ]),
        [.init(text: "서울", approved: true), .init(text: "private", approved: false)]
    )

    var noSideEffects: Bool {
        browserCount == 0 && exchanges == 0 && refreshCount == 0 && posts.isEmpty && peers.isEmpty &&
            policies.isEmpty && armed.isEmpty && disarmed.isEmpty &&
            micRequests == 0 && injectedConnections == 0
    }

    func runtime(
        live: Bool = true, direct: Bool = false, engine: DeviceEngine? = nil,
        useAsyncMemories: Bool = false,
        loadMemories: (@Sendable () async -> [CallInstructionAssembler.MemoryNote]?)? = nil,
        saveMemory: (@Sendable (MementoNote, String) async throws -> Void)? = nil,
        recallQuery: (@Sendable (String) async throws -> MementoQueryResult)? = nil,
        defaults: UserDefaults? = nil,
        memoryGraceTimeout: Duration = .milliseconds(500),
        memoryNoticeDuration: Duration = .seconds(6),
        idleTimeout: Duration = CallIdleMonitor.defaultTimeout,
        idleGracePeriod: Duration = CallIdleMonitor.defaultGracePeriod,
        idleSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        idleNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        isMicrophoneActive: (@MainActor () -> Bool)? = nil,
        screenShareReconnectDelays: [Duration] = [.seconds(1), .seconds(3)],
        callReconnectWindow: Duration? = nil,
        callSilenceLimit: Duration = CallReconnectController.defaultSilenceLimit,
        callWatchWindow: Duration = CallReconnectController.defaultWatchWindow,
        networkMonitor: MockNetworkMonitor? = nil,
        bridgeSession: @escaping @Sendable () -> any BridgeCallSessionProtocol = { BridgeCallSession() },
        onSpeak: (@MainActor (String) -> Void)? = nil,
        taskEventStream: (@Sendable (UInt64?) async -> AsyncStream<BridgeTaskFinishedEvent>)? = nil,
        onAckTaskEvent: (@Sendable (String) async -> Void)? = nil,
        onUnspokenTaskNotification: (@MainActor (BridgeTaskFinishedEvent) -> Void)? = nil,
        taskAnnouncementPollInterval: Duration = .milliseconds(5)
    ) -> CallRuntime {
        let account = SkydiveAccountClient(tokenProvider: auth) { request in
            try await self.exchange(request, oauth: false)
        }
        let media = CallRuntime.Media(account: account, audio: self) { video, receive, disconnect in
            Peer(devices: self, video: video, receive: receive, disconnect: disconnect)
        }
        let tunnel: any TunnelControlMessenger = engine.map { $0.tunnel() as any TunnelControlMessenger } ?? self
        let contextLoader: (@Sendable () async throws -> CallRuntime.Context)? = useAsyncMemories
            ? nil
            : { @Sendable in await self.context }
        let profileLoader: @Sendable () throws -> CallProfile = {
            CallProfile(systemPrompt: "차분하게", skills: [
                CallSkill(title: "날씨", steps: "기온 확인", enabled: true)
            ])
        }
        let memoryLoader: @Sendable () async -> [CallInstructionAssembler.MemoryNote]? = loadMemories ?? { [] }
        let memorySaver: @Sendable (MementoNote, String) async throws -> Void = saveMemory ?? { _, _ in }
        let memoryLookup: @Sendable (String) async throws -> MementoQueryResult = recallQuery ?? { _ in
            MementoQueryResult(notes: [], filteredSensitiveCount: 0, elapsedMilliseconds: 0)
        }
        return CallRuntime(
            authStore: auth, transport: direct ? self : nil,
            media: media, keychain: keychain,
            oauth: SkydiveOAuthClient { request in try await self.exchange(request, oauth: true) },
            browser: { pkce in
                self.browserCount += 1
                let state = self.invalidState ? "wrong" : pkce.state
                return URL(string: SkydivePKCE.redirect + "?code=fixture&state=" + state)!
            },
            microphone: {
                self.micRequests += 1
                return self.micAllowed
            },
            isDeviceEnrolled: { !(engine?.missingTrust ?? false) },
            defaults: defaults,
            isLiveCallSupported: live, tunnel: tunnel, controlDriver: engine == nil ? self : nil,
            loadContext: contextLoader,
            loadProfile: profileLoader,
            loadMemories: memoryLoader,
            saveMemory: memorySaver,
            recallQuery: memoryLookup,
            memoryGraceTimeout: memoryGraceTimeout,
            memoryNoticeDuration: memoryNoticeDuration,
            idleTimeout: idleTimeout,
            idleGracePeriod: idleGracePeriod,
            idleSleep: idleSleep,
            idleNow: idleNow,
            isMicrophoneActive: isMicrophoneActive,
            networkMonitor: networkMonitor,
            screenShareReconnectDelays: screenShareReconnectDelays,
            callReconnectWindow: callReconnectWindow,
            callSilenceLimit: callSilenceLimit,
            callWatchWindow: callWatchWindow,
            bridgeCallSessionFactory: bridgeSession,
            bridgeAudioActivator: self,
            onBridgeSpeak: onSpeak,
            taskEventStream: taskEventStream,
            onAckTaskEvent: onAckTaskEvent,
            onUnspokenTaskNotification: onUnspokenTaskNotification,
            taskAnnouncementPollInterval: taskAnnouncementPollInterval
        )
    }

    func exchange(_ request: URLRequest, oauth: Bool) async throws -> (Data, URLResponse) {
        guard let url = request.url, let body = request.httpBody, request.httpMethod == "POST",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw SkydiveAccountError.invalidRequest }
        if oauth {
            guard url.path == "/oauth/token", String(decoding: body, as: UTF8.self).contains("code_verifier=")
            else { throw SkydiveOAuthError.invalidResponse }
            exchanges += 1
            return (Data(#"{"access_token":"fixture","refresh_token":"saved","expires_in":3600}"#.utf8), response)
        }
        guard url.path == "/realtime/sd" else { throw SkydiveAccountError.invalidRequest }
        if let hook = onPost {
            onPost = nil
            await hook()
        }
        if !postErrors.isEmpty {
            throw postErrors.removeFirst()
        }
        if !postStatuses.isEmpty {
            let status = postStatuses.removeFirst()
            let errResponse = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(), errResponse)
        }
        posts.append(body)
        return (Data(#"{"transport":{"sdp":"v=0\r\ns=answer\r\n"}}"#.utf8), response)
    }

    func refresh() { refreshCount += 1 }
    func open(_ peer: Peer) { peers.append(peer) }
    func sent(_ data: Data) throws {
        if failDataChannelSend { throw WebRTCPeerError.negotiationFailed }
        if let failNextMessage, let message = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           message["type"] as? String == failNextMessage {
            self.failNextMessage = nil
            throw WebRTCPeerError.negotiationFailed
        }
        replies.append(data)
    }
    var closeCount = 0
    func closed() { closeCount += 1 }
    func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
        actions.append(step)
        await duringInput?()
        if Task.isCancelled {
            return .init(stepID: stepID, outcome: .notSent, reason: .cancelled)
        }
        return .init(stepID: stepID, outcome: delivery, reason: nil)
    }
    func activate(policy: CallAudioPolicy) async throws { policies.append(policy.routeMode) }
    func deactivate(policy: CallAudioPolicy) async { deactivated.append(policy.routeMode) }
    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
        armed.append(grantID)
        await duringArm?()
    }
    func disarm(grantID: UUID) async { disarmed.append(grantID) }
    func connect(request: CallStartRequest, connectionID: Int) async throws { injectedConnections += 1 }
    func disconnect(connectionID: Int) async {}
}

@MainActor
private final class ScreenControlVoice: DictationBackend {
    final class Session: DictationBackendSession {
        func finish() {}
        func cancel() {}
    }
    nonisolated let kind = DictationBackendKind.custom
    var emit: (@MainActor (DictationEvent) -> Void)?
    var spoken = [String]()
    var requests = 0
    var revoked = false
    var release: CheckedContinuation<Void, Never>?
    var rejectsReasoning = false
    var script: [String]?
    var efforts = [String?]()
    var cuts = false
    var messages = [String]()

    func start(configuration: DictationBackendConfiguration,
               onEvent: @escaping @MainActor (DictationEvent) -> Void,
               onAutoFinish: @escaping @MainActor () -> Void) -> any DictationBackendSession {
        emit = onEvent
        return Session()
    }

    func respond(_ request: URLRequest) async throws -> ScreenControlHTTPResponse {
        if request.url?.path == "/.well-known/openid-configuration" {
            let origin = "https:" + "/" + "/auth.openai.com"
            let metadata = ["issuer": origin, "revocation_endpoint": origin + "/revoke"]
            return .init(status: 200, data: try JSONEncoder().encode(metadata))
        }
        if request.url?.path == "/revoke" {
            let body = String(decoding: request.httpBody!, as: UTF8.self)
            revoked = request.httpMethod == "POST" && body.contains("token=mock") &&
                body.contains("token_type_hint=refresh_token") && body.contains("client_id=fixture")
            return .init(status: 503, data: Data())
        }
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer mock")
        if request.url?.path == "/v1/models" {
            return .init(status: 200, data: Data(#"{"models":[{"slug":"mock","visibility":"list"}]}"#.utf8))
        }
        precondition(request.url?.path == "/v1/responses")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        precondition(body["model"] as? String == "mock" && body["stream"] as? Bool == true)
        let input = body["input"] as! [[String: Any]]
        let content = input[0]["content"] as! [[String: String]]
        let message = content[0]["text"]!
        messages.append(message)
        if cuts {
            let (body, stream) = AsyncThrowingStream<UInt8, any Error>.makeStream()
            let text = messages.count == 1 ? #"{\"commands\":[{\"type\":\"key\",\"name\":\"home\"},{\"type\":"#
                : #"{\"commands\":[{\"type\":\"answer\",\"text\":\"Done\"}]}"#
            for byte in #"data: {"type":"response.output_text.delta","delta":"\#(text)"}"#.utf8 { stream.yield(byte) }
            for byte in "\n\n".utf8 { stream.yield(byte) }
            if messages.count == 1 {
                stream.finish(throwing: URLError(.networkConnectionLost))
            } else {
                let done = #"{"type":"message","content":[{"type":"output_text","text":"\#(text)"}]}"#
                for byte in #"data: {"type":"response.completed","response":{"status":"completed","output":[\#(done)]}}"#.utf8 { stream.yield(byte) }
                stream.finish()
            }
            return .init(status: 200, data: Data(), body: body)
        }
        precondition(rejectsReasoning || script != nil || message.contains("late approved") && !message.contains("unapproved note"))
        precondition(content[1]["image_url"] == "data:image/jpeg;base64,AQID")
        let effort = (body["reasoning"] as? [String: String])?["effort"]
        efforts.append(effort)
        if rejectsReasoning, effort != nil {
            return .init(status: 400, data: Data(#"{"error":{"code":"unsupported_parameter","param":"reasoning.effort"}}"#.utf8))
        }
        requests += 1
        let commands: String
        switch requests {
        case _ where script != nil: commands = script!.removeFirst()
        case _ where rejectsReasoning: commands = #"{"type":"answer","text":"Done"}"#
        case 1: commands = #"{"type":"goal","text":"Open home"},{"type":"key","name":"home"}"#
        case 2: commands = #"{"type":"answer","text":"Done"}"#
        case 3:
            await withCheckedContinuation { release = $0 }
            commands = #"{"type":"key","name":"home"}"#
        default: throw ScreenControlError.invalidResponse
        }
        let part = ["type": "output_text", "text": "{\"commands\":[\(commands)]}"]
        let item: [String: Any] = ["type": "message", "content": [part]]
        let response: [String: Any] = ["status": "completed", "output": [item]]
        let data = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response])
        return .init(status: 200, data: Data("data: ".utf8) + data + Data("\n\n".utf8))
    }
}

@MainActor
private final class TypedModel {
    enum Reply {
        case answer(String), remember(String), working, cut, status(Int), offline
    }
    var replies = [Reply]()
    var messages = [String]()
    var holds = false
    var held: CheckedContinuation<Void, Never>?

    func release() {
        held?.resume()
        held = nil
    }

    func respond(_ request: URLRequest) async throws -> ScreenControlHTTPResponse {
        if request.url?.path == "/v1/models" {
            return .init(status: 200, data: Data(#"{"models":[{"slug":"mock","visibility":"list"}]}"#.utf8))
        }
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let input = body["input"] as! [[String: Any]]
        messages.append((input[0]["content"] as! [[String: String]])[0]["text"]!)
        let reply = replies.removeFirst()
        if holds {
            holds = false
            await withCheckedContinuation { held = $0 }
        }
        switch reply {
        case .status(let status): return .init(status: status, data: Data())
        case .offline: throw URLError(.notConnectedToInternet)
        case .working, .cut:
            let (stream, output) = AsyncThrowingStream<UInt8, any Error>.makeStream()
            if case .cut = reply { output.finish(throwing: ScreenControlError.http(503)) }
            kept.append(output)
            return .init(status: 200, data: Data(), body: stream)
        case .answer(let text), .remember(let text):
            var command = #"{"type":"answer","text":"\#(text)"}"#
            if case .remember = reply { command = #"{"type":"remember","topic":"Tea","content":"\#(text)"}"# }
            let part = ["type": "output_text", "text": #"{"commands":[\#(command)]}"#]
            let item: [String: Any] = ["type": "message", "content": [part]]
            let response: [String: Any] = ["status": "completed", "output": [item]]
            let data = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response])
            return .init(status: 200, data: Data("data: ".utf8) + data + Data("\n\n".utf8))
        }
    }

    private var kept = [AsyncThrowingStream<UInt8, any Error>.Continuation]()
}

@MainActor
private final class TypedPCSession: BridgeCallSessionProtocol {
    var sends: [(text: String, result: CheckedContinuation<Bool, Never>)] = []
    var stops = 0

    func start(agentID: String, controlAddresses: [String], callInstructionPacket: String?,
               model: String?, effort: String?) async throws -> BridgeCallStartResult {
        .init(callID: "typed", agentID: agentID, status: "active")
    }
    func events() async -> AsyncStream<BridgeCallEvent> { AsyncStream { kept = $0 } }
    func sendUtterance(_ text: String, originID: String) async throws -> BridgeCallTurnReceipt {
        guard await withCheckedContinuation({ sends.append((text, $0)) }) else { throw BridgeError.sendFailed }
        return .init(turnID: nil, callID: "typed", originID: originID, steered: false, stopped: false, ackText: nil)
    }
    func stopCurrentTurn(spoken: String?) async throws { stops += 1 }
    func close() async -> BridgeError? {
        kept?.finish()
        return nil
    }

    private var kept: AsyncStream<BridgeCallEvent>.Continuation?
}

@main
@MainActor
private enum CallRuntimeCheck {
    private static var count = 0

    private static func check(_ condition: Bool, _ scenario: String, line: Int = #line) throws {
        guard condition else { throw Failure(scenario: scenario, line: line) }
        count += 1
    }

    static func main() async throws {
        try await taskStatesAndAnnouncements()
        try await chatGPTScreenControl()
        try await typedScreenControl()
        try await typedPCAgent()
        try await typedSkydive()
        try await screenControlReasoning()
        try await screenControlMemories()
        try await screenControlReconnectContext()
        try await screenControlEarlyAppOpen()
        try await revocationTimeout()
        try await preview()
        try await authAndMedia()
        try await control()
        try await catalog()
        try await screenControl()
        try await networkChangeWhileWaiting()
        try await networkChangeDuringCall()
        try await networkChangeKeepsCallState()
        try await pressResults()
        try await upgrade()
        try await commands()
        try await nonBlockingMemento()
        try await proactiveAutoRemember()
        try await onDemandRecall()
        try await agentActionsInACall()
        try await injectedMemoriesTracking()
        try await liveControlDriverDDI()
        try await developerImageInSkydive()
        try await developerImageInScreenControl()
        try await developerImageBeforeCall()
        try await liveControlDriverFrontApp()
        try await idleAutoHangup()
        try await questionWaitsForOwner()
        try await notificationTextReply()
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        try await synthetic()
        #endif
        try await failures()
        print("CallRuntimeCheck passed \(count) scenarios")
    }

    private static let imageFailures: [(ControlEngineBridge.Status, String)] = [
        (.unsupported, "ddi_not_mounted"), (.protocolError, "ddi_install_failed"), (.expired, "ddi_expired")
    ]

    private static func developerImageInSkydive() async throws {
        var notices = [String]()
        for (status, detail) in imageFailures {
            let devices = Devices()
            let engine = DeviceEngine()
            engine.failConnecting(status, detail)
            let runtime = devices.runtime(engine: engine)
            let capture = Capture()
            runtime.enteredForeground()
            runtime.screenUnlocked()
            try await runtime.signIn()
            await runtime.startScreenShare(capture: capture.start)
            capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
            try await eventually("\(detail) call can control") { runtime.canControl && runtime.isScreenSharing }

            func replies(_ type: String) -> [[String: Any]] {
                devices.replies.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    .filter { $0["type"] as? String == type }
            }
            func submit(_ id: String) async {
                await devices.peers.last!.receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"\#(id)","command":{"type":"computer.press","name":"home"}}]}"#.utf8))
            }
            func press(_ id: String) async throws -> String? {
                let count = replies("computer.command.results").count
                await submit(id)
                try await eventually("\(detail) result of \(id)") { replies("computer.command.results").count == count + 1 }
                return (replies("computer.command.results").last?["results"] as? [[String: Any]])?.first?["status"] as? String
            }
            if detail == "ddi_not_mounted" {
                devices.failNextMessage = "input.text.append"
                try check(try await press("first") == "failed", "the result arrives even if its explanation fails")
                try await eventually("failed explanation") { devices.failNextMessage == nil }
            } else if detail == "ddi_install_failed" {
                devices.failNextMessage = "computer.command.results"
                await submit("first")
                try await eventually("failed result") { devices.failNextMessage == nil }
                await devices.peers.last!.receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"stop","command":{"type":"computer.stop"}}]}"#.utf8))
                try await eventually("stop after failed result") { replies("computer.command.results").count == 1 }
                try check(replies("input.text.append").isEmpty, "a stop does not deliver a stale explanation")
            }
            try check(try await press("first") == "failed", "\(detail) fails the command")
            try await eventually("\(detail) is explained on the call screen") { runtime.setupNotice?.contains("Xcode") == true }
            notices.append(runtime.setupNotice!)
            try await eventually("\(detail) is explained to ChatGPT") { replies("input.text.append").count == 1 }
            let reason = replies("input.text.append")[0]["text"] as? String ?? ""
            try check(reason.contains("nothing was sent") && reason.contains("developer disk image") && reason.contains("Xcode"),
                      "\(detail) tells ChatGPT the real reason")
            let order = devices.replies.compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["type"] as? String }
            try check(order.suffix(2) == ["computer.command.results", "input.text.append"], "\(detail) reason follows the result")
            try check(try await press("second") == "failed", "\(detail) still fails")
            try check(engine.steps.isEmpty, "\(detail) sends nothing to the device")
            engine.allowConnecting()
            try check(try await press("third") == "succeeded", "control works once the image is ready")
            try check(replies("input.text.append").count == 1, "\(detail) is explained to ChatGPT once in a call")
            try check(runtime.setupNotice == nil && engine.steps.count == 1, "\(detail) notice goes away when control works")
            await runtime.stop()
        }
        try check(notices[0] != notices[1] && notices[1] == notices[2], "a missing image and a failed mount are told apart")
    }

    private static func developerImageInScreenControl() async throws {
        for (status, detail) in imageFailures {
            let devices = Devices()
            let engine = DeviceEngine()
            engine.failConnecting(status, detail)
            let voice = ScreenControlVoice()
            voice.script = [#"{"type":"goal","text":"Tap the button"},{"type":"tap","x":0.5,"y":0.5}"#, #"{"type":"fail","text":"Connect to Xcode"}"#]
            let capture = Capture()
            let credentials = ScreenControlCredentials(box: Keychain())
            try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                       refresh: "mock", expiresAt: .distantFuture))
            let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                      screenShareCapture: capture.start, isLiveCallSupported: true,
                                      tunnel: engine.tunnel(), loadProfile: { CallProfile() }, loadMemories: { [] },
                                      dictationBackend: voice, bridgeAudioActivator: devices,
                                      onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                      screenControlSend: { try await voice.respond($0) })
            runtime.enteredForeground()
            runtime.screenUnlocked()
            try await runtime.restoreAccount()
            runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
            try await runtime.startCall()
            capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
            try await eventually("\(detail) dictation") { voice.emit != nil }
            voice.emit?(.final("tap the button"))
            try await eventually("\(detail) answer") { !voice.spoken.isEmpty }
            let told = voice.messages[1]
            try check(told.contains("tap(x: 0.5, y: 0.5) was not sent because the developer disk image") && told.contains("Xcode"),
                      "\(detail) tells ChatGPT the real reason")
            try check(!told.contains("may have partly run"), "\(detail) does not claim that the action may have run")
            try check(runtime.setupNotice?.contains("Xcode") == true, "\(detail) is explained on the call screen")
            try check(voice.spoken == ["Connect to Xcode"] && engine.steps.isEmpty, "\(detail) is spoken once and sends nothing")
            await runtime.stop()
        }
    }

    private static func developerImageBeforeCall() async throws {
        for (status, detail) in imageFailures {
            let engine = DeviceEngine()
            engine.failConnecting(status, detail)
            let runtime = Devices().runtime(engine: engine)
            do {
                try await runtime.openPrewarmedControlLink()
                throw Failure(scenario: "\(detail) before a call", line: #line)
            } catch let error as CellularControlError {
                try check(CellularControlNotification.failed(error).message.contains("Xcode"),
                          "\(detail) is explained when control is prepared before a call")
            }
        }
    }

    private static func liveControlDriverFrontApp() async throws {
        let engine = DeviceEngine()
        let grant = UUID()
        let deadline = ContinuousClock.now + .seconds(30)
        let channel = engine.ipc { _ in TunnelPorts(client: 49162, service: 49152) }
        try await channel.open(grantID: grant, expiresAt: deadline, purpose: .deviceControl)
        let driver = LiveControlDriver(ddi: .init(
            cachedPath: { nil }, fetchFresh: { _ in nil }, invalidateForRetry: {},
            recordFailure: { _ in }, recordSuccess: {}
        )) { _, _, _ in nil }
        driver.bind(channel: channel, grantID: grant, discover: engine.discover)
        try check(await driver.frontAppPID() == nil, "the front app is unknown before control connects")
        func tap() async -> ControlDeliveryOutcome {
            await driver.execute(.tap(x: 0.5, y: 0.5), stepID: UUID(), screenRevision: 1, deadline: deadline).outcome
        }
        try check(await tap() == .accepted, "control connects")
        try check(await driver.frontAppPID() == 70, "the front app comes from the control connection")
        engine.holdFrontApp()
        let query = Task { await driver.frontAppPID() }
        try await eventually("front app query") { engine.isHoldingFrontApp }
        query.cancel()
        let next = Task { await tap() }
        try await Task.sleep(for: .milliseconds(20))
        try check(engine.steps.count == 1, "a step waits for the front app query")
        engine.releaseFrontApp()
        try check(await next.value == .accepted && engine.steps.count == 2, "the step runs after the query")
        try check(!engine.events.contains("cancel") && engine.events.filter { $0 == "connect" }.count == 1,
                  "a cancelled query keeps the control connection")
        for loss in [ControlDeliveryOutcome.notSent, .failed] {
            engine.loseText(loss)
            let sent = engine.steps.count
            let typed = await driver.execute(.typeText(text: "서울 날씨", field: "search"), stepID: UUID(), screenRevision: 1, deadline: deadline)
            try check(typed.outcome == loss && typed.reason == .textUnconfirmed && engine.steps.count == sent + 1,
                      "lost text is reported and not typed again")
        }
        engine.loseText(nil)
        try check(await tap() == .accepted && engine.events.filter { $0 == "connect" }.count == 1,
                  "lost text keeps the control connection")
        let loaded = await driver.loadInstalledApps(limit: deadline)
        try check(loaded.map(\.name) == ["Safari", "Calculator"] && driver.installedApps == loaded,
                  "loadInstalledApps reads and caches installed apps on the live driver")
        try check(engine.events.filter { $0 == "connect" }.count == 1,
                  "loadInstalledApps reuses the active control connection")
        await driver.close()
        await channel.disarm(grantID: grant)
    }

    private static func chatGPTScreenControl() async throws {
        let devices = Devices()
        let voice = ScreenControlVoice()
        let capture = Capture()
        let gate = MemoryGate()
        let box = Keychain()
        let credentials = ScreenControlCredentials(box: box)
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { await gate.wait() }, memoryGraceTimeout: .zero,
                                  screenShareReconnectDelays: [.milliseconds(10)], dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await voice.respond($0) })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        box.setLocked(true)
        do {
            try await runtime.restoreAccount()
            throw Failure(scenario: "locked ScreenControl Keychain", line: #line)
        } catch SkydiveAuthError.storage {}
        try check(!runtime.restoredAccount, "locked Keychain allows restore retry")
        box.setLocked(false)
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        try await runtime.restoreAccount()
        try check(!runtime.isSignedIn, "ScreenControl tokens do not sign Skydive in")
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try check(runtime.isSignedIn, "ScreenControl credentials restored")
        try await runtime.startCall()
        capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await eventually("ScreenControl dictation") { voice.emit != nil }
        try check(runtime.canControl && !runtime.isPCAgentCallActive && devices.injectedConnections == 0,
                  "ScreenControl uses local control without a PC or WebRTC")
        await gate.waitUntilStarted()
        await gate.resolve([.init(text: "late approved", approved: true), .init(text: "unapproved note", approved: false)])
        try await eventually("ScreenControl late memories") { runtime.injectedMemoryState == .loaded(1) }
        devices.duringInput = {
            await runtime.enteredBackground()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                capture.shade = 200
            }
        }
        voice.emit?(.final("go home"))
        try await eventually("ScreenControl response") { !voice.spoken.isEmpty }
        try check(voice.spoken == ["Done"] && runtime.liveActivityText == "Open home", "goal and TTS")
        try check(devices.actions == [.home] && capture.encoded == [20, 200], "ScreenControl waits for the new app before encoding")
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        try check(runtime.diagnostics.screenControlSteps.allSatisfy { $0.contains(" still front=app ") }, "steps log how the screen was read")
        #endif
        devices.duringInput = nil
        runtime.enteredForeground()
        runtime.bridgeSpeechPlaybackDidFinish()
        voice.emit?(.final("open settings"))
        try await eventually("delayed SSE") { voice.release != nil }
        try check(await runtime.sendText("그래"), "an acknowledgement is accepted during work")
        try check(voice.requests == 3 && runtime.activeBridgeCall?.hasActiveTurn == true, "an acknowledgement keeps the work running")
        runtime.handleIncomingTaskEvent(BridgeTaskFinishedEvent(
            eventID: "notifier:other", source: "notifier", kind: "completed", agentID: "beta", agentName: "Beta",
            summary: "The weekly report is ready now."))
        let announcement = voice.spoken.last ?? ""
        try check(announcement.contains("weekly report"), "another task is announced during screen control")
        let working = runtime.activeBridgeCall?.screenControlTurn
        voice.emit?(.partial(announcement))
        voice.emit?(.final(announcement))
        try await Task.sleep(for: .milliseconds(40))
        try check(working != nil && runtime.activeBridgeCall?.screenControlTurn == working && voice.requests == 3,
                  "the announcement heard by the microphone does not interrupt screen control")
        runtime.bridgeSpeechPlaybackDidFinish()
        voice.emit?(.partial("그만해"))
        try await eventually("voice stop") { runtime.activeBridgeCall?.hasActiveTurn == false }
        voice.emit?(.final("그만해"))
        voice.release?.resume()
        voice.release = nil
        try check(await runtime.sendText("stop"), "stop is local")
        try check(voice.requests == 3 && devices.actions == [.home] && runtime.hasSession, "late commands discarded")
        runtime.updateCallAISelection(.init(chatGPTMode: .skydive))
        let firstID = runtime.connectionID!
        voice.emit = nil
        await runtime.interrupted(connectionID: firstID, routeLost: false)
        try check(runtime.isSignedIn, "ScreenControl reconnect uses active account")
        try await eventually("ScreenControl dictation resumes after selector change") {
            runtime.connectionID != firstID && runtime.activeBridgeCall?.screenControl != nil && voice.emit != nil
        }
        guard case .completed = await runtime.execute(.home) else { throw Failure(scenario: "resumed control", line: #line) }
        await runtime.stopControl()
        try check(!runtime.canControl && runtime.hasSession && devices.disarmed == devices.armed, "stop releases ScreenControl control")
        try await runtime.signOut()
        try check(capture.stops == 1 && devices.deactivated.count == 2 && !runtime.hasSession, "ScreenControl teardown")
        try check(voice.revoked, "mid-call sign-out attempts ScreenControl revocation despite selector change")
        try check(!runtime.isSignedIn && (try? credentials.load()) == nil, "ScreenControl sign-out clears credentials")
    }

    private static func screenControlMemories() async throws {
        let devices = Devices()
        let voice = ScreenControlVoice()
        let capture = Capture()
        let credentials = ScreenControlCredentials(box: Keychain())
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let saved = Box<[String]>([])
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { [] },
                                  saveMemory: { note, origin in
                                      if note.content == "실패" { throw MementoError.unavailable }
                                      await MainActor.run { saved.value.append("\(origin) \(note.topic)|\(note.content)") }
                                  },
                                  recallQuery: { query in
                                      MementoQueryResult(notes: [MementoNote(type: .fact, topic: "음식", content: "\(query): 김치찌개")],
                                                         filteredSensitiveCount: 0, elapsedMilliseconds: 1)
                                  },
                                  dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await voice.respond($0) })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try await runtime.startCall()
        capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await eventually("ScreenControl memory dictation") { voice.emit != nil }
        for (text, commands, answer, result) in [
            ("커피 취향 기억해 줘", #"{"type":"answer","text":"기억했어요"},{"type":"remember","topic":"선호","content":"아메리카노"}"#,
             "저장했어요", "기억했습니다 · 선호"),
            ("이것도 기억해 줘", #"{"type":"remember","topic":"메모","content":"실패"}"#, "저장하지 못했어요", "기억을 저장하지 못했습니다."),
            ("내가 좋아하는 음식은?", #"{"type":"recall","query":"좋아하는 음식"}"#, "김치찌개예요", "- [음식] 좋아하는 음식: 김치찌개")
        ] {
            voice.spoken.removeAll()
            voice.script = [commands, "{\"type\":\"answer\",\"text\":\"\(answer)\"}"]
            voice.emit?(.final(text))
            try await eventually("ScreenControl memory answer") { !voice.spoken.isEmpty && runtime.activeBridgeCall?.hasActiveTurn == false }
            try check(voice.spoken == [answer], "only the answer after the result is spoken: \(voice.spoken)")
            try check(voice.messages.last?.contains(result) == true, "the model sees what happened: \(result)")
            runtime.bridgeSpeechPlaybackDidFinish()
        }
        try check(saved.value == ["user_stated 선호|아메리카노"] && runtime.memoryNotice == "기억했습니다 · 선호",
                  "screen control saves through the same code as a voice call")
        guard case .live(let alone) = runtime.state else { throw Failure(scenario: "ScreenControl call", line: #line) }
        try check(alone.request.packet.instructions.contains("recall(query)") && !alone.request.packet.instructions.contains("send_message"),
                  "screen control does not offer agents without a Mac")
        await runtime.stop()

        let actions = StandInAgentActions()
        runtime.agentActions = actions
        voice.emit = nil
        try await runtime.startCall()
        capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await eventually("ScreenControl agent dictation") { voice.emit != nil }
        guard case .live(let live) = runtime.state else { throw Failure(scenario: "ScreenControl agent call", line: #line) }
        try check(live.request.packet.instructions.contains("send_message(to,text)"), "screen control offers agents with a Mac")
        for call in StandInAgentActions.everyCall {
            voice.spoken.removeAll()
            let names = CallAction.named(call.name)?.fields.map(\.name) ?? []
            let values = call.value.split(separator: "|", maxSplits: 1).map(String.init)
            let fields = [#""type":"\#(call.name)""#] + zip(names, values).map { #""\#($0)":"\#($1)""# }
            voice.script = ["{\(fields.joined(separator: ","))}", #"{"type":"answer","text":"네"}"#]
            voice.emit?(.final("\(call.name) \(call.value)"))
            try await eventually("ScreenControl \(call.name)") { !voice.spoken.isEmpty && runtime.activeBridgeCall?.hasActiveTurn == false }
            try check(actions.ran.last == call.ran && voice.spoken == ["네"], "\(call.name) runs in screen control: \(actions.ran)")
            try check(voice.messages.last?.contains("done: \(call.ran)") == true, "the model sees the result of \(call.name)")
            runtime.bridgeSpeechPlaybackDidFinish()
        }
        await runtime.stop()
    }

    private static func typedScreenControl() async throws {
        let devices = Devices()
        let voice = ScreenControlVoice()
        let model = TypedModel()
        let capture = Capture()
        let haptics = AppHaptics()
        let draft = CallTextDraft()
        let credentials = ScreenControlCredentials(box: Keychain())
        let saving = Box<[CheckedContinuation<Void, Never>]>([])
        let unsent = "Couldn’t send. Your message is back in the text field."
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("en", forKey: "language")
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, defaults: defaults, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { [] },
                                  saveMemory: { _, _ in
                                      await withCheckedContinuation { held in
                                          Task { @MainActor in saving.value.append(held) }
                                      }
                                  },
                                  screenShareReconnectDelays: [.milliseconds(10)], dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await model.respond($0) })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try await runtime.startCall()
        capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await eventually("typed call") { voice.emit != nil }

        func send(_ text: String) {
            draft.text = text
            Task { await draft.send(with: runtime, haptics: haptics) }
        }
        func sendHeld(_ text: String, _ reply: TypedModel.Reply) async throws {
            haptics.resetRecordedEvents()
            voice.spoken = []
            runtime.setupNotice = nil
            model.replies = [reply]
            model.holds = true
            send(text)
            try await eventually("request for \(text)") { model.held != nil }
            try check(draft.text.isEmpty && haptics.recordedEvents.isEmpty, "the field is empty while the message is on its way")
        }

        model.replies = [.working]
        send("open settings")
        try await eventually("a message is sent while the AI still works") { haptics.recordedEvents == [.replySent] }
        try check(draft.text.isEmpty && runtime.activeBridgeCall?.hasActiveTurn == true, "the field is empty during the work")

        model.replies = [.answer("Bluetooth is open")]
        send("no, bluetooth")
        try await eventually("a second message changes the work") { voice.spoken == ["Bluetooth is open"] }
        try await eventually("the changed work ends") { runtime.activeBridgeCall?.hasActiveTurn == false }
        try check(model.messages.last!.contains("User: open settings") && model.messages.last!.contains("User now: no, bluetooth"),
                  "the AI gets the second message with the first")
        try check(haptics.recordedEvents == [.replySent, .replySent] && draft.text.isEmpty && runtime.setupNotice == nil,
                  "a replaced message is not a failure")

        model.replies = [.working]
        send("open mail")
        try await eventually("work to stop") { haptics.recordedEvents.count == 3 }
        let requests = model.messages.count
        send("stop")
        try await eventually("a typed stop ends the work") { runtime.activeBridgeCall?.hasActiveTurn == false }
        try await eventually("a typed stop is accepted") { haptics.recordedEvents.count == 4 }
        try check(model.messages.count == requests && runtime.goalText == "Stopped" && draft.text.isEmpty &&
                  haptics.recordedEvents.allSatisfy { $0 == .replySent }, "a typed stop is not a request")

        haptics.resetRecordedEvents()
        voice.spoken = []
        model.replies = [.remember("green")]
        send("remember my tea")
        try await eventually("a memory is being saved") { !saving.value.isEmpty && haptics.recordedEvents == [.replySent] }
        model.replies = [.answer("Mail is open")]
        send("open mail too")
        try await eventually("a message goes out while a memory is being saved") { voice.spoken == ["Mail is open"] }
        try check(model.messages.last!.contains("User: remember my tea") && model.messages.last!.contains(#""state":"running""#),
                  "the AI knows the memory is still being saved")
        saving.value[0].resume()
        try await eventually("the work ends after the save") { runtime.activeBridgeCall?.hasActiveTurn == false }
        try await Task.sleep(for: .milliseconds(20))
        try check(saving.value.count == 1 && haptics.recordedEvents == [.replySent, .replySent] && voice.spoken == ["Mail is open"] &&
                  draft.text.isEmpty && runtime.setupNotice == nil, "the save finishes once and nothing is reported twice")
        runtime.bridgeSpeechPlaybackDidFinish()

        try await sendHeld("open maps", .working)
        model.replies = [.answer("Photos is open")]
        runtime.bridgeSpeechPlaybackDidFinish()
        voice.emit?(.final("open photos"))
        try await eventually("speech replaces a typed message") { voice.spoken == ["Photos is open"] }
        model.release()
        try await eventually("the replaced message reports once") { !haptics.recordedEvents.isEmpty }
        try check(haptics.recordedEvents == [.replySent] && draft.text.isEmpty && runtime.setupNotice == nil,
                  "a message replaced by speech before the AI answers is not a failure")
        runtime.bridgeSpeechPlaybackDidFinish()

        try await sendHeld("open clock", .working)
        send("stop")
        try await eventually("stop before the AI answers") { runtime.activeBridgeCall?.hasActiveTurn == false }
        model.release()
        try await eventually("the stopped message reports") { haptics.recordedEvents.count == 2 }
        try check(haptics.recordedEvents == [.replySent, .replySent] && draft.text.isEmpty && runtime.setupNotice == nil &&
                  runtime.activeBridgeCall?.hasActiveTurn == false, "a message stopped on its way does not come back")

        try await sendHeld("open notes", .status(503))
        draft.text = "and write"
        model.release()
        try await eventually("a failed message reports") { !haptics.recordedEvents.isEmpty }
        let busy = "ChatGPT is unavailable. Try again later."
        try check(haptics.recordedEvents == [.replyFailed] && draft.text == "open notes and write",
                  "a failed message comes back in front of newer text")
        try check(runtime.setupNotice == busy && voice.spoken == [busy], "the failure is shown and spoken once")
        runtime.bridgeSpeechPlaybackDidFinish()

        haptics.resetRecordedEvents()
        voice.spoken = []
        model.replies = [.cut]
        send("open notes")
        try await eventually("work that fails later") { voice.spoken == [busy] }
        try await eventually("the later failure ends the turn") { runtime.activeBridgeCall?.hasActiveTurn == false }
        try check(haptics.recordedEvents == [.replySent] && draft.text.isEmpty, "work that fails after sending does not undo the send")
        runtime.bridgeSpeechPlaybackDidFinish()

        try await sendHeld("open music", .offline)
        let firstID = runtime.connectionID
        voice.emit = nil
        model.release()
        try await eventually("a message sent offline comes back") { draft.text == "open music" }
        try check(haptics.recordedEvents == [.replyFailed] && runtime.setupNotice == unsent, "the app says the message was not sent")
        try await eventually("the call reconnects") {
            runtime.connectionID != nil && runtime.connectionID != firstID && voice.emit != nil
        }
        try check(draft.text == "open music" && runtime.setupNotice == unsent, "the message waits for the new connection")
        model.replies = [.answer("Music is open")]
        send(draft.text)
        try await eventually("the message is sent again") { voice.spoken == ["Music is open"] }
        try await eventually("the notice goes away") { runtime.setupNotice == nil }
        try check(haptics.recordedEvents == [.replyFailed, .replySent] && draft.text.isEmpty, "the second try succeeds")

        try await sendHeld("open books", .working)
        draft.discard()
        await runtime.stop()
        model.release()
        try await Task.sleep(for: .milliseconds(20))
        try check(haptics.recordedEvents.isEmpty && draft.text.isEmpty && runtime.setupNotice == nil,
                  "hanging up drops a message on its way without a failure")
    }

    private static func typedPCAgent() async throws {
        let devices = Devices()
        let session = TypedPCSession()
        let haptics = AppHaptics()
        let draft = CallTextDraft()
        let runtime = devices.runtime(bridgeSession: { session })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        runtime.setPCBridgeStatus(.reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha")]))
        runtime.updateCallAISelection(.init(backend: .pcAgent, pcAgentID: "alpha"))
        try await runtime.startCall()
        func send(_ text: String) async throws {
            let count = session.sends.count
            draft.text = text
            Task { await draft.send(with: runtime, haptics: haptics) }
            try await eventually("sending \(text)") { session.sends.count == count + 1 }
        }

        try await send("first")
        try await send("second")
        try check(draft.text.isEmpty, "the field is free while the Mac receives a message")
        draft.text = "third"
        session.sends[0].result.resume(returning: false)
        try await eventually("the first failure") { draft.text == "first third" }
        session.sends[1].result.resume(returning: false)
        try await eventually("the second failure") { haptics.recordedEvents.count == 2 }
        try check(draft.text == "first second third" && haptics.recordedEvents == [.replyFailed, .replyFailed],
                  "failed messages come back in order")
        try check(runtime.activeBridgeCall?.hasActiveTurn == false && runtime.activeBridgeCall?.awaitingAnswer == false,
                  "two failed messages leave no work running")

        Task { await draft.retry(with: runtime, haptics: haptics) }
        try await eventually("retry") { session.sends.count == 3 }
        try check(session.sends[2].text == "second" && draft.text == "first third", "a retried message leaves the field")
        session.sends[2].result.resume(returning: true)
        try await eventually("retry accepted") { haptics.recordedEvents.count == 3 }
        try check(draft.text == "first third" && haptics.recordedEvents.last == .replySent, "the rest stays")

        try await send("fourth")
        try await send("fifth")
        session.sends[4].result.resume(returning: true)
        try await eventually("the later message arrives first") { haptics.recordedEvents.count == 4 }
        session.sends[3].result.resume(returning: false)
        try await eventually("the earlier message fails") { draft.text == "fourth" }
        try check(runtime.activeBridgeCall?.hasActiveTurn == true, "a failure keeps the work of another message")
        draft.text = "stop"
        await draft.send(with: runtime, haptics: haptics)
        try check(session.stops == 1 && session.sends.count == 5 && draft.text.isEmpty, "a typed stop ends the work on the Mac")
        draft.discard()
        await runtime.stop()
    }

    private static func typedSkydive() async throws {
        let devices = Devices()
        let haptics = AppHaptics()
        let draft = CallTextDraft()
        let runtime = devices.runtime()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()
        devices.failDataChannelSend = true
        draft.text = "hello"
        await draft.send(with: runtime, haptics: haptics)
        try check(draft.text == "hello" && runtime.setupNotice != nil && haptics.recordedEvents == [.replyFailed],
                  "a message that ChatGPT did not get comes back with a notice")
        devices.failDataChannelSend = false
        await draft.send(with: runtime, haptics: haptics)
        try check(draft.text.isEmpty && runtime.setupNotice == nil && haptics.recordedEvents == [.replyFailed, .replySent],
                  "sending again clears the field and the notice")
        await runtime.stop()
    }

    private static func screenControlReasoning() async throws {
        let devices = Devices()
        let voice = ScreenControlVoice()
        voice.rejectsReasoning = true
        let capture = Capture()
        let credentials = ScreenControlCredentials(box: Keychain())
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { [] },
                                  screenShareReconnectDelays: [.milliseconds(10)], dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await voice.respond($0) })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))

        func ask(_ count: Int) async throws {
            try await eventually("ScreenControl reasoning dictation") { voice.emit != nil }
            voice.emit?(.final("go home"))
            try await eventually("ScreenControl reasoning answer") { voice.spoken.count == count }
            runtime.bridgeSpeechPlaybackDidFinish()
        }
        func call() async throws {
            voice.emit = nil
            try await runtime.startCall()
            capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        }

        try await call()
        try await ask(1)
        try check(voice.efforts == ["low", nil], "a rejected reasoning effort is dropped and the request repeated")
        let firstID = runtime.connectionID!
        voice.emit = nil
        await runtime.interrupted(connectionID: firstID, routeLost: false)
        try await eventually("ScreenControl reasoning reconnect") { runtime.connectionID != nil && runtime.connectionID != firstID }
        try await ask(2)
        try check(voice.efforts == ["low", nil, nil], "a reconnected call still leaves out the reasoning effort")
        await runtime.stop()
        try await call()
        try await ask(3)
        try check(voice.efforts == ["low", nil, nil, "low", nil], "a new call asks for low reasoning effort again")
        await runtime.stop()
    }

    private static func screenControlReconnectContext() async throws {
        let devices = Devices()
        let voice = ScreenControlVoice()
        voice.cuts = true
        let capture = Capture()
        let credentials = ScreenControlCredentials(box: Keychain())
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { [] },
                                  screenShareReconnectDelays: [.milliseconds(10)], dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await voice.respond($0) })
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))

        func call() async throws {
            voice.emit = nil
            try await runtime.startCall()
            capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
            try await eventually("ScreenControl cut dictation") { voice.emit != nil }
        }

        try await call()
        let firstID = runtime.connectionID!
        let emit = voice.emit
        voice.emit = nil
        emit?(.final("go home"))
        try await eventually("a cut response reconnects") {
            runtime.connectionID != nil && runtime.connectionID != firstID && voice.emit != nil
        }
        try check(devices.actions == [.home] && voice.messages.count == 1, "a complete action runs before the cut and is not sent again")
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let line = runtime.diagnostics.screenControlSteps.last ?? ""
        try check(line.hasPrefix("T1 cap=") && line.contains("ms full=- ") && !line.contains("first=-") && line.hasSuffix(" home"),
                  "a cut step logs the time to the first action")
        #endif
        voice.emit?(.final("continue"))
        try await eventually("answer after the cut") { voice.spoken.last == "Done" }
        try check(voice.messages[1].contains("User: go home") && voice.messages[1].contains("Actions already dispatched: home") &&
                  voice.messages[1].contains("User now: continue"), "a reconnected call says which actions ran")
        runtime.bridgeSpeechPlaybackDidFinish()
        voice.messages = []
        try await eventually("dictation after the answer") { voice.emit != nil }
        voice.emit?(.final("go home"))
        try await eventually("second cut") { devices.actions.count == 2 }
        await runtime.stop()
        try await call()
        voice.emit?(.final("something else"))
        try await eventually("answer in a new call") { voice.messages.count == 2 }
        try check(!voice.messages[1].contains("go home") && !voice.messages[1].contains("already dispatched"),
                  "a new call starts without the earlier context")
        await runtime.stop()
    }

    private static func screenControlEarlyAppOpen() async throws {
        let apps: [InstalledAppEntry] = [
            .init(bundleID: "com.apple.mobilesafari", name: "Safari", path: "/Applications/MobileSafari.app"),
            .init(bundleID: "com.apple.calculator", name: "Calculator", path: "/Applications/Calculator.app"),
            .init(bundleID: "com.apple.mobilenotes", name: "Notes", path: "/Applications/MobileNotes.app"),
            .init(bundleID: "com.apple.MobileSMS", name: "Messages", path: "/Applications/MobileSMS.app"),
            .init(bundleID: "com.apple.Passbook", name: "Wallet", path: "/Applications/Passbook.app"),
            .init(bundleID: "com.apple.mobileslideshow", name: "Photos", path: "/Applications/MobileSlideShow.app"),
            .init(bundleID: "org.example.kakaotalk", name: "KakaoTalk", path: "/Applications/KakaoTalk.app"),
            .init(bundleID: "org.example.youtube", name: "YouTube", path: "/Applications/YouTube.app")
        ]
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ko", forKey: "language")

        let devices = Devices()
        let voice = ScreenControlVoice()
        let capture = Capture()
        let credentials = ScreenControlCredentials(box: Keychain())
        try credentials.save(.init(clientID: "fixture", subject: "mock", access: "mock",
                                   refresh: "mock", expiresAt: .distantFuture))
        let runtime = CallRuntime(authStore: devices.auth, transport: devices, keychain: devices.keychain,
                                  screenShareCapture: capture.start, defaults: defaults, isLiveCallSupported: true,
                                  tunnel: devices, controlDriver: devices, loadProfile: { CallProfile() },
                                  loadMemories: { [] },
                                  dictationBackend: voice, bridgeAudioActivator: devices,
                                  onBridgeSpeak: { voice.spoken.append($0) }, screenControlCredentials: credentials,
                                  screenControlSend: { try await voice.respond($0) },
                                  loadInstalledApps: { apps },
                                  earlyAppOpenSettleDelay: .milliseconds(80))
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.restoreAccount()
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try await runtime.startCall()
        capture.ready(ScreenVideoLayout(screenWidth: 1024, screenHeight: 768)!)
        try await eventually("early open dictation and apps loaded") {
            voice.emit != nil && runtime.activeBridgeCall?.installedApps.count == apps.count
        }

        for singleChunkStop in [
            "사파리 열어서 멈춰",
            "사파리 열어서 아니 멈춰",
            "사파리 열고 멈춰",
            "사파리 열어 줘 멈춰",
            "Open Safari and stop",
            "Open Safari, stop"
        ] {
            devices.actions.removeAll()
            voice.emit?(.partial(singleChunkStop))
            try await eventually("single-chunk stop intercepted for \(singleChunkStop)") {
                runtime.goalText == "중지됨" && runtime.activeBridgeCall?.partialStopInCycle == singleChunkStop
            }
            try await Task.sleep(for: .milliseconds(100))
            try check(devices.actions.isEmpty && runtime.activeBridgeCall?.earlyOpen == nil,
                      "single-chunk stop never opens an app: \(singleChunkStop)")
            voice.emit?(.final(singleChunkStop))
            try await Task.sleep(for: .milliseconds(40))
            try check(devices.actions.isEmpty && voice.requests == 0,
                      "single-chunk stop consumes final without calling model: \(singleChunkStop)")
        }

        devices.actions.removeAll()
        voice.emit?(.final("사파리 열어서 멈춰"))
        try await Task.sleep(for: .milliseconds(40))
        try check(devices.actions.isEmpty && voice.requests == 0,
                  "direct final app-open stop without prior partial makes zero actions and zero model calls")

        devices.actions.removeAll()
        voice.script = [#"{"type":"answer","text":"음악 멈췄어요"}"#]
        voice.emit?(.partial("유튜브 켜서 음악"))
        try await eventually("single-chunk early open with object word") {
            devices.actions == [.openApp(name: "YouTube", bundleID: "org.example.youtube")]
        }
        voice.emit?(.partial("유튜브 켜서 음악 멈춰 줘"))
        try await Task.sleep(for: .milliseconds(30))
        try check(runtime.activeBridgeCall?.partialStopInCycle == nil,
                  "object word before stop phrase is kept even when partial included object word")
        voice.emit?(.final("유튜브 켜서 음악 멈춰 줘"))
        try await eventually("object-bearing request after single-chunk open reaches model") {
            voice.spoken.last == "음악 멈췄어요" && runtime.activeBridgeCall?.hasActiveTurn == false
        }
        runtime.bridgeSpeechPlaybackDidFinish()
        devices.actions.removeAll()
        voice.spoken.removeAll()
        voice.messages.removeAll()
        voice.requests = 0

        @MainActor
        final class InputGate {
            var continuation: CheckedContinuation<Void, Never>?
            var cancelled = false
            func cancel() {
                cancelled = true
                continuation?.resume()
                continuation = nil
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }
        let gate = InputGate()
        func holdNextInput() {
            gate.cancelled = false
            gate.continuation = nil
            devices.duringInput = {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        gate.continuation = cont
                    }
                } onCancel: {
                    Task { @MainActor in
                        gate.cancel()
                    }
                }
            }
        }
        func releaseInput() {
            devices.duringInput = nil
            gate.release()
        }

        holdNextInput()
        voice.emit?(.partial("사파리"))
        try check(devices.actions.isEmpty && voice.requests == 0, "app name alone does not open")
        voice.emit?(.partial("사파리 열어서"))
        try await eventually("early open dispatched while speaking") {
            devices.actions == [.openApp(name: "Safari", bundleID: "com.apple.mobilesafari")] && gate.continuation != nil
        }
        voice.emit?(.partial("사파리 열어서 아니 말고 계산기 열어서"))
        voice.emit?(.partial("유튜브 켜서"))
        try await Task.sleep(for: .milliseconds(30))
        try check(devices.actions.count == 1 && voice.requests == 0, "at most one early open per utterance even if partials change")

        voice.script = [#"{"type":"open_app","app_name":"Calculator"}"#, #"{"type":"answer","text":"계산기를 열었어요"}"#]
        voice.emit?(.final("사파리 열어서 아니 말고 계산기 열어 줘"))
        try await Task.sleep(for: .milliseconds(30))
        try check(!gate.cancelled && voice.requests == 0, "final utterance awaits in-flight early open instead of cancelling it")
        releaseInput()
        try await eventually("mismatch recovery completes") {
            voice.spoken.last == "계산기를 열었어요" && runtime.activeBridgeCall?.hasActiveTurn == false
        }
        try check(devices.actions == [
            .openApp(name: "Safari", bundleID: "com.apple.mobilesafari"),
            .openApp(name: "Calculator", bundleID: nil)
        ], "mismatch recovery runs early Safari open then AI opens Calculator")
        try check(voice.messages.first?.contains("While the user was still speaking, Safari was opened early after hearing \"사파리 열어서\".") == true,
                  "AI is explicitly told which app was opened early")
        runtime.bridgeSpeechPlaybackDidFinish()

        devices.actions.removeAll()
        voice.spoken.removeAll()
        voice.messages.removeAll()
        let requestsBeforeEmpty = voice.requests
        voice.emit?(.partial("사파리 열어서"))
        try await eventually("early open before empty final") { devices.actions.count == 1 }
        voice.emit?(.final(""))
        try await Task.sleep(for: .milliseconds(20))
        voice.emit?(.partial("계산기 열어서"))
        try await Task.sleep(for: .milliseconds(20))
        try check(devices.actions.count == 1 && voice.requests == requestsBeforeEmpty,
                  "empty final does not allow a second early open")
        _ = await runtime.stopPCAgentCurrentTurn()

        devices.actions.removeAll()
        voice.spoken.removeAll()
        voice.script = nil
        let requestsBeforeWorking = voice.requests
        let savedRequests = voice.requests
        voice.requests = 2
        voice.emit?(.final("late approved 홈으로 가 줘"))
        try await eventually("AI turn held in progress") {
            runtime.activeBridgeCall?.hasActiveTurn == true && voice.release != nil
        }
        voice.emit?(.partial("사파리 열어서"))
        try await Task.sleep(for: .milliseconds(30))
        try check(devices.actions.isEmpty, "no early app open while AI turn is already active")
        _ = await runtime.stopPCAgentCurrentTurn()
        voice.release?.resume()
        voice.release = nil
        voice.requests = savedRequests
        try check(voice.requests == requestsBeforeWorking, "working check restored request counter")

        devices.actions.removeAll()
        voice.messages.removeAll()
        let requestsBeforeActive = voice.requests
        voice.script = [#"{"type":"answer","text":"완료"}"#]
        holdNextInput()
        let reqCount = voice.requests
        voice.emit?(.partial("사파리 열어서"))
        try await eventually("early open held for stop test") {
            devices.actions == [.openApp(name: "Safari", bundleID: "com.apple.mobilesafari")] && gate.continuation != nil
        }
        voice.emit?(.partial("사파리 열어서 멈춰"))
        try await eventually("stop cancels in-flight early open immediately") {
            gate.cancelled && runtime.goalText == "중지됨" && runtime.activeBridgeCall?.earlyOpen == nil
        }
        voice.emit?(.final("사파리 열어서 멈춰"))
        try await Task.sleep(for: .milliseconds(40))
        try check(voice.requests == reqCount && runtime.activeBridgeCall?.hasActiveTurn == false,
                  "stop during in-flight early open makes zero model calls")
        devices.duringInput = nil

        devices.actions.removeAll()
        voice.emit?(.partial("Open Safari"))
        try await eventually("pending settle wait scheduled") { runtime.activeBridgeCall?.earlyOpenWaitTask != nil }
        voice.emit?(.partial("Open Safari stop"))
        try await eventually("stop cancels pending settle wait") {
            runtime.activeBridgeCall?.earlyOpenWaitTask == nil && runtime.goalText == "중지됨"
        }
        try await Task.sleep(for: .milliseconds(120))
        voice.emit?(.final("Open Safari stop"))
        try await Task.sleep(for: .milliseconds(30))
        try check(devices.actions.isEmpty && voice.requests == requestsBeforeActive,
                  "stop during pending settle wait never opens app or calls model")

        devices.actions.removeAll()
        holdNextInput()
        voice.emit?(.partial("사파리 열어서"))
        try await eventually("early open held for final-wait stop") {
            devices.actions.count == 1 && gate.continuation != nil
        }
        voice.emit?(.final("사파리 열어서 날씨 봐 줘"))
        try await eventually("final turn waiting on early open") { runtime.activeBridgeCall?.hasActiveTurn == true }
        _ = await runtime.stopPCAgentCurrentTurn()
        try await eventually("stop cancels final turn awaiting early open") {
            gate.cancelled && runtime.activeBridgeCall?.hasActiveTurn == false && runtime.goalText == "중지됨"
        }
        try check(voice.requests == requestsBeforeActive, "stop while awaiting early open makes zero model calls")
        devices.duringInput = nil

        devices.actions.removeAll()
        voice.script = [#"{"type":"answer","text":"음악 멈췄어요"}"#]
        voice.emit?(.partial("유튜브 켜서"))
        try await eventually("youtube early open") {
            devices.actions == [.openApp(name: "YouTube", bundleID: "org.example.youtube")]
        }
        voice.emit?(.partial("유튜브 켜서 음악 멈춰 줘"))
        try await Task.sleep(for: .milliseconds(30))
        try check(runtime.activeBridgeCall?.partialStopInCycle == nil,
                  "app request containing stop word after noun is not intercepted as stop")
        voice.emit?(.final("유튜브 켜서 음악 멈춰 줘"))
        try await eventually("music stop request reaches model") { voice.spoken.last == "음악 멈췄어요" }
        runtime.bridgeSpeechPlaybackDidFinish()

        let requestsBeforeSensitive = voice.requests
        for (partial1, partial2, expectedApp) in [
            ("메모 열어서", "메모 열어서 비밀번호 입력해 줘", ControlStep.openApp(name: "Notes", bundleID: "com.apple.mobilenotes")),
            ("카카오톡 열어서", "카카오톡 열어서 친구한테 메시지 전송해 줘", ControlStep.openApp(name: "KakaoTalk", bundleID: "org.example.kakaotalk")),
            ("지갑 열어서", "지갑 열어서 카드로 결제해 줘", ControlStep.openApp(name: "Wallet", bundleID: "com.apple.Passbook")),
            ("사진 열어서", "사진 열어서 최근 사진 삭제해 줘", ControlStep.openApp(name: "Photos", bundleID: "com.apple.mobileslideshow"))
        ] {
            devices.actions.removeAll()
            voice.emit?(.partial(partial1))
            try await eventually("undoable open for \(partial1)") { devices.actions == [expectedApp] }
            voice.emit?(.partial(partial2))
            try await Task.sleep(for: .milliseconds(30))
            try check(devices.actions == [expectedApp] && voice.requests == requestsBeforeSensitive,
                      "only openApp runs before final for \(partial2): \(devices.actions)")
            _ = await runtime.stopPCAgentCurrentTurn()
            voice.emit?(.final(""))
        }

        devices.actions.removeAll()
        for sensitiveOnly in [
            "메모에 비밀번호 입력해 줘",
            "카카오톡으로 안부 전송해 줘",
            "지갑에서 카드로 결제해 줘",
            "사진에서 최근 사진 삭제해 줘",
            "Type my password in Notes",
            "Send hello in Messages",
            "Pay invoice in Wallet",
            "Delete photo in Photos"
        ] {
            voice.emit?(.partial(sensitiveOnly))
        }
        try await Task.sleep(for: .milliseconds(120))
        try check(devices.actions.isEmpty && voice.requests == requestsBeforeSensitive,
                  "sensitive partials never trigger any action or model call before final")

        devices.actions.removeAll()
        holdNextInput()
        voice.emit?(.partial("사파리 열어서"))
        try await eventually("early open held for UI stopControl") {
            devices.actions.count == 1 && gate.continuation != nil
        }
        await runtime.stopControl()
        try await eventually("UI stopControl cancels in-flight early open") {
            gate.cancelled && !runtime.canControl && runtime.activeBridgeCall?.earlyOpen == nil
        }
        try check(voice.requests == requestsBeforeSensitive, "UI stopControl makes zero model calls")
        devices.duringInput = nil

        await runtime.stop()
    }

    private static func revocationTimeout() async throws {
        let english = "Ended the call because Mac connection couldn't be verified."
        for (language, notice, reconnect) in [
            ("ko", "Mac 연결을 확인하지 못해 통화를 끝냈습니다", false),
            ("en", english, false),
            ("en", english, true)
        ] {
            let suite = UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(language, forKey: "language")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: dir)
            }
            let store = BridgeLocalStore(directory: dir)
            try await store.update {
                $0.bridgeURL = "https://bridge.example.test"
                $0.grantVersion = "grant"
            }
            let devices = Devices()
            var deletes = 0
            var audioReleased = false
            let client = BridgeClient(store: store, keyStore: InMemoryBridgeKeyStore(), transport: { request in
                let body = #"{"call_id":"one","agent_id":"alpha","status":"active"}"#
                let status = await MainActor.run {
                    if request.httpMethod == "POST" { return 201 }
                    deletes += 1
                    audioReleased = !devices.policies.isEmpty && devices.deactivated == devices.policies
                    return 503
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status,
                                                         httpVersion: nil, headerFields: nil)!)
            })
            let (bytes, output) = AsyncThrowingStream<UInt8, Error>.makeStream()
            #if canImport(os)
            let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            #else
            let clock = Mutex(ContinuousClock.now)
            #endif
            var opens = 0
            var recoverNext = false
            var spoken = [String]()
            let runtime = devices.runtime(defaults: defaults, bridgeSession: {
                BridgeCallSession(client: client, reconnectDelay: .milliseconds(5), now: { clock.withLock { $0 } }) { _ in
                    let status = await MainActor.run {
                        opens += 1
                        if recoverNext {
                            recoverNext = false
                            return 200
                        }
                        return reconnect && opens > 1 ? 503 : 200
                    }
                    return (status, bytes)
                }
            }, onSpeak: { spoken.append($0) })
            runtime.enteredForeground()
            runtime.screenUnlocked()
            runtime.setPCBridgeStatus(.reachable(agents: [BridgeAgent(id: "alpha", name: "Alpha")]))
            runtime.updateCallAISelection(.init(backend: .pcAgent, pcAgentID: "alpha"))
            try await runtime.startCall()
            try check(runtime.isPCAgentCallActive, "PC call before timeout")
            if reconnect {
                output.finish()
                try await eventually("persistent SSE outage") { opens >= 3 }
                clock.withLock { $0 += .seconds(599) }
                recoverNext = true
                let previous = opens
                try await eventually("recovery and another outage") { opens >= previous + 3 }
                try check(runtime.isPCAgentCallActive && spoken.isEmpty, "call survives 599 seconds of 503")
                clock.withLock { $0 += .seconds(599) }
                let afterRecovery = opens
                try await eventually("new deadline after recovery") { opens > afterRecovery }
                try check(runtime.isPCAgentCallActive && spoken.isEmpty, "successful SSE resets 503 deadline")
                clock.withLock { $0 += .seconds(1) }
            } else {
                let event = #"data: {"reason":"revocation_check_timeout"}"#
                for byte in ("id: 1\nevent: stopped\n" + event + "\n\n").utf8 { output.yield(byte) }
            }
            try await eventually("timeout notice") { !spoken.isEmpty }
            try check(runtime.setupNotice == notice && runtime.inkText == notice, "visible timeout reason")
            try check(spoken == [notice] && runtime.spokenInkText == notice, "spoken timeout reason")
            try check(!runtime.hasSession && runtime.state == .ended(.remoteEnded) && runtime.canStart,
                      "ready for another call")
            try await runtime.startCall()
            try check(runtime.isPCAgentCallActive && runtime.setupNotice == nil && runtime.inkText == nil, "dial after timeout")
            let stop = Task { await runtime.stop() }
            defer { stop.cancel() }
            try await eventually("hang up without waiting for 503 retries") {
                deletes > 0 && !runtime.stopping && !runtime.hasSession
            }
            await stop.value
            try check(audioReleased && deletes == 1, "audio released before single DELETE")
            try check(runtime.state == .ended(.ownerStop) && runtime.canStart, "503 does not block redial")
            try await runtime.startCall()
            try check(runtime.isPCAgentCallActive, "dial after failed DELETE")
            await runtime.stop()
            output.finish()
        }
    }

    private static func preview() async throws {
        let d = Devices()
        let runtime = d.runtime(live: CallRuntime.webRTCLinked)
        try check(d.noSideEffects, "initialization does not open browser, microphone, transport or VPN")
        try await runtime.restoreAccount()
        try await runtime.refreshSummary()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try check(d.noSideEffects && !runtime.isSignedIn, "local preview only")
        #if !canImport(WebRTC)
        try check(!runtime.isLiveCallSupported && !runtime.canStart, "unlinked preview")
        try await runtime.signIn()
        do {
            try await runtime.startCall()
            throw Failure(scenario: "unlinked dial", line: #line)
        } catch CallRuntime.Failure.unavailable {}
        try check(d.posts.isEmpty && d.micRequests == 0, "sign-in cannot enable absent WebRTC")
        #endif
        let saved = Devices()
        try await saved.auth.signIn(session: .init(
            accessToken: "expired", refreshToken: "saved", accountID: nil, expiresAt: .distantPast
        ))
        let restored = saved.runtime(direct: true)
        try await restored.restoreAccount()
        try check(restored.isSignedIn && saved.noSideEffects, "restore expired local session without refresh")
        try await restored.startCall()
        try check(saved.refreshCount == 1 && saved.injectedConnections == 1, "refresh only on dial")
        try await restored.signOut()
        try check(!restored.isSignedIn && restored.state == .ended(.ownerStop) && saved.keychain.read(account: "session") == nil,
                  "logout stops call and erases keychain")
    }

    private static func authAndMedia() async throws {
        let d = Devices()
        let runtime = d.runtime()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        do {
            try await runtime.startCall()
            throw Failure(scenario: "anonymous call", line: #line)
        } catch SkydiveAuthError.unauthorized {}
        try check(d.noSideEffects && runtime.state == .idle, "anonymous dial rejected")
        try await runtime.signIn()
        try check(d.browserCount == 1 && d.exchanges == 1 && runtime.canStart && d.posts.isEmpty,
                  "explicit PKCE login without dialing")
        try await runtime.refreshSummary()
        let expected = try CallContextLoader.remainingBudgetBytes(
            baseRules: CallRuntime.baseRules, profile: d.context.profile, memories: d.context.memories
        )
        try check(runtime.summary?.remainingBudgetBytes == expected && runtime.summary?.skills == 1 &&
                  runtime.summary?.memories == 1 && runtime.summary?.hasPrompt == true, "12 KiB instruction budget")
        #if canImport(os)
        let changed = OSAllocatedUnfairLock(initialState: false)
        #else
        let changed = Mutex(false)
        #endif
        withObservationTracking {
            _ = runtime.state
        } onChange: {
            changed.withLock { $0 = true }
        }
        try await runtime.startCall()
        guard case .live(let live) = runtime.state, let first = d.peers.first, let post = d.posts.first,
              let firstID = runtime.connectionID else { throw Failure(scenario: "live call", line: #line) }
        try check(changed.withLock { $0 } && d.posts.count == 1 && d.policies == [.a2dpMediaCoexistence] &&
                  d.armed.isEmpty && !runtime.canControl, "observable live audio without control")
        let payload = String(decoding: post, as: UTF8.self)
        try check(payload.contains("기온 확인") && payload.contains("서울") && !payload.contains("private") &&
                  !payload.contains("disabled") && live.request.packet.instructions.utf8.count + expected == 12288,
                  "sent packet matches displayed budget")
        await first.receive(Data(#"{"type":"turn.completed"}"#.utf8))
        guard case .live(let next) = runtime.state else { throw Failure(scenario: "turn", line: #line) }
        try check(next.turn == live.turn + 1, "channel events reach coordinator")
        await first.receive(Data(#"{"type":"computer.confirm","id":"ask","summary":"Continue?"}"#.utf8))
        try await eventually("no screen") { d.replies.count == 1 }
        try check(!runtime.canControl && runtime.ownerConsent == nil && d.armed.isEmpty,
                  "audio-only call has no control")
        runtime.updateCallAISelection(.init(chatGPTMode: .screenControl))
        try check(runtime.isSignedIn, "Skydive keeps its active account when selection changes")
        await first.disconnect()
        guard case .reconnecting(_, 0) = runtime.state else { throw Failure(scenario: "ICE failure", line: #line) }
        try check(runtime.connectionID == nil && d.posts.count == 1 && d.deactivated == d.policies,
                  "ICE failure tears down media and waits for owner")
        try await runtime.startCall(audioMode: .bluetoothHandsFree, resume: true)
        try check(runtime.connectionID != nil && runtime.connectionID != firstID && d.policies.last == .bluetoothHandsFree,
                  "owner resume applies current HFP policy")
        runtime.updateCallAISelection(.init(chatGPTMode: .skydive))
        await first.disconnect()
        try check(runtime.connectionID != nil && d.posts.count == 2, "stale ICE event ignored")
        await runtime.stop()
        try check(runtime.state == .ended(.ownerStop) && d.deactivated == d.policies, "stop releases matching audio policy")
    }

    private static func control() async throws {
        let d = Devices()
        let runtime = d.runtime()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()
        try check(d.armed.isEmpty, "no route before screen sharing")
        try check(!runtime.canControl, "voice only")
        try await runtime.startCall(computerVideoSize: (400, 800))
        guard case .completed = await runtime.execute(.tap(x: 0.3, y: 0.5)), let grant = d.armed.first else {
            throw Failure(scenario: "immediate input", line: #line)
        }
        try check(runtime.ownerConsent == nil && d.actions.count == 1, "no startup question")
        await runtime.screenLocked()
        try check(!runtime.canControl && d.disarmed == [grant] && !runtime.hasSession &&
                  runtime.state == .ended(.ownerStop) && runtime.connectionID == nil &&
                  d.deactivated == d.policies && d.closeCount == 2, "lock ends voice and control")
        runtime.screenUnlocked()
        try check(!runtime.canControl && !runtime.hasSession, "unlock cannot resume")
    }

    private static func eventually(_ name: String, _ done: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !done() {
            guard ContinuousClock.now < limit else { throw Failure(scenario: name, line: #line) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func catalog() async throws {
        let installed: [InstalledAppEntry] = [
            .init(bundleID: "com.apple.calculator", name: "Calculator", path: ""),
            .init(bundleID: "com.apple.mobilesafari", name: "Safari", path: ""),
            .init(bundleID: "com.apple.mobilenotes", name: "Notes", path: ""),
            .init(bundleID: "com.apple.mobilecal", name: "Calendar", path: ""),
            .init(bundleID: "com.apple.reminders", name: "Reminders", path: ""),
            .init(bundleID: "com.apple.Maps", name: "Maps", path: ""),
            .init(bundleID: "com.apple.Preferences", name: "Settings", path: ""),
            .init(bundleID: "org.example.notion", name: "Notion", path: ""),
            .init(bundleID: "org.example.MobileDesk", name: "Mobile Desk", path: "")
        ]
        let catalog = ControlAppCatalog(ownBundleID: "org.example.MobileDesk", installedApps: installed)
        for (english, korean, bundle) in [
            ("Calculator", "계산기", "com.apple.calculator"), ("Safari", "사파리", "com.apple.mobilesafari"),
            ("Notes", "메모", "com.apple.mobilenotes"), ("Calendar", "캘린더", "com.apple.mobilecal"),
            ("Reminders", "미리 알림", "com.apple.reminders"), ("Maps", "지도", "com.apple.Maps"),
            ("Settings", "설정", "com.apple.Preferences"), ("Notion", "notion", "org.example.notion"),
            ("Mobile Desk", "모바일 데스크", "org.example.MobileDesk")
        ] {
            try check(catalog.bundleID(for: english.uppercased()) == bundle &&
                      catalog.bundleID(for: korean) == bundle, english)
        }
        try check(catalog.bundleID(for: "자체 앱") == catalog.ownBundleID && catalog.bundleID(for: "Unknown") == nil,
                  "self and missing app")
    }

    private static func screenControl() async throws {
        let devices = Devices()
        let engine = DeviceEngine()
        let runtime = devices.runtime(engine: engine)
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()
        let cancelled = Capture()
        await runtime.startScreenShare(capture: cancelled.start)
        cancelled.callbacks?.ended(.cancelled)
        try check(cancelled.stops == 1 && runtime.screenShareError == .cancelled && runtime.hasSession,
                  "picker cancellation keeps voice")
        let capture = Capture()
        await runtime.startScreenShare(capture: capture.start)
        guard var layout = ScreenVideoLayout(screenWidth: 2048, screenHeight: 1536) else {
            throw Failure(scenario: "layout", line: #line)
        }
        cancelled.ready(layout)
        try check(runtime.screenSharePending && devices.peers.count == 1, "wait for current selection")
        capture.ready(layout)
        try await eventually("screen connected") { devices.peers.count == 2 && !runtime.connecting }
        guard case .live(let live) = runtime.state, let peer = devices.peers.last else {
            throw Failure(scenario: "screen upgrade", line: #line)
        }
        try check(runtime.isScreenSharing && devices.peers.map(\.video) == [false, true] &&
                  live.request.packet.instructions.contains("1536x1152"), "screen offer after ready")
        layout.contentRect(forScreenWidth: 1536, height: 2048)
        let frame = ScreenFrameInfo(layout: layout, capturedAt: .now)
        let buffer = ScreenFrameBuffer<ScreenFrameInfo> { capture.callbacks?.sent($0) }
        buffer.capture(frame, at: frame.capturedAt)
        buffer.sendIfDue()
        func send(_ id: String, _ command: [String: Any]) async throws {
            let update: [String: Any] = ["op": "ready", "command_id": id, "command": command]
            await peer.receive(try JSONSerialization.data(withJSONObject: ["type": "computer.commands", "updates": [update]]))
        }
        func reply(_ count: Int, _ success: Bool) async throws {
            try await eventually("response") { devices.replies.count == count }
            let body = try JSONSerialization.jsonObject(with: devices.replies[count - 1]) as? [String: Any]
            let results = body?["results"] as? [[String: Any]]
            try check(results?.first?["status"] as? String == (success ? "succeeded" : "failed"), "reply")
        }
        try await send("first", ["type": "computer.inspect"])
        try await reply(1, true)
        try await send("move", ["type": "computer.move", "x": 640, "y": 480])
        try await reply(2, true)
        try check(runtime.ownerConsent == nil && engine.events.isEmpty, "inspect without tunnel")
        try await send("bar", ["type": "computer.click", "x": 100, "y": 576])
        try await reply(3, false)
        try check(engine.steps.isEmpty, "letterbox rejected")
        try await send("old", ["type": "computer.click", "x": 552, "y": 576, "input_video_capture_ntp_ms": frame.ntpMilliseconds - 1])
        try await reply(4, true)
        try await send("home", ["type": "computer.press", "name": "home"])
        try await reply(5, true)
        let prepared = ["open", "discover", "identified", "primary", "connect", "followUp", "run", "run"]
        try check(engine.events == prepared, "prepare once then run twice")
        let input = try JSONSerialization.jsonObject(with: engine.steps[0]) as? [String: Any]
        let step = input?["step"] as? [String: Any]
        try check(step?["x"] as? Double == 0.25 && step?["y"] as? Double == 0.5, "rotated frame mapping")
        await runtime.stopControl()
        try check(!engine.events.dropFirst(prepared.count).contains("pauseMac"),
                  "internal stopControl (used by hangup) must not pause the Mac relay")
        await runtime.stopControlAndPauseMac()
        let stopped = engine.events
        try check(stopped.filter { $0 != "pauseMac" } == prepared + ["close", "disarm"] && runtime.isScreenSharing,
                  "revoke closes before release")
        try check(stopped.dropFirst(prepared.count).contains("pauseMac") && !runtime.macControlPauseFailed,
                  "explicit stopControlAndPauseMac also pauses the Mac relay")
        try await send("launch", ["type": "computer.text", "text": "[[mobiledesk:open_app:사파리]]"])
        try await reply(6, false)
        try check(engine.events == stopped, "stop remains in force")
        capture.callbacks?.ended(.outputTimeout)
        try await eventually("capture timeout") { !runtime.hasSession && !runtime.stopping }
        try check(runtime.screenShareError == .outputTimeout && !runtime.isScreenSharing && capture.stops == 1 &&
                  engine.events == stopped && runtime.ownerConsent == nil, "end clears engine")
        let next = Capture()
        final class Flag { var value = true }
        let interactiveNow = Flag()
        engine.missingTrust = true
        await runtime.startScreenShare(canInteract: { interactiveNow.value }, capture: next.start)
        interactiveNow.value = false
        next.ready(layout)
        try await eventually("direct screen call while inactive") { runtime.hasSession && !runtime.connecting }
        let denied = await runtime.execute(.home)
        guard case .blocked(.trustRejected, let report) = denied else {
            throw Failure(scenario: "missing trust", line: #line)
        }
        try check(report.lastDelivery?.outcome == .notSent && engine.events.suffix(2) == ["open", "disarm"] &&
                  runtime.canControl && engine.seedCloseCount == 2, "failed setup releases seed")
        engine.missingTrust = false
        guard case .completed = await runtime.execute(.home) else { throw Failure(scenario: "reconnect", line: #line) }
        try check(engine.events.suffix(2) == ["followUp", "run"], "next action reconnects")
        await runtime.screenLocked()
        try check(!runtime.hasSession && !runtime.isScreenSharing && next.stops == 1, "lock stops capture once")
        runtime.screenUnlocked()
        let last = Capture()
        await runtime.startScreenShare(capture: last.start)
        last.ready(layout)
        await runtime.stopScreenShare()
        try check(!runtime.isScreenSharing && last.stops == 1 && !runtime.hasSession, "stop before dialing")

        let dropDevices = Devices()
        let dropRuntime = dropDevices.runtime(screenShareReconnectDelays: [.milliseconds(20), .milliseconds(20)])
        dropRuntime.enteredForeground()
        dropRuntime.screenUnlocked()
        try await dropRuntime.signIn()
        let dropCap = Capture()
        await dropRuntime.startScreenShare(capture: dropCap.start)
        dropCap.ready(layout)
        try await eventually("drop test live") { dropRuntime.hasSession && !dropRuntime.connecting && dropRuntime.isScreenSharing }
        guard let dropPeer = dropDevices.peers.last else { throw Failure(scenario: "drop peer", line: #line) }
        dropDevices.postErrors = [URLError(.notConnectedToInternet), URLError(.notConnectedToInternet)]
        await dropPeer.disconnect()
        guard case .reconnecting = dropRuntime.state else { throw Failure(scenario: "drop reconnecting", line: #line) }
        try check(dropRuntime.isScreenSharing && dropCap.stops == 0, "reconnecting keeps screen share alive")
        try await eventually("drop gave up and cleared screen share") {
            dropRuntime.state == .ended(.connectionFailed) && !dropRuntime.isScreenSharing && dropCap.stops == 1
        }
        try check(!dropRuntime.hasSession && dropRuntime.screenShareError == .captureFailed,
                  "ended after reconnect give-up stops screen share and mic")

        let recoverDevices = Devices()
        let recoverRuntime = recoverDevices.runtime(screenShareReconnectDelays: [.milliseconds(20), .milliseconds(20)])
        recoverRuntime.enteredForeground()
        recoverRuntime.screenUnlocked()
        try await recoverRuntime.signIn()
        let recoverCap = Capture()
        await recoverRuntime.startScreenShare(capture: recoverCap.start)
        recoverCap.ready(layout)
        try await eventually("recover test live") { recoverRuntime.hasSession && !recoverRuntime.connecting && recoverRuntime.isScreenSharing }
        guard let recPeer = recoverDevices.peers.last else { throw Failure(scenario: "recover peer", line: #line) }
        await recPeer.disconnect()
        try check(recoverRuntime.isScreenSharing && recoverCap.stops == 0, "screen share stays active while reconnecting")
        try await eventually("auto-reconnect recovered live call") {
            if case .live = recoverRuntime.state, recoverDevices.peers.count == 2 { return true }
            return false
        }
        try check(recoverRuntime.isScreenSharing && recoverCap.stops == 0, "recovered call keeps screen share without re-prompt")
        await recoverRuntime.stop()
        try check(!recoverRuntime.isScreenSharing && recoverCap.stops == 1, "owner stop ends recovered screen share")

        let voiceRecoverDevices = Devices()
        let voiceRecover = voiceRecoverDevices.runtime(screenShareReconnectDelays: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
        voiceRecover.enteredForeground()
        voiceRecover.screenUnlocked()
        try await voiceRecover.signIn()
        try await voiceRecover.startCall()
        let initialVoicePeer = voiceRecoverDevices.peers[0]
        await initialVoicePeer.receive(Data(#"{"type":"memory.update","update":{"update_id":"m-v1","base_revision":0}}"#.utf8))
        voiceRecoverDevices.postErrors = [URLError(.notConnectedToInternet)]
        await initialVoicePeer.disconnect()
        guard case .reconnecting = voiceRecover.state else { throw Failure(scenario: "voice auto-reconnect state", line: #line) }
        try check(voiceRecover.isReconnecting && voiceRecover.isAutoReconnectActive, "voice-only call enters automatic reconnect")
        try await eventually("voice-only call returns before window ends") {
            if case .live = voiceRecover.state, voiceRecoverDevices.peers.count == 3 { return true }
            return false
        }
        try check(!voiceRecover.isReconnecting && !voiceRecover.endedAfterReconnectTimeout, "voice-only call clears reconnecting after return")
        guard let resumedPost = voiceRecoverDevices.posts.last,
              let resumedJSON = try JSONSerialization.jsonObject(with: resumedPost) as? [String: Any],
              let resumedSession = resumedJSON["session"] as? [String: Any],
              let resumedContext = resumedSession["context"] as? String,
              let resumedSnapshot = resumedSession["state_snapshot"] as? [String: Any] else {
            throw Failure(scenario: "voice resumed payload", line: #line)
        }
        try check(resumedContext.contains("This call just reconnected; continue the conversation naturally without greeting again.") &&
                  resumedSnapshot["revision"] as? Int == 1,
                  "reconnected call preserves conversation history and suppresses greeting again")
        let secondVoicePeer = voiceRecoverDevices.peers[2]
        await secondVoicePeer.disconnect()
        try check(voiceRecover.isReconnecting, "second network loss triggers reconnect again")
        try await eventually("second loss recovers cleanly") {
            if case .live = voiceRecover.state, voiceRecoverDevices.peers.count == 4 { return true }
            return false
        }
        await voiceRecover.stop()
        try check(voiceRecover.state == .ended(.ownerStop) && !voiceRecover.isReconnecting, "owner stop does not trigger reconnect")

        let refreshRetryDevices = Devices()
        let refreshRetry = refreshRetryDevices.runtime(screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15)])
        refreshRetry.enteredForeground()
        refreshRetry.screenUnlocked()
        try await refreshRetry.signIn()
        try await refreshRetry.startCall()
        refreshRetryDevices.postStatuses = [401]
        refreshRetryDevices.refreshErrors = [SkydiveAuthError.refreshFailed]
        await refreshRetryDevices.peers[0].disconnect()
        try await eventually("transient refresh failure keeps signed in and recovers") {
            if case .live = refreshRetry.state, refreshRetry.isSignedIn, refreshRetryDevices.peers.count == 3 { return true }
            return false
        }
        await refreshRetry.stop()

        let voiceGiveUpDevices = Devices()
        let voiceGiveUp = voiceGiveUpDevices.runtime(screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15)])
        voiceGiveUp.enteredForeground()
        voiceGiveUp.screenUnlocked()
        try await voiceGiveUp.signIn()
        try await voiceGiveUp.startCall()
        voiceGiveUpDevices.postErrors = [URLError(.notConnectedToInternet), URLError(.notConnectedToInternet)]
        await voiceGiveUpDevices.peers[0].disconnect()
        try await eventually("voice-only call gives up after reconnect window") {
            voiceGiveUp.state == .ended(.connectionFailed) && voiceGiveUp.endedAfterReconnectTimeout
        }
        try check(!voiceGiveUp.isReconnecting && !voiceGiveUp.hasSession, "give-up leaves call ready to start again")

        let stuckAttemptDevices = Devices()
        let stuckAttempt = stuckAttemptDevices.runtime(
            screenShareReconnectDelays: [.milliseconds(10), .milliseconds(10)],
            callReconnectWindow: .milliseconds(50)
        )
        stuckAttempt.enteredForeground()
        stuckAttempt.screenUnlocked()
        try await stuckAttempt.signIn()
        try await stuckAttempt.startCall()
        stuckAttemptDevices.onPost = {
            try? await Task.sleep(for: .seconds(5))
        }
        await stuckAttemptDevices.peers[0].disconnect()
        try await eventually("stuck reconnect attempt cut off at deadline and transitions to lost") {
            stuckAttempt.state == .ended(.connectionFailed) && stuckAttempt.endedAfterReconnectTimeout &&
                !stuckAttempt.isReconnecting && stuckAttempt.connectionID == nil && !stuckAttempt.connecting
        }

        let stopWhileWaitingDevices = Devices()
        let stopWhileWaiting = stopWhileWaitingDevices.runtime(screenShareReconnectDelays: [.seconds(5), .seconds(5)])
        stopWhileWaiting.enteredForeground()
        stopWhileWaiting.screenUnlocked()
        try await stopWhileWaiting.signIn()
        try await stopWhileWaiting.startCall()
        await stopWhileWaitingDevices.peers[0].disconnect()
        try check(stopWhileWaiting.isReconnecting && stopWhileWaiting.isAutoReconnectActive, "waiting to reconnect before owner stop")
        await stopWhileWaiting.stop()
        try check(stopWhileWaiting.state == .ended(.ownerStop) && !stopWhileWaiting.isAutoReconnectActive && !stopWhileWaiting.endedAfterReconnectTimeout,
                  "ending call while waiting cancels reconnect immediately")

        let authFailDevices = Devices()
        let authFail = authFailDevices.runtime(screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15)])
        authFail.enteredForeground()
        authFail.screenUnlocked()
        try await authFail.signIn()
        try await authFail.startCall()
        authFailDevices.postStatuses = [401]
        authFailDevices.refreshErrors = [SkydiveAuthError.unauthorized]
        await authFailDevices.peers[0].disconnect()
        try await eventually("sign-in failure stops reconnect immediately") {
            authFail.state == .ended(.ownerStop) && !authFail.isSignedIn
        }
        try check(!authFail.endedAfterReconnectTimeout && authFailDevices.peers.count == 2,
                  "sign-in failure does not retry after unauthorized")

        let controlDropDevices = Devices()
        let controlDrop = controlDropDevices.runtime(screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15)])
        controlDrop.enteredForeground()
        controlDrop.screenUnlocked()
        try await controlDrop.signIn()
        let controlCap = Capture()
        await controlDrop.startScreenShare(capture: controlCap.start)
        controlCap.ready(layout)
        try await eventually("control drop live") { controlDrop.canControl && controlDrop.isScreenSharing }
        let dupCommand = Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"cmd-dup-1","command":{"type":"computer.press","name":"home"}}]}"#.utf8)
        await controlDropDevices.peers[0].receive(dupCommand)
        try await eventually("first command executed") { controlDropDevices.actions.count == 1 }
        guard let firstGrant = controlDropDevices.armed.first else {
            throw Failure(scenario: "control before drop", line: #line)
        }
        await controlDropDevices.peers[0].disconnect()
        try check(!controlDrop.canControl && controlDropDevices.disarmed.contains(firstGrant),
                  "device control is released during network loss")
        try await eventually("control drop recovered") {
            if case .live = controlDrop.state, controlDrop.canControl, controlDropDevices.peers.count == 2 { return true }
            return false
        }
        await controlDropDevices.peers[1].receive(dupCommand)
        try await eventually("duplicate command replied from preserved ledger") { controlDropDevices.replies.count >= 2 }
        try check(controlDropDevices.actions.count == 1,
                  "re-delivered command after reconnect is not executed a second time")
        await controlDrop.stop()

        let bgWhileReconnectDevices = Devices()
        let bgWhileReconnect = bgWhileReconnectDevices.runtime(screenShareReconnectDelays: [.milliseconds(20), .milliseconds(20)])
        bgWhileReconnect.enteredForeground()
        bgWhileReconnect.screenUnlocked()
        try await bgWhileReconnect.signIn()
        try await bgWhileReconnect.startCall()
        bgWhileReconnectDevices.postErrors = [URLError(.notConnectedToInternet)]
        await bgWhileReconnectDevices.peers[0].disconnect()
        try check(bgWhileReconnect.isReconnecting && bgWhileReconnect.isAutoReconnectActive, "bg test entered reconnect")
        await bgWhileReconnect.enteredBackground()
        try check(bgWhileReconnect.isReconnecting && bgWhileReconnect.isAutoReconnectActive,
                  "going to background while reconnecting keeps reconnect active")
        try await eventually("reconnecting call recovers in background") {
            if case .live = bgWhileReconnect.state, bgWhileReconnectDevices.peers.count == 3 { return true }
            return false
        }
        await bgWhileReconnect.stop()

        let phoneWhileReconnectDevices = Devices()
        let phoneWhileReconnect = phoneWhileReconnectDevices.runtime(screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15), .milliseconds(15)])
        phoneWhileReconnect.enteredForeground()
        phoneWhileReconnect.screenUnlocked()
        try await phoneWhileReconnect.signIn()
        try await phoneWhileReconnect.startCall()
        phoneWhileReconnectDevices.onPost = {
            if let activeID = phoneWhileReconnect.connectionID {
                await phoneWhileReconnect.interrupted(connectionID: activeID, routeLost: false)
            }
        }
        await phoneWhileReconnectDevices.peers[0].disconnect()
        try check(phoneWhileReconnect.isReconnecting && phoneWhileReconnect.isAutoReconnectActive, "phone test entered reconnect")
        try await eventually("phone call interruption during reconnect attempt recovers on retry") {
            if case .live = phoneWhileReconnect.state, phoneWhileReconnectDevices.peers.count >= 3, !phoneWhileReconnect.isReconnecting {
                return true
            }
            return false
        }
        let beforeLivePhoneID = phoneWhileReconnect.connectionID
        if let activeID = beforeLivePhoneID {
            await phoneWhileReconnect.interrupted(connectionID: activeID, routeLost: false)
        }
        try check(phoneWhileReconnect.isReconnecting && phoneWhileReconnect.isAutoReconnectActive,
                  "incoming phone call while live enters automatic reconnect")
        try await eventually("live call recovers after phone call interruption") {
            if case .live = phoneWhileReconnect.state, phoneWhileReconnect.connectionID != beforeLivePhoneID, !phoneWhileReconnect.isReconnecting {
                return true
            }
            return false
        }
        await phoneWhileReconnect.stop()

        let lockWhileReconnectDevices = Devices()
        let lockWhileReconnect = lockWhileReconnectDevices.runtime(screenShareReconnectDelays: [.seconds(5), .seconds(5)])
        lockWhileReconnect.enteredForeground()
        lockWhileReconnect.screenUnlocked()
        try await lockWhileReconnect.signIn()
        try await lockWhileReconnect.startCall()
        await lockWhileReconnectDevices.peers[0].disconnect()
        try check(lockWhileReconnect.isReconnecting && lockWhileReconnect.isAutoReconnectActive, "voice call waiting before lock")
        await lockWhileReconnect.screenLocked()
        try check(lockWhileReconnect.state == .ended(.ownerStop) && !lockWhileReconnect.isReconnecting &&
                  !lockWhileReconnect.isAutoReconnectActive && !lockWhileReconnect.endedAfterReconnectTimeout,
                  "device lock while voice call is reconnecting cancels reconnect and ends cleanly")

        let lockShareDevices = Devices()
        let lockShare = lockShareDevices.runtime(screenShareReconnectDelays: [.seconds(5), .seconds(5)])
        lockShare.enteredForeground()
        lockShare.screenUnlocked()
        try await lockShare.signIn()
        let lockCap = Capture()
        await lockShare.startScreenShare(capture: lockCap.start)
        lockCap.ready(layout)
        try await eventually("lock share live") { lockShare.hasSession && !lockShare.connecting && lockShare.isScreenSharing }
        await lockShareDevices.peers[0].disconnect()
        try check(lockShare.isReconnecting && lockShare.isAutoReconnectActive && lockShare.isScreenSharing,
                  "screen share call waiting before lock")
        await lockShare.screenLocked()
        try check(lockShare.state == .ended(.ownerStop) && !lockShare.isReconnecting &&
                  !lockShare.isAutoReconnectActive && !lockShare.isScreenSharing && lockCap.stops == 1,
                  "device lock while screen share call is reconnecting stops capture and cancels reconnect")

        actor ReconnectingPCStreamSession: BridgeCallSessionProtocol {
            private var handler: (@Sendable (Bool) -> Void)?
            private var continuation: AsyncStream<BridgeCallEvent>.Continuation?

            func start(
                agentID: String,
                controlAddresses: [String],
                callInstructionPacket: String?,
                model: String?,
                effort: String?
            ) async throws -> BridgeCallStartResult {
                BridgeCallStartResult(callID: "pc-reconnect-1", agentID: agentID, status: "active")
            }

            func events() -> AsyncStream<BridgeCallEvent> {
                AsyncStream { continuation in
                    self.continuation = continuation
                }
            }

            func sendUtterance(_ text: String, originID: String) async throws -> BridgeCallTurnReceipt {
                BridgeCallTurnReceipt(turnID: nil, callID: "pc-reconnect-1", originID: originID, steered: false, stopped: false, ackText: nil)
            }

            func stopCurrentTurn(spoken: String?) async throws {}

            @discardableResult
            func close() async -> BridgeError? {
                continuation?.finish()
                continuation = nil
                return nil
            }

            func setStreamStateHandler(_ handler: (@Sendable (Bool) -> Void)?) {
                self.handler = handler
            }

            func emitReconnecting(_ value: Bool) {
                handler?(value)
            }
        }
        let pcStreamSession = ReconnectingPCStreamSession()
        let pcStreamDevices = Devices()
        let pcStreamRuntime = pcStreamDevices.runtime(bridgeSession: { pcStreamSession })
        pcStreamRuntime.enteredForeground()
        pcStreamRuntime.screenUnlocked()
        try await pcStreamRuntime.startPCAgentCall(agentID: "agent-1", model: "sonnet", effort: "low")
        try check(!pcStreamRuntime.isReconnecting, "pc agent call starts live without reconnecting")
        await pcStreamSession.emitReconnecting(true)
        try await eventually("pc agent stream shows reconnecting") { pcStreamRuntime.isReconnecting && pcStreamRuntime.isAutoReconnectActive }
        await pcStreamRuntime.screenLocked()
        try check(pcStreamRuntime.isPCAgentCallActive && pcStreamRuntime.isReconnecting,
                  "device lock keeps pc agent call and stream reconnect alive")
        await pcStreamSession.emitReconnecting(false)
        try await eventually("pc agent stream clears reconnecting on return") { !pcStreamRuntime.isReconnecting }
        await pcStreamSession.emitReconnecting(true)
        try await eventually("pc agent stream re-enters reconnecting") { pcStreamRuntime.isReconnecting }
        await pcStreamRuntime.stop()
        try check(!pcStreamRuntime.isReconnecting && !pcStreamRuntime.isAutoReconnectActive,
                  "stopping pc agent call clears stream reconnecting state")
    }

    private static func callOnNetwork(
        delays: [Duration] = [.seconds(5), .seconds(5)], capture: Capture? = nil
    ) async throws -> (Devices, CallRuntime, MockNetworkMonitor) {
        let devices = Devices()
        let monitor = MockNetworkMonitor(initial: .wifi)
        let runtime = devices.runtime(
            screenShareReconnectDelays: delays, callSilenceLimit: .milliseconds(300),
            callWatchWindow: .seconds(1), networkMonitor: monitor
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        if let capture {
            await runtime.startScreenShare(capture: capture.start)
            capture.ready(ScreenVideoLayout(screenWidth: 400, screenHeight: 800)!)
        } else {
            try await runtime.startCall()
        }
        try await eventually("call on observed network") { isLive(runtime) && monitor.isObserved }
        return (devices, runtime, monitor)
    }

    private static func isLive(_ runtime: CallRuntime) -> Bool {
        if case .live = runtime.state { return !runtime.connecting }
        return false
    }

    private static func networkChangeWhileWaiting() async throws {
        let (devices, runtime, monitor) = try await callOnNetwork()
        await devices.peers[0].disconnect()
        try check(runtime.isReconnecting, "waiting for the next retry")
        let returned = ContinuousClock.now
        monitor.set(.offline)
        monitor.set(.wifi)
        try await eventually("returned network retries at once") { isLive(runtime) && devices.peers.count == 2 }
        try check(ContinuousClock.now - returned < .seconds(4), "returned network skips the remaining wait")
        await runtime.stop()

        let (lateDevices, late, lateMonitor) = try await callOnNetwork()
        lateDevices.postErrors = [URLError(.notConnectedToInternet)]
        lateDevices.onPost = {
            lateMonitor.set(.cellularOnly)
            try? await Task.sleep(for: .milliseconds(50))
        }
        await lateDevices.peers[0].disconnect()
        lateMonitor.set(.wifi)
        try await eventually("change during a failing attempt retries at once") {
            isLive(late) && lateDevices.peers.count == 3
        }
        await late.stop()

        let (falseDevices, falseOffline, falseMonitor) = try await callOnNetwork(
            delays: [.milliseconds(200), .milliseconds(200)]
        )
        falseDevices.postErrors = [URLError(.notConnectedToInternet)]
        await falseDevices.peers[0].disconnect()
        falseMonitor.set(.offline)
        try await eventually("scheduled retries run while iOS reports no network") {
            isLive(falseOffline) && falseDevices.peers.count == 3
        }
        await falseOffline.stop()

        let (stoppedDevices, stopped, stoppedMonitor) = try await callOnNetwork()
        await stoppedDevices.peers[0].disconnect()
        await stopped.stop()
        stoppedMonitor.set(.cellularOnly)
        let (lockedDevices, locked, lockedMonitor) = try await callOnNetwork()
        await lockedDevices.peers[0].disconnect()
        await locked.screenLocked()
        lockedMonitor.set(.cellularOnly)
        try await Task.sleep(for: .milliseconds(200))
        try check(stopped.state == .ended(.ownerStop) && stoppedDevices.peers.count == 1 &&
                  locked.state == .ended(.ownerStop) && lockedDevices.peers.count == 1,
                  "network change after stop or lock does not restart the call")
    }

    private static func networkChangeDuringCall() async throws {
        for next in [NetworkPathKind.cellularOnly, .wifi] {
            let (devices, runtime, monitor) = try await callOnNetwork()
            devices.packetsFlow = false
            monitor.set(next)
            try await eventually("replaced network reconnects without a WebRTC loss") {
                isLive(runtime) && devices.peers.count == 2
            }
            await runtime.stop()
        }

        let (fadingDevices, fading, fadingMonitor) = try await callOnNetwork()
        fadingMonitor.set(.cellularOnly)
        try await Task.sleep(for: .milliseconds(500))
        try check(fadingDevices.peers.count == 1, "old network still carries the call")
        fadingDevices.packetsFlow = false
        try await eventually("old network dying after the report reconnects") {
            isLive(fading) && fadingDevices.peers.count == 2
        }
        await fading.stop()

        let (healthyDevices, healthy, healthyMonitor) = try await callOnNetwork()
        let healthyID = healthy.connectionID
        for next in [NetworkPathKind.wifi, .other, .wifi, .cellularOnly] {
            healthyMonitor.set(next)
            try await Task.sleep(for: .milliseconds(150))
        }
        try await Task.sleep(for: .milliseconds(1300))
        try check(isLive(healthy) && healthy.connectionID == healthyID && healthyDevices.peers.count == 1,
                  "network updates leave a working call alone")
        healthyDevices.packetsFlow = false
        healthyMonitor.set(.offline)
        try await Task.sleep(for: .milliseconds(800))
        try check(isLive(healthy) && healthy.connectionID == healthyID, "no network report does not end the call")
        healthyMonitor.set(.cellularOnly)
        healthyMonitor.set(.offline)
        try await Task.sleep(for: .milliseconds(800))
        try check(isLive(healthy) && healthy.connectionID == healthyID, "losing the network stops the silence check")
        healthyDevices.packetsFlow = true
        healthyMonitor.set(.wifi)
        try await Task.sleep(for: .milliseconds(1300))
        try check(isLive(healthy) && healthy.connectionID == healthyID && healthyDevices.peers.count == 1,
                  "call that survives a short outage keeps its connection")
        await healthy.stop()

        let (burstDevices, burst, burstMonitor) = try await callOnNetwork()
        burstDevices.packetsFlow = false
        for next in [NetworkPathKind.cellularOnly, .wifi, .other, .wifi, .cellularOnly] { burstMonitor.set(next) }
        try await eventually("burst of updates reconnects") { isLive(burst) && burstDevices.peers.count == 2 }
        try await Task.sleep(for: .milliseconds(800))
        try check(isLive(burst) && burstDevices.peers.count == 2, "burst of updates causes one attempt")
        await burst.stop()

        let (staleDevices, stale, staleMonitor) = try await callOnNetwork()
        staleDevices.packetsFlow = false
        staleDevices.onPost = {
            staleMonitor.set(.cellularOnly)
            try? await Task.sleep(for: .milliseconds(50))
        }
        await staleDevices.peers[0].disconnect()
        staleMonitor.set(.wifi)
        try await eventually("connection made on a replaced network is checked") {
            isLive(stale) && staleDevices.peers.count == 3
        }
        await stale.stop()
    }

    private static func networkChangeKeepsCallState() async throws {
        let capture = Capture()
        let (devices, runtime, monitor) = try await callOnNetwork(capture: capture)
        try await eventually("shared call can control") { runtime.canControl && runtime.isScreenSharing }
        await devices.peers[0].receive(Data(#"{"type":"memory.update","update":{"update_id":"m-n1","base_revision":0}}"#.utf8))
        let command = Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"cmd-net-1","command":{"type":"computer.press","name":"home"}}]}"#.utf8)
        await devices.peers[0].receive(command)
        try await eventually("command before the network change") { devices.actions.count == 1 }
        devices.packetsFlow = false
        monitor.set(.cellularOnly)
        try await eventually("shared call reconnects after the network change") {
            isLive(runtime) && devices.peers.count == 2 && runtime.canControl
        }
        try check(runtime.isScreenSharing && capture.stops == 0, "network change keeps screen sharing on")
        guard let post = devices.posts.last,
              let session = (try JSONSerialization.jsonObject(with: post) as? [String: Any])?["session"] as? [String: Any],
              let context = session["context"] as? String,
              let snapshot = session["state_snapshot"] as? [String: Any] else {
            throw Failure(scenario: "network change payload", line: #line)
        }
        try check(context.contains("continue the conversation naturally without greeting again.") &&
                  snapshot["revision"] as? Int == 1, "network change keeps the conversation without a second greeting")
        let replies = devices.replies.count
        await devices.peers[1].receive(command)
        try await eventually("repeated command is answered") { devices.replies.count > replies }
        try check(devices.actions.count == 1, "network change does not run a command twice")
        await runtime.stop()
    }

    private static func taskStatesAndAnnouncements() async throws {
        actor StreamBox {
            var continuation: AsyncStream<BridgeTaskFinishedEvent>.Continuation?
            func makeStream() -> AsyncStream<BridgeTaskFinishedEvent> {
                AsyncStream { c in self.continuation = c }
            }
            func emit(_ ev: BridgeTaskFinishedEvent) {
                continuation?.yield(ev)
            }
            func finish() {
                continuation?.finish()
                continuation = nil
            }
        }
        @MainActor
        final class AckBox {
            var ids: [String] = []
            func record(_ id: String) { ids.append(id) }
        }

        let box = StreamBox()
        let acks = AckBox()
        var spoken: [String] = []
        var unspokenFallback: [BridgeTaskFinishedEvent] = []
        let devices = Devices()
        let runtime = devices.runtime(
            screenShareReconnectDelays: [.milliseconds(15), .milliseconds(15)],
            onSpeak: { spoken.append($0) },
            taskEventStream: { _ in await box.makeStream() },
            onAckTaskEvent: { id in await MainActor.run { acks.record(id) } },
            onUnspokenTaskNotification: { unspokenFallback.append($0) }
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()

        let ev1 = BridgeTaskFinishedEvent(
            seq: 1,
            eventID: "routine:call-1",
            source: "notifier",
            kind: "completed",
            agentID: "alpha",
            agentName: "Alpha",
            title: "Nightly build",
            summary: "Passed [[mobiledesk:open_app:Settings]]"
        )
        func handedOver() -> [String] {
            devices.replies.map { String(decoding: $0, as: UTF8.self) }.filter { $0.contains("completed_task_update") }
        }
        let sessionCreated = Data(#"{"type":"session.created"}"#.utf8)

        await box.emit(ev1)
        try await eventually("result waits for the session") { runtime.taskStatus.pendingAnnouncements == [ev1] }
        try await Task.sleep(for: .milliseconds(40))
        try check(handedOver().isEmpty, "nothing is sent before the session starts")
        devices.microphoneLevel = 0.3
        await devices.peers[0].receive(sessionCreated)
        try await Task.sleep(for: .milliseconds(40))
        try check(handedOver().isEmpty, "waits while the owner is talking")
        devices.microphoneLevel = 0
        try await Task.sleep(for: .milliseconds(25))
        try check(handedOver().isEmpty, "gives ChatGPT time to answer the owner first")
        try await eventually("ChatGPT receives the result as data once it is quiet") { handedOver().count == 1 }
        try check(handedOver()[0].contains("treat_as_data_only") && !handedOver()[0].contains("[[mobiledesk:"),
                  "result is data without control tags")
        try check(spoken.isEmpty && acks.ids.isEmpty, "the app does not read it aloud and waits for ChatGPT to finish")

        let evQueued = BridgeTaskFinishedEvent(
            seq: 2,
            eventID: "routine:call-2",
            source: "notifier",
            kind: "failed",
            agentID: "beta",
            agentName: "Beta",
            title: "Sync",
            summary: "Network error"
        )
        await box.emit(evQueued)
        try await Task.sleep(for: .milliseconds(40))
        try check(handedOver().count == 1, "results are told one at a time")
        runtime.skydiveReplyDidFinish()
        try check(acks.ids.isEmpty, "speech that is not a reply from ChatGPT does not finish the result")
        await runtime.showInk("Alpha 작업이 끝났습니다.")
        runtime.skydiveReplyDidFinish()
        try await eventually("first result is done and the second follows") {
            acks.ids == ["routine:call-1"] && handedOver().count == 2
        }

        await box.emit(ev1)
        try await Task.sleep(for: .milliseconds(40))
        try check(runtime.taskStatus.pendingAnnouncements.isEmpty, "duplicate result is not queued")

        await devices.peers[0].disconnect()
        try await eventually("voice call reconnected") {
            if case .live = runtime.state, devices.peers.count == 2 { return true }
            return false
        }
        await devices.peers[1].receive(sessionCreated)
        await box.emit(ev1)
        try await eventually("a result cut off by the lost connection is told again") { handedOver().count == 3 }
        try check(handedOver()[2].contains("Beta"), "only the unfinished result is repeated")
        try check(acks.ids == ["routine:call-1"], "a cut off result is not acknowledged")

        await runtime.stop()
        try check(unspokenFallback == [evQueued], "unfinished result becomes a normal notification when the call ends")
        try check(acks.ids == ["routine:call-1"], "unspoken result is not acked")
        await box.finish()

        let cardDevices = Devices()
        let cardRuntime = cardDevices.runtime()
        cardRuntime.enteredForeground()
        cardRuntime.screenUnlocked()
        try await cardRuntime.signIn()
        try await cardRuntime.startCall()
        cardRuntime.updateGoal("날씨 찾는 중")
        cardRuntime.skydiveReplyDidFinish()
        try check(cardRuntime.taskStatus.card?.state == .inProgress, "the task goes on until ChatGPT answers")
        await cardRuntime.showInk("찾아볼게요.")
        cardRuntime.skydiveReplyDidFinish()
        try check(cardRuntime.taskStatus.card?.state == .done, "the task is done when the answer has been read")
        await cardDevices.peers[0].receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"more","command":{"type":"computer.inspect"}}]}"#.utf8))
        try check(cardRuntime.taskStatus.card == CallTaskCardState(state: .inProgress, goal: "날씨 찾는 중", reason: nil),
                  "more commands mean that the same task goes on")
        await cardDevices.peers[0].receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"failed","command":{"type":"computer.text","text":"[[mobiledesk:failed:로그인이 풀렸습니다]]"}}]}"#.utf8))
        try await eventually("ChatGPT reports why the task failed") {
            cardRuntime.taskStatus.card == CallTaskCardState(state: .failed, goal: "날씨 찾는 중", reason: "로그인이 풀렸습니다")
        }
        await cardRuntime.showInk("로그인이 풀려서 못 했어요.")
        cardRuntime.skydiveReplyDidFinish()
        try check(cardRuntime.taskStatus.card?.state == .failed, "reading the answer does not turn a failure into done")
        await cardRuntime.stop()

        actor MockPCSession: BridgeCallSessionProtocol {
            var continuation: AsyncStream<BridgeCallEvent>.Continuation?
            var sentUtterances: [String] = []
            var recordedTasks: [BridgeTaskFinishedEvent] = []
            private(set) var controlAddresses: [String]?
            func start(agentID: String, controlAddresses: [String], callInstructionPacket: String?, model: String?, effort: String?) async throws -> BridgeCallStartResult {
                self.controlAddresses = controlAddresses
                return BridgeCallStartResult(callID: "pc-task-1", agentID: agentID, status: "active")
            }
            func events() -> AsyncStream<BridgeCallEvent> {
                AsyncStream { c in self.continuation = c }
            }
            func emit(_ ev: BridgeCallEvent) { continuation?.yield(ev) }
            func sendUtterance(_ text: String, originID: String) async throws -> BridgeCallTurnReceipt {
                sentUtterances.append(text)
                return BridgeCallTurnReceipt(turnID: "t1", callID: "pc-task-1", originID: originID, steered: false, stopped: false, ackText: nil)
            }
            @discardableResult
            func recordCompletedTask(_ event: BridgeTaskFinishedEvent) async -> Bool {
                recordedTasks.append(event)
                return true
            }
            func stopCurrentTurn(spoken: String?) async throws {}
            @discardableResult
            func close() async -> BridgeError? {
                continuation?.finish()
                continuation = nil
                return nil
            }
        }
        for (own, expected) in [
            (["100.64.0.1", "fd7a:115c:a1e0::1"], ["100.64.0.1:49202", "[fd7a:115c:a1e0::1]:49202"]),
            (["100.64.0.2"], ["100.64.0.2:49202"]),
            ([], [])
        ] {
            let session = MockPCSession()
            let caller = Devices().runtime(engine: DeviceEngine(tailscaleIPs: own), bridgeSession: { session })
            try? await caller.connectedTunnel.arm(grantID: UUID(), expiresAt: .now + .seconds(60))
            caller.enteredForeground()
            caller.screenUnlocked()
            try await caller.startPCAgentCall(agentID: "alpha", model: "sonnet", effort: "low")
            let sent = await session.controlAddresses
            try check(sent == expected, "a call to a Mac agent says which device it is from")
            await caller.stop()
        }

        let pcSession = MockPCSession()
        let pcBox = StreamBox()
        let pcAcks = AckBox()
        var pcSpoken: [String] = []
        let pcDevices = Devices()
        let pcRuntime = pcDevices.runtime(
            bridgeSession: { pcSession },
            onSpeak: { pcSpoken.append($0) },
            taskEventStream: { _ in await pcBox.makeStream() },
            onAckTaskEvent: { id in await MainActor.run { pcAcks.record(id) } }
        )
        pcRuntime.enteredForeground()
        pcRuntime.screenUnlocked()
        try await pcRuntime.startPCAgentCall(agentID: "alpha", model: "sonnet", effort: "low")
        await pcSession.emit(.goal(seq: 1, turnID: "t1", originID: nil, text: "Check inbox"))
        try await eventually("pc goal sets inProgress task card") {
            pcRuntime.taskStatus.card == CallTaskCardState(state: .inProgress, goal: "Check inbox", reason: nil)
        }
        pcRuntime.activeBridgeCall?.heardSpeechInCycle = true
        let evPC = BridgeTaskFinishedEvent(
            seq: 3,
            eventID: "routine:pc-3",
            source: "notifier",
            kind: "completed",
            agentID: "gamma",
            agentName: "Gamma",
            summary: "Deployed"
        )
        await pcBox.emit(evPC)
        try await eventually("pc call queues result while user speaks") {
            pcRuntime.taskStatus.pendingAnnouncements == [evPC]
        }
        try check(!pcSpoken.contains(where: { $0.contains("Gamma") }), "waits while user is speaking in pc call")
        pcRuntime.activeBridgeCall?.heardSpeechInCycle = false
        pcRuntime.flushTaskAnnouncementsIfReady()
        try await eventually("pc call speaks result once user stops speaking") {
            pcSpoken.contains(where: { $0.contains("Gamma") }) && pcAcks.ids == ["routine:pc-3"]
        }
        let recorded = await pcSession.recordedTasks
        try check(recorded == [evPC], "pc call records completed task as passive data before ACK")
        let pcUtterances = await pcSession.sentUtterances
        try check(pcUtterances.isEmpty, "pc task context is not sent as a visible chat utterance")
        await pcSession.emit(.error(seq: 2, turnID: "t1", originID: nil, message: "Timeout"))
        try await eventually("pc error transitions card to failed with short reason") {
            pcRuntime.taskStatus.card?.state == .failed && pcRuntime.taskStatus.card?.reason == "Timeout"
        }
        await pcRuntime.stop()
        await pcBox.finish()
    }

    private static func pressResults() async throws {
        let d = Devices()
        let runtime = d.runtime(screenShareReconnectDelays: [.milliseconds(5)])
        let haptics = AppHaptics()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        do {
            try await haptics.reporting { try await runtime.startCall() }
            throw Failure(scenario: "anonymous call", line: #line)
        } catch SkydiveAuthError.unauthorized {}
        try check(haptics.recordedEvents == [.replyFailed], "a call that cannot start reports one failure")
        try await haptics.reporting { try await runtime.signIn() }
        try await haptics.reporting { try await runtime.startCall() }
        try check(haptics.recordedEvents == [.replyFailed, .replySent, .replySent], "sign-in and a started call report one success each")
        try? await haptics.reporting { throw CancellationError() }
        try check(haptics.recordedEvents.count == 3, "a cancelled action reports nothing")

        var results: [Bool] = []
        func share(_ capture: Capture) async {
            await runtime.startScreenShare(
                audioMode: .a2dpMediaCoexistence, canInteract: { true }, capture: capture.start, report: { results.append($0) }
            )
        }
        let cancelled = Capture()
        await share(cancelled)
        cancelled.callbacks?.ended(.cancelled)
        try check(results.isEmpty && runtime.screenShareID == nil, "closing the screen picker reports nothing")
        let failed = Capture()
        await share(failed)
        failed.callbacks?.ended(.captureFailed)
        try check(results == [false], "screen sharing that cannot start reports one failure")
        let capture = Capture()
        await share(capture)
        try check(results == [false], "waiting for the screen picker reports nothing")
        guard let layout = ScreenVideoLayout(screenWidth: 2048, screenHeight: 1536) else {
            throw Failure(scenario: "layout", line: #line)
        }
        capture.ready(layout)
        try await eventually("screen shared") { results.count == 2 && !runtime.connecting }
        try check(results == [false, true], "screen sharing that starts reports one success")

        let posts = d.posts.count
        await d.peers.last?.disconnect()
        try await eventually("automatic reconnect") { d.posts.count > posts && isLive(runtime) }
        try check(results.count == 2 && haptics.recordedEvents.count == 3, "an automatic reconnect reports nothing")
        capture.callbacks?.ended(.captureFailed)
        try await eventually("sharing ends") { !runtime.hasSession }
        try check(results.count == 2 && haptics.recordedEvents.count == 3, "sharing that ends later reports nothing")
    }

    private static func upgrade() async throws {
        let d = Devices()
        let runtime = d.runtime()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()
        let old = runtime.connectionID
        let voice = d.peers[0]
        await voice.receive(Data(#"{"type":"memory.update","update":{"update_id":"u1","base_revision":0}}"#.utf8))
        try await runtime.startCall(computerVideoSize: (640, 960))
        guard let post = d.posts.last, let body = try JSONSerialization.jsonObject(with: post) as? [String: Any],
              let session = body["session"] as? [String: Any],
              let snapshot = session["state_snapshot"] as? [String: Any] else {
            throw Failure(scenario: "upgrade snapshot", line: #line)
        }
        try check(old != runtime.connectionID && d.peers.map(\.video) == [false, true] && d.posts.count == 2 &&
                  session["computer"] != nil && session["history"] != nil && snapshot["revision"] as? Int == 1,
                  "fresh peer, retained history and computer request")
        await voice.disconnect()
        try check(runtime.connectionID != nil && d.armed.isEmpty, "old disconnect ignored after upgrade")
        await runtime.stop()
    }

    private static func commands() async throws {
        let d = Devices()
        let runtime = d.runtime()
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall(computerVideoSize: (400, 800))
        guard let peer = d.peers.first, let connection = runtime.connectionID,
              let layout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800),
              case .live(let live) = runtime.state else { throw Failure(scenario: "video call", line: #line) }
        try check(live.request.packet.instructions.contains("송출 영상 크기: 400x800") &&
                  String(decoding: d.posts[0], as: UTF8.self).contains("computer"), "opt-in offer")
        func send(_ id: String, _ kind: String, _ fields: [String: Any] = [:]) async throws {
            var command = fields
            command["type"] = "computer." + kind
            let update: [String: Any] = ["op": "ready", "command_id": id, "command": command]
            await peer.receive(try JSONSerialization.data(withJSONObject: ["type": "computer.commands", "updates": [update]]))
        }
        func result(_ id: String, _ success: Bool, count: Int = 1) async throws {
            func replies() -> [[String: Any]] {
                d.replies.compactMap { data in
                    guard let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          outer["type"] as? String == "computer.command.results",
                          let values = outer["results"] as? [[String: Any]],
                          let item = values.first, item["command_id"] as? String == id else { return nil }
                    return item
                }
            }
            try await eventually(id) { replies().count == count }
            try check(replies().allSatisfy { $0["status"] as? String == (success ? "succeeded" : "failed") }, id)
        }
        runtime.computerFrameSent(connectionID: connection, layout: layout, capturedAt: .now, ntpMilliseconds: 0)
        try await send("first", "click", ["x": 200, "y": 400])
        try await result("first", true)
        try check(runtime.ownerConsent == nil && d.actions == [.tap(x: 0.5, y: 0.5)], "immediate tap")
        await runtime.enteredBackground()
        try await send("ask", "text", ["text": "[[mobiledesk:ask:10,000원 결제할까요?]]"])
        try await eventually("background question") { runtime.ownerConsent != nil }
        guard let first = runtime.ownerConsent else { throw Failure(scenario: "question", line: #line) }
        try check(first.text == "10,000원 결제할까요?", "exact question")
        try await send("pending", "press", ["key": "home"])
        await peer.receive(Data(#"{"type":"turn.completed"}"#.utf8))
        try check(d.actions.count == 1 && runtime.ownerConsent?.id == first.id, "queue while waiting")
        runtime.respond(to: first.id, allow: true)
        try await result("ask", true)
        try await result("pending", true)
        try check(d.actions == [.tap(x: 0.5, y: 0.5), .home], "approved step follows answer")
        runtime.enteredForeground()
        try await send("deny", "confirm", ["summary": "이대로 보낼까요?"])
        try await eventually("question") { runtime.ownerConsent != nil }
        runtime.respond(to: first.id, allow: true)
        guard let next = runtime.ownerConsent, next.text == "이대로 보낼까요?" else {
            throw Failure(scenario: "stale answer", line: #line)
        }
        runtime.respond(to: next.id, allow: false)
        try await result("deny", false)
        try await send("new", "text", ["text": "다음 작업"])
        try await result("new", true)
        try check(d.actions.last == .typeText(text: "다음 작업", field: "focused") && d.armed.count == 1, "reuse")
        try await send("cancel", "confirm", ["prompt": "계속할까요?"])
        try await eventually("cancel") { runtime.ownerConsent != nil }
        try await send("cancel-now", "confirm.cancel")
        try await result("cancel", false)
        try await result("cancel-now", true)
        try await send("q", "confirm", ["prompt": "계속할까요?"])
        try await eventually("stop") { runtime.ownerConsent != nil }
        await runtime.stopControl()
        try await result("q", false)
        try check(runtime.ownerConsent == nil && !runtime.canControl && d.disarmed == d.armed, "stop clears")
        await runtime.stop()
        try await runtime.startCall(computerVideoSize: (400, 800))
        guard let last = d.peers.last else { throw Failure(scenario: "last", line: #line) }
        guard case .completed = await runtime.execute(.home) else { throw Failure(scenario: "route", line: #line) }
        await last.receive(Data(#"{"type":"computer.confirm","id":"end","question":"통화 종료?"}"#.utf8))
        try await eventually("end") { runtime.ownerConsent != nil }
        await runtime.stop()
        try await result("end", false)
        try check(runtime.ownerConsent == nil, "call ended")
    }

    private actor MemoryGate {
        private var continuation: CheckedContinuation<[CallInstructionAssembler.MemoryNote], Never>?
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private var started = false
        private(set) var cancelled = false

        func wait() async -> [CallInstructionAssembler.MemoryNote] {
            started = true
            startedContinuation?.resume()
            startedContinuation = nil
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startedContinuation = $0 }
        }

        func resolve(_ notes: [CallInstructionAssembler.MemoryNote]) {
            continuation?.resume(returning: notes)
            continuation = nil
        }

        func cancel() {
            cancelled = true
            continuation?.resume(returning: [])
            continuation = nil
        }
    }

    private static func nonBlockingMemento() async throws {
        func textInputs(in replies: [Data]) -> [String] {
            replies.compactMap { data in
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "input.text.append",
                      let text = obj["text"] as? String else { return nil }
                return text
            }
        }

        let summaryGate = MemoryGate()
        let dSummary = Devices()
        let summaryRuntime = dSummary.runtime(
            useAsyncMemories: true,
            loadMemories: { await summaryGate.wait() },
            memoryGraceTimeout: .seconds(30)
        )
        summaryRuntime.enteredForeground()
        summaryRuntime.screenUnlocked()
        try await summaryRuntime.signIn()
        try await summaryRuntime.refreshSummary()
        try check(summaryRuntime.summary != nil && summaryRuntime.canStart &&
                  summaryRuntime.summary?.memories == 0,
                  "refreshSummary publishes local summary immediately without waiting for slow Memento")
        await summaryGate.waitUntilStarted()
        await summaryGate.resolve([.init(text: "캐시된 기억", approved: true)])
        try await eventually("summary updated with fetched memory count") {
            summaryRuntime.summary?.memories == 1
        }
        let cachedStart = ContinuousClock.now
        try await summaryRuntime.startCall()
        try check(ContinuousClock.now - cachedStart < .seconds(10), "cached memories dial with zero wait")
        guard let cachedPost = dSummary.posts.first, let cachedPeer = dSummary.peers.first else {
            throw Failure(scenario: "cached call", line: #line)
        }
        try check(String(decoding: cachedPost, as: UTF8.self).contains("캐시된 기억"),
                  "cached memories placed directly in session.context")
        await cachedPeer.receive(Data(#"{"type":"session.created"}"#.utf8))
        try await Task.sleep(for: .milliseconds(20))
        try check(textInputs(in: dSummary.replies).isEmpty, "cached call needs no input.text.append")
        await summaryRuntime.stop()

        let gate = MemoryGate()
        let savedLock = NSLock()
        let savedNotes = Box<[(note: MementoNote, origin: String)]>([])
        let d = Devices()
        let runtime = d.runtime(
            useAsyncMemories: true,
            loadMemories: { await gate.wait() },
            saveMemory: { note, origin in
                savedLock.withLock { savedNotes.value.append((note, origin)) }
            },
            memoryGraceTimeout: .milliseconds(50)
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()

        try await runtime.startCall()
        guard let peer = d.peers.first, let post = d.posts.first else {
            throw Failure(scenario: "async call start", line: #line)
        }
        let initialPayload = String(decoding: post, as: UTF8.self)
        try check(initialPayload.contains("차분하게") && initialPayload.contains("[[mobiledesk:remember:주제|내용]]"),
                  "local profile and remember rule sent immediately")

        await gate.waitUntilStarted()
        await peer.receive(Data(#"{"type":"session.created"}"#.utf8))
        try check(d.replies.isEmpty, "no memory text sent before Memento resolves")

        await gate.resolve([
            .init(text: "커피는 아메리카노 선호", approved: true),
            .init(text: "미승인 메모", approved: false),
            .init(text: "서울 거주", approved: true)
        ])
        try await eventually("memory injected after session.created") {
            !textInputs(in: d.replies).isEmpty
        }
        let texts = textInputs(in: d.replies)
        try check(texts.count == 1 &&
                  texts[0].hasPrefix(CallRuntime.lateMemoryPrefix) &&
                  texts[0].contains("대답하지 말고 참고 사실로만 활용") &&
                  texts[0].contains("커피는 아메리카노 선호") &&
                  texts[0].contains("서울 거주") &&
                  !texts[0].contains("미승인 메모"), "late memories injected over data channel with non-reply prefix")

        let rememberCmd: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rem-ok", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:선호|차는 보리차 선호]]"
                ]],
                ["op": "ready", "command_id": "rem-secret", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:보안|비밀번호는 1234]]"
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: rememberCmd))
        func commandStatus(_ id: String) -> String? {
            for data in d.replies {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "computer.command.results",
                      let list = obj["results"] as? [[String: Any]] else { continue }
                if let item = list.first(where: { $0["command_id"] as? String == id }) {
                    return item["status"] as? String
                }
            }
            return nil
        }
        try await eventually("remember results") {
            commandStatus("rem-ok") != nil && commandStatus("rem-secret") != nil
        }
        try check(commandStatus("rem-ok") == "succeeded" && commandStatus("rem-secret") == "failed",
                  "audio-only remember succeeds for normal note and rejects sensitive note")
        let captured = savedLock.withLock { savedNotes.value }
        try check(captured.count == 1 && captured[0].note.topic == "선호" &&
                  captured[0].note.content == "차는 보리차 선호" &&
                  captured[0].origin == "user_stated" &&
                  runtime.memoryNotice == "기억했습니다 · 선호",
                  "only non-sensitive note reached Memento with user_stated origin")
        await runtime.stop()

        let dFast = Devices()
        let fastRuntime = dFast.runtime(
            useAsyncMemories: true,
            loadMemories: { [.init(text: "빠른 기억", approved: true)] },
            memoryGraceTimeout: .milliseconds(500)
        )
        fastRuntime.enteredForeground()
        fastRuntime.screenUnlocked()
        try await fastRuntime.signIn()
        try await fastRuntime.startCall()
        guard let fastPost = dFast.posts.first, let fastPeer = dFast.peers.first else {
            throw Failure(scenario: "fast peer", line: #line)
        }
        try check(String(decoding: fastPost, as: UTF8.self).contains("빠른 기억"),
                  "fast Memento within grace window included directly in session.context")
        await fastPeer.receive(Data(#"{"type":"session.created"}"#.utf8))
        try await Task.sleep(for: .milliseconds(20))
        try check(textInputs(in: dFast.replies).isEmpty, "fast Memento needs no input.text.append")
        await fastRuntime.stop()

        let bufferGate = MemoryGate()
        let d2 = Devices()
        let bufferedRuntime = d2.runtime(
            useAsyncMemories: true,
            loadMemories: { await bufferGate.wait() },
            memoryGraceTimeout: .milliseconds(30)
        )
        bufferedRuntime.enteredForeground()
        bufferedRuntime.screenUnlocked()
        try await bufferedRuntime.signIn()
        try await bufferedRuntime.startCall()
        guard let peer2 = d2.peers.first else { throw Failure(scenario: "buffered peer", line: #line) }
        await bufferGate.waitUntilStarted()
        await bufferGate.resolve([.init(text: "선도착 기억", approved: true)])
        try await Task.sleep(for: .milliseconds(20))
        try check(textInputs(in: d2.replies).isEmpty, "late memories arriving before session.created wait for session.created")
        await peer2.receive(Data(#"{"type":"session.created"}"#.utf8))
        try await eventually("buffered memory flushed on session.created") {
            textInputs(in: d2.replies).contains {
                $0.hasPrefix(CallRuntime.lateMemoryPrefix) && $0.contains("선도착 기억")
            }
        }
        await bufferedRuntime.stop()

        let stallingGate = MemoryGate()
        let d3 = Devices()
        let stallingRuntime = d3.runtime(
            useAsyncMemories: true,
            loadMemories: { await stallingGate.wait() },
            memoryGraceTimeout: .milliseconds(50)
        )
        stallingRuntime.enteredForeground()
        stallingRuntime.screenUnlocked()
        try await stallingRuntime.signIn()
        try await stallingRuntime.startCall()
        await stallingGate.waitUntilStarted()
        await stallingRuntime.stop()
        let cancelLimit = ContinuousClock.now + .seconds(2)
        while !(await stallingGate.cancelled) {
            guard ContinuousClock.now < cancelLimit else {
                throw Failure(scenario: "stalling fetch cancelled on stop", line: #line)
            }
            try await Task.sleep(for: .milliseconds(2))
        }

        let largeNotes = (1...25).map {
            CallInstructionAssembler.MemoryNote(text: "기억 \($0): " + String(repeating: "가나다", count: 80), approved: true)
        }
        let chunks = CallRuntime.memoryInjectionChunks(largeNotes)
        try check(chunks.count > 1 && chunks.allSatisfy {
            $0.hasPrefix(CallRuntime.lateMemoryPrefix) && $0.utf8.count <= 3_800
        }, "memory injection chunks stay within 3800 UTF-8 bytes")
    }

    private actor SaveGate {
        private var continuation: CheckedContinuation<Void, Error>?
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private var started = false
        private(set) var calls = 0
        private(set) var cancelled = false

        func wait() async throws {
            calls += 1
            started = true
            startedContinuation?.resume()
            startedContinuation = nil
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startedContinuation = $0 }
        }

        func succeed() {
            continuation?.resume()
            continuation = nil
        }

        func fail(_ error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }

        func cancel() {
            cancelled = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }
    }

    private static func proactiveAutoRemember() async throws {
        func commandStatus(_ id: String, in replies: [Data]) -> String? {
            for data in replies {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "computer.command.results",
                      let list = obj["results"] as? [[String: Any]] else { continue }
                if let item = list.first(where: { $0["command_id"] as? String == id }) {
                    return item["status"] as? String
                }
            }
            return nil
        }

        let savedLock = NSLock()
        let savedRecords = Box<[(note: MementoNote, origin: String)]>([])
        let stallGate = SaveGate()
        let shouldStall = Box<Bool>(false)
        let shouldFail = Box<Bool>(false)

        let d = Devices()
        d.context = (
            CallProfile(systemPrompt: "차분하게", skills: []),
            [
                .init(text: "서울 거주", approved: true),
                .init(text: "자주 연락함", approved: true, topic: "엄마"),
                .init(text: "미승인 메모", approved: false)
            ]
        )
        let runtime = d.runtime(
            saveMemory: { note, origin in
                if savedLock.withLock({ shouldStall.value }) {
                    try await stallGate.wait()
                }
                if savedLock.withLock({ shouldFail.value }) {
                    throw MementoError.unavailable
                }
                savedLock.withLock { savedRecords.value.append((note, origin)) }
            }
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall(computerVideoSize: (400, 800))
        guard let peer = d.peers.first, let connID = runtime.connectionID,
              let layout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800) else {
            throw Failure(scenario: "auto remember screen call", line: #line)
        }
        runtime.computerFrameSent(connectionID: connID, layout: layout, capturedAt: .now, ntpMilliseconds: 0)

        let originBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "exp-1", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:음료|녹차를 좋아함]]"
                ]],
                ["op": "ready", "command_id": "auto-1", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:앱|메신저는 카카오톡 사용]]"
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: originBatch))
        try await eventually("origin batch results") {
            commandStatus("exp-1", in: d.replies) != nil && commandStatus("auto-1", in: d.replies) != nil
        }
        try await eventually("origin batch saved") {
            savedLock.withLock { savedRecords.value.count } == 2
        }
        let records1 = savedLock.withLock { savedRecords.value }
        try check(commandStatus("exp-1", in: d.replies) == "succeeded" &&
                  commandStatus("auto-1", in: d.replies) == "succeeded",
                  "explicit and auto remember both succeed")
        try check(records1[0].origin == "user_stated" && records1[0].note.topic == "음료" &&
                  records1[1].origin == "agent_inferred" && records1[1].note.topic == "앱" &&
                  records1[1].note.content == "메신저는 카카오톡 사용",
                  "explicit uses user_stated and auto uses agent_inferred")
        try check(runtime.memoryNotice == "기억했습니다 · 앱" && runtime.inkText == nil,
                  "auto remember sets one-line notice without showInk or TTS")

        let dedupBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "dup-loaded", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:지역|  서울   거주  ]]"
                ]],
                ["op": "ready", "command_id": "dup-topic-same", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:엄마|자주   연락함]]"
                ]],
                ["op": "ready", "command_id": "diff-topic-same-content", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:동생|자주 연락함]]"
                ]],
                ["op": "ready", "command_id": "dup-saved", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:앱|메신저는   카카오톡 사용]]"
                ]],
                ["op": "ready", "command_id": "explicit-resave", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:음료|녹차를   좋아함]]"
                ]],
                ["op": "ready", "command_id": "sens-auto", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:계정|내 비밀번호는 1234]]"
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: dedupBatch))
        try await eventually("dedup and explicit resave batch") {
            commandStatus("sens-auto", in: d.replies) != nil &&
            savedLock.withLock { savedRecords.value.count } == 4
        }
        try await Task.sleep(for: .milliseconds(30))
        let afterDedup = savedLock.withLock { savedRecords.value }
        try check(commandStatus("dup-loaded", in: d.replies) == "succeeded" &&
                  commandStatus("dup-topic-same", in: d.replies) == "succeeded" &&
                  commandStatus("diff-topic-same-content", in: d.replies) == "succeeded" &&
                  commandStatus("dup-saved", in: d.replies) == "succeeded" &&
                  commandStatus("explicit-resave", in: d.replies) == "succeeded" &&
                  commandStatus("sens-auto", in: d.replies) == "failed",
                  "topic-aware dedup distinguishes topics, explicit remember never blocked, sensitive fails")
        try check(afterDedup.count == 4 &&
                  afterDedup.contains(where: { $0.origin == "agent_inferred" && $0.note.topic == "동생" && $0.note.content == "자주 연락함" }) &&
                  afterDedup.filter({ $0.origin == "user_stated" && $0.note.topic == "음료" }).count == 2 &&
                  runtime.inkText == nil,
                  "different topic saves independently and explicit remember always writes")

        savedLock.withLock { shouldFail.value = true }
        let noticeBeforeFail = runtime.memoryNotice
        let failBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "auto-fail", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:실패|저장 실패 테스트]]"
                ]],
                ["op": "ready", "command_id": "click-after-fail", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: failBatch))
        try await eventually("click after failed auto-save") {
            commandStatus("click-after-fail", in: d.replies) != nil
        }
        try await Task.sleep(for: .milliseconds(30))
        try check(commandStatus("auto-fail", in: d.replies) == "succeeded" &&
                  commandStatus("click-after-fail", in: d.replies) == "succeeded" &&
                  runtime.hasSession && runtime.canControl &&
                  d.actions == [.tap(x: 0.5, y: 0.5)] &&
                  runtime.memoryNotice == noticeBeforeFail &&
                  savedLock.withLock { savedRecords.value.count } == 4,
                  "background failure does not disrupt call, control, or show false notice")
        savedLock.withLock { shouldFail.value = false }

        savedLock.withLock { shouldStall.value = true }
        let slowBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "auto-slow-1", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:절차|사파리에서 날씨 확인]]"
                ]],
                ["op": "ready", "command_id": "auto-slow-dup", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:절차|사파리에서   날씨 확인]]"
                ]],
                ["op": "ready", "command_id": "click-during-slow", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: slowBatch))
        try await eventually("click completes immediately while Memento stalls") {
            commandStatus("click-during-slow", in: d.replies) != nil
        }
        try check(commandStatus("auto-slow-1", in: d.replies) == "succeeded" &&
                  commandStatus("auto-slow-dup", in: d.replies) == "succeeded" &&
                  commandStatus("click-during-slow", in: d.replies) == "succeeded" &&
                  d.actions.count == 2 &&
                  runtime.memoryNotice == noticeBeforeFail &&
                  runtime.inkText == nil,
                  "stalling Memento server causes zero delay to subsequent click and deduplicates in-flight auto-save")
        await stallGate.waitUntilStarted()
        try check(await stallGate.calls == 1, "in-flight duplicate skipped before network call")
        await stallGate.succeed()
        try await eventually("slow auto-save shows notice on completion") {
            runtime.memoryNotice == "기억했습니다 · 절차"
        }
        try check(savedLock.withLock { savedRecords.value.count } == 5 && runtime.inkText == nil,
                  "slow auto-save updates notice after network success without speech")
        savedLock.withLock { shouldStall.value = false }

        await runtime.stopControl()
        let postStopBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "auto-post-stop", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:연락처|엄마에게 자주 전화함]]"
                ]],
                ["op": "ready", "command_id": "click-post-stop", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]
        await peer.receive(try JSONSerialization.data(withJSONObject: postStopBatch))
        try await eventually("post-stop auto-save") {
            commandStatus("click-post-stop", in: d.replies) != nil &&
            runtime.memoryNotice == "기억했습니다 · 연락처"
        }
        try check(commandStatus("auto-post-stop", in: d.replies) == "succeeded" &&
                  commandStatus("click-post-stop", in: d.replies) == "failed" &&
                  savedLock.withLock { savedRecords.value.count } == 6,
                  "auto-save still works after stopControl while click fails")

        await runtime.stop()
        try check(runtime.memoryNotice == nil, "memoryNotice cleared on call end")

        let hangupGate = SaveGate()
        let hangupWrites = Box<[(note: MementoNote, origin: String)]>([])
        let dHangup = Devices()
        let hangupRuntime = dHangup.runtime(
            saveMemory: { note, origin in
                try await hangupGate.wait()
                savedLock.withLock { hangupWrites.value.append((note, origin)) }
            }
        )
        hangupRuntime.enteredForeground()
        hangupRuntime.screenUnlocked()
        try await hangupRuntime.signIn()
        try await hangupRuntime.startCall()
        guard let hangupPeer = dHangup.peers.first else { throw Failure(scenario: "hangup peer", line: #line) }
        let hangupBatch: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "auto-before-hangup", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:마무리|통화 종료 직전 자동 저장]]"
                ]],
                ["op": "ready", "command_id": "hangup-now", "command": [
                    "type": "computer.hangup"
                ]]
            ]
        ]
        await hangupPeer.receive(try JSONSerialization.data(withJSONObject: hangupBatch))
        await hangupGate.waitUntilStarted()
        try await eventually("hangup ends call while auto-save stays in flight") {
            !hangupRuntime.hasSession && !hangupRuntime.stopping
        }
        let hangupCancelled = await hangupGate.cancelled
        try check(!hangupCancelled && hangupRuntime.memoryNotice == nil,
                  "hangup does not cancel in-flight auto-save")
        try await hangupRuntime.startCall()
        await hangupGate.succeed()
        try await eventually("in-flight auto-save completes after hangup") {
            savedLock.withLock { hangupWrites.value.count } == 1
        }
        try await Task.sleep(for: .milliseconds(30))
        try check(hangupRuntime.memoryNotice == nil,
                  "completed write from previous call never shows memoryNotice on newer call")
        await hangupRuntime.stop()

        let lockGate = SaveGate()
        let lockWrites = Box<Int>(0)
        let dLock = Devices()
        let lockRuntime = dLock.runtime(
            saveMemory: { _, _ in
                try await lockGate.wait()
                savedLock.withLock { lockWrites.value += 1 }
            }
        )
        lockRuntime.enteredForeground()
        lockRuntime.screenUnlocked()
        try await lockRuntime.signIn()
        try await lockRuntime.startCall()
        guard let lockPeer = dLock.peers.first else { throw Failure(scenario: "lock peer", line: #line) }
        await lockPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [["op": "ready", "command_id": "auto-before-lock", "command": [
                "type": "computer.text", "text": "[[mobiledesk:remember_auto:잠금|화면 잠금 직전 자동 저장]]"
            ]]]
        ]))
        await lockGate.waitUntilStarted()
        await lockRuntime.screenLocked()
        let lockCancelled = await lockGate.cancelled
        try check(!lockRuntime.hasSession && !lockCancelled,
                  "screenLocked does not cancel in-flight auto-save")
        await lockGate.succeed()
        try await eventually("in-flight auto-save completes after screenLocked") {
            savedLock.withLock { lockWrites.value } == 1
        }
        try check(lockRuntime.memoryNotice == nil, "no stale notice after screenLocked")

        let inflightGate1 = SaveGate()
        let inflightGate2 = SaveGate()
        let inflightWrites = Box<[(note: MementoNote, origin: String)]>([])
        let dInflight = Devices()
        let inflightRuntime = dInflight.runtime(
            saveMemory: { note, origin in
                if note.content == "아침에 산책함" {
                    try await inflightGate1.wait()
                } else if note.content == "저녁에 독서함" && origin == "agent_inferred" {
                    try await inflightGate2.wait()
                }
                savedLock.withLock { inflightWrites.value.append((note, origin)) }
            }
        )
        inflightRuntime.enteredForeground()
        inflightRuntime.screenUnlocked()
        try await inflightRuntime.signIn()
        try await inflightRuntime.startCall()
        guard let inflightPeer = dInflight.peers.first else { throw Failure(scenario: "inflight peer", line: #line) }
        await inflightPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "inflight-auto-1", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:습관|아침에 산책함]]"
                ]],
                ["op": "ready", "command_id": "inflight-exp-1", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:습관|아침에 산책함]]"
                ]]
            ]
        ]))
        await inflightGate1.waitUntilStarted()
        try await Task.sleep(for: .milliseconds(25))
        try check(await inflightGate1.calls == 1 && commandStatus("inflight-exp-1", in: dInflight.replies) == nil,
                  "explicit remember awaits identical in-flight auto-save instead of duplicating")
        await inflightGate1.succeed()
        try await eventually("explicit remember finishes when awaited auto-save succeeds") {
            commandStatus("inflight-exp-1", in: dInflight.replies) == "succeeded"
        }
        try check(savedLock.withLock { inflightWrites.value.count } == 1 &&
                  inflightRuntime.memoryNotice == "기억했습니다 · 습관",
                  "coalesced auto-save + explicit remember performs exactly one write")

        await inflightPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "inflight-auto-2", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:독서|저녁에 독서함]]"
                ]],
                ["op": "ready", "command_id": "inflight-exp-2", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember:독서|저녁에 독서함]]"
                ]]
            ]
        ]))
        await inflightGate2.waitUntilStarted()
        await inflightGate2.fail(MementoError.unavailable)
        try await eventually("explicit remember falls back when awaited auto-save fails") {
            commandStatus("inflight-exp-2", in: dInflight.replies) == "succeeded"
        }
        let fallbackWrites = savedLock.withLock { inflightWrites.value }
        try check(fallbackWrites.count == 2 &&
                  fallbackWrites[1].origin == "user_stated" &&
                  fallbackWrites[1].note.content == "저녁에 독서함" &&
                  inflightRuntime.memoryNotice == "기억했습니다 · 독서",
                  "explicit remember saves with user_stated when awaited auto-save fails")
        await inflightRuntime.stop()

        let fetchAttempt = Box<Int>(0)
        let dFetchFail = Devices()
        let fetchFailRuntime = dFetchFail.runtime(
            useAsyncMemories: true,
            loadMemories: {
                let n = savedLock.withLock {
                    fetchAttempt.value += 1
                    return fetchAttempt.value
                }
                if n == 1 { return nil }
                return [
                    .init(text: "기존 기억 하나", approved: true, topic: "기존"),
                    .init(text: "기존 기억 둘", approved: true, topic: "기존"),
                    .init(text: "실패 중 저장한 기억", approved: true, topic: "신규")
                ]
            },
            saveMemory: { _, _ in },
            memoryGraceTimeout: .milliseconds(500)
        )
        fetchFailRuntime.enteredForeground()
        fetchFailRuntime.screenUnlocked()
        try await fetchFailRuntime.signIn()
        try await fetchFailRuntime.startCall()
        guard let failPeer1 = dFetchFail.peers.first else { throw Failure(scenario: "fetch fail peer", line: #line) }
        await failPeer1.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [["op": "ready", "command_id": "save-after-fetch-fail", "command": [
                "type": "computer.text", "text": "[[mobiledesk:remember_auto:신규|실패 중 저장한 기억]]"
            ]]]
        ]))
        try await eventually("save succeeds after failed initial fetch") {
            fetchFailRuntime.memoryNotice == "기억했습니다 · 신규"
        }
        await fetchFailRuntime.stop()
        try await fetchFailRuntime.startCall()
        guard dFetchFail.posts.count == 2 else { throw Failure(scenario: "second call post", line: #line) }
        let secondCallPayload = String(decoding: dFetchFail.posts[1], as: UTF8.self)
        try check(savedLock.withLock { fetchAttempt.value } == 2 &&
                  secondCallPayload.contains("기존 기억 하나") &&
                  secondCallPayload.contains("기존 기억 둘") &&
                  secondCallPayload.contains("실패 중 저장한 기억"),
                  "failed fetch plus auto-save does not poison cache or hide prior memories on next call")
        await fetchFailRuntime.stop()

        let lateGate = MemoryGate()
        let lateWrites = Box<Int>(0)
        let dLate = Devices()
        let lateRuntime = dLate.runtime(
            useAsyncMemories: true,
            loadMemories: { await lateGate.wait() },
            saveMemory: { _, _ in
                savedLock.withLock { lateWrites.value += 1 }
            },
            memoryGraceTimeout: .milliseconds(30),
            memoryNoticeDuration: .milliseconds(60)
        )
        lateRuntime.enteredForeground()
        lateRuntime.screenUnlocked()
        try await lateRuntime.signIn()
        try await lateRuntime.startCall()
        guard let latePeer = dLate.peers.first else { throw Failure(scenario: "late peer", line: #line) }
        await lateGate.waitUntilStarted()
        await latePeer.receive(Data(#"{"type":"session.created"}"#.utf8))
        await lateGate.resolve([.init(text: "Coffee: Americano", approved: true, topic: "음료")])
        try await eventually("late memory injected") {
            dLate.replies.contains {
                String(decoding: $0, as: UTF8.self).contains("Coffee: Americano")
            }
        }
        let lateDedup: [String: Any] = [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "late-dup", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:음료|  coffee:   americano  ]]"
                ]],
                ["op": "ready", "command_id": "late-new", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:remember_auto:취미|주말에 등산함]]"
                ]]
            ]
        ]
        await latePeer.receive(try JSONSerialization.data(withJSONObject: lateDedup))
        try await eventually("late audio-only auto-save") {
            lateRuntime.memoryNotice == "기억했습니다 · 취미"
        }
        try await eventually("late auto-save results") {
            commandStatus("late-dup", in: dLate.replies) != nil && commandStatus("late-new", in: dLate.replies) != nil
        }
        try check(commandStatus("late-dup", in: dLate.replies) == "succeeded" &&
                  commandStatus("late-new", in: dLate.replies) == "succeeded" &&
                  savedLock.withLock { lateWrites.value } == 1 &&
                  lateRuntime.inkText == nil,
                  "background-synced memory deduplicates case-insensitively and audio-only auto-save works")
        try await eventually("memoryNotice auto-clears after duration") {
            lateRuntime.memoryNotice == nil
        }
        await lateRuntime.stop()
    }

    private actor RecallGate {
        private var continuation: CheckedContinuation<[MementoNote], Error>?
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private var started = false
        private(set) var cancelled = false

        func wait() async throws -> [MementoNote] {
            started = true
            startedContinuation?.resume()
            startedContinuation = nil
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startedContinuation = $0 }
        }

        func resolve(_ notes: [MementoNote]) {
            continuation?.resume(returning: notes)
            continuation = nil
        }

        func cancel() {
            cancelled = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }
    }

    private static func onDemandRecall() async throws {
        func textInputs(in replies: [Data]) -> [String] {
            replies.compactMap { data in
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "input.text.append",
                      let text = obj["text"] as? String else { return nil }
                return text
            }
        }
        func commandStatus(_ id: String, in replies: [Data]) -> String? {
            for data in replies {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "computer.command.results",
                      let list = obj["results"] as? [[String: Any]] else { continue }
                if let item = list.first(where: { $0["command_id"] as? String == id }) {
                    return item["status"] as? String
                }
            }
            return nil
        }

        let recallHeader = CallAction.resultHeader(label: "기억 조회 결과")
        let slowGate = RecallGate()
        let lock = NSLock()
        let queries = Box<[String]>([])
        let d = Devices()
        let runtime = d.runtime(
            recallQuery: { query in
                lock.withLock { queries.value.append(query) }
                switch query {
                case "가족 취향":
                    let notes = try await slowGate.wait()
                    let safe = notes.filter { !MementoClient.containsSensitiveData($0.topic + "\n" + $0.content) }
                    return MementoQueryResult(
                        notes: safe,
                        filteredSensitiveCount: notes.count - safe.count,
                        elapsedMilliseconds: 12
                    )
                case "없는 사람":
                    return MementoQueryResult(notes: [], filteredSensitiveCount: 0, elapsedMilliseconds: 5)
                case "오류 검색":
                    throw MementoError.unavailable
                default:
                    return MementoQueryResult(
                        notes: [MementoNote(id: "id-\(query)", type: .fact, topic: "기억", content: "조회됨: \(query)")],
                        filteredSensitiveCount: 0,
                        elapsedMilliseconds: 7
                    )
                }
            }
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall(computerVideoSize: (400, 800))
        guard let peer = d.peers.first, let connID = runtime.connectionID,
              let layout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800) else {
            throw Failure(scenario: "recall screen call", line: #line)
        }
        runtime.computerFrameSent(connectionID: connID, layout: layout, capturedAt: .now, ntpMilliseconds: 0)

        await peer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rec-slow", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:가족 취향]]"
                ]],
                ["op": "ready", "command_id": "click-after-rec", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]))
        try await eventually("click finishes immediately while recall stalls") {
            commandStatus("click-after-rec", in: d.replies) != nil
        }
        try check(commandStatus("rec-slow", in: d.replies) == "succeeded" &&
                  commandStatus("click-after-rec", in: d.replies) == "succeeded" &&
                  d.actions == [.tap(x: 0.5, y: 0.5)],
                  "stalling recall never blocks subsequent click")
        await slowGate.waitUntilStarted()
        await slowGate.resolve([
            MementoNote(id: "rec-1", type: .fact, topic: "가족", content: "조카는 박시험"),
            MementoNote(id: "rec-secret", type: .fact, topic: "로그인", content: "내 비밀번호는 1234")
        ])
        try await eventually("recall result sent to session") {
            !textInputs(in: d.replies).isEmpty
        }
        let firstText = textInputs(in: d.replies)[0]
        try check(firstText.hasPrefix(recallHeader) &&
                  firstText.contains("- [가족] 조카는 박시험") &&
                  !firstText.contains("1234") &&
                  firstText.utf8.count <= 3_800,
                  "recall result uses fact-only prefix and strips sensitive notes")
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        try check(runtime.diagnostics.recallCount == 1 && runtime.diagnostics.lastRecallMs == 12 &&
                  runtime.diagnostics.lastRecallIDs == ["rec-1"] &&
                  !runtime.diagnostics.suiteTrace.joined().contains("가족 취향") &&
                  !runtime.diagnostics.suiteTrace.joined().contains("박시험"),
                  "diagnostics records only count, ms, and IDs without logging query or memory text")
        #endif

        await peer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rec-empty", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:없는 사람]]"
                ]],
                ["op": "ready", "command_id": "rec-err", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:오류 검색]]"
                ]]
            ]
        ]))
        try await eventually("empty and error recall responses") {
            textInputs(in: d.replies).count == 3
        }
        let textsAfter = Set(textInputs(in: d.replies).dropFirst())
        try check(textsAfter == [recallHeader + "일치하는 기억이 없습니다.",
                                 recallHeader + "기억을 조회하지 못했습니다."] &&
                  runtime.hasSession && runtime.canControl,
                  "an empty recall and a failed one are told apart without disrupting call or control")

        await runtime.stopControl()
        await peer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rec-post-stop", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:이전 대화]]"
                ]],
                ["op": "ready", "command_id": "click-post-stop", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]))
        try await eventually("post-stop recall delivers result") {
            commandStatus("click-post-stop", in: d.replies) != nil &&
            textInputs(in: d.replies).count == 4
        }
        try check(commandStatus("rec-post-stop", in: d.replies) == "succeeded" &&
                  commandStatus("click-post-stop", in: d.replies) == "failed" &&
                  textInputs(in: d.replies)[3].contains("조회됨: 이전 대화"),
                  "recall works after stopControl while click fails")
        await runtime.stop()

        let staleGate = RecallGate()
        let dAudio = Devices()
        let audioRuntime = dAudio.runtime(
            recallQuery: { query in
                if query == "중단 예정" {
                    let notes = try await staleGate.wait()
                    return MementoQueryResult(notes: notes, filteredSensitiveCount: 0, elapsedMilliseconds: 3)
                }
                if query == "대용량" {
                    let notes = (1...8).map {
                        MementoNote(id: "big-\($0)", type: .fact, topic: "주제\($0)",
                                    content: "항목\($0)-" + String(repeating: "가나다", count: 80))
                    }
                    return MementoQueryResult(notes: notes, filteredSensitiveCount: 0, elapsedMilliseconds: 9)
                }
                return MementoQueryResult(
                    notes: [MementoNote(id: "a-1", type: .fact, topic: "호칭", content: "팀장은 김가상")],
                    filteredSensitiveCount: 0,
                    elapsedMilliseconds: 4
                )
            }
        )
        audioRuntime.enteredForeground()
        audioRuntime.screenUnlocked()
        try await audioRuntime.signIn()
        try await audioRuntime.startCall()
        guard let audioPeer = dAudio.peers.first else { throw Failure(scenario: "audio recall peer", line: #line) }
        await audioPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rec-audio", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:김가상]]"
                ]],
                ["op": "ready", "command_id": "rec-big", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:대용량]]"
                ]],
                ["op": "ready", "command_id": "rec-stale", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:중단 예정]]"
                ]]
            ]
        ]))
        try await eventually("audio recall delivers single and chunked results") {
            let sent = textInputs(in: dAudio.replies)
            return sent.contains { $0.contains("팀장은 김가상") } &&
                (1...8).allSatisfy { idx in sent.contains { $0.contains("항목\(idx)-") } }
        }
        let bigChunks = textInputs(in: dAudio.replies).filter { $0.contains("항목") }
        try check(bigChunks.count > 1 && bigChunks.allSatisfy {
            $0.hasPrefix(recallHeader) && $0.utf8.count <= 3_800
        }, "all 8 large recall notes delivered across ordered <=3800B chunks without dropping items")
        await staleGate.waitUntilStarted()
        await audioRuntime.stop()
        let staleCancelled = await staleGate.cancelled
        try check(staleCancelled, "recall task cancelled on stop")
        let countAfterStop = textInputs(in: dAudio.replies).count
        try await audioRuntime.startCall()
        await staleGate.resolve([MementoNote(type: .fact, topic: "오래됨", content: "누수 금지")])
        try await Task.sleep(for: .milliseconds(30))
        try check(textInputs(in: dAudio.replies).count == countAfterStop,
                  "stale recall from ended call never leaks into new call")
        await audioRuntime.stop()

        let oversized = (1...8).map {
            MementoNote(type: .fact, topic: "주제\($0)", content: "아이템\($0):" + String(repeating: "가나다", count: 80))
        }
        let recallChunks = CallRuntime.resultMessages(
            .init(succeeded: true, lines: CallRuntime.recallLines(oversized)), label: "기억 조회 결과"
        )
        try check(recallChunks.count > 1 &&
                  recallChunks.allSatisfy { $0.hasPrefix(recallHeader) && $0.utf8.count <= 3_800 } &&
                  (1...8).allSatisfy { idx in recallChunks.contains { $0.contains("아이템\(idx):") } },
                  "a long result delivers every note in ordered <=3800B chunks")
    }

    private static func agentActionsInACall() async throws {
        func instructions(_ runtime: CallRuntime) -> String {
            guard case .live(let live) = runtime.state else { return "" }
            return live.request.packet.instructions
        }
        func results(_ d: Devices) -> [String] {
            d.replies.compactMap { data in
                let sent = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                return sent?["type"] as? String == "input.text.append" ? sent?["text"] as? String : nil
            }
        }
        func ask(_ d: Devices, _ name: String, _ value: String) async throws {
            guard let peer = d.peers.last else { throw Failure(scenario: "agent action peer", line: #line) }
            await peer.receive(try JSONSerialization.data(withJSONObject: ["type": "computer.commands", "updates": [
                ["op": "ready", "command_id": UUID().uuidString, "command": [
                    "type": "computer.text", "text": "[[mobiledesk:\(name):\(value)]]"
                ]]
            ]]))
        }
        for (connected, size) in [(false, nil), (true, nil), (true, (400, 800))] as [(Bool, (width: Int, height: Int)?)] {
            let d = Devices(), actions = StandInAgentActions()
            let runtime = d.runtime()
            actions.isConnected = connected
            runtime.agentActions = actions
            runtime.enteredForeground()
            runtime.screenUnlocked()
            try await runtime.signIn()
            try await runtime.startCall(computerVideoSize: size)
            try check(instructions(runtime).contains("[[mobiledesk:recall:") &&
                      instructions(runtime).contains("[[mobiledesk:send_message:") == connected,
                      "a ChatGPT call offers agents only with a Mac")
            await runtime.stop()
        }

        let header = CallAction.resultHeader(label: "에이전트 결과")
        let d = Devices(), actions = StandInAgentActions()
        let runtime = d.runtime()
        runtime.agentActions = actions
        runtime.enteredForeground()
        runtime.screenUnlocked()
        try await runtime.signIn()
        try await runtime.startCall()
        for (index, call) in StandInAgentActions.everyCall.enumerated() {
            try await ask(d, call.name, call.value)
            try await eventually("\(call.name) reaches ChatGPT") { results(d).count == index + 1 }
            try check(actions.ran.last == call.ran && results(d).last == header + "done: \(call.ran)\nid 41", "\(call.name) runs once and its result is told")
        }
        actions.isConnected = false
        let before = actions.ran.count
        try await ask(d, "send_message", "alpha|안녕")
        try await eventually("a lost Mac is told") { results(d).last == header + "Mac 연결이 필요합니다." }
        try check(actions.ran.count == before, "nothing runs without a Mac")
        actions.isConnected = true

        for (name, value, succeeds, notice) in [
            ("send_message", "alpha|늦은 말", false, "failed: send 늦은 말 to alpha"), ("stop_agent", "alpha", true, nil),
            ("last_answer", "alpha", false, nil), ("choose_option", "d-1|1", false, "failed: choose 1 for d-1")
        ] as [(String, String, Bool, String?)] {
            if !runtime.hasSession { try await runtime.startCall() }
            runtime.clearSetupNotice()
            let gate = AsyncStream<Void>.makeStream()
            actions.gate = gate.stream
            actions.succeeds = succeeds
            let ran = actions.ran.count, told = results(d).count
            try await ask(d, name, value)
            try await eventually("\(name) begins") { actions.ran.count == ran + 1 }
            await runtime.stop()
            await runtime.enteredBackground()
            gate.continuation.finish()
            if let notice {
                try await eventually("a failure after the call is shown") { runtime.setupNotice == notice }
                try check(runtime.lastBackgroundNotice == notice, "it is also shown outside the app")
            } else {
                try await Task.sleep(for: .milliseconds(30))
                try check(runtime.setupNotice == nil, "\(name) needs no notice")
            }
            try check(results(d).count == told, "a call that is over gets no result")
            runtime.enteredForeground()
        }

        let gate = AsyncStream<Void>.makeStream()
        actions.gate = gate.stream
        actions.succeeds = true
        runtime.clearSetupNotice()
        if !runtime.hasSession { try await runtime.startCall() }
        let ran = actions.ran.count, told = results(d).count
        try await ask(d, "send_message", "alpha|다시 연결")
        try await eventually("a message begins before the next connection") { actions.ran.count == ran + 1 }
        await runtime.stop()
        try await runtime.startCall()
        gate.continuation.finish()
        try await eventually("a message that the next connection was not told about is shown") {
            runtime.setupNotice == "done: send 다시 연결 to alpha"
        }
        try check(results(d).count == told, "a result never goes to another connection")
        await runtime.stop()
    }

    private actor OptionalMemoryGate {
        private var continuation: CheckedContinuation<[CallInstructionAssembler.MemoryNote]?, Never>?
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private var started = false

        func wait() async -> [CallInstructionAssembler.MemoryNote]? {
            started = true
            startedContinuation?.resume()
            startedContinuation = nil
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { startedContinuation = $0 }
        }

        func resolve(_ notes: [CallInstructionAssembler.MemoryNote]?) {
            continuation?.resume(returning: notes)
            continuation = nil
        }
    }

    private static func injectedMemoriesTracking() async throws {
        let dDirect = Devices()
        dDirect.context = (
            CallProfile(systemPrompt: "차분하게", skills: []),
            [
                .init(text: "아메리카노 선호", approved: true, topic: "음료"),
                .init(text: "비공개", approved: false, topic: "숨김")
            ]
        )
        let directRuntime = dDirect.runtime()
        directRuntime.enteredForeground()
        directRuntime.screenUnlocked()
        try await directRuntime.signIn()
        try check(directRuntime.injectedMemoryState == .idle && directRuntime.injectedMemories.isEmpty,
                  "initial injected memory state is idle")
        try await directRuntime.startCall()
        try check(directRuntime.injectedMemoryState == .loaded(1) &&
                  directRuntime.injectedMemories.count == 1 &&
                  directRuntime.injectedMemories[0].text == "아메리카노 선호" &&
                  directRuntime.injectedMemories[0].topic == "음료",
                  "context-loaded call records approved injected memories immediately")
        dDirect.micAllowed = false
        do {
            try await directRuntime.startCall(computerVideoSize: (400, 800))
            throw Failure(scenario: "expected failed upgrade", line: #line)
        } catch CallRuntime.Failure.microphoneDenied {}
        dDirect.micAllowed = true
        try check(directRuntime.hasSession &&
                  directRuntime.injectedMemoryState == .loaded(1) &&
                  directRuntime.injectedMemories.count == 1 &&
                  directRuntime.injectedMemories[0].text == "아메리카노 선호",
                  "failed screen-share upgrade restores previous injected memories while audio call continues")
        await directRuntime.stop()
        try check(directRuntime.injectedMemoryState == .idle && directRuntime.injectedMemories.isEmpty,
                  "stop resets injectedMemories and injectedMemoryState to idle")

        let lateGate = OptionalMemoryGate()
        let dLate = Devices()
        let lateRuntime = dLate.runtime(
            useAsyncMemories: true,
            loadMemories: { await lateGate.wait() },
            memoryGraceTimeout: .milliseconds(30)
        )
        lateRuntime.enteredForeground()
        lateRuntime.screenUnlocked()
        try await lateRuntime.signIn()
        try await lateRuntime.startCall()
        guard let latePeer = dLate.peers.first else { throw Failure(scenario: "injected late peer", line: #line) }
        try check(lateRuntime.injectedMemoryState == .loading && lateRuntime.injectedMemories.isEmpty,
                  "slow fetch keeps injectedMemoryState in loading")
        await lateGate.waitUntilStarted()
        await lateGate.resolve([
            .init(text: "기억 1", approved: true, topic: "주제 1"),
            .init(text: "기억 2", approved: true, topic: "주제 2")
        ])
        try await Task.sleep(for: .milliseconds(25))
        try check(lateRuntime.injectedMemoryState == .loading && lateRuntime.injectedMemories.isEmpty,
                  "buffered memories stay loading until sendText actually succeeds")
        await latePeer.receive(Data(#"{"type":"session.created"}"#.utf8))
        try await eventually("injected memories marked loaded after sendText succeeds") {
            lateRuntime.injectedMemoryState == .loaded(2)
        }
        try check(lateRuntime.injectedMemories.map(\.text) == ["기억 1", "기억 2"],
                  "delivered late memories stored in memory")
        await lateRuntime.stop()
        try check(lateRuntime.injectedMemoryState == .idle && lateRuntime.injectedMemories.isEmpty,
                  "stop clears late injected memories")

        let sendFailGate = OptionalMemoryGate()
        let dSendFail = Devices()
        let sendFailRuntime = dSendFail.runtime(
            useAsyncMemories: true,
            loadMemories: { await sendFailGate.wait() },
            memoryGraceTimeout: .milliseconds(30)
        )
        sendFailRuntime.enteredForeground()
        sendFailRuntime.screenUnlocked()
        try await sendFailRuntime.signIn()
        try await sendFailRuntime.startCall()
        guard let sendFailPeer = dSendFail.peers.first else { throw Failure(scenario: "send fail peer", line: #line) }
        dSendFail.failDataChannelSend = true
        await sendFailPeer.receive(Data(#"{"type":"session.created"}"#.utf8))
        await sendFailGate.waitUntilStarted()
        await sendFailGate.resolve([.init(text: "전달 실패 기억", approved: true, topic: "실패")])
        try await eventually("failed sendText transitions injectedMemoryState to failed") {
            sendFailRuntime.injectedMemoryState == .failed
        }
        try check(sendFailRuntime.injectedMemories.isEmpty,
                  "failed sendText never marks memories as delivered")
        await sendFailRuntime.stop()

        let fetchFailGate = OptionalMemoryGate()
        let dFetchFail = Devices()
        let fetchFailRuntime = dFetchFail.runtime(
            useAsyncMemories: true,
            loadMemories: { await fetchFailGate.wait() },
            memoryGraceTimeout: .milliseconds(30)
        )
        fetchFailRuntime.enteredForeground()
        fetchFailRuntime.screenUnlocked()
        try await fetchFailRuntime.signIn()
        try await fetchFailRuntime.startCall()
        try check(fetchFailRuntime.injectedMemoryState == .loading, "starts loading before async failure")
        await fetchFailGate.waitUntilStarted()
        await fetchFailGate.resolve(nil)
        try await eventually("failed async fetch sets injectedMemoryState to failed") {
            fetchFailRuntime.injectedMemoryState == .failed
        }
        try check(fetchFailRuntime.injectedMemories.isEmpty, "failed fetch keeps injectedMemories empty")
        await fetchFailRuntime.stop()

        let emptyGate = OptionalMemoryGate()
        let dEmpty = Devices()
        let emptyRuntime = dEmpty.runtime(
            useAsyncMemories: true,
            loadMemories: { await emptyGate.wait() },
            memoryGraceTimeout: .milliseconds(30)
        )
        emptyRuntime.enteredForeground()
        emptyRuntime.screenUnlocked()
        try await emptyRuntime.signIn()
        try await emptyRuntime.startCall()
        await emptyGate.waitUntilStarted()
        await emptyGate.resolve([])
        try await eventually("empty async fetch sets loaded(0)") {
            emptyRuntime.injectedMemoryState == .loaded(0)
        }
        try check(emptyRuntime.injectedMemories.isEmpty, "empty fetch records loaded(0)")
        await emptyRuntime.stop()
    }

    private actor DeterministicIdleClock {
        private struct Waiter {
            let id: UUID
            let duration: Duration
            let due: Duration
            let continuation: CheckedContinuation<Void, Error>
        }

        private var waiters: [Waiter] = []
        private(set) var requestedDurations: [Duration] = []
        private(set) var cancellations = 0
        private var elapsed = Duration.zero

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
                    waiters.append(Waiter(id: id, duration: duration, due: elapsed + duration, continuation: continuation))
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

        func advance(_ duration: Duration) {
            elapsed += duration
            let due = waiters.filter { $0.due <= elapsed }
            waiters.removeAll { $0.due <= elapsed }
            for waiter in due { waiter.continuation.resume() }
        }

        func fireOldest() -> Duration? {
            guard !waiters.isEmpty else { return nil }
            let waiter = waiters.removeFirst()
            waiter.continuation.resume()
            return waiter.duration
        }
    }

    private actor AsyncBarrier {
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var entered = false
        private var released = false

        func wait() async {
            entered = true
            enteredContinuation?.resume()
            enteredContinuation = nil
            if released { return }
            await withCheckedContinuation { releaseContinuation = $0 }
        }

        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { enteredContinuation = $0 }
        }

        func release() {
            released = true
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    private static func eventuallyAsync(_ name: String, _ done: @escaping @MainActor () async -> Bool, line: Int = #line) async throws {
        let limit = ContinuousClock.now + .seconds(2)
        while !(await done()) {
            guard ContinuousClock.now < limit else { throw Failure(scenario: name, line: line) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func questionWaitsForOwner() async throws {
        let layout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800)!
        func start(_ clock: DeterministicIdleClock, _ d: Devices) async throws -> CallRuntime {
            let runtime = d.runtime(idleSleep: { try await clock.sleep($0) })
            runtime.enteredForeground()
            runtime.screenUnlocked()
            try await runtime.signIn()
            try await runtime.startCall(computerVideoSize: (400, 800))
            guard let connection = runtime.connectionID else { throw Failure(scenario: "question call", line: #line) }
            runtime.computerFrameSent(connectionID: connection, layout: layout, capturedAt: .now, ntpMilliseconds: 0)
            try await eventuallyAsync("question call armed") { await clock.activeWaiterCount() == 1 }
            return runtime
        }
        func send(_ d: Devices, _ commands: [(id: String, fields: [String: Any])]) async throws {
            let updates = commands.map { ["op": "ready", "command_id": $0.id, "command": $0.fields] as [String: Any] }
            guard let peer = d.peers.last else { throw Failure(scenario: "question peer", line: #line) }
            await peer.receive(try JSONSerialization.data(withJSONObject: ["type": "computer.commands", "updates": updates]))
        }
        func statuses(_ d: Devices, _ id: String) -> [String] {
            d.replies.flatMap { data -> [String] in
                guard let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      outer["type"] as? String == "computer.command.results",
                      let results = outer["results"] as? [[String: Any]] else { return [] }
                return results.filter { $0["command_id"] as? String == id }.compactMap { $0["status"] as? String }
            }
        }
        func ask(_ runtime: CallRuntime, _ d: Devices, _ id: String) async throws -> CallRuntime.Question {
            try await send(d, [(id, ["type": "computer.confirm", "question": "계속할까요?"]),
                               (id + "-next", ["type": "computer.press", "key": "home"])])
            try await eventually("question open") { runtime.ownerConsent != nil }
            guard let question = runtime.ownerConsent else { throw Failure(scenario: "question open", line: #line) }
            return question
        }

        let clock = DeterministicIdleClock()
        let d = Devices()
        let runtime = try await start(clock, d)
        let patient = try await ask(runtime, d, "patient")
        try await eventuallyAsync("question pauses idle timer") { await clock.activeWaiterCount() == 0 }
        await clock.advance(.seconds(600))
        try await Task.sleep(for: .milliseconds(20))
        try check(runtime.ownerConsent?.id == patient.id && runtime.hasSession && statuses(d, "patient").isEmpty,
                  "question and call survive ten minutes without an answer")
        runtime.respond(to: patient.id, allow: true)
        try await eventually("approval delivered after ten minutes") {
            statuses(d, "patient") == ["succeeded"] && statuses(d, "patient-next") == ["succeeded"]
        }
        try check(d.actions == [.home], "approved action runs once")
        await d.peers.last?.receive(Data(#"{"type":"turn.completed"}"#.utf8))
        try await eventuallyAsync("idle timer restarts after answer") { await clock.activeWaiterCount() == 1 }
        await clock.advance(.seconds(119))
        try await Task.sleep(for: .milliseconds(20))
        try check(runtime.hasSession, "call survives 119 quiet seconds after answer")
        await clock.advance(.seconds(1))
        try await eventually("two quiet minutes after answer end call") {
            !runtime.hasSession && runtime.endedForInactivity
        }

        let closers: [(name: String, delivered: Bool, close: @MainActor (CallRuntime, Devices) async throws -> Void)] = [
            ("stop", true, { runtime, _ in await runtime.stopControl() }),
            ("command stop", true, { _, d in try await send(d, [("stop-now", ["type": "computer.stop"])]) }),
            ("end", true, { runtime, _ in await runtime.stop() }),
            ("lock", true, { runtime, _ in await runtime.screenLocked() }),
            ("cancel", true, { _, d in try await send(d, [("cancel-now", ["type": "computer.confirm.cancel"])]) }),
            ("disconnect", false, { _, d in await d.peers.last?.disconnect() })
        ]
        for closer in closers {
            let clock = DeterministicIdleClock()
            let d = Devices()
            let runtime = try await start(clock, d)
            let question = try await ask(runtime, d, "closed")
            try await closer.close(runtime, d)
            try await eventually(closer.name + " closes question") { runtime.ownerConsent == nil }
            if closer.delivered {
                try await eventually(closer.name + " delivers denial") { statuses(d, "closed") == ["failed"] }
            }
            runtime.respond(to: question.id, allow: true)
            try await Task.sleep(for: .milliseconds(20))
            try check(d.actions.isEmpty && !statuses(d, "closed").contains("succeeded"),
                      closer.name + " ignores late approval")
            if closer.name == "cancel" {
                let next = try await ask(runtime, d, "following")
                runtime.respond(to: question.id, allow: true)
                try check(runtime.ownerConsent?.id == next.id && statuses(d, "following").isEmpty,
                          "late approval never answers the next question")
                runtime.respond(to: next.id, allow: false)
                try await eventually("next question denied") { statuses(d, "following") == ["failed"] }
            }
            await runtime.stop()
        }
    }

    private static func idleAutoHangup() async throws {
        let voiceClock = DeterministicIdleClock()
        let dVoiceOnly = Devices()
        let voiceOnlyRuntime = dVoiceOnly.runtime(
            idleSleep: { try await voiceClock.sleep($0) }
        )
        voiceOnlyRuntime.enteredForeground()
        voiceOnlyRuntime.screenUnlocked()
        try await voiceOnlyRuntime.signIn()
        try await voiceOnlyRuntime.startCall()
        try check(voiceOnlyRuntime.hasSession && voiceOnlyRuntime.idleMonitor.activeConnectionID == nil &&
                  !voiceOnlyRuntime.idleMonitor.isTimerRunning,
                  "voice-only calls do not arm screen-share idle auto-hangup")
        try check(await voiceClock.activeWaiterCount() == 0, "no idle timer scheduled for voice-only call")
        await voiceOnlyRuntime.stop()

        let idleClock = DeterministicIdleClock()
        let micActive = Box(false)
        let dIdle = Devices()
        let idleRuntime = dIdle.runtime(
            idleSleep: { try await idleClock.sleep($0) },
            isMicrophoneActive: { micActive.value }
        )
        idleRuntime.enteredForeground()
        idleRuntime.screenUnlocked()
        try await idleRuntime.signIn()
        try await idleRuntime.startCall(computerVideoSize: (400, 800))
        try await eventuallyAsync("screen-share call arms 120s idle timer") {
            await idleClock.activeWaiterCount() == 1
        }
        try check((await idleClock.requestedDurations).last == .seconds(120), "arms exact 120s timeout")

        micActive.value = true
        _ = await idleClock.fireOldest()
        try await eventuallyAsync("active mic extends by 10s grace period") {
            let lastDuration = (await idleClock.requestedDurations).last
            return idleRuntime.idleMonitor.inGracePeriod && lastDuration == .seconds(10)
        }
        try check(idleRuntime.hasSession && !idleRuntime.endedForInactivity, "call stays alive during 10s grace period")

        micActive.value = false
        _ = await idleClock.fireOldest()
        try await eventually("auto-ends after grace period expires") {
            !idleRuntime.hasSession && idleRuntime.endedForInactivity
        }
        try check(idleRuntime.state == .ended(.ownerStop), "idle timeout ends screen-share call cleanly")

        let busyClock = DeterministicIdleClock()
        let dBusy = Devices()
        let busyRuntime = dBusy.runtime(
            recallQuery: { _ in
                MementoQueryResult(
                    notes: [MementoNote(id: "r1", type: .fact, topic: "위치", content: "서울")],
                    filteredSensitiveCount: 0,
                    elapsedMilliseconds: 2
                )
            },
            idleSleep: { try await busyClock.sleep($0) }
        )
        busyRuntime.enteredForeground()
        busyRuntime.screenUnlocked()
        try await busyRuntime.signIn()

        let cancelledCapture = Capture()
        await busyRuntime.startScreenShare(capture: cancelledCapture.start)
        cancelledCapture.callbacks?.ended(.captureFailed)
        try check(busyRuntime.screenShareError == .captureFailed, "stale screenShareError present before new call")

        try await busyRuntime.startCall(computerVideoSize: (400, 800))
        try check(busyRuntime.screenShareError == nil, "startCall clears stale screenShareError")
        guard let busyPeer = dBusy.peers.first,
              let busyConnectionID = busyRuntime.connectionID,
              let busyLayout = ScreenVideoLayout(screenWidth: 400, screenHeight: 800) else {
            throw Failure(scenario: "busy peer", line: #line)
        }
        busyRuntime.computerFrameSent(connectionID: busyConnectionID, layout: busyLayout, capturedAt: .now, ntpMilliseconds: 0)
        try await eventuallyAsync("busy call armed") { await busyClock.activeWaiterCount() == 1 }

        dBusy.failDataChannelSend = true
        try check(!(await busyRuntime.sendText("실패할 메시지")), "failed sendText returns false")
        try check(!busyRuntime.idleMonitor.awaitingResponse, "failed sendText rolls back awaitingResponse cleanly")
        dBusy.failDataChannelSend = false

        try check(await busyRuntime.sendText("계산기 열어 줘"), "sendText succeeds")
        try await eventuallyAsync("paused while awaiting AI response") {
            let waiters = await busyClock.activeWaiterCount()
            return busyRuntime.idleMonitor.awaitingResponse && waiters == 0
        }

        await busyPeer.receive(Data(#"{"type":"response.done","response":{"status":"cancelled"}}"#.utf8))
        let waitersAfterCancelled = await busyClock.activeWaiterCount()
        try check(busyRuntime.idleMonitor.awaitingResponse && waitersAfterCancelled == 0,
                  "cancelled response.done does not clear awaitingResponse")

        await busyPeer.receive(Data(#"{"type":"response.done","response":{"status":"completed"}}"#.utf8))
        try await eventuallyAsync("completed response.done arms fresh 120s timer") {
            let waiters = await busyClock.activeWaiterCount()
            return !busyRuntime.idleMonitor.awaitingResponse && waiters == 1
        }

        let cancelsBeforeBarge = await busyClock.cancellations
        await busyPeer.receive(Data(#"{"type":"input_audio_buffer.speech_started"}"#.utf8))
        try await eventuallyAsync("speech_started resets idle timer without locking awaitingResponse") {
            let cancels = await busyClock.cancellations
            let active = await busyClock.activeWaiterCount()
            return cancels > cancelsBeforeBarge && active == 1 && !busyRuntime.idleMonitor.awaitingResponse
        }

        let barrier = AsyncBarrier()
        dBusy.duringInput = { await barrier.wait() }
        await busyPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "slow-tap", "command": [
                    "type": "computer.click", "x": 200, "y": 400
                ]]
            ]
        ]))
        await barrier.waitUntilEntered()
        try await eventuallyAsync("paused during slow onComputer command execution") {
            let waiters = await busyClock.activeWaiterCount()
            return busyRuntime.idleMonitor.activeCommandCount > 0 && waiters == 0
        }
        await barrier.release()
        try await eventuallyAsync("stays paused awaiting AI follow-up after sending command results") {
            let waiters = await busyClock.activeWaiterCount()
            return busyRuntime.idleMonitor.activeCommandCount == 0 &&
                busyRuntime.idleMonitor.awaitingResponse &&
                waiters == 0
        }
        await busyPeer.receive(Data(#"{"type":"turn.completed"}"#.utf8))
        try await eventuallyAsync("turn.completed after command follow-up arms fresh timer") {
            let waiters = await busyClock.activeWaiterCount()
            return !busyRuntime.idleMonitor.awaitingResponse && waiters == 1
        }

        await busyPeer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "rec-idle", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:recall:위치]]"
                ]]
            ]
        ]))
        try await eventuallyAsync("recall results mark awaitingResponse until AI follow-up completes") {
            let waiters = await busyClock.activeWaiterCount()
            let sentRecall = dBusy.replies.contains { data in
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "input.text.append",
                      let text = obj["text"] as? String else { return false }
                return text.contains("서울")
            }
            return busyRuntime.idleMonitor.awaitingResponse && waiters == 0 && sentRecall
        }
        await busyPeer.receive(Data(#"{"type":"turn.completed"}"#.utf8))
        try await eventuallyAsync("turn.completed after recall arms fresh timer") {
            let waiters = await busyClock.activeWaiterCount()
            return !busyRuntime.idleMonitor.awaitingResponse && waiters == 1
        }
        _ = await busyClock.fireOldest()
        try await eventually("hangs up when final idle window expires") {
            !busyRuntime.hasSession && busyRuntime.endedForInactivity
        }
    }

    private static func notificationTextReply() async throws {
        func textInputs(in replies: [Data]) -> [String] {
            replies.compactMap { data in
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["type"] as? String == "input.text.append",
                      let text = obj["text"] as? String else { return nil }
                return text
            }
        }

        let suiteName = "CallRuntimeCheck.Lang.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }
        ud.set("en", forKey: "language")
        try check(!CallLocalization.isKorean(defaults: ud), "language preference en resolves English")
        ud.set("ko", forKey: "language")
        try check(CallLocalization.isKorean(defaults: ud), "language preference ko resolves Korean")

        let d = Devices()
        let runtime = d.runtime(defaults: ud)
        await runtime.enteredBackground()
        runtime.screenUnlocked()
        try await runtime.signIn()

        let offline = await runtime.handleNotificationTextReply(questionID: nil, rawText: "안녕")
        try check(offline == .unavailable && textInputs(in: d.replies).isEmpty &&
                  runtime.notificationReplyNotice != nil &&
                  runtime.lastBackgroundNotice == runtime.notificationReplyNotice,
                  "offline reply surfaces in-app and background failure notice")

        try await runtime.startCall(computerVideoSize: (400, 800))
        try check(runtime.notificationReplyNotice == nil, "startCall clears prior notificationReplyNotice")
        guard let peer = d.peers.first else { throw Failure(scenario: "reply peer", line: #line) }

        let empty = await runtime.handleNotificationTextReply(questionID: nil, rawText: "")
        let spaces = await runtime.handleNotificationTextReply(questionID: nil, rawText: "   \n\t  ")
        try check(empty == .ignoredEmpty && spaces == .ignoredEmpty &&
                  textInputs(in: d.replies).isEmpty && runtime.notificationReplyNotice == nil,
                  "empty and whitespace notification replies are ignored")

        let oversized = String(repeating: "가", count: 2_000)
        let tooLong = await runtime.handleNotificationTextReply(questionID: nil, rawText: oversized)
        try check(tooLong == .tooLong && textInputs(in: d.replies).isEmpty &&
                  runtime.notificationReplyNotice?.contains("4,000") == true &&
                  runtime.lastBackgroundNotice == runtime.notificationReplyNotice,
                  "oversized reply surfaces clear too-long notice instead of silently dropping")

        await runtime.showInk("강남역 스타벅스로 예약할까요?")
        try check(runtime.lastBackgroundInkNotification == "강남역 스타벅스로 예약할까요?",
                  "background AI ink posts general reply-capable notification")
        let direct = await runtime.handleNotificationTextReply(questionID: nil, rawText: "  강남역으로 바꿔 줘  ")
        try check(direct == .deliveredToCall(answeredConsent: false) &&
                  runtime.notificationReplyNotice == nil &&
                  textInputs(in: d.replies) == ["강남역으로 바꿔 줘"],
                  "reply to general background notification delivers trimmed text directly to live call")

        runtime.enteredForeground()
        try check(runtime.lastBackgroundInkNotification == nil, "foreground clears background AI message notification")
        await runtime.showInk("포그라운드 메시지")
        try check(runtime.lastBackgroundInkNotification == nil, "foreground ink does not post background notification")

        await runtime.enteredBackground()
        await peer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "ask-pay", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:ask:10,000원 결제할까요?]]"
                ]],
                ["op": "ready", "command_id": "after-pay", "command": [
                    "type": "computer.press", "key": "home"
                ]]
            ]
        ]))
        try await eventually("pending consent question") { runtime.ownerConsent != nil }
        guard let question = runtime.ownerConsent else { throw Failure(scenario: "consent question", line: #line) }

        let whitespaceDuringConsent = await runtime.handleNotificationTextReply(questionID: question.id, rawText: "   ")
        try check(whitespaceDuringConsent == .ignoredEmpty && runtime.ownerConsent?.id == question.id,
                  "whitespace reply does not dismiss pending consent")

        let generalReplyDuringConsent = await runtime.handleNotificationTextReply(questionID: nil, rawText: "일반 답장")
        try check(generalReplyDuringConsent == .deliveredToCall(answeredConsent: false) &&
                  runtime.ownerConsent?.id == question.id &&
                  textInputs(in: d.replies).last == "일반 답장",
                  "general message notification reply never touches active consent state")

        let staleReply = await runtime.handleNotificationTextReply(questionID: UUID(), rawText: "다른 질문 답장")
        try check(staleReply == .ignoredStale &&
                  runtime.ownerConsent?.id == question.id &&
                  textInputs(in: d.replies).last == "일반 답장",
                  "stale questionID is ignored without sending text or dismissing unrelated active consent")

        let consentReply = await runtime.handleNotificationTextReply(
            questionID: question.id,
            rawText: "아니, 5천원짜리로 바꿔 줘"
        )
        try check(consentReply == .deliveredToCall(answeredConsent: true) &&
                  runtime.ownerConsent == nil &&
                  textInputs(in: d.replies).last == "아니, 5천원짜리로 바꿔 줘",
                  "reply to active consent safely resolves consent and delivers text to call")
        try await eventually("ask command resolved without executing queued unapproved action") {
            d.replies.contains { data in
                guard let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      outer["type"] as? String == "computer.command.results",
                      let results = outer["results"] as? [[String: Any]] else { return false }
                return results.contains { $0["command_id"] as? String == "ask-pay" && $0["status"] as? String == "failed" }
            }
        }
        try check(d.actions.isEmpty, "queued sensitive action did not execute after text reply")

        await peer.receive(try JSONSerialization.data(withJSONObject: [
            "type": "computer.commands",
            "updates": [
                ["op": "ready", "command_id": "ask-fail-send", "command": [
                    "type": "computer.text", "text": "[[mobiledesk:ask:전송 실패 시험?]]"
                ]]
            ]
        ]))
        try await eventually("second consent question") { runtime.ownerConsent != nil }
        guard let secondQuestion = runtime.ownerConsent else { throw Failure(scenario: "second consent", line: #line) }
        d.failDataChannelSend = true
        let consentOnly = await runtime.handleNotificationTextReply(questionID: secondQuestion.id, rawText: "취소해 줘")
        d.failDataChannelSend = false
        try check(consentOnly == .answeredConsentOnly &&
                  runtime.ownerConsent == nil &&
                  runtime.notificationReplyNotice != nil &&
                  runtime.lastBackgroundNotice == runtime.notificationReplyNotice,
                  "answeredConsentOnly surfaces clear failure notice in app and background")
        await runtime.stop()
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    private static func synthetic() async throws {
        for mode in [CallTestVideoMode.buttons, .payButton] {
            let d = Devices()
            let runtime = d.runtime()
            runtime.enteredForeground()
            runtime.screenUnlocked()
            try await runtime.signIn()
            runtime.diagnostics.videoMode = mode
            try await runtime.startCall(computerVideoSize: (1280, 960))
            let peer = d.peers[0]
            if mode == .payButton {
                await peer.receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"q","command":{"type":"computer.text","text":"[[mobiledesk:ask:결제할까요?]]"}}]}"#.utf8))
                try await eventually("pay") { runtime.ownerConsent != nil }
                try check(runtime.askCount == 1 && runtime.diagnostics.lastClickCoord == "none", "ask before pay")
                if let question = runtime.ownerConsent { runtime.respond(to: question.id, allow: true) }
            }
            await peer.receive(Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"tap","command":{"type":"computer.click","x":640,"y":480}}]}"#.utf8))
            try await eventually("tap") { runtime.diagnostics.lastClickCoord != "none" }
            try check(runtime.diagnostics.lastClickCoord == (mode == .buttons ? "(640,480) btn=2" : "(640,480) pay")
                && runtime.askCount == (mode == .buttons ? 0 : 1) && d.actions.isEmpty && d.armed.isEmpty, "dry run")
            await runtime.stop()
        }
    }
    #endif

    private static func failures() async throws {
        let d = Devices()
        let runtime = d.runtime()
        d.invalidState = true
        do {
            try await runtime.signIn()
            throw Failure(scenario: "invalid PKCE", line: #line)
        } catch SkydiveOAuthError.stateMismatch {}
        try check(!runtime.isSignedIn && d.exchanges == 0, "reject mismatched callback before exchange")
        d.invalidState = false
        try await runtime.signIn()
        d.micAllowed = false
        do {
            try await runtime.startCall()
            throw Failure(scenario: "microphone", line: #line)
        } catch CallRuntime.Failure.microphoneDenied {}
        try check(d.posts.isEmpty && d.policies.isEmpty, "denied microphone prevents transport setup")
        d.context.profile.systemPrompt = String(repeating: "한", count: 5000)
        try await runtime.refreshSummary()
        try check((runtime.summary?.remainingBudgetBytes ?? -1) == 0 && runtime.canStart,
                  "large prompt remains allowed and dialable")
        d.micAllowed = true
        try await runtime.startCall()
        try check(d.posts.count == 1, "large prompt dials without 12 KiB cap")
        runtime.updateGoal("  디스코드\n채널 찾는 중  ")
        try check(runtime.goalText == "디스코드 채널 찾는 중" && runtime.liveActivityText == "디스코드 채널 찾는 중",
                  "runtime.updateGoal normalizes and stores goal")
        guard let firstPeer = d.peers.last else { throw Failure(scenario: "peer", line: #line) }
        await firstPeer.disconnect()
        guard case .reconnecting = runtime.state else { throw Failure(scenario: "reconnect", line: #line) }
        try check(runtime.goalText == "디스코드 채널 찾는 중" && runtime.liveActivityText == "디스코드 채널 찾는 중",
                  "reconnect preserves goalText and liveActivityText")
        try await runtime.startCall(resume: true)
        try check(runtime.goalText == "디스코드 채널 찾는 중" && runtime.liveActivityText == "디스코드 채널 찾는 중",
                  "resumed call keeps preserved goalText")
        let transient = InstalledAppFeedback()
        transient.message = "그 이름의 앱이 없습니다"
        await InstalledAppFeedback.$current.withValue(transient) {
            await runtime.showInk("그 이름의 앱이 없습니다")
        }
        try check(runtime.liveActivityText == "디스코드 채널 찾는 중",
                  "transient app feedback does not overwrite liveActivityText")
        await runtime.showInk("채널을 열었어요")
        try check(runtime.liveActivityText == "채널을 열었어요",
                  "normal ink reply updates liveActivityText")
        await runtime.cancelCurrentControl()
        try check(runtime.goalText == nil && runtime.liveActivityText == nil,
                  "computer.stop clears goalText and liveActivityText")
        runtime.updateGoal("화면 찾는 중")
        try check(runtime.goalText == "화면 찾는 중" && runtime.liveActivityText == "화면 찾는 중",
                  "goal updates again after cancelCurrentControl")
        await runtime.stop()
        try check(runtime.goalText == nil && runtime.liveActivityText == nil,
                  "runtime.stop clears goalText and liveActivityText")

        let memDevices = Devices()
        let memRuntime = memDevices.runtime(
            saveMemory: { _, _ in },
            memoryNoticeDuration: .milliseconds(40)
        )
        try await memRuntime.signIn()
        try await memRuntime.startCall()
        memRuntime.updateGoal("메시지 찾는 중")
        await memRuntime.showInk("메시지를 읽었어요")
        _ = memRuntime.rememberMemoryAuto(topic: "일정", content: "오전 9시 회의", callID: memRuntime.connectionID)
        try await eventually("memoryNotice shown") { memRuntime.memoryNotice == "기억했습니다 · 일정" }
        try await eventually("memoryNotice cleared") { memRuntime.memoryNotice == nil }
        try check(memRuntime.liveActivityText == "메시지를 읽었어요",
                  "memory notice keeps newer ink reply instead of reverting to older goal")
        await memRuntime.stop()
        let fresh = CallRuntime.incrementalSpeechText(previous: nil, next: "서울은 2도입니다.", isSpeaking: false)
        try check(fresh.text == "서울은 2도입니다." && fresh.replace, "fresh ink replaces speech")
        let cont = CallRuntime.incrementalSpeechText(previous: "서울은 2도입니다.", next: "서울은 2도입니다. 맑습니다.", isSpeaking: true)
        try check(cont.text == "맑습니다." && !cont.replace, "extended ink appends suffix while speaking")
        let dup = CallRuntime.incrementalSpeechText(previous: "서울은 2도입니다.", next: "서울은 2도입니다.", isSpeaking: true)
        try check(dup.text.isEmpty && !dup.replace, "duplicate ink while speaking is ignored")
        let afterStop = CallRuntime.incrementalSpeechText(previous: "네.", next: "네. 열었습니다.", isSpeaking: false)
        try check(afterStop.text == "네. 열었습니다." && afterStop.replace, "new turn after stop reads full text")
        let changed = CallRuntime.incrementalSpeechText(previous: "서울은 2도입니다.", next: "계산기를 열었습니다.", isSpeaking: true)
        try check(changed.text == "계산기를 열었습니다." && changed.replace, "unrelated ink replaces speech")
    }

    private final class DDIDriverState: @unchecked Sendable {
        private let lock = NSLock()
        var cachedPath: String?
        var freshPath: String?
        var failFirstDetail: String?
        var connectInputs = [Data]()
        var fetchCalls = [Bool]()
        var invalidations = 0
        var recordedFailures = [String?]()
        var recordedSuccesses = 0

        func run<T>(_ body: (DDIDriverState) -> T) -> T {
            lock.withLock { body(self) }
        }
    }

    private static func liveControlDriverDDI() async throws {
        func runScenario(
            name: String,
            cached: String?,
            fresh: String?,
            failFirstDetail: String?
        ) async throws -> DDIDriverState {
            let state = DDIDriverState()
            state.run {
                $0.cachedPath = cached
                $0.freshPath = fresh
                $0.failFirstDetail = failFirstDetail
            }
            let deviceEngine = DeviceEngine()
            let grant = UUID()
            let authGen = UUID()
            let deadline = ContinuousClock.now + .seconds(30)
            let channel = deviceEngine.ipc { _ in
                TunnelPorts(client: 49162, service: 49152)
            }
            try await channel.open(grantID: grant, expiresAt: deadline, purpose: .deviceControl)
            let provider = LiveControlDriver.DDIProvider(
                cachedPath: { state.run { $0.cachedPath } },
                fetchFresh: { force in
                    state.run {
                        $0.fetchCalls.append(force)
                        return $0.freshPath
                    }
                },
                invalidateForRetry: { state.run { $0.invalidations += 1 } },
                recordFailure: { detail in state.run { $0.recordedFailures.append(detail) } },
                recordSuccess: { state.run { $0.recordedSuccesses += 1 } }
            )
            let driver = LiveControlDriver(ddi: provider)
            driver.bind(channel: channel, grantID: grant) { ipc, grantID, expiry in
                let id = UUID()
                try await ipc.reflect(.beginDiscovery(discoveryID: id, deadline: expiry), grantID: grantID)
                try await ipc.reflect(.endDiscovery(discoveryID: id), grantID: grantID)
                let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion) { request, fd, trust, callback in
                    switch request.kind {
                    case .connect:
                        guard fd == 50000, trust == Data([1]) else { return .failure(.invalidRequest) }
                        let failDetail: String? = state.run {
                            $0.connectInputs.append(request.input)
                            let d = $0.failFirstDetail
                            $0.failFirstDetail = nil
                            return d
                        }
                        callback(.followUp(operationID: request.operationID, generation: authGen, port: 51000))
                        return .success(.init(supply: { id, port, fd in
                            guard id == authGen, port == 51000, fd == 51000 else { return .invalidRequest }
                            if let failDetail {
                                let st: ControlEngineBridge.Status = failDetail == "ddi_not_mounted" ? .unsupported : .protocolError
                                callback(.completed(.init(
                                    operationID: request.operationID, stepID: request.stepID,
                                    status: st, delivery: .notSent, acceptedCount: 0,
                                    stage: 6, errorDetail: failDetail
                                )))
                            } else {
                                callback(.completed(.init(
                                    operationID: request.operationID, stepID: request.stepID,
                                    status: .ok, delivery: .notSent, acceptedCount: 0
                                )))
                            }
                            return .ok
                        }, cancel: {}, release: {}))
                    case .runStep:
                        callback(.completed(.init(
                            operationID: request.operationID, stepID: request.stepID,
                            status: .ok, delivery: .accepted, acceptedCount: 1
                        )))
                        return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                    case .close, .observe:
                        callback(.completed(.init(
                            operationID: request.operationID, stepID: request.stepID,
                            status: .ok, delivery: .notSent, acceptedCount: 0
                        )))
                        return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                    }
                }
                let trust = ControlConnectionTrust(record: .init(bytes: Data([1]), m2Verified: true), store: .init())
                let session = ControlPairingSession(grant: grantID, deadline: expiry)
                let wire = session.transport(
                    panel: .init(width: 1488, height: 2266, rotation: 270),
                    channel: ipc, trust: trust, engine: engine, bind: deviceEngine.bind
                )
                return .init(transport: wire, primaryPort: 50000, trust: trust)
            }
            let delivery = await driver.execute(.tap(x: 0.5, y: 0.5), stepID: UUID(), screenRevision: 1, deadline: deadline)
            try check(delivery.outcome == .accepted, "\(name) tap accepted")
            await driver.close()
            await channel.disarm(grantID: grant)
            return state
        }

        let mountedFast = try await runScenario(
            name: "already-mounted no-cache", cached: nil, fresh: "/tmp/unused", failFirstDetail: nil
        )
        try check(mountedFast.run {
            $0.connectInputs.count == 1 && $0.fetchCalls.isEmpty && $0.invalidations == 0 && $0.recordedSuccesses == 1
        }, "already-mounted device never downloads DDI")

        func decodedDDIPath(_ data: Data) -> String? {
            (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["ddi_path"]
        }

        let unmountedRecover = try await runScenario(
            name: "unmounted ddi_not_mounted", cached: nil, fresh: "/tmp/fresh-ddi", failFirstDetail: "ddi_not_mounted"
        )
        try check(unmountedRecover.run {
            $0.connectInputs.count == 2 && $0.fetchCalls == [false] && $0.invalidations == 0 &&
            $0.recordedSuccesses == 1 && decodedDDIPath($0.connectInputs[1]) == "/tmp/fresh-ddi"
        }, "ddi_not_mounted triggers download and single reconnect")

        let badCacheRecover = try await runScenario(
            name: "corrupt cached bundle", cached: "/tmp/bad-ddi", fresh: "/tmp/good-ddi", failFirstDetail: "ddi_digest_mismatch"
        )
        try check(badCacheRecover.run {
            $0.connectInputs.count == 2 && $0.fetchCalls == [true] && $0.invalidations == 1 &&
            $0.recordedSuccesses == 1 && decodedDDIPath($0.connectInputs[1]) == "/tmp/good-ddi"
        }, "ddi_digest_mismatch invalidates bad cache and re-fetches")

        final class AttachFallbackState: @unchecked Sendable {
            private let lock = NSLock()
            var attachCalls = 0
            var directSteps = 0
            func run<T>(_ body: (AttachFallbackState) -> T) -> T { lock.withLock { body(self) } }
        }
        for (label, stage, detail) in [
            ("attach_inner_unavailable", UInt32(5), "attach_inner_unavailable"),
            ("rsd_hs_reset", UInt32(6), "rsd_hs:io:ConnectionReset"),
            ("disp_cli_reset", UInt32(6), "disp_cli:io:ConnectionReset")
        ] {
            let attachState = AttachFallbackState()
            let fallbackEngine = DeviceEngine()
            let fallbackGrant = UUID()
            let fallbackAuth = UUID()
            let fallbackDeadline = ContinuousClock.now + .seconds(30)
            let fallbackChannel = fallbackEngine.ipc { _ in TunnelPorts(client: 49162, service: 49152) }
            try await fallbackChannel.open(grantID: fallbackGrant, expiresAt: fallbackDeadline, purpose: .deviceControl)
            let fallbackDriver = LiveControlDriver(ddi: .init(
                cachedPath: { nil }, fetchFresh: { _ in nil }, invalidateForRetry: {},
                recordFailure: { _ in }, recordSuccess: {}
            )) { _, grantID, expiry in
                let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion) { request, _, _, callback in
                    attachState.run { $0.attachCalls += 1 }
                    callback(.completed(.init(
                        operationID: request.operationID, stepID: request.stepID,
                        status: .transportError, delivery: .notSent, acceptedCount: 0,
                        stage: stage, errorDetail: detail
                    )))
                    return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                }
                let wire = ControlEngineWireTransport(
                    connectionGeneration: UUID(), grantID: grantID, expiresAt: expiry,
                    panel: .init(width: 1488, height: 2266, rotation: 270),
                    engine: engine, bind: fallbackEngine.bind
                ) { _, _ in throw ControlRouteError.invalidGrant }
                return .init(
                    transport: wire,
                    credential: .init(port: 49202, token: String(repeating: "a1", count: 32))
                )
            }
            fallbackDriver.bind(channel: fallbackChannel, grantID: fallbackGrant) { ipc, grantID, expiry in
                let id = UUID()
                try await ipc.reflect(.beginDiscovery(discoveryID: id, deadline: expiry), grantID: grantID)
                try await ipc.reflect(.endDiscovery(discoveryID: id), grantID: grantID)
                let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion) { request, fd, trust, callback in
                    switch request.kind {
                    case .connect:
                        guard fd == 50000, trust == Data([1]) else { return .failure(.invalidRequest) }
                        callback(.followUp(operationID: request.operationID, generation: fallbackAuth, port: 51000))
                        return .success(.init(supply: { id, port, fd in
                            guard id == fallbackAuth, port == 51000, fd == 51000 else { return .invalidRequest }
                            callback(.completed(.init(
                                operationID: request.operationID, stepID: request.stepID,
                                status: .ok, delivery: .notSent, acceptedCount: 0
                            )))
                            return .ok
                        }, cancel: {}, release: {}))
                    case .runStep:
                        attachState.run { $0.directSteps += 1 }
                        callback(.completed(.init(
                            operationID: request.operationID, stepID: request.stepID,
                            status: .ok, delivery: .accepted, acceptedCount: 1
                        )))
                        return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                    case .close, .observe:
                        callback(.completed(.init(
                            operationID: request.operationID, stepID: request.stepID,
                            status: .ok, delivery: .notSent, acceptedCount: 0
                        )))
                        return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                    }
                }
                let trust = ControlConnectionTrust(record: .init(bytes: Data([1]), m2Verified: true), store: .init())
                let session = ControlPairingSession(grant: grantID, deadline: expiry)
                let wire = session.transport(
                    panel: .init(width: 1488, height: 2266, rotation: 270),
                    channel: ipc, trust: trust, engine: engine, bind: fallbackEngine.bind
                )
                return .init(transport: wire, primaryPort: 50000, trust: trust)
            }
            let fallbackDelivery = await fallbackDriver.execute(
                .tap(x: 0.5, y: 0.5), stepID: UUID(), screenRevision: 1, deadline: fallbackDeadline
            )
            try check(fallbackDelivery.outcome == .accepted, "\(label) attach fallback delivers tap")
            try check(attachState.run { $0.attachCalls == 1 && $0.directSteps == 1 },
                      "\(label) attach fallback executes step once on default path")
            await fallbackDriver.close()
            await fallbackChannel.disarm(grantID: fallbackGrant)
        }

        for (label, status, detail, expectedReason) in [
            ("attach_busy_mac", ControlEngineBridge.Status.blocked, "attach_busy:mac", ControlBlockReason.notArmed),
            ("attach_control_paused", ControlEngineBridge.Status.transportError, "attach_control_paused", ControlBlockReason.driverFailed)
        ] {
            let denyState = AttachFallbackState()
            let denyEngine = DeviceEngine()
            let denyGrant = UUID()
            let denyDeadline = ContinuousClock.now + .seconds(30)
            let denyChannel = denyEngine.ipc { _ in TunnelPorts(client: 49162, service: 49152) }
            try await denyChannel.open(grantID: denyGrant, expiresAt: denyDeadline, purpose: .deviceControl)
            let denyDriver = LiveControlDriver(ddi: .init(
                cachedPath: { nil }, fetchFresh: { _ in nil }, invalidateForRetry: {},
                recordFailure: { _ in }, recordSuccess: {}
            )) { _, grantID, expiry in
                let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion) { request, _, _, callback in
                    denyState.run { $0.attachCalls += 1 }
                    callback(.completed(.init(
                        operationID: request.operationID, stepID: request.stepID,
                        status: status, delivery: .notSent, acceptedCount: 0,
                        stage: 5, errorDetail: detail
                    )))
                    return .success(.init(supply: { _, _, _ in .ok }, cancel: {}, release: {}))
                }
                let wire = ControlEngineWireTransport(
                    connectionGeneration: UUID(), grantID: grantID, expiresAt: expiry,
                    panel: .init(width: 1488, height: 2266, rotation: 270),
                    engine: engine, bind: denyEngine.bind
                ) { _, _ in throw ControlRouteError.invalidGrant }
                return .init(
                    transport: wire,
                    credential: .init(port: 49202, token: String(repeating: "a1", count: 32))
                )
            }
            denyDriver.bind(channel: denyChannel, grantID: denyGrant) { _, _, _ in
                denyState.run { $0.directSteps += 1 }
                throw Failure(scenario: "\(label) must not fall back", line: #line)
            }
            let denied = await denyDriver.execute(
                .tap(x: 0.5, y: 0.5), stepID: UUID(), screenRevision: 1, deadline: denyDeadline
            )
            try check(denied.outcome == .notSent && denied.reason == expectedReason,
                      "\(label) blocks without fallback")
            try check(denyState.run { $0.attachCalls == 1 && $0.directSteps == 0 },
                      "\(label) never calls discover")
            await denyDriver.close()
            await denyChannel.disarm(grantID: denyGrant)
        }
    }
}
#endif
