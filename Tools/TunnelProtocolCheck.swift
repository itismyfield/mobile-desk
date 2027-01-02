#if TUNNEL_PROTOCOL_CHECK
import Foundation
#if TUNNEL_EXTENSION_CHECK && canImport(UserNotifications)
import UserNotifications
#endif
#if TUNNEL_EXTENSION_CHECK && canImport(NetworkExtension)
import NetworkExtension
#endif

@main
@MainActor
enum TunnelProtocolCheck {
    private struct Failure: Error {
        let check: String
    }

    private static func expect(_ passed: Bool, _ check: String) throws {
        guard passed else { throw Failure(check: check) }
    }

    private static func roundTrip<T: Codable & Equatable & Sendable>(_ values: [T]) throws {
        for value in values {
            let encoded = try JSONEncoder().encode(value)
            try expect(JSONDecoder().decode(T.self, from: encoded) == value, "JSON round trip")
        }
    }

    private static let ports = TunnelPorts(client: 53411, service: 49152)
    private static let samplePeer = TailscalePeer(
        id: "node-mbp", name: "MacBook-A", dnsName: "macbook-a.tail.ts.net.", ip: "100.64.0.10", os: "macOS", online: true
    )
    private static let status = TunnelStatus(
        state: "Running", selfName: "mobile-desk.tail.ts.net", tailscaleIPs: ["100.101.0.2"], peers: 1,
        peerList: [samplePeer],
        ready: true, armed: false, subnetConflict: false, txPackets: 11, rxPackets: 12,
        reflectedPackets: 3, footprint: 100, peakFootprint: 150
    )

    private static let localAttach = LocalAttachCredential(port: 49202, token: String(repeating: "a1", count: 32))

    private static let taildropStatus = TaildropStatus(enabled: true, receiving: 1, files: [
        TaildropFile(id: "file-1", filename: "photo.jpg", size: 5, path: "/staging/files/photo.jpg",
                     sender: "MacBook-A", receivedAt: 1800000000)
    ])

