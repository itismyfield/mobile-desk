import CryptoKit
import Foundation

final class DeviceKeys: CrateDeviceKeyStore, @unchecked Sendable {
    private let store = InMemoryBridgeKeyStore()
    func loadOrCreateKey() throws -> CrateDeviceKey { .software(try store.loadOrCreateKey()) }
    func resetKey() throws { try store.resetKey() }
}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

@main
struct AgentDeskCheck {
    static let agent = "alpha"
    static let hiddenAgent = "beta"

    let client: BridgeClient
    let bridgeURL: String
    let channel: String
    let hiddenChannel: String

    static func main() async {
        do {
            let check = try connection("first")
            let device = try DeviceCheck(check, name: "first")
            try await step("device link") { try await device.link() }
            try await step("pairing") { try await check.pairing() }
            try await step("agent list") { try await check.agentList() }
            try await step("messages") { try await check.messages() }
            try await step("catch-up") { try await check.catchUp(title: try setting("CHECK_DECISION")) }
            try await step("direct message decision") {
                try await check.catchUp(title: try setting("CHECK_DIRECT_DECISION"))
            }
            try await step("cards") { try await device.cards(decision: try setting("CHECK_DECISION")) }
            try await step("card place") { try await device.place() }
            try await step("deleted card message") { try await device.deletedMessage() }
            try await step("automations") { try await device.automations() }
            let otherCheck = try connection("second")
            let other = try DeviceCheck(otherCheck, name: "second")
            try await step("second device") {
                try await other.link()
                try await otherCheck.pairing()
            }
            try await other.staysConnected {
                try await step("revocation on the server") {
                    try await device.revoked("owner", beside: other) { try await device.revokeAsOwner() }
                }
                try await step("linking and pairing again") {
                    try await device.link()
                    try await check.pairing()
                }
                try await step("revocation through the bridge") {
                    try await device.revoked("grant", beside: other) { try await check.client.revokeGrant() }
                }
            }
            try await step("revocation after a restart") {
                try await check.restart()
                try await other.outlasts(device.ended, name: "restart")
            }
            try await step("revocation by the device") { try await other.revokeItself() }
        } catch {
            report("FAIL \(error)")
            exit(1)
        }
    }

    static func connection(_ name: String) throws -> AgentDeskCheck {
        let store = URL(fileURLWithPath: try setting("CHECK_STORE")).appendingPathComponent(name)
        return AgentDeskCheck(
            client: BridgeClient(store: BridgeLocalStore(directory: store), keyStore: InMemoryBridgeKeyStore()),
            bridgeURL: try setting("CHECK_BRIDGE_URL"),
            channel: try setting("CHECK_CHANNEL"),
            hiddenChannel: try setting("CHECK_HIDDEN_CHANNEL")
        )
    }

    static func setting(_ name: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment[name] else {
            throw CheckFailure(description: "\(name) is missing; run Tools/agentdesk_check.py")
        }
        return value
    }

