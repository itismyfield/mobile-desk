import Foundation
#if os(iOS) && canImport(NetworkExtension)
import NetworkExtension
#endif

enum TunnelVPNStatus {
    static func isConnected() async -> Bool {
        #if os(iOS) && canImport(NetworkExtension)
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let id = Bundle(url: plugins.appendingPathComponent("MobileDeskRoute.appex"))?.bundleIdentifier,
              let managers = try? await NETunnelProviderManager.loadAllFromPreferences(),
              let manager = managers.first(where: {
                  ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == id
              }) else { return false }
        return manager.connection.status == .connected
        #else
        return true
        #endif
    }

    #if os(iOS) && canImport(NetworkExtension)
    static func connections() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                var edge = TunnelConnectionEdge()
                for await note in NotificationCenter.default.notifications(named: .NEVPNStatusDidChange) {
                    guard let connection = note.object as? NEVPNConnection else { continue }
                    if edge.becameConnected(connection.status == .connected) { continuation.yield() }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    #endif
}

struct TunnelConnectionEdge {
    private var isConnected = false

    mutating func becameConnected(_ now: Bool) -> Bool {
        defer { isConnected = now }
        return now && !isConnected
    }
}

struct TunnelPorts: Codable, Sendable, Equatable {
    let client: UInt16
    let service: UInt16

    var isValid: Bool {
        client != service && [client, service].allSatisfy { $0 >= 49152 && $0 != 62078 }
    }
}

struct TunnelGrant: Codable, Sendable, Equatable {
    let grantID: UUID
    let expiresAt: ContinuousClock.Instant
    let ports: TunnelPorts
}

enum TunnelPurpose: String, Codable, Sendable, Equatable {
    case singleCheck, deviceControl
}

enum TunnelReflectionAction: Codable, Sendable, Equatable {
    case open(purpose: TunnelPurpose, ports: TunnelPorts)
    case beginDiscovery(discoveryID: UUID, deadline: ContinuousClock.Instant)
    case registerCandidate(discoveryID: UUID, ports: TunnelPorts)
    case retireCandidate(discoveryID: UUID, ports: TunnelPorts)
    case endDiscovery(discoveryID: UUID)
    case selectPrimary(ports: TunnelPorts)
    case addPrimaryPair(ports: TunnelPorts)
    case selectFollowUp(primaryService: UInt16, authenticationGeneration: UUID, ports: TunnelPorts)
    case addFollowUpPair(authenticationGeneration: UUID, ports: TunnelPorts)
    case release
}

struct TunnelReflectionRequest: Codable, Sendable, Equatable {
    let version: Int
    let generation: UUID
    let grantID: UUID
    let expiresAt: ContinuousClock.Instant
    let requestID: UUID
    let sequence: UInt64
    let action: TunnelReflectionAction
}

struct TailscalePeer: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let dnsName: String
    let ip: String
    let os: String
    let online: Bool

    init(
        id: String,
        name: String,
        dnsName: String = "",
        ip: String,
        os: String,
        online: Bool
    ) {
        self.id = id
        self.name = name
        self.dnsName = Self.normalizedDNSName(dnsName)
        self.ip = ip
        self.os = os
        self.online = online
    }

    enum CodingKeys: String, CodingKey {
        case id, name, dnsName, ip, os, online
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        let rawDNS = try container.decodeIfPresent(String.self, forKey: .dnsName) ?? ""
        dnsName = Self.normalizedDNSName(rawDNS)
        ip = try container.decode(String.self, forKey: .ip)
        os = try container.decode(String.self, forKey: .os)
        online = try container.decode(Bool.self, forKey: .online)
    }

