import Foundation

struct BridgeProbePeer: Sendable, Hashable {
    let ip: String
    let dnsName: String

    init(ip: String, dnsName: String = "") {
        self.ip = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        self.dnsName = dnsName.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }
}

extension BridgeClient {
    static func isBridgeHealthResponse(statusCode: Int, data: Data, cacheControl: String?) -> Bool {
        guard statusCode == 404 || statusCode == 401 else { return false }
        let hasNoStore = cacheControl?.lowercased().contains("no-store") == true
        guard hasNoStore,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = obj["error"] as? String else {
            return false
        }
        return (statusCode == 404 && code == "not_found")
            || (statusCode == 401 && code == "unauthorized")
    }

    static func probeBridgeResponders(
        ips: [String],
        port: Int = 8446,
        timeout: TimeInterval = 1.5,
        transport: Transport? = nil
    ) async -> Set<String> {
        await probeBridgeResponders(
            peers: ips.map { BridgeProbePeer(ip: $0) },
            port: port,
            timeout: timeout,
            transport: transport
        )
    }

    static func probeBridgeResponders(
        peers: [BridgeProbePeer],
        port: Int = 8446,
        timeout: TimeInterval = 1.5,
        transport: Transport? = nil
    ) async -> Set<String> {
        var uniqueByIP: [String: BridgeProbePeer] = [:]
        for rawPeer in peers {
            let peer = BridgeProbePeer(ip: rawPeer.ip, dnsName: rawPeer.dnsName)
            guard !peer.ip.isEmpty else { continue }
            if let existing = uniqueByIP[peer.ip], !existing.dnsName.isEmpty {
                continue
            }
            uniqueByIP[peer.ip] = peer
        }
        let uniquePeers = Array(uniqueByIP.values)
        guard !uniquePeers.isEmpty, (1...65535).contains(port) else { return [] }
        let boundedTimeout = max(0.1, min(timeout, 5.0))
        let ownedSession: URLSession?
        let probeTransport: Transport
        if let transport {
            ownedSession = nil
            probeTransport = transport
        } else {
            let probeSession = makeSession(requestTimeout: boundedTimeout, resourceTimeout: boundedTimeout)
            ownedSession = probeSession
            probeTransport = { try await probeSession.data(for: $0) }
        }
        defer { ownedSession?.finishTasksAndInvalidate() }
        return await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
            for peer in uniquePeers {
                group.addTask {
                    let ok = await probeSinglePeer(
                        peer: peer,
                        port: port,
                        timeout: boundedTimeout,
                        transport: probeTransport
                    )
                    return ok ? peer.ip : nil
                }
            }
            var responding = Set<String>()
            for await matched in group {
                if let matched {
                    responding.insert(matched)
                }
            }
            return responding
        }
    }

    private static func probeHealthURL(
        _ url: URL,
        timeout: TimeInterval,
        transport: @escaping Transport
    ) async -> Bool {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await transport(req)
            guard let http = response as? HTTPURLResponse else { return false }
            let cacheControl = http.value(forHTTPHeaderField: "Cache-Control")
            return isBridgeHealthResponse(
                statusCode: http.statusCode,
                data: data,
                cacheControl: cacheControl
            )
        } catch {
            return false
        }
    }

    private static func probeSinglePeer(
        peer: BridgeProbePeer,
        port: Int,
        timeout: TimeInterval,
        transport: @escaping Transport
    ) async -> Bool {
        var urls: [URL] = []
        if !peer.dnsName.isEmpty {
            var httpsComps = URLComponents()
            httpsComps.scheme = "https"
            httpsComps.host = peer.dnsName
            httpsComps.port = port
            httpsComps.path = "/health"
            if let url = httpsComps.url {
                urls.append(url)
            }
        }
        let hostForIP = (peer.ip.contains(":") && !peer.ip.hasPrefix("[")) ? "[\(peer.ip)]" : peer.ip
        var httpComps = URLComponents()
        httpComps.scheme = "http"
        httpComps.host = hostForIP
        httpComps.port = port
        httpComps.path = "/health"
        if let url = httpComps.url {
            urls.append(url)
        }
        guard !urls.isEmpty else { return false }
        let probeURLs = urls

        return await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                for url in probeURLs {
                    if Task.isCancelled { return false }
                    if await probeHealthURL(url, timeout: timeout, transport: transport) {
                        return true
                    }
                }
                return false
            }
            group.addTask {
                let ns = UInt64(timeout * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return false
            }

            let matched = await group.next() ?? false
            group.cancelAll()
            return matched
        }
    }
}
