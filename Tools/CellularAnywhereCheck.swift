#if CELLULAR_ANYWHERE_CHECK
import Foundation
#if canImport(os)
import os
#else
import Synchronization
#endif

private struct CheckFailure: Error {
    let message: String
    let line: Int
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) throws {
    guard condition() else { throw CheckFailure(message: message, line: line) }
}

@MainActor
private func eventually(_ message: String, timeout: Duration = .seconds(3), line: Int = #line,
                        _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { throw CheckFailure(message: message, line: line) }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private final class MemoryKeychain: SkydiveKeychainBox {
    #if canImport(os)
    private let box = OSAllocatedUnfairLock<(Data?, Error?)>(initialState: (nil, nil))
    #else
    private let box = Mutex<(Data?, Error?)>((nil, nil))
    #endif
    func setReadError(_ error: Error?) { box.withLock { $0.1 = error } }
    func read(account: String) throws -> Data? {
        try box.withLock { state in
            if let error = state.1 { throw error }
            return state.0
        }
    }
    func save(_ data: Data, account: String) { box.withLock { $0.0 = data } }
    func delete(account: String) { box.withLock { $0.0 = nil } }
}

@MainActor
private final class AppStateBox {
    var value: CallApplicationState = .active
}

@MainActor
private final class MockCapture: ScreenShareSession {
    var callbacks: ScreenShareCapture.Callbacks?
    var layout: ScreenVideoLayout?
    var startCount = 0
    var stopCount = 0

    func start(_ callbacks: ScreenShareCapture.Callbacks) async throws -> any ScreenShareSession {
        startCount += 1
        self.callbacks = callbacks
        return self
    }

    func emitChosen() {
        callbacks?.chosen()
    }

    func emitReady() {
        let next = ScreenVideoLayout(screenWidth: 1170, screenHeight: 2532)!
        layout = next
        callbacks?.ready(next)
    }

    func emitCancel() {
        callbacks?.ended(.cancelled)
    }

    func emitFailure(_ error: ScreenShareError) {
        callbacks?.ended(error)
    }

    func discardFrames() { layout = nil }
    func stop() {
        stopCount += 1
        layout = nil
    }
}

@MainActor
private final class MockTransport: CallTransport, TunnelControlMessenger, ControlActionDriver {
    var connectCount = 0
    var disconnectCount = 0
    var armed: [UUID] = []
    var disarmed: [UUID] = []
    var executed: [ControlStep] = []

    func connect(request: CallStartRequest, connectionID: Int) async throws {
        connectCount += 1
    }

    func disconnect(connectionID: Int) async {
        disconnectCount += 1
    }

    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
        armed.append(grantID)
    }

    func disarm(grantID: UUID) async {
        disarmed.append(grantID)
    }

    func execute(_ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant) async -> ControlStepDelivery {
        executed.append(step)
        return .init(stepID: stepID, outcome: .accepted, reason: nil)
    }
}

private final class MockControlEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var openEvents = 0
    private var disarmEvents = 0
    private var runEvents = 0
    private var stepTypes: [String] = []
    private var stepAppNames: [String] = []
    private var discoverExpiry: ContinuousClock.Instant?
    private let generation = UUID()
    @MainActor var failConnect = false
    @MainActor var vpnConnected = false
    @MainActor var discoverDelay: (@MainActor () async -> Void)?

    var opens: Int { lock.withLock { openEvents } }
    var disarms: Int { lock.withLock { disarmEvents } }
    var runs: Int { lock.withLock { runEvents } }
    var recordedStepTypes: [String] { lock.withLock { stepTypes } }
    var recordedAppNames: [String] { lock.withLock { stepAppNames } }
    var lastDiscoverExpiry: ContinuousClock.Instant? { lock.withLock { discoverExpiry } }

    func bind(_ endpoint: ControlRouteEndpoint) throws -> ControlEngineSocket {
        .init(fd: Int32(endpoint.port), localAddress: { (NetworkPlan.local, endpoint.port + 10) },
              establish: { _ in }, closeSocket: {})
    }

    @MainActor
    func tunnel() -> ConnectedTunnel {
        let tunnel = ConnectedTunnel(bind: bind, discover: discover) { [self] ports in
            TunnelIPC(ports: ports) { [self] data in
                let reply = try exchange(JSONDecoder().decode(TunnelCommand.self, from: data))
                return try JSONEncoder().encode(reply)
            }
        }
        tunnel.vpnConnectedOverride = { [self] in self.vpnConnected }
        return tunnel
    }

    private func exchange(_ command: TunnelCommand) throws -> TunnelReply {
        switch command {
        case .status:
            return .status(.init(state: "Running", tailscaleIPs: ["100.64.0.1"], peers: 1, ready: true, armed: false,
                                 subnetConflict: false, txPackets: 0, rxPackets: 0, reflectedPackets: 0,
                                 footprint: 0, peakFootprint: 0))
        case .capabilities:
            return .capabilities(.init(version: 2, generation: generation, purposes: [.deviceControl],
                                       supportsDiscovery: true, supportsFollowUp: true))
        case .reflection(let request):
            let outcome: TunnelReflectionOutcome
            switch request.action {
            case .open(.deviceControl, let ports):
                lock.withLock { openEvents += 1 }
                outcome = .applied(purpose: .deviceControl, ports: ports)
            case .beginDiscovery, .endDiscovery:
                outcome = .applied(purpose: .deviceControl, ports: nil)
            case .selectPrimary(let ports), .selectFollowUp(_, _, let ports):
                outcome = .applied(purpose: .deviceControl, ports: ports)
            case .release:
                lock.withLock { disarmEvents += 1 }
                outcome = .released
            default:
                throw CheckFailure(message: "unexpected reflection action", line: #line)
            }
            return .reflection(.init(version: 2, generation: generation, grantID: request.grantID,
                                     requestID: request.requestID, sequence: request.sequence, outcome: outcome))
        default:
            throw CheckFailure(message: "unexpected tunnel command", line: #line)
        }
    }

    @MainActor
    private func discover(_ channel: TunnelIPC, _ grant: UUID, _ expiry: ContinuousClock.Instant) async throws -> LiveControlDriver.Connection {
        lock.withLock { discoverExpiry = expiry }
        if let discoverDelay { await discoverDelay() }
        try Task.checkCancellation()
        if failConnect { throw ControlTrustError.missing }
        let id = UUID()
        try await channel.reflect(.beginDiscovery(discoveryID: id, deadline: expiry), grantID: grant)
        try await channel.reflect(.endDiscovery(discoveryID: id), grantID: grant)
        let engine = ControlEngineBridge(version: ControlEngineBridge.abiVersion, start: start)
        let trust = ControlConnectionTrust(record: .init(bytes: Data([1]), m2Verified: true), store: .init())
        let session = ControlPairingSession(grant: grant, deadline: expiry)
        let wire = session.transport(panel: .init(width: 1170, height: 2532, rotation: 0),
                                     channel: channel, trust: trust, engine: engine, bind: bind)
        return .init(transport: wire, primaryPort: 50000, trust: trust)
    }

    private func start(
        _ request: ControlEngineBridge.Request, _ fd: Int32, _ trust: Data, _ callback: @escaping ControlEngineBridge.Callback
    ) -> Result<ControlEngineBridge.Handle, ControlEngineBridge.Status> {
        switch request.kind {
        case .connect:
            callback(.followUp(operationID: request.operationID, generation: generation, port: 51000))
        case .observe:
            let apps = Data(#"[]"#.utf8)
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: .notSent, acceptedCount: 0, payload: apps)))
        case .runStep:
            var stepType = "unknown"
            var appName = ""
            if let obj = try? JSONSerialization.jsonObject(with: request.input) as? [String: Any],
               let step = obj["step"] as? [String: Any] {
                stepType = step["type"] as? String ?? "unknown"
                appName = step["app_name"] as? String ?? ""
            }
            lock.withLock {
                runEvents += 1
                stepTypes.append(stepType)
                if !appName.isEmpty { stepAppNames.append(appName) }
            }
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: .accepted, acceptedCount: 1)))
        case .close:
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: .notSent, acceptedCount: 0)))
        }
        return .success(.init(supply: { [generation] id, port, _ in
            guard generation == id, port == 51000 else { return .invalidRequest }
            callback(.completed(.init(operationID: request.operationID, stepID: request.stepID, status: .ok,
                                      delivery: .notSent, acceptedCount: 0)))
            return .ok
        }, cancel: {}, release: {}))
    }
}

