import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private let emptyControlID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

enum UnifiedControlTunnel {
    static let defaultsKey = "unifiedControlTunnel"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return true }
        return defaults.bool(forKey: defaultsKey)
    }
}

struct ControlEngineBridge: Sendable {
    static let abiVersion: UInt32 = 1

    enum Kind: UInt32, Sendable {
        case connect = 3, runStep = 5, close = 6
        #if !CONTROL_ENGINE_BRIDGE_CHECK
        case observe = 4
        #endif
    }

    enum Status: Int32, Error {
        case ok, invalidRequest, unsupported, blocked, cancelled, expired, transportError
        case trustRejected, identityUnverified, identityMismatch, protocolError, internalError
        case textUnconfirmed, nameNotUnique

        var reason: ControlBlockReason {
            switch self {
            case .invalidRequest: .invalidRequest
            case .unsupported: .unsupported
            case .blocked: .notArmed
            case .cancelled: .cancelled
            case .expired: .expired
            case .trustRejected: .trustRejected
            case .identityUnverified: .identityUnverified
            case .identityMismatch: .identityMismatch
            case .textUnconfirmed: .textUnconfirmed
            case .nameNotUnique: .nameNotUnique
            default: .driverFailed
            }
        }
    }

    struct Request: Sendable {
        let operationID = UUID()
        let kind: Kind
        let connectionGeneration: UUID
        let grantID: UUID
        let stepID: UUID
        let screenRevision: UInt64
        let deadline: ContinuousClock.Instant
        let input: Data
        var attachesToRelay = false

        var nativeKind: UInt32 { attachesToRelay ? 7 : kind.rawValue }

        var remainingNS: UInt64 {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return 0 }
            let parts = remaining.components
            let (seconds, overflow) = UInt64(parts.seconds).multipliedReportingOverflow(by: 1_000_000_000)
            let (total, carry) = seconds.addingReportingOverflow(UInt64(parts.attoseconds / 1_000_000_000))
            return overflow || carry ? .max : total
        }
    }

    struct Completion: Sendable {
        let operationID: UUID
        let stepID: UUID
        let status: Status?
        let delivery: ControlDeliveryOutcome?
        let acceptedCount: UInt32
        var stage: UInt32 = 0
        var errorDetail: String? = nil
        var payload = Data()

        func result(for request: Request, stopped: ControlBlockReason?) -> ControlStepDelivery {
            func deliveryResult(_ outcome: ControlDeliveryOutcome, _ reason: ControlBlockReason?) -> ControlStepDelivery {
                .init(stepID: request.stepID, outcome: outcome, reason: reason,
                      detail: outcome == .accepted || outcome == .submitted ? nil : errorDetail)
            }
            let uncertain = request.kind == .runStep
                ? deliveryResult(.uncertain, stopped ?? .deliveryUncertain)
                : deliveryResult(.notSent, stopped ?? .driverFailed)
            guard operationID == request.operationID, stepID == request.stepID, stage <= 8,
                  let status, let delivery, acceptedCount == (delivery == .accepted ? 1 : 0),
                  status != .ok || stage == 0 else { return uncertain }
            switch delivery {
            case .accepted, .submitted:
                guard request.kind == .runStep, status == .ok, stopped == nil else { return uncertain }
                return deliveryResult(delivery, nil)
            case .uncertain:
                return uncertain
            case .failed:
                return deliveryResult(.failed, stopped ?? status.reason)
            case .notSent:
                if status == .ok && request.kind == .runStep { return uncertain }
                return deliveryResult(.notSent, stopped ?? (status == .ok ? nil : status.reason))
            }
        }
    }

    enum Signal: Sendable {
        case followUp(operationID: UUID, generation: UUID, port: UInt16)
        case invalid
        case completed(Completion)
    }

    struct Handle: Sendable {
        let supply: @Sendable (UUID, UInt16, Int32) -> Status
        let cancel: @Sendable () -> Void
        let release: @Sendable () async -> Void
    }

    typealias Callback = @Sendable (Signal) -> Void
    let version: UInt32?
    let start: @Sendable (Request, Int32, Data, @escaping Callback) -> Result<Handle, Status>

    var supported: Bool { version == Self.abiVersion }

    #if MOBILE_DESK_CONTROL_ENGINE
    static func deliveryOutcome(_ value: md_control_delivery) -> ControlDeliveryOutcome? {
        switch Int(value) {
        case MD_CONTROL_NOT_SENT: .notSent
        case MD_CONTROL_ACCEPTED: .accepted
        case MD_CONTROL_SUBMITTED: .submitted
        case MD_CONTROL_FAILED: .failed
        case MD_CONTROL_UNCERTAIN: .uncertain
        default: nil
        }
    }

    static let linked = ControlEngineBridge(
        version: validLayout && MD_CONTROL_ABI_VERSION == abiVersion ? md_control_abi_version() : nil,
        start: startNative
    )
    #else
    static let linked = ControlEngineBridge(version: nil) { _, _, _, _ in .failure(.unsupported) }
    #endif
}