    static func step(_ name: String, _ body: @Sendable () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            throw CheckFailure(description: "\(name): \(error)")
        }
        report("PASS \(name)")
    }

    static func report(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    func require(_ condition: Bool, _ expectation: String) throws {
        if !condition { throw CheckFailure(description: "expected \(expectation)") }
    }

    func wait<Value: Sendable>(
        for expectation: String, seconds: Int = 60, _ read: @Sendable () async throws -> Value?
    ) async throws -> Value {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let value = try await read() { return value }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw CheckFailure(description: "timed out waiting for \(expectation)")
    }

    func requireRejection(_ expected: BridgeError, _ action: String, _ body: @Sendable () async throws -> Void) async throws {
        do {
            try await body()
        } catch let error as BridgeError {
            return try require(error == expected, "\(action) to fail with \(expected), got \(error)")
        }
        throw CheckFailure(description: "\(action) was accepted")
    }

    func waitForReply(to marker: String) async throws -> [BridgeMessage] {
        try await wait(for: "the agent's answer to \(marker)") {
            let messages = try await client.fetchMessages(agentID: Self.agent, channelID: channel).messages
            return messages.contains { $0.role == "assistant" && $0.text.contains("synthetic answer to \(marker)") } ? messages : nil
        }
    }

    func pairing() async throws {
        let pairing = try await client.startPairing(bridgeURL: bridgeURL)
        try require(!pairing.approved, "a new pairing to wait for approval")
        let approval = Process()
        approval.executableURL = URL(fileURLWithPath: try Self.setting("CHECK_APPROVER"))
        approval.arguments = ["approve", pairing.displayCode, "--agents", Self.agent]
        approval.standardOutput = FileHandle.nullDevice
        try approval.run()
        approval.waitUntilExit()
        try require(approval.terminationStatus == 0, "the Mac to approve the code")
        let approved = try await client.checkPairingStatus(
            bridgeURL: bridgeURL, pairingID: pairing.pairingID, displayCode: pairing.displayCode)
        try require(approved.approved, "the device to see the approval")
        let grant = try await client.redeemPairing(bridgeURL: bridgeURL, pairingID: pairing.pairingID)
        try require(grant.agents.map(\.id) == [Self.agent], "the grant to cover only \(Self.agent)")
    }

    func agentList() async throws {
        let agents = try await client.fetchAgents()
        try require(agents.map(\.id) == [Self.agent], "only \(Self.agent), got \(agents.map(\.id))")
        try require(agents[0].channels.map(\.id) == [channel], "the configured channel, got \(agents[0].channels)")
        try await requireRejection(.notFound, "a message to an agent outside the grant") {
            _ = try await client.sendMessage(agentID: Self.hiddenAgent, text: "marker-hidden", channelID: hiddenChannel)
        }
    }

    func messages() async throws {
        let origin = UUID().uuidString
        let sent = try await client.sendMessage(
            agentID: Self.agent, text: "marker-message", originID: origin, channelID: channel)
        try require(sent.turnID?.isEmpty == false, "a turn ID for the message")
        let messages = try await waitForReply(to: "marker-message")
        try require(messages.contains { $0.role == "user" && $0.text == "marker-message" }, "the sent message in the list")
        let retried = try await client.sendMessage(
            agentID: Self.agent, text: "marker-message", originID: origin, channelID: channel)
        try require(retried.turnID == sent.turnID, "a retry to keep the same turn")
    }

    func catchUp(title: String) async throws {
        let feed = try await client.fetchCatchUp()
        try require(feed.ownerSessionReady, "the owner session to be ready")
        try require(feed.partialErrors.isEmpty, "no partial errors, got \(feed.partialErrors)")
        guard let item = feed.items.first(where: { $0.title == title }) else {
            throw CheckFailure(description: "the decision is missing from \(feed.items.map(\.title))")
        }
        try require(item.kind == .needsReply && item.agentID == Self.agent, "a decision from \(Self.agent) that needs a reply")
        try require(item.options.map(\.label) == ["Red", "Blue"], "both options, got \(item.options.map(\.label))")
        let opinion = try await client.submitCatchUpOpinion(id: item.id, text: "marker-opinion")
        try require(opinion.recorded, "the opinion to be recorded")
        let answered = try await wait(for: "the agent's answer on the decision") {
            try await client.fetchCatchUp().items.first { $0.id == item.id && $0.latestAgentReply != nil }
        }
        try require(answered.latestAgentReply?.contains("synthetic answer to marker-opinion") == true,
                    "the answer to the opinion, got \(answered.latestAgentReply ?? "")")
        let selection = try await client.submitCatchUpSelection(id: item.id, optionOrdinal: item.options[1].ordinal)
        try require(selection.recorded, "the selection to be recorded")
        _ = try await wait(for: "the decision to be completed") {
            try await client.fetchCatchUp().items.first { $0.id == item.id && $0.kind == .completed }
        }
    }

    func restart() async throws {
        let request = try Self.setting("CHECK_RESTART")
        try Data().write(to: URL(fileURLWithPath: request))
        _ = try await wait(for: "the server and the bridge to restart", seconds: 600) {
            FileManager.default.fileExists(atPath: request) ? nil : true
        }
    }
}

