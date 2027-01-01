import Foundation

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
            try await step("pairing") { try await check.pairing(approver: try setting("CHECK_APPROVER")) }
            try await step("agent list") { try await check.agentList() }
            try await step("messages") { try await check.messages() }
            try await step("catch-up") { try await check.catchUp(title: try setting("CHECK_DECISION")) }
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