    private static func normalizedDNSName(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    var bridgeHost: String {
        dnsName.isEmpty ? ip : dnsName
    }

    var isMac: Bool {
        let normalizedOS = os.lowercased()
        if normalizedOS == "macos" || normalizedOS == "darwin" {
            return true
        }
        let normalizedName = name.lowercased()
        return normalizedName.contains("macbook")
            || normalizedName.contains("mac-mini")
            || normalizedName.contains("macmini")
            || normalizedName.contains("imac")
            || normalizedName.contains("mac-studio")
            || normalizedName.contains("mac-pro")
    }

    var isIOS: Bool {
        let normalizedOS = os.lowercased()
        return normalizedOS == "ios" || normalizedOS == "ipados"
    }

    var isAndroid: Bool {
        os.lowercased() == "android"
    }

    static func filterMacPeers(_ peers: [TailscalePeer], keepingIPs: Set<String> = []) -> [TailscalePeer] {
        let computers = peers.filter { !$0.isIOS && !$0.isAndroid }
        let ordered = computers.filter(\.isMac) + computers.filter { !$0.isMac }
        var result: [TailscalePeer] = []
        var seen = Set<String>()
        for peer in ordered where seen.insert(peer.ip).inserted {
            result.append(peer)
        }
        for peer in peers where keepingIPs.contains(peer.ip) && seen.insert(peer.ip).inserted {
            result.append(peer)
        }
        return result
    }

    static func partitionMacPeers(
        _ peers: [TailscalePeer],
        respondingIPs: Set<String>,
        keepingIPs: Set<String> = []
    ) -> TailscalePeerPartition {
        let computers = filterMacPeers(peers, keepingIPs: keepingIPs)
        var kept: [TailscalePeer] = []
        var responding: [TailscalePeer] = []
        var others: [TailscalePeer] = []
        for peer in computers {
            if keepingIPs.contains(peer.ip) {
                kept.append(peer)
            } else if respondingIPs.contains(peer.ip) {
                responding.append(peer)
            } else {
                others.append(peer)
            }
        }
        return TailscalePeerPartition(primary: kept + responding, others: others)
    }
}

struct TailscalePeerPartition: Sendable, Equatable {
    let primary: [TailscalePeer]
    let others: [TailscalePeer]
}

struct TunnelProxyConfiguration: Codable, Sendable, Equatable, CustomStringConvertible {
    let trustData: Data
    let candidatePorts: [UInt16]

    init(trustData: Data, candidatePorts: [UInt16] = [49152]) {
        self.trustData = trustData
        self.candidatePorts = candidatePorts
    }

    static func isValidIPAddress(_ address: String) -> Bool {
        guard !address.isEmpty, !address.utf8.contains(0) else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, address, &v6) == 1
    }

    var description: String { "TunnelProxyConfiguration(redacted)" }
}

struct TunnelLinkEndRecord: Codable, Sendable, Equatable {
    let reason: String
    let detail: String?
    let openedAt: Int64
    let endedAt: Int64
    let lifetimeSecs: UInt64
    let approximate: Bool

    init(
        reason: String,
        detail: String? = nil,
        openedAt: Int64,
        endedAt: Int64,
        lifetimeSecs: UInt64,
        approximate: Bool = false
    ) {
        self.reason = reason
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = (trimmed?.isEmpty == false) ? trimmed : nil
        self.openedAt = openedAt
        self.endedAt = endedAt
        self.lifetimeSecs = lifetimeSecs
        self.approximate = approximate
    }

    enum CodingKeys: String, CodingKey {
        case reason
        case detail
        case openedAt = "opened_at"
        case endedAt = "ended_at"
        case lifetimeSecs = "lifetime_secs"
        case approximate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reason = try container.decode(String.self, forKey: .reason)
        let rawDetail = try container.decodeIfPresent(String.self, forKey: .detail)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
        openedAt = try container.decodeIfPresent(Int64.self, forKey: .openedAt) ?? 0
        endedAt = try container.decodeIfPresent(Int64.self, forKey: .endedAt) ?? 0
        lifetimeSecs = try container.decodeIfPresent(UInt64.self, forKey: .lifetimeSecs) ?? 0
        approximate = try container.decodeIfPresent(Bool.self, forKey: .approximate) ?? false
    }

    func reasonLabel(isKorean: Bool) -> String {
        switch reason {
        case "vpn_stopped":
            switch detail {
            case "other_vpn":
                return isKorean ? "다른 VPN으로 전환" : "Switched VPN"
            case "app_update":
                return isKorean ? "앱 업데이트로 중지" : "Stopped for app update"
            case "configuration":
                return isKorean ? "VPN 설정 변경" : "VPN config changed"
            case "no_network":
                return isKorean ? "네트워크 없음" : "No network"
            default:
                return isKorean ? "VPN 꺼짐" : "VPN stopped"
            }
        case "extension_restarted":
            return isKorean ? "확장 재시작" : "Extension restarted"
        case "peer_closed":
            return isKorean ? "기기 연결 닫힘" : "Closed by device"
        case "configuration_cleared":
            return isKorean ? "기기 등록 해제" : "Enrollment cleared"
        case "error":
            switch detail {
            case "timeout":
                return isKorean ? "연결 시간 초과" : "Timed out"
            case "protocol":
                return isKorean ? "프로토콜 오류" : "Protocol error"
            case "write":
                return isKorean ? "전송 오류" : "Write error"
            default:
                return isKorean ? "연결 오류" : "Connection error"
            }
        default:
            return isKorean ? "연결 끊김" : "Link ended"
        }
    }

