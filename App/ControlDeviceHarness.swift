#if MOBILE_DESK_LOCAL_TUNNEL_TEST
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
import Network
import NetworkExtension
#endif

private enum LabDetail: String, Error {
    case windowPanel = "window_panel"
    case trustMissing = "trust_missing"
    case trustInvalid = "trust_invalid"
    case trustUnavailable = "trust_unavailable"
    case passcodeRequired = "passcode_required"
    case locked, cancelled, expired, blocked, unsupported
    case vpnUnavailable = "vpn_unavailable"
    case subnetConflict = "subnet_conflict"
    case streamBusy = "stream_busy"
    case invalidGrant = "invalid_grant"
    case discoveryUnavailable = "discovery_unavailable"
    case discoveryEmpty = "discovery_empty"
    case identityUnverified = "identity_unverified"
    case identityMismatch = "identity_mismatch"
    case trustRejected = "trust_rejected"
    case provisionalM2Pending = "provisional_m2_pending"
    case provisionalSpoofRejected = "provisional_spoof_rejected"
    case connectUnsupported = "connect_unsupported"
    case displayInfoUnsupported = "display_info_unsupported"
    case hidConnectUnsupported = "hid_connect_unsupported"
    case touchSurfaceUnsupported = "touch_surface_unsupported"
    case displayInfoFailed = "display_info_failed"
    case hidConnectFailed = "hid_connect_failed"
    case touchSurfaceFailed = "touch_surface_failed"
    case connectFailed = "connect_failed"
    case tapUnsupported = "tap_unsupported"
    case tapFailed = "tap_failed"
    case tapUncertain = "tap_uncertain"
    case tapDuplicate = "tap_duplicate"
    case releaseUnconfirmed = "release_unconfirmed"
    case invalidRequest = "invalid_request"
    case transportError = "transport_error"
    case protocolError = "protocol_error"
    case internalError = "internal_error"
}

#if MOBILE_DESK_CONTROL_ENGINE

private extension LabDetail {
    static func connectionFailure(_ reason: ControlBlockReason, at stage: UInt32) -> Self {
        if reason == .unsupported {
            return switch Int(stage) {
            case MD_CONTROL_STAGE_SERVICE_DISCOVERY: .displayInfoUnsupported
            case MD_CONTROL_STAGE_SERVICE: .hidConnectUnsupported
            case MD_CONTROL_STAGE_INPUT: .touchSurfaceUnsupported
            default: .connectUnsupported
            }
        }
        if reason == .driverFailed {
            return switch Int(stage) {
            case MD_CONTROL_STAGE_SERVICE_DISCOVERY: .displayInfoFailed
            case MD_CONTROL_STAGE_SERVICE: .hidConnectFailed
            case MD_CONTROL_STAGE_INPUT: .touchSurfaceFailed
            default: .connectFailed
            }
        }
        return block(reason)
    }
}
#endif

private extension ControlEnrollmentIssue {
    var labDetail: LabDetail {
        switch self {
        case .unsupported: .unsupported
        case .backgroundUnavailable: .blocked
        case .expired: .expired
        case .cancelled: .cancelled
        case .rejected: .trustRejected
        case .storageFailed: .trustUnavailable
        case .busy: .streamBusy
        }
    }
}

private extension LabDetail {
    static func block(_ reason: ControlBlockReason?, tap: Bool = false) -> Self {
        switch reason {
        case .unsupported, .unsupportedVersion: tap ? .tapUnsupported : .connectUnsupported
        case .identityUnverified: .identityUnverified
        case .identityMismatch: .identityMismatch
        case .trustRejected: .trustRejected
        case .deliveryUncertain: .tapUncertain
        case .cancelled: .cancelled
        case .expired: .expired
        case .routeLost: .vpnUnavailable
        case .invalidRequest: .invalidRequest
        case .notArmed: .blocked
        default: tap ? .tapFailed : .connectFailed
        }
    }

    static func failure(_ error: Error) -> Self {
        switch error {
        case let reason as LabDetail: return reason
        case let pairing as ControlPairingError:
            return switch pairing {
            case .discoveryUnavailable: .discoveryUnavailable
            case .discoveryEmpty: .discoveryEmpty
            case .identityUnverified: .identityUnverified
            case .provisionalSpoofRejected: .provisionalSpoofRejected
            }
        case is CancellationError: return .cancelled
        case let trust as ControlTrustError:
            return switch trust {
            case .locked: .locked
            case .missing: .trustMissing
            case .corrupt, .invalidSize: .trustInvalid
            case .passcodeRequired: .passcodeRequired
            case .unavailable: .trustUnavailable
            }
        case let route as ControlRouteError:
            return switch route {
            case .vpnConflict, .subnetConflict: .subnetConflict
            case .tunnelUnavailable: .vpnUnavailable
            case .routeBusy: .streamBusy
            case .expired: .expired
            case .invalidGrant: .invalidGrant
            }
        case let status as ControlEngineBridge.Status:
            return switch status {
            case .unsupported: .unsupported
            case .transportError: .transportError
            case .protocolError: .protocolError
            case .internalError, .ok: .internalError
            default: block(status.reason)
            }
        case let socket as LocalControlSocketError:
            return socket == .timeout ? .expired : .transportError
        default: return .internalError
        }
    }
}

