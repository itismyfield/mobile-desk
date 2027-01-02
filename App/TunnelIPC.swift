import Foundation
#if canImport(NetworkExtension)
import NetworkExtension
#endif

struct SavedTaildropFile: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let filename: String
    let size: Int64
    let url: URL
    let modifiedAt: Date?
}

struct TaildropInbox: Sendable {
    let directory: URL
    let isAvailable: Bool

    static var documents: TaildropInbox {
        let info = Bundle.main.infoDictionary ?? [:]
        let visibleInFiles = info["UIFileSharingEnabled"] as? Bool == true
            && info["LSSupportsOpeningDocumentsInPlace"] as? Bool == true
        let shared = Bundle.main.bundleIdentifier.flatMap(TaildropStorage.sharedDirectory(appBundleIdentifier:))
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return TaildropInbox(
            directory: documents.appendingPathComponent("Taildrop", isDirectory: true),
            isAvailable: visibleInFiles && shared != nil
        )
    }

    var savedFileCount: Int {
        savedFiles().count
    }

    func savedFiles() -> [SavedTaildropFile] {
        guard isAvailable else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return []
        }
        let items: [SavedTaildropFile] = urls.compactMap { url in
            let name = url.lastPathComponent
            guard !name.isEmpty, name != ".DS_Store" else { return nil }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else {
                return nil
            }
            return SavedTaildropFile(
                id: name,
                filename: name,
                size: Int64(values.fileSize ?? 0),
                url: url,
                modifiedAt: values.contentModificationDate
            )
        }
        return items.sorted { lhs, rhs in
            let leftDate = lhs.modifiedAt ?? .distantPast
            let rightDate = rhs.modifiedAt ?? .distantPast
            if leftDate != rightDate {
                return leftDate > rightDate
            }
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }
    }

    func move(_ file: TaildropFile) throws {
        guard Self.isValidFilename(file.filename) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var number = 0
        while true {
            let target = directory.appendingPathComponent(Self.numbered(file.filename, number), isDirectory: false)
            do {
                try files.moveItem(at: URL(fileURLWithPath: file.path), to: target)
                return
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    func delete(_ file: SavedTaildropFile) throws {
        guard isAvailable, Self.isValidFilename(file.filename) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let parent = file.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard parent == root, file.url.lastPathComponent == file.filename else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let target = root.appendingPathComponent(file.filename, isDirectory: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard unlink(target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
        }
    }

    private static func isValidFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty, filename != ".", filename != ".." else { return false }
        return !filename.contains("/") && !filename.contains("\\")
    }

    private static func numbered(_ filename: String, _ number: Int) -> String {
        guard number > 0 else { return filename }
        let name = filename as NSString
        let suffix = name.pathExtension.isEmpty ? "" : ".\(name.pathExtension)"
        return "\(name.deletingPathExtension) (\(number))\(suffix)"
    }
}

@MainActor
final class TunnelIPC: TunnelControlMessenger {
    private let ports: (UUID) -> TunnelPorts?
    private let exchange: (Data, Duration) async throws -> Data

    init(ports: @escaping (UUID) -> TunnelPorts?, exchange: @escaping (Data) async throws -> Data) {
        self.ports = ports
        self.exchange = { data, _ in try await exchange(data) }
    }

    private init(ports: @escaping (UUID) -> TunnelPorts?, timedExchange: @escaping (Data, Duration) async throws -> Data) {
        self.ports = ports
        self.exchange = timedExchange
    }

    #if canImport(NetworkExtension)
    convenience init(manager: NETunnelProviderManager, ports: @escaping (UUID) -> TunnelPorts?) {
        self.init(ports: ports, timedExchange: { data, timeoutDuration in
            guard let session = manager.connection as? NETunnelProviderSession, session.status == .connected else {
                throw ControlRouteError.tunnelUnavailable
            }
            let (messages, response) = AsyncStream<Data>.makeStream()
            let timeout = Task {
                try await Task.sleep(for: timeoutDuration)
                response.finish()
            }
            defer {
                timeout.cancel()
                response.finish()
            }
            try session.sendProviderMessage(data) { bytes in
                if let bytes { response.yield(bytes) }
                response.finish()
            }
            for await bytes in messages { return bytes }
            throw ControlRouteError.tunnelUnavailable
        })
    }

    static func providerBundleIdentifier() -> String? {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return nil }
        return Bundle(url: plugins.appendingPathComponent("MobileDeskRoute.appex"))?.bundleIdentifier
    }

    static func existing(providerBundleIdentifier: String) async throws -> NETunnelProviderManager? {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        return managers.first { providerID($0) == providerBundleIdentifier }
    }

    private static func providerID(_ manager: NETunnelProviderManager) -> String? {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
    }

    static func start(providerBundleIdentifier: String) async throws -> NETunnelProviderManager {
        guard !providerBundleIdentifier.isEmpty else { throw ControlRouteError.tunnelUnavailable }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let saved = managers.first { providerID($0) == providerBundleIdentifier }
        let manager = saved ?? NETunnelProviderManager()
        if saved == nil {
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerBundleIdentifier
            configuration.serverAddress = NetworkPlan.remote
            manager.localizedDescription = "Mobile Desk"
            manager.protocolConfiguration = configuration
            manager.isOnDemandEnabled = false
        } else if manager.connection.status == .connected {
            return manager
        }
        if saved == nil || !manager.isEnabled {
            try verifyInterfaces()
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        guard let session = manager.connection as? NETunnelProviderSession,
              providerID(manager) == providerBundleIdentifier else {
            throw ControlRouteError.tunnelUnavailable
        }
        if session.status == .connected || session.status == .connecting || session.status == .reasserting {
            return manager
        }
        guard session.status == .disconnected else {
            throw ControlRouteError.tunnelUnavailable
        }
        try verifyInterfaces()
        try session.startTunnel(options: nil)
        return manager
    }

    static func setOnDemand(_ manager: NETunnelProviderManager, enabled: Bool) async throws {
        try await manager.loadFromPreferences()
        let hasConnectAll = manager.onDemandRules?.count == 1
            && (manager.onDemandRules?.first as? NEOnDemandRuleConnect)?.interfaceTypeMatch == .any
        let alreadyMatched = enabled ? (manager.isOnDemandEnabled && hasConnectAll) : !manager.isOnDemandEnabled
        guard !alreadyMatched else { return }
        if enabled {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            manager.onDemandRules = [rule]
            manager.isOnDemandEnabled = true
        } else {
            manager.isOnDemandEnabled = false
            manager.onDemandRules = nil
        }
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
    }

    private static func verifyInterfaces() throws {
        try Task.checkCancellation()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { throw ControlRouteError.tunnelUnavailable }
        defer { freeifaddrs(list) }
        var node: UnsafeMutablePointer<ifaddrs>? = list
        while let item = node?.pointee {
            node = item.ifa_next
            let flags = item.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  let address = item.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_INET,
                  let mask = item.ifa_netmask else { continue }
            let name = String(cString: item.ifa_name)
            func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            if interfaceConflictsWithLocal(
                name: name,
                isPointToPoint: (flags & UInt32(IFF_POINTOPOINT)) != 0,
                isLoopback: (flags & UInt32(IFF_LOOPBACK)) != 0,
                address: ipv4(address),
                mask: ipv4(mask)
            ) {
                throw ControlRouteError.subnetConflict
            }
        }
    }

    #endif

    static func shouldEnableOnDemand(tailscaleState: String) -> Bool {
        tailscaleState == "Running"
    }

    static func interfaceConflictsWithLocal(
        name: String, isPointToPoint: Bool, isLoopback: Bool, address: UInt32, mask: UInt32
    ) -> Bool {
        guard !isLoopback else { return false }
        if ["utun", "tun", "ipsec", "ppp", "tap"].contains(where: name.hasPrefix) {
            return false
        }
        let effectiveMask = (isPointToPoint || name.hasPrefix("pdp_ip") || mask == 0) ? UInt32.max : mask
        return NetworkPlan.overlapsLocal(address: address, mask: effectiveMask)
    }

    private var generation: UUID?
    private var sequence: UInt64 = 0
    private var window: TunnelReflectionRequest?
    private var busy = false
    private var releasing = false
    private var opening: UUID?
    private var releasePending = false

    private func send(_ command: TunnelCommand, timeout: Duration = .seconds(5)) async throws -> TunnelReply {
        let data = try await exchange(JSONEncoder().encode(command), timeout)
        let reply = try JSONDecoder().decode(TunnelReply.self, from: data)
        if case .rejected(let reason) = reply {
            throw error(reason)
        }
        return reply
    }

    private func error(_ reason: TunnelRejection) -> ControlRouteError {
        switch reason {
        case .unavailable, .unsupportedVersion: .tunnelUnavailable
        case .subnetConflict: .subnetConflict
        case .invalidGrant, .staleGeneration, .outOfOrder: .invalidGrant
        case .expired: .expired
        case .routeBusy, .limitReached: .routeBusy
        }
    }

    func capabilities() async throws -> TunnelCapabilities {
        switch try await send(.capabilities) {
        case .capabilities(let value) where value.version == 2: return value
        default: throw ControlRouteError.tunnelUnavailable
        }
    }

    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
        try await open(grantID: grantID, expiresAt: expiresAt, purpose: .singleCheck)
    }

    func open(grantID: UUID, expiresAt: ContinuousClock.Instant, purpose: TunnelPurpose) async throws {
        try Task.checkCancellation()
        guard window == nil, !busy, !releasing else { throw ControlRouteError.routeBusy }
        guard ContinuousClock.now < expiresAt else { throw ControlRouteError.expired }
        guard let pair = ports(grantID), pair.isValid else { throw ControlRouteError.invalidGrant }
        busy = true
        opening = grantID
        defer {
            busy = false
            opening = nil
        }
        let capabilities = try await capabilities()
        guard opening == grantID else { throw ControlRouteError.invalidGrant }
        try Task.checkCancellation()
        guard ContinuousClock.now < expiresAt else { throw ControlRouteError.expired }
        guard capabilities.purposes.contains(purpose),
              purpose != .deviceControl || (capabilities.supportsDiscovery && capabilities.supportsFollowUp)
        else { throw ControlRouteError.tunnelUnavailable }
        if generation != capabilities.generation {
            generation = capabilities.generation
            sequence = 0
        }
        let request = next(generation: capabilities.generation, grantID: grantID, expiresAt: expiresAt,
                           action: .open(purpose: purpose, ports: pair))
        window = request
        try await apply(request, expected: .applied(purpose: purpose, ports: pair))
    }

    private func next(generation: UUID, grantID: UUID, expiresAt: ContinuousClock.Instant,
                      action: TunnelReflectionAction) -> TunnelReflectionRequest {
        sequence += 1
        return .init(version: 2, generation: generation, grantID: grantID, expiresAt: expiresAt,
                     requestID: UUID(), sequence: sequence, action: action)
    }

    func reflect(_ action: TunnelReflectionAction, grantID: UUID) async throws {
        try Task.checkCancellation()
        guard let window, window.grantID == grantID, !busy, !releasing, !releasePending,
              case .open(.deviceControl, _) = window.action else { throw ControlRouteError.invalidGrant }
        guard ContinuousClock.now < window.expiresAt else { throw ControlRouteError.expired }
        let pair: TunnelPorts?
        switch action {
        case .registerCandidate(_, let ports), .retireCandidate(_, let ports), .selectPrimary(let ports),
             .addPrimaryPair(let ports), .addFollowUpPair(_, let ports):
            pair = ports
        case .selectFollowUp(let primary, _, let ports):
            guard primary >= 49152, primary != 62078, primary != ports.service else { throw ControlRouteError.invalidGrant }
            pair = ports
        case .beginDiscovery(_, let deadline):
            guard ContinuousClock.now < deadline, deadline <= window.expiresAt else { throw ControlRouteError.expired }
            pair = nil
        case .endDiscovery: pair = nil
        case .open, .release: throw ControlRouteError.invalidGrant
        }
        guard pair?.isValid != false else { throw ControlRouteError.invalidGrant }
        busy = true
        defer { busy = false }
        let request = next(generation: window.generation, grantID: grantID, expiresAt: window.expiresAt, action: action)
        try await apply(request, expected: .applied(purpose: .deviceControl, ports: pair))
    }

    private func receipt(_ request: TunnelReflectionRequest) async throws -> TunnelReflectionOutcome {
        guard case .reflection(let value) = try await send(.reflection(request)),
              value.version == request.version, value.generation == request.generation,
              value.grantID == request.grantID, value.requestID == request.requestID,
              value.sequence == request.sequence else { throw ControlRouteError.invalidGrant }
        return value.outcome
    }

    private func apply(_ request: TunnelReflectionRequest, expected: TunnelReflectionOutcome) async throws {
        do {
            let outcome = try await receipt(request)
            if case .rejected(let reason) = outcome { throw error(reason) }
            guard outcome == expected, window?.grantID == request.grantID, !releasing, !releasePending,
                  !Task.isCancelled, ContinuousClock.now < request.expiresAt else { throw ControlRouteError.invalidGrant }
        } catch {
            await disarm(grantID: request.grantID)
            throw error
        }
    }

    func disarm(grantID: UUID) async {
        if opening == grantID { opening = nil }
        guard !releasing else { return }
        releasing = true
        defer { releasing = false }
        if let window, window.grantID == grantID {
            releasePending = true
            let release = next(generation: window.generation, grantID: grantID,
                               expiresAt: window.expiresAt, action: .release)
            if (try? await receipt(release)) == .released {
                self.window = nil
                releasePending = false
            }
        }
    }

    func status() async throws -> TunnelStatus {
        guard case .status(let status) = try await send(.status) else { throw ControlRouteError.tunnelUnavailable }
        return status
    }

    func waitForTailscale(
        throughLogin: Bool, every interval: Duration = .seconds(1),
        isConnected: () -> Bool, update: (TunnelStatus) -> Void
    ) async {
        while true {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, isConnected() else { return }
            guard let current = try? await status() else { continue }
            guard !Task.isCancelled else { return }
            update(current)
            let isFinished = throughLogin
                ? current.state == "Running" && !current.isWaitingForTailscale
                : !current.isWaitingForTailscale
            if isFinished { return }
        }
    }

    func loginURL() async throws -> URL? {
        guard case .loginURL(let url) = try await send(.loginURL) else { throw ControlRouteError.tunnelUnavailable }
        return url
    }

    @discardableResult
    func logout() async throws -> Bool {
        guard case .loggedOut(let serverConfirmed) = try await send(.logout, timeout: .seconds(10)) else {
            throw ControlRouteError.tunnelUnavailable
        }
        return serverConfirmed
    }

    func setMacControlPaused(_ paused: Bool) async throws {
        guard case .macControlUpdated = try await send(.setMacControlPaused(paused)) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    func stopMacControl(
        turn: String,
        homeAgentIDs: @MainActor () -> Set<String> = TunnelIPC.homeAgentIDs,
        dismiss: @MainActor (Set<String>) async -> Void = TunnelIPC.dismissHomeAgents
    ) async throws {
        let displayed = turn.isEmpty ? [] : homeAgentIDs()
        guard case .macControlStopped(let stopped) = try await send(.stopMacControl(turn: turn)) else {
            throw ControlRouteError.tunnelUnavailable
        }
        if stopped && !displayed.isEmpty {
            await dismiss(displayed)
        }
    }

    private static func homeAgentIDs() -> Set<String> {
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        ControlLiveActivityManager.homeAgentIDs
        #else
        []
        #endif
    }

    private static func dismissHomeAgents(_ ids: Set<String>) async {
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        await ControlLiveActivityManager.endHomeAgentImmediate { ids.contains($0) }
        #endif
    }

    func setCallActive(_ active: Bool) async throws {
        guard case .callStateUpdated = try await send(.setCallActive(active)) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    func setActivityPushTokens(_ tokens: ActivityPushTokens) async throws {
        guard case .activityPushTokensUpdated = try await send(.setActivityPushTokens(tokens)) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    static func stopMacControlIfConnected(turn: String) async {
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = providerBundleIdentifier(),
              let manager = try? await existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return }
        try? await TunnelIPC(manager: manager, ports: { _ in nil }).stopMacControl(turn: turn)
        #endif
    }

    static func setActivityPushTokensIfConnected(_ tokens: ActivityPushTokens) async {
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = providerBundleIdentifier(),
              let manager = try? await existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return }
        try? await TunnelIPC(manager: manager, ports: { _ in nil }).setActivityPushTokens(tokens)
        #endif
    }

    func configureProxy(_ configuration: TunnelProxyConfiguration) async throws {
        guard case .proxyConfigured = try await send(.configureProxy(configuration)) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    func openProxyInner(candidatePorts: [UInt16] = [49152]) async throws -> TunnelProxyStatus {
        guard case .proxyInnerOpened(let status) = try await send(
            .openProxyInner(candidatePorts: candidatePorts),
            timeout: .seconds(15)
        ) else {
            throw ControlRouteError.tunnelUnavailable
        }
        return status
    }

    func proxyStatus() async throws -> TunnelProxyStatus {
        guard case .proxyStatus(let status) = try await send(.proxyStatus) else {
            throw ControlRouteError.tunnelUnavailable
        }
        return status
    }

    func clearProxy() async throws {
        guard case .proxyCleared = try await send(.clearProxy) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    func issueLocalAttach() async throws -> LocalAttachCredential {
        guard case .localAttachIssued(let credential) = try await send(.issueLocalAttach, timeout: .seconds(2)) else {
            throw ControlRouteError.tunnelUnavailable
        }
        guard credential.isValid else { throw ControlRouteError.invalidGrant }
        return credential
    }

    func authorizeMacPeer(peerIP: String, peerName: String) async throws -> Int64 {
        guard TunnelProxyConfiguration.isValidIPAddress(peerIP) else {
            throw ControlRouteError.invalidGrant
        }
        guard case .macPeerAuthorized(let expiresAtEpoch) = try await send(
            .authorizeMacPeer(peerIP: peerIP, peerName: peerName)
        ) else {
            throw ControlRouteError.tunnelUnavailable
        }
        return expiresAtEpoch
    }

    func revokeMacPeer(peerIP: String) async throws {
        guard TunnelProxyConfiguration.isValidIPAddress(peerIP) else {
            throw ControlRouteError.invalidGrant
        }
        guard case .macPeerRevoked = try await send(.revokeMacPeer(peerIP: peerIP)) else {
            throw ControlRouteError.tunnelUnavailable
        }
    }

    func setTaildropEnabled(_ enabled: Bool) async throws -> TaildropStatus {
        try await taildrop(.setTaildropEnabled(enabled))
    }

    func receivedFiles() async throws -> TaildropStatus {
        try await taildrop(.listReceivedFiles)
    }

    func clearReceivedFile(id: String) async throws -> TaildropStatus {
        try await taildrop(.clearReceivedFile(id: id))
    }

    func collectReceivedFiles(into inbox: TaildropInbox) async throws -> TaildropStatus {
        var status = try await receivedFiles()
        guard inbox.isAvailable else { return status }
        for file in status.files {
            guard (try? inbox.move(file)) != nil else { continue }
            status = try await clearReceivedFile(id: file.id)
        }
        return status
    }

    private func taildrop(_ command: TunnelCommand) async throws -> TaildropStatus {
        guard case .taildrop(let status) = try await send(command) else {
            throw ControlRouteError.tunnelUnavailable
        }
        return status
    }
}