    func lifetimeLabel(isKorean: Bool) -> String {
        let secs = lifetimeSecs
        let core: String
        if secs < 60 {
            core = isKorean ? "\(secs)초" : "\(secs)s"
        } else if secs < 3600 {
            let mins = secs / 60
            core = isKorean ? "\(mins)분" : "\(mins)m"
        } else if secs < 86400 {
            let hrs = secs / 3600
            let mins = (secs % 3600) / 60
            if mins == 0 {
                core = isKorean ? "\(hrs)시간" : "\(hrs)h"
            } else {
                core = isKorean ? "\(hrs)시간 \(mins)분" : "\(hrs)h \(mins)m"
            }
        } else {
            let days = secs / 86400
            let hrs = (secs % 86400) / 3600
            if hrs == 0 {
                core = isKorean ? "\(days)일" : "\(days)d"
            } else {
                core = isKorean ? "\(days)일 \(hrs)시간" : "\(days)d \(hrs)h"
            }
        }
        if isKorean {
            return approximate ? "최대 \(core) 유지" : "\(core) 유지"
        }
        return approximate ? "up to \(core)" : "\(core)"
    }

    func formattedSummary(isKorean: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = [
            reasonLabel(isKorean: isKorean),
            lifetimeLabel(isKorean: isKorean),
            Self.timeLabel(endedAt: endedAt, isKorean: isKorean, now: now, calendar: calendar)
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }

    private static func timeLabel(endedAt: Int64, isKorean: Bool, now: Date, calendar: Calendar) -> String? {
        guard endedAt > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(endedAt))
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let hhmm = String(format: "%02d:%02d", hour, minute)
        if calendar.isDate(date, inSameDayAs: now) {
            return isKorean ? "오늘 \(hhmm)" : "Today \(hhmm)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return isKorean ? "어제 \(hhmm)" : "Yesterday \(hhmm)"
        }
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return "\(month)/\(day) \(hhmm)"
    }
}

struct TunnelProxyStatus: Codable, Sendable, Equatable {
    let innerConnected: Bool
    let innerUptimeSecs: UInt64
    let reconnectCount: UInt64
    let controlPaused: Bool
    let clientAttached: Bool
    let attachedPeerIP: String?
    let configured: Bool
    let listenPort: UInt16
    let listenError: String?
    let footprint: UInt64
    let peakFootprint: UInt64
    let authorizedMacIPs: [String]
    let pendingClaimIPs: [String: Int64]
    let linkEnds: [TunnelLinkEndRecord]

    init(
        innerConnected: Bool,
        innerUptimeSecs: UInt64,
        reconnectCount: UInt64,
        controlPaused: Bool = false,
        clientAttached: Bool,
        attachedPeerIP: String? = nil,
        configured: Bool,
        listenPort: UInt16,
        listenError: String? = nil,
        footprint: UInt64,
        peakFootprint: UInt64,
        authorizedMacIPs: [String] = [],
        pendingClaimIPs: [String: Int64] = [:],
        linkEnds: [TunnelLinkEndRecord] = []
    ) {
        self.innerConnected = innerConnected
        self.innerUptimeSecs = innerUptimeSecs
        self.reconnectCount = reconnectCount
        self.controlPaused = controlPaused
        self.clientAttached = clientAttached
        self.attachedPeerIP = attachedPeerIP
        self.configured = configured
        self.listenPort = listenPort
        self.listenError = listenError
        self.footprint = footprint
        self.peakFootprint = peakFootprint
        self.authorizedMacIPs = authorizedMacIPs
        self.pendingClaimIPs = pendingClaimIPs
        self.linkEnds = linkEnds
    }

