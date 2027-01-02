import Foundation
#if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
import UIKit
#endif

enum ControlImageProblem: Sendable, Equatable {
    case missing, mountFailed

    init?(detail: String?) {
        guard let failure = DeviceImageCacheFailure.fromMountDetail(detail) else { return nil }
        self = failure == .ddiNotMounted ? .missing : .mountFailed
    }

    func notice(defaults: UserDefaults) -> String {
        switch self {
        case .missing:
            AppStrings.text("controlImageMissing", defaultValue: "화면 조작에 필요한 개발자 지원 이미지가 이 기기에 없습니다. 기기를 다시 켜거나 iOS를 업데이트하면 없어집니다. 기기를 Mac에 연결하고 Xcode를 열어 준비가 끝나면 다시 요청하세요.", defaults: defaults)
        case .mountFailed:
            AppStrings.text("controlImageMountFailed", defaultValue: "화면 조작에 필요한 개발자 지원 이미지를 준비하지 못했습니다. 인터넷 연결을 확인하고 다시 요청하세요. 계속 안 되면 기기를 Mac에 연결하고 Xcode를 여세요.", defaults: defaults)
        }
    }

    var modelReason: String {
        switch self {
        case .missing:
            "the developer disk image is not mounted on this device, which happens after a restart or an iOS update. Do not try again now. Tell the user to connect the device to a Mac, open Xcode, wait until the device is ready and then ask again"
        case .mountFailed:
            "the developer disk image could not be mounted on this device. Do not try again now. Tell the user to check the internet connection and ask again, and to connect the device to a Mac and open Xcode if it still fails"
        }
    }
}

@MainActor
final class LiveControlDriver: ControlActionDriver {
    struct Connection {
        let transport: ControlEngineWireTransport
        let primaryPort: UInt16
        let trust: ControlConnectionTrust
    }

    struct Attachment {
        let transport: ControlEngineWireTransport
        let credential: LocalAttachCredential
    }

    struct DDIProvider: Sendable {
        let cachedPath: @Sendable () async -> String?
        let fetchFresh: @Sendable (Bool) async -> String?
        let invalidateForRetry: @Sendable () async -> Void
        let recordFailure: @Sendable (String?) async -> Void
        let recordSuccess: @Sendable () async -> Void

        static let live = Self(
            cachedPath: { await DeviceImageCache.shared.cachedBundleDirectory()?.path },
            fetchFresh: { force in try? await DeviceImageCache.shared.ensureBundle(forceRefresh: force)?.path },
            invalidateForRetry: { await DeviceImageCache.shared.invalidateCurrentBundle() },
            recordFailure: { detail in await DeviceImageCache.shared.recordMountFailure(detail: detail) },
            recordSuccess: { await DeviceImageCache.shared.clearMountFailure() }
        )
    }

    typealias Discover = @MainActor (TunnelIPC, UUID, ContinuousClock.Instant) async throws -> Connection
    typealias Attach = @MainActor (TunnelIPC, UUID, ContinuousClock.Instant) async -> Attachment?
    private let ddi: DDIProvider
    private let attach: Attach
    private var binding: (channel: TunnelIPC, id: UUID, discover: Discover)?
    private var transport: ControlEngineWireTransport?
    private var pinned: PinnedControlDriver?
    private var resolver: InstalledAppResolver?
    private var cachedInstalledApps: [InstalledAppEntry]?
    private(set) var closed = false
    private var preparing = false
    private(set) var prepareDetail: String?
    private var frontQuery: Task<Int?, Never>?
    private var appsQuery: Task<[InstalledAppEntry], Never>?
    var isConnected: Bool { pinned != nil && !closed }
    var installedApps: [InstalledAppEntry] { cachedInstalledApps ?? [] }
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    static var lastAttachDiag = "none"