#if canImport(UIKit)
@MainActor
private final class TapReceipt {
    enum Mode {
        case center, offCenter

        var step: ControlStep {
            switch self {
            case .center: .tap(x: 0.5, y: 0.5)
            case .offCenter: .tap(x: 0.25, y: 0.25)
            }
        }
    }

    let mode: Mode
    private(set) var count = 0
    private(set) var first: ContinuousClock.Instant?

    init(mode: Mode) {
        self.mode = mode
    }

    func landed(at time: ContinuousClock.Instant) {
        if first == nil { first = time }
        count += 1
    }
}

@MainActor
@Observable
final class ControlDeviceHarness {
    typealias Panel = ControlEngineWireTransport.Panel
    private(set) var busy = false
    private(set) var testing = false
    private var stage = "대기"
    private var detail: LabDetail?
    private var elapsed = 0
    private var tapCount = 0
    private(set) var lastLandingPoint = "-"
    private var reflectedPackets: UInt64 = 0
    private var footprintMiB = 0.0
    private var vpn = "미확인"
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var manager: NETunnelProviderManager?
    @ObservationIgnored private var wifi: NWPathMonitor?
    @ObservationIgnored private var ipc: TunnelIPC?
    @ObservationIgnored private var opening: (grant: UUID, ports: TunnelPorts)?
    @ObservationIgnored private var revoke: (() -> Void)?
    @ObservationIgnored private var receivedAt: ContinuousClock.Instant?
    @ObservationIgnored private var landingProbe: (receipt: TapReceipt, deadline: ContinuousClock.Instant)?
    private let store = ControlTrustStore.default
    private let enrollment = ControlEnrollmentController()

    private var currentStage: String {
        if case .awaitingSettings = enrollment.state {
            return "설정 › 개인정보 보호 및 보안 › 개발자 모드에서 등록"
        }
        return stage
    }

    var summary: String {
        "\(currentStage) · detail=\(detail?.rawValue ?? "-") · VPN \(vpn) · \(elapsed) ms · " +
        "tapCount=\(tapCount) · land=\(lastLandingPoint) · " +
        "reflectedPackets=\(reflectedPackets) · footprintMiB=\(String(format: "%.1f", footprintMiB))"
    }

    private func report(_ reason: LabDetail) {
        detail = reason
        switch reason {
        case .cancelled: stage = "중지됨"
        case .expired: stage = "시간 초과"
        case .locked: stage = "기기 잠김"
        case .trustMissing: stage = "등록 필요"
        case .trustInvalid: stage = "등록 기록 오류"
        case .passcodeRequired: stage = "기기 암호 필요"
        case .trustUnavailable: stage = "저장소 사용 불가"
        case .provisionalM2Pending: stage = "등록 임시 저장 (M2 확인 대기)"
        case .provisionalSpoofRejected: stage = "상대 신원 검증 실패로 임시 등록 삭제"
        case .windowPanel: stage = "화면 크기 확인 실패"
        case .vpnUnavailable: stage = "VPN 사용 불가"
        case .releaseUnconfirmed: stage = "반사 해제 미확인"
        case .tapUncertain: stage = "수신 미확인"
        case .tapDuplicate: stage = "중복 수신"
        case .unsupported: stage = "미지원"
        default: stage += " 실패"
        }
    }

    private func launch(_ initial: String, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        stage = initial
        detail = nil
        elapsed = 0
        receivedAt = nil
        let start = ContinuousClock.now
        task = Task {
            defer {
                let time = start.duration(to: receivedAt ?? .now).components
                elapsed = Int(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000)
                wifi?.cancel()
                wifi = nil
                task = nil
                testing = false
                busy = false
            }
            do {
                try Task.checkCancellation()
                try await action()
                try Task.checkCancellation()
            } catch {
                report(Task.isCancelled ? (detail ?? .cancelled) : .failure(error))
            }
        }
    }

    func stop() {
        cancel(.cancelled)
    }

    private func cancel(_ reason: LabDetail) {
        guard busy, task?.isCancelled == false else { return }
        detail = reason
        enrollment.cancelEnrollment()
        task?.cancel()
        revoke?()
        revoke = nil
        stage = "중지 중"
    }