    enum CodingKeys: String, CodingKey {
        case innerConnected = "inner_connected"
        case innerUptimeSecs = "inner_uptime_secs"
        case reconnectCount = "reconnect_count"
        case controlPaused = "control_paused"
        case clientAttached = "client_attached"
        case attachedPeerIP = "attached_peer_ip"
        case configured
        case listenPort = "listen_port"
        case listenError = "listen_error"
        case footprint
        case peakFootprint = "peak_footprint"
        case authorizedMacIPs = "authorized_mac_ips"
        case pendingClaimIPs = "pending_claim_ips"
        case linkEnds = "link_ends"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        innerConnected = try container.decode(Bool.self, forKey: .innerConnected)
        innerUptimeSecs = try container.decode(UInt64.self, forKey: .innerUptimeSecs)
        reconnectCount = try container.decode(UInt64.self, forKey: .reconnectCount)
        controlPaused = try container.decodeIfPresent(Bool.self, forKey: .controlPaused) ?? false
        clientAttached = try container.decode(Bool.self, forKey: .clientAttached)
        let rawAttached = try container.decodeIfPresent(String.self, forKey: .attachedPeerIP)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        attachedPeerIP = (rawAttached?.isEmpty == false) ? rawAttached : nil
        configured = try container.decode(Bool.self, forKey: .configured)
        listenPort = try container.decode(UInt16.self, forKey: .listenPort)
        let rawError = try container.decodeIfPresent(String.self, forKey: .listenError)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        listenError = (rawError?.isEmpty == false) ? rawError : nil
        footprint = try container.decode(UInt64.self, forKey: .footprint)
        peakFootprint = try container.decode(UInt64.self, forKey: .peakFootprint)
        authorizedMacIPs = try container.decodeIfPresent([String].self, forKey: .authorizedMacIPs) ?? []
        pendingClaimIPs = try container.decodeIfPresent([String: Int64].self, forKey: .pendingClaimIPs) ?? [:]
        linkEnds = try container.decodeIfPresent([TunnelLinkEndRecord].self, forKey: .linkEnds) ?? []
    }

    func withControlPaused(_ paused: Bool) -> TunnelProxyStatus {
        TunnelProxyStatus(
            innerConnected: innerConnected,
            innerUptimeSecs: innerUptimeSecs,
            reconnectCount: reconnectCount,
            controlPaused: paused,
            clientAttached: paused ? false : clientAttached,
            attachedPeerIP: paused ? nil : attachedPeerIP,
            configured: configured,
            listenPort: listenPort,
            listenError: listenError,
            footprint: footprint,
            peakFootprint: peakFootprint,
            authorizedMacIPs: authorizedMacIPs,
            pendingClaimIPs: pendingClaimIPs,
            linkEnds: linkEnds
        )
    }
}

enum TunnelProxyRelayState: Equatable, Sendable {
    case listenerError
    case enrollmentRequired
    case vpnOff
    case paused
    case ready
    case linkNotOpen(needsAirplaneMode: Bool)

    static func resolve(
        vpnConnected: Bool,
        isEnrolled: Bool,
        proxyStatus: TunnelProxyStatus?,
        needsAirplaneMode: Bool
    ) -> TunnelProxyRelayState {
        if vpnConnected, let listenError = proxyStatus?.listenError, !listenError.isEmpty {
            return .listenerError
        }
        guard isEnrolled else {
            return .enrollmentRequired
        }
        guard vpnConnected else {
            return .vpnOff
        }
        if proxyStatus?.controlPaused == true {
            return .paused
        }
        if proxyStatus?.innerConnected == true {
            return .ready
        }
        return .linkNotOpen(needsAirplaneMode: proxyStatus?.innerConnected == false && needsAirplaneMode)
    }
}

struct TunnelProxyStatusSync: Sendable {
    private(set) var status: TunnelProxyStatus?
    private(set) var generation: UInt64 = 0

    mutating func beginFetch() -> UInt64 {
        generation
    }

    @discardableResult
    mutating func applyFetched(_ fetched: TunnelProxyStatus?, startedAt token: UInt64) -> Bool {
        guard token == generation else { return false }
        status = fetched
        return true
    }

    mutating func applyDirect(_ latest: TunnelProxyStatus?) {
        generation &+= 1
        status = latest
    }

    mutating func applyPauseChange(_ paused: Bool) {
        generation &+= 1
        if let current = status {
            status = current.withControlPaused(paused)
        }
    }

    mutating func clear() {
        generation &+= 1
        status = nil
    }
}

struct NotificationOption: Codable, Sendable, Equatable {
    let ordinal: Int
    let label: String
}

