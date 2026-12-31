import Foundation
#if canImport(dnssd)
import dnssd
#endif

enum ControlPairingError: Error {
    case discoveryUnavailable, discoveryEmpty, identityUnverified, provisionalSpoofRejected
}

@MainActor
final class ControlConnectionTrust {
    let record: ControlTrustStore.Record
    private let store: ControlTrustStore
    private var promotionError: Error?

    init(record: ControlTrustStore.Record, store: ControlTrustStore) {
        self.record = record
        self.store = store
    }

    func authenticatedFollowUp() throws {
        guard !record.m2Verified else { return }
        do {
            try store.promoteM2Verified(matching: record)
        } catch {
            promotionError = error
            throw error
        }
    }

    func checkRejection(_ reason: ControlBlockReason) throws {
        if let promotionError { throw promotionError }
        if reason == .identityMismatch || reason == .trustRejected,
           try store.delete(ifProvisional: record) {
            throw ControlPairingError.provisionalSpoofRejected
        }
    }
}

extension ControlEngineSocket {
    static func controlSeed(bind: Bind = ControlEngineSocket.bound) throws -> (socket: Self, ports: TunnelPorts) {
        let endpoint = try ControlRouteEndpoint(port: 49152)
        let socket = try bind(endpoint)
        do {
            let local = try socket.localAddress()
            let ports = TunnelPorts(client: local.port, service: endpoint.port)
            guard local.ip == NetworkPlan.local, ports.isValid else { throw ControlRouteError.invalidGrant }
            return (socket, ports)
        } catch {
            socket.closeSocket()
            throw error
        }
    }
}

struct ControlPairingSession: Sendable {
    let generation = UUID()
    let grant: UUID
    let deadline: ContinuousClock.Instant

    func transport(
        panel: ControlEngineWireTransport.Panel, channel: TunnelIPC, trust: ControlConnectionTrust,
        engine: ControlEngineBridge = .linked, bind: @escaping ControlEngineSocket.Bind = ControlEngineSocket.bound
    ) -> ControlEngineWireTransport {
        ControlEngineWireTransport(connectionGeneration: generation, grantID: grant,
                                   expiresAt: deadline, panel: panel, engine: engine, bind: bind) { action, id in
            if case .selectFollowUp = action { try await trust.authenticatedFollowUp() }
            try await channel.reflect(action, grantID: id)
        }
    }
}

#if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
import Darwin
import Network
import UIKit

private typealias PairingStatus = ControlEngineBridge.Status

func pairingTimeRemaining(_ deadline: ContinuousClock.Instant) throws -> UInt64 {
    try Task.checkCancellation()
    let duration = ContinuousClock.now.duration(to: deadline)
    guard duration > .zero else { throw PairingStatus.expired }
    let parts = duration.components
    return UInt64(parts.seconds) * 1_000_000_000 + UInt64(parts.attoseconds / 1_000_000_000)
}

private final class PairingCallbacks: Sendable {
    enum Signal: Sendable {
        case invalid
        case finished(Result<Data, PairingStatus>)
    }

    let events = AsyncStream<Signal>.makeStream()
    let id: UUID
    let enrolling: Bool
    let callbacks = DispatchGroup()

    init(id: UUID, enrolling: Bool) {
        self.id = id
        self.enrolling = enrolling
    }

    func event(_ event: md_control_event?) {
        guard enrolling, let event, UUID(uuid: event.operation_id.bytes) == id,
              event.kind == MD_CONTROL_EVENT_SETUP_CODE, event.reserved == 0 else {
            events.continuation.yield(.invalid)
            return
        }
    }

