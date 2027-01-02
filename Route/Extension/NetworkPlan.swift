import Foundation
import NetworkExtension

struct BackendState: Decodable, Sendable {
    var state = "Starting"
    var browseURL = ""
    var tailscaleIPs = [String]()
    var peers = 0
    var peerList = [TailscalePeer]()
    var selfName = ""

    init(
        state: String = "Starting",
        browseURL: String = "",
        tailscaleIPs: [String] = [],
        peers: Int = 0,
        peerList: [TailscalePeer] = [],
        selfName: String = ""
    ) {
        self.state = state
        self.browseURL = browseURL
        self.tailscaleIPs = tailscaleIPs
        self.peers = peers
        self.peerList = peerList
        self.selfName = selfName
    }

    var canRequestLogin: Bool {
        browseURL.isEmpty && state == "NeedsLogin"
    }

    enum CodingKeys: String, CodingKey {
        case state, browseURL, tailscaleIPs, peers, peerList, selfName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "Starting"
        browseURL = try container.decodeIfPresent(String.self, forKey: .browseURL) ?? ""
        tailscaleIPs = try container.decodeIfPresent([String].self, forKey: .tailscaleIPs) ?? []
        peers = try container.decodeIfPresent(Int.self, forKey: .peers) ?? 0
        peerList = try container.decodeIfPresent([TailscalePeer].self, forKey: .peerList) ?? []
        selfName = try container.decodeIfPresent(String.self, forKey: .selfName) ?? ""
    }
}

struct BackendConfiguration: Decodable {
    let addresses: [String]
    let routes: [String]
    let servers: [String]
    let searchDomains: [String]
    let matchDomains: [String]

    var plan: NetworkPlan {
        NetworkPlan(addresses: addresses, routes: routes, servers: servers,
                    searchDomains: searchDomains, matchDomains: matchDomains)
    }
}

extension NetworkPlan {
    static func isLocalReady(bridgeActive: Bool, desired: NetworkPlan, applied: NetworkPlan) -> Bool {
        bridgeActive && !desired.subnetConflict && applied.ipv4Addresses.contains(Self.local)
    }

    func settings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.remote)
        settings.mtu = NSNumber(value: Self.mtu)
        let masks = Array(repeating: Self.hostMask, count: ipv4Addresses.count)
        let ipv4 = NEIPv4Settings(addresses: ipv4Addresses, subnetMasks: masks)
        ipv4.includedRoutes = ipv4Routes.map {
            NEIPv4Route(destinationAddress: $0.address, subnetMask: $0.subnetMask)
        }
        settings.ipv4Settings = ipv4
        if !ipv6Addresses.isEmpty {
            let prefixes = Array(repeating: NSNumber(value: 128), count: ipv6Addresses.count)
            let ipv6 = NEIPv6Settings(addresses: ipv6Addresses, networkPrefixLengths: prefixes)
            ipv6.includedRoutes = ipv6Routes.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.prefixLength))
            }
            settings.ipv6Settings = ipv6
        }
        if !servers.isEmpty {
            let dns = NEDNSSettings(servers: servers)
            dns.searchDomains = searchDomains
            dns.matchDomains = matchDomains
            settings.dnsSettings = dns
        }
        return settings
    }
}

extension NEProviderStopReason {
    var linkEndDetail: String {
        switch self {
        case .userInitiated:
            "user"
        case .superceded:
            "other_vpn"
        case .appUpdate:
            "app_update"
        case .configurationDisabled, .configurationRemoved, .configurationFailed, .providerDisabled, .authenticationCanceled:
            "configuration"
        case .noNetworkAvailable, .unrecoverableNetworkChange:
            "no_network"
        default:
            "other"
        }
    }
}

struct NetworkPlanUpdates {
    enum FollowUp { case done, applyLatest, retry }

    var desired = NetworkPlan()
    private(set) var applied = NetworkPlan()
    private var applying = false

    mutating func begin() -> NetworkPlan? {
        guard !applying, desired != applied else { return nil }
        applying = true
        return desired
    }

    mutating func finish(_ plan: NetworkPlan, succeeded: Bool) -> FollowUp {
        applying = false
        if succeeded { applied = plan }
        guard desired != applied else { return .done }
        return plan == desired ? .retry : .applyLatest
    }
}