#if MOBILE_DESK_CONTROL_ENGINE
private extension ControlEngineBridge {
    static var validLayout: Bool {
        typealias R = md_control_request
        typealias E = md_control_event
        typealias C = md_control_completion
        return MemoryLayout<R>.size == 128 && MemoryLayout<E>.size == 56 && MemoryLayout<C>.size == 64 &&
            [\R.abi_version, \R.struct_size, \R.kind, \R.socket_fd, \R.operation_id, \R.connection_generation,
             \R.grant_id, \R.step_id, \R.screen_revision, \R.remaining_ns, \R.trust_record, \R.input]
                .map { MemoryLayout<R>.offset(of: $0) } == [0, 4, 8, 12, 16, 32, 48, 64, 80, 88, 96, 112] &&
            [\E.kind, \E.service_port, \E.reserved, \E.operation_id, \E.authentication_generation, \E.payload]
                .map { MemoryLayout<E>.offset(of: $0) } == [0, 4, 6, 8, 24, 40] &&
            [\C.status, \C.delivery, \C.stage, \C.accepted_count, \C.operation_id, \C.step_id, \C.result]
                .map { MemoryLayout<C>.offset(of: $0) } == [0, 4, 8, 12, 16, 32, 48]
    }

    final class Context: Sendable {
        let callback: Callback
        let completionCallback = DispatchGroup()
        init(_ callback: @escaping Callback) { self.callback = callback }
    }

    struct NativeHandle: @unchecked Sendable {
        let pointer: OpaquePointer
        let context: Context
    }