    func result(_ value: md_control_completion?) -> Result<Data, PairingStatus> {
        guard let value, UUID(uuid: value.operation_id.bytes) == id,
              withUnsafeBytes(of: value.step_id, { $0.allSatisfy { $0 == 0 } }),
              value.delivery == MD_CONTROL_NOT_SENT, value.accepted_count == 0,
              let status = PairingStatus(rawValue: value.status) else { return .failure(.internalError) }
        guard status == .ok else { return .failure(status) }
        guard value.stage == MD_CONTROL_STAGE_NONE else { return .failure(.protocolError) }
        if !enrolling {
            return value.result.length == 0 ? .success(Data()) : .failure(.protocolError)
        }
        guard (1...65535).contains(value.result.length), let bytes = value.result.data else {
            return .failure(.protocolError)
        }
        return .success(Data(bytes: bytes, count: value.result.length))
    }
}

@MainActor
final class ControlPairingOperation {
    private var handle: OpaquePointer?

    func run(fd: Int32, deadline: ContinuousClock.Instant,
             binding: (generation: UUID, grant: UUID)? = nil,
             offer: (id: UUID, input: Data)? = nil) async throws -> Data {
        var transferred = false
        defer { if !transferred { _ = close(fd) } }
        guard ControlEngineBridge.linked.supported else { throw PairingStatus.unsupported }
        let callbacks = PairingCallbacks(id: offer?.id ?? UUID(), enrolling: offer != nil)
        var request = md_control_request()
        request.abi_version = ControlEngineBridge.abiVersion
        request.struct_size = UInt32(MemoryLayout<md_control_request>.size)
        request.kind = UInt32(offer == nil ? MD_CONTROL_IDENTIFY : MD_CONTROL_ENROLL)
        request.operation_id = md_control_uuid(bytes: callbacks.id.uuid)
        if offer == nil, let binding {
            request.connection_generation = md_control_uuid(bytes: binding.generation.uuid)
            request.grant_id = md_control_uuid(bytes: binding.grant.uuid)
        }
        request.socket_fd = fd
        request.remaining_ns = try pairingTimeRemaining(deadline)
        let status = (offer?.input ?? Data()).withUnsafeBytes { bytes in
            request.input = md_control_bytes(data: bytes.bindMemory(to: UInt8.self).baseAddress, length: bytes.count)
            return md_control_start(&request, { @Sendable context, event in
                guard let context else { return }
                Unmanaged<PairingCallbacks>.fromOpaque(context).takeUnretainedValue().event(event?.pointee)
            }, { @Sendable context, completion in
                guard let context else { return }
                let box = Unmanaged<PairingCallbacks>.fromOpaque(context).takeUnretainedValue()
                box.callbacks.enter()
                defer { box.callbacks.leave() }
                box.events.continuation.yield(.finished(box.result(completion?.pointee)))
                box.events.continuation.finish()
            }, Unmanaged.passUnretained(callbacks).toOpaque(), &handle)
        }
        guard status == MD_CONTROL_OK else { throw PairingStatus(rawValue: status) ?? .internalError }
        transferred = true
        guard let handle else { throw PairingStatus.internalError }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            md_control_cancel(self.handle)
        }
        let result = await withTaskCancellationHandler {
            await Task { @MainActor in
                var valid = true
                for await event in callbacks.events.stream {
                    switch event {
                    case .finished(let result):
                        return valid ? result : .failure(PairingStatus.protocolError)
                    case .invalid:
                        valid = false
                        md_control_cancel(handle)
                    }
                }
                return Result<Data, PairingStatus>.failure(.internalError)
            }.value
        } onCancel: {
            Task { @MainActor in md_control_cancel(self.handle) }
        }
        timer.cancel()
        self.handle = nil
        await withCheckedContinuation { done in
            callbacks.callbacks.notify(queue: .main) { done.resume() }
        }
        withExtendedLifetime(callbacks) { md_control_release(handle) }
        _ = try pairingTimeRemaining(deadline)
        return try result.get()
    }
}

@MainActor
private final class EnrollmentRelay {
    private var port: NWEndpoint.Port?
    private var engine: NWConnection?
    private var failed = false
    private var drained = false