struct ProxyNotificationRequest: Codable, Sendable, Equatable {
    let id: String
    let kind: String
    let agentID: String
    let channelID: String
    let title: String
    let body: String
    var options: [NotificationOption]?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case agentID = "agent_id"
        case channelID = "channel_id"
        case title
        case body
        case options
    }
}

struct LocalAttachCredential: Codable, Sendable, Equatable, CustomStringConvertible {
    let port: UInt16
    let token: String

    var isValid: Bool {
        port >= 49152 && port != 62078 && (32...256).contains(token.utf8.count)
            && token.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }

    var description: String { "LocalAttachCredential(redacted)" }
}

struct TaildropFile: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let filename: String
    let size: Int64
    let path: String
    let sender: String
    let receivedAt: Int64
}

struct TaildropStatus: Codable, Sendable, Equatable {
    let enabled: Bool
    let receiving: Int
    let files: [TaildropFile]
}

enum TaildropStorage {
    static func groupIdentifier(appBundleIdentifier: String) -> String {
        "group.\(appBundleIdentifier)"
    }

    static func sharedDirectory(appBundleIdentifier: String) -> URL? {
        #if os(iOS)
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier(appBundleIdentifier: appBundleIdentifier))?
            .appendingPathComponent("Taildrop", isDirectory: true)
        #else
        nil
        #endif
    }
}

enum MacGoalNotification {
    static let identifier = "mobileDesk.ext.macGoal"
    static let category = "mobileDesk.macGoal"
    static let stopAction = "stop_control"
    static let kind = "mac_goal"
}

struct ProxyGoalEvent: Codable, Equatable, Sendable {
    let action: String
    let goal: String
    let isUpdate: Bool

    enum CodingKeys: String, CodingKey {
        case action
        case goal
        case isUpdate = "is_update"
    }

    init(action: String, goal: String = "", isUpdate: Bool = false) {
        self.action = action
        self.goal = goal
        self.isUpdate = isUpdate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try container.decode(String.self, forKey: .action)
        goal = try container.decodeIfPresent(String.self, forKey: .goal) ?? ""
        isUpdate = try container.decodeIfPresent(Bool.self, forKey: .isUpdate) ?? false
    }
}

struct ActivityPushTokens: Codable, Equatable, Sendable, CustomStringConvertible {
    let environment: String
    let bundleID: String
    let pushToStartToken: String
    let activityPushToken: String
    let activityID: String

    var description: String { "ActivityPushTokens(redacted)" }

    enum CodingKeys: String, CodingKey {
        case environment
        case bundleID = "bundle_id"
        case pushToStartToken = "push_to_start_token"
        case activityPushToken = "activity_push_token"
        case activityID = "activity_id"
    }

    init(
        environment: String,
        bundleID: String,
        pushToStartToken: String = "",
        activityPushToken: String = "",
        activityID: String = ""
    ) {
        self.environment = environment
        self.bundleID = bundleID
        self.pushToStartToken = pushToStartToken
        self.activityPushToken = activityPushToken
        self.activityID = activityID
    }
}

enum TunnelCommand: Codable, Sendable, Equatable {
    case status
    case loginURL
    case logout
    case setMacControlPaused(Bool)
    case setCallActive(Bool)
    case setActivityPushTokens(ActivityPushTokens)
    case capabilities
    case reflection(TunnelReflectionRequest)
    case configureProxy(TunnelProxyConfiguration)
    case openProxyInner(candidatePorts: [UInt16])
    case proxyStatus
    case clearProxy
    case authorizeMacPeer(peerIP: String, peerName: String)
    case revokeMacPeer(peerIP: String)
    case issueLocalAttach
    case setTaildropEnabled(Bool)
    case listReceivedFiles
    case clearReceivedFile(id: String)
}

enum TunnelRejection: String, Codable, Sendable {
    case unavailable, subnetConflict, invalidGrant, expired, routeBusy
    case limitReached, unsupportedVersion, staleGeneration, outOfOrder
}

struct TunnelCapabilities: Codable, Sendable, Equatable {
    let version: Int
    let generation: UUID
    let purposes: [TunnelPurpose]
    let supportsDiscovery: Bool
    let supportsFollowUp: Bool
}

enum TunnelReflectionOutcome: Codable, Sendable, Equatable {
    case applied(purpose: TunnelPurpose, ports: TunnelPorts?)
    case released
    case rejected(TunnelRejection)
}