@MainActor
private func makeRuntime(
    monitor: MockNetworkMonitor,
    transport: MockTransport = MockTransport(),
    engine: MockControlEngine? = nil,
    proxyInnerConnected: (@MainActor () async -> Bool)? = nil,
    prewarm: (@MainActor () async throws -> Void)? = nil,
    closePrewarm: (@MainActor () async -> Void)? = nil,
    onNotification: (@MainActor (CellularControlNotification) -> Void)? = nil,
    signedIn: Bool = true,
    audioRouteMode: CallAudioRouteMode? = nil,
    micAllowed: Bool = true,
    deviceEnrolled: Bool = true,
    screenShareSupported: Bool? = nil,
    screenShareCapture: ScreenShareCapture.Start? = nil,
    registerIntents: Bool = false,
    ownBundleID: String? = "org.example.MobileDesk",
    applicationState: (@MainActor () -> CallApplicationState)? = nil,
    panelDismissTimings: ScreenSharePanelDismissTimings = .standard
) async throws -> (CallRuntime, MockTransport, MemoryKeychain) {
    let keychain = MemoryKeychain()
    let auth = SkydiveAuthStore(keychain: keychain) { _ in
        SkydiveAuthSession(accessToken: "token", accountID: "acct", expiresAt: nil)
    }
    if signedIn {
        try await auth.signIn(session: .init(accessToken: "token", accountID: "acct", expiresAt: nil))
    }
    let suite = "CellularAnywhereCheck.\(UUID().uuidString)"
    let ud = UserDefaults(suiteName: suite)!
    if let audioRouteMode {
        ud.set(audioRouteMode.rawValue, forKey: "callAudioRouteMode")
    }
    let supportOverride: (@Sendable () -> Bool)? = screenShareSupported.map { flag in
        { @Sendable in flag }
    }
    let runtime = CallRuntime(
        authStore: auth,
        transport: transport,
        keychain: keychain,
        microphone: { micAllowed },
        isDeviceEnrolled: { deviceEnrolled },
        isScreenShareSupported: supportOverride,
        screenShareCapture: screenShareCapture,
        defaults: ud,
        isLiveCallSupported: true,
        tunnel: engine?.tunnel() ?? transport,
        controlDriver: engine == nil ? transport : nil,
        loadContext: { (CallProfile(), []) },
        networkMonitor: monitor,
        proxyInnerConnected: proxyInnerConnected,
        prewarmControlLink: prewarm,
        closePrewarmedLink: closePrewarm,
        onCellularNotification: onNotification,
        registerIntents: registerIntents,
        ownBundleID: ownBundleID,
        applicationState: applicationState,
        screenSharePanelDismissTimings: panelDismissTimings
    )
    if signedIn {
        try await runtime.restoreAccount()
    }
    return (runtime, transport, keychain)
}

