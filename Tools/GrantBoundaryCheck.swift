import Foundation

private struct CheckFailure: Error { let message: String }

private func expect(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message: message) }
}

private actor RecordingServer {
    private(set) var requests: [URLRequest] = []
    var status = 401
    var body = #"{"error":"unauthorized"}"#

    func answer(_ status: Int, _ body: String) {
        self.status = status
        self.body = body
    }

    func forget() { requests = [] }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badURL)
        }
        return (Data(body.utf8), response)
    }
}

@main
private enum GrantBoundaryCheck {
    private static let home = "https://home.example"
    private static let office = "https://office.example"

    private static let calls: [(name: String, run: @Sendable (BridgeClient) async throws -> Void)] = [
        ("agents", { _ = try await $0.fetchAgents() }),
        ("messages", { _ = try await $0.fetchMessages(agentID: "alpha") }),
        ("send", { _ = try await $0.sendMessage(agentID: "alpha", text: "hello", originID: "origin-1") }),
        ("stop", { _ = try await $0.stopAgentReply(agentID: "alpha") }),
        ("new conversation", { _ = try await $0.startNewConversation(agentID: "alpha") }),
        ("conversation settings", { _ = try await $0.fetchConversationSettings(agentID: "alpha") }),
        ("model", { _ = try await $0.changeConversationModel(agentID: "alpha", model: "default") }),
        ("catch-up", { _ = try await $0.fetchCatchUp() }),
        ("automations", { _ = try await $0.fetchAutomations() }),
        ("pause automation", { _ = try await $0.pauseAutomation(id: "automation-1") })
    ]

    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grant-boundary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await missingGrant(folder)
        try await refusedGrant(folder)
        try await anotherMac(folder)
        try await pairingWhileConnected(folder)
        print("grant-boundary-check passed")
    }

    private static func fixture(_ folder: URL) -> (BridgeLocalStore, RecordingServer, BridgeClient) {
        let store = BridgeLocalStore(directory: folder.appendingPathComponent(UUID().uuidString))
        let server = RecordingServer()
        let client = BridgeClient(
            store: store, keyStore: InMemoryBridgeKeyStore(), now: { 1_798_761_600 },
            retryDelay: .zero, transport: { try await server.respond(to: $0) }
        )
        return (store, server, client)
    }

    private static func connect(_ store: BridgeLocalStore) async throws {
        try await store.update {
            $0.bridgeURL = home
            $0.grantVersion = "grant-home"
            $0.agents = [BridgeAgent(id: "alpha", name: "Alpha")]
        }
    }

    private static func missingGrant(_ folder: URL) async throws {
        let (store, server, client) = fixture(folder)
        try await store.update { $0.bridgeURL = home }
        for call in calls {
            do {
                try await call.run(client)
                throw CheckFailure(message: "\(call.name) worked without a grant")
            } catch BridgeError.notPaired {}
        }
        let sent = await server.requests.count
        try expect(sent == 0, "nothing is sent without a grant")
    }

    private static func refusedGrant(_ folder: URL) async throws {
        for call in calls {
            let (store, server, client) = fixture(folder)
            try await connect(store)
            do {
                try await call.run(client)
                throw CheckFailure(message: "\(call.name) accepted a refused grant")
            } catch BridgeError.unauthorized {}
            let requests = await server.requests
            try expect(requests.count == 1, "\(call.name) is not repeated after a refusal")
            let headers = requests[0].allHTTPHeaderFields ?? [:]
            let grantHeader = requests[0].value(forHTTPHeaderField: "mobile-grant-version")
            try expect(grantHeader == (call.name == "agents" ? nil : "grant-home"), "\(call.name) uses the device grant")
            try expect(requests[0].value(forHTTPHeaderField: "DPoP") != nil, "\(call.name) is signed by the device")
            let allowed: Set<String> = ["dpop", "accept", "cache-control", "mobile-grant-version", "content-type"]
            try expect(Set(headers.keys.map { $0.lowercased() }).isSubset(of: allowed), "\(call.name) carries no other credential")
            try expect(requests[0].url?.query == nil || call.name == "messages", "\(call.name) carries nothing extra in its address")
            let grant = await store.current().grantVersion
            try expect(grant == nil, "a refused grant is dropped")
            do {
                try await call.run(client)
                throw CheckFailure(message: "\(call.name) ran again after the refusal")
            } catch BridgeError.notPaired {}
            let total = await server.requests.count
            try expect(total == 1, "\(call.name) sends nothing once the grant is gone")
        }
    }

    private static func pair(_ client: BridgeClient, _ server: RecordingServer, with address: String, grant: String) async throws {
        let pairingID = String(repeating: "a", count: 32)
        await server.answer(201, #"{"pairing_id":"\#(pairingID)","display_code":"123456","expires_in":300}"#)
        let pairing = try await client.startPairing(bridgeURL: address)
        await server.answer(200, #"{"agents":["alpha"],"agent_details":[{"id":"alpha","name":"Alpha"}],"grant_version":"\#(grant)","expires_in":3600}"#)
        _ = try await client.redeemPairing(bridgeURL: address, pairingID: pairing.pairingID)
    }

    private static func anotherMac(_ folder: URL) async throws {
        let (store, server, client) = fixture(folder)
        try await connect(store)
        let retry = BridgePendingRetry(originID: "origin-home", text: "for home", attachmentDigests: [])
        try await store.update {
            $0.draftsByConversation = ["alpha": "unsent at home"]
            $0.pendingRetriesByConversation = ["alpha": retry]
        }
        try await store.clearGrant()
        try await pair(client, server, with: office, grant: "grant-office")
        var state = await store.current()
        try expect(state.grantVersion == "grant-office" && state.agents.map(\.id) == ["alpha"], "the other Mac is connected")
        try expect(state.draftsByConversation.isEmpty && state.pendingRetriesByConversation.isEmpty, "another Mac never receives unsent text")

        try await store.update { $0.draftsByConversation = ["alpha": "unsent at the office"] }
        try await store.clearGrant()
        try await pair(client, server, with: home, grant: "grant-home-2")
        state = await store.current()
        try expect(state.draftsByConversation == ["alpha": "unsent at home"] && state.pendingRetriesByConversation == ["alpha": retry],
                   "unsent text returns with its own Mac")

        try await store.clearGrant()
        try await pair(client, server, with: home, grant: "grant-home-3")
        state = await store.current()
        try expect(state.draftsByConversation == ["alpha": "unsent at home"], "connecting the same Mac again keeps unsent text")
        try expect(state.unsentWorkByBridge[office]?.drafts == ["alpha": "unsent at the office"], "text for the other Mac stays saved")
    }

    private static func pairingWhileConnected(_ folder: URL) async throws {
        let (store, server, client) = fixture(folder)
        try await connect(store)
        await server.answer(201, #"{"pairing_id":"\#(String(repeating: "a", count: 32))","display_code":"123456","expires_in":300}"#)
        _ = try await client.startPairing(bridgeURL: office)
        await server.forget()
        await server.answer(200, #"{"agents":["alpha"],"grant_version":"grant-home","expires_in":3600}"#)
        _ = try await client.fetchAgents()
        let requests = await server.requests
        try expect(requests.allSatisfy { $0.url?.host == "home.example" } && !requests.isEmpty, "a grant is only sent to the Mac that gave it")
    }
}