struct TunnelReflectionReceipt: Codable, Sendable, Equatable {
    let version: Int
    let generation: UUID
    let grantID: UUID
    let requestID: UUID
    let sequence: UInt64
    let outcome: TunnelReflectionOutcome
}

struct TunnelStatus: Codable, Sendable, Equatable {
    let state: String
    let selfName: String
    let tailscaleIPs: [String]
    let peers: Int
    let peerList: [TailscalePeer]
    let ready: Bool
    let armed: Bool
    let subnetConflict: Bool
    let txPackets: UInt64
    let rxPackets: UInt64
    let reflectedPackets: UInt64
    let footprint: UInt64
    let peakFootprint: UInt64

    var isWaitingForTailscale: Bool {
        switch state {
        case "", "NoState", "Starting": true
        case "Running": selfName.isEmpty
        default: false
        }
    }

    var controlAddresses: [String] {
        tailscaleIPs.map { $0.contains(":") ? "[\($0)]:49202" : "\($0):49202" }
    }

    init(
        state: String,
        selfName: String = "",
        tailscaleIPs: [String],
        peers: Int,
        peerList: [TailscalePeer] = [],
        ready: Bool,
        armed: Bool,
        subnetConflict: Bool,
        txPackets: UInt64,
        rxPackets: UInt64,
        reflectedPackets: UInt64,
        footprint: UInt64,
        peakFootprint: UInt64
    ) {
        self.state = state
        self.selfName = selfName
        self.tailscaleIPs = tailscaleIPs
        self.peers = peers
        self.peerList = peerList
        self.ready = ready
        self.armed = armed
        self.subnetConflict = subnetConflict
        self.txPackets = txPackets
        self.rxPackets = rxPackets
        self.reflectedPackets = reflectedPackets
        self.footprint = footprint
        self.peakFootprint = peakFootprint
    }

    enum CodingKeys: String, CodingKey {
        case state, selfName, tailscaleIPs, peers, peerList, ready, armed, subnetConflict
        case txPackets, rxPackets, reflectedPackets, footprint, peakFootprint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(String.self, forKey: .state)
        selfName = try container.decodeIfPresent(String.self, forKey: .selfName) ?? ""
        tailscaleIPs = try container.decode([String].self, forKey: .tailscaleIPs)
        peers = try container.decode(Int.self, forKey: .peers)
        peerList = try container.decodeIfPresent([TailscalePeer].self, forKey: .peerList) ?? []
        ready = try container.decode(Bool.self, forKey: .ready)
        armed = try container.decode(Bool.self, forKey: .armed)
        subnetConflict = try container.decode(Bool.self, forKey: .subnetConflict)
        txPackets = try container.decode(UInt64.self, forKey: .txPackets)
        rxPackets = try container.decode(UInt64.self, forKey: .rxPackets)
        reflectedPackets = try container.decode(UInt64.self, forKey: .reflectedPackets)
        footprint = try container.decode(UInt64.self, forKey: .footprint)
        peakFootprint = try container.decode(UInt64.self, forKey: .peakFootprint)
    }
}

enum TunnelReply: Codable, Sendable, Equatable {
    case status(TunnelStatus)
    case loginURL(URL?)
    case loggedOut(serverConfirmed: Bool)
    case macControlUpdated
    case callStateUpdated
    case activityPushTokensUpdated
    case rejected(TunnelRejection)
    case capabilities(TunnelCapabilities)
    case reflection(TunnelReflectionReceipt)
    case proxyConfigured
    case proxyInnerOpened(TunnelProxyStatus)
    case proxyStatus(TunnelProxyStatus)
    case proxyCleared
    case macPeerAuthorized(expiresAtEpoch: Int64)
    case macPeerRevoked
    case localAttachIssued(LocalAttachCredential)
    case taildrop(TaildropStatus)
}

struct NetworkPlan: Equatable, Sendable {
    static let remote = "192.0.2.1"
    static let local = "10.7.0.2"
    static let destination = "10.7.0.1"
    static let hostMask = "255.255.255.255"
    static let mtu = 1280

    struct Route: Equatable, Sendable {
        let address: String
        let prefixLength: Int

        var subnetMask: String {
            let mask = UInt32.max << (32 - prefixLength)
            return [24, 16, 8, 0].map { String((mask >> $0) & 255) }.joined(separator: ".")
        }
    }

