import Foundation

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
        pendingClaimIPs: [String: Int64] = [:]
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
    }
}

struct ProxyNotificationRequest: Codable, Sendable, Equatable {
    let id: String
    let kind: String
    let agentID: String
    let channelID: String
    let title: String
    let body: String

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case agentID = "agent_id"
        case channelID = "channel_id"
        case title
        case body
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

enum TunnelCommand: Codable, Sendable, Equatable {
    case status
    case loginURL
    case logout
    case setMacControlPaused(Bool)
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