    private static func safeAttachDetail(_ detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return "nil" }
        let prefixes = ["attach_", "rsd_", "disp_", "ddi_"]
        let validChars = detail.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar == "_" || scalar == ":"
        }
        guard detail.count <= 40, validChars, prefixes.contains(where: { detail.hasPrefix($0) }) else {
            return "other"
        }
        return detail
    }
    #endif

    init(ddi: DDIProvider = .live, attach: @escaping Attach = LiveControlDriver.attachToRelay) {
        self.ddi = ddi
        self.attach = attach
    }

    func bind(channel: TunnelIPC, grantID: UUID, discover: @escaping Discover) {
        guard !closed, binding == nil else { return }
        binding = (channel, grantID, discover)
    }

    func prewarm(limit: ContinuousClock.Instant) async -> ControlBlockReason? {
        guard !closed, !Task.isCancelled else { return .cancelled }
        if pinned != nil { return nil }
        return await prepareConnection(limit: limit)
    }

    static func attachToRelay(
        channel: TunnelIPC, grantID: UUID, expiresAt: ContinuousClock.Instant
    ) async -> Attachment? {
        #if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
        guard UnifiedControlTunnel.isEnabled(),
              let panel = ControlEngineWireTransport.Panel.currentOrFallback(),
              let credential = try? await channel.issueLocalAttach() else { return nil }
        let wire = ControlEngineWireTransport(
            connectionGeneration: UUID(), grantID: grantID, expiresAt: expiresAt, panel: panel
        ) { _, _ in throw ControlRouteError.invalidGrant }
        return Attachment(transport: wire, credential: credential)
        #else
        return nil
        #endif
    }

    static func discoverDevice(
        channel: TunnelIPC, grantID: UUID, expiresAt: ContinuousClock.Instant
    ) async throws -> Connection {
        #if MOBILE_DESK_CONTROL_ENGINE && os(iOS)
        let store = ControlTrustStore.default
        let trust = ControlConnectionTrust(record: try store.load(), store: store)
        let session = ControlPairingSession(grant: grantID, deadline: expiresAt)
        let primary = try await session.primaryPort(ipc: channel)
        try Task.checkCancellation()
        guard let panel = ControlEngineWireTransport.Panel.currentOrFallback() else {
            throw ControlEngineBridge.Status.unsupported
        }
        let wire = session.transport(panel: panel, channel: channel, trust: trust)
        return Connection(transport: wire, primaryPort: primary, trust: trust)
        #else
        throw ControlEngineBridge.Status.unsupported
        #endif
    }

    private func attemptConnect(
        binding: (channel: TunnelIPC, id: UUID, discover: Discover),
        limit: ContinuousClock.Instant,
        ddiPath: String?
    ) async throws -> ControlEngineWireTransport.PrepareResult {
        if let attachment = await attach(binding.channel, binding.id, limit) {
            let wire = attachment.transport
            guard !closed, !Task.isCancelled else {
                await wire.close()
                return .init(reason: .cancelled, stage: 0, detail: nil)
            }
            transport = wire
            let attached = await wire.prepareAttached(attachment.credential, ddiPath: ddiPath)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            Self.lastAttachDiag = "st\(attached.stage):\(attached.reason.map { String(describing: $0) } ?? "ok"):\(Self.safeAttachDetail(attached.detail)) fb=\(attached.allowsDirectFallback ? 1 : 0)"
            #endif
            guard !closed, !Task.isCancelled else {
                await resetConnection()
                return .init(reason: .cancelled, stage: 0, detail: nil)
            }
            if attached.reason == nil {
                pinned = PinnedControlDriver(transport: wire)
                return attached
            }
            await resetConnection()
            guard attached.allowsDirectFallback else { return attached }
        } else {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            Self.lastAttachDiag = UnifiedControlTunnel.isEnabled() ? "attach=nil" : "off"
            #endif
        }
        guard !closed, !Task.isCancelled else {
            return .init(reason: .cancelled, stage: 0, detail: nil)
        }
        guard ContinuousClock.now < limit else {
            return .init(reason: .expired, stage: 0, detail: nil)
        }
        let connection = try await binding.discover(binding.channel, binding.id, limit)
        let wire = connection.transport
        guard !closed, !Task.isCancelled else {
            await wire.close()
            return .init(reason: .cancelled, stage: 0, detail: nil)
        }
        transport = wire
        let prepared = await wire.prepareDetailed(
            primaryPort: connection.primaryPort,
            trustRecord: connection.trust.record.bytes,
            ddiPath: ddiPath
        )
        if let reason = prepared.reason {
            if [.trustRejected, .identityMismatch, .identityUnverified].contains(reason) {
                await close()
            } else {
                await resetConnection()
            }
            try connection.trust.checkRejection(reason)
            return prepared
        }
        guard !closed, !Task.isCancelled else {
            await resetConnection()
            return .init(reason: .cancelled, stage: 0, detail: nil)
        }
        pinned = PinnedControlDriver(transport: wire)
        return prepared
    }

    private func prepareConnection(limit: ContinuousClock.Instant) async -> ControlBlockReason? {
        guard !closed, !Task.isCancelled else { return .cancelled }
        guard let binding else { return .unsupported }
        guard !preparing else { return .notArmed }
        preparing = true
        prepareDetail = nil
        defer { preparing = false }
        do {
            let cachedPath = await ddi.cachedPath()
            let first = try await attemptConnect(binding: binding, limit: limit, ddiPath: cachedPath)
            guard let reason = first.reason else {
                await ddi.recordSuccess()
                return nil
            }
            let recoverableMissing = first.detail == "ddi_not_mounted" && cachedPath == nil
            let recoverableBadCache = cachedPath != nil
                && (first.detail == "ddi_digest_mismatch" || first.detail == "ddi_tss_rejected")
            if (recoverableMissing || recoverableBadCache), !closed, !Task.isCancelled, ContinuousClock.now < limit {
                if recoverableBadCache {
                    await ddi.invalidateForRetry()
                }
                if let freshPath = await ddi.fetchFresh(recoverableBadCache),
                   !closed, !Task.isCancelled, ContinuousClock.now < limit {
                    let retry = try await attemptConnect(binding: binding, limit: limit, ddiPath: freshPath)
                    guard let retryReason = retry.reason else {
                        await ddi.recordSuccess()
                        return nil
                    }
                    prepareDetail = retry.detail
                    await ddi.recordFailure(retry.detail)
                    return retryReason
                }
            }
            prepareDetail = first.detail
            await ddi.recordFailure(first.detail)
            return reason
        } catch {
            let fatalPairing = (error as? ControlPairingError).map {
                $0 == .identityUnverified || $0 == .provisionalSpoofRejected
            } ?? false
            if error is ControlTrustError || fatalPairing {
                await close()
            } else {
                await resetConnection()
            }
            if error is CancellationError { return .cancelled }
            if let status = error as? ControlEngineBridge.Status { return status.reason }
            if error is ControlTrustError { return .trustRejected }
            if fatalPairing { return .identityUnverified }
            return .routeLost
        }
    }

    func frontAppPID() async -> Int? {
        if let frontQuery { return await frontQuery.value }
        _ = await appsQuery?.value
        if let frontQuery { return await frontQuery.value }
        guard isConnected, let transport else { return nil }
        let query = Task { await transport.observeFrontAppPID() }
        frontQuery = query
        defer { frontQuery = nil }
        return await query.value
    }

    func loadInstalledApps(limit: ContinuousClock.Instant = .now + .seconds(15)) async -> [InstalledAppEntry] {
        if let cachedInstalledApps { return cachedInstalledApps }
        if let appsQuery { return await appsQuery.value }
        _ = await frontQuery?.value
        if let cachedInstalledApps { return cachedInstalledApps }
        if let appsQuery { return await appsQuery.value }
        guard !closed, !Task.isCancelled, binding != nil else { return [] }
        let query = Task { @MainActor [weak self] () -> [InstalledAppEntry] in
            guard let self, !self.closed, !Task.isCancelled else { return [] }
            if self.pinned == nil {
                guard !self.preparing else { return [] }
                guard await self.prepareConnection(limit: limit) == nil else { return [] }
            }
            guard !self.closed, !Task.isCancelled, let wire = self.transport else { return [] }
            let observation = await wire.observeInstalledApps()
            guard !self.closed, !Task.isCancelled else { return [] }
            guard observation.reason == nil, let apps = try? InstalledAppEntry.parse(observation.data) else {
                return []
            }
            self.cachedInstalledApps = apps
            self.resolver = InstalledAppResolver(installedApps: apps)
            return apps
        }
        appsQuery = query
        defer { appsQuery = nil }
        return await query.value
    }

    func execute(
        _ step: ControlStep, stepID: UUID, screenRevision: Int, deadline: ContinuousClock.Instant
    ) async -> ControlStepDelivery {
        func reject(_ reason: ControlBlockReason) -> ControlStepDelivery {
            .init(stepID: stepID, outcome: .notSent, reason: reason, detail: prepareDetail)
        }
        prepareDetail = nil
        _ = await frontQuery?.value
        _ = await appsQuery?.value
        guard !closed, !Task.isCancelled else { return reject(.cancelled) }
        guard binding != nil else { return reject(.unsupported) }
        guard ContinuousClock.now < deadline else { return reject(.expired) }
        var reopened = false
        if pinned == nil {
            reopened = true
            if let reason = await prepareConnection(limit: deadline) {
                return reject(reason)
            }
        }
        guard pinned != nil else { return reject(.notArmed) }
        let resolved = await resolveStep(step, limit: deadline)
        if let reason = resolved.failure { return reject(reason) }
        guard let runner = pinned else { return reject(.notArmed) }
        let result = await runner.execute(resolved.step, stepID: stepID, screenRevision: screenRevision, deadline: deadline)
        if !reopened, result.outcome == .notSent,
           let reason = result.reason, [.routeLost, .driverFailed, .notArmed].contains(reason),
           !closed, !Task.isCancelled, ContinuousClock.now < deadline {
            await resetConnection()
            if let retryReason = await prepareConnection(limit: deadline) {
                return reject(retryReason)
            }
            let retried = await resolveStep(step, limit: deadline)
            if let reason = retried.failure { return reject(reason) }
            guard let recovered = pinned else { return reject(.notArmed) }
            return await recovered.execute(retried.step, stepID: stepID, screenRevision: screenRevision, deadline: deadline)
        }
        return result
    }

    private func refreshInstalledApps(limit: ContinuousClock.Instant) async {
        guard let wire = transport, !closed, !Task.isCancelled else { return }
        let observation = await wire.observeInstalledApps()
        guard !closed, !Task.isCancelled else { return }
        if observation.reason == nil, let apps = try? InstalledAppEntry.parse(observation.data) {
            cachedInstalledApps = apps
            resolver = InstalledAppResolver(installedApps: apps)
        } else {
            await resetConnection()
            _ = await prepareConnection(limit: limit)
        }
    }

    private func resolveStep(_ step: ControlStep, limit: ContinuousClock.Instant) async -> (step: ControlStep, failure: ControlBlockReason?) {
        let query: String
        switch step {
        case .openApp(_, let bundleID?) where !bundleID.isEmpty:
            return (step, nil)
        case .openApp(let name, _): query = name
        case .openURL(_, let name, _): query = name
        default: return (step, nil)
        }
        if resolver == nil {
            await refreshInstalledApps(limit: limit)
        }
        guard let current = resolver else { return (step, nil) }
        let own = Bundle.main.bundleIdentifier
        var lookup = current.resolve(query, ownBundleID: own)
        if case .notFound = lookup {
            await refreshInstalledApps(limit: limit)
            if let refreshed = resolver {
                lookup = refreshed.resolve(query, ownBundleID: own)
            } else {
                return (step, nil)
            }
        }
        switch lookup {
        case .found(let app):
            switch step {
            case .openApp(let name, _):
                return (.openApp(name: name, bundleID: app.bundleID), nil)
            case .openURL(let url, let name, _):
                return (.openURL(url: url, receiverName: name, receiverBundleID: app.bundleID), nil)
            default:
                return (step, nil)
            }
        case .notFound:
            InstalledAppFeedback.current?.message = lookup.message
            return (step, .unsupported)
        }
    }

    private func resetConnection() async {
        pinned = nil
        resolver = nil
        cachedInstalledApps = nil
        let wire = transport
        transport = nil
        await wire?.close()
    }

    func close() async {
        closed = true
        binding = nil
        await resetConnection()
    }
}