    let ipv4Addresses: [String]
    let ipv6Addresses: [String]
    let ipv4Routes: [Route]
    let ipv6Routes: [Route]
    let servers: [String]
    let searchDomains: [String]
    let matchDomains: [String]
    let subnetConflict: Bool

    init(
        addresses: [String] = [], routes: [String] = [], servers: [String] = [],
        searchDomains: [String] = [], matchDomains: [String] = []
    ) {
        ipv4Addresses = addresses.filter(Self.isTailIPv4) + [Self.local]
        ipv6Addresses = addresses.filter(Self.isTailIPv6)
        var v4 = [Route]()
        var v6 = [Route]()
        var conflict = false
        for raw in routes {
            let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let bits = Int(parts[1]), bits > 0 else { continue }
            let address = String(parts[0])
            let route = Route(address: address, prefixLength: bits)
            if (10...32).contains(bits), Self.isTailIPv4(address) {
                v4.append(route)
            } else if (48...128).contains(bits), Self.isTailIPv6(address) {
                v6.append(route)
            } else if bits <= 32, let value = Self.ipv4(address) {
                let mask = UInt32.max << (32 - bits)
                if Self.overlapsLocal(address: value, mask: mask) { conflict = true }
            }
        }
        ipv4Routes = v4 + [Route(address: Self.destination, prefixLength: 32)]
        ipv6Routes = v6
        self.servers = servers.filter { Self.ipv4($0) != nil || Self.ipv6($0) != nil }
        self.searchDomains = searchDomains
        self.matchDomains = matchDomains
        subnetConflict = conflict
    }

    static func overlapsLocal(address: UInt32, mask: UInt32) -> Bool {
        [local, destination].contains { ($0.withCString(inet_addr).bigEndian & mask) == (address & mask) }
    }

    private static func ipv4(_ address: String) -> UInt32? {
        var value = in_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET, address, &value) == 1 else { return nil }
        return UInt32(bigEndian: value.s_addr)
    }

    private static func ipv6(_ address: String) -> in6_addr? {
        var value = in6_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET6, address, &value) == 1 else { return nil }
        return value
    }

    private static func isTailIPv4(_ address: String) -> Bool {
        guard let value = ipv4(address) else { return false }
        return value & 0xffc00000 == 0x64400000
    }

    private static func isTailIPv6(_ address: String) -> Bool {
        guard var value = ipv6(address) else { return false }
        return withUnsafeBytes(of: &value) { $0.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) }
    }
}

enum CallMarker {
    static let prefix = "[[mobiledesk:"
    private static let pattern = #"(?s)\[\[mobiledesk:.*?(?:\]\]+|\z)"#

    static func isPresent(in text: String) -> Bool { text.contains(prefix) }

    static func removed(from text: String) -> String {
        guard isPresent(in: text) else { return text }
        return text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parts(of raw: String) -> (name: String, value: String)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix),
              let range = text.range(of: pattern, options: .regularExpression),
              range == text.startIndex..<text.endIndex, text.hasSuffix("]]") else { return nil }
        let inner = text.dropFirst(prefix.count).dropLast(2)
        guard let colon = inner.firstIndex(of: ":") else { return (String(inner), "") }
        return (String(inner[..<colon]), String(inner[inner.index(after: colon)...]))
    }
}