    static func startNative(
        _ request: Request, _ fd: Int32, _ trustRecord: Data, _ callback: @escaping Callback
    ) -> Result<Handle, Status> {
        guard linked.supported else { return .failure(.unsupported) }
        let context = Context(callback)
        var operation: OpaquePointer?
        var raw = md_control_request()
        raw.abi_version = abiVersion
        raw.struct_size = UInt32(MemoryLayout<md_control_request>.size)
        raw.kind = request.nativeKind
        raw.socket_fd = fd
        raw.operation_id = md_control_uuid(bytes: request.operationID.uuid)
        raw.connection_generation = md_control_uuid(bytes: request.connectionGeneration.uuid)
        raw.grant_id = md_control_uuid(bytes: request.grantID.uuid)
        raw.step_id = md_control_uuid(bytes: request.stepID.uuid)
        raw.screen_revision = request.screenRevision
        let code = trustRecord.withUnsafeBytes { trust in
            request.input.withUnsafeBytes { input -> Int32 in
                raw.trust_record = md_control_bytes(data: trust.bindMemory(to: UInt8.self).baseAddress, length: trust.count)
                raw.input = md_control_bytes(data: input.bindMemory(to: UInt8.self).baseAddress, length: input.count)
                raw.remaining_ns = request.remainingNS
                guard raw.remaining_ns > 0 else { return Status.expired.rawValue }
                return md_control_start(&raw, { pointer, event in
                    guard let pointer else { return }
                    let box = Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue()
                    guard let event = event?.pointee, event.reserved == 0,
                          event.kind == MD_CONTROL_EVENT_FOLLOW_UP_PORT else {
                        box.callback(.invalid)
                        return
                    }
                    box.callback(.followUp(operationID: UUID(uuid: event.operation_id.bytes),
                                           generation: UUID(uuid: event.authentication_generation.bytes),
                                           port: event.service_port))
                }, { pointer, completion in
                    guard let pointer else { return }
                    let box = Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue()
                    box.completionCallback.enter()
                    defer { box.completionCallback.leave() }
                    guard let value = completion?.pointee else {
                        box.callback(.completed(.init(operationID: emptyControlID, stepID: emptyControlID,
                                                      status: nil, delivery: nil, acceptedCount: 0)))
                        return
                    }
                    let payload: Data
                    if value.result.length > 0, let raw = value.result.data {
                        payload = Data(bytes: raw, count: value.result.length)
                    } else {
                        payload = Data()
                    }
                    let detail: String? = value.status != MD_CONTROL_OK && !payload.isEmpty
                        ? String(data: payload, encoding: .utf8) : nil
                    box.callback(.completed(.init(operationID: UUID(uuid: value.operation_id.bytes),
                                                  stepID: UUID(uuid: value.step_id.bytes),
                                                  status: Status(rawValue: value.status),
                                                  delivery: ControlEngineBridge.deliveryOutcome(value.delivery),
                                                  acceptedCount: value.accepted_count, stage: value.stage,
                                                  errorDetail: detail, payload: payload)))
                }, Unmanaged.passUnretained(context).toOpaque(), &operation)
            }
        }
        guard code == MD_CONTROL_OK else { return .failure(Status(rawValue: code) ?? .internalError) }
        guard let operation else { return .failure(.internalError) }
        let native = NativeHandle(pointer: operation, context: context)
        return .success(Handle(supply: { generation, port, socket in
            var id = md_control_uuid(bytes: generation.uuid)
            let status = md_control_supply_socket(native.pointer, &id, port, socket)
            return Status(rawValue: status) ?? .internalError
        }, cancel: {
            md_control_cancel(native.pointer)
        }, release: {
            await withCheckedContinuation { released in
                let cleanup = DispatchQueue.global(qos: .utility)
                cleanup.asyncAfter(deadline: .now() + .milliseconds(2)) {
                    native.context.completionCallback.notify(queue: cleanup) {
                        withExtendedLifetime(native.context) { md_control_release(native.pointer) }
                        released.resume()
                    }
                }
            }
        }))
    }
}
#endif

struct ControlEngineSocket: Sendable {
    typealias Bind = @Sendable (ControlRouteEndpoint) throws -> ControlEngineSocket
    let fd: Int32
    let localAddress: @Sendable () throws -> (ip: String, port: UInt16)
    let establish: @Sendable (ContinuousClock.Instant) async throws -> Void
    let closeSocket: @Sendable () -> Void

