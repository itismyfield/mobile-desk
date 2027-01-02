import Darwin
import Foundation
import NetworkExtension
import os

final class FlowBridge: @unchecked Sendable {
    enum ProxyNotificationDeliveryResult: Sendable, Equatable {
        case delivered
        case failed(String)
    }

    private static let current = OSAllocatedUnfairLock<FlowBridge?>(initialState: nil)
    private let flow: NEPacketTunnelFlow
    private let counts = OSAllocatedUnfairLock(initialState: (tx: UInt64(0), rx: UInt64(0)))
    private let onState: @Sendable (BackendState) -> Void
    private let onConfig: @Sendable (NetworkPlan) -> Void
    private let onNotify: @Sendable (ProxyNotificationRequest) -> ProxyNotificationDeliveryResult
    private let onGoal: @Sendable (ProxyGoalEvent) -> MacGoalDeliveryResult
    private let onFile: @Sendable (TaildropFile) -> Void

    init(
        flow: NEPacketTunnelFlow,
        state: @escaping @Sendable (BackendState) -> Void,
        config: @escaping @Sendable (NetworkPlan) -> Void,
        notify: @escaping @Sendable (ProxyNotificationRequest) -> ProxyNotificationDeliveryResult = { _ in .failed("notify_unavailable") },
        goal: @escaping @Sendable (ProxyGoalEvent) -> MacGoalDeliveryResult = { _ in .failed("goal_unavailable") },
        file: @escaping @Sendable (TaildropFile) -> Void = { _ in }
    ) {
        self.flow = flow
        onState = state
        onConfig = config
        onNotify = notify
        onGoal = goal
        onFile = file
    }

    var traffic: (tx: UInt64, rx: UInt64) { counts.withLock { $0 } }

    func start(taildropDirectory: URL?) -> Bool {
        guard Self.current.withLock({ current in
            guard current == nil else { return false }
            current = self
            return true
        }) else { return false }
        var hostname = Array("mobile-desk".utf8CString)
        let directory = taildropDirectory.flatMap { strdup($0.path) }
        defer { free(directory) }
        let code = RouteEngineStart(&hostname, { ptr, length, family in
            guard let ptr, let bridge = FlowBridge.current.withLock({ $0 }) else { return 0 }
            return autoreleasepool {
                let packet = Data(bytes: ptr, count: Int(length))
                guard bridge.flow.writePackets([packet], withProtocols: [NSNumber(value: family)]) else { return 0 }
                bridge.counts.withLock { $0.rx += 1 }
                return 1
            }
        }, { ptr, length in
            guard let ptr, let bridge = FlowBridge.current.withLock({ $0 }) else { return }
            let data = Data(bytes: ptr, count: Int(length))
            if let config = try? JSONDecoder().decode(BackendConfiguration.self, from: data) { bridge.onConfig(config.plan) }
        }, { ptr, length in
            guard let ptr, let bridge = FlowBridge.current.withLock({ $0 }) else { return }
            let data = Data(bytes: ptr, count: Int(length))
            if let status = try? JSONDecoder().decode(BackendState.self, from: data) { bridge.onState(status) }
        }, { keyPtr, outBuf, outLen in
            guard let keyPtr, let outBuf, let outLen else { return 1 }
            let key = String(cString: keyPtr)
            switch TailscaleKeychainStore.read(key: key) {
            case .notFound:
                outBuf.pointee = nil
                outLen.pointee = 0
                return -1
            case .error:
                outBuf.pointee = nil
                outLen.pointee = 0
                return 1
            case .found(let data):
                if data.isEmpty {
                    outBuf.pointee = nil
                    outLen.pointee = 0
                    return 0
                }
                guard let raw = malloc(data.count) else { return 1 }
                let typed = raw.assumingMemoryBound(to: UInt8.self)
                data.copyBytes(to: typed, count: data.count)
                outBuf.pointee = typed
                outLen.pointee = Int32(data.count)
                return 0
            }
        }, { keyPtr, dataPtr, length in
            guard let keyPtr else { return 1 }
            let key = String(cString: keyPtr)
            if length < 0 {
                return TailscaleKeychainStore.delete(key: key) ? 0 : 1
            }
            let data: Data
            if let dataPtr, length > 0 {
                data = Data(bytes: dataPtr, count: Int(length))
            } else {
                data = Data()
            }
            return TailscaleKeychainStore.write(key: key, data: data) ? 0 : 1
        }, directory, { ptr, length in
            autoreleasepool {
                guard let ptr, let bridge = FlowBridge.current.withLock({ $0 }) else { return }
                let data = Data(bytes: ptr, count: Int(length))
                if let file = try? JSONDecoder().decode(TaildropFile.self, from: data) { bridge.onFile(file) }
            }
        })
        if code != 0 {
            Self.current.withLock { $0 = nil }
            return false
        }
        RouteEngineSetProxyNotifyHandler({ ptr, length, errBuf, errLen in
            autoreleasepool {
                guard let ptr, length > 0, let bridge = FlowBridge.current.withLock({ $0 }) else {
                    FlowBridge.writeCError("notify_unavailable", errBuf: errBuf, errLen: errLen)
                    return 1
                }
                let data = Data(bytes: ptr, count: Int(length))
                guard let request = try? JSONDecoder().decode(ProxyNotificationRequest.self, from: data) else {
                    FlowBridge.writeCError("invalid_notify_payload", errBuf: errBuf, errLen: errLen)
                    return 1
                }
                switch bridge.onNotify(request) {
                case .delivered:
                    errBuf?.pointee = nil
                    errLen?.pointee = 0
                    return 0
                case .failed(let message):
                    FlowBridge.writeCError(message, errBuf: errBuf, errLen: errLen)
                    return 1
                }
            }
        }, { footprintOut, peakOut in
            let memory = TunnelMemory.read()
            footprintOut?.pointee = memory.footprint
            peakOut?.pointee = memory.peak
        })
        RouteEngineSetProxyGoalHandler { ptr, length, errBuf, errLen in
            autoreleasepool {
                guard let ptr, length > 0, let bridge = FlowBridge.current.withLock({ $0 }) else {
                    FlowBridge.writeCError("goal_unavailable", errBuf: errBuf, errLen: errLen)
                    return 1
                }
                let data = Data(bytes: ptr, count: Int(length))
                guard let event = try? JSONDecoder().decode(ProxyGoalEvent.self, from: data) else {
                    FlowBridge.writeCError("invalid_goal_payload", errBuf: errBuf, errLen: errLen)
                    return 1
                }
                switch bridge.onGoal(event) {
                case .delivered:
                    errBuf?.pointee = nil
                    errLen?.pointee = 0
                    return 0
                case .failed(let message):
                    FlowBridge.writeCError(message, errBuf: errBuf, errLen: errLen)
                    return 1
                }
            }
        }
        return true
    }