@main
struct CellularAnywhereCheck {
    static func main() async {
        do {
            try await testNetworkClassification()
            try await testStateMachineTransitions()
            try await testCellularEndToEndWithPrewarmAdoption()
            try await testForegroundDeferralAndWifiAutoContinue()
            try await testVoiceUpgradeThroughAirplaneModeReconnect()
            try await testNonBlockingBypass()
            try await testPickerCancelLeavesVpnAndStateUntouched()
            try await testShortcutsAndAnywhereIntents()
            try await testDialogHonestyAndSetupErrors()
            try await testFailureNotificationAndTimeoutCleanup()
            try await testCellularSkipsAirplanePromptWhenExtensionInnerConnected()
            try await testSharingPanelDismissLifecycle()
            try await testSharingPanelDismissGuardsAndInFlightPrewarm()
            print("CellularAnywhereCheck passed")
        } catch let error as CheckFailure {
            fputs("CellularAnywhereCheck failed at line \(error.line): \(error.message)\n", stderr)
            exit(1)
        } catch {
            fputs("CellularAnywhereCheck failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func testNetworkClassification() async throws {
        let wifi = NetworkPathKind.classify(isSatisfied: true, usesWiFi: true, usesCellular: false)
        try expect(wifi == .wifi && wifi.isWiFiConnected && wifi.hasInternet && wifi.canOpenLocalControlLink && !wifi.needsAirplaneModeForControlLink, "wifi classification")

        let both = NetworkPathKind.classify(isSatisfied: true, usesWiFi: true, usesCellular: true)
        try expect(both == .wifi && both.isWiFiConnected, "wifi takes priority when both interfaces are active")

        let cellular = NetworkPathKind.classify(isSatisfied: true, usesWiFi: false, usesCellular: true)
        try expect(cellular == .cellularOnly && !cellular.isWiFiConnected && cellular.hasInternet && !cellular.canOpenLocalControlLink && cellular.needsAirplaneModeForControlLink, "cellular-only classification")

        let offline = NetworkPathKind.classify(isSatisfied: false, usesWiFi: false, usesCellular: false)
        try expect(offline == .offline && !offline.isWiFiConnected && !offline.hasInternet && offline.canOpenLocalControlLink && !offline.needsAirplaneModeForControlLink, "offline / airplane mode classification")

        let wired = NetworkPathKind.classify(isSatisfied: true, usesWiFi: false, usesCellular: false)
        try expect(wired == .other && !wired.isWiFiConnected && wired.hasInternet && wired.canOpenLocalControlLink, "other satisfied interface classification")
    }

    @MainActor
    private static func testStateMachineTransitions() async throws {
        var notifications = [CellularControlNotification]()
        var opened = 0
        var closed = 0
        let machine = CellularControlStartMachine(
            openControlLink: { opened += 1 },
            closePrewarmedLink: { closed += 1 },
            onNotify: { notifications.append($0) }
        )

        machine.beginPreparation(currentPath: .cellularOnly)
        try expect(machine.phase == .awaitingAirplaneMode, "cellular-only enters awaitingAirplaneMode")
        try expect(notifications == [.askAirplaneMode], "emits askAirplaneMode")
        try expect(notifications[0].message == "비행기 모드를 잠깐 켜세요", "exact Korean ask message")
        try expect(opened == 0, "does not open link while cellular-only")

        machine.updatePath(.offline)
        try await eventually("control link opens on airplane mode") {
            machine.phase == .controlLinkReadyWaitingInternet
        }
        try expect(opened == 1, "opened local control link once")
        try expect(notifications.last == .controlLinkReadyTurnOffAirplaneMode, "notifies user to turn off airplane mode")
        try expect(notifications.last?.message == "연결됐습니다. 비행기 모드를 꺼도 됩니다", "exact Korean ready message")

        machine.updatePath(.cellularOnly)
        try expect(machine.phase == .controlLinkReady, "internet return moves to controlLinkReady")
        try expect(notifications.last == .internetReturnedContinueCall, "notifies call continuation")

        machine.consumeReadyLink()
        try expect(machine.phase == .idle && closed == 0, "consuming ready link resets phase without closing")

        machine.beginPreparation(currentPath: .cellularOnly)
        try expect(machine.phase == .awaitingAirplaneMode, "re-entering cellular wait")
        machine.updatePath(.wifi)
        try await eventually("joining wifi directly completes controlLinkReady") {
            machine.phase == .controlLinkReady
        }
        try expect(notifications.last == .controlLinkReadyCanContinue, "wifi skips turn-off airplane notice")

        await machine.cancel()
        try expect(machine.phase == .idle && closed == 1, "cancel closes unconsumed prewarmed link")

        let failing = CellularControlStartMachine(
            openControlLink: { throw CellularControlError.notEnrolled },
            closePrewarmedLink: {},
            onNotify: { _ in }
        )
        failing.beginPreparation(currentPath: .offline)
        try await eventually("failure transitions to failed") {
            failing.phase == .failed(.notEnrolled)
        }
        failing.dismissFailure()
        try expect(failing.phase == .idle, "dismissFailure returns to idle")
    }

    @MainActor
    private static func testCellularEndToEndWithPrewarmAdoption() async throws {
        let monitor = MockNetworkMonitor(initial: .cellularOnly)
        let engine = MockControlEngine()
        var notices = [CellularControlNotification]()
        let (runtime, transport, _) = try await makeRuntime(
            monitor: monitor,
            engine: engine,
            onNotification: { notices.append($0) }
        )
        runtime.enteredForeground()
        runtime.screenUnlocked()

        let capture = MockCapture()
        await runtime.startScreenShare(capture: { try await capture.start($0) })
        try expect(runtime.cellularControlPhase == .awaitingAirplaneMode, "cellular screen share waits for airplane mode")
        try expect(runtime.cellularControlNotice == "비행기 모드를 잠깐 켜세요", "runtime exposes ask notice")
        try expect(capture.startCount == 0 && transport.connectCount == 0, "does not present picker or dial while waiting")

        monitor.set(.offline)
        try await eventually("prewarm opens local control link in airplane mode") {
            runtime.cellularControlPhase == .controlLinkReadyWaitingInternet
        }
        try expect(runtime.hasPrewarmedControlLink, "prewarmed control link is alive")
        try expect(runtime.cellularControlNotice == "연결됐습니다. 비행기 모드를 꺼도 됩니다", "runtime exposes ready notice")
        try expect(engine.opens == 1 && engine.disarms == 0, "opened local reflection grant once")
        if let expiry = engine.lastDiscoverExpiry {
            try expect(expiry > ContinuousClock.now + .seconds(3600), "prewarmed link uses noDeadline and does not expire after 25s")
        } else {
            throw CheckFailure(message: "expected discover expiry to be recorded", line: #line)
        }

        monitor.set(.cellularOnly)
        try await eventually("internet return automatically launches pending screen share") {
            capture.startCount == 1
        }
        capture.emitReady()
        try await eventually("screen share call connects over cellular") {
            runtime.hasSession && runtime.canControl
        }
        try expect(transport.connectCount == 1, "call connected once")

        let result = await runtime.execute(.tap(x: 0.5, y: 0.5))
        guard case .completed(let report) = result else {
            throw CheckFailure(message: "expected tap to succeed over adopted link, got \(result)", line: #line)
        }
        try expect(report.executedSteps == 1 && engine.runs == 1, "step executed via prewarmed driver")
        try expect(engine.opens == 1, "adopted prewarmed link WITHOUT opening a second loopback connection on cellular")
        try expect(runtime.cellularControlPhase == .idle, "phase cleared once adopted")

        await runtime.stop()
        try expect(engine.disarms == 1, "ending call cleanly disarms adopted grant once")
        try expect(notices.contains(.askAirplaneMode) && notices.contains(.controlLinkReadyTurnOffAirplaneMode), "emitted both user notices")
    }

    @MainActor
    private static func testForegroundDeferralAndWifiAutoContinue() async throws {
        let monitor = MockNetworkMonitor(initial: .cellularOnly)
        let engine = MockControlEngine()
        let (runtime, _, _) = try await makeRuntime(monitor: monitor, engine: engine)
        runtime.enteredForeground()
        runtime.screenUnlocked()

        let capture = MockCapture()
        await runtime.startScreenShare(capture: { try await capture.start($0) })
        try expect(runtime.cellularControlPhase == .awaitingAirplaneMode, "waiting for airplane mode")

        await runtime.enteredBackground()
        monitor.set(.offline)
        try await eventually("prewarm opens while Control Center is open") {
            runtime.cellularControlPhase == .controlLinkReadyWaitingInternet
        }
        monitor.set(.cellularOnly)
        try await eventually("internet returned while still backgrounded") {
            runtime.cellularControlPhase == .controlLinkReady
        }
        try await Task.sleep(for: .milliseconds(30))
        try expect(capture.startCount == 0, "does not launch picker while backgrounded")

        runtime.enteredForeground()
        try await eventually("resumes pending screen share as soon as app returns to foreground") {
            capture.startCount == 1
        }
        await runtime.stop()

        let wifiMonitor = MockNetworkMonitor(initial: .cellularOnly)
        let wifiEngine = MockControlEngine()
        let (wifiRuntime, _, _) = try await makeRuntime(monitor: wifiMonitor, engine: wifiEngine)
        wifiRuntime.enteredForeground()
        wifiRuntime.screenUnlocked()

        let wifiCapture = MockCapture()
        await wifiRuntime.startScreenShare(capture: { try await wifiCapture.start($0) })
        try expect(wifiRuntime.cellularControlPhase == .awaitingAirplaneMode, "cellular wait before Wi-Fi joins")
        wifiMonitor.set(.wifi)
        try await eventually("joining Wi-Fi auto-continues pending screen share") {
            wifiCapture.startCount == 1
        }
        await wifiRuntime.stop()
    }

    @MainActor
    private static func testVoiceUpgradeThroughAirplaneModeReconnect() async throws {
        let monitor = MockNetworkMonitor(initial: .cellularOnly)
        let engine = MockControlEngine()
        let (runtime, transport, _) = try await makeRuntime(monitor: monitor, engine: engine)
        runtime.enteredForeground()
        runtime.screenUnlocked()

        try await runtime.startCall()
        guard let initialConnection = runtime.connectionID else {
            throw CheckFailure(message: "expected voice connectionID", line: #line)
        }
        let capture = MockCapture()
        await runtime.startScreenShare(capture: { try await capture.start($0) })
        try expect(runtime.cellularControlPhase == .awaitingAirplaneMode, "voice upgrade enters airplane mode prep")

        monitor.set(.offline)
        await runtime.interrupted(connectionID: initialConnection, routeLost: true)
        guard case .reconnecting = runtime.state else {
            throw CheckFailure(message: "expected reconnecting state during airplane mode", line: #line)
        }
        try await eventually("local control link opens during airplane mode") {
            runtime.cellularControlPhase == .controlLinkReadyWaitingInternet
        }
        monitor.set(.cellularOnly)
        try await eventually("pending screen share resumes even though voice call dropped to reconnecting") {
            capture.startCount == 1
        }
        capture.emitReady()
        try await eventually("upgraded screen share call connects cleanly") {
            runtime.hasSession && runtime.canControl && transport.connectCount == 2
        }
        await runtime.stop()
    }

    @MainActor
    private static func testNonBlockingBypass() async throws {
        let monitor = MockNetworkMonitor(initial: .cellularOnly)
        let (runtime, _, _) = try await makeRuntime(monitor: monitor)
        runtime.enteredForeground()
        runtime.screenUnlocked()

        let capture = MockCapture()
        await runtime.startScreenShare(capture: { try await capture.start($0) })
        try expect(runtime.cellularControlPhase == .awaitingAirplaneMode, "enters cellular guidance")
        try expect(capture.startCount == 0, "picker not started yet")

        await runtime.continueScreenShareWithoutAirplaneMode()
        try expect(runtime.cellularControlPhase == .idle, "bypass clears guidance")
        try expect(capture.startCount == 1, "bypass starts screen share immediately")
        await runtime.stop()

        var results: [Bool] = []
        await runtime.continueScreenShareWithoutAirplaneMode { results.append($0) }
        try expect(results == [false] && runtime.screenShareReport == nil, "a bypass with nothing waiting reports one failure")
        @MainActor final class Interaction { var allowed = false }
        let interaction = Interaction()
        runtime.setupNotice = nil
        await runtime.startScreenShare(
            audioMode: .a2dpMediaCoexistence, canInteract: { interaction.allowed }, capture: { try await capture.start($0) },
            report: { results.append($0) }
        )
        try expect(results == [false, false] && runtime.screenShareReport == nil, "a start that returns early reports one failure")
        results = [false]
        interaction.allowed = true
        await runtime.startScreenShare(
            audioMode: .a2dpMediaCoexistence, canInteract: { interaction.allowed }, capture: { try await capture.start($0) },
            report: { results.append($0) }
        )
        try expect(results == [false] && runtime.cellularControlPhase == .awaitingAirplaneMode, "waiting for Airplane Mode reports nothing")
        interaction.allowed = false
        await runtime.continueScreenShareWithoutAirplaneMode { results.append($0) }
        try expect(results == [false, false] && runtime.screenShareReport == nil, "a bypass that cannot start reports one failure")
    }

    @MainActor
    private static func testPickerCancelLeavesVpnAndStateUntouched() async throws {
        let monitor = MockNetworkMonitor(initial: .wifi)
        let transport = MockTransport()
        let (runtime, _, _) = try await makeRuntime(monitor: monitor, transport: transport)
        runtime.enteredForeground()
        runtime.screenUnlocked()

        let captureIdle = MockCapture()
        await runtime.startScreenShare(capture: { try await captureIdle.start($0) })
        try expect(runtime.screenSharePending, "picker is pending")
        captureIdle.emitCancel()
        try expect(!runtime.screenSharePending && !runtime.isScreenSharing, "cancel clears pending screen share")
        try expect(runtime.screenShareDetail == nil, "cancel clears diagnostic detail")
        try expect(runtime.state == .idle && !runtime.hasSession, "state stays idle after cancel")
        try expect(transport.armed.isEmpty && transport.disarmed.isEmpty && transport.connectCount == 0 && transport.disconnectCount == 0,
                   "cancelling picker from idle never touches VPN or transport")

        try await runtime.startCall()
        try expect(runtime.hasSession && transport.connectCount == 1, "voice call active")
        let captureUpgrade = MockCapture()
        await runtime.startScreenShare(capture: { try await captureUpgrade.start($0) })
        try expect(runtime.screenSharePending, "upgrade picker pending")
        captureUpgrade.emitCancel()
        try expect(!runtime.screenSharePending && !runtime.isScreenSharing, "upgrade cancel clears screen share state")
        try expect(runtime.hasSession && transport.disconnectCount == 0, "active voice call stays live after picker cancel")
        try expect(transport.armed.isEmpty && transport.disarmed.isEmpty, "cancelling upgrade picker never touches VPN")
        await runtime.stop()

        let monitor2 = MockNetworkMonitor(initial: .wifi)
        let transport2 = MockTransport()
        let captureIntent = MockCapture()
        let (runtime2, _, _) = try await makeRuntime(
            monitor: monitor2,
            transport: transport2,
            screenShareCapture: { try await captureIntent.start($0) },
            registerIntents: true
        )
        runtime2.screenUnlocked()
        let intentTask = Task {
            try await CallIntentBus.shared.startCall(includeScreenShare: true)
        }
        try await eventually("background intent presents screen share picker without requiring foreground") {
            runtime2.screenSharePending && captureIntent.startCount == 1
        }
        let duplicateWhilePickerOpen = try await CallIntentBus.shared.startCall(includeScreenShare: true)
        try expect(duplicateWhilePickerOpen == .pickerAlreadyOpen,
                   "second start while picker is open returns pickerAlreadyOpen instead of alreadyActive")
        captureIntent.emitCancel()
        let outcome = try await intentTask.value
        try expect(outcome == .cancelledPrep, "cancelling picker resolves awaiting intent as cancelledPrep")
        try expect(runtime2.state == .idle && transport2.armed.isEmpty && transport2.disarmed.isEmpty,
                   "cancelling intent-launched picker leaves VPN and app state untouched")
        CallIntentBus.shared.clear()

        let activeMonitor = MockNetworkMonitor(initial: .offline)
        let activeEngine = MockControlEngine()
        let (runtime3, _, _) = try await makeRuntime(monitor: activeMonitor, engine: activeEngine)
        runtime3.enteredForeground()
        runtime3.screenUnlocked()
        let ready = await runtime3.prepareControlLinkForIntent(timeout: .seconds(5))
        try expect(ready && activeEngine.opens == 1 && activeEngine.disarms == 0, "pre-armed active grant exists")
        activeMonitor.set(.cellularOnly)
        try await eventually("internet returned with active prewarmed grant") {
            runtime3.cellularControlPhase == .controlLinkReady
        }
        let capturePreArmed = MockCapture()
        await runtime3.startScreenShare(capture: { try await capturePreArmed.start($0) })
        try expect(runtime3.screenSharePending, "picker pending with pre-armed grant")
        capturePreArmed.emitCancel()
        try expect(activeEngine.disarms == 0 && runtime3.hasPrewarmedControlLink,
                   "cancelling picker while an existing grant is armed leaves that active grant untouched")
        await runtime3.cancelCellularPreparation()
        try expect(activeEngine.disarms == 1, "explicit cancel cleans up pre-armed grant")
    }

    @MainActor
    private static func testShortcutsAndAnywhereIntents() async throws {
        let monitor = MockNetworkMonitor(initial: .wifi)
        var prewarmCalls = 0
        let capture = MockCapture()
        let (runtime, transport, _) = try await makeRuntime(
            monitor: monitor,
            prewarm: { prewarmCalls += 1 },
            signedIn: true,
            audioRouteMode: .bluetoothHandsFree,
            screenShareCapture: { try await capture.start($0) },
            registerIntents: true
        )
        defer { CallIntentBus.shared.clear() }
        runtime.screenUnlocked()

        let wifiOn = await CallIntentBus.shared.checkWiFi()
        try expect(wifiOn == true, "CheckWiFiIntent true on Wi-Fi")
        monitor.set(.cellularOnly)
        let wifiOff = await CallIntentBus.shared.checkWiFi()
        try expect(wifiOff == false, "CheckWiFiIntent false on cellular-only")

        let prepareTask = Task {
            await CallIntentBus.shared.prepareControlLink(timeout: nil)
        }
        try await eventually("prepareControlLink enters awaitingAirplaneMode on cellular-only") {
            runtime.cellularControlPhase == .awaitingAirplaneMode
        }
        monitor.set(.offline)
        let prepared = await prepareTask.value
        try expect(prepared && prewarmCalls == 1, "PrepareControlLinkIntent returns true as soon as link opens in Airplane Mode")
        try expect(runtime.cellularControlPhase == .controlLinkReadyWaitingInternet, "ready and waiting for Airplane Mode off")

        let alreadyReady = await CallIntentBus.shared.waitForControlLink(timeout: .seconds(1))
        try expect(alreadyReady, "WaitForControlLinkIntent returns true immediately when already ready")

        let startTask = Task {
            try await CallIntentBus.shared.startCall()
        }
        try await Task.sleep(for: .milliseconds(30))
        monitor.set(.cellularOnly)
        try await eventually("StartCallIntent waits for internet and presents screen-share picker in background") {
            capture.startCount == 1 && runtime.screenSharePending
        }
        capture.emitReady()
        let startOutcome = try await startTask.value
        try expect(startOutcome == .started && runtime.hasSession && runtime.canControl && transport.connectCount == 1,
                   "StartCallIntent awaits picker approval and returns started only once screen-share call is live")
        try expect(runtime.activeAudioMode == .bluetoothHandsFree, "intent-started call respects saved callAudioRouteMode")
        let active = await CallIntentBus.shared.isCallActive()
        try expect(active == true, "bus reports active call")

        let duplicate = try await CallIntentBus.shared.startCall()
        try expect(duplicate == .alreadyActive, "StartCallIntent reports alreadyActive when already in call")

        let toggledOff = try await CallIntentBus.shared.toggleCall()
        try expect(toggledOff == .ended && !runtime.hasSession && !runtime.isScreenSharing,
                   "ToggleCallIntent ends active screen-share call in background")

        monitor.set(.offline)
        let prewarmedAgain = await CallIntentBus.shared.prepareControlLink(timeout: .seconds(5))
        try expect(prewarmedAgain, "re-prewarmed control link")
        monitor.set(.cellularOnly)
        try await eventually("control link ready before ToggleCallIntent") {
            runtime.cellularControlPhase == .controlLinkReady
        }
        let toggleOnTask = Task {
            try await CallIntentBus.shared.toggleCall()
        }
        try await eventually("ToggleCallIntent starts full screen-share picker without cancelling ready control link") {
            capture.startCount == 2 && runtime.screenSharePending
        }
        capture.emitReady()
        let toggledOnWithPrewarm = try await toggleOnTask.value
        try expect(toggledOnWithPrewarm == .started && runtime.hasSession && runtime.canControl && transport.connectCount == 2,
                   "toggled screen-share call awaits approval and becomes live with control")

        let ended = try await CallIntentBus.shared.endCall()
        try expect(ended == .ended && !runtime.hasSession, "EndCallIntent ends active call")

        let endedAgain = try await CallIntentBus.shared.endCall()
        try expect(endedAgain == .alreadyIdle, "EndCallIntent is safe no-op when idle")

        monitor.set(.offline)
        _ = await CallIntentBus.shared.prepareControlLink(timeout: .seconds(5))
        monitor.set(.cellularOnly)
        try await eventually("prewarm ready for EndCallIntent cleanup") {
            runtime.cellularControlPhase == .controlLinkReady
        }
        let clearedPrewarm = try await CallIntentBus.shared.endCall()
        try expect(clearedPrewarm == .cancelledPrep && runtime.cellularControlPhase == .idle && !runtime.hasPrewarmedControlLink,
                   "EndCallIntent cancels ready prewarmed link and reports cancelledPrep when no call is active")

        monitor.set(.cellularOnly)
        let cellularBgToggle = try await CallIntentBus.shared.toggleCall()
        try expect(cellularBgToggle == .waitingAirplaneMode && runtime.cellularControlPhase == .awaitingAirplaneMode,
                   "background ToggleCallIntent on cellular without prewarm enters airplane mode prep")
        let cancelledViaToggle = try await CallIntentBus.shared.toggleCall()
        try expect(cancelledViaToggle == .cancelledPrep && runtime.cellularControlPhase == .idle,
                   "second ToggleCallIntent cancels pendingScreenShare cellular prep cleanly")

        let cellularBgToggle2 = try await CallIntentBus.shared.toggleCall()
        try expect(cellularBgToggle2 == .waitingAirplaneMode, "re-enter background cellular prep")
        monitor.set(.offline)
        try await eventually("background cellular prep opens link in airplane mode") {
            runtime.cellularControlPhase == .controlLinkReadyWaitingInternet
        }
        monitor.set(.cellularOnly)
        try await eventually("background cellular prep auto-launches screen share once internet returns without foreground") {
            capture.startCount == 3 && runtime.screenSharePending
        }
        let cancelPendingPicker = try await CallIntentBus.shared.endCall()
        try expect(cancelPendingPicker == .cancelledPrep, "cancelling pending picker returns cancelledPrep")

        monitor.set(.offline)
        let offlineScreenOutcome = try await CallIntentBus.shared.startCall(includeScreenShare: true)
        try expect(offlineScreenOutcome == .preparingControlLink && runtime.cellularControlPhase != .idle,
                   "StartScreenShareCallIntent while offline enters cellular prep and reports preparingControlLink")
        let cancelOfflinePrep = try await CallIntentBus.shared.endCall()
        try expect(cancelOfflinePrep == .cancelledPrep, "cancelling offline prep returns cancelledPrep")
    }

    @MainActor
    private static func testDialogHonestyAndSetupErrors() async throws {
        try expect(CallIntentDialog.text(for: .started) == "화면 공유 통화를 시작했습니다.", "started dialog is accurate")
        try expect(CallIntentDialog.text(for: .startedVoiceOnly) == "음성 통화를 시작했습니다.", "voice-only dialog is accurate")
        for outcome in CallIntentOutcome.allCases {
            let dialog = CallIntentDialog.text(for: outcome)
            try expect(!dialog.isEmpty, "dialog non-empty for \(outcome)")
            if outcome != .started && outcome != .startedVoiceOnly {
                try expect(!dialog.contains("통화를 시작"), "non-started outcome \(outcome) must never claim call started: \(dialog)")
            }
        }
        try expect(CallIntentDialog.text(for: .pickerAlreadyOpen) == "화면 공유 선택 창이 이미 열려 있습니다.",
                   "pickerAlreadyOpen dialog is honest")
        try expect(CallIntentDialog.text(for: .ended) == "통화를 끝냈습니다.", "ended dialog is honest")
        try expect(CallIntentDialog.text(for: .cancelledPrep) == "통화 준비를 취소했습니다.", "cancelledPrep dialog is honest")
        try expect(CallIntentDialog.text(for: .alreadyIdle) == "진행 중인 통화가 없습니다.", "alreadyIdle dialog is honest")
        try expect(CallIntentDialog.text(for: .waitingAirplaneMode) == "비행기 모드를 잠깐 켜세요.",
                   "waitingAirplaneMode dialog is honest")
        try expect(CallIntentDialog.text(for: .preparingControlLink) == "기기 제어 연결을 준비하고 있습니다.",
                   "preparingControlLink dialog is honest")

        try expect(CallIntentError.notSignedIn.setupDestination == .signIn && CallIntentError.notSignedIn.requiresForegroundSetup,
                   "notSignedIn maps to signIn setup")
        try expect(CallIntentError.microphoneDenied.setupDestination == .microphone && CallIntentError.microphoneDenied.requiresForegroundSetup,
                   "microphoneDenied maps to microphone setup")
        try expect(CallIntentError.notEnrolled.setupDestination == .enrollment && CallIntentError.notEnrolled.requiresForegroundSetup,
                   "notEnrolled maps to enrollment setup")
        try expect(!CallIntentError.accountRestoreFailed.requiresForegroundSetup, "accountRestoreFailed is distinct from notSignedIn")
        try expect(!CallIntentError.deviceLocked.requiresForegroundSetup, "deviceLocked does not require foreground setup")
        try expect(!CallIntentError.noInternet.requiresForegroundSetup, "noInternet does not require foreground setup")
        for error in CallIntentError.allCases {
            try expect(!error.message.isEmpty && !error.message.contains("통화를 시작했습니다"),
                       "error \(error) message is non-empty and honest")
        }

        let postPickerCapture = MockCapture()
        let postPickerMonitor = MockNetworkMonitor(initial: .wifi)
        let (postPickerRuntime, _, _) = try await makeRuntime(
            monitor: postPickerMonitor,
            signedIn: true,
            screenShareCapture: { try await postPickerCapture.start($0) },
            registerIntents: true
        )
        postPickerRuntime.screenUnlocked()
        let failTask = Task {
            try await CallIntentBus.shared.toggleCall()
        }
        try await eventually("picker opened before post-picker failure") {
            postPickerCapture.startCount == 1 && postPickerRuntime.screenSharePending
        }
        postPickerCapture.emitFailure(.outputTimeout)
        do {
            _ = try await failTask.value
            throw CheckFailure(message: "expected outputTimeout error from post-picker failure", line: #line)
        } catch CallIntentError.outputTimeout {}
        try expect(postPickerRuntime.lastBackgroundNotice != nil,
                   "post-picker failure in background posts a background notice")
        CallIntentBus.shared.clear()

        let voiceFallbackMonitor = MockNetworkMonitor(initial: .cellularOnly)
        let (voiceFallbackRuntime, voiceFallbackTransport, _) = try await makeRuntime(
            monitor: voiceFallbackMonitor,
            signedIn: true,
            deviceEnrolled: false,
            screenShareSupported: false,
            registerIntents: true
        )
        let voiceOutcome = try await CallIntentBus.shared.toggleCall()
        try expect(voiceOutcome == .startedVoiceOnly && voiceFallbackRuntime.hasSession && voiceFallbackTransport.connectCount == 1,
                   "iOS < 27 falls back to voice-only call in background without Airplane Mode screen-share prep")
        try expect(voiceFallbackRuntime.cellularControlPhase == .idle,
                   "voice-only fallback does not enter Airplane Mode cellular prep")
        _ = try await CallIntentBus.shared.endCall()
        CallIntentBus.shared.clear()

        let restoreFailMonitor = MockNetworkMonitor(initial: .wifi)
        let (restoreFailRuntime, _, restoreFailKeychain) = try await makeRuntime(
            monitor: restoreFailMonitor,
            signedIn: false,
            registerIntents: true
        )
        restoreFailKeychain.setReadError(SkydiveAuthError.storage)
        restoreFailRuntime.screenUnlocked()
        do {
            _ = try await CallIntentBus.shared.toggleCall()
            throw CheckFailure(message: "expected accountRestoreFailed error", line: #line)
        } catch CallIntentError.accountRestoreFailed {}
        try expect(restoreFailRuntime.pendingSetupDestination == nil,
                   "storage restore error must not misreport as notSignedIn")
        CallIntentBus.shared.clear()

        let micDeniedCapture = MockCapture()
        let micDeniedMonitor = MockNetworkMonitor(initial: .wifi)
        let (micDeniedRuntime, _, _) = try await makeRuntime(
            monitor: micDeniedMonitor,
            signedIn: true,
            micAllowed: false,
            screenShareCapture: { try await micDeniedCapture.start($0) },
            registerIntents: true
        )
        micDeniedRuntime.screenUnlocked()
        do {
            _ = try await CallIntentBus.shared.toggleCall()
            throw CheckFailure(message: "expected microphoneDenied error", line: #line)
        } catch CallIntentError.microphoneDenied {}
        try expect(micDeniedCapture.startCount == 0 && micDeniedRuntime.pendingSetupDestination == .microphone,
                   "mic denied sets microphone setup destination before presenting picker")
        CallIntentBus.shared.clear()

        let signedOutCapture = MockCapture()
        let signedOutMonitor = MockNetworkMonitor(initial: .wifi)
        let (signedOutRuntime, _, _) = try await makeRuntime(
            monitor: signedOutMonitor,
            signedIn: false,
            screenShareCapture: { try await signedOutCapture.start($0) },
            registerIntents: true
        )
        signedOutRuntime.screenUnlocked()
        do {
            _ = try await CallIntentBus.shared.toggleCall()
            throw CheckFailure(message: "expected notSignedIn error", line: #line)
        } catch CallIntentError.notSignedIn {}
        try expect(signedOutCapture.startCount == 0 && signedOutRuntime.pendingSetupDestination == .signIn,
                   "signed out sets signIn setup destination before presenting picker")
        CallIntentBus.shared.clear()

        let unenrolledCapture = MockCapture()
        let unenrolledMonitor = MockNetworkMonitor(initial: .wifi)
        let (unenrolledRuntime, _, _) = try await makeRuntime(
            monitor: unenrolledMonitor,
            signedIn: true,
            deviceEnrolled: false,
            screenShareCapture: { try await unenrolledCapture.start($0) },
            registerIntents: true
        )
        unenrolledRuntime.screenUnlocked()
        do {
            _ = try await CallIntentBus.shared.startCall()
            throw CheckFailure(message: "expected notEnrolled error", line: #line)
        } catch CallIntentError.notEnrolled {}
        try expect(unenrolledCapture.startCount == 0 && unenrolledRuntime.pendingSetupDestination == .enrollment,
                   "missing enrollment sets enrollment setup destination before presenting picker")
        CallIntentBus.shared.clear()

        let lockedCapture = MockCapture()
        let lockedMonitor = MockNetworkMonitor(initial: .wifi)
        let (lockedRuntime, _, _) = try await makeRuntime(
            monitor: lockedMonitor,
            signedIn: true,
            screenShareCapture: { try await lockedCapture.start($0) },
            registerIntents: true
        )
        _ = lockedRuntime
        do {
            _ = try await CallIntentBus.shared.toggleCall()
            throw CheckFailure(message: "expected deviceLocked error", line: #line)
        } catch CallIntentError.deviceLocked {}
        try expect(lockedCapture.startCount == 0, "locked device stops before presenting picker")
        CallIntentBus.shared.clear()
    }

    @MainActor
    private static func testFailureNotificationAndTimeoutCleanup() async throws {
        let monitor = MockNetworkMonitor(initial: .cellularOnly)
        let (timeoutRuntime, _, _) = try await makeRuntime(monitor: monitor)
        let timedOut = await timeoutRuntime.prepareControlLinkForIntent(timeout: .milliseconds(40))
        try expect(!timedOut && timeoutRuntime.cellularControlPhase == .idle,
                   "timed-out prepareControlLink cleans up stale awaitingAirplaneMode state")

        let failMonitor = MockNetworkMonitor(initial: .offline)
        let failEngine = MockControlEngine()
        failEngine.failConnect = true
        var failNotices = [CellularControlNotification]()
        let (failRuntime, _, _) = try await makeRuntime(
            monitor: failMonitor,
            engine: failEngine,
            onNotification: { failNotices.append($0) }
        )
        let failedResult = await failRuntime.prepareControlLinkForIntent(timeout: .seconds(5))
        try expect(!failedResult && failRuntime.cellularControlPhase == .failed(.notEnrolled),
                   "failed link open transitions to failed(.notEnrolled)")
        try expect(failNotices.contains(.failed(.notEnrolled)),
                   "failed link open emits user notification to turn off Airplane Mode")
    }

    @MainActor
    private static func testCellularSkipsAirplanePromptWhenExtensionInnerConnected() async throws {
        let openMonitor = MockNetworkMonitor(initial: .cellularOnly)
        var openNotices = [CellularControlNotification]()
        let (openRuntime, _, _) = try await makeRuntime(
            monitor: openMonitor,
            proxyInnerConnected: { true },
            onNotification: { openNotices.append($0) }
        )
        openRuntime.enteredForeground()
        openRuntime.screenUnlocked()

        let openCapture = MockCapture()
        await openRuntime.startScreenShare(capture: { try await openCapture.start($0) })
        try expect(openCapture.startCount == 1 && openRuntime.screenSharePending,
                   "cellular startScreenShare proceeds without Airplane Mode prompt when extension inner link is open")
        try expect(openRuntime.cellularControlPhase == .idle && openNotices.isEmpty,
                   "no Airplane Mode guidance when extension inner link is already open")
        await openRuntime.stopScreenShare()

        let prepared = await openRuntime.prepareControlLinkForIntent(timeout: .seconds(1))
        try expect(prepared && openRuntime.cellularControlPhase == .idle && openNotices.isEmpty,
                   "prepareControlLinkForIntent returns ready immediately when extension inner link is open")
        let waited = await openRuntime.waitForControlLinkForIntent(timeout: .seconds(1))
        try expect(waited && openRuntime.cellularControlPhase == .idle,
                   "waitForControlLinkForIntent returns ready immediately when extension inner link is open")

        let closedMonitor = MockNetworkMonitor(initial: .cellularOnly)
        let (closedRuntime, _, _) = try await makeRuntime(
            monitor: closedMonitor,
            proxyInnerConnected: { false }
        )
        closedRuntime.enteredForeground()
        closedRuntime.screenUnlocked()
        let closedCapture = MockCapture()
        await closedRuntime.startScreenShare(capture: { try await closedCapture.start($0) })
        try expect(closedCapture.startCount == 0 && closedRuntime.cellularControlPhase == .awaitingAirplaneMode,
                   "cellular startScreenShare still prompts for Airplane Mode when extension inner link is closed or unreadable")
    }

    @MainActor
    private static func testSharingPanelDismissLifecycle() async throws {
        let fastTimings = ScreenSharePanelDismissTimings(
            initialDelay: .milliseconds(25),
            retryDelay: .milliseconds(35),
            deadline: .milliseconds(100)
        )

        let cancelMonitor = MockNetworkMonitor(initial: .wifi)
        let cancelEngine = MockControlEngine()
        cancelEngine.vpnConnected = true
        let (cancelRuntime, _, _) = try await makeRuntime(
            monitor: cancelMonitor, engine: cancelEngine, panelDismissTimings: fastTimings
        )
        cancelRuntime.enteredForeground()
        cancelRuntime.screenUnlocked()

        let cancelCapture = MockCapture()
        await cancelRuntime.startScreenShare(capture: { try await cancelCapture.start($0) })
        try await eventually("foreground picker prewarms control link when VPN is connected") {
            cancelRuntime.hasPrewarmedControlLink && cancelEngine.opens == 1
        }
        try await Task.sleep(for: .milliseconds(45))
        try expect(cancelEngine.runs == 0 && cancelRuntime.screenSharePanelNotice == nil,
                   "nothing is sent before the owner chooses to share")
        cancelCapture.emitCancel()
        try await eventually("cancelling picker closes picker-owned prewarmed link") {
            cancelEngine.disarms == 1 && !cancelRuntime.hasPrewarmedControlLink
        }
        try expect(cancelEngine.runs == 0 && cancelRuntime.screenSharePanelNotice == nil,
                   "cancel sends no actions and no panel notice")

        try await cancelRuntime.startCall()
        let upgradeCapture = MockCapture()
        await cancelRuntime.startScreenShare(capture: { try await upgradeCapture.start($0) })
        try await eventually("voice call upgrade picker prewarms control link") {
            cancelRuntime.hasPrewarmedControlLink && cancelEngine.opens == 2
        }
        upgradeCapture.emitCancel()
        try await eventually("cancelling upgrade picker closes picker-owned prewarmed link while keeping voice call") {
            cancelEngine.disarms == 2 && !cancelRuntime.hasPrewarmedControlLink && cancelRuntime.hasSession
        }
        await cancelRuntime.stop()

        let micOffCapture = MockCapture()
        await cancelRuntime.startScreenShare(capture: { try await micOffCapture.start($0) })
        try await eventually("prewarm ready before mic-off error") {
            cancelRuntime.hasPrewarmedControlLink
        }
        micOffCapture.emitFailure(.microphoneRequired)
        try await eventually("mic-off error closes picker-owned prewarmed link") {
            !cancelRuntime.hasPrewarmedControlLink
        }
        try expect(cancelEngine.runs == 0 && cancelRuntime.screenSharePanelNotice == nil,
                   "mic-off sends no dismiss action and no panel notice")

        let appState = AppStateBox()
        let dismissMonitor = MockNetworkMonitor(initial: .wifi)
        let dismissEngine = MockControlEngine()
        dismissEngine.vpnConnected = true
        let (dismissRuntime, _, _) = try await makeRuntime(
            monitor: dismissMonitor,
            engine: dismissEngine,
            applicationState: { appState.value },
            panelDismissTimings: fastTimings
        )
        dismissRuntime.enteredForeground()
        dismissRuntime.screenUnlocked()

        let dismissCapture = MockCapture()
        await dismissRuntime.startScreenShare(capture: { try await dismissCapture.start($0) })
        try await eventually("prewarm connected for panel dismiss") {
            dismissRuntime.hasPrewarmedControlLink
        }
        appState.value = .inactive
        await dismissRuntime.enteredBackground()
        dismissCapture.emitChosen()
        dismissCapture.emitChosen()
        try await eventually("sends openApp twice and posts notice when panel stays open past deadline") {
            dismissEngine.runs == 2 && dismissRuntime.screenSharePanelNotice != nil
        }
        try await Task.sleep(for: .milliseconds(50))
        try expect(dismissEngine.runs == 2, "at most 2 openApp attempts are sent")
        try expect(dismissEngine.recordedStepTypes == ["open_app", "open_app"],
                   "only open_app steps are sent, never tap coordinates")
        try expect(dismissEngine.recordedAppNames == ["Mobile Desk", "Mobile Desk"],
                   "open_app targets Mobile Desk")
        try expect(dismissRuntime.screenSharePanelNotice == dismissRuntime.screenSharePanelStillOpenMessage,
                   "panel notice explains how to close the panel")
        try expect(dismissRuntime.lastBackgroundNotice == dismissRuntime.screenSharePanelStillOpenMessage,
                   "panel notice also posts through background notification path")

        appState.value = .active
        dismissRuntime.enteredForeground()
        try expect(dismissRuntime.screenSharePanelNotice == nil,
                   "returning to foreground clears the panel-still-open notice")
        await dismissRuntime.stop()

        let returnMonitor = MockNetworkMonitor(initial: .wifi)
        let returnEngine = MockControlEngine()
        returnEngine.vpnConnected = true
        let returnState = AppStateBox()
        let (returnRuntime, _, _) = try await makeRuntime(
            monitor: returnMonitor,
            engine: returnEngine,
            applicationState: { returnState.value },
            panelDismissTimings: ScreenSharePanelDismissTimings(
                initialDelay: .milliseconds(25),
                retryDelay: .milliseconds(70),
                deadline: .milliseconds(160)
            )
        )
        returnRuntime.enteredForeground()
        returnRuntime.screenUnlocked()
        let returnCapture = MockCapture()
        await returnRuntime.startScreenShare(capture: { try await returnCapture.start($0) })
        try await eventually("prewarm ready for foreground return test") {
            returnRuntime.hasPrewarmedControlLink
        }
        returnState.value = .inactive
        await returnRuntime.enteredBackground()
        returnCapture.emitChosen()
        try await eventually("first openApp attempt fires") {
            returnEngine.runs == 1
        }
        returnState.value = .active
        returnRuntime.enteredForeground()
        try await Task.sleep(for: .milliseconds(170))
        try expect(returnEngine.runs == 1 && returnRuntime.screenSharePanelNotice == nil,
                   "returning to foreground cancels the second attempt and suppresses the notice")
        await returnRuntime.stop()
    }

    @MainActor
    private static func testSharingPanelDismissGuardsAndInFlightPrewarm() async throws {
        let fastTimings = ScreenSharePanelDismissTimings(
            initialDelay: .milliseconds(25),
            retryDelay: .milliseconds(35),
            deadline: .milliseconds(100)
        )

        let switchState = AppStateBox()
        let switchMonitor = MockNetworkMonitor(initial: .wifi)
        let switchEngine = MockControlEngine()
        switchEngine.vpnConnected = true
        let (switchRuntime, _, _) = try await makeRuntime(
            monitor: switchMonitor,
            engine: switchEngine,
            applicationState: { switchState.value },
            panelDismissTimings: fastTimings
        )
        switchRuntime.enteredForeground()
        switchRuntime.screenUnlocked()
        let switchCapture = MockCapture()
        await switchRuntime.startScreenShare(capture: { try await switchCapture.start($0) })
        try await eventually("prewarm ready for app switch test") {
            switchRuntime.hasPrewarmedControlLink
        }
        switchState.value = .inactive
        await switchRuntime.enteredBackground()
        switchCapture.emitChosen()
        switchState.value = .background
        try await Task.sleep(for: .milliseconds(130))
        try expect(switchEngine.runs == 0 && switchRuntime.screenSharePanelNotice == nil,
                   "leaving to Home or another app stops panel dismissal")
        await switchRuntime.stop()

        let pausedMonitor = MockNetworkMonitor(initial: .wifi)
        let pausedEngine = MockControlEngine()
        pausedEngine.vpnConnected = true
        let pausedState = AppStateBox()
        let (pausedRuntime, _, _) = try await makeRuntime(
            monitor: pausedMonitor,
            engine: pausedEngine,
            applicationState: { pausedState.value },
            panelDismissTimings: fastTimings
        )
        pausedRuntime.enteredForeground()
        pausedRuntime.screenUnlocked()
        let pausedCapture = MockCapture()
        await pausedRuntime.startScreenShare(capture: { try await pausedCapture.start($0) })
        try await eventually("prewarm ready for control pause test") {
            pausedRuntime.hasPrewarmedControlLink
        }
        pausedState.value = .inactive
        await pausedRuntime.enteredBackground()
        pausedCapture.emitChosen()
        await pausedRuntime.stopControl()
        try await Task.sleep(for: .milliseconds(130))
        try expect(pausedEngine.runs == 0 && pausedRuntime.screenSharePanelNotice == nil,
                   "pausing control stops panel dismissal and suppresses notice")
        await pausedRuntime.stop()

        pausedState.value = .active
        pausedRuntime.enteredForeground()
        let freshCapture = MockCapture()
        await pausedRuntime.startScreenShare(capture: { try await freshCapture.start($0) })
        try await eventually("stale controlStopped from previous call does not block next call prewarm") {
            pausedRuntime.hasPrewarmedControlLink
        }
        pausedState.value = .inactive
        await pausedRuntime.enteredBackground()
        freshCapture.emitChosen()
        try await eventually("stale controlStopped from previous call does not block next call panel dismiss") {
            pausedEngine.runs == 1
        }
        pausedState.value = .active
        pausedRuntime.enteredForeground()
        await pausedRuntime.stop()

        let lockMonitor = MockNetworkMonitor(initial: .wifi)
        let lockEngine = MockControlEngine()
        lockEngine.vpnConnected = true
        let lockState = AppStateBox()
        let (lockRuntime, _, _) = try await makeRuntime(
            monitor: lockMonitor,
            engine: lockEngine,
            applicationState: { lockState.value },
            panelDismissTimings: fastTimings
        )
        lockRuntime.enteredForeground()
        lockRuntime.screenUnlocked()
        let lockCapture = MockCapture()
        await lockRuntime.startScreenShare(capture: { try await lockCapture.start($0) })
        try await eventually("prewarm ready for lock test") {
            lockRuntime.hasPrewarmedControlLink
        }
        lockState.value = .inactive
        await lockRuntime.enteredBackground()
        lockCapture.emitChosen()
        await lockRuntime.screenLocked()
        try await Task.sleep(for: .milliseconds(130))
        try expect(lockEngine.runs == 0 && lockRuntime.screenSharePanelNotice == nil,
                   "locking device stops panel dismissal")

        let noVpnMonitor = MockNetworkMonitor(initial: .wifi)
        let noVpnEngine = MockControlEngine()
        noVpnEngine.vpnConnected = false
        let (noVpnRuntime, _, _) = try await makeRuntime(
            monitor: noVpnMonitor,
            engine: noVpnEngine,
            panelDismissTimings: fastTimings
        )
        noVpnRuntime.enteredForeground()
        noVpnRuntime.screenUnlocked()
        let noVpnCapture = MockCapture()
        await noVpnRuntime.startScreenShare(capture: { try await noVpnCapture.start($0) })
        try await Task.sleep(for: .milliseconds(30))
        try expect(noVpnEngine.opens == 0 && !noVpnRuntime.hasPrewarmedControlLink,
                   "does not prewarm or start VPN when Mobile Desk VPN is off")
        await noVpnRuntime.enteredBackground()
        noVpnCapture.emitChosen()
        try await Task.sleep(for: .milliseconds(130))
        try expect(noVpnEngine.runs == 0 && noVpnRuntime.screenSharePanelNotice == nil,
                   "no actions or notice when control link is not connected at chosen")
        await noVpnRuntime.stop()

        let bgMonitor = MockNetworkMonitor(initial: .wifi)
        let bgEngine = MockControlEngine()
        bgEngine.vpnConnected = true
        let (bgRuntime, _, _) = try await makeRuntime(
            monitor: bgMonitor,
            engine: bgEngine,
            panelDismissTimings: fastTimings
        )
        bgRuntime.screenUnlocked()
        try await bgRuntime.openPrewarmedControlLink()
        let bgCapture = MockCapture()
        await bgRuntime.startScreenShare(capture: { try await bgCapture.start($0) }, requiresForeground: false)
        bgCapture.emitChosen()
        try await Task.sleep(for: .milliseconds(130))
        try expect(bgEngine.runs == 0 && bgRuntime.screenSharePanelNotice == nil,
                   "background/Shortcut screen share never pulls Mobile Desk to front")
        await bgRuntime.stop()

        let raceMonitor = MockNetworkMonitor(initial: .wifi)
        let raceEngine = MockControlEngine()
        raceEngine.vpnConnected = true
        @MainActor final class Gate {
            var continuation: CheckedContinuation<Void, Never>?
            var reached = false
            func wait() async {
                reached = true
                await withCheckedContinuation { continuation = $0 }
            }
            func open() {
                let c = continuation
                continuation = nil
                c?.resume()
            }
        }
        let gate = Gate()
        raceEngine.discoverDelay = { await gate.wait() }
        let (raceRuntime, _, _) = try await makeRuntime(
            monitor: raceMonitor,
            engine: raceEngine,
            panelDismissTimings: fastTimings
        )
        raceRuntime.enteredForeground()
        raceRuntime.screenUnlocked()
        let raceCapture = MockCapture()
        await raceRuntime.startScreenShare(capture: { try await raceCapture.start($0) })
        try await eventually("picker prewarm started and is in flight") {
            gate.reached && raceEngine.opens == 1 && !raceRuntime.hasPrewarmedControlLink
        }
        await raceRuntime.enteredBackground()
        raceCapture.emitChosen()
        raceCapture.emitReady()
        try await eventually("call becomes live while picker prewarm is still in flight") {
            raceRuntime.hasSession && raceRuntime.canControl
        }
        let stepTask = Task {
            await raceRuntime.execute(.tap(x: 0.5, y: 0.5))
        }
        try await Task.sleep(for: .milliseconds(30))
        gate.open()
        let result = await stepTask.value
        guard case .completed(let report) = result else {
            throw CheckFailure(message: "expected first execute to wait for in-flight prewarm and succeed, got \(result)", line: #line)
        }
        try expect(report.executedSteps == 1 && raceEngine.opens == 1,
                   "in-flight picker prewarm is awaited and adopted as a single control link without invalidGrant")
        try await Task.sleep(for: .milliseconds(130))
        try expect(raceEngine.recordedStepTypes == ["tap"] && raceRuntime.screenSharePanelNotice == nil,
                   "late-completing prewarm does not retroactively trigger panel dismiss or notice")
        await raceRuntime.stop()
        try expect(raceEngine.disarms == 1, "ending call disarms the single adopted link once")
    }
}
#endif