    static func bound(to endpoint: ControlRouteEndpoint) throws -> Self {
        #if MOBILE_DESK_CONTROL_ENGINE
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        #if canImport(Darwin)
        let stream = SOCK_STREAM
        #else
        let stream = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, stream, 0)
        guard fd >= 0 else { throw LocalControlSocketError.bindFailed }
        @Sendable func address(_ ip: String, _ port: UInt16, _ call: (UnsafePointer<sockaddr>) -> Int32) -> Int32 {
            var value = sockaddr_in()
            #if canImport(Darwin)
            value.sin_len = UInt8(size)
            #endif
            value.sin_family = sa_family_t(AF_INET)
            value.sin_port = port.bigEndian
            value.sin_addr.s_addr = ip.withCString(inet_addr)
            return withUnsafePointer(to: &value) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, call) }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              address(endpoint.sourceIP, 0, { bind(fd, $0, size) }) == 0 else {
            _ = close(fd)
            throw LocalControlSocketError.bindFailed
        }
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            _ = close(fd)
            throw LocalControlSocketError.bindFailed
        }
        #endif
        return Self(fd: fd, localAddress: {
            var local = sockaddr_in()
            var length = size
            let result = withUnsafeMutablePointer(to: &local) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            guard result == 0, length == size, local.sin_family == sa_family_t(AF_INET),
                  local.sin_addr.s_addr == endpoint.sourceIP.withCString(inet_addr)
            else { throw LocalControlSocketError.sourceMismatch }
            return (endpoint.sourceIP, UInt16(bigEndian: local.sin_port))
        }, establish: { deadline in
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw LocalControlSocketError.timeout }
            let status = address(endpoint.destinationIP, endpoint.port) { connect(fd, $0, size) }
            guard status == 0 || errno == EINPROGRESS || errno == EINTR else {
                throw LocalControlSocketError.connectFailed
            }
            var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            while true {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw LocalControlSocketError.timeout }
                let ready = poll(&item, 1, 0)
                if ready == 0 || (ready < 0 && errno == EINTR) {
                    try await Task.sleep(for: .milliseconds(2))
                    continue
                }
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard ready == 1, item.revents & Int16(POLLOUT) != 0,
                      item.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0,
                      getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0,
                      length == MemoryLayout<Int32>.size, error == 0
                else { throw LocalControlSocketError.connectFailed }
                break
            }
            var peer = sockaddr_in()
            var length = size
            let result = withUnsafeMutablePointer(to: &peer) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
            }
            guard result == 0, length == size, peer.sin_family == sa_family_t(AF_INET),
                  peer.sin_addr.s_addr == endpoint.destinationIP.withCString(inet_addr),
                  peer.sin_port == endpoint.port.bigEndian else { throw LocalControlSocketError.connectFailed }
        }, closeSocket: { _ = close(fd) })
        #else
        throw ControlEngineBridge.Status.unsupported
        #endif
    }
}

private extension LocalControlSocket {
    static func dial(
        destination: String, port: UInt16, source: String, deadline: ContinuousClock.Instant,
        bind: ControlEngineSocket.Bind, authorize: (TunnelPorts) async throws -> Void
    ) async throws -> ControlEngineSocket {
        let limit = min(deadline, .now + .seconds(3))
        let endpoint = try ControlRouteEndpoint(sourceIP: source, destinationIP: destination, port: port)
        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < limit else { throw LocalControlSocketError.timeout }
        }
        try check()
        let socket = try bind(endpoint)
        do {
            let local = try socket.localAddress()
            let pair = TunnelPorts(client: local.port, service: port)
            guard socket.fd >= 0, local.ip == source, pair.isValid else { throw LocalControlSocketError.sourceMismatch }
            try check()
            try await authorize(pair)
            try check()
            try await socket.establish(limit)
            try check()
            guard try socket.localAddress() == local else { throw LocalControlSocketError.sourceMismatch }
            return socket
        } catch {
            socket.closeSocket()
            throw error
        }
    }
}

private final class ControlEngineOperation: @unchecked Sendable {
    typealias Bridge = ControlEngineBridge
    typealias Dial = @Sendable (UInt16, UUID?) async throws -> ControlEngineSocket

    private let lock = NSLock()
    private var handle: Bridge.Handle?
    private var interruption: ControlBlockReason?
    private var finished = false
    private var openedSession = false
    private let request: Bridge.Request

    init(_ request: Bridge.Request) {
        self.request = request
    }

    func cancel(_ reason: ControlBlockReason) {
        lock.withLock {
            guard !finished, interruption == nil else { return }
            interruption = reason
            handle?.cancel()
        }
    }

    var openedNativeSession: Bool { lock.withLock { openedSession } }

    private var stopped: ControlBlockReason? {
        if ContinuousClock.now >= request.deadline { cancel(.expired) }
        return lock.withLock { interruption }
    }

    func checkActive() throws {
        try Task.checkCancellation()
        guard stopped == nil else { throw CancellationError() }
    }

    private func failure(_ error: Error) -> ControlBlockReason {
        if let status = error as? Bridge.Status { return status.reason }
        if error is CancellationError { return .cancelled }
        if error as? LocalControlSocketError == .timeout { return .expired }
        return .routeLost
    }