@MainActor
final class DeviceCheck {
    struct Access {
        let identity: CrateDeviceIdentity
        let client: BridgeClient
        let bridge: URL
        let grant: String
    }

    private let check: AgentDeskCheck
    private let name: String
    private let server: String
    private let discord: String
    private let origin: String
    private let keys = DeviceKeys()
    private let wire: Wire
    private let device: CrateDeviceSession
    private let chat: ChatModel
    private var watched = false
    private(set) var ended = [Access]()

    @MainActor private final class Wire {
        let server: URL
        var pressed = [Data]()
        var losesAnswer = false

        init(server: URL) { self.server = server }

        func send(_ signed: URLRequest) async throws -> (Data, URLResponse) {
            var parts = URLComponents(url: signed.url!, resolvingAgainstBaseURL: false)!
            (parts.scheme, parts.host, parts.port) = (server.scheme, server.host, server.port)
            var request = signed
            request.url = parts.url
            let answer = try await BridgeClient.session.data(for: request)
            if signed.url!.path.hasSuffix("/press") {
                pressed.append(signed.httpBody!)
                if losesAnswer {
                    losesAnswer = false
                    throw URLError(.networkConnectionLost)
                }
            }
            return answer
        }
    }

    init(_ check: AgentDeskCheck, name: String) throws {
        self.check = check
        self.name = name
        server = try AgentDeskCheck.setting("CHECK_AGENTDESK_URL")
        discord = try AgentDeskCheck.setting("CHECK_DISCORD_URL")
        origin = try AgentDeskCheck.setting("CHECK_DEVICE_ORIGIN")
        let wire = Wire(server: URL(string: server)!)
        self.wire = wire
        let device = try CrateDeviceSession(
            origin: origin, bridge: check.client, keys: keys,
            defaults: UserDefaults(suiteName: "device-check-\(name)-\(ProcessInfo.processInfo.processIdentifier)")!,
            wait: { _ in try await Task.sleep(for: .milliseconds(200)) }, isVPNConnected: { true },
            transport: { try await wire.send($0) })
        self.device = device
        chat = ChatModel(
            conversations: Conversations(client: check.client, inbox: CardInbox { await device.send($0) }),
            navigationRouter: ChatNavigationRouter())
    }

    private func require(_ condition: Bool, _ expectation: String) throws { try check.require(condition, expectation) }

    private func request(
        _ method: String, _ address: String, body: String? = nil, headers: [String: String] = [:]
    ) async throws -> Data {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        request.httpShouldHandleCookies = false
        request.allHTTPHeaderFields = headers.merging(["Content-Type": "application/json"]) { own, _ in own }
        let (data, response) = try await BridgeClient.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        try require((200..<300).contains(status), "\(method) \(address) to work, got \(status) \(String(decoding: data, as: UTF8.self))")
        return data
    }

    private func post(_ id: String, oneShot: Bool = true, children: [String], parts: String) async throws -> String {
        struct Receipt: Decodable { let message_ids: [String] }
        let root = children.map { "\"\($0)\"" }.joined(separator: ",")
        let data = try await request("POST", server + "/api/discord/card", body: #"{"channel_id":"\#(check.channel)","card":{"version":"1.0","createSurface":{"surfaceId":"\#(id)","catalogId":"https://openui.com/catalogs/channels","oneShot":\#(oneShot),"dataModel":{"color":["red"]},"components":[{"id":"root","component":"Card","children":[\#(root)]},\#(parts)]}}}"#)
        guard let message = try JSONDecoder().decode(Receipt.self, from: data).message_ids.first else {
            throw CheckFailure(description: "the card has no message")
        }
        return message
    }

    private func button(_ marker: String) -> String {
        #"{"id":"go","component":"Button","child":"label","action":{"event":{"name":"\#(marker)"}}},{"id":"label","component":"Text","text":"Go"}"#
    }

    private func card(_ id: String) async throws -> AgentCardSession {
        try await settled("the \(id) card") { $0.surface.surfaceId == id ? $0 : nil }
    }

    private func settled(_ expectation: String, _ find: (AgentCardSession) -> AgentCardSession?) async throws -> AgentCardSession {
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            await chat.inbox.refresh(back: nil)
            if let found = chat.inbox.sessions.values.lazy.compactMap(find).first { return found }
            try await Task.sleep(for: .milliseconds(200))
        }
        let states = chat.inbox.sessions.values.map { "\($0.surface.surfaceId) \($0.card.state) r\($0.card.revision)" }
        throw CheckFailure(description: "timed out waiting for \(expectation), got \(states)")
    }

