import CryptoKit
import Foundation

final class DeviceKeys: CrateDeviceKeyStore, @unchecked Sendable {
    private let key = P256.Signing.PrivateKey()
    func loadOrCreateKey() -> CrateDeviceKey { .software(key) }
    func resetKey() {}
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
            let client = BridgeClient(
                store: BridgeLocalStore(directory: URL(fileURLWithPath: try setting("CHECK_STORE"))),
                keyStore: InMemoryBridgeKeyStore()
            )
            let check = AgentDeskCheck(
                client: client,
                bridgeURL: try setting("CHECK_BRIDGE_URL"),
                channel: try setting("CHECK_CHANNEL"),
                hiddenChannel: try setting("CHECK_HIDDEN_CHANNEL")
            )
            let device = try DeviceCheck(check)
            try await step("device link") { try await device.link() }
            try await step("pairing") { try await check.pairing(approver: try setting("CHECK_APPROVER")) }
            try await step("agent list") { try await check.agentList() }
            try await step("messages") { try await check.messages() }
            try await step("catch-up") { try await check.catchUp(title: try setting("CHECK_DECISION")) }
            try await step("direct message decision") {
                try await check.catchUp(title: try setting("CHECK_DIRECT_DECISION"))
            }
            try await step("cards") { try await device.cards(decision: try setting("CHECK_DECISION")) }
            try await step("card place") { try await device.place() }
            try await step("deleted card message") { try await device.deletedMessage() }
            try await step("automations") { try await check.automations() }
            try await step("revocation") { try await check.revocation() }
        } catch {
            report("FAIL \(error)")
            exit(1)
        }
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

    func wait<Value: Sendable>(for expectation: String, _ read: @Sendable () async throws -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now + .seconds(60)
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

    func pairing(approver: String) async throws {
        let pairing = try await client.startPairing(bridgeURL: bridgeURL)
        try require(!pairing.approved, "a new pairing to wait for approval")
        let approval = Process()
        approval.executableURL = URL(fileURLWithPath: approver)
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

    func automations() async throws {
        try require(try await client.fetchAutomations().isEmpty, "no automations at the start")
        let later = try await create(.time, nextDueAt: timestamp(after: 3600), oneShot: true)
        try require(try await client.pauseAutomation(id: later.id).paused, "the automation to pause")
        try require(try await listed(later.id)?.paused == true, "the list to show the pause")
        try require(try await !client.resumeAutomation(id: later.id).paused, "the automation to resume")
        try await delete(later)

        try await delete(try await create(.web, url: "https://example.com/", webContains: "ready"))
        try await delete(try await create(.build, repo: "example/project", runID: 1))
        try await delete(try await create(.mail, fromContains: "sender", subjectContains: "report"))

        _ = try await client.createAutomation(BridgeAutomationDraft(
            agentID: Self.agent, triggerKind: .time, originID: UUID().uuidString, name: "soon",
            prompt: "marker-scheduled", nextDueAt: timestamp(after: 2), oneShot: true))
        _ = try await waitForReply(to: "marker-scheduled")
    }

    func create(
        _ kind: BridgeAutomationTriggerKind, nextDueAt: String? = nil, oneShot: Bool? = nil,
        fromContains: String? = nil, subjectContains: String? = nil, url: String? = nil, webContains: String? = nil,
        repo: String? = nil, runID: Int? = nil
    ) async throws -> BridgeAutomation {
        let created = try await client.createAutomation(BridgeAutomationDraft(
            agentID: Self.agent, triggerKind: kind, originID: UUID().uuidString, name: kind.rawValue,
            prompt: "marker-unused", nextDueAt: nextDueAt, oneShot: oneShot, fromContains: fromContains,
            subjectContains: subjectContains, url: url, webContains: webContains, repo: repo, runID: runID))
        let shown = try await listed(created.id)
        try require(shown?.triggerKind == kind, "the list to show a \(kind) automation, got \(String(describing: shown))")
        return created
    }

    func delete(_ automation: BridgeAutomation) async throws {
        try await client.deleteAutomation(id: automation.id)
        try require(try await listed(automation.id) == nil, "the \(automation.name) automation to be deleted")
    }

    func listed(_ id: String) async throws -> BridgeAutomation? {
        try await client.fetchAutomations().first { $0.id == id }
    }

    func timestamp(after seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds))
    }

    func revocation() async throws {
        guard let grant = await client.cachedSnapshot().grantVersion else {
            throw CheckFailure(description: "the grant is missing before revocation")
        }
        @Sendable func send() async throws {
            _ = try await client.sendSharedMessage(
                bridgeURL: bridgeURL, grantVersion: grant, agentID: Self.agent, text: "marker-revoked",
                originID: UUID().uuidString)
        }
        try await send()
        try await client.revokeGrant()
        try await requireRejection(.unauthorized, "a message with the revoked grant", send)
    }
}

@MainActor
final class DeviceCheck {
    private let check: AgentDeskCheck
    private let server: String
    private let discord: String
    private let wire: Wire
    private let device: CrateDeviceSession
    private let chat: ChatModel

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

    init(_ check: AgentDeskCheck) throws {
        self.check = check
        server = try AgentDeskCheck.setting("CHECK_AGENTDESK_URL")
        discord = try AgentDeskCheck.setting("CHECK_DISCORD_URL")
        let wire = Wire(server: URL(string: server)!)
        self.wire = wire
        let device = try CrateDeviceSession(
            origin: try AgentDeskCheck.setting("CHECK_DEVICE_ORIGIN"), bridge: check.client, keys: DeviceKeys(),
            defaults: UserDefaults(suiteName: "device-check-\(ProcessInfo.processInfo.processIdentifier)")!,
            wait: { _ in try await Task.sleep(for: .milliseconds(200)) }, isVPNConnected: { true },
            transport: { try await wire.send($0) })
        self.device = device
        chat = ChatModel(client: check.client, navigationRouter: ChatNavigationRouter(), inbox: CardInbox { await device.send($0) })
    }

    private func require(_ condition: Bool, _ expectation: String) throws { try check.require(condition, expectation) }

    private func request(_ method: String, _ address: String, body: String? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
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

    func link() async throws {
        await chat.inbox.refresh(back: nil)
        try require(wire.pressed.isEmpty && !device.cards && chat.inbox.sessions.isEmpty, "no cards before the device is connected")
        device.begin(name: "Check")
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
        let late = #"{"channel_id":"\#(check.channel)","component_id":"go","kind":"button","revision":\#(card.card.revision)}"#
        guard case .answered(409, _) = await device.send(.press(card: card.id, body: Data(late.utf8))) else {
            throw CheckFailure(description: "the server took an answer for a deleted card")
        }
    }
}