    private static func writeCError(
        _ message: String,
        errBuf: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
        errLen: UnsafeMutablePointer<Int32>?
    ) {
        guard let errBuf, let errLen else { return }
        let bytes = Array(message.utf8)
        guard !bytes.isEmpty, let raw = malloc(bytes.count) else {
            errBuf.pointee = nil
            errLen.pointee = 0
            return
        }
        let typed = raw.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBytes { src in
            if let base = src.baseAddress {
                memcpy(typed, base, bytes.count)
            }
        }
        errBuf.pointee = typed
        errLen.pointee = Int32(bytes.count)
    }

    enum LogoutOutcome: Equatable, Sendable {
        case serverConfirmed
        case localOnly
        case failed
    }

    func startLogin() -> Bool {
        RouteEngineStartLogin() == 0
    }

    func logout() -> LogoutOutcome {
        switch RouteEngineLogout() {
        case 0: return .serverConfirmed
        case 1: return .localOnly
        default: return .failed
        }
    }

    func push(_ packet: Data, family: Int32) {
        let accepted = packet.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return false }
            return RouteEnginePushPacket(UnsafeMutablePointer(mutating: base), Int32(buffer.count), family) != 0
        }
        if accepted { counts.withLock { $0.tx += 1 } }
    }

    @discardableResult
    func pushLocal(_ packet: Data) -> Bool {
        packet.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return false }
            return RouteEnginePushLocalPacket(UnsafeMutablePointer(mutating: base), Int32(buffer.count)) != 0
        }
    }

    func configureProxy(_ configuration: TunnelProxyConfiguration) -> Bool {
        var ports = configuration.candidatePorts
        return configuration.trustData.withUnsafeBytes { trustBuf in
            guard let trustBase = trustBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            return ports.withUnsafeMutableBufferPointer { portBuf in
                RouteEngineConfigureProxy(
                    UnsafeMutablePointer(mutating: trustBase), Int32(trustBuf.count),
                    portBuf.baseAddress, Int32(portBuf.count)
                ) { footprintOut, peakOut in
                    let memory = TunnelMemory.read()
                    footprintOut?.pointee = memory.footprint
                    peakOut?.pointee = memory.peak
                } == 0
            }
        }
    }

    func setMacControlPaused(_ paused: Bool) -> Bool {
        RouteEngineSetMacControlPaused(paused ? 1 : 0) == 0
    }

    func stopMacControl(turn: String) -> Bool? {
        var turnChars = Array(turn.utf8CString)
        return turnChars.withUnsafeMutableBufferPointer { buf in
            switch RouteEngineStopMacControl(buf.baseAddress) {
            case 0: true
            case 3: false
            default: nil
            }
        }
    }

    func setCallActive(_ active: Bool) -> Bool {
        RouteEngineSetCallActive(active ? 1 : 0) == 0
    }

    func setActivityPushTokens(_ tokens: ActivityPushTokens) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens), !data.isEmpty else { return false }
        return data.withUnsafeBytes { buf in
            guard let base = buf.bindMemory(to: UInt8.self).baseAddress else { return false }
            return RouteEngineSetActivityPushTokens(UnsafeMutablePointer(mutating: base), Int32(data.count)) == 0
        }
    }

    func openProxyInner(candidatePorts: [UInt16]) -> Bool {
        var ports = candidatePorts
        if ports.isEmpty {
            return RouteEngineOpenProxyInner(nil, 0) == 0
        }
        return ports.withUnsafeMutableBufferPointer { portBuf in
            RouteEngineOpenProxyInner(portBuf.baseAddress, Int32(portBuf.count)) == 0
        }
    }

    func setProxyInnerEligible(_ eligible: Bool) {
        RouteEngineSetProxyInnerEligible(eligible ? 1 : 0)
    }

    func backendState() -> BackendState? {
        var outBuf: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        guard RouteEngineBackendState(&outBuf, &outLen) == 0, let outBuf, outLen > 0 else {
            if let outBuf { free(outBuf) }
            return nil
        }
        defer { free(outBuf) }
        let data = Data(bytes: outBuf, count: Int(outLen))
        return try? JSONDecoder().decode(BackendState.self, from: data)
    }

    func authorizeMacPeer(ip: String) -> Int64? {
        var ipChars = Array(ip.utf8CString)
        var expiresAt: Int64 = 0
        let ok = ipChars.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let ptr = buf.baseAddress else { return false }
            return RouteEngineAuthorizeMacPeer(ptr, &expiresAt) == 0
        }
        return ok ? expiresAt : nil
    }

    func revokeMacPeer(ip: String) -> Bool {
        var ipChars = Array(ip.utf8CString)
        return ipChars.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let ptr = buf.baseAddress else { return false }
            return RouteEngineRevokeMacPeer(ptr) == 0
        }
    }

    func issueLocalAttach() -> LocalAttachCredential? {
        var outBuf: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        guard RouteEngineIssueLocalAttach(&outBuf, &outLen) == 0, let outBuf else { return nil }
        defer { free(outBuf) }
        return try? JSONDecoder().decode(LocalAttachCredential.self, from: Data(bytes: outBuf, count: Int(outLen)))
    }

    func proxyStatus() -> TunnelProxyStatus? {
        var outBuf: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        guard RouteEngineProxyStatus(&outBuf, &outLen) == 0, let outBuf, outLen > 0 else {
            if let outBuf { free(outBuf) }
            return nil
        }
        defer { free(outBuf) }
        let data = Data(bytes: outBuf, count: Int(outLen))
        return try? JSONDecoder().decode(TunnelProxyStatus.self, from: data)
    }

    func taildropStatus() -> TaildropStatus? {
        var outBuf: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        guard RouteEngineTaildropStatus(&outBuf, &outLen) == 0, let outBuf else { return nil }
        defer { free(outBuf) }
        return try? JSONDecoder().decode(TaildropStatus.self, from: Data(bytes: outBuf, count: Int(outLen)))
    }

    func setTaildropEnabled(_ enabled: Bool) -> Bool {
        RouteEngineSetTaildropEnabled(enabled ? 1 : 0) == 0
    }

    func clearReceivedFile(id: String) -> Bool {
        var idChars = Array(id.utf8CString)
        return RouteEngineClearReceivedFile(&idChars) == 0
    }

    func clearProxy() {
        RouteEngineClearProxy()
    }

    func stop(reason: String = "other") {
        RouteEngineSetProxyGoalHandler(nil)
        RouteEngineSetProxyNotifyHandler(nil, nil)
        Self.current.withLock { $0 = nil }
        var reasonChars = Array(reason.utf8CString)
        reasonChars.withUnsafeMutableBufferPointer { buf in
            RouteEngineStop(buf.baseAddress)
        }
    }
}