    private func inputs(_ marker: String) async throws -> Int {
        let messages = try await check.client.fetchMessages(agentID: AgentDeskCheck.agent, channelID: check.channel).messages
        return messages.filter { $0.role == "user" && $0.text.contains(marker) }.count
    }

    func automations() async throws {
        let client = check.client
        let signals = URL(fileURLWithPath: try AgentDeskCheck.setting("CHECK_SIGNALS"))
        func signal(_ name: String) -> URL { signals.appendingPathComponent(name) }
        func create(_ kind: BridgeAutomationTriggerKind, marker: String) async throws -> BridgeAutomation {
            var draft = BridgeAutomationDraft(
                agentID: AgentDeskCheck.agent, triggerKind: kind, prompt: marker, oneShot: true, checkInterval: "@every 1s")
            switch kind {
            case .time: draft.nextDueAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(4))
            case .mail:
                draft.fromContains = "sender"
                draft.subjectContains = "report"
            case .web:
                draft.url = "https://example.com/"
                draft.webStatus = 200
            case .build:
                draft.repo = "example/project"
                draft.runID = 1
            case .file: draft.path = signal(marker).path
            }
            let item = try await client.createAutomation(draft)
            let listed = try await client.fetchAutomations().first { $0.id == item.id }
            try require(listed?.triggerKind == kind, "a listed \(kind) automation")
            return item
        }

        try require(try await client.fetchAutomations().isEmpty, "no automations at the start")
        let removed = try await create(.file, marker: "marker-removed")
        try await client.deleteAutomation(id: removed.id)
        try Data().write(to: signal("marker-removed"))