    private func connect(_ fd: Int32, to port: NWEndpoint.Port) throws -> NWEndpoint.Port {
        var enabled: Int32 = 1
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw PairingStatus.transportError
        }
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.rawValue.bigEndian
        let connected = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                (Darwin.connect(fd, $0, size) == 0 || errno == EINPROGRESS) && getsockname(fd, $0, &size) == 0
            }
        }
        guard connected, address.sin_port != 0, let source = NWEndpoint.Port(rawValue: address.sin_port.bigEndian)
        else { throw PairingStatus.transportError }
        return source
    }

    func open(until deadline: ContinuousClock.Instant) async throws -> (Int32, NWConnection) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        var listenerReady = false
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: listenerReady = true
                case .failed, .waiting: self?.failed = true
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.engine == nil, case .hostPort(_, let source) = connection.endpoint,
                      source == self.port else { return connection.cancel() }
                self.engine = connection
            }
        }
        listener.start(queue: .main)
        defer {
            port = nil
            listener.cancel()
            engine?.cancel()
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PairingStatus.transportError }
        do {
            while !failed {
                _ = try pairingTimeRemaining(deadline)
                if listenerReady, port == nil, let destination = listener.port, destination != .any {
                    port = try connect(fd, to: destination)
                }
                if let engine {
                    self.engine = nil
                    engine.start(queue: .main)
                    return (fd, engine)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw PairingStatus.transportError
        } catch {
            _ = close(fd)
            throw error
        }
    }

    func forward(from source: NWConnection, to destination: NWConnection, outbound: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard error == nil else {
                destination.cancel()
                MainActor.assumeIsolated { self?.failed = true }
                return
            }
            destination.send(content: data, contentContext: done ? .finalMessage : .defaultMessage,
                             completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if error != nil {
                        self.failed = true
                        source.cancel()
                        destination.cancel()
                    } else if !done {
                        self.forward(from: source, to: destination, outbound: outbound)
                    } else if outbound {
                        self.drained = true
                    }
                }
            })
        }
    }

    func drain(until deadline: ContinuousClock.Instant) async throws {
        while !drained {
            guard !failed else { throw PairingStatus.transportError }
            _ = try pairingTimeRemaining(deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

extension ControlPairingOperation {
    func enroll(_ connection: NWConnection, deadline: ContinuousClock.Instant,
                offer: (id: UUID, input: Data)) async throws -> Data {
        let relay = EnrollmentRelay()
        let (fd, engine) = try await relay.open(until: deadline)
        defer { engine.cancel() }
        relay.forward(from: connection, to: engine, outbound: false)
        relay.forward(from: engine, to: connection, outbound: true)
        let result = try await run(fd: fd, deadline: deadline, offer: offer)
        try await relay.drain(until: deadline)
        return result
    }
}

extension ControlEngineWireTransport.Panel {
    private static let cachedWidthKey = "mobile_desk_last_panel_width"
    private static let cachedHeightKey = "mobile_desk_last_panel_height"
    private static let cachedRotationKey = "mobile_desk_last_panel_rotation"

    @MainActor
    static func current(in scene: UIWindowScene) -> Self? {
        let orientation: UIInterfaceOrientation
        if #available(iOS 26.0, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
        else { orientation = scene.interfaceOrientation }
        let rotation: Int
        switch orientation {
        case .portrait: rotation = 0
        case .landscapeLeft: rotation = 90
        case .portraitUpsideDown: rotation = 180
        case .landscapeRight: rotation = 270
        default: return nil
        }
        let size = scene.screen.nativeBounds.size
        let panel = Self(width: Int(size.width), height: Int(size.height), rotation: rotation)
        if panel.width > 0 && panel.height > 0 {
            UserDefaults.standard.set(panel.width, forKey: cachedWidthKey)
            UserDefaults.standard.set(panel.height, forKey: cachedHeightKey)
            UserDefaults.standard.set(panel.rotation, forKey: cachedRotationKey)
        }
        return panel
    }

    @MainActor
    static func currentOrFallback() -> Self? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
           let panel = current(in: scene) {
            return panel
        }
        let savedWidth = UserDefaults.standard.integer(forKey: cachedWidthKey)
        let savedHeight = UserDefaults.standard.integer(forKey: cachedHeightKey)
        if savedWidth > 0 && savedHeight > 0 {
            let savedRotation = UserDefaults.standard.integer(forKey: cachedRotationKey)
            let rotation = [0, 90, 180, 270].contains(savedRotation) ? savedRotation : 0
            return Self(width: savedWidth, height: savedHeight, rotation: rotation)
        }
        let fallbackSize = UIScreen.main.nativeBounds.size
        let width = Int(fallbackSize.width)
        let height = Int(fallbackSize.height)
        guard width > 0 && height > 0 else { return nil }
        return Self(width: width, height: height, rotation: 0)
    }
}

extension ControlPairingSession {
    @MainActor
    func primaryPort(ipc: TunnelIPC) async throws -> UInt16 {
        let discovery = UUID()
        let limit = min(deadline, .now + .seconds(30))
        try await ipc.reflect(.beginDiscovery(discoveryID: discovery, deadline: limit), grantID: grant)
        do {
            let bootNow = Int((Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime).rounded())
            let savedBoot = UserDefaults.standard.integer(forKey: "mobile_desk_last_primary_boot")
            let saved = UInt16(exactly: UserDefaults.standard.integer(forKey: "mobile_desk_last_primary_port"))
            if let saved, ControlRouteEndpoint.isServicePort(saved), abs(bootNow - savedBoot) <= 5 {
                if let hit = try? await identify([saved], ipc: ipc, discovery: discovery,
                                                 until: limit, reserveDefault: false) {
                    return hit
                }
            }
            let ports = try await PairingDiscovery.candidates()
            let selected = try await identify(ports, ipc: ipc, discovery: discovery, until: limit, reserveDefault: true)
            UserDefaults.standard.set(Int(selected), forKey: "mobile_desk_last_primary_port")
            UserDefaults.standard.set(bootNow, forKey: "mobile_desk_last_primary_boot")
            return selected
        } catch {
            try? await ipc.reflect(.endDiscovery(discoveryID: discovery), grantID: grant)
            throw error
        }
    }

    @MainActor
    private func identify(_ candidates: [UInt16], ipc: TunnelIPC, discovery: UUID,
                          until limit: ContinuousClock.Instant, reserveDefault: Bool = true) async throws -> UInt16 {
        var selected: UInt16?
        var connected = false
        for port in candidates {
            _ = try pairingTimeRemaining(limit)
            let candidateLimit = (!reserveDefault || port == 49152) ? limit : limit - .seconds(5)
            guard ContinuousClock.now < candidateLimit else { continue }
            let connectBy = min(candidateLimit, .now + .seconds(1))
            let socket = try ControlEngineSocket.bound(to: ControlRouteEndpoint(port: port))
            var handedOff = false
            defer { if !handedOff { socket.closeSocket() } }
            let local = try socket.localAddress()
            let pair = TunnelPorts(client: local.port, service: port)
            guard local.ip == NetworkPlan.local, pair.isValid else { throw PairingStatus.blocked }
            try await ipc.reflect(.registerCandidate(discoveryID: discovery, ports: pair), grantID: grant)
            var identified = false
            do {
                try await socket.establish(connectBy)
                guard try socket.localAddress() == local else { throw PairingStatus.blocked }
                connected = true
                handedOff = true
                _ = try await ControlPairingOperation().run(fd: socket.fd, deadline: min(candidateLimit, .now + .seconds(3)),
                                                            binding: (generation, grant))
                identified = true
            } catch LocalControlSocketError.connectFailed {
            } catch LocalControlSocketError.timeout {
            } catch PairingStatus.protocolError {
            } catch PairingStatus.transportError {
            } catch PairingStatus.expired {}
            try await ipc.reflect(.retireCandidate(discoveryID: discovery, ports: pair), grantID: grant)
            if identified {
                guard selected == nil else { throw PairingStatus.identityUnverified }
                selected = port
            }
        }
        _ = try pairingTimeRemaining(limit)
        guard let selected else { throw connected ? ControlPairingError.identityUnverified : ControlPairingError.discoveryEmpty }
        try await ipc.reflect(.endDiscovery(discoveryID: discovery), grantID: grant)
        return selected
    }
}

private final class PairingDiscovery {
    private static let candidateLimit = 6
    private let loopback = if_nametoindex("lo0")
    private var services: [DNSServiceRef] = []
    private var remainingPreferred = candidateLimit
    private var remainingSecondary = candidateLimit
    private var preferred = Set<UInt16>()
    private var secondary = Set<UInt16>()
    private var browseFailed = false

    private func isLoopback(_ interface: UInt32) -> Bool {
        loopback != 0 && interface == loopback
    }

    private var ports: [UInt16] {
        var ordered = Array(preferred.sorted().prefix(Self.candidateLimit))
        ordered += secondary.subtracting(ordered).sorted().prefix(Self.candidateLimit)
        ordered.append(49152)
        return ordered
    }

    private func schedule(_ service: DNSServiceRef?, _ status: DNSServiceErrorType) -> Bool {
        guard status == 0, let service else { return false }
        guard DNSServiceSetDispatchQueue(service, .main) == 0 else {
            DNSServiceRefDeallocate(service)
            return false
        }
        services.append(service)
        return true
    }

    private func resolve(name: UnsafePointer<CChar>, type: UnsafePointer<CChar>,
                         domain: UnsafePointer<CChar>, interface: UInt32) {
        let local = isLoopback(interface)
        guard (local ? remainingPreferred : remainingSecondary) > 0 else { return }
        var resolver: DNSServiceRef?
        let status = DNSServiceResolve(&resolver, 0, interface, name, type, domain, {
            _, _, interface, error, _, _, rawPort, _, _, context in
            guard error == 0, let context else { return }
            let port = UInt16(bigEndian: rawPort)
            guard port != 49152, ControlRouteEndpoint.isServicePort(port) else { return }
            let search = Unmanaged<PairingDiscovery>.fromOpaque(context).takeUnretainedValue()
            if search.isLoopback(interface) { search.preferred.insert(port) }
            else { search.secondary.insert(port) }
        }, Unmanaged.passUnretained(self).toOpaque())
        if schedule(resolver, status) {
            if local { remainingPreferred -= 1 }
            else { remainingSecondary -= 1 }
        }
    }

    @MainActor
    static func candidates() async throws -> [UInt16] {
        let search = PairingDiscovery()
        defer { for service in search.services { DNSServiceRefDeallocate(service) } }
        var browser: DNSServiceRef?
        let status = DNSServiceBrowse(&browser, 0, 0, "_remotepairing._tcp.", "local.", {
            _, flags, interface, error, name, type, domain, context in
            guard let context else { return }
            let search = Unmanaged<PairingDiscovery>.fromOpaque(context).takeUnretainedValue()
            guard error == 0, let name, let type, let domain else {
                search.browseFailed = true
                return
            }
            if flags & UInt32(kDNSServiceFlagsAdd) != 0 {
                search.resolve(name: name, type: type, domain: domain, interface: interface)
            }
        }, Unmanaged.passUnretained(search).toOpaque())
        guard search.schedule(browser, status) else { throw ControlPairingError.discoveryUnavailable }
        try await Task.sleep(for: .seconds(2))
        guard !search.browseFailed else { throw ControlPairingError.discoveryUnavailable }
        return search.ports
    }
}
#endif
