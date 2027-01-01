import Foundation
import Network
import NetworkExtension
import UserNotifications
import WidgetKit
import os

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private static let proxyConfigKey = "proxy.config.v1"
    private let queue = DispatchQueue(label: "mobile-desk.tunnel")
    private let packets = DispatchQueue(label: "mobile-desk.packets", qos: .userInitiated)
    private let goalPresenter: any MacGoalPresenting = NotificationMacGoalPresenter.system()
    private var generation = 0
    private var bridge: FlowBridge?
    private var backend = BackendState()
    private var engineRetry: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var lastPath: NWPath?
    private var applied = NetworkPlan()
    private var desired = NetworkPlan()
    private var applying = false
    private var session = ReflectionSession()
    private var scheduledExpiry: ContinuousClock.Instant?
    private var expiry: Task<Void, Never>?
    private var reflected: UInt64 = 0
    private var loginRequestedAt: ContinuousClock.Instant?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping @Sendable (Error?) -> Void) {
        let id = queue.sync {
            generation += 1
            disarm()
            session = ReflectionSession()
            loginRequestedAt = nil
            goalPresenter.clear()
            SharedWidgetStore.live().saveControlAgent(nil)
            return generation
        }
        let initial = NetworkPlan()
        setTunnelNetworkSettings(initial.settings()) { [self] error in
            if let error {
                completionHandler(error)
                return
            }
            queue.sync {
                guard id == generation else { return }
                applied = initial
                desired = initial
                backend = BackendState()
                reflected = 0
                loginRequestedAt = nil
                if !startEngine(id) {
                    scheduleEngineRetry(id)
                }
            }
            completionHandler(nil)
        }
    }

    private func scheduleEngineRetry(_ id: Int) {
        engineRetry?.cancel()
        engineRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await ContinuousClock().sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                let started: Bool = self.queue.sync {
                    guard self.generation == id else { return true }
                    guard self.bridge == nil else { return true }
                    return self.startEngine(id)
                }
                if started {
                    self.queue.async {
                        if self.generation == id { self.engineRetry = nil }
                    }
                    return
                }
            }
        }
    }

    private static func isInnerEligible(_ path: NWPath) -> Bool {
        path.usesInterfaceType(.wifi) || (path.status == .unsatisfied && !path.usesInterfaceType(.cellular))
    }

    private static func notifyReceived(_ file: TaildropFile) {
        let isKorean = Locale.preferredLanguages.first?.hasPrefix("ko") == true
        let request = ProxyNotificationRequest(
            id: file.id, kind: "taildrop", agentID: "", channelID: "",
            title: isKorean ? "파일을 받았습니다" : "File received",
            body: file.sender.isEmpty ? file.filename : "\(file.filename) · \(file.sender)"
        )
        DispatchQueue.global(qos: .utility).async {
            _ = deliverLocalNotification(request)
        }
    }

    private static func deliverLocalNotification(
        _ request: ProxyNotificationRequest
    ) -> FlowBridge.ProxyNotificationDeliveryResult {
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.body = request.body
        content.sound = .default
        content.userInfo = [
            "agent_id": request.agentID,
            "channel_id": request.channelID,
            "kind": request.kind,
            "notification_id": request.id,
        ]
        let identifier = request.id.isEmpty ? "mobileDesk.ext.\(UUID().uuidString)" : "mobileDesk.ext.\(request.id)"
        let notificationRequest = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        let semaphore = DispatchSemaphore(value: 0)
        let errorLock = OSAllocatedUnfairLock<String?>(initialState: nil)
        UNUserNotificationCenter.current().add(notificationRequest) { error in
            if let error {
                errorLock.withLock { $0 = error.localizedDescription }
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + .seconds(5)) == .timedOut {
            return .failed("notification_timeout")
        }
        if let message = errorLock.withLock({ $0 }) {
            return .failed(message)
        }
        return .delivered
    }

    private func startEngine(_ id: Int) -> Bool {
        let engine = FlowBridge(flow: packetFlow, state: { [weak self] state in
            self?.queue.async { [weak self] in
                guard let self, self.generation == id else { return }
                self.backend = state
                if !state.browseURL.isEmpty || state.state == "Running" {
                    self.loginRequestedAt = nil
                }
            }
        }, config: { [weak self] plan in
            self?.queue.async { [weak self] in
                guard let self, self.generation == id else { return }
                self.desired = plan
                if plan.subnetConflict { self.disarm() }
                self.applyNext(id)
            }
        }, notify: { request in
            if SharedWidgetStore.live().recordNotification(
                id: request.id, kind: request.kind, agentID: request.agentID, title: request.title
            ) {
                WidgetCenter.shared.reloadAllTimelines()
            }
            return Self.deliverLocalNotification(request)
        }, goal: { [goalPresenter] event in
            SharedWidgetStore.live().saveControlAgent(event.agent.isEmpty ? nil : .init(name: event.agent, turn: event.turn))
            return goalPresenter.apply(event)
        }, file: { file in
            Self.notifyReceived(file)
        })
        guard engine.start(taildropDirectory: TaildropStaging.prepare()) else { return false }
        bridge = engine
        if case .found(let data) = TailscaleKeychainStore.read(key: Self.proxyConfigKey),
           let savedConfig = try? JSONDecoder().decode(TunnelProxyConfiguration.self, from: data) {
            _ = engine.configureProxy(savedConfig)
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.generation == id else { return }
            let previous = self.lastPath
            self.lastPath = path
            engine.setProxyInnerEligible(Self.isInnerEligible(path))
            guard path.status == .satisfied else { return }
            guard let previous else { return }
            if previous.status != .satisfied || path.usesInterfaceType(.wifi) != previous.usesInterfaceType(.wifi) {
                RouteEngineLinkChange()
                self.applyNext(id)
            }
        }
        self.monitor = monitor
        monitor.start(queue: queue)
        read(engine)
        return true
    }

    private func applyNext(_ id: Int) {
        guard !applying, desired != applied else { return }
        let plan = desired
        applying = true
        setTunnelNetworkSettings(plan.settings()) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.generation == id else { return }
                self.applying = false
                if error == nil {
                    self.applied = plan
                }
                if plan != self.desired { self.applyNext(id) }
            }
        }
    }

    private func disarm() {
        session.invalidate()
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        let next = session.reflection?.nextExpiry
        guard next != scheduledExpiry else { return }
        expiry?.cancel()
        expiry = nil
        scheduledExpiry = next
        guard let next else { return }
        let id = generation
        expiry = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: next) } catch { return }
            self?.queue.async { [weak self] in
                guard let self, self.generation == id, self.scheduledExpiry == next else { return }
                self.expiry = nil
                self.scheduledExpiry = nil
                self.session.expire(now: .now)
                self.scheduleExpiry()
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.sync {
            generation += 1
            disarm()
            engineRetry?.cancel()
            engineRetry = nil
            monitor?.cancel()
            monitor = nil
            lastPath = nil
            bridge?.stop()
            bridge = nil
            goalPresenter.clear()
            SharedWidgetStore.live().saveControlAgent(nil)
            applying = false
            loginRequestedAt = nil
            backend = BackendState(state: "Stopped")
        }
        completionHandler()
    }

    private var ready: Bool {
        NetworkPlan.isLocalReady(bridgeActive: bridge != nil, desired: desired, applied: applied)
    }

    private struct MessageReply: @unchecked Sendable {
        let handler: ((Data?) -> Void)?
        func send(_ reply: TunnelReply) {
            handler?(try? JSONEncoder().encode(reply))
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let finish = MessageReply(handler: completionHandler)
        guard let command = try? JSONDecoder().decode(TunnelCommand.self, from: messageData) else {
            finish.send(.rejected(.invalidGrant))
            return
        }
        if case .logout = command {
            let (activeBridge, id): (FlowBridge?, Int) = queue.sync { (bridge, generation) }
            guard let activeBridge else {
                finish.send(.rejected(.unavailable))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let outcome = activeBridge.logout()
                self?.queue.async { [weak self] in
                    switch outcome {
                    case .serverConfirmed, .localOnly:
                        if let self, self.generation == id {
                            self.loginRequestedAt = nil
                            self.backend.browseURL = ""
                            self.backend.tailscaleIPs = []
                            self.backend.peers = 0
                            self.backend.peerList = []
                            self.backend.selfName = ""
                            if self.backend.state == "Running" {
                                self.backend.state = "NeedsLogin"
                            }
                        }
                        finish.send(.loggedOut(serverConfirmed: outcome == .serverConfirmed))
                    case .failed:
                        finish.send(.rejected(.unavailable))
                    }
                }
            }
            return
        }
        if case .openProxyInner(let candidatePorts) = command {
            let activeBridge: FlowBridge? = queue.sync { bridge }
            guard let activeBridge else {
                finish.send(.rejected(.unavailable))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                guard activeBridge.openProxyInner(candidatePorts: candidatePorts),
                      let status = activeBridge.proxyStatus() else {
                    finish.send(.rejected(.unavailable))
                    return
                }
                finish.send(.proxyInnerOpened(status))
            }
            return
        }
        switch command {
        case .setTaildropEnabled(let enabled):
            let activeBridge: FlowBridge? = queue.sync { bridge }
            guard let activeBridge else {
                finish.send(.rejected(.unavailable))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                guard activeBridge.setTaildropEnabled(enabled),
                      let status = activeBridge.taildropStatus() else {
                    finish.send(.rejected(.unavailable))
                    return
                }
                finish.send(.taildrop(status))
            }
            return
        case .listReceivedFiles:
            let activeBridge: FlowBridge? = queue.sync { bridge }
            guard let activeBridge else {
                finish.send(.rejected(.unavailable))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                guard let status = activeBridge.taildropStatus() else {
                    finish.send(.rejected(.unavailable))
                    return
                }
                finish.send(.taildrop(status))
            }
            return
        case .clearReceivedFile(let id):
            let activeBridge: FlowBridge? = queue.sync { bridge }
            guard let activeBridge else {
                finish.send(.rejected(.unavailable))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                guard activeBridge.clearReceivedFile(id: id),
                      let status = activeBridge.taildropStatus() else {
                    finish.send(.rejected(.unavailable))
                    return
                }
                finish.send(.taildrop(status))
            }
            return
        default:
            break
        }
        let reply: TunnelReply = queue.sync { handle(command) }
        finish.send(reply)
    }

    private func handle(_ command: TunnelCommand) -> TunnelReply {
        let now = ContinuousClock.now
        session.expire(now: now)
        defer { scheduleExpiry() }
        let routeError: TunnelRejection? = desired.subnetConflict ? .subnetConflict : (ready ? nil : .unavailable)
        switch command {
        case .capabilities:
            return .capabilities(session.capabilities)
        case .reflection(let request):
            return .reflection(session.handle(request, now: now, routeError: routeError))
        case .setMacControlPaused(let paused):
            guard bridge?.setMacControlPaused(paused) == true else { return .rejected(.unavailable) }
            return .macControlUpdated
        case .stopMacControl(let turn):
            guard let stopped = bridge?.stopMacControl(turn: turn) else { return .rejected(.unavailable) }
            return .macControlStopped(stopped)
        case .setCallActive(let active):
            guard bridge?.setCallActive(active) == true else { return .rejected(.unavailable) }
            return .callStateUpdated
        case .setActivityPushTokens(let tokens):
            guard bridge?.setActivityPushTokens(tokens) == true else { return .rejected(.unavailable) }
            return .activityPushTokensUpdated
        case .status:
            guard let bridge else { return .rejected(.unavailable) }
            if let fresh = bridge.backendState() {
                backend = fresh
            }
            let memory = TunnelMemory.read()
            let traffic = bridge.traffic
            return .status(TunnelStatus(
                state: backend.state, selfName: backend.selfName,
                tailscaleIPs: backend.tailscaleIPs, peers: backend.peers,
                peerList: backend.peerList,
                ready: ready, armed: session.reflection != nil, subnetConflict: desired.subnetConflict,
                txPackets: traffic.tx, rxPackets: traffic.rx, reflectedPackets: reflected,
                footprint: memory.footprint, peakFootprint: memory.peak
            ))
        case .loginURL:
            guard let bridge else { return .loginURL(nil) }
            if backend.canRequestLogin {
                let shouldRequest = loginRequestedAt.map { now >= $0 + .seconds(15) } ?? true
                if shouldRequest && bridge.startLogin() {
                    loginRequestedAt = now
                }
            }
            guard let url = URL(string: backend.browseURL), url.scheme == "https",
                  url.host == "login.tailscale.com" else { return .loginURL(nil) }
            return .loginURL(url)
        case .logout:
            return .loggedOut(serverConfirmed: false)
        case .configureProxy(let configuration):
            guard let bridge else { return .rejected(.unavailable) }
            guard !configuration.trustData.isEmpty,
                  let encoded = try? JSONEncoder().encode(configuration),
                  TailscaleKeychainStore.write(key: Self.proxyConfigKey, data: encoded) else {
                return .rejected(.invalidGrant)
            }
            guard bridge.configureProxy(configuration) else {
                _ = TailscaleKeychainStore.delete(key: Self.proxyConfigKey)
                return .rejected(.invalidGrant)
            }
            if let path = lastPath {
                bridge.setProxyInnerEligible(Self.isInnerEligible(path))
            }
            return .proxyConfigured
        case .openProxyInner:
            return .rejected(.unavailable)
        case .proxyStatus:
            guard let bridge, let status = bridge.proxyStatus() else { return .rejected(.unavailable) }
            return .proxyStatus(status)
        case .clearProxy:
            _ = TailscaleKeychainStore.delete(key: Self.proxyConfigKey)
            bridge?.clearProxy()
            return .proxyCleared
        case .authorizeMacPeer(let peerIP, _):
            guard let bridge else { return .rejected(.unavailable) }
            guard TunnelProxyConfiguration.isValidIPAddress(peerIP),
                  let expiresAt = bridge.authorizeMacPeer(ip: peerIP) else {
                return .rejected(.invalidGrant)
            }
            return .macPeerAuthorized(expiresAtEpoch: expiresAt)
        case .revokeMacPeer(let peerIP):
            guard let bridge else { return .rejected(.unavailable) }
            guard TunnelProxyConfiguration.isValidIPAddress(peerIP),
                  bridge.revokeMacPeer(ip: peerIP) else {
                return .rejected(.invalidGrant)
            }
            return .macPeerRevoked
        case .issueLocalAttach:
            if let routeError { return .rejected(routeError) }
            guard let credential = bridge?.issueLocalAttach() else { return .rejected(.unavailable) }
            return .localAttachIssued(credential)
        case .setTaildropEnabled, .listReceivedFiles, .clearReceivedFile:
            return .rejected(.unavailable)
        }
    }

    private func read(_ engine: FlowBridge) {
        packetFlow.readPackets { [weak self, weak engine] batch, protocols in
            guard let self, let engine else { return }
            self.queue.async {
                guard self.bridge === engine else { return }
                let window = self.session.reflection
                self.packets.async {
                    for (packet, family) in zip(batch, protocols) {
                        self.route(packet, family: family.int32Value, engine: engine, window: window)
                    }
                    self.queue.async {
                        if self.bridge === engine { self.read(engine) }
                    }
                }
            }
        }
    }

    private func route(_ packet: Data, family: Int32, engine: FlowBridge, window: Reflection?) {
        switch Reflection.route(packet, family: family) {
        case .drop:
            return
        case .remote:
            engine.push(packet, family: family)
        case .local:
            if let prepared = window?.prepare(packet, now: .now) {
                queue.sync {
                    guard bridge === engine else { return }
                    if session.commit(prepared, now: .now, write: { response in
                        self.packetFlow.writePackets([response], withProtocols: [NSNumber(value: AF_INET)])
                    }) {
                        reflected += 1
                    }
                }
                return
            }
            _ = engine.pushLocal(packet)
        }
    }
}