        var tasks: [(BridgeAutomation, String)] = []
        for kind in BridgeAutomationTriggerKind.allCases {
            let marker = "marker-\(kind.rawValue)"
            let item = try await create(kind, marker: marker)
            tasks.append((item, marker))
            if kind == .time || kind == .file {
                try require(try await client.pauseAutomation(id: item.id).paused, "paused \(kind)")
            }
        }
        for name in ["mail", "build", "marker-file"] { try Data().write(to: signal(name)) }
        try await Task.sleep(for: .seconds(5))
        for (item, marker) in tasks where item.triggerKind == .time || item.triggerKind == .file {
            let current = try await client.fetchAutomations().first { $0.id == item.id }
            try require(current?.paused == true && current?.pauseReason != "completed", "still paused: \(marker)")
            try require(try await inputs(marker) == 0, "no delivery while paused: \(marker)")
            try require(try await !client.resumeAutomation(id: item.id).paused, "resumed \(marker)")
        }
        for (_, marker) in tasks { _ = try await check.waitForReply(to: marker) }
        try await Task.sleep(for: .seconds(3))
        let list = try await client.fetchAutomations()
        for (item, marker) in tasks {
            let result = list.first { $0.id == item.id }
            try require(result?.pauseReason == "completed" && result?.lastRunStatus == "succeeded",
                        "completed \(marker), got \(String(describing: result))")
            try require(try await inputs(marker) == 1, "one delivery for \(marker)")
            AgentDeskCheck.report("PASS \(marker) delivered once")
        }
        try require(!list.contains { $0.id == removed.id }, "no deleted automation on the bridge")
        let data = try await request("GET", "\(server)/api/routines")
        let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let ids = (body?["routines"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        try require(ids?.contains(removed.id) == false && ids?.contains(tasks[0].0.id) == true,
                    "the server to retain completed tasks and remove the deleted one")
        try require(try await inputs("marker-removed") == 0, "no delivery after deletion")
    }

    func link() async throws {
        await chat.inbox.refresh(back: nil)
        try require(!device.cards && chat.inbox.sessions.isEmpty, "no cards before the device is connected")
        device.begin(name: name)
        await device.run()
        guard case .paired(let connected) = device.state else {
            throw CheckFailure(description: "expected a connected device, got \(device.state) \(device.notice ?? "")")
        }
        try require(connected.linked && device.cards, "a linked device with cards on")
    }

    func cards(decision: String) async throws {
        _ = try await post("colors", children: ["chart", "pick", "go"], parts: #"{"id":"chart","component":"Chart","kind":"bar","title":"Votes","labels":["Red","Blue"],"series":[{"name":"Votes","values":[3,5]}]},{"id":"pick","component":"ChoicePicker","label":"Color","submitOnSelect":false,"value":{"@path":"/color"},"options":[{"label":"Red","value":"red"},{"label":"Blue","value":"blue"}]},"# + button("marker-card"))
        let card = try await card("colors")
        try require(card.phase == .live && card.card.agentID == AgentDeskCheck.agent && card.card.parentChannelID == check.channel, "an open card of this conversation")
        try require(card.surface.mounted.contains { $0.kind == "Chart" }, "the chart data")
        try require(chat.inbox.sessions.values.allSatisfy { !$0.surface.searchableText.contains(decision) }, "the decision to stay out of the cards")
        try require(try await !check.client.fetchCatchUp().items.contains { $0.title.contains("Votes") }, "the card to stay out of Catch-Up")

        await card.press(card.surface.components["pick"]!, selection: ["blue"])
        try require(wire.pressed.isEmpty, "a choice to wait for the button")
        wire.losesAnswer = true
        await card.press(card.surface.components["go"]!)
        try require(card.phase == .failed && wire.pressed.count == 1 && card.card.revision == 1, "the lost choice to be found on the server, got \(card.phase) r\(card.card.revision)")
        wire.losesAnswer = true
        await card.retry()
        try require([.sending, .answered].contains(card.phase) && wire.pressed.count == 2, "the lost answer to be found on the server, got \(card.phase)")
        guard case .answered(200, _) = await device.send(.press(card: card.id, body: wire.pressed[1])) else {
            throw CheckFailure(description: "the same answer was not recognized")
        }
        _ = try await settled("the answer to be delivered") { $0 === card && $0.phase == .answered ? $0 : nil }
        try require(card.answer == "Blue" && card.card.answeredBy == "app", "the chosen answer, got \(card.answer ?? "") by \(card.card.answeredBy ?? "")")
        _ = try await check.waitForReply(to: "marker-card")
        try require(try await inputs("marker-card") == 1, "the agent to receive the answer once")
        await card.press(card.surface.components["go"]!)
        try require(wire.pressed.count == 3, "an answered card to refuse another press")
    }

    func place() async throws {
        let turn = try await check.client.sendMessage(agentID: AgentDeskCheck.agent, text: "marker-slow", originID: UUID().uuidString, channelID: check.channel)
        try await Task.sleep(for: .seconds(2))
        _ = try await post("during", children: ["go"], parts: button("marker-during"))
        let messages = try await check.waitForReply(to: "marker-slow")
        let card = try await card("during")
        let rows = ChatCards.rows(messages, cards: [card], hasOlder: false).map(\.id)
        let ids = messages.filter { $0.turnID == turn.turnID }.map(\.id)
        try require(ids.count == 2 && rows.suffix(3) == [ids[0], "card:" + card.id, ids[1]], "the card between the question and its answer, got \(rows.suffix(4)) for \(ids)")
    }

    func deletedMessage() async throws {
        let message = try await post("again", oneShot: false, children: ["go"], parts: button("marker-deleted"))
        let card = try await card("again"), go = card.surface.components["go"]!
        _ = try await request("DELETE", discord + "/api/v10/channels/\(check.channel)/messages/\(message)")
        let before = wire.pressed.count
        await card.press(go)
        _ = try await settled("the card to close") { $0 === card && ($0.phase == .answered || $0.phase == .withdrawn) ? $0 : nil }
        _ = try await check.waitForReply(to: "marker-deleted")
        try require(try await inputs("marker-deleted") == 1, "the accepted answer to be delivered once")
        await card.press(go)
        try require(wire.pressed.count == before + 1, "no new answer after the message was deleted")
        guard case .answered(409, _) = await device.send(press(card)) else {
            throw CheckFailure(description: "the server took an answer for a deleted card")
        }
    }

    private func press(_ card: AgentCardSession) -> CrateDeviceIdentity.Endpoint {
        .press(card: card.id, body: Data(#"{"channel_id":"\#(check.channel)","component_id":"go","kind":"button","revision":\#(card.card.revision)}"#.utf8))
    }

    private func access() async throws -> Access {
        let (bridge, grant) = try await check.client.requireGrant()
        let access = Access(
            identity: try CrateDeviceIdentity(origin: origin, keyStore: keys),
            client: BridgeClient(keyStore: InMemoryBridgeKeyStore(key: try check.client.keyStore.loadOrCreateKey())),
            bridge: bridge, grant: grant)
        let direct = try await answer(.device, to: access), bridged = try await bridgeStatus(access)
        try require(direct.status == 200 && bridged == 200, "both connections to work before the revocation, got \(direct) and \(bridged)")
        return access
    }

    private func answer(
        _ endpoint: CrateDeviceIdentity.Endpoint, to access: Access
    ) async throws -> (status: Int, reason: String?) {
        struct Refusal: Decodable {
            struct Context: Decodable { let reason: String }
            let context: Context
        }
        let (data, response) = try await wire.send(
            access.identity.request(endpoint, timestamp: Int64(Date().timeIntervalSince1970)))
        return ((response as? HTTPURLResponse)?.statusCode ?? 0,
                try? JSONDecoder().decode(Refusal.self, from: data).context.reason)
    }

    private func bridgeStatus(_ access: Access) async throws -> Int {
        try await access.client.send(
            base: access.bridge, method: "GET", path: "/api/mobile/v1/agents/\(AgentDeskCheck.agent)/messages",
            grantVersion: access.grant, jsonBody: nil, retryOnServiceUnavailable: false, verifyStoreGrant: false).1
    }

    private var readCards: CrateDeviceIdentity.Endpoint { .cards(Data(#"{"known":{}}"#.utf8)) }

    private func refusedWithinAMinute(
        _ side: String, since start: ContinuousClock.Instant, _ status: () async throws -> Int
    ) async throws {
        while true {
            let code = try await status()
            let took = ContinuousClock.now - start
            try require(took < .seconds(60), "\(side) to refuse the device within one minute")
            if code == 401 { return report(side, took) }
            try require(code == 200, "\(side) to remain available until revocation, got \(code)")
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func report(_ side: String, _ took: Duration) {
        AgentDeskCheck.report(String(format: "     %@ refused the device after %.3f s", side, took / .seconds(1)))
    }

    private func requireRefused(
        _ access: Access, _ endpoints: [CrateDeviceIdentity.Endpoint], marker: String
    ) async throws {
        for endpoint in endpoints {
            let (status, reason) = try await answer(endpoint, to: access)
            try require(status == 401 && reason == "device_revoked", "the direct connection to be refused, got \(status) \(reason ?? "")")
        }
        let status = try await bridgeStatus(access)
        try require(status == 401, "the bridge to refuse to show messages, got \(status)")
        try await check.requireRejection(.unauthorized, "a message with the revoked grant") {
            _ = try await access.client.sendSharedMessage(
                bridgeURL: access.bridge.absoluteString, grantVersion: access.grant, agentID: AgentDeskCheck.agent,
                text: marker, originID: UUID().uuidString)
        }
    }

    private func requireDisconnected() async throws {
        let grant = await check.client.cachedSnapshot().grantVersion
        try require(device.state == .unpaired && device.notice == "deviceRevoked" && !device.cards,
                    "the app to forget the direct connection, got \(device.state) \(device.notice ?? "")")
        try require(grant == nil, "the app to forget the bridge grant")
    }

    func revokeAsOwner() async throws {
        struct List: Decodable {
            struct Item: Decodable { let device_id: UUID }
            let devices: [Item]
        }
        guard case .paired(let connected) = device.state else {
            throw CheckFailure(description: "the device is not connected")
        }
        let session = try String(contentsOfFile: AgentDeskCheck.setting("CHECK_OWNER_SESSION"), encoding: .utf8)
        let headers = ["Cookie": "adk_user_session=" + session.trimmingCharacters(in: .whitespacesAndNewlines), "Origin": server]
        func listed() async throws -> Bool {
            let data = try await request("GET", server + "/api/mobile/v2/devices", headers: headers)
            return try JSONDecoder().decode(List.self, from: data).devices.contains { $0.device_id == connected.device_id }
        }
        try require(try await listed(), "the dashboard to list the device")
        _ = try await request(
            "DELETE", server + "/api/mobile/v2/devices/" + connected.device_id.uuidString.lowercased(), headers: headers)
        try require(try await !listed(), "the dashboard to drop the revoked device")
    }

    func revoked(_ name: String, beside other: DeviceCheck, _ revoke: @Sendable () async throws -> Void) async throws {
        let access = try await access()
        let start = ContinuousClock.now
        try await revoke()
        try await refusedWithinAMinute("the direct connection", since: start) {
            let reply = try await answer(readCards, to: access)
            try require(reply.status != 401 || reply.reason == "device_revoked", "a device_revoked response")
            return reply.status
        }
        try await refusedWithinAMinute("the bridge", since: start) { try await bridgeStatus(access) }
        ended.append(access)
        try await other.outlasts(ended, name: name)
        await chat.inbox.refresh(back: nil)
        try require(chat.inbox.sessions.isEmpty, "the app to drop the cards of the revoked device")
        await device.run()
        try await requireDisconnected()
    }

    func outlasts(_ ended: [Access], name: String) async throws {
        let marker = "marker-\(name)"
        _ = try await post(name, children: ["go"], parts: button(marker + "card"))
        let card = try await card(name), press = press(card)
        for access in ended {
            try await requireRefused(access, [.device, readCards, press], marker: marker + "refused")
        }
        guard case .answered(200, _) = await device.send(press) else {
            throw CheckFailure(description: "the card did not take the other device's answer")
        }
        _ = try await check.waitForReply(to: marker + "card")
        _ = try await check.client.sendMessage(
            agentID: AgentDeskCheck.agent, text: marker + "chat", originID: UUID().uuidString, channelID: check.channel)
        _ = try await check.waitForReply(to: marker + "chat")
        let answers = try await inputs(marker + "card"), refused = try await inputs(marker + "refused")
        try require(answers == 1 && refused == 0, "only the other device to reach the agent, got \(answers) answers and \(refused) refused messages")
    }

    func staysConnected(_ body: @Sendable () async throws -> Void) async throws {
        watched = true
        defer { watched = false }
        let watch = Task {
            while watched {
                _ = try await check.client.fetchMessages(agentID: AgentDeskCheck.agent, channelID: check.channel)
                guard case .answered(200, _) = await device.send(.device) else {
                    throw CheckFailure(description: "the other device lost its direct connection")
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        try await body()
        watched = false
        try await watch.value
    }

    func revokeItself() async throws {
        let access = try await access()
        let (status, events) = try await check.client.openTaskEventStream()
        try require(status == 200, "the bridge to stream events, got \(status)")
        let reading = Task {
            for try await _ in events {}
            return ContinuousClock.now
        }
        let limit = Task {
            try await Task.sleep(for: .seconds(60))
            reading.cancel()
        }
        defer { limit.cancel() }
        let start = ContinuousClock.now
        device.revoke()
        await device.run()
        try await requireDisconnected()
        let took = try await reading.value - start
        try require(took > .zero && took < .seconds(60), "the bridge to end the open event stream within one minute, got \(took)")
        report("without a new request, the bridge", took)
        try await requireRefused(access, [.device, readCards], marker: "marker-itselfrefused")
    }
}