    private static func taildropInbox() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging")
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        var staged = try [("1", "photo.jpg"), ("2", "README"), ("3", ".env")].map { id, name in
            let url = staging.appendingPathComponent(name)
            try Data(id.utf8).write(to: url)
            return TaildropFile(id: id, filename: name, size: 1, path: url.path, sender: "", receivedAt: 0)
        }
        staged.append(TaildropFile(id: "4", filename: "missing", size: 1,
                                   path: staging.appendingPathComponent("missing").path, sender: "", receivedAt: 0))
        let ipc = TunnelIPC(ports: { _ in nil }) { data in
            if case .clearReceivedFile(let id) = try JSONDecoder().decode(TunnelCommand.self, from: data) {
                staged.removeAll { $0.id == id }
            }
            return try JSONEncoder().encode(TunnelReply.taildrop(.init(enabled: true, receiving: 0, files: staged)))
        }
        let directory = root.appendingPathComponent("Documents/Taildrop")
        let locked = try await ipc.collectReceivedFiles(into: .init(directory: directory, isAvailable: false))
        try expect(locked.files == staged && staged.count == 4, "unavailable inbox keeps files staged")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["photo.jpg", "photo (1).jpg", "README", ".env"] {
            try Data("kept".utf8).write(to: directory.appendingPathComponent(name))
        }
        let availableInbox = TaildropInbox(directory: directory, isAvailable: true)
        let collected = try await ipc.collectReceivedFiles(into: availableInbox)
        try expect(collected.files.map(\.id) == ["4"], "readable files move once")
        for (name, content) in [("photo.jpg", "kept"), ("photo (2).jpg", "1"), ("README (1)", "2"), (".env (1)", "3")] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            try expect(data == Data(content.utf8), "collected \(name)")
        }
        try Data("ignored".utf8).write(to: directory.appendingPathComponent(".DS_Store"))
        try files.createDirectory(at: directory.appendingPathComponent("nested", isDirectory: true), withIntermediateDirectories: true)
        let saved = availableInbox.savedFiles()
        try expect(saved.count == 7, "savedFiles lists regular files including dotfiles and skips .DS_Store/dirs")
        try expect(saved.contains(where: { $0.filename == ".env (1)" && $0.size == 1 }), "savedFiles includes .env (1)")
        try expect(saved.contains(where: { $0.filename == "photo (2).jpg" && $0.size == 1 }), "savedFiles includes numbered duplicate")
        try expect(TaildropInbox(directory: directory, isAvailable: false).savedFiles().isEmpty, "unavailable inbox returns empty savedFiles")
        let outside = root.appendingPathComponent("outside.txt")
        try Data("stay".utf8).write(to: outside)
        var rejectedInvalidMove = false
        do {
            try availableInbox.move(TaildropFile(id: "5", filename: "../escape.txt", size: 4, path: outside.path, sender: "", receivedAt: 0))
        } catch {
            rejectedInvalidMove = true
        }
        try expect(rejectedInvalidMove && files.fileExists(atPath: outside.path), "move rejects path traversal filename")
        var rejectedOutsideDelete = false
        do {
            try availableInbox.delete(SavedTaildropFile(id: "outside.txt", filename: "outside.txt", size: 4, url: outside, modifiedAt: nil))
        } catch {
            rejectedOutsideDelete = true
        }
        try expect(rejectedOutsideDelete && files.fileExists(atPath: outside.path), "delete rejects file outside inbox")
        let linkURL = directory.appendingPathComponent("link.jpg")
        try files.createSymbolicLink(at: linkURL, withDestinationURL: directory.appendingPathComponent("photo.jpg"))
        try expect(!availableInbox.savedFiles().contains(where: { $0.filename == "link.jpg" }), "savedFiles skips symlinks")
        var rejectedSymlinkDelete = false
        do {
            try availableInbox.delete(SavedTaildropFile(id: "link.jpg", filename: "link.jpg", size: 4, url: linkURL, modifiedAt: nil))
        } catch {
            rejectedSymlinkDelete = true
        }
        try expect(rejectedSymlinkDelete && files.fileExists(atPath: directory.appendingPathComponent("photo.jpg").path), "delete rejects symlink without deleting target")
        var rejectedDirDelete = false
        do {
            try availableInbox.delete(SavedTaildropFile(id: "nested", filename: "nested", size: 0, url: directory.appendingPathComponent("nested"), modifiedAt: nil))
        } catch {
            rejectedDirDelete = true
        }
        try expect(rejectedDirDelete && files.fileExists(atPath: directory.appendingPathComponent("nested").path), "delete rejects directory")
        if let photo2 = saved.first(where: { $0.filename == "photo (2).jpg" }) {
            try availableInbox.delete(photo2)
            try expect(!files.fileExists(atPath: photo2.url.path), "delete removes saved file inside inbox")
            try expect(availableInbox.savedFileCount == 6, "savedFileCount updates after delete")
        } else {
            throw Failure(check: "missing photo (2).jpg in savedFiles")
        }
    }

    static func connectionEdge() throws {
        var edge = TunnelConnectionEdge()
        let seen = [false, true, true, true, false, false, true, true].map { edge.becameConnected($0) }
        try expect(seen == [false, true, false, false, false, false, true, false],
                   "a connection is reported once until it drops")
    }

    private static func waiting(_ state: String, peers: Int = 0, selfName: String = "") -> TunnelStatus {
        TunnelStatus(
            state: state, selfName: selfName, tailscaleIPs: [], peers: peers,
            ready: true, armed: false, subnetConflict: false, txPackets: 0, rxPackets: 0,
            reflectedPackets: 0, footprint: 1, peakFootprint: 1
        )
    }

    @MainActor
    private static func statusWait() async throws {
        final class Engine {
            var replies: [TunnelReply]
            var asked = 0
            var isConnected = true
            init(_ replies: [TunnelReply]) { self.replies = replies }
            func answer(_ data: Data) throws -> Data {
                guard case .status = try JSONDecoder().decode(TunnelCommand.self, from: data) else {
                    throw Failure(check: "waiting reads only the status")
                }
                asked += 1
                let reply = replies.count > 1 ? replies.removeFirst() : replies[0]
                return try JSONEncoder().encode(reply)
            }
        }
        func wait(
            _ engine: Engine, throughLogin: Bool = false, shown: @escaping (TunnelStatus) -> Void = { _ in }
        ) async {
            let ipc = TunnelIPC(ports: { _ in nil }) { try engine.answer($0) }
            await ipc.waitForTailscale(
                throughLogin: throughLogin, every: .milliseconds(1),
                isConnected: { engine.isConnected }, update: shown
            )
        }

        let late = Engine([
            .rejected(.unavailable), .status(waiting("NoState")), .status(waiting("Starting")),
            .status(waiting("Running")), .status(status),
        ])
        var shown: [TunnelStatus] = []
        await wait(late) { shown.append($0) }
        try expect(late.asked == 5, "keep asking until the engine reports the device and its peers")
        try expect(shown.map(\.state) == ["NoState", "Starting", "Running", "Running"] && shown.last == status,
                   "the screen gets the state and Mac list that arrive after an early reply")

        for state in ["NeedsLogin", "NeedsMachineAuth", "Stopped"] {
            let settled = Engine([.status(waiting(state)), .status(status)])
            await wait(settled)
            try expect(settled.asked == 1, "\(state) ends the wait")
        }

        let login = Engine([.status(waiting("NeedsLogin")), .status(waiting("Starting")), .status(status)])
        await wait(login, throughLogin: true)
        try expect(login.asked == 3, "a started sign-in is followed until it finishes")

        let dropped = Engine([.status(waiting("NoState"))])
        await wait(dropped) { _ in dropped.isConnected = false }
        try expect(dropped.asked == 1, "the wait ends when the VPN disconnects")

        let left = Engine([.status(waiting("NoState"))])
        var task: Task<Void, Never>?
        var updates = 0
        task = Task { await wait(left) { _ in updates += 1; task?.cancel() } }
        await task?.value
        try expect(updates == 1 && left.asked == 1, "leaving the screen ends the wait")
    }

    @MainActor
    private static func relayStatusAndPauseSync() async throws {
        func proxy(
            innerConnected: Bool = true,
            controlPaused: Bool = false,
            clientAttached: Bool = false,
            attachedPeerIP: String? = nil,
            listenError: String? = nil
        ) -> TunnelProxyStatus {
            TunnelProxyStatus(
                innerConnected: innerConnected,
                innerUptimeSecs: innerConnected ? 42 : 0,
                reconnectCount: 0,
                controlPaused: controlPaused,
                clientAttached: clientAttached,
                attachedPeerIP: attachedPeerIP,
                configured: true,
                listenPort: 49202,
                listenError: listenError,
                footprint: 1,
                peakFootprint: 1,
                authorizedMacIPs: ["100.64.0.10"]
            )
        }

        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: true, controlPaused: true),
                needsAirplaneMode: false
            ) == .paused,
            "paused wins over connected"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: false, controlPaused: true),
                needsAirplaneMode: true
            ) == .paused,
            "paused wins over link not open on cellular"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: true, controlPaused: false),
                needsAirplaneMode: true
            ) == .ready,
            "ready when connected, enrolled, inner link open, and not paused"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: false, controlPaused: false),
                needsAirplaneMode: true
            ) == .linkNotOpen(needsAirplaneMode: true),
            "cellular without inner link asks for Airplane Mode toggle"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: false, controlPaused: false),
                needsAirplaneMode: false
            ) == .linkNotOpen(needsAirplaneMode: false),
            "non-cellular without inner link does not ask for Airplane Mode"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: nil,
                needsAirplaneMode: true
            ) == .linkNotOpen(needsAirplaneMode: false),
            "unloaded proxy status does not flash Airplane Mode hint early"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: false, isEnrolled: true,
                proxyStatus: nil,
                needsAirplaneMode: true
            ) == .vpnOff,
            "disconnected VPN reports vpnOff"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: false,
                proxyStatus: proxy(innerConnected: true, controlPaused: false),
                needsAirplaneMode: false
            ) == .enrollmentRequired,
            "unenrolled device requires enrollment"
        )
        try expect(
            TunnelProxyRelayState.resolve(
                vpnConnected: true, isEnrolled: true,
                proxyStatus: proxy(innerConnected: false, controlPaused: false, listenError: "bind failed"),
                needsAirplaneMode: false
            ) == .listenerError,
            "listener error takes precedence when VPN is connected"
        )

        let attached = proxy(innerConnected: true, controlPaused: false, clientAttached: true, attachedPeerIP: "100.64.0.10")
        let pausedCopy = attached.withControlPaused(true)
        try expect(
            pausedCopy.controlPaused && pausedCopy.innerConnected && !pausedCopy.clientAttached
                && pausedCopy.attachedPeerIP == nil && pausedCopy.authorizedMacIPs == ["100.64.0.10"],
            "withControlPaused(true) detaches active client while preserving link and peers"
        )
        let resumedCopy = pausedCopy.withControlPaused(false)
        try expect(!resumedCopy.controlPaused && resumedCopy.innerConnected, "withControlPaused(false) clears pause")

        var sync = TunnelProxyStatusSync()
        sync.applyDirect(attached)
        let staleRefreshToken = sync.beginFetch()
        sync.applyPauseChange(true)
        try expect(sync.status?.controlPaused == true, "stop updates cached status immediately")
        try expect(!sync.applyFetched(attached, startedAt: staleRefreshToken),
                   "stale refresh started before Stop cannot overwrite paused state")
        try expect(sync.status?.controlPaused == true, "paused state survives late refresh")

        let postStopToken = sync.beginFetch()
        sync.applyPauseChange(false)
        let resumed = proxy(innerConnected: true, controlPaused: false)
        sync.applyDirect(resumed)
        try expect(!sync.applyFetched(pausedCopy, startedAt: postStopToken),
                   "late post-Stop fetch cannot overwrite subsequent Resume")
        try expect(sync.status?.controlPaused == false, "resumed state survives late Stop fetch")

        var coldSync = TunnelProxyStatusSync()
        let initialToken = coldSync.beginFetch()
        coldSync.applyPauseChange(true)
        try expect(!coldSync.applyFetched(attached, startedAt: initialToken),
                   "Stop during initial load invalidates pre-Stop initial fetch")
        let afterStopToken = coldSync.beginFetch()
        try expect(coldSync.applyFetched(pausedCopy, startedAt: afterStopToken),
                   "fresh fetch started after Stop populates paused status")
        try expect(coldSync.status?.controlPaused == true, "cold sync ends in paused state")

        let beforeDisconnectToken = coldSync.beginFetch()
        coldSync.clear()
        try expect(coldSync.status == nil, "clear wipes cached proxy status on VPN stop")
        try expect(!coldSync.applyFetched(resumed, startedAt: beforeDisconnectToken),
                   "in-flight fetch before VPN stop cannot repopulate status after clear")

        var shouldRejectPause = false
        let ipc = TunnelIPC(ports: { _ in nil }) { data in
            guard case .setMacControlPaused = try JSONDecoder().decode(TunnelCommand.self, from: data) else {
                throw Failure(check: "unexpected command in pause stream check")
            }
            let reply: TunnelReply = shouldRejectPause ? .rejected(.unavailable) : .macControlUpdated
            return try JSONEncoder().encode(reply)
        }

        let streamA = TunnelIPC.macControlPauseChanges()
        let streamB = TunnelIPC.macControlPauseChanges()
        var receivedA: [Bool] = []
        var receivedB: [Bool] = []
        let readerA = Task {
            for await paused in streamA {
                receivedA.append(paused)
                if receivedA.count == 2 { break }
            }
        }
        let readerB = Task {
            for await paused in streamB {
                receivedB.append(paused)
                break
            }
        }
        await Task.yield()

        shouldRejectPause = true
        var rejectedThrew = false
        do {
            try await ipc.setMacControlPaused(true)
        } catch ControlRouteError.tunnelUnavailable {
            rejectedThrew = true
        }
        try expect(rejectedThrew, "rejected pause throws")
        await Task.yield()
        try expect(receivedA.isEmpty && receivedB.isEmpty, "failed pause emits no event")

        shouldRejectPause = false
        try await ipc.setMacControlPaused(true)
        await readerB.value
        try await ipc.setMacControlPaused(false)
        await readerA.value
        try expect(receivedA == [true, false], "live pause stream delivers Stop then Resume in order")
        try expect(receivedB == [true], "second subscriber receives Stop and cleanly unsubscribes")
    }

    static func main() async throws {
        try connectionEdge()
        try await statusWait()
        try await relayStatusAndPauseSync()
        let grant = TunnelGrant(grantID: UUID(), expiresAt: .now + .seconds(30), ports: ports)
        let proxyConfig = TunnelProxyConfiguration(
            trustData: Data([1, 2, 3]),
            candidatePorts: [49152, 55000]
        )
        let proxyStatus = TunnelProxyStatus(
            innerConnected: true, innerUptimeSecs: 120, reconnectCount: 1,
            clientAttached: true, attachedPeerIP: "100.64.0.10",
            configured: true, listenPort: 49202,
            footprint: 11_000_000, peakFootprint: 13_000_000,
            authorizedMacIPs: ["100.64.0.10"],
            pendingClaimIPs: ["100.64.0.20": 1800000600]
        )
        try expect(proxyConfig.description == "TunnelProxyConfiguration(redacted)", "redacted proxy config")
        let statusWithListenErr = Data(#"{"inner_connected":false,"inner_uptime_secs":0,"reconnect_count":0,"client_attached":false,"configured":true,"listen_port":49202,"listen_error":"tcp4:49202: bind failed","footprint":1,"peak_footprint":2}"#.utf8)
        let decodedErrStatus = try JSONDecoder().decode(TunnelProxyStatus.self, from: statusWithListenErr)
        try expect(decodedErrStatus.listenError == "tcp4:49202: bind failed" && decodedErrStatus.authorizedMacIPs.isEmpty && decodedErrStatus.pendingClaimIPs.isEmpty, "decode listen_error and default peer fields")
        let statusWithPeers = Data(#"{"inner_connected":true,"inner_uptime_secs":10,"reconnect_count":0,"client_attached":true,"attached_peer_ip":"100.64.0.10","configured":true,"listen_port":49202,"footprint":1,"peak_footprint":2,"authorized_mac_ips":["100.64.0.10"],"pending_claim_ips":{"100.64.0.20":1800000600}}"#.utf8)
        let decodedWithPeers = try JSONDecoder().decode(TunnelProxyStatus.self, from: statusWithPeers)
        try expect(decodedWithPeers.listenError == nil && decodedWithPeers.attachedPeerIP == "100.64.0.10" && decodedWithPeers.authorizedMacIPs == ["100.64.0.10"] && decodedWithPeers.pendingClaimIPs["100.64.0.20"] == 1800000600 && decodedWithPeers.linkEnds.isEmpty, "decode authorizedMacIPs and pendingClaimIPs and empty legacy link_ends")
        let statusWithLinkEnds = Data(#"{"inner_connected":false,"inner_uptime_secs":0,"reconnect_count":2,"client_attached":false,"configured":true,"listen_port":49202,"footprint":1,"peak_footprint":2,"link_ends":[{"reason":"vpn_stopped","detail":"user","opened_at":1800000000,"ended_at":1800011520,"lifetime_secs":11520},{"reason":"extension_restarted","opened_at":1799990000,"ended_at":1799993600,"lifetime_secs":3600,"approximate":true}]}"#.utf8)
        let decodedWithLinkEnds = try JSONDecoder().decode(TunnelProxyStatus.self, from: statusWithLinkEnds)
        try expect(decodedWithLinkEnds.linkEnds.count == 2 && decodedWithLinkEnds.linkEnds[0].reason == "vpn_stopped" && decodedWithLinkEnds.linkEnds[0].detail == "user" && decodedWithLinkEnds.linkEnds[0].lifetimeSecs == 11520 && !decodedWithLinkEnds.linkEnds[0].approximate, "decode exact link_ends record")
        try expect(decodedWithLinkEnds.linkEnds[1].reason == "extension_restarted" && decodedWithLinkEnds.linkEnds[1].detail == nil && decodedWithLinkEnds.linkEnds[1].approximate, "decode approximate link_ends record")
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let refNow = Date(timeIntervalSince1970: 1800012000)
        let koSummary = decodedWithLinkEnds.linkEnds[0].formattedSummary(isKorean: true, now: refNow, calendar: utcCal)
        let enSummary = decodedWithLinkEnds.linkEnds[0].formattedSummary(isKorean: false, now: refNow, calendar: utcCal)
        try expect(koSummary.contains("VPN 꺼짐") && koSummary.contains("3시간 12분 유지") && koSummary.contains("오늘 "), "Korean exact link end summary: \(koSummary)")
        try expect(enSummary.contains("VPN stopped") && enSummary.contains("3h 12m") && enSummary.contains("Today "), "English exact link end summary: \(enSummary)")
        let koApprox = decodedWithLinkEnds.linkEnds[1].formattedSummary(isKorean: true, now: refNow, calendar: utcCal)
        let enApprox = decodedWithLinkEnds.linkEnds[1].formattedSummary(isKorean: false, now: refNow, calendar: utcCal)
        try expect(koApprox.contains("확장 재시작") && koApprox.contains("최대 1시간 유지"), "Korean approximate summary: \(koApprox)")
        try expect(enApprox.contains("Extension restarted") && enApprox.contains("up to 1h"), "English approximate summary: \(enApprox)")
        try expect(samplePeer.dnsName == "macbook-a.tail.ts.net", "TailscalePeer trims trailing dot from dnsName")
        try expect(samplePeer.bridgeHost == "macbook-a.tail.ts.net", "TailscalePeer bridgeHost prefers dnsName")
        let ipOnlyPeer = TailscalePeer(id: "node-ip", name: "Mac-mini", ip: "100.64.0.20", os: "macOS", online: true)
        try expect(ipOnlyPeer.dnsName.isEmpty && ipOnlyPeer.bridgeHost == "100.64.0.20", "TailscalePeer bridgeHost falls back to ip")
        let decodedLegacyPeer = try JSONDecoder().decode(
            TailscalePeer.self,
            from: Data(#"{"id":"p-old","name":"Mac-mini","ip":"100.64.0.20","os":"macOS","online":true}"#.utf8)
        )
        try expect(decodedLegacyPeer.dnsName.isEmpty && decodedLegacyPeer.bridgeHost == "100.64.0.20", "legacy TailscalePeer JSON without dnsName")
        let decodedDNSPeer = try JSONDecoder().decode(
            TailscalePeer.self,
            from: Data(#"{"id":"p-new","name":"MacBook-A","dnsName":"macbook-a.example.ts.net.","ip":"100.64.0.10","os":"macOS","online":true}"#.utf8)
        )
        try expect(decodedDNSPeer.dnsName == "macbook-a.example.ts.net" && decodedDNSPeer.bridgeHost == "macbook-a.example.ts.net", "TailscalePeer decodes and normalizes dnsName")
        let filteredComputers = TailscalePeer.filterMacPeers([
            TailscalePeer(id: "1", name: "iPhone", ip: "100.64.0.2", os: "iOS", online: true),
            TailscalePeer(id: "2", name: "Pixel", ip: "100.64.0.3", os: "android", online: true),
            TailscalePeer(id: "3", name: "linux-box", ip: "100.64.0.30", os: "linux", online: true),
            TailscalePeer(id: "4", name: "MacBook-A", ip: "100.64.0.10", os: "macOS", online: true),
            TailscalePeer(id: "5", name: "windows-a", ip: "100.64.0.40", os: "windows", online: true),
            TailscalePeer(id: "6", name: "Mac-mini", ip: "100.64.0.20", os: "macOS", online: false)
        ], keepingIPs: ["100.64.0.2"])
        try expect(
            filteredComputers.map(\.ip) == ["100.64.0.10", "100.64.0.20", "100.64.0.30", "100.64.0.40", "100.64.0.2"],
            "show all non-iOS/non-Android computers with macOS first and preserve kept IPs"
        )
        let fallbackEmptyOS = TailscalePeer.filterMacPeers([
            TailscalePeer(id: "1", name: "iPhone", ip: "100.64.0.2", os: "iOS", online: true),
            TailscalePeer(id: "2", name: "workstation", ip: "100.64.0.30", os: "", online: true)
        ])
        try expect(fallbackEmptyOS.map(\.ip) == ["100.64.0.30"], "include computers when OS metadata empty")
        let partitioned = TailscalePeer.partitionMacPeers([
            TailscalePeer(id: "1", name: "iPhone", ip: "100.64.0.2", os: "iOS", online: true),
            TailscalePeer(id: "2", name: "lab-macbook", ip: "100.64.0.11", os: "macOS", online: true),
            TailscalePeer(id: "3", name: "Mac-mini", ip: "100.64.0.20", os: "macOS", online: true),
            TailscalePeer(id: "4", name: "MacBook-A", ip: "100.64.0.10", os: "macOS", online: true),
            TailscalePeer(id: "5", name: "homeassistant", ip: "100.64.0.30", os: "linux", online: true),
            TailscalePeer(id: "6", name: "server-01", ip: "100.64.0.31", os: "linux", online: true)
        ], respondingIPs: ["100.64.0.20"], keepingIPs: ["100.64.0.10"])
        try expect(
            partitioned.primary.map(\.name) == ["MacBook-A", "Mac-mini"],
            "primary partition keeps authorized peers first then Bridge responders"
        )
        try expect(
            partitioned.others.map(\.name) == ["lab-macbook", "homeassistant", "server-01"],
            "non-responding computers tucked into others partition"
        )
        let commands: [TunnelCommand] = [
            .setMacControlPaused(true), .status, .loginURL, .logout,
            .configureProxy(proxyConfig), .openProxyInner(candidatePorts: [49152]), .proxyStatus, .clearProxy,
            .authorizeMacPeer(peerIP: "100.64.0.10", peerName: "MacBook-A"),
            .revokeMacPeer(peerIP: "100.64.0.10"), .issueLocalAttach,
            .setTaildropEnabled(false), .listReceivedFiles, .clearReceivedFile(id: "file-1")
        ]
        let replies: [TunnelReply] = [
            .macControlUpdated,
            .status(status), .loginURL(nil), .loginURL(URL(string: "about:blank")),
            .loggedOut(serverConfirmed: true), .loggedOut(serverConfirmed: false),
            .proxyConfigured, .proxyInnerOpened(proxyStatus), .proxyStatus(proxyStatus), .proxyCleared,
            .macPeerAuthorized(expiresAtEpoch: 1800000600), .macPeerRevoked,
            .localAttachIssued(localAttach), .taildrop(taildropStatus),
            .rejected(.invalidGrant), .rejected(.expired), .rejected(.unavailable),
            .rejected(.subnetConflict), .rejected(.routeBusy)
        ]
        try roundTrip(commands)
        try roundTrip(replies)
        try localAttachFormat()
        let legacyStatus = Data(#"{"state":"Running","tailscaleIPs":[],"peers":0,"ready":true,"armed":false,"subnetConflict":false,"txPackets":0,"rxPackets":0,"reflectedPackets":0,"footprint":0,"peakFootprint":0}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(TunnelStatus.self, from: legacyStatus)
        try expect(decodedLegacy.selfName.isEmpty && decodedLegacy.peerList.isEmpty && decodedLegacy.ready, "legacy status without selfName or peerList")
        try expect(!TunnelPorts(client: 49152, service: 49152).isValid, "same ports")
        try expect(!TunnelPorts(client: 49152, service: 62078).isValid, "lockdown port")
        try expect(!TunnelPorts(client: 80, service: 49152).isValid, "low port")
        try networkPlan()
        try await combined()
        try await taildropInbox()
        try await v2(grant)
        #if TUNNEL_EXTENSION_CHECK
        try packets(grant)
        try macGoalPresenter()
        try decisionNotification()
        try discovery()
        try services()
        try lifetime()
        try await extensionIPC(grant)
        #endif
        print("TunnelProtocolCheck passed")
    }

    private static func localAttachFormat() throws {
        try expect(JSONEncoder().encode(TunnelCommand.issueLocalAttach) == Data(#"{"issueLocalAttach":{}}"#.utf8),
                   "issueLocalAttach wire format")
        let issued = Data(#"{"localAttachIssued":{"_0":{"port":49202,"token":"\#(localAttach.token)"}}}"#.utf8)
        try expect(JSONDecoder().decode(TunnelReply.self, from: issued) == .localAttachIssued(localAttach),
                   "localAttachIssued wire format")
        try expect(localAttach.isValid, "issued credential")
        try expect(!"\(TunnelReply.localAttachIssued(localAttach))".contains(localAttach.token), "redacted local attach reply")
        for (port, token) in [
            (80, localAttach.token), (62078, localAttach.token), (49202, ""),
            (49202, String(repeating: "a", count: 31)), (49202, String(repeating: "a", count: 257)),
            (49202, localAttach.token + " ")
        ] as [(UInt16, String)] {
            try expect(!LocalAttachCredential(port: port, token: token).isValid, "invalid local attach credential")
        }
    }

    private static func networkPlan() throws {
        let tail = "100.101.0.2"
        let v6 = "fd7a:115c:a1e0::2"
        let plan = NetworkPlan(
            addresses: ["10.7.0.2", "192.0.2.20", v6, tail, "100.127.255.254", "100.128.0.1", "10.7.0.2"],
            routes: [
                "0.0.0.0/0", "::/0", "0.0.0.0/1", "128.0.0.0/1", "100.64.0.0/10", "fd7a:115c:a1e0::/48",
                "100.101.0.3/32", "100.64.0.0/33", "fd7a:115c:a1e0::/129", "bad/32", "10.7.0.1/32"
            ],
            servers: ["100.100.100.100"], searchDomains: ["lab.test"], matchDomains: ["lab.test"]
        )
        try expect(plan.ipv4Addresses == [tail, "100.127.255.254", "10.7.0.2"], "IPv4 source order")
        try expect(plan.ipv6Addresses == [v6], "IPv6 addresses")
        try expect(plan.ipv4Routes.map(\.address) == ["100.64.0.0", "100.101.0.3", "10.7.0.1"], "IPv4 routes")
        try expect(plan.ipv4Routes.map(\.prefixLength) == [10, 32, 32], "IPv4 prefix lengths")
        try expect(plan.ipv4Routes.map(\.subnetMask) == ["255.192.0.0", "255.255.255.255", "255.255.255.255"], "masks")
        try expect(plan.ipv6Routes == [.init(address: "fd7a:115c:a1e0::", prefixLength: 48)], "IPv6 routes")
        try expect(NetworkPlan().ipv4Addresses == ["10.7.0.2"], "before login")
        try expect(NetworkPlan(routes: ["10.7.0.0/24"]).subnetConflict, "overlapping subnet")
        try expect(!NetworkPlan(routes: ["100.64.0.0/10", "10.7.0.4/30"]).subnetConflict, "separate subnet")
        func ipv4(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
            (a << 24) | (b << 16) | (c << 8) | d
        }
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "utun4", isPointToPoint: true, isLoopback: false,
            address: ipv4(10, 7, 0, 2), mask: ipv4(255, 255, 255, 255)
        ), "vpn utun ignored even on local address")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "ipsec0", isPointToPoint: true, isLoopback: false,
            address: ipv4(10, 7, 0, 1), mask: ipv4(255, 0, 0, 0)
        ), "cellular ipsec ignored")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "pdp_ip0", isPointToPoint: true, isLoopback: false,
            address: ipv4(10, 42, 1, 5), mask: ipv4(255, 0, 0, 0)
        ), "cellular 10/8 host does not false conflict")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "pdp_ip0", isPointToPoint: true, isLoopback: false,
            address: ipv4(10, 42, 1, 5), mask: 0
        ), "cellular zero mask non-overlapping host clean")
        try expect(TunnelIPC.interfaceConflictsWithLocal(
            name: "pdp_ip0", isPointToPoint: true, isLoopback: false,
            address: ipv4(10, 7, 0, 1), mask: 0
        ), "cellular exact 10.7.0.1 host conflicts even with zero mask")
        try expect(TunnelIPC.interfaceConflictsWithLocal(
            name: "en0", isPointToPoint: false, isLoopback: false,
            address: ipv4(10, 7, 0, 50), mask: ipv4(255, 255, 255, 0)
        ), "wifi overlapping 10.7.0.0/24 conflicts")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "en0", isPointToPoint: false, isLoopback: false,
            address: ipv4(192, 168, 1, 50), mask: ipv4(255, 255, 255, 0)
        ), "wifi 192.168.1/24 clean")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "en0", isPointToPoint: false, isLoopback: false,
            address: ipv4(10, 7, 0, 50), mask: 0
        ), "zero netmask non-local host clean")
        try expect(TunnelIPC.interfaceConflictsWithLocal(
            name: "en0", isPointToPoint: false, isLoopback: false,
            address: ipv4(10, 7, 0, 1), mask: 0
        ), "zero netmask exact local host conflicts")
        try expect(!TunnelIPC.interfaceConflictsWithLocal(
            name: "lo0", isPointToPoint: false, isLoopback: true,
            address: ipv4(10, 7, 0, 1), mask: ipv4(255, 255, 255, 255)
        ), "loopback ignored")
        try expect(TunnelIPC.shouldEnableOnDemand(tailscaleState: "Running"), "running enables on-demand")
        try expect(!TunnelIPC.shouldEnableOnDemand(tailscaleState: "NeedsLogin"), "needs login keeps on-demand off")
        try expect(!TunnelIPC.shouldEnableOnDemand(tailscaleState: "Starting"), "starting keeps on-demand off")
        try expect(!TunnelIPC.shouldEnableOnDemand(tailscaleState: "Stopped"), "stopped keeps on-demand off")
        try expect(!TunnelIPC.shouldEnableOnDemand(tailscaleState: ""), "empty keeps on-demand off")
        #if TUNNEL_EXTENSION_CHECK && canImport(NetworkExtension)
        let settings = plan.settings()
        try expect(settings.ipv4Settings?.addresses == plan.ipv4Addresses, "provider IPv4 order")
        try expect(settings.ipv4Settings?.subnetMasks == Array(repeating: "255.255.255.255", count: 3), "provider /32")
        try expect(settings.ipv4Settings?.includedRoutes?.map(\.destinationAddress) == plan.ipv4Routes.map(\.address), "provider routes")
        try expect(settings.ipv4Settings?.includedRoutes?.last?.destinationSubnetMask == "255.255.255.255", "local route")
        try expect(settings.ipv6Settings?.includedRoutes?.count == 1, "IPv6 settings")
        try expect(settings.dnsSettings?.matchDomains == ["lab.test"], "split DNS")
        let unlogged = NetworkPlan()
        let tailPlan = NetworkPlan(addresses: [tail], routes: ["100.64.0.0/10"])
        let conflict = NetworkPlan(routes: ["10.7.0.0/24"])
        try expect(NetworkPlan.isLocalReady(bridgeActive: true, desired: unlogged, applied: unlogged), "unlogged local ready")
        try expect(NetworkPlan.isLocalReady(bridgeActive: true, desired: tailPlan, applied: unlogged), "local ready while applying tailscale")
        try expect(NetworkPlan.isLocalReady(bridgeActive: true, desired: tailPlan, applied: tailPlan), "logged local ready")
        try expect(!NetworkPlan.isLocalReady(bridgeActive: true, desired: conflict, applied: unlogged), "subnet conflict blocks local")
        try expect(!NetworkPlan.isLocalReady(bridgeActive: false, desired: unlogged, applied: unlogged), "inactive bridge not ready")
        let decodedState = try JSONDecoder().decode(
            BackendState.self,
            from: Data(#"{"state":"Running","browseURL":"","tailscaleIPs":["100.101.0.2"],"peers":1,"peerList":[{"id":"p1","name":"MacBook-A","dnsName":"macbook-a.tail.ts.net","ip":"100.64.0.10","os":"macOS","online":true}],"selfName":"mobile-desk.tail.ts.net"}"#.utf8)
        )
        try expect(decodedState.selfName == "mobile-desk.tail.ts.net" && decodedState.peers == 1 && decodedState.peerList.count == 1 && decodedState.peerList[0].name == "MacBook-A" && decodedState.peerList[0].dnsName == "macbook-a.tail.ts.net", "backend state selfName and peerList with dnsName")
        let decodedLegacyState = try JSONDecoder().decode(
            BackendState.self,
            from: Data(#"{"state":"Running","browseURL":"","tailscaleIPs":["100.101.0.2"],"peers":0,"selfName":"mobile-desk.tail.ts.net"}"#.utf8)
        )
        try expect(decodedLegacyState.peerList.isEmpty, "backend state default peerList")
        try expect(!BackendState(state: "Starting").canRequestLogin, "starting blocks login request")
        try expect(!BackendState(state: "Running").canRequestLogin, "running blocks login request")
        try expect(BackendState(state: "NeedsLogin").canRequestLogin, "needs login allows login request")
        try expect(!BackendState(state: "NeedsLogin", browseURL: "https://login.tailscale.com/a/1").canRequestLogin, "existing url skips login request")
        try expect(NEProviderStopReason.userInitiated.linkEndDetail == "user", "stop reason user")
        try expect(NEProviderStopReason.superceded.linkEndDetail == "other_vpn", "stop reason other_vpn")
        try expect(NEProviderStopReason.appUpdate.linkEndDetail == "app_update", "stop reason app_update")
        try expect(NEProviderStopReason.configurationDisabled.linkEndDetail == "configuration", "stop reason configuration")
        try expect(NEProviderStopReason.noNetworkAvailable.linkEndDetail == "no_network", "stop reason no_network")
        try expect(NEProviderStopReason.idleTimeout.linkEndDetail == "other", "stop reason other")
        #endif
    }

    private static func v2(_ grant: TunnelGrant) async throws {
        let generation = UUID()
        let features = TunnelCapabilities(version: 2, generation: generation, purposes: [.deviceControl, .singleCheck],
                                          supportsDiscovery: true, supportsFollowUp: true)
        let discovery = UUID()
        let auth = UUID()
        let follow = TunnelPorts(client: 55555, service: 55556)
        let actions: [TunnelReflectionAction] = [
            .open(purpose: .deviceControl, ports: ports),
            .beginDiscovery(discoveryID: discovery, deadline: grant.expiresAt),
            .registerCandidate(discoveryID: discovery, ports: ports),
            .retireCandidate(discoveryID: discovery, ports: ports),
            .endDiscovery(discoveryID: discovery),
            .selectPrimary(ports: ports), .addPrimaryPair(ports: ports),
            .selectFollowUp(primaryService: ports.service, authenticationGeneration: auth, ports: follow),
            .addFollowUpPair(authenticationGeneration: auth, ports: follow), .release
        ]
        try roundTrip([TunnelCommand.capabilities])
        try roundTrip([TunnelReply.capabilities(features), .rejected(.limitReached), .rejected(.unsupportedVersion),
                       .rejected(.staleGeneration), .rejected(.outOfOrder)])
        var requests = [TunnelReflectionRequest]()
        var corrupt = false
        var dropRelease = false
        let ipc = TunnelIPC(ports: { _ in ports }) { data in
            let command = try JSONDecoder().decode(TunnelCommand.self, from: data)
            if command == .capabilities { return try JSONEncoder().encode(TunnelReply.capabilities(features)) }
            guard case .reflection(let request) = command else { throw Failure(check: "unexpected v1 request") }
            requests.append(request)
            let outcome: TunnelReflectionOutcome
            switch request.action {
            case .release:
                if dropRelease { throw ControlRouteError.tunnelUnavailable }
                outcome = .released
            case .beginDiscovery, .endDiscovery: outcome = .applied(purpose: .deviceControl, ports: nil)
            case .selectFollowUp, .addFollowUpPair: outcome = .applied(purpose: .deviceControl, ports: follow)
            default: outcome = .applied(purpose: .deviceControl, ports: ports)
            }
            let reply = TunnelReflectionReceipt(version: 2, generation: generation, grantID: request.grantID,
                requestID: corrupt && request.action != .release ? UUID() : request.requestID,
                sequence: request.sequence, outcome: outcome)
            return try JSONEncoder().encode(TunnelReply.reflection(reply))
        }
        try await ipc.open(grantID: grant.grantID, expiresAt: grant.expiresAt, purpose: .deviceControl)
        for action in actions.dropFirst().dropLast() { try await ipc.reflect(action, grantID: grant.grantID) }
        await ipc.disarm(grantID: grant.grantID)
        try expect(requests.map(\.action) == actions && Set(requests.map(\.requestID)).count == actions.count, "v2 actions")
        for (index, request) in requests.enumerated() {
            try expect(request.sequence == UInt64(index + 1) && request.version == 2 && request.generation == generation &&
                       request.grantID == grant.grantID && request.expiresAt == grant.expiresAt, "request binding")
        }
        corrupt = true
        dropRelease = true
        do {
            try await ipc.open(grantID: UUID(), expiresAt: grant.expiresAt, purpose: .deviceControl)
            throw Failure(check: "uncorrelated receipt")
        } catch ControlRouteError.invalidGrant {}
        try expect(requests.last?.action == .release, "mismatched receipt triggers release")
        do {
            try await ipc.open(grantID: UUID(), expiresAt: grant.expiresAt, purpose: .deviceControl)
            throw Failure(check: "missing release acknowledgement")
        } catch ControlRouteError.routeBusy {}
    }

    private static func combined() async throws {
        let id = UUID()
        let deadline = ControlConsentGuard.noDeadline
        var commands = [TunnelCommand]()
        var logoutConfirmed = true
        var localAttachReply = TunnelReply.localAttachIssued(localAttach)
        let ipc = TunnelIPC(ports: { $0 == id ? ports : nil }) { data in
            let command = try JSONDecoder().decode(TunnelCommand.self, from: data)
            commands.append(command)
            let reply: TunnelReply
            switch command {
            case .capabilities: reply = .rejected(.unsupportedVersion)
            case .reflection: throw Failure(check: "missing capabilities")
            case .setMacControlPaused: reply = .macControlUpdated
            case .setCallActive: reply = .callStateUpdated
            case .setActivityPushTokens: reply = .activityPushTokensUpdated
            case .status: reply = .status(status)
            case .loginURL: reply = .loginURL(nil)
            case .logout: reply = .loggedOut(serverConfirmed: logoutConfirmed)
            case .configureProxy: reply = .proxyConfigured
            case .openProxyInner:
                reply = .proxyInnerOpened(TunnelProxyStatus(
                    innerConnected: true, innerUptimeSecs: 1, reconnectCount: 0,
                    clientAttached: false, configured: true, listenPort: 49202,
                    footprint: 100, peakFootprint: 150
                ))
            case .proxyStatus:
                reply = .proxyStatus(TunnelProxyStatus(
                    innerConnected: true, innerUptimeSecs: 2, reconnectCount: 0,
                    clientAttached: false, configured: true, listenPort: 49202,
                    footprint: 100, peakFootprint: 150
                ))
            case .clearProxy: reply = .proxyCleared
            case .authorizeMacPeer: reply = .macPeerAuthorized(expiresAtEpoch: 1800000600)
            case .revokeMacPeer: reply = .macPeerRevoked
            case .issueLocalAttach: reply = localAttachReply
            case .setTaildropEnabled, .listReceivedFiles, .clearReceivedFile: reply = .taildrop(taildropStatus)
            }
            return try JSONEncoder().encode(reply)
        }
        let adapter = CombinedTunnelControlAdapter(messenger: ipc, consent: { .armed(grantID: id, summary: "", expiresAt: deadline, routeRequired: true) }, status: { .ready })
        do {
            try await adapter.prepare(grantID: UUID())
            throw Failure(check: "unrelated grant")
        } catch ControlRouteError.invalidGrant {}
        do {
            try await ipc.arm(grantID: id, expiresAt: .now)
            throw Failure(check: "expired grant")
        } catch ControlRouteError.expired {}
        try expect(commands.isEmpty, "no messages for invalid route")
        do {
            try await adapter.prepare(grantID: id)
            throw Failure(check: "missing capabilities")
        } catch ControlRouteError.tunnelUnavailable {}
        try expect(commands == [.capabilities], "requires v2")
        try await ipc.setMacControlPaused(true)
        try await ipc.setMacControlPaused(false)
        try expect(commands.suffix(2) == [.setMacControlPaused(true), .setMacControlPaused(false)], "pause and resume")
        try await ipc.setCallActive(true)
        try await ipc.setCallActive(false)
        try expect(commands.suffix(2) == [.setCallActive(true), .setCallActive(false)], "setCallActive")
        let pushTokens = ActivityPushTokens(
            environment: "sandbox",
            bundleID: "org.example.mobiledesk",
            pushToStartToken: String(repeating: "ab", count: 32),
            activityPushToken: String(repeating: "cd", count: 32),
            activityID: "act-1"
        )
        try expect(!"\(pushTokens)".contains(pushTokens.pushToStartToken), "push tokens redacted")
        try await ipc.setActivityPushTokens(pushTokens)
        try expect(commands.last == .setActivityPushTokens(pushTokens), "setActivityPushTokens")
        try expect(try await ipc.status() == status, "status")
        try expect(try await ipc.loginURL() == nil, "no login pending")
        try expect(try await ipc.logout() == true, "server confirmed logout")
        logoutConfirmed = false
        try expect(try await ipc.logout() == false, "local only logout")
        try expect(commands.last == .logout, "logout command")
        try await ipc.configureProxy(TunnelProxyConfiguration(trustData: Data([1])))
        let openedProxy = try await ipc.openProxyInner(candidatePorts: [49152])
        try expect(openedProxy.innerConnected && openedProxy.listenPort == 49202, "openProxyInner")
        let queriedProxy = try await ipc.proxyStatus()
        try expect(queriedProxy.innerUptimeSecs == 2, "proxyStatus")
        try await ipc.clearProxy()
        try expect(commands.last == .clearProxy, "clearProxy command")
        let expires = try await ipc.authorizeMacPeer(peerIP: "100.64.0.10", peerName: "MacBook-A")
        try expect(expires == 1800000600, "authorizeMacPeer")
        try await ipc.revokeMacPeer(peerIP: "100.64.0.10")
        try expect(commands.last == .revokeMacPeer(peerIP: "100.64.0.10"), "revokeMacPeer")
        do {
            _ = try await ipc.authorizeMacPeer(peerIP: "not-an-ip", peerName: "bad")
            throw Failure(check: "invalid peer IP rejected")
        } catch ControlRouteError.invalidGrant {}
        try expect(try await ipc.issueLocalAttach() == localAttach, "issueLocalAttach")
        try expect(commands.last == .issueLocalAttach, "issueLocalAttach command")
        for (reply, expected) in [
            (.localAttachIssued(.init(port: 49202, token: "short")), .invalidGrant),
            (.rejected(.unavailable), .tunnelUnavailable), (.rejected(.subnetConflict), .subnetConflict),
            (.macPeerRevoked, .tunnelUnavailable)
        ] as [(TunnelReply, ControlRouteError)] {
            localAttachReply = reply
            do {
                _ = try await ipc.issueLocalAttach()
            } catch let error as ControlRouteError where error == expected {
                continue
            }
            throw Failure(check: "issueLocalAttach rejection")
        }
    }

    #if TUNNEL_EXTENSION_CHECK
    private static func checksum16(_ data: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var idx = 0
        while idx + 1 < data.count {
            sum += (UInt32(data[idx]) << 8) | UInt32(data[idx + 1])
            idx += 2
        }
        if idx < data.count {
            sum += UInt32(data[idx]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return ~UInt16(sum & 0xffff)
    }

    private static func tcp(_ ports: TunnelPorts, _ flags: UInt8, reply: Bool = false,
                            options: Int = 0, payload: [UInt8] = []) -> Data {
        var bytes = [UInt8](repeating: 0, count: 40)
        bytes += Array(repeating: 1, count: options)
        bytes += payload
        func word(_ index: Int, _ value: UInt16) {
            bytes[index] = UInt8(value >> 8)
            bytes[index + 1] = UInt8(truncatingIfNeeded: value)
        }
        bytes[0] = 0x45
        word(2, UInt16(bytes.count))
        word(4, 0x1234)
        word(6, 0x4000)
        bytes[8] = 64
        bytes[9] = 6
        bytes[12...19] = [10, 7, 0, 2, 10, 7, 0, 1]
        word(10, checksum16(Array(bytes[0..<20])))
        word(20, reply ? ports.service : ports.client)
        word(22, reply ? ports.client : ports.service)
        word(26, reply ? 2001 : 1000)
        word(30, reply ? 1001 : 0)
        bytes[32] = UInt8((5 + options / 4) << 4)
        bytes[33] = flags
        word(34, 8192)
        let length = bytes.count - 20
        var pseudo = Array(bytes[12..<20])
        pseudo += [0, 6, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]
        pseudo += bytes[20...]
        word(36, checksum16(pseudo))
        return Data(bytes)
    }

    private static func prepare(_ session: ReflectionSession, _ input: Data, at now: ContinuousClock.Instant,
                                line: Int = #line) throws -> LocalPacketReflector.Prepared {
        guard let packet = session.reflection?.prepare(input, now: now) else {
            throw Failure(check: "line \(line) packet preparation")
        }
        return packet
    }

    @MainActor
    private struct Window {
        var session = ReflectionSession()
        var now = ContinuousClock.now
        let id = UUID()
        let deadline: ContinuousClock.Instant
        var sequence: UInt64 = 0

        init() throws {
            deadline = now + .seconds(120)
            try apply(.open(purpose: .deviceControl, ports: ports), ports)
        }

        mutating func apply(_ action: TunnelReflectionAction, _ pair: TunnelPorts? = nil,
                            error: TunnelRejection? = nil, line: Int = #line) throws {
            sequence += 1
            let request = TunnelReflectionRequest(version: 2, generation: session.capabilities.generation,
                grantID: id, expiresAt: deadline, requestID: UUID(), sequence: sequence, action: action)
            let result = session.handle(request, now: now, routeError: nil)
            let expected: TunnelReflectionOutcome
            if let error { expected = .rejected(error) }
            else if action == .release { expected = .released }
            else { expected = .applied(purpose: .deviceControl, ports: pair) }
            try expect(result == TunnelReflectionReceipt(version: 2, generation: request.generation,
                grantID: id, requestID: request.requestID, sequence: sequence, outcome: expected),
                "line \(line) \(action) got \(result.outcome)")
        }

        mutating func packet(_ input: Data, _ allowed: Bool, writeOK: Bool = true,
                             line: Int = #line) throws {
            var writes = [Data]()
            let prepared = session.reflection?.prepare(input, now: now)
            let committed = prepared.map { packet in
                session.commit(packet, now: now) { writes.append($0); return writeOK }
            } ?? false
            var output = input
            output[15] = 1
            output[19] = 2
            try expect(committed == (allowed && writeOK) && writes == (allowed ? [output] : []),
                       "line \(line) reflected bytes and write count")
        }
    }

    private static func discovery() throws {
        var window = try Window()
        let first = UUID()
        let candidate = TunnelPorts(client: 53200, service: 59001)
        let syn = tcp(candidate, 2)
        let reply = tcp(candidate, 0x10, reply: true, payload: [1])
        try window.packet(tcp(ports, 2), true)
        try window.apply(.beginDiscovery(discoveryID: first, deadline: window.now + .seconds(30)))
        try window.packet(tcp(ports, 2), false)
        try window.apply(.registerCandidate(discoveryID: UUID(), ports: candidate), error: .invalidGrant)
        try window.apply(.registerCandidate(discoveryID: first, ports: .init(client: 62078, service: 59001)),
                         error: .invalidGrant)
        for index in UInt16(0)...16 {
            let pair = TunnelPorts(client: candidate.client + index, service: candidate.service + index)
            try window.apply(.registerCandidate(discoveryID: first, ports: pair), pair)
            try window.packet(tcp(pair, 2), true)
        }
        try window.packet(reply, true)
        let queued = try prepare(window.session, syn, at: window.now)
        try window.apply(.retireCandidate(discoveryID: first, ports: candidate), candidate)
        try window.packet(syn, false)
        try window.apply(.registerCandidate(discoveryID: first, ports: candidate), candidate)
        try expect(!window.session.commit(queued, now: window.now) { _ in true }, "retired candidate queue")
        try window.packet(syn, true, writeOK: false)
        try window.packet(reply, false)
        try window.packet(syn, true)
        try window.packet(tcp(candidate, 4, reply: true), true)
        try window.packet(reply, true)
        try window.apply(.endDiscovery(discoveryID: first))
        try window.packet(syn, false)
        try window.packet(reply, false)
        try window.apply(.selectPrimary(ports: candidate), candidate)
        try window.packet(reply, false)

        var timeout = try Window()
        let start = timeout.now
        let id = UUID()
        try timeout.apply(.beginDiscovery(discoveryID: id, deadline: start + .seconds(30)))
        try timeout.apply(.registerCandidate(discoveryID: id, ports: candidate), candidate)
        timeout.now = start + .seconds(20)
        try timeout.packet(syn, true)
        let pending = try prepare(timeout.session, reply, at: timeout.now)
        timeout.now = start + .seconds(30)
        try expect(!timeout.session.commit(pending, now: timeout.now) { _ in true }, "job deadline before write")
        try timeout.packet(syn, false)
        try timeout.apply(.registerCandidate(discoveryID: id, ports: candidate), error: .expired)
        timeout.now = start + .seconds(40)
        timeout.session.expire(now: timeout.now)
        try expect(timeout.session.reflection?.nextExpiry == timeout.deadline, "forced cleanup leaves grant")
        try timeout.packet(syn, false)
        try timeout.apply(.beginDiscovery(discoveryID: id, deadline: timeout.now + .seconds(30)))
        try timeout.apply(.endDiscovery(discoveryID: id))
    }

    private static func services() throws {
        var window = try Window()
        let primary = TunnelPorts(client: 53001, service: 49152)
        let syn = tcp(primary, 2)
        let ack = tcp(primary, 0x10)
        let response = tcp(primary, 0x10, reply: true, options: 4, payload: [1])
        let first = TunnelPorts(client: 53101, service: 60010)
        let auth = UUID()
        try window.apply(.selectPrimary(ports: primary), primary)
        try window.packet(tcp(primary, 2, reply: true), false)
        try window.packet(syn, true, writeOK: false)
        try window.packet(response, false)
        try window.packet(ack, false)
        try window.packet(syn, true)
        var corrupt = response
        corrupt[corrupt.count - 1] ^= 1
        try window.packet(corrupt, false)
        try window.packet(ack, true)
        try window.packet(response, true)
        for index in UInt16(1)...32 {
            let pair = TunnelPorts(client: primary.client + index, service: primary.service)
            try window.apply(.addPrimaryPair(ports: pair), pair)
            try window.packet(tcp(pair, 2), true)
        }
        for service in UInt16(60010)...60013 {
            let pair = TunnelPorts(client: first.client, service: service)
            try window.apply(.selectFollowUp(primaryService: primary.service,
                                             authenticationGeneration: auth, ports: pair), pair)
            try window.packet(tcp(pair, 2), true)
            try window.packet(tcp(pair, 0x12, reply: true), true)
            let extra = TunnelPorts(client: first.client + 1, service: service)
            try window.apply(.addFollowUpPair(authenticationGeneration: UUID(), ports: extra), extra)
            try window.packet(tcp(extra, 2), true)
        }
        let replacement = TunnelPorts(client: 53002, service: 58104)
        try window.apply(.selectPrimary(ports: replacement), replacement)
        try window.packet(ack, false)
        try window.packet(syn, false)
        try window.packet(tcp(replacement, 2), true)
        try window.apply(.selectFollowUp(primaryService: replacement.service, authenticationGeneration: auth,
                                         ports: first), first)
        try window.packet(tcp(first, 2), true)
    }

    private static func lifetime() throws {
        var session = ReflectionSession()
        let generation = session.capabilities.generation
        let grant = UUID()
        let start = ContinuousClock.now
        let deadline = start + .seconds(10)
        let check = TunnelReflectionAction.open(purpose: .singleCheck, ports: ports)
        func request(_ sequence: UInt64, _ action: TunnelReflectionAction, id: UUID? = nil,
                     expires: ContinuousClock.Instant? = nil, requestID: UUID = UUID(),
                     version: Int = 2, connection: UUID? = nil) -> TunnelReflectionRequest {
            .init(version: version, generation: connection ?? generation, grantID: id ?? grant,
                  expiresAt: expires ?? deadline, requestID: requestID, sequence: sequence, action: action)
        }
        func handle(_ request: TunnelReflectionRequest, _ error: TunnelRejection? = nil) -> TunnelReflectionOutcome {
            session.handle(request, now: start, routeError: error).outcome
        }
        try expect(handle(request(1, check, version: 3)) == .rejected(.unsupportedVersion), "unsupported version")
        let applied = TunnelReflectionOutcome.applied(purpose: .singleCheck, ports: ports)
        try expect(handle(request(1, check, connection: UUID())) == applied, "accept across generation")
        try expect(handle(request(1, check), .subnetConflict) == .rejected(.subnetConflict), "route conflict")
        try expect(handle(request(2, check), .unavailable) == .rejected(.unavailable), "unavailable")
        let open = request(3, check)
        try expect(handle(open) == applied && handle(open) == applied, "repeat open succeeds")
        try expect(handle(request(5, .selectPrimary(ports: ports))) == .applied(purpose: .deviceControl, ports: ports), "out-of-order accepted")
        let replaced = UUID()
        try expect(handle(request(1, check, id: replaced)) == applied, "fresh open replaces prior window")
        try expect(handle(request(2, .release, id: replaced), .unavailable) == .released, "release replaced")
        let reopen = request(1, check, id: UUID())
        try expect(handle(reopen) == applied, "reopen after release")
        let syn = tcp(ports, 2)
        let pending = try prepare(session, syn, at: start)
        try expect(handle(request(8, .release, id: reopen.grantID), .unavailable) == .released, "release clears reflection")
        try expect(session.reflection == nil, "cleared after release")
        let next = UUID()
        let control = TunnelReflectionAction.open(purpose: .deviceControl, ports: ports)
        try expect(handle(request(10, control, id: next)) == .applied(purpose: .deviceControl, ports: ports), "fresh grant")
        let otherRelease = request(11, .release, id: UUID())
        try expect(handle(otherRelease) == .released && session.reflection?.grant.grantID == next, "late release keeps active grant")
        let foreignGen = UUID()
        let foreignReceipt = session.handle(request(12, .release, id: next, connection: foreignGen), now: start, routeError: nil)
        try expect(foreignReceipt.generation == foreignGen && foreignReceipt.outcome == .released && session.reflection == nil,
                   "cross-generation release echoes request generation")
        try expect(handle(request(13, control, id: next)) == .applied(purpose: .deviceControl, ports: ports), "reopen after release")
        var writes = 0
        func write(_ data: Data) -> Bool { writes += 1; return true }
        try expect(!session.commit(pending, now: start, write: write), "queued SYN from old window")
        let packet = try prepare(session, syn, at: deadline - .milliseconds(1))
        try expect(!session.commit(packet, now: deadline, write: write) && writes == 0, "expiry before write")
        session.expire(now: deadline)
        try expect(session.reflection == nil, "expired grant removed")
    }

    private static func extensionIPC(_ grant: TunnelGrant) async throws {
        var session = ReflectionSession()
        let ipc = TunnelIPC(ports: { _ in ports }) { data in
            let reply: TunnelReply
            switch try JSONDecoder().decode(TunnelCommand.self, from: data) {
            case .capabilities:
                reply = .capabilities(session.capabilities)
            case .reflection(let request):
                reply = .reflection(session.handle(request, now: .now, routeError: nil))
            default:
                throw Failure(check: "unexpected extension command")
            }
            return try JSONEncoder().encode(reply)
        }
        let id = grant.grantID
        try await ipc.open(grantID: id, expiresAt: grant.expiresAt, purpose: .deviceControl)
        let discovery = UUID()
        try await ipc.reflect(.beginDiscovery(discoveryID: discovery, deadline: grant.expiresAt), grantID: id)
        try await ipc.reflect(.registerCandidate(discoveryID: discovery, ports: ports), grantID: id)
        try await ipc.reflect(.retireCandidate(discoveryID: discovery, ports: ports), grantID: id)
        try await ipc.reflect(.endDiscovery(discoveryID: discovery), grantID: id)
        try await ipc.reflect(.selectPrimary(ports: ports), grantID: id)
        try await ipc.reflect(.addPrimaryPair(ports: .init(client: 53412, service: ports.service)), grantID: id)
        for input in [tcp(ports, 2), tcp(ports, 0x10, reply: true, payload: [1])] {
            guard let packet = session.reflection?.prepare(input, now: .now),
                  session.commit(packet, now: .now, write: { _ in true }) else { throw Failure(check: "IPC flow") }
        }
        let auth = UUID()
        try await ipc.reflect(.selectFollowUp(primaryService: ports.service, authenticationGeneration: auth,
                                               ports: .init(client: 53101, service: 60010)), grantID: id)
        try await ipc.reflect(.addFollowUpPair(authenticationGeneration: auth,
                                               ports: .init(client: 53102, service: 60010)), grantID: id)
        await ipc.disarm(grantID: id)
        try expect(session.reflection == nil, "IPC release")
    }

    private static func packets(_ grant: TunnelGrant) throws {
        let packet = tcp(grant.ports, 2)
        var reflection = Reflection(grant: grant)
        var reply = Data()
        try expect(Reflection.isLocal(packet), "local destination")
        try expect(Reflection.route(packet, family: AF_INET6) == .drop, "address family mismatch")
        try expect(Reflection.route(packet.prefix(19), family: AF_INET) == .drop, "short IP header")
        var remote = packet
        remote[12...19] = Data([100, 101, 0, 2, 100, 70, 5, 9])
        try expect(Reflection.route(remote, family: AF_INET) == .remote, "remote traffic")
        try expect(reflection.forward(packet) { reply = $0; return true }, "approved SYN")
        var expected = packet
        expected[15] = 1
        expected[19] = 2
        try expect(reply == expected, "reflected bytes")
        var badSum = packet
        badSum[11] ^= 0x01
        try expect(!reflection.forward(badSum) { _ in true }, "bad checksum rejected")
        let other = tcp(.init(client: grant.ports.client + 1, service: grant.ports.service), 2)
        try expect(!reflection.forward(other) { _ in true }, "other client")
        var expired = Reflection(grant: TunnelGrant(grantID: grant.grantID, expiresAt: .now, ports: grant.ports))
        try expect(!expired.forward(packet) { _ in true }, "expired SYN")
        let primary = TunnelPorts(client: 53001, service: 49152)
        var local = LocalPacketReflector(ports: primary)
        let syn = tcp(primary, 2)
        let response = tcp(primary, 0x18, reply: true, payload: [0xa1, 0xb2, 0xc3])
        try expect(local.reflect(syn, write: { _ in false }) == nil && local.reflect(response) == nil,
                   "single pair failed SYN")
        try expect(local.reflect(syn)?[36...37] == Data([0xe8, 0xdf]), "SYN checksum")
        try expect(local.reflect(response)?[36...37] == Data([0x7c, 0x41]), "odd response checksum")
        try expect(local.reflect(tcp(primary, 0x10, payload: Array(repeating: 0, count: 1240)))?.count == 1280,
                   "MTU boundary")
        try expect(local.reflect(tcp(primary, 0x10, payload: Array(repeating: 0, count: 1241))) == nil, "above MTU")
        #if canImport(Darwin)
        try expect(TunnelMemory.read().footprint > 0, "memory")
        #endif
    }

    private final class MockGoalSink: MacGoalNotificationSink, @unchecked Sendable {
        var categories = [(String, String, String)]()
        var posted = [MacGoalNotificationPayload]()
        var removed = [String]()

        func ensureStopCategory(categoryIdentifier: String, stopActionIdentifier: String, stopTitle: String) {
            categories.append((categoryIdentifier, stopActionIdentifier, stopTitle))
        }

        func post(_ payload: MacGoalNotificationPayload) -> MacGoalDeliveryResult {
            posted.append(payload)
            return .delivered
        }

        func remove(identifier: String) {
            removed.append(identifier)
        }
    }

    private static func decisionNotification() throws {
        let wire = #"{"id":"decision:req-1","kind":"decision","agent_id":"alpha","channel_id":"thr-1","title":"Alpha: Ship?","body":"Now\nLater","options":[{"ordinal":1,"label":"Now"},{"ordinal":3,"label":"Later"}]}"#
        let request = try JSONDecoder().decode(ProxyNotificationRequest.self, from: Data(wire.utf8))
        let category = request.category
        try expect(category?.actions.map(\.title) == ["Now", "Later"], "a button for each option")
        try expect(category?.actions.map { NotificationCategories.ordinal(action: $0.identifier) } == [1, 3], "a button carries its option number")
        try expect(category?.actions.allSatisfy { $0.options.isEmpty } == true, "a button does not open the app")
        try expect(request.content.categoryIdentifier == category?.identifier, "the notification uses its own buttons")
        try expect(ProxyNotificationRequest(decision: request.content) == request, "a response gives the decision back")

        let failed = request.failed(reason: "Not sent.", hint: "Tap.")
        try expect(failed.content.body == "Not sent.\nTap." && failed.content.title == request.title, "a failure keeps the title and gives the reason")
        try expect(failed.category?.identifier == category?.identifier && failed.id == request.id, "a failure replaces the notification and keeps its buttons")

        let plain = try JSONDecoder().decode(ProxyNotificationRequest.self, from: Data(
            #"{"id":"decision:req-2","kind":"decision","agent_id":"alpha","channel_id":"","title":"Private","body":""}"#.utf8
        ))
        try expect(plain.category == nil && plain.content.categoryIdentifier.isEmpty, "a decision without options has no buttons")
        try expect(ProxyNotificationRequest(decision: plain.content)?.id == "decision:req-2", "it still opens its card")
        let finished = ProxyNotificationRequest(id: "routine:r", kind: "completed", agentID: "alpha", channelID: "", title: "Done", body: "")
        try expect(ProxyNotificationRequest(decision: finished.content) == nil, "a finished task is not a decision")

        func named(_ id: String) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id, actions: [], intentIdentifiers: [], options: [])
        }
        let existing: Set = [
            named("mobileDesk.question"), named(MacGoalNotification.category),
            named("mobileDesk.decision.decision:old"), named("mobileDesk.decision.decision:req-1")
        ]
        let added = NotificationCategories.merged(existing, adding: [category!])
        try expect(added.count == 4 && added.first { $0.identifier == category!.identifier }?.actions.count == 2, "a new decision keeps every other button")
        let cleaned = NotificationCategories.merged(
            existing, adding: [named("mobileDesk.question")], keepingDecisionsOf: ["mobileDesk.ext.decision:req-1"]
        )
        try expect(
            Set(cleaned.map(\.identifier)) == ["mobileDesk.question", MacGoalNotification.category, "mobileDesk.decision.decision:req-1"],
            "only buttons of removed decision notifications are dropped"
        )
    }

    private static func macGoalPresenter() throws {
        let sink = MockGoalSink()
        let presenter = NotificationMacGoalPresenter(sink: sink, isKorean: { true })

        let first = presenter.apply(ProxyGoalEvent(action: "set", goal: "날씨 확인", isUpdate: false))
        try expect(first == .delivered, "initial goal delivered")
        try expect(sink.posted.count == 1, "one notification posted")
        try expect(sink.posted[0].identifier == MacGoalNotification.identifier, "fixed goal identifier")
        try expect(sink.posted[0].categoryIdentifier == MacGoalNotification.category, "stop category attached")
        try expect(sink.posted[0].silent && !sink.posted[0].passive, "initial goal silent active")
        try expect(sink.categories.first?.1 == MacGoalNotification.stopAction, "stop action registered")

        let second = presenter.apply(ProxyGoalEvent(action: "set", goal: "서울 기온 읽기", isUpdate: true))
        try expect(second == .delivered, "updated goal delivered")
        try expect(sink.posted.count == 2, "second update posted")
        try expect(sink.posted[1].identifier == sink.posted[0].identifier, "replaces same identifier")
        try expect(sink.posted[1].silent && sink.posted[1].passive, "update is silent and passive")

        let syntheticKey = "sk-proj-" + "1234567890abcdef123456"
        for secret in ["482910", "비밀번호는 test1234", "OTP 123456", syntheticKey, "900101-1234567"] {
            let blocked = presenter.apply(ProxyGoalEvent(action: "set", goal: secret, isUpdate: true))
            try expect(blocked == .failed("sensitive_goal"), "sensitive goal blocked")
        }
        try expect(sink.posted.count == 2, "sensitive goals never posted")

        let cleared = presenter.apply(ProxyGoalEvent(action: "clear"))
        try expect(cleared == .delivered, "clear delivered")
        try expect(sink.removed == [MacGoalNotification.identifier], "fixed identifier removed")
    }
    #endif
}
#endif