enum SensitiveTextFilter {
    private static let sensitivePatterns: [NSRegularExpression] = [
        "(?i)(?:-----begin\\s+(?:[a-z0-9 ]+\\s+)?private\\s+key-----)",
        "(?<![A-Za-z0-9_-])sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{16,}(?![A-Za-z0-9_-])",
        "(?<![A-Za-z0-9_])(?:ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,})(?![A-Za-z0-9_])",
        "(?i)(?<![A-Za-z0-9])bearer\\s+[A-Za-z0-9._\\-]{16,}",
        "(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])",
        "(?:비밀\\s*번호|패스워드|(?<!예)비번(?!호)|암호|인증\\s*번호|인증\\s*코드|보안\\s*코드|보안\\s*번호|핀\\s*번호)(?:\\s*(?:은|는|이|가|을|를))?\\s*(?:[:=]|is)?\\s*(?:\\d{3,}|(?=[A-Za-z0-9!@#$%^&*_.-]{4,})[A-Za-z0-9!@#$%^&*_.-]*\\d[A-Za-z0-9!@#$%^&*_.-]*)",
        "(?:비밀\\s*번호|패스워드|(?<!예)비번(?!호)|암호)(?:\\s*(?:은|는)|\\s*(?:[:=]|is))\\s*[A-Za-z][A-Za-z!@#$%^&*_.-]{3,}(?![가-힣])",
        "(?<!\\d)\\d{4,8}\\s*(?:이|가)?\\s*(?:비밀\\s*번호|패스워드|(?<!예)비번(?!호)|암호|인증\\s*번호|인증\\s*코드|보안\\s*코드|핀\\s*번호)",
        "(?i)(?<![a-z0-9])(?:password|passwd|passcode)(?![a-z0-9])\\s*(?:is|was|[:=]|은|는)\\s*['\"]?[A-Za-z0-9!@#$%^&*_.-]{3,}['\"]?",
        "(?i)(?<![a-z0-9])(?:password|passwd|passcode)(?![a-z0-9])\\s+(?=[A-Za-z0-9!@#$%^&*_.-]*[\\d!@#$%^&*])[A-Za-z0-9!@#$%^&*_.-]{3,}",
        "(?i)(?<![a-z0-9])(?:otp|cvv|cvc)(?![a-z0-9])(?:\\s*(?:code|number|번호))?\\s*(?:is|는|은|[:=-])?\\s*\\d{3,8}(?!\\d)",
        "(?i)(?<![a-z0-9])pin(?![a-z0-9])(?:\\s*(?:code|number|번호))?\\s*(?:is|는|은|[:=-])?\\s*\\d{3,8}(?!\\d)",
        "(?i)(?<![a-z0-9])(?:secret|security|verification|one[- ]?time)\\s*(?:pass)?code(?![a-z0-9])\\s*(?:is|는|은|[:=-])?\\s*[A-Za-z0-9-]{3,}"
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let koreanIDPattern = try? NSRegularExpression(pattern: "(?<!\\d)(\\d{6})[\\s-]?([1-8]\\d{6})(?!\\d)")
    private static let cardCandidatePattern = try? NSRegularExpression(pattern: "(?<!\\d)\\d(?:[ -]?\\d){12,18}(?!\\d)")

    static func containsSensitiveData(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for regex in sensitivePatterns {
            if regex.firstMatch(in: text, range: range) != nil {
                return true
            }
        }
        if hasValidKoreanID(text, range: range) {
            return true
        }
        if let cardCandidatePattern {
            let matches = cardCandidatePattern.matches(in: text, range: range)
            for match in matches {
                guard let swiftRange = Range(match.range, in: text) else { continue }
                let slice = text[swiftRange]
                if slice.contains("-") && slice.contains(" ") { continue }
                let digits = slice.compactMap { $0.wholeNumberValue }
                if isPlausibleCardPrefix(digits) && passesLuhn(digits) {
                    return true
                }
            }
        }
        return false
    }

    private static func isPlausibleCardPrefix(_ digits: [Int]) -> Bool {
        guard let first = digits.first else { return false }
        if first == 3 || first == 4 || first == 5 || first == 6 || first == 9 {
            return true
        }
        if first == 2, digits.count >= 4 {
            let prefix4 = digits[0] * 1000 + digits[1] * 100 + digits[2] * 10 + digits[3]
            return (2221...2720).contains(prefix4)
        }
        return false
    }

    private static func hasValidKoreanID(_ text: String, range: NSRange) -> Bool {
        guard let koreanIDPattern else { return false }
        for match in koreanIDPattern.matches(in: text, range: range) {
            guard match.numberOfRanges == 3,
                  let frontRange = Range(match.range(at: 1), in: text),
                  let backRange = Range(match.range(at: 2), in: text) else { continue }
            let front = Array(text[frontRange])
            guard front.count == 6,
                  let yy = Int(String(front[0...1])),
                  let month = Int(String(front[2...3])),
                  let day = Int(String(front[4...5])),
                  let gender = text[backRange].first?.wholeNumberValue else { continue }
            guard (1...12).contains(month), day >= 1 else { continue }
            let century = (gender == 3 || gender == 4 || gender == 7 || gender == 8) ? 2000 : 1900
            let year = century + yy
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            let maxDay: Int
            switch month {
            case 2: maxDay = isLeap ? 29 : 28
            case 4, 6, 9, 11: maxDay = 30
            default: maxDay = 31
            }
            if day <= maxDay {
                return true
            }
        }
        return false
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        for (offset, digit) in digits.reversed().enumerated() {
            if offset % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}