    func run(
        engine: Bridge, primary: UInt16? = nil, trustRecord: Data = Data(), dial: Dial? = nil
    ) async -> (delivery: ControlStepDelivery, stage: UInt32, payload: Data) {
        func rejected(_ reason: ControlBlockReason) -> (ControlStepDelivery, UInt32, Data) {
            (.init(stepID: request.stepID, outcome: .notSent, reason: reason), 0, Data())
        }
        return await withTaskCancellationHandler {
            let timer = Task {
                try await Task.sleep(until: request.deadline, clock: .continuous)
                cancel(.expired)
            }
            defer { timer.cancel() }
            if let stopped { return rejected(stopped) }
            let socket: ControlEngineSocket?
            do {
                if let primary, let dial {
                    socket = try await dial(primary, nil)
                } else {
                    socket = nil
                }
            } catch {
                return rejected(stopped ?? failure(error))
            }
            if let stopped {
                socket?.closeSocket()
                return rejected(stopped)
            }
            let (signals, sink) = AsyncStream<Bridge.Signal>.makeStream()
            defer { sink.finish() }
            let start = engine.start(request, socket?.fd ?? -1, trustRecord) { signal in
                sink.yield(signal)
                if case .completed = signal { sink.finish() }
            }
            switch start {
            case .failure(let status):
                socket?.closeSocket()
                return rejected(stopped ?? status.reason)
            case .success(let operation):
                lock.withLock {
                    handle = operation
                    if interruption != nil { operation.cancel() }
                }
                let completion = await Task.detached { [self] in
                    await receive(
                        signals, operation: operation, primary: request.attachesToRelay ? nil : primary, dial: dial
                    )
                }.value
                let reason = lock.withLock {
                    finished = true
                    handle = nil
                    return interruption
                }
                await operation.release()
                let late: ControlBlockReason? = Task.isCancelled ? .cancelled :
                    ContinuousClock.now >= request.deadline ? .expired : nil
                return (completion.result(for: request, stopped: reason ?? late), completion.stage, completion.payload)
            }
        } onCancel: {
            self.cancel(.cancelled)
        }
    }

    private func receive(
        _ signals: AsyncStream<Bridge.Signal>, operation: Bridge.Handle, primary: UInt16?, dial: Dial?
    ) async -> Bridge.Completion {
        var followUp: Task<Bool, Never>?
        var malformed = false
        for await signal in signals {
            switch signal {
            case .followUp(let id, let generation, let port):
                guard let primary, let dial, id == request.operationID, generation != emptyControlID,
                      port != primary, ControlRouteEndpoint.isServicePort(port), followUp == nil else {
                    malformed = true
                    cancel(.driverFailed)
                    continue
                }
                followUp = Task { [self] in
                    guard !Task.isCancelled, stopped == nil else { return false }
                    do {
                        let socket = try await dial(port, generation)
                        guard !Task.isCancelled, stopped == nil else {
                            socket.closeSocket()
                            return false
                        }
                        let status = operation.supply(generation, port, socket.fd)
                        guard status == .ok else {
                            socket.closeSocket()
                            cancel(status.reason)
                            return false
                        }
                        return true
                    } catch {
                        if !Task.isCancelled { cancel(failure(error)) }
                        return false
                    }
                }
            case .invalid:
                malformed = true
                cancel(.driverFailed)
            case .completed(let value):
                if request.kind == .connect, value.status == .ok {
                    lock.withLock { openedSession = true }
                }
                followUp?.cancel()
                let supplied = await followUp?.value
                if !malformed && (primary == nil || value.status != .ok || supplied == true) {
                    return value
                }
            }
        }
        return .init(operationID: request.operationID, stepID: request.stepID, status: nil,
                     delivery: nil, acceptedCount: 0)
    }
}

final class ControlEngineWireTransport: ControlWireTransport, @unchecked Sendable {
    struct Panel: Sendable {
        let width: Int
        let height: Int
        let rotation: Int