    private func requireWiFi() async throws {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        let (paths, sink) = AsyncStream<Bool>.makeStream()
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let online = path.status == .satisfied
            sink.yield(online)
            MainActor.assumeIsolated {
                if !online, let monitor, self?.wifi === monitor { self?.cancel(.vpnUnavailable) }
            }
        }
        monitor.start(queue: .main)
        var iterator = paths.makeAsyncIterator()
        defer { sink.finish() }
        guard await iterator.next() == true, !Task.isCancelled else {
            monitor.cancel()
            throw ControlRouteError.tunnelUnavailable
        }
        wifi = monitor
    }

    private func providerID() throws -> String {
        guard let id = TunnelIPC.providerBundleIdentifier() else { throw ControlRouteError.tunnelUnavailable }
        return id
    }

    private func attach(_ manager: NETunnelProviderManager) {
        self.manager = manager
        ipc = TunnelIPC(manager: manager) { [weak self] grant in
            guard let opening = self?.opening, opening.grant == grant else { return nil }
            return opening.ports
        }
    }

    private func readStatus(_ channel: TunnelIPC) async throws -> TunnelStatus {
        let status = try await channel.status()
        reflectedPackets = status.reflectedPackets
        footprintMiB = Double(status.footprint) / 1_048_576
        vpn = status.subnetConflict ? "충돌" : status.ready ? "연결됨" : "준비 중"
        return status
    }

    private func channel() async throws -> TunnelIPC {
        if manager == nil, let saved = try await TunnelIPC.existing(providerBundleIdentifier: providerID()) {
            attach(saved)
        }
        guard manager?.connection.status == .connected, let ipc else {
            vpn = "연결 안 됨"
            throw ControlRouteError.tunnelUnavailable
        }
        return ipc
    }

    func refreshVPN() {
        launch("상태 조회") { [self] in
            let channel = try await channel()
            _ = try await readStatus(channel)
            stage = "조회 완료"
        }
    }

    func startVPN() {
        launch("VPN 시작") { [self] in
            let limit = ContinuousClock.now + .seconds(15)
            if manager?.connection.status != .connected {
                let started = try await TunnelIPC.start(providerBundleIdentifier: providerID())
                attach(started)
                vpn = "연결 중"
                while started.connection.status != .connected {
                    guard ContinuousClock.now < limit, started.connection.status != .invalid else {
                        throw ControlRouteError.tunnelUnavailable
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            let channel = try await channel()
            _ = try await readStatus(channel)
            stage = "시작 완료"
        }
    }

    func stopVPN() {
        launch("VPN 중지") { [self] in
            if manager == nil, let saved = try await TunnelIPC.existing(providerBundleIdentifier: providerID()) {
                attach(saved)
            }
            try Task.checkCancellation()
            if let active = manager {
                try? await TunnelIPC.setOnDemand(active, enabled: false)
                active.connection.stopVPNTunnel()
            }
            let limit = ContinuousClock.now + .seconds(5)
            while let status = manager?.connection.status, status != .disconnected && status != .invalid {
                guard ContinuousClock.now < limit else { throw ControlRouteError.tunnelUnavailable }
                try await Task.sleep(for: .milliseconds(100))
            }
            manager = nil
            ipc = nil
            vpn = "꺼짐"
            stage = "중지 완료"
        }
    }

    func startEnrollment() {
        guard !busy, UIApplication.shared.applicationState == .active else { return }
        launch("등록 준비") { [self] in
            guard enrollment.startEnrollment() == nil else { throw LabDetail.streamBusy }
            await enrollment.waitForCompletion()
            try Task.checkCancellation()
            switch enrollment.state {
            case .completed: report(.provisionalM2Pending)
            case .failed(let issue): report(issue.labDetail)
            default: throw LabDetail.internalError
            }
        }
    }

    func deleteEnrollment() {
        guard !busy else { return }
        stage = "등록 삭제"
        detail = nil
        enrollment.deleteEnrollment()
        if case .failed(let issue) = enrollment.state {
            report(issue.labDetail)
        } else {
            stage = "등록 삭제 완료"
        }
    }

    func requestSelfTap() {
        requestTap(.center)
    }

    func requestOffCenterTap() {
        requestTap(.offCenter)
    }

    func recordLanding(_ point: ControlLandingPoint) {
        let now = ContinuousClock.now
        guard testing, task?.isCancelled == false, let landingProbe, now < landingProbe.deadline else { return }
        lastLandingPoint = "(\(point.x),\(point.y))"
        landingProbe.receipt.landed(at: now)
    }

    private func requestTap(_ mode: TapReceipt.Mode) {
        guard !busy else { return }
        tapCount = 0
        lastLandingPoint = "-"
        elapsed = 0
        stage = "등록 조회"
        let record: ControlTrustStore.Record
        do {
            record = try store.load()
        } catch {
            report(.failure(error))
            return
        }
        #if MOBILE_DESK_CONTROL_ENGINE
        testing = true
        launch("시험 준비") { [self] in
            for seconds in (1...10).reversed() {
                try Task.checkCancellation()
                stage = "10초 대기 중 (\(seconds)초)"
                try await Task.sleep(for: .seconds(1))
            }
            try Task.checkCancellation()
            try await run(TapReceipt(mode: mode), record: record)
        }
        #else
        stage = "엔진 미지원"
        detail = .unsupported
        #endif
    }

    #if MOBILE_DESK_CONTROL_ENGINE
    private func run(_ receipt: TapReceipt, record: ControlTrustStore.Record) async throws {
        stage = "VPN 확인"
        try await requireWiFi()
        let channel = try await channel()
        let status = try await readStatus(channel)
        guard !status.subnetConflict else { throw ControlRouteError.subnetConflict }
        guard !status.armed else { throw ControlRouteError.routeBusy }
        guard status.ready else { throw ControlRouteError.tunnelUnavailable }
        try Task.checkCancellation()
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { throw LabDetail.windowPanel }
        guard let panel = Panel.current(in: scene) else { throw LabDetail.windowPanel }
        let session = ControlPairingSession(grant: UUID(), deadline: .now + .seconds(50))
        let trust = ControlConnectionTrust(record: record, store: store)
        let wire = session.transport(panel: panel, channel: channel, trust: trust)
        defer { tapCount = receipt.count }
        var cleanup: Task<Void, Never>?
        revoke = {
            cleanup = Task { @MainActor in
                await wire.close()
                await channel.disarm(grantID: session.grant)
            }
        }
        let result: Result<Void, Error>
        do {
            try await connect(session, trust: trust, channel: channel, wire: wire)
            try Task.checkCancellation()
            try checkConnection(session)
            try await tap(session, receipt: receipt, wire: wire)
            result = .success(())
        } catch {
            if error as? ControlPairingError == .provisionalSpoofRejected { report(.provisionalSpoofRejected) }
            result = .failure(error)
        }
        opening = nil
        revoke?()
        revoke = nil
        await cleanup?.value
        let after = await Task { @MainActor in try? await readStatus(channel) }.value
        try Task.checkCancellation()
        try result.get()
        guard after?.armed == false else { throw LabDetail.releaseUnconfirmed }
        guard receivedAt != nil else { throw LabDetail.tapUncertain }
        guard receipt.count == 1 else { throw LabDetail.tapDuplicate }
        stage = receipt.mode == .center ? "탭 1회 수신" : "편심 탭 1회 수신"
    }

    private func checkConnection(_ session: ControlPairingSession) throws {
        _ = try pairingTimeRemaining(session.deadline)
        guard manager?.connection.status == .connected else { throw ControlRouteError.tunnelUnavailable }
    }

    private func connect(_ session: ControlPairingSession, trust: ControlConnectionTrust,
                         channel: TunnelIPC, wire: ControlEngineWireTransport) async throws {
        try checkConnection(session)
        stage = "반사 창 열기"
        let seed = try ControlEngineSocket.controlSeed()
        defer { seed.socket.closeSocket() }
        opening = (session.grant, seed.ports)
        try await channel.open(grantID: session.grant, expiresAt: session.deadline, purpose: .deviceControl)
        stage = "서비스 탐색"
        let primary = try await session.primaryPort(ipc: channel)
        try Task.checkCancellation()
        try checkConnection(session)
        stage = "상호 검증 및 RSD"
        let cachedPath = await DeviceImageCache.shared.cachedBundleDirectory()?.path
        let result = await wire.prepareDetailed(
            primaryPort: primary, trustRecord: trust.record.bytes, ddiPath: cachedPath
        )
        if let reason = result.reason {
            await DeviceImageCache.shared.recordMountFailure(detail: result.detail)
            try trust.checkRejection(reason)
            throw LabDetail.connectionFailure(reason, at: result.stage)
        }
        await DeviceImageCache.shared.clearMountFailure()
    }

    private func tap(_ session: ControlPairingSession, receipt: TapReceipt, wire: ControlEngineWireTransport) async throws {
        stage = receipt.mode == .center ? "중앙 탭" : "편심 탭"
        let step = UUID()
        let deadline = min(session.deadline, .now + .seconds(3))
        landingProbe = (receipt, deadline)
        defer { landingProbe = nil }
        let delivery = await wire.send(step: receipt.mode.step, stepID: step, screenRevision: 0,
                                       boundSourceIP: try wire.boundSourceIP, deadline: deadline)
        guard delivery.stepID == step else { throw LabDetail.tapUncertain }
        guard delivery.outcome == .accepted || delivery.outcome == .submitted else {
            throw LabDetail.block(delivery.reason, tap: true)
        }
        while receipt.count == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        if let first = receipt.first, first < deadline { receivedAt = first }
    }
    #endif
}
#endif
#endif