        var valid: Bool {
            (1...65535).contains(width) && (1...65535).contains(height) && [0, 90, 180, 270].contains(rotation)
        }
    }

    typealias Reflect = @Sendable (TunnelReflectionAction, UUID) async throws -> Void

    private let connectionGeneration: UUID
    private let grantID: UUID
    private let expiresAt: ContinuousClock.Instant
    private let panel: Panel
    private let engine: ControlEngineBridge
    private let bind: ControlEngineSocket.Bind
    private let reflect: Reflect
    private let lock = NSLock()
    private var ready = false
    private var sessionOpened = false
    private var closed = false
    private var active: ControlEngineOperation?
    private var attempted = Set<UUID>()

    init(
        connectionGeneration: UUID, grantID: UUID, expiresAt: ContinuousClock.Instant, panel: Panel,
        engine: ControlEngineBridge = .linked, bind: @escaping ControlEngineSocket.Bind = ControlEngineSocket.bound,
        reflect: @escaping Reflect
    ) {
        self.connectionGeneration = connectionGeneration
        self.grantID = grantID
        self.expiresAt = expiresAt
        self.panel = panel
        self.engine = engine
        self.bind = bind
        self.reflect = reflect
    }

    var boundSourceIP: String {
        get throws {
            guard engine.supported else { throw ControlEngineBridge.Status.unsupported }
            return try lock.withLock {
                guard ready, !closed, ContinuousClock.now < expiresAt else { throw LocalControlSocketError.closed }
                return "10.7.0.2"
            }
        }
    }

    struct PrepareResult: Sendable, Equatable {
        let reason: ControlBlockReason?
        let stage: UInt32
        let detail: String?

        private static let attachFailures: Set<String> = [
            "attach_transport", "attach_header", "attach_unauthorized", "attach_inner_unavailable"
        ]

        private static let discoveryPrefixes = ["rsd_", "disp_"]

        var allowsDirectFallback: Bool {
            if reason == .routeLost { return detail == nil }
            guard let detail else { return false }
            if reason == .driverFailed, Self.attachFailures.contains(detail) { return true }
            guard stage == 6, reason == .driverFailed || reason == .unsupported else { return false }
            return Self.discoveryPrefixes.contains(where: { detail.hasPrefix($0) })
        }
    }

    func prepare(primaryPort: UInt16, trustRecord: Data, ddiPath: String? = nil) async -> ControlBlockReason? {
        await prepareDetailed(primaryPort: primaryPort, trustRecord: trustRecord, ddiPath: ddiPath).reason
    }

    func prepareWithStage(
        primaryPort: UInt16, trustRecord: Data, ddiPath: String? = nil
    ) async -> (reason: ControlBlockReason?, stage: UInt32) {
        let result = await prepareDetailed(primaryPort: primaryPort, trustRecord: trustRecord, ddiPath: ddiPath)
        return (result.reason, result.stage)
    }

    func prepareDetailed(
        primaryPort: UInt16, trustRecord: Data, ddiPath: String? = nil
    ) async -> PrepareResult {
        await prepareSession(port: primaryPort, secret: trustRecord, ddiPath: ddiPath, attachesToRelay: false)
    }

    func prepareAttached(_ credential: LocalAttachCredential, ddiPath: String? = nil) async -> PrepareResult {
        await prepareSession(
            port: credential.port, secret: Data(credential.token.utf8), ddiPath: ddiPath, attachesToRelay: true
        )
    }

    private func prepareSession(
        port primaryPort: UInt16, secret: Data, ddiPath: String?, attachesToRelay: Bool
    ) async -> PrepareResult {
        guard engine.supported else { return .init(reason: .unsupported, stage: 0, detail: nil) }
        guard connectionGeneration != emptyControlID, grantID != emptyControlID, panel.valid,
              ControlRouteEndpoint.isServicePort(primaryPort), (1...65535).contains(secret.count)
        else { return .init(reason: .invalidRequest, stage: 0, detail: nil) }
        let input: Data
        let hasDDI: Bool
        if let ddiPath, !ddiPath.isEmpty {
            guard !ddiPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  let encoded = try? JSONSerialization.data(
                    withJSONObject: ["purpose": "control", "ddi_path": ddiPath], options: .sortedKeys
                  )
            else { return .init(reason: .invalidRequest, stage: 0, detail: nil) }
            input = encoded
            hasDDI = true
        } else {
            input = Data(#"{"purpose":"control"}"#.utf8)
            hasDDI = false
        }
        let dialBudget = min(expiresAt, .now + .seconds(10))
        let prepareBudget = min(expiresAt, .now + .seconds(hasDDI ? 65 : 10))
        let operation = ControlEngineOperation(.init(
            kind: .connect, connectionGeneration: connectionGeneration, grantID: grantID,
            stepID: emptyControlID, screenRevision: 0, deadline: expiresAt, input: input,
            attachesToRelay: attachesToRelay
        ))
        guard lock.withLock({
            guard !ready, !closed, active == nil else { return false }
            active = operation
            return true
        }) else { return .init(reason: .notArmed, stage: 0, detail: nil) }
        let (result, stage, _) = await operation.run(engine: engine, primary: primaryPort, trustRecord: secret) {
            [bind, reflect, grantID] port, generation in
            try await LocalControlSocket.dial(
                destination: "10.7.0.1", port: port, source: "10.7.0.2", deadline: dialBudget, bind: bind
            ) { ports in
                try operation.checkActive()
                guard !attachesToRelay else { return }
                if let generation {
                    try await reflect(.selectFollowUp(primaryService: primaryPort, authenticationGeneration: generation,
                                                      ports: ports), grantID)
                } else {
                    try await reflect(.selectPrimary(ports: ports), grantID)
                }
                try operation.checkActive()
            }
        }
        let outcome: (reason: ControlBlockReason?, needsClose: Bool) = lock.withLock {
            active = nil
            let opened = operation.openedNativeSession
            if opened { sessionOpened = true }
            guard !closed, !Task.isCancelled else { return (.cancelled, opened) }
            guard ContinuousClock.now < prepareBudget else { return (.expired, opened) }
            guard result.reason == nil, result.outcome == .notSent else {
                return (result.reason ?? .driverFailed, opened)
            }
            ready = true
            return (nil, false)
        }
        if outcome.needsClose {
            await sendEngineClose()
        }
        return .init(reason: outcome.reason, stage: stage, detail: outcome.reason == nil ? nil : result.detail)
    }

    #if !CONTROL_ENGINE_BRIDGE_CHECK
    func observeInstalledApps() async -> (data: Data, reason: ControlBlockReason?) {
        await observe("installed_apps")
    }

    func observeFrontAppPID() async -> Int? {
        struct Answer: Decodable { let pid: Int? }
        let result = await observe("front_app")
        guard result.reason == nil else { return nil }
        return (try? JSONDecoder().decode(Answer.self, from: result.data))?.pid
    }

    private func observe(_ query: String) async -> (data: Data, reason: ControlBlockReason?) {
        let limit = min(expiresAt, .now + .seconds(5))
        let operation = ControlEngineOperation(.init(
            kind: .observe, connectionGeneration: connectionGeneration, grantID: grantID,
            stepID: emptyControlID, screenRevision: 0, deadline: limit, input: Data(#"{"query":"\#(query)"}"#.utf8)
        ))
        guard lock.withLock({
            guard ready, !closed, active == nil else { return false }
            active = operation
            return true
        }) else { return (Data(), .notArmed) }
        defer { lock.withLock { active = nil } }
        let result = await operation.run(engine: engine)
        guard result.delivery.outcome == .notSent, result.delivery.reason == nil else {
            return (Data(), result.delivery.reason ?? .driverFailed)
        }
        return (result.payload, nil)
    }
    #endif

    private func sendEngineClose() async {
        let shouldSend = lock.withLock {
            guard sessionOpened else { return false }
            sessionOpened = false
            return true
        }
        guard shouldSend else { return }
        let operation = ControlEngineOperation(.init(
            kind: .close, connectionGeneration: connectionGeneration, grantID: grantID, stepID: emptyControlID,
            screenRevision: 0, deadline: .now + .seconds(1), input: Data()
        ))
        let engine = self.engine
        _ = await Task.detached { await operation.run(engine: engine) }.value
    }

    func close() async {
        let shouldClose = lock.withLock {
            guard !closed else { return false }
            closed = true
            active?.cancel(.cancelled)
            if ready || active != nil { sessionOpened = true }
            return sessionOpened
        }
        guard shouldClose else { return }
        await sendEngineClose()
    }

    func send(
        step: ControlStep, stepID: UUID, screenRevision: Int, boundSourceIP: String,
        deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery {
        func reject(_ reason: ControlBlockReason) -> ControlStepDelivery {
            .init(stepID: stepID, outcome: .notSent, reason: reason)
        }
        guard engine.supported else { return reject(.unsupported) }
        guard boundSourceIP == "10.7.0.2" else { return reject(.routeLost) }
        guard step.isValid, !step.isWait, stepID != emptyControlID, screenRevision >= 0 else { return reject(.invalidRequest) }
        guard step.destination?.isResolved != false else { return reject(.unsupported) }
        let limit = min(deadline, expiresAt)
        guard !Task.isCancelled else { return reject(.cancelled) }
        guard ContinuousClock.now.duration(to: limit) > step.duration else { return reject(.expired) }
        guard let input = try? Self.encode(step: step, stepID: stepID, panel: panel) else { return reject(.invalidRequest) }
        let operation = ControlEngineOperation(.init(
            kind: .runStep, connectionGeneration: connectionGeneration, grantID: grantID, stepID: stepID,
            screenRevision: UInt64(screenRevision), deadline: limit, input: input
        ))
        let block: ControlBlockReason? = lock.withLock {
            guard !attempted.contains(stepID) else { return .duplicateStep }
            guard ready, !closed, active == nil else { return .notArmed }
            attempted.insert(stepID)
            active = operation
            return nil
        }
        if let block { return reject(block) }
        defer { lock.withLock { active = nil } }
        return await operation.run(engine: engine).delivery
    }

    static func encode(step: ControlStep, stepID: UUID, panel: Panel) throws -> Data {
        guard step.isValid, panel.valid, stepID != emptyControlID else { throw ControlEngineBridge.Status.invalidRequest }
        var fields: [String: Any]
        switch step {
        case .tap(let x, let y):
            fields = ["type": "tap", "x": x, "y": y]
        case .swipe(let x, let y, let u, let v, let ms), .drag(let x, let y, let u, let v, let ms):
            fields = ["type": "swipe", "from_x": x, "from_y": y, "to_x": u, "to_y": v, "duration_ms": ms]
            if case .drag = step { fields["type"] = "drag" }
        case .key(let key): fields = ["type": "key", "name": key.rawValue]
        case .longPress(let x, let y, let ms):
            fields = ["type": "long_press", "x": x, "y": y, "duration_ms": ms]
        case .home: fields = ["type": "home"]
        case .typeText(let text, let field): fields = ["type": "type_text", "text": text, "field": field]
        case .enter(let field): fields = ["type": "enter", "field": field]
        case .delete(let count, let field): fields = ["type": "delete", "count": count, "field": field]
        case .openApp(let name, _): fields = ["type": "open_app", "app_name": name]
        case .openURL(let url, let name, _): fields = ["type": "open_url", "url": url, "receiver_name": name]
        case .openSetting(let screen): fields = ["type": "open_setting", "name": screen.rawValue]
        case .wait(let ms): fields = ["type": "wait", "milliseconds": ms]
        case .press(let names): fields = ["type": "press_named", "names": names]
        }
        fields["id"] = stepID.uuidString
        let input: [String: Any] = [
            "step": fields, "resolved_bundle_id": step.destination?.bundleID as Any? ?? NSNull(),
            "panel": ["width": panel.width, "height": panel.height, "rotation": panel.rotation]
        ]
        return try JSONSerialization.data(withJSONObject: input, options: .sortedKeys)
    }
}
