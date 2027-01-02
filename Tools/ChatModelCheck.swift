import Foundation
import SwiftUI

private struct CheckFailure: Error { let message: String }

@MainActor private var checks = 0

@MainActor
private func expect(_ condition: Bool, _ message: String, line: Int = #line) throws {
    checks += 1
    guard condition else { throw CheckFailure(message: "line \(line): \(message)") }
}

@MainActor
private func eventually(_ message: String, line: Int = #line, _ done: () async -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(5)
    while await !done() {
        guard ContinuousClock.now < limit else { throw CheckFailure(message: "line \(line): timed out: \(message)") }
        try await Task.sleep(for: .milliseconds(2))
    }
}

private actor Server {
    private var pages: [String: [BridgeMessage]] = [:]
    private var delayedReplies: [String: (remainingPolls: Int, messages: [BridgeMessage])] = [:]
    private var olderPages: [String: [BridgeMessage]] = [:]
    private var histories: [String: [BridgeMessage]] = [:]
    private var nextTurnID = "turn-new"
    private var statuses: [String: (code: Int, error: String)] = [:]
    private var nonJSONResponse: [String: (code: Int, body: String)] = [:]
    private var held: Set<String> = []
    private var answersToHold: Set<String> = []
    private(set) var heldAnswers = 0
    private var offline = false
    private var modelByKey: [String: String?] = [:]
    private var modelOutcome = "applied"
    private var stopAlreadyIdle = false
    private(set) var requests: [String: Int] = [:]
    private(set) var origins: [String] = []

    func setMessages(_ messages: [BridgeMessage], for key: String) { pages[key] = messages }
    func setDelayedReply(_ messages: [BridgeMessage], afterEmptyPolls polls: Int, for key: String) {
        delayedReplies[key] = (polls, messages)
    }
    func setNextTurnID(_ turnID: String) { nextTurnID = turnID }
    func setOlder(_ messages: [BridgeMessage], for key: String) { olderPages[key] = messages }
    func setHistory(_ messages: [BridgeMessage], for key: String) { histories[key] = messages }
    func setModel(_ model: String?, for key: String) { modelByKey[key] = model }
    func setModelOutcome(_ outcome: String) { modelOutcome = outcome }
    func setStopAlreadyIdle(_ value: Bool) { stopAlreadyIdle = value }
    func setStatus(_ code: Int?, error: String = "failed", for route: String) {
        statuses[route] = code.map { ($0, error) }
    }
    func setRawResponse(_ response: (code: Int, body: String)?, for route: String) {
        nonJSONResponse[route] = response
    }
    func hold(_ key: String) { held.insert(key) }
    func release(_ key: String) { held.remove(key) }
    func holdAnswer(_ key: String) { answersToHold.insert(key) }
    func releaseAnswers() { heldAnswers = 0 }
    func setOffline(_ value: Bool) { offline = value }
    func resetCounts() { requests = [:] }

    func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let method = request.httpMethod,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        let segments = url.path.split(separator: "/").map(String.init)
        let last = segments.last ?? ""
        let known = ["pairings", "redeem", "messages", "agents", "events", "stop", "new-conversation", "conversation-settings", "model"]
        let route = "\(method) \(known.contains(last) ? last : "grant")"
        requests[route, default: 0] += 1
        if offline { throw URLError(.notConnectedToInternet) }
        func reply(_ body: String, _ code: Int = 200) throws -> (Data, URLResponse) {
            guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (Data(body.utf8), response)
        }
        let query = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let agentID = last == "events" ? (query["watch_agent"] ?? "") : (segments.count >= 2 ? segments[segments.count - 2] : "")
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let channel = query["channel_id"] ?? query["watch_channel"] ?? body?["channel_id"] as? String
        let key = BridgeClient.conversationKey(agentID: agentID, channelID: channel)
        while (last == "messages" || last == "events"), method == "GET",
              held.contains(key) || (query["before"] != nil && held.contains("older \(key)")) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        while last == "messages", method == "POST", held.contains("send \(key)") {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if last == "messages", method == "POST", let origin = body?["origin_id"] as? String { origins.append(origin) }
        if let raw = nonJSONResponse[route] {
            return try reply(raw.body, raw.code)
        }
        if let status = statuses[route] ?? statuses["\(route) \(key)"] {
            return try reply(#"{"error":"\#(status.error)"}"#, status.code)
        }
        switch route {
        case "GET events":
            let turnID = query["watch_turn"] ?? "turn-new"
            let sse = "id: 1\nevent: task_finished\ndata: {\"seq\":1,\"event_id\":\"turn:\(agentID):\(turnID)\",\"source\":\"agent_turn\",\"kind\":\"completed\",\"agent_id\":\"\(agentID)\",\"agent_name\":\"Alpha\",\"turn_id\":\"\(turnID)\",\"title\":\"Alpha\",\"summary\":\"\"}\n\n"
            return try reply(sse)
        case "GET agents", "POST redeem":
            return try reply(#"{"agents":["alpha","beta"],"agent_details":[{"id":"alpha","name":"Alpha"},{"id":"beta","name":"Beta"}],"grant_version":"grant-1","expires_in":3600}"#)
        case "GET messages":
            if let history = histories[key] {
                let end = query["before"].flatMap { Int($0) } ?? history.count
                let start = max(0, end - 2 * (Int(query["limit"] ?? "") ?? 20))
                let encoded = try JSONEncoder().encode(Array(history[start..<end]))
                let next = start > 0 ? "\"\(start)\"" : "null"
                return try reply(#"{"agent_id":"\#(agentID)","messages":\#(String(decoding: encoded, as: UTF8.self)),"next_before":\#(next)}"#)
            }
            let older = query["before"] != nil
            if !older, var delayed = delayedReplies[key] {
                if delayed.remainingPolls > 0 {
                    delayed.remainingPolls -= 1
                    delayedReplies[key] = delayed
                } else {
                    pages[key] = delayed.messages
                    delayedReplies.removeValue(forKey: key)
                }
            }
            let encoded = try JSONEncoder().encode((older ? olderPages : pages)[key] ?? [])
            let next = !older && olderPages[key] != nil ? #""cursor-1""# : "null"
            if answersToHold.remove(key) != nil {
                heldAnswers += 1
                while heldAnswers > 0 { try? await Task.sleep(for: .milliseconds(2)) }
            }
            return try reply(#"{"agent_id":"\#(agentID)","messages":\#(String(decoding: encoded, as: UTF8.self)),"next_before":\#(next)}"#)
        case "POST messages":
            let origin = body?["origin_id"] as? String ?? ""
            return try reply(#"{"ok":true,"agent_id":"\#(agentID)","origin_id":"\#(origin)","turn_id":"\#(nextTurnID)","delivery":"delivered","mirrored":false}"#)
        case "POST stop":
            let stopped = !stopAlreadyIdle
            return try reply(#"{"ok":true,"stopped":\#(stopped),"already_idle":\#(stopAlreadyIdle)}"#)
        case "POST new-conversation":
            return try reply(#"{"ok":true,"cleared":true,"turn_stopped":false,"notice":"reset"}"#)
        case "GET conversation-settings":
            let current = modelByKey[key] ?? nil
            let modelJSON = current.map { #""\#($0)""# } ?? "null"
            return try reply(#"{"agent_id":"\#(agentID)","provider":"claude","model":\#(modelJSON),"available_models":["default","opus","sonnet","haiku"],"active_turn":false}"#)
        case "POST model":
            let requested = (body?["model"] as? String) ?? "default"
            let effective: String? = requested.caseInsensitiveCompare("default") == .orderedSame ? nil : requested
            let modelJSON = effective.map { #""\#($0)""# } ?? "null"
            return try reply(#"{"ok":true,"agent_id":"\#(agentID)","provider":"claude","model":\#(modelJSON),"outcome":"\#(modelOutcome)","notice":"updated"}"#)
        default:
            return try reply("{}")
        }
    }
}

private func message(_ id: String, _ role: String, _ text: String, minute: Int) -> BridgeMessage {
    BridgeMessage(
        id: "\(id):\(role)", turnID: id, role: role, text: text,
        createdAt: "2027-01-01T00:\(minute < 10 ? "0" : "")\(minute):00Z", channelID: nil, model: nil
    )
}

private func talk(_ turns: ClosedRange<Int>) -> [BridgeMessage] {
    turns.flatMap { turn in
        ["user", "assistant"].map { role in
            BridgeMessage(
                id: "turn-\(turn):\(role)", turnID: "turn-\(turn)", role: role, text: "\(role) \(turn)",
                createdAt: String(format: "2027-01-01T%02d:%02d:00Z", turn / 60, turn % 60), channelID: nil, model: nil
            )
        }
    }
}

private func cardJSON(
    _ id: String, at created: String, revision: Int = 1, state: String = "open", kind: String = "card",
    channel: String = "41", parent: String = "41", agent: String = "alpha", after: String? = nil
) -> String {
    #"{"card_id":"\#(id)","mark":"\#(id)-\#(revision)-\#(state)","agent_id":"\#(agent)","provider":"claude","channel_id":"\#(channel)","parent_channel_id":"\#(parent)","message_id":"7","kind":"\#(kind)","question":"Which one?","surface":{"version":"1.0","createSurface":{"surfaceId":"ask","catalogId":"https://openui.com/catalogs/channels","components":[{"id":"root","component":"Button","child":"go","action":{"event":{"name":"go"}}},{"id":"go","component":"Text","text":"Start \#(id)"}]}},"original":null,"revision":\#(revision),"state":"\#(state)","refused":null,"answered_by":null,"answer":null,"answerable_until":null,"created_at":"\#(created)","after_turn_id":\#(after.map { "\"\($0)\"" } ?? "null")}"#
}

@MainActor
private final class CardServer {
    var cards: [(id: String, json: String)] = []
    var pressed: [Data] = []
    var queries: [(known: [String: String], after: String?)] = []
    var reply: CrateDeviceSession.Delivery = .lost
    var denied: CrateDeviceSession.Delivery?
    var reachable = true
    var page = 20

    func post(_ endpoint: CrateDeviceIdentity.Endpoint) async -> CrateDeviceSession.Delivery {
        guard reachable else { return .lost }
        switch endpoint {
        case .press(_, let body):
            pressed.append(body)
            return reply
        case .cards(let body):
            if let denied { return denied }
            guard let query = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return .lost }
            let known = query["known"] as? [String: String] ?? [:], after = query["after"] as? String
            queries.append((known, after))
            let start = after.flatMap { Int($0) } ?? 0
            let listed = cards.dropFirst(start).prefix(100)
            let changed = listed.filter { card in known[card.id].map { !card.json.contains("\"mark\":\"\($0)\"") } ?? true }
            let more = changed.count > page
            let next = !more && cards.count > start + 100 ? "\"\(start + 100)\"" : "null"
            let order = listed.map { "\"\($0.id)\"" }.joined(separator: ",")
            let text = #"{"order":[\#(order)],"cards":[\#(changed.prefix(page).map(\.json).joined(separator: ","))],"more":\#(more),"next_after":\#(next)}"#
            return .answered(200, Data(text.utf8))
        default: return .unsent
        }
    }
}

@MainActor
private final class Screen {
    let model: ChatModel
    private(set) var events: [String] = []

    init(_ model: ChatModel) {
        self.model = model
        model.onEvent = { [weak self] event in
            switch event {
            case .closeSearch: break
            case .stopVoice: self?.events.append("stopVoice")
            case .endEditing: self?.events.append("endEditing")
            case .sent: self?.events.append("sent")
            case .sendFailed: self?.events.append("sendFailed")
            case .replyArrived(let text): self?.events.append("reply:\(text)")
            case .refreshUpdates: self?.events.append("refreshUpdates")
            case .disconnected: self?.events.append("disconnected")
            }
        }
    }

    func count(_ event: String) -> Int { events.filter { $0 == event }.count }
}

@MainActor
private final class Fixture {
    let server: Server
    let screen: Screen
    private let conversations: Conversations
    private let directory: URL

    var model: ChatModel { screen.model }
    var events: [String] { screen.events }

    convenience init(_ folder: URL, paired: Bool = true, inbox: CardInbox = CardInbox(), prepare: @escaping @Sendable (inout BridgeCacheSnapshot) -> Void = { _ in }) async throws {
        let directory = folder.appendingPathComponent(UUID().uuidString)
        let store = BridgeLocalStore(directory: directory)
        try await store.update {
            $0.bridgeURL = "https://bridge.example"
            if paired {
                $0.grantVersion = "grant-1"
                $0.agents = [BridgeAgent(id: "alpha", name: "Alpha"), BridgeAgent(id: "beta", name: "Beta")]
                $0.selectedAgentID = "alpha"
            }
            prepare(&$0)
        }
        self.init(directory: directory, store: store, server: Server(), inbox: inbox)
    }

    func restarted() -> Fixture {
        model.stop()
        return Fixture(directory: directory, store: BridgeLocalStore(directory: directory), server: server, inbox: CardInbox())
    }

    init(directory: URL, store: BridgeLocalStore, server: Server, inbox: CardInbox) {
        self.directory = directory
        self.server = server
        let client = BridgeClient(
            store: store, keyStore: InMemoryBridgeKeyStore(), now: { 1_798_761_600 },
            retryDelay: .milliseconds(1), transport: { try await server.respond(to: $0) }
        )
        conversations = Conversations(client: client, inbox: inbox, replyPollInterval: .milliseconds(10))
        screen = Screen(ChatModel(conversations: conversations, navigationRouter: ChatNavigationRouter()))
    }

    func openScreen(_ agentID: String) async throws -> Screen {
        let screen = Screen(ChatModel(conversations: conversations, navigationRouter: ChatNavigationRouter()))
        await screen.model.load()
        await screen.model.switchConversation(toAgentID: agentID, channelID: nil)
        try await eventually("another screen opens") { !screen.model.busy }
        return screen
    }

    func share(_ text: String, to agentID: String) async -> Bool {
        await conversations.appendToDraft(text, target: ChatNavigationTarget(agentID: agentID, channelID: nil))
    }

    func open() async throws {
        await model.load()
        try await eventually("the first load ends") { !model.busy }
    }

    func count(_ event: String) -> Int { screen.count(event) }

    func results(_ action: () async throws -> Void) async throws -> [String] {
        let start = events.count
        try await action()
        try await eventually("the action ends") { !model.busy && !model.loadingOlder }
        return events.dropFirst(start).filter { $0 == "sent" || $0 == "sendFailed" }
    }
}

@main
@MainActor
private enum ChatModelCheck {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-model-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await opening(folder)
        try await switching(folder)
        try await switchingChannelsSavedByOldVersion(folder)
        try await sending(folder)
        try await leavingWhileWaiting(folder)
        try await restartingWhileWaiting(folder)
        try await waitsThatCannotEnd(folder)
        try await failedSends(folder)
        try await failures(folder)
        try await readingPosition(folder)
        try scrollKeepsBottomWhenViewportShrinks()
        try await olderMessages(folder)
        try await longAbsence(folder)
        try await longAbsenceAfterSending(folder)
        try await longAbsenceWhileLoadingOlder(folder)
        try await attachments(folder)
        try await connecting(folder)
        try await pairingFailures(folder)
        try await sharedAccess(folder)
        try await conversationControls(folder)
        try await pressResults(folder)
        try cardPlaces()
        try await cardInbox()
        try await cardReplies()
        try await cardAnswerLookup()
        try await revokedDevice(folder)
        try await cardPageEdges()
        try await cardsInChat(folder)
        try await twoConversations(folder)
        try await oneConversationTwice(folder)
        try await closingWhileWaiting(folder)
        try await closingWhileSending(folder)
        try await requestCounts(folder)
        try await cardsOnTwoScreens(folder)
        try await hiddenConversations(folder)
        try await endingOnEveryScreen(folder)
        try await latePages(folder)
        print("ChatModelCheck passed (\(checks) checks)")
    }

    private static func cardPlaces() throws {
        let inbox = CardInbox()
        func session(_ json: String) throws -> AgentCardSession {
            try AgentCardSession(JSONDecoder().decode(AgentCard.self, from: Data(json.utf8)), transport: inbox)
        }
        func order(_ messages: [BridgeMessage], _ cards: [String], hasOlder: Bool = false) throws -> [String] {
            ChatCards.rows(messages, cards: try cards.map(session), hasOlder: hasOlder).map(\.id)
        }
        func snowflake(minute: Int, second: Int = 0) -> String {
            let base = BridgeTimestamp.date("2027-01-01T00:00:00Z")!.timeIntervalSince1970
            return "discord:41:\((UInt64(base * 1000) + UInt64(minute * 60 + second) * 1000 - 1_420_070_400_000) << 22)"
        }
        let one = snowflake(minute: 1), two = snowflake(minute: 10)
        let talk = [message(one, "user", "q1", minute: 5), message(one, "assistant", "a1", minute: 5),
                    message(two, "user", "q2", minute: 15), message(two, "assistant", "a2", minute: 15)]
        let ids = talk.map(\.id)
        try expect(try order(talk, [cardJSON("a", at: "2027-01-01T00:15:30Z", after: one)]) == [ids[0], ids[1], "card:a", ids[2], ids[3]], "a card follows the turn it names")
        try expect(try order(talk, [cardJSON("a", at: "2027-01-01T00:12:00.123456Z")]) == [ids[0], ids[1], ids[2], "card:a", ids[3]], "a card posted during a turn sits between its question and answer")
        try expect(try order(talk, [cardJSON("a", at: "2027-01-01T00:07:00Z")]) == [ids[0], ids[1], "card:a", ids[2], ids[3]], "a card posted between turns sits between them")
        try expect(try order(talk, [cardJSON("b", at: "2027-01-01T00:21:00Z"), cardJSON("a", at: "2027-01-01T00:20:00Z")]) == ids + ["card:a", "card:b"], "later cards keep their order at the end")
        let old = cardJSON("a", at: "2026-12-31T23:00:00Z")
        try expect(try order(talk, [old], hasOlder: true) == ids, "a card older than the loaded messages waits for them")
        try expect(try order(talk, [old]) == ["card:a"] + ids, "a card older than the whole conversation sits on top")
        try expect(try order([], [old]) == ["card:a"], "a conversation can hold only a card")
        let running = talk + [message(snowflake(minute: 20), "user", "q3", minute: 20)]
        try expect(try order(running, [cardJSON("a", at: "2027-01-01T00:22:00Z")]) == running.map(\.id) + ["card:a"], "a card of a running turn sits at the end")
        let first = "discord:41:\(18_000_000_000_000_000_000 as UInt64)", second = "discord:41:\(18_000_000_000_000_000_001 as UInt64)"
        let made = [message(first, "user", "q1", minute: 5), message(first, "assistant", "a1", minute: 5),
                    message(second, "user", "q2", minute: 15), message(second, "assistant", "a2", minute: 15)]
        try expect(try order(made, [cardJSON("a", at: "2027-01-01T00:12:00Z")]) == [made[0].id, made[1].id, made[2].id, "card:a", made[3].id], "a made-up turn number starts after the turn before it")
        let waiting = made + [message("local", "user", "q3", minute: 30)]
        try expect(try order(waiting, [cardJSON("a", at: "2027-01-01T00:16:00Z")]) == made.map(\.id) + ["card:a", "local:user"], "a card stays above a question asked after it")
        func question(_ messages: [BridgeMessage]) throws -> String? {
            for case .card(_, let question) in ChatCards.rows(messages, cards: [try session(cardJSON("a", at: "2027-01-01T00:16:00Z", kind: "answer", after: two))], hasOlder: false) { return question }
            return nil
        }
        try expect(try question(talk) == nil && question(Array(talk.prefix(2))) == "Which one?", "answer buttons carry their question only when its message is missing")
    }

    private static func cardInbox() async throws {
        let server = CardServer(), inbox = CardInbox(post: server.post)
        func stamp(_ index: Int) -> String { "2027-01-01T0\(9 - index / 60):\(String(format: "%02d", 59 - index % 60)):00.5Z" }
        server.cards = (0..<130).map { ("c\($0)", cardJSON("c\($0)", at: stamp($0))) }
        await inbox.refresh(back: nil)
        try expect(inbox.sessions.count == 100 && server.queries.count == 5, "one page arrives in parts of 20")
        server.queries = []
        await inbox.refresh(back: nil)
        try expect(server.queries.count == 1 && server.queries[0].known.count == 100, "a quiet refresh is one request")
        await inbox.refresh(back: BridgeTimestamp.date("2027-01-01T07:55:00Z"))
        try expect(inbox.sessions["c124"] != nil && server.queries.last?.after == "100", "older cards load when older messages need them")
        server.queries = []
        await inbox.refresh(back: BridgeTimestamp.date("2027-01-01T09:30:00Z"))
        try expect(server.queries.count == 1, "older cards are not asked for when no message needs them")

        let session = inbox.sessions["c3"]!
        server.cards[3].json = cardJSON("c3", at: stamp(3), revision: 2, state: "answered")
        await inbox.refresh(back: nil)
        try expect(inbox.sessions["c3"] === session && session.phase == .answered, "a changed card updates in place")

        let pressed = inbox.sessions["c0"]!
        server.reply = .lost
        await pressed.press(pressed.surface.components["root"]!)
        try expect(pressed.phase == .failed && server.pressed.count == 1 && server.queries.last?.known["c0"] == nil, "a lost answer is checked on the server before another send")
        server.cards[0].json = cardJSON("c0", at: stamp(0), revision: 2, state: "sending")
        server.reply = .answered(200, Data(#"{"card":\#(server.cards[0].json)}"#.utf8))
        await pressed.retry()
        try expect(pressed.phase == .sending && server.pressed.count == 2 && server.pressed[0] == server.pressed[1], "the second send is byte for byte the first")
        for (status, reason, phase, notice) in [
            (503, "cards_not_open", AgentCardSession.Phase.live, AgentCardSession.Notice?.some(.off)),
            (400, "invalid_request", .live, .invalid), (409, "card_changed", .failed, nil), (503, "cards_unavailable", .failed, nil)
        ] {
            let card = inbox.sessions[reason == "invalid_request" ? "c5" : "c\(6 + reason.count)"]!
            server.reply = .answered(status, Data(#"{"error":"no","context":{"reason":"\#(reason)"}}"#.utf8))
            await card.press(card.surface.components["root"]!)
            try expect(card.phase == phase && card.notice == notice, "\(reason) is shown as it is")
        }
        server.cards = Array(server.cards.prefix(50).dropFirst(2))
        await inbox.refresh(back: nil)
        try expect(inbox.sessions["c1"] == nil && pressed.phase == .withdrawn, "a card gone from the server leaves unless it was being answered")
    }

    private static func cardReplies() async throws {
        let server = CardServer(), inbox = CardInbox(post: server.post)
        server.cards = [("ask", cardJSON("ask", at: "2027-01-01T00:05:00Z"))]
        await inbox.refresh(back: nil)
        inbox.clear()
        await inbox.refresh(back: nil)
        try expect(inbox.sessions["ask"] != nil, "cards come back after the device connects again")
        func reply(_ delivery: CrateDeviceSession.Delivery) async -> String {
            server.reply = delivery
            switch await inbox.send(Data(), to: "ask") {
            case .taken: return "taken"
            case .invalid: return "invalid"
            case .off: return "off"
            case .unsent: return "unsent"
            case .refused: return "refused"
            case .lost: return "lost"
            }
        }
        let empty = Data("{}".utf8)
        for (delivery, expected) in [
            (.unsent, "unsent"), (.lost, "lost"), (.answered(200, empty), "lost"), (.answered(400, empty), "invalid"),
            (.answered(404, empty), "refused"), (.answered(409, empty), "refused"), (.answered(429, empty), "unsent"),
            (.answered(500, empty), "lost"), (.answered(503, empty), "lost")
        ] as [(CrateDeviceSession.Delivery, String)] {
            let got = await reply(delivery)
            try expect(got == expected, "\(delivery) is \(expected), got \(got)")
        }
    }

    private static func cardAnswerLookup() async throws {
        let server = CardServer(), inbox = CardInbox(post: server.post)
        func json(_ index: Int, revision: Int = 1) -> String {
            cardJSON("c\(index)", at: "2027-01-01T00:\(59 - index):00Z", revision: revision)
        }
        server.cards = (0..<30).map { ("c\($0)", json($0)) }
        await inbox.refresh(back: nil)
        func press(_ id: String) async -> AgentCardSession {
            let card = inbox.sessions[id]!
            await card.press(card.surface.components["root"]!)
            return card
        }
        for index in 0..<25 { server.cards[index].json = json(index, revision: 2) }
        let found = await press("c28")
        try expect(found.phase == .failed, "an answer is looked up past the first part of a page, got \(found.phase)")
        server.cards.removeAll { $0.id == "c27" }
        let gone = await press("c27")
        try expect(gone.phase == .withdrawn, "a card the server no longer has is withdrawn, got \(gone.phase)")
        server.reachable = false
        let unknown = await press("c26")
        try expect(unknown.phase == .unknown, "a card that cannot be checked is not called withdrawn, got \(unknown.phase)")
    }

    private static func revokedDevice(_ folder: URL) async throws {
        for reason in ["device_revoked", "device_expired", "device_unknown"] {
            for pressing in [true, false] {
                let server = CardServer(), inbox = CardInbox(post: server.post), f = try await Fixture(folder, inbox: inbox)
                try await f.open()
                server.cards = [("ask", cardJSON("ask", at: "2027-01-01T00:05:00Z", kind: "permission"))]
                await inbox.refresh(back: nil)
                try expect(f.model.conversationCards.count == 1 && f.model.cardWatch.hurried, "an open permission request shows and speeds up checks")
                let card = inbox.sessions["ask"]!
                server.reply = .answered(401, Data(#"{"error":"no","context":{"reason":"\#(reason)"}}"#.utf8))
                server.denied = server.reply
                if pressing { await card.press(card.surface.components["root"]!) } else { await inbox.refresh(back: nil) }
                try expect(f.model.conversationCards.isEmpty && f.model.notice == "deviceRevoked", "\(reason) hides the request and says why")
                await inbox.refresh(back: nil)
                try expect(f.model.conversationCards.isEmpty && server.pressed.count == (pressing ? 1 : 0), "\(reason) keeps the request hidden and unanswered")
            }
        }
        let server = CardServer(), inbox = CardInbox(post: server.post), f = try await Fixture(folder, inbox: inbox)
        try await f.open()
        server.cards = [("ask", cardJSON("ask", at: "2027-01-01T00:05:00Z", kind: "permission"))]
        await inbox.refresh(back: nil)
        server.denied = .answered(401, Data(#"{"error":"no","context":{"reason":"clock_skew"}}"#.utf8))
        await inbox.refresh(back: nil)
        try expect(f.model.conversationCards.count == 1 && f.model.notice == nil, "another refusal does not hide the request")
        server.denied = nil
        server.cards[0].json = cardJSON("ask", at: "2027-01-01T00:05:00Z", revision: 2, state: "answered", kind: "permission")
        await inbox.refresh(back: nil)
        try expect(f.model.conversationCards.first?.phase == .answered && !f.model.cardWatch.hurried, "an answered request stays and checks slow down")
    }

    private static func cardPageEdges() async throws {
        let server = CardServer(), inbox = CardInbox(post: server.post)
        func stamp(_ index: Int) -> String {
            switch index {
            case 97...99: "2027-01-01T05:00:00.123457Z"
            case 100...102: "2027-01-01T05:00:00.123456Z"
            case 199...201: "2027-01-01T03:00:00Z"
            default: "2027-01-01T0\(index < 97 ? 9 : index < 199 ? 4 : 2):\(String(format: "%02d", 59 - index % 100 / 2)):\(index % 2 == 0 ? 30 : 10)Z"
            }
        }
        func name(_ index: Int) -> String { "p" + String(format: "%03d", index) }
        server.cards = (0..<230).map { (name($0), cardJSON(name($0), at: stamp($0))) }
        let oldest = BridgeTimestamp.date("2027-01-01T01:00:00Z")
        server.reply = .lost
        await inbox.refresh(back: oldest)
        try expect(inbox.sessions.count == 230, "every card of three pages stays, got \(inbox.sessions.count)")
        let edges = [97, 98, 99, 100, 101, 102, 198, 199, 200, 201].map { inbox.sessions[name($0)]! }
        let failed = inbox.sessions["p099"]!, typed = inbox.sessions["p199"]!
        typed.drafts["form"] = AgentCardDraft(inputs: ["note": "kept"])
        await failed.press(failed.surface.components["root"]!)
        try expect(failed.phase == .failed, "the last card of a page can be checked after a lost answer")
        server.queries = []
        await inbox.refresh(back: oldest)
        try expect(server.queries.map { $0.known.count } == [100, 100, 30] && server.queries[1].known["p099"] == nil, "each page asks only about its own cards, got \(server.queries.map { $0.known.count })")
        try expect(edges.allSatisfy { inbox.sessions[$0.id] === $0 } && failed.phase == .failed && typed.drafts["form"] != nil, "cards at page edges keep their state")

        server.cards.insert(("newest", cardJSON("newest", at: "2027-01-01T09:59:59Z")), at: 0)
        await failed.retry()
        try expect(failed.phase == .failed, "a card pushed to the next page is still found")
        await inbox.refresh(back: oldest)
        try expect(inbox.sessions.count == 231 && edges.allSatisfy { inbox.sessions[$0.id] === $0 }, "a new card pushes others over page edges without losing them")
        server.cards.removeAll { $0.id == "p100" }
        await inbox.refresh(back: oldest)
        try expect(inbox.sessions["p100"] == nil && inbox.sessions.count == 230, "a card gone from the edge of a page still leaves")
    }

    private static func cardsInChat(_ folder: URL) async throws {
        let server = CardServer(), inbox = CardInbox(post: server.post), f = try await Fixture(folder, inbox: inbox)
        await f.server.setMessages([message("t1", "user", "q", minute: 1), message("t1", "assistant", "a", minute: 2)], for: "alpha")
        try await f.open()
        server.cards = [("mine", cardJSON("mine", at: "2027-01-01T00:05:00Z")),
                        ("thread", cardJSON("thread", at: "2027-01-01T00:04:00Z", channel: "42")),
                        ("other", cardJSON("other", at: "2027-01-01T00:03:00Z", agent: "beta")),
                        ("gone", cardJSON("gone", at: "2027-01-01T00:03:00Z", state: "withdrawn", kind: "answer"))]
        try expect(f.model.rows(showsCards: true).count == 2 && server.queries.isEmpty, "nothing is asked until the chat follows cards")
        f.model.scroll.isNearBottom = false
        let follow = Task { await f.model.followCards(settle: .zero, busy: .milliseconds(5), idle: .milliseconds(5)) }
        try await eventually("cards arrive") { server.queries.count > 1 }
        try expect(f.model.rows(showsCards: true).map(\.id) == ["t1:user", "t1:assistant", "card:thread", "card:mine"], "only this agent's cards show, closed answer buttons do not")
        try expect(f.model.rows(showsCards: false).count == 2 && !f.model.scroll.hasUnreadBelow, "cards stay hidden while the server has them off")
        server.cards.insert(("new", cardJSON("new", at: "2027-01-01T00:06:00Z")), at: 0)
        try await eventually("a new card is announced below") { f.model.scroll.hasUnreadBelow }
        try expect(!f.model.cardWatch.hurried, "a quiet chat asks less often")
        server.cards[0].json = cardJSON("new", at: "2027-01-01T00:06:00Z", revision: 2, state: "sending")
        try await eventually("a card on its way speeds up checks") { f.model.cardWatch.hurried }
        follow.cancel()
        await follow.value
        let asked = server.queries.count
        try await Task.sleep(for: .milliseconds(30))
        try expect(server.queries.count == asked, "leaving the chat stops asking")
        try expect(f.model.rows(showsCards: true).filter { $0.matches("start mine") }.map(\.id) == ["card:mine"], "search finds card text")
        await f.model.clearLocalState(clearStore: false)
        try expect(inbox.sessions.isEmpty, "disconnecting clears cards")
    }

    private static func opening(_ folder: URL) async throws {
        let f = try await Fixture(folder) {
            $0.messagesByAgent["alpha"] = [message("t1", "assistant", "saved", minute: 1)]
            $0.draftsByConversation["alpha"] = "unsent"
        }
        await f.server.setMessages([message("t1", "assistant", "saved", minute: 1), message("t2", "assistant", "fresh", minute: 2)], for: "alpha")
        await f.server.hold("alpha")
        await f.model.load()
        try expect(f.model.messages.map(\.text) == ["saved"] && f.model.draft == "unsent", "saved messages and the draft show before the server answers")
        await f.server.release("alpha")
        try await eventually("fresh messages arrive") { f.model.messages.map(\.text) == ["saved", "fresh"] && !f.model.busy }
        let requests = await f.server.requests
        try expect(requests == ["GET agents": 1, "GET messages": 1], "opening the chat makes one request each for agents and messages")
        try expect(f.count("refreshUpdates") == 1, "opening the chat refreshes updates once")
    }

    private static func switching(_ folder: URL) async throws {
        let f = try await Fixture(folder) { $0.draftsByConversation["beta"] = "for beta" }
        await f.server.setMessages([message("a1", "assistant", "from alpha", minute: 1)], for: "alpha")
        await f.server.setMessages([message("b1", "assistant", "from beta", minute: 1)], for: "beta")
        await f.server.hold("alpha")
        await f.model.load()
        try await eventually("the first conversation is loading") { await f.server.requests["GET messages"] == 1 }
        f.model.draft = "for alpha"
        await f.server.resetCounts()
        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        try expect(f.model.messages.map(\.text) == ["from beta"] && f.model.draft == "for beta", "the other conversation shows its own messages and draft")
        await f.server.release("alpha")
        try await Task.sleep(for: .milliseconds(30))
        try expect(f.model.messages.map(\.text) == ["from beta"], "a late answer never enters another conversation")
        let requests = await f.server.requests
        try expect(requests == ["GET messages": 1], "switching makes one request")
        await f.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(f.model.draft == "for alpha" && f.model.messages.map(\.text) == ["from alpha"], "going back restores the draft")
    }

    private static func switchingChannelsSavedByOldVersion(_ folder: URL) async throws {
        let directory = folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let saved = #"""
        {"bridgeURL":"https://bridge.example","grantVersion":"grant-1","agents":[{"id":"alpha","name":"Alpha","channels":[{"id":"41","name":"alpha-cc","provider":"claude"},{"id":"42","name":"alpha-cdx","provider":"codex"}]}],"selectedAgentID":"alpha","selectedChannelID":"41","messagesByAgent":{"alpha#41":[{"id":"t1:assistant","turn_id":"t1","role":"assistant","text":"from 41","created_at":"2027-01-01T00:01:00Z","attachments":[]}],"alpha#42":[{"id":"t2:assistant","turn_id":"t2","role":"assistant","text":"from 42","created_at":"2027-01-01T00:02:00Z","attachments":[]}]},"draftsByConversation":{"alpha#41":"for 41","alpha#42":"for 42"}}
        """#
        try Data(saved.utf8).write(to: directory.appendingPathComponent("bridge-cache.json"))
        let f = Fixture(directory: directory, store: BridgeLocalStore(directory: directory), server: Server(), inbox: CardInbox())
        await f.server.setOffline(true)
        try await f.open()
        try expect(f.model.messages.map(\.text) == ["from 41"] && f.model.draft == "for 41", "a channel saved by the old version opens with its messages and draft")

        let file = folder.appendingPathComponent("channel.txt")
        try Data("note".utf8).write(to: file)
        f.model.pendingAttachments = [try BridgeAttachmentPayload(filename: "channel.txt", mimeType: "text/plain", fileURL: file, thumbnailData: nil)]
        await f.model.switchConversation(toAgentID: "alpha", channelID: "42")
        try expect(f.model.messages.map(\.text) == ["from 42"] && f.model.draft == "for 42" && f.model.pendingAttachments.isEmpty,
                   "another channel of the same agent has its own messages, draft and files")
        f.model.draft = "changed in 42"
        await f.model.switchConversation(toAgentID: "alpha", channelID: "41")
        try expect(f.model.draft == "for 41" && f.model.pendingAttachments.map(\.filename) == ["channel.txt"], "going back restores the draft and files")
        let drafts = await f.model.client.cachedSnapshot().draftsByConversation
        try expect(drafts == ["41": "for 41", "42": "changed in 42"], "each channel keeps its draft under its own ID")
    }

    private static func sending(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        try await f.open()
        await f.server.resetCounts()
        f.model.draft = "  question "
        await f.server.hold("alpha")
        f.model.sendDraft()
        try expect(f.model.isSendingCurrentConversation, "a second send is blocked while the first runs")
        try await eventually("the message is delivered") { f.model.waitingForReply }
        try expect(f.model.draft.isEmpty && f.model.messages.last?.text == "question" && f.count("sent") == 1, "the sent message shows at once and the draft clears")
        try expect(f.model.isSelectedAgentWorking && f.model.activeTurnAgentID == "alpha", "the agent shows as working")
        try await eventually("waiting subscribes to shared events stream without reading messages") {
            let counts = await f.server.requests
            return counts["GET events", default: 0] == 1 && counts["GET messages", default: 0] == 0
        }
        await f.server.setMessages([message("turn-new", "user", "question", minute: 3), message("turn-new", "assistant", "answer", minute: 4)], for: "alpha")
        await f.server.release("alpha")
        try await eventually("the reply arrives") { !f.model.waitingForReply }
        try expect(f.model.messages.map(\.text) == ["question", "answer"] && f.model.cachedSnapshot.pendingTurns.isEmpty, "the reply replaces the waiting state without a duplicate question")
        try expect(f.events.contains("reply:answer"), "the reply is announced once")
        let requests = await f.server.requests
        try expect(requests == ["POST messages": 1, "GET events": 1, "GET messages": 1], "waiting for a reply uses the shared signal and reads messages once when finished")

        await f.server.resetCounts()
        await f.server.setNextTurnID("turn-long")
        await f.server.hold("alpha")
        f.model.draft = "long job"
        f.model.sendDraft()
        try await eventually("long job is waiting on shared signal") { f.model.waitingForReply }
        try await Task.sleep(for: .milliseconds(350))
        let midRequests = await f.server.requests
        try expect(midRequests == ["POST messages": 1, "GET events": 1], "long-running task keeps waiting on open stream without polling messages")
        await f.server.setMessages([
            message("turn-new", "user", "question", minute: 3),
            message("turn-new", "assistant", "answer", minute: 4),
            message("turn-long", "user", "long job", minute: 5),
            message("turn-long", "assistant", "long answer", minute: 8)
        ], for: "alpha")
        await f.server.release("alpha")
        try await eventually("long job reply arrives") { !f.model.waitingForReply }
        let longRequests = await f.server.requests
        try expect(longRequests == ["POST messages": 1, "GET events": 1, "GET messages": 1], "long task reads messages once when finished")

        await f.server.resetCounts()
        await f.server.setNextTurnID("turn-late")
        await f.server.setDelayedReply([
            message("turn-new", "user", "question", minute: 3),
            message("turn-new", "assistant", "answer", minute: 4),
            message("turn-long", "user", "long job", minute: 5),
            message("turn-long", "assistant", "long answer", minute: 8),
            message("turn-late", "user", "false signal", minute: 9),
            message("turn-late", "assistant", "late answer", minute: 10)
        ], afterEmptyPolls: 3, for: "alpha")
        f.model.draft = "false signal"
        f.model.sendDraft()
        try await eventually("reply arrives even after early false signal") {
            !f.model.waitingForReply && f.model.messages.last?.text == "late answer"
        }
        try expect(f.events.contains("reply:late answer"), "late reply after false signal is still announced")
        let falseSignalRequests = await f.server.requests
        try expect(falseSignalRequests["GET events"] == 1 && falseSignalRequests["GET messages"] == 4,
                   "early false signal continues polling past 2 reads until the reply appears")
        await f.server.setNextTurnID("turn-new")
    }

    private static let question = message("turn-new", "user", "question", minute: 3)
    private static let answer = message("turn-new", "assistant", "answer", minute: 4)

    private static func sendAndWait(_ f: Fixture) async throws {
        try await f.open()
        await f.server.hold("alpha")
        f.model.draft = "question"
        f.model.sendDraft()
        try await eventually("the message is delivered") { f.model.waitingForReply && !f.model.isSendingCurrentConversation }
    }

    private static func leavingWhileWaiting(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        try await sendAndWait(f)
        f.model.stop()
        await f.server.setDelayedReply([question, answer], afterEmptyPolls: 3, for: "alpha")
        await f.model.load()
        try expect(f.model.waitingForReply && f.model.messages.map(\.text) == ["question"], "coming back shows the sent message and keeps waiting")
        await f.server.release("alpha")
        try await eventually("the reply arrives after coming back") { !f.model.waitingForReply }
        try expect(f.model.messages.map(\.text) == ["question", "answer"] && f.count("reply:answer") == 1, "the reply ends the wait and is announced once")

        let refreshed = try await Fixture(folder)
        try await sendAndWait(refreshed)
        await refreshed.server.setMessages([question, answer], for: "alpha")
        for _ in 0..<5 { refreshed.model.refreshAll() }
        await refreshed.server.release("alpha")
        for _ in 0..<5 {
            refreshed.model.refreshAll()
            try await Task.sleep(for: .milliseconds(3))
        }
        try await eventually("the wait ends while refreshing") { !refreshed.model.waitingForReply && !refreshed.model.busy }
        try expect(refreshed.model.messages.map(\.text) == ["question", "answer"] && refreshed.count("reply:answer") <= 1, "refreshing while waiting never announces a reply twice")

        let away = try await Fixture(folder)
        try await sendAndWait(away)
        away.model.stop()
        await away.server.setMessages([question, answer], for: "alpha")
        await away.server.release("alpha")
        try await away.open()
        try await eventually("the wait ends for a reply that came while away") { !away.model.waitingForReply }
        try expect(away.model.messages.map(\.text) == ["question", "answer"], "a reply that came while away shows once")

        let background = try await Fixture(folder)
        try await sendAndWait(background)
        await background.server.setOffline(true)
        await background.server.release("alpha")
        try await eventually("losing the network ends the wait") { !background.model.waitingForReply }
        await background.server.setOffline(false)
        await background.server.setDelayedReply([question, answer], afterEmptyPolls: 3, for: "alpha")
        background.model.refreshAll(force: false)
        try await eventually("the reply arrives after the network returns") { background.model.messages.map(\.text) == ["question", "answer"] }
        try await eventually("the wait ends after the network returns") { !background.model.waitingForReply }
    }

    private static func restartingWhileWaiting(_ folder: URL) async throws {
        let first = try await Fixture(folder)
        try await sendAndWait(first)
        let second = first.restarted()
        await second.model.load()
        try expect(second.model.messages.map(\.text) == ["question"] && second.model.waitingForReply, "a restart shows the sent message and waits before the server answers")
        await second.server.setDelayedReply([question, answer], afterEmptyPolls: 3, for: "alpha")
        await second.server.release("alpha")
        try await eventually("a page without the sent message arrives") { !second.model.busy }
        try expect(second.model.messages.map(\.text) == ["question"] && second.model.waitingForReply, "a page without the sent message keeps it and the wait")
        try await eventually("the reply arrives after a restart") { !second.model.waitingForReply }
        try expect(second.model.messages.map(\.text) == ["question", "answer"] && second.count("reply:answer") == 1, "the reply after a restart shows once")

        let third = second.restarted()
        try await third.open()
        try expect(!third.model.waitingForReply && third.model.messages.map(\.text) == ["question", "answer"], "an answered message is not waited for again")
    }

    private static func waitsThatCannotEnd(_ folder: URL) async throws {
        func pending(_ id: String, minute: Int) -> BridgePendingTurn {
            BridgePendingTurn(
                agentID: "alpha", channelID: nil, originID: "origin-\(id)", turnID: id,
                userMessage: message(id, "user", id, minute: minute), priorAssistantIDs: []
            )
        }
        let lost = pending("lost", minute: 1), next = pending("next", minute: 2)
        let passed = try await Fixture(folder) { $0.pendingTurns = [lost, next] }
        await passed.server.setMessages([next.userMessage, message("next", "assistant", "answer", minute: 3)], for: "alpha")
        try await passed.open()
        try expect(!passed.model.waitingForReply && passed.model.messages.map(\.text) == ["lost", "next", "answer"], "an answer to a later message ends the wait for earlier ones and keeps them in order")

        let busy = try await Fixture(folder) { $0.pendingTurns = [lost] }
        await busy.server.setMessages([message("t9", "assistant", "much later", minute: 9)], for: "alpha")
        await busy.server.setOlder([lost.userMessage, message("lost", "assistant", "answer", minute: 1)], for: "alpha")
        try await busy.open()
        try expect(!busy.model.waitingForReply, "a message older than the newest page is not waited for")
        busy.model.loadOlderMessages()
        try await eventually("older messages load") { !busy.model.loadingOlder }
        try expect(busy.model.messages.map(\.text) == ["lost", "answer", "much later"], "a message and its reply on an older page show once")

        let other = try await Fixture(folder) { $0.pendingTurns = [lost] }
        await other.server.hold("alpha")
        await other.model.load()
        await other.model.client.clearLocalSession()
        try expect(other.model.cachedSnapshot.pendingTurns.isEmpty, "disconnecting forgets what was waited for")
    }

    private static func failedSends(_ folder: URL) async throws {
        let cases: [(Int, String, LocalizedStringKey)] = [
            (400, "invalid", "bridgeSendInvalid"), (409, "conflict", "bridgeSendConflict"), (413, "large", "chatAttachmentPayloadTooLarge"),
            (429, "limited", "bridgeRateLimited"), (502, "delivery_unknown", "bridgeSendUnconfirmed"), (502, "send_failed", "bridgeSendFailed")
        ]
        for (code, error, notice) in cases {
            let f = try await Fixture(folder)
            try await f.open()
            await f.server.setStatus(code, error: error, for: "POST messages")
            f.model.draft = "keep me"
            f.model.sendDraft()
            try await eventually("the send fails") { f.count("sendFailed") == 1 && !f.model.isSendingCurrentConversation }
            try expect(f.model.notice == notice && f.model.draft == "keep me", "a \(code) \(error) answer explains itself and keeps the draft")
            await f.server.setStatus(nil, for: "POST messages")
            f.model.sendDraft()
            try await eventually("the retry is delivered") { f.count("sent") == 1 }
            let origins = await f.server.origins
            try expect(origins.count == 2 && origins[0] == origins[1], "sending the same text again reuses its number, so it is not delivered twice")
            f.model.stop()
        }
    }

    private static func failures(_ folder: URL) async throws {
        let saved: @Sendable (inout BridgeCacheSnapshot) -> Void = {
            $0.messagesByAgent["alpha"] = [message("t1", "assistant", "saved", minute: 1)]
            $0.draftsByConversation["alpha"] = "draft"
        }
        let offline = try await Fixture(folder, prepare: saved)
        await offline.server.setOffline(true)
        try await offline.open()
        try expect(offline.model.offlineCache && offline.model.messages.map(\.text) == ["saved"], "saved messages stay visible offline")

        let denied = try await Fixture(folder, prepare: saved)
        await denied.server.setStatus(401, for: "GET agents")
        try await denied.open()
        try expect(!denied.model.connected && denied.model.messages.isEmpty && denied.model.draft.isEmpty, "a refused device clears the chat")
        try expect(denied.count("disconnected") == 1 && denied.model.notice == "deviceDenied", "a refused device is explained")
        let cleared = await denied.model.client.cachedSnapshot()
        try expect(cleared.grantVersion == nil && cleared.messagesByAgent.isEmpty, "a refused device clears saved messages")

        let lost = try await Fixture(folder, prepare: saved)
        await lost.server.setStatus(403, for: "GET messages alpha")
        try await lost.open()
        try expect(lost.model.connected && lost.model.messages.isEmpty && lost.model.draft.isEmpty, "losing one agent clears only its conversation")
        try expect(lost.model.notice == "bridgeSelectedAgentUnavailable", "losing one agent is explained")
        await lost.server.setMessages([message("b1", "assistant", "from beta", minute: 1)], for: "beta")
        await lost.model.switchConversation(toAgentID: "beta", channelID: nil)
        try expect(lost.model.messages.map(\.text) == ["from beta"], "the other agent still works")
    }

    private static func readingPosition(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        await f.server.setMessages([message("t1", "assistant", "one", minute: 1)], for: "alpha")
        try await f.open()
        f.model.scroll.isNearBottom = false
        let token = f.model.scroll.requestToken
        await f.server.setMessages([message("t1", "assistant", "one", minute: 1), message("t2", "assistant", "two", minute: 2)], for: "alpha")
        f.model.refreshAll()
        try await eventually("the new reply loads") { f.model.messages.count == 2 }
        try expect(f.model.scroll.hasUnreadBelow && f.model.scroll.requestToken == token, "a new reply does not move someone who is reading above")

        f.model.scroll.viewportHeight = 100
        f.model.scroll.setVisible("t1:assistant", midY: 48)
        f.model.scroll.setVisible("t2:assistant", midY: 90)
        try expect(f.model.scroll.visibleAnchorMessageID == "t1:assistant", "the message nearest the middle is the reading position")
        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        let saved = f.model.cachedSnapshot.scrollAnchorByConversation["alpha"]
        try expect(saved == "t1:assistant" && !f.model.scroll.hasUnreadBelow, "leaving a conversation saves the reading position")
        await f.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(f.model.scroll.takePendingTarget() == "t1:assistant" && !f.model.scroll.isNearBottom, "returning goes back to the reading position")
    }

    private static func scrollKeepsBottomWhenViewportShrinks() throws {
        let scroll = ChatScroll()
        _ = scroll.updateViewportHeight(650, keepsBottom: true)
        _ = scroll.updateContentMaxY(645)
        try expect(scroll.isNearBottom && scroll.takePendingTarget() == nil, "starting at the bottom needs no extra scroll")

        _ = scroll.updateViewportHeight(646, keepsBottom: true)
        try expect(!scroll.pinningToBottom && scroll.takePendingTarget() == nil, "small bar jitter does not trigger a bottom scroll")
        _ = scroll.updateViewportHeight(650, keepsBottom: true)

        scroll.keepBottomOnFocus(canScroll: true)
        try expect(scroll.pinningToBottom && scroll.takePendingTarget() == ChatScroll.bottomID, "focusing the composer while near bottom pins to bottom")

        _ = scroll.updateViewportHeight(500, keepsBottom: true)
        try expect(scroll.isNearBottom && scroll.pinningToBottom && scroll.takePendingTarget() == ChatScroll.bottomID, "shrinking viewport mid-animation stays near bottom and re-requests bottom")

        _ = scroll.updateViewportHeight(350, keepsBottom: true)
        try expect(scroll.isNearBottom && scroll.pinningToBottom && scroll.takePendingTarget() == ChatScroll.bottomID, "final keyboard height keeps bottom pinned without flashing scroll button")

        _ = scroll.updateContentMaxY(350)
        try expect(scroll.isNearBottom && !scroll.pinningToBottom, "reaching the new bottom clears pinning")

        _ = scroll.updateContentMaxY(560)
        try expect(!scroll.isNearBottom, "scrolling up while keyboard is open leaves bottom")

        scroll.keepBottomOnFocus(canScroll: true)
        try expect(!scroll.pinningToBottom && scroll.takePendingTarget() == nil, "focusing while scrolled up does not jump to bottom")

        _ = scroll.updateViewportHeight(300, keepsBottom: true)
        try expect(!scroll.isNearBottom && !scroll.pinningToBottom && scroll.takePendingTarget() == nil, "shrinking viewport while scrolled up preserves reading position")

        _ = scroll.updateViewportHeight(650, keepsBottom: true)
        _ = scroll.updateContentMaxY(645)
        try expect(scroll.isNearBottom, "returning to bottom restores near-bottom state")
        _ = scroll.updateViewportHeight(350, keepsBottom: true)
        _ = scroll.updateContentMaxY(700)
        try expect(!scroll.pinningToBottom && !scroll.isNearBottom, "manually dragging up during settle cancels pinning")
    }

    private static func olderMessages(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        await f.server.setMessages([message("t2", "assistant", "two", minute: 2)], for: "alpha")
        await f.server.setOlder([message("t1", "assistant", "one", minute: 1), message("t2", "assistant", "two", minute: 2)], for: "alpha")
        try await f.open()
        _ = f.model.scroll.takePendingTarget()
        f.model.loadOlderMessages()
        try await eventually("older messages load") { !f.model.loadingOlder }
        try expect(f.model.messages.map(\.text) == ["one", "two"] && f.model.nextBefore == nil, "older messages go on top without duplicates")
        try expect(f.model.scroll.takePendingTarget() == "t2:assistant" && f.model.scroll.pendingAnchor == .top, "loading older messages keeps the reading position")
    }

    private static func longAbsence(_ folder: URL) async throws {
        let f = try await Fixture(folder) {
            $0.messagesByAgent["alpha"] = talk(1...20)
            $0.scrollAnchorByConversation["alpha"] = "turn-5:assistant"
        }
        await f.server.setHistory(talk(1...60), for: "alpha")
        try await f.open()
        try expect(f.model.messages == talk(41...60) && f.model.nextBefore != nil, "a page that does not reach the saved messages is not joined to them")
        try expect(f.model.scroll.takePendingTarget() == ChatScroll.bottomID, "someone who was reading messages that are no longer shown goes to the newest one")
        func loadOlder() async throws {
            f.model.loadOlderMessages()
            try await eventually("older messages load") { !f.model.loadingOlder }
        }
        try await loadOlder()
        try expect(f.model.messages == talk(21...60), "the missing messages fill in before the newest ones")
        try expect(f.model.scroll.takePendingTarget() == "turn-41:user", "filling in the missing messages keeps the reading position")

        await f.server.setHistory(talk(1...63), for: "alpha")
        f.model.refreshAll()
        try await eventually("new messages load") { !f.model.busy }
        _ = f.model.scroll.takePendingTarget()
        try expect(f.model.messages == talk(21...63), "new messages that reach the loaded ones keep them")
        try await loadOlder()
        try expect(f.model.messages == talk(1...63) && f.model.nextBefore == nil, "loading older messages continues from the oldest loaded one")
        try expect(f.model.scroll.takePendingTarget() == "turn-21:user", "each older page keeps the reading position")

        f.model.refreshAll()
        try await eventually("the chat refreshes") { !f.model.busy }
        try await loadOlder()
        try expect(f.model.messages == talk(1...63) && f.model.scroll.takePendingTarget() == nil, "a page that is already loaded changes nothing")
    }

    private static func longAbsenceAfterSending(_ folder: URL) async throws {
        let sent = BridgeMessage(
            id: "turn-41:user", turnID: "turn-41", role: "user", text: "user 41",
            createdAt: "2027-01-01T00:40:30Z", channelID: nil, model: nil
        )
        let f = try await Fixture(folder) { $0.messagesByAgent["alpha"] = talk(1...20) + [sent] }
        await f.server.setHistory(talk(1...60), for: "alpha")
        try await f.open()
        try expect(f.model.messages == talk(41...60), "a message sent from here does not hide the missing ones before it")
    }

    private static func longAbsenceWhileLoadingOlder(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        await f.server.setHistory(talk(1...60), for: "alpha")
        try await f.open()
        for (newest, expected) in [(62, talk(21...62)), (120, talk(101...120))] {
            await f.server.hold("older alpha")
            f.model.loadOlderMessages()
            await f.server.setHistory(talk(1...newest), for: "alpha")
            await f.model.switchConversation(toAgentID: "alpha", channelID: nil)
            await f.server.release("older alpha")
            try await eventually("the older page arrives") { !f.model.loadingOlder }
            try expect(f.model.messages == expected, "an older page joins only the messages it was asked for")
        }
    }

    private static func attachments(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        try await f.open()
        let file = folder.appendingPathComponent("note.txt")
        try Data("note".utf8).write(to: file)
        let payload = try BridgeAttachmentPayload(filename: "note.txt", mimeType: "text/plain", fileURL: file, thumbnailData: nil)
        f.model.attachmentTargetConversation = f.model.currentConversationTarget
        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        guard let target = f.model.takeAttachmentTarget() else { throw CheckFailure(message: "attachment target") }
        f.model.addAttachment(payload, to: target)
        await f.model.finishAttaching(to: target, added: true, failed: false)
        try expect(f.events.last == "sent", "an added file reports success")
        await f.model.finishAttaching(to: target, added: true, failed: true)
        await f.model.finishAttaching(to: target, added: false, failed: false)
        try expect(f.count("sent") == 1 && f.count("sendFailed") == 1, "files that cannot all be read report one failure")
        try expect(target.agentID == "alpha" && f.model.pendingAttachments.isEmpty, "a file chosen for one agent does not appear in another conversation")
        await f.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(f.model.pendingAttachments.map(\.filename) == ["note.txt"] && f.model.hasDraftOrAttachments, "the file waits in its own conversation")
        f.model.removePendingAttachment(id: payload.id)
        try expect(f.model.pendingAttachments.isEmpty, "a file can be removed before sending")
        try expect(FileManager.default.fileExists(atPath: file.path), "removing an attachment keeps the original file")
    }

    private static func connecting(_ folder: URL) async throws {
        let f = try await Fixture(folder, paired: false)
        await f.model.load()
        try expect(!f.model.connected && f.model.bridgeAddress == "https://bridge.example", "an unpaired app keeps the address")
        f.model.draft = "before pairing"
        f.model.stop()
        await f.model.load()
        try expect(f.model.draft == "before pairing", "coming back to the chat before pairing keeps the draft")
        f.model.draft = ""
        let revoked = try await Fixture(folder)
        try await revoked.open()
        revoked.model.draft = "for alpha"
        await revoked.model.client.clearLocalSession()
        await revoked.model.load()
        try expect(!revoked.model.connected && revoked.model.draft.isEmpty, "coming back after losing access clears that conversation's draft")
        await f.server.setMessages([message("t1", "assistant", "hello", minute: 1)], for: "alpha")
        func outcomes() -> [String] { f.events.filter { $0 == "sent" || $0 == "sendFailed" } }
        let pairing = BridgePairing(pairingID: "pairing", displayCode: "123456", expiresIn: 300, approved: true)
        await f.server.setStatus(500, for: "POST redeem")
        f.model.redeem(pairing)
        try await eventually("failed pairing ends") { !f.model.busy }
        try expect(!f.model.connected && outcomes() == ["sendFailed"], "a failed pairing reports one failure")
        await f.server.setStatus(nil, for: "POST redeem")
        f.model.redeem(pairing)
        try await eventually("pairing ends") { !f.model.busy }
        try expect(outcomes() == ["sendFailed", "sent"], "an accepted pairing reports success")
        try expect(f.model.connected && f.model.selectedAgentID == "alpha" && f.model.messages.map(\.text) == ["hello"], "pairing opens the first agent")
        f.model.disconnectBridge()
        try await eventually("disconnecting ends") { !f.model.busy }
        try expect(!f.model.connected && f.model.messages.isEmpty && f.model.notice == "deviceRevoked", "disconnecting clears the chat")
        try expect(outcomes() == ["sendFailed", "sent", "sent"], "disconnecting reports success once")
    }

    private static func pairingFailures(_ folder: URL) async throws {
        let f = try await Fixture(folder, paired: false)
        await f.model.load()

        f.model.bridgeAddress = "not-a-url"
        f.model.beginPairing()
        try await eventually("invalid url fails") { !f.model.busy }
        try expect(f.model.notice == "bridgeInvalidAddress" && f.count("sendFailed") == 1, "an invalid address explains itself")

        f.model.bridgeAddress = "https://nope.invalid:8446"
        await f.server.setOffline(true)
        f.model.beginPairing()
        try await eventually("unreachable bridge fails") { !f.model.busy }
        try expect(f.model.notice == "bridgeServerUnreachable" && f.count("sendFailed") == 2, "an unreachable bridge says the server could not be reached")

        await f.server.setOffline(false)
        await f.server.setStatus(404, for: "POST pairings")
        f.model.beginPairing()
        try await eventually("404 non-bridge fails") { !f.model.busy }
        try expect(f.model.notice == "bridgeServerUnreachable" && f.count("sendFailed") == 3, "a non-bridge 404 says the server could not be reached")

        await f.server.setStatus(nil, for: "POST pairings")
        await f.server.setRawResponse((200, "<html>hello</html>"), for: "POST pairings")
        f.model.beginPairing()
        try await eventually("html non-bridge fails") { !f.model.busy }
        try expect(f.model.notice == "bridgeServerUnreachable" && f.count("sendFailed") == 4, "a non-bridge HTML response says the server could not be reached")

        await f.server.setRawResponse(nil, for: "POST pairings")
        await f.server.setStatus(429, for: "POST pairings")
        f.model.beginPairing()
        try await eventually("rate limited pairing fails") { !f.model.busy }
        try expect(f.model.notice == "bridgeRateLimited" && f.count("sendFailed") == 5, "rate limiting keeps its specific notice")
    }

    private static func sharedAccess(_ folder: URL) async throws {
        let f = try await Fixture(folder) {
            $0.messagesByAgent["alpha"] = [message("t1", "assistant", "saved", minute: 1)]
            $0.draftsByConversation["alpha"] = "unsent"
        }
        await f.server.setMessages([message("t1", "assistant", "saved", minute: 1)], for: "alpha")
        try await f.open()
        let store = f.model.client.store

        let changes = Changes()
        withObservationTracking { _ = f.model.connected } onChange: { changes.add() }
        await f.model.client.setDraft("typing", agentID: "alpha", channelID: nil)
        try expect(changes.count == 0, "saving a draft does not redraw views that only need the connection")

        try await store.update { $0.agents.append(BridgeAgent(id: "gamma", name: "Gamma")) }
        try expect(changes.count == 1 && f.model.agents.map(\.id) == ["alpha", "beta", "gamma"], "an agent list loaded on another screen shows in the chat")

        try await store.update { $0.agents.removeAll { $0.id == "alpha" } }
        try expect(f.model.connected && f.model.hasMissingSelection, "losing the open agent on another screen is noticed")
        await f.model.closeIfAccessLost()
        try expect(f.model.messages.isEmpty && f.model.draft.isEmpty && f.count("disconnected") == 0, "only the lost conversation closes")

        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        f.model.draft = "for beta"
        await f.model.client.setDraft("for beta", agentID: "beta", channelID: nil)
        try await store.clearGrant()
        try expect(!f.model.connected && f.model.agents.isEmpty, "a connection that ended on another screen ends in the chat")
        await f.model.closeIfAccessLost()
        await f.model.closeIfAccessLost()
        try expect(f.model.selectedAgentID == nil && f.model.draft.isEmpty && f.count("disconnected") == 1, "the chat clears once")
        let kept = await f.model.client.cachedSnapshot().draftsByConversation["beta"]
        try expect(kept == "for beta", "clearing the screen keeps the saved draft")
    }

    private static func pressResults(_ folder: URL) async throws {
        let f = try await Fixture(folder) { $0.agents = [BridgeAgent(id: "alpha", name: "Alpha"), BridgeAgent(id: "beta", name: "Beta")] }
        await f.server.setMessages([message("t2", "assistant", "two", minute: 2)], for: "alpha")
        await f.server.setOlder([message("t1", "assistant", "one", minute: 1)], for: "alpha")
        try await f.open()
        try expect(f.count("sent") == 0 && f.count("sendFailed") == 0, "opening the chat reports nothing")

        let actions: [(String, String, () async -> Void)] = [
            ("refresh", "GET messages alpha", { f.model.refreshAll() }),
            ("stop reply", "POST stop", { await f.model.stopActiveReply() }),
            ("new conversation", "POST new-conversation", { await f.model.startNewConversation() }),
            ("model change", "POST model", { await f.model.changeConversationModel(to: "sonnet") })
        ]
        for (name, route, action) in actions {
            await f.server.setStatus(500, for: route)
            let failed = try await f.results(action)
            try expect(failed == ["sendFailed"], "a failed \(name) reports one failure, not \(failed)")
            await f.server.setStatus(nil, for: route)
            let accepted = try await f.results(action)
            try expect(accepted == ["sent"], "an accepted \(name) reports one success, not \(accepted)")
        }

        await f.server.setStatus(500, for: "GET messages alpha")
        let failedOlder = try await f.results { f.model.loadOlderMessages() }
        try expect(failedOlder == ["sendFailed"], "older messages that do not load report one failure")
        let automatic = try await f.results { f.model.refreshAll(force: false) }
        try expect(automatic.isEmpty, "an automatic refresh that fails reports nothing")
        await f.server.setStatus(nil, for: "GET messages alpha")
        let recovered = try await f.results { f.model.refreshAll(force: false) }
        try expect(recovered.isEmpty, "an automatic refresh that works reports nothing")
        let older = try await f.results { f.model.loadOlderMessages() }
        try expect(older == ["sent"], "older messages report one success")

        let denied = try await Fixture(folder)
        try await denied.open()
        await denied.server.setStatus(401, for: "POST stop")
        let stopped = await denied.model.stopActiveReply()
        try expect(!stopped && denied.count("sendFailed") == 1 && denied.model.notice == "deviceDenied", "stopping from a refused device reports one failure and says why")
    }

    private static func conversationControls(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        await f.server.setMessages([message("t1", "assistant", "earlier reply", minute: 1)], for: "alpha")
        await f.server.setModel("opus", for: "alpha")
        try await f.open()

        f.model.refreshConversationSettings(agentID: "alpha", channelID: nil)
        try await eventually("conversation settings load") { f.model.conversationSettings?.model == "opus" }
        try expect(f.model.currentConversationModel == "opus", "selected conversation reports current model")
        try expect(f.model.availableConversationModels.contains("sonnet"), "available models are exposed")

        await f.server.hold("alpha")
        f.model.draft = "long running question"
        f.model.sendDraft()
        try await eventually("waiting for reply starts") { f.model.waitingForReply && f.model.isSelectedAgentWorking }
        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        try expect(!f.model.waitingForReply && !f.model.isSelectedAgentWorking, "switching away hides alpha waiting state")
        await f.server.release("alpha")
        await f.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(f.model.waitingForReply && f.model.isSelectedAgentWorking, "switching back restores active turn waiting state and stop control")
        let stopped = await f.model.stopActiveReply()
        try expect(stopped && !f.model.waitingForReply && f.model.notice == "chatStopReplySucceeded", "stopActiveReply cancels waiting turn and notifies user")

        await f.server.setStopAlreadyIdle(true)
        let idleStop = await f.model.stopActiveReply()
        try expect(idleStop && f.model.notice == "chatStopReplyAlreadyIdle", "stopping an idle conversation reports already idle")
        await f.server.setStopAlreadyIdle(false)

        let cleared = await f.model.startNewConversation()
        try expect(cleared && f.model.notice == "chatNewConversationStarted", "startNewConversation resets context with clear notice")
        try expect(f.model.messages.map(\.text) == ["earlier reply"], "earlier messages remain available after starting a new conversation")

        f.model.conversationSettings = nil
        await f.server.setModelOutcome("deferred")
        let changedDeferred = await f.model.changeConversationModel(to: "sonnet")
        try expect(changedDeferred && f.model.currentConversationModel == "sonnet" && f.model.notice == "chatModelChangedDeferred", "deferred model change updates state and notice")

        func reload() async throws {
            f.model.conversationSettings = nil
            f.model.refreshConversationSettings(agentID: "alpha", channelID: nil)
            try await eventually("conversation settings reload") { f.model.conversationSettings != nil }
        }
        try await reload()
        try expect(f.model.currentConversationModel == "sonnet" && f.model.chosenConversationModel != nil, "a chosen model stays shown until a reply uses it")
        await f.server.setModel("sonnet", for: "alpha")
        try await reload()
        let usedThenReset = await f.model.changeConversationModel(to: "default")
        try await reload()
        try expect(usedThenReset && f.model.currentConversationModel == nil, "going back to the default holds after the chosen model was used")
        await f.server.setModel("haiku", for: "alpha")
        try await reload()
        try expect(f.model.currentConversationModel == "haiku" && f.model.chosenConversationModel == nil, "a model changed elsewhere replaces the earlier choice")

        await f.server.setModelOutcome("applied")
        let resetDefault = await f.model.changeConversationModel(to: "default")
        try expect(resetDefault && f.model.currentConversationModel == nil && f.model.notice == "chatModelChangedApplied", "resetting to default clears explicit model")

        try await reload()
        try expect(f.model.currentConversationModel == nil && f.model.chosenConversationModel != nil, "the default choice is not replaced by the last used model")

        await f.model.switchConversation(toAgentID: "beta", channelID: nil)
        try expect(f.model.chosenConversationModel == nil, "a choice belongs to one conversation")
        try expect(f.model.conversationSettings == nil, "switching agent clears prior conversation settings")
    }
    private static func reply(_ turn: String, _ text: String, minute: Int) -> [BridgeMessage] {
        [message(turn, "user", "to \(text)", minute: minute), message(turn, "assistant", text, minute: minute + 1)]
    }

    private static func sendFrom(_ screen: Screen, _ text: String, turn: String, on server: Server) async throws {
        await server.setNextTurnID(turn)
        screen.model.draft = text
        screen.model.sendDraft()
        try await eventually("\(text) is delivered") { screen.model.waitingForReply && !screen.model.isSendingCurrentConversation }
    }

    private static func twoConversations(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        try await f.open()
        let b = try await f.openScreen("beta")
        await f.server.hold("alpha")
        await f.server.hold("beta")
        try await sendFrom(a, "to one", turn: "turn-a", on: f.server)
        try await sendFrom(b, "to two", turn: "turn-b", on: f.server)
        try expect(a.model.messages.map(\.text) == ["to one"] && b.model.messages.map(\.text) == ["to two"], "each conversation shows what was sent to it")
        await f.server.setMessages(reply("turn-a", "one", minute: 1), for: "alpha")
        await f.server.setMessages(reply("turn-b", "two", minute: 1), for: "beta")
        await f.server.release("beta")
        try await eventually("the later question is answered first") { !b.model.waitingForReply }
        try expect(a.model.waitingForReply && a.model.messages.count == 1, "the other conversation keeps waiting")
        await f.server.release("alpha")
        try await eventually("the first question is answered") { !a.model.waitingForReply }
        try expect(a.model.messages.map(\.text) == ["to one", "one"] && b.model.messages.map(\.text) == ["to two", "two"], "each conversation receives its own reply")
        try expect(a.events.filter { $0.hasPrefix("reply:") } == ["reply:one"] && b.events.filter { $0.hasPrefix("reply:") } == ["reply:two"], "each reply is announced once on its own screen")
        try expect(a.count("sent") == 1 && b.count("sent") == 1, "each screen reports its own message once")

        a.model.stop()
        try await f.open()
        try expect(a.model.selectedAgentID == "alpha" && a.model.messages.last?.text == "one", "a screen that comes back shows its own conversation, not \(a.model.selectedAgentID ?? "none")")
        let saved = a.model.cachedSnapshot.selectedAgentID
        try expect(saved == "beta", "coming back does not replace the saved selection")
    }

    private static func oneConversationTwice(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        await f.server.setHistory(talk(1...30), for: "alpha")
        try await f.open()
        let b = try await f.openScreen("alpha")
        let file = folder.appendingPathComponent("shared.txt")
        try Data("note".utf8).write(to: file)
        a.model.draft = "question"
        a.model.pendingAttachments = [try BridgeAttachmentPayload(filename: "shared.txt", mimeType: "text/plain", fileURL: file, thumbnailData: nil)]
        try expect(b.model.draft == "question" && b.model.pendingAttachments.map(\.filename) == ["shared.txt"], "both screens show the same draft and files")
        a.model.pendingAttachments = []

        b.model.scroll.isNearBottom = false
        b.model.scroll.viewportHeight = 100
        b.model.scroll.setVisible("turn-15:user", midY: 50)
        _ = b.model.scroll.takePendingTarget()
        a.model.loadOlderMessages()
        try await eventually("older messages load") { !a.model.loadingOlder }
        try expect(b.model.messages == talk(1...30) && b.model.scroll.takePendingTarget() == "turn-15:user", "older messages show on both screens and the other one keeps its place")
        try expect(a.model.scroll.takePendingTarget() == "turn-11:user" && a.count("sent") == 1 && b.count("sent") == 0, "only the screen that asked moves and reports")

        await f.server.hold("alpha")
        await f.server.setNextTurnID("turn-31")
        let token = b.model.scroll.requestToken
        a.model.sendDraft()
        try expect(b.model.isSendingCurrentConversation, "the other screen cannot send at the same time")
        b.model.sendDraft()
        try await eventually("the message is delivered") { b.model.waitingForReply && !b.model.isSendingCurrentConversation }
        let origins = await f.server.origins
        try expect(origins.count == 1 && a.model.draft.isEmpty && b.model.draft.isEmpty && b.model.messages.last?.text == "question", "one message goes out and shows on both screens")
        try expect(a.model.scroll.isNearBottom && b.model.scroll.requestToken == token, "sending moves only the screen it was sent from")
        try expect(a.events.suffix(3) == ["endEditing", "stopVoice", "sent"] && b.count("sent") == 0, "only the screen that sent reports it")

        await f.server.setHistory(talk(1...31), for: "alpha")
        await f.server.release("alpha")
        try await eventually("the reply arrives") { !a.model.waitingForReply }
        try expect(a.model.messages.last?.id == "turn-31:assistant" && a.model.messages == b.model.messages, "both screens show the reply")
        try expect(a.count("reply:assistant 31") + b.count("reply:assistant 31") == 1, "the reply is announced once")
        try expect(!a.model.scroll.hasUnreadBelow && b.model.scroll.hasUnreadBelow && !b.model.scroll.isNearBottom, "each screen keeps its own place")

        await f.server.hold("alpha")
        try await sendFrom(a, "next", turn: "turn-32", on: f.server)
        let asked = await f.server.requests["GET messages", default: 0]
        b.model.refreshAll()
        try await eventually("the refresh asks for messages") { await f.server.requests["GET messages", default: 0] > asked }
        let heard = a.count("reply:assistant 32")
        await f.server.setHistory(talk(1...32), for: "alpha")
        await f.server.release("alpha")
        try await eventually("the refresh ends the wait") { !b.model.busy && !a.model.waitingForReply }
        try expect(heard == 0 && a.count("reply:assistant 32") + b.count("reply:assistant 32") == 1, "a refresh on one screen does not hide the reply from the other")
    }

    private static func closingWhileWaiting(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        try await f.open()
        let b = try await f.openScreen("alpha"), other = try await f.openScreen("beta")
        await f.server.hold("alpha")
        await f.server.hold("beta")
        try await sendFrom(a, "to one", turn: "turn-a", on: f.server)
        try await sendFrom(other, "to two", turn: "turn-b", on: f.server)
        a.model.stop()
        await f.server.setMessages(reply("turn-a", "one", minute: 1), for: "alpha")
        await f.server.release("alpha")
        try await eventually("the remaining screen receives the reply") { !b.model.waitingForReply }
        try expect(b.model.messages.map(\.text) == ["to one", "one"] && b.count("reply:one") == 1 && a.count("reply:one") == 0, "closing one of two screens keeps the wait and announces on the one left")
        try expect(other.model.waitingForReply, "closing a screen leaves other conversations waiting")

        try await eventually("both waits subscribe") { await f.server.requests["GET events"] == 2 }
        await f.server.resetCounts()
        other.model.stop()
        await f.server.setDelayedReply(reply("turn-b", "two", minute: 1), afterEmptyPolls: 2, for: "beta")
        await f.server.release("beta")
        try await Task.sleep(for: .milliseconds(60))
        let closed = await f.server.requests
        try expect(closed.isEmpty, "closing the last screen stops asking, not \(closed)")
        await other.model.load()
        try expect(other.model.selectedAgentID == "beta" && other.model.waitingForReply, "opening it again keeps waiting")
        try await eventually("the reply arrives after opening again") { !other.model.waitingForReply }
        try expect(other.model.messages.map(\.text) == ["to two", "two"] && other.count("reply:two") == 1, "the reply shows and is announced once")

        var gone: Screen? = try await f.openScreen("alpha")
        b.model.stop()
        await f.server.hold("alpha")
        await f.server.resetCounts()
        try await sendFrom(gone!, "again", turn: "turn-c", on: f.server)
        try await eventually("the wait subscribes") { await f.server.requests["GET events"] == 1 }
        await f.server.resetCounts()
        gone = nil
        await f.server.release("alpha")
        try await Task.sleep(for: .milliseconds(60))
        let dropped = await f.server.requests
        try expect(gone == nil && dropped.isEmpty, "a screen that disappears without closing does not leave a wait behind, not \(dropped)")
    }

    private static func closingWhileSending(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        try await f.open()
        a.model.draft = "question"
        await f.server.hold("send alpha")
        a.model.sendDraft()
        try await eventually("the message is on its way") { await f.server.requests["POST messages"] == 1 }
        a.model.stop()
        await f.server.resetCounts()
        await f.server.release("send alpha")
        try await eventually("the message is delivered after closing") { a.count("sent") == 1 && !a.model.isSendingCurrentConversation }
        try await Task.sleep(for: .milliseconds(40))
        let requests = await f.server.requests
        try expect(requests.isEmpty, "a message delivered after closing does not start a wait, not \(requests)")
        try await eventually("the saved draft clears") { a.model.cachedSnapshot.draftsByConversation["alpha"] == nil }
        await f.server.hold("alpha")
        await a.model.load()
        try expect(a.model.draft.isEmpty && a.model.messages.map(\.text) == ["question"] && a.model.waitingForReply, "opening again shows the sent message and waits")
        await f.server.release("alpha")

        let failing = try await Fixture(folder), moved = failing.screen
        try await failing.open()
        moved.model.draft = "keep me"
        await failing.server.hold("send alpha")
        await failing.server.setStatus(409, error: "conflict", for: "POST messages")
        moved.model.sendDraft()
        try await eventually("the message is on its way") { await failing.server.requests["POST messages"] == 1 }
        await moved.model.switchConversation(toAgentID: "beta", channelID: nil)
        await failing.server.release("send alpha")
        try await eventually("the failure is reported") { moved.count("sendFailed") == 1 }
        try expect(moved.model.notice == nil && moved.model.draft.isEmpty, "a failure in another conversation does not explain itself here")
        await moved.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(moved.model.draft == "keep me" && !moved.model.isSendingCurrentConversation, "the message that failed waits in its conversation")
    }

    private static func requestCounts(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        try await f.open()
        let b = try await f.openScreen("beta")
        await f.server.resetCounts()
        try await Task.sleep(for: .milliseconds(100))
        let idle = await f.server.requests
        try expect(idle.isEmpty, "two open conversations at rest ask for nothing, not \(idle)")

        await f.server.hold("alpha")
        await f.server.hold("beta")
        try await sendFrom(a, "to one", turn: "turn-a", on: f.server)
        try await sendFrom(b, "to two", turn: "turn-b", on: f.server)
        await f.server.setMessages(reply("turn-a", "one", minute: 1), for: "alpha")
        await f.server.setMessages(reply("turn-b", "two", minute: 1), for: "beta")
        await f.server.release("alpha")
        await f.server.release("beta")
        try await eventually("both replies arrive") { !a.model.waitingForReply && !b.model.waitingForReply }
        let both = await f.server.requests
        try expect(both == ["POST messages": 2, "GET events": 2, "GET messages": 2], "two conversations make one request of each kind, not \(both)")

        await b.model.switchConversation(toAgentID: "alpha", channelID: nil)
        await f.server.resetCounts()
        await f.server.hold("alpha")
        try await sendFrom(a, "once more", turn: "turn-c", on: f.server)
        await f.server.setMessages(reply("turn-a", "one", minute: 1) + reply("turn-c", "three", minute: 3), for: "alpha")
        await f.server.release("alpha")
        try await eventually("the reply arrives on both screens") { !a.model.waitingForReply && !b.model.waitingForReply }
        let shared = await f.server.requests
        try expect(shared == ["POST messages": 1, "GET events": 1, "GET messages": 1], "one conversation on two screens makes the requests of one, not \(shared)")
        try expect(a.model.messages.last?.text == "three" && a.model.messages == b.model.messages, "those requests serve both screens")
    }

    private static func cardsOnTwoScreens(_ folder: URL) async throws {
        let counted = CardServer(), pair = try await Fixture(folder, inbox: CardInbox(post: counted.post))
        try await pair.open()
        let started = ContinuousClock.now
        let follows = [pair.screen, try await pair.openScreen("beta")].map { screen in
            Task { await screen.model.followCards(settle: .zero, busy: .milliseconds(100), idle: .milliseconds(100)) }
        }
        try await eventually("two screens check cards nine times") { counted.queries.count >= 9 }
        let spent = ContinuousClock.now - started
        follows.forEach { $0.cancel() }
        for follow in follows { await follow.value }
        try expect(spent >= .milliseconds(700), "two screens check cards as often as one, not nine times in \(spent)")

        let server = CardServer(), inbox = CardInbox(post: server.post), f = try await Fixture(folder, inbox: inbox), a = f.screen
        try await f.open()
        let b = try await f.openScreen("beta")
        a.model.scroll.isNearBottom = false
        b.model.scroll.isNearBottom = false
        let first = Task { await a.model.followCards(settle: .zero, busy: .milliseconds(5), idle: .milliseconds(5)) }
        let second = Task { await b.model.followCards(settle: .zero, busy: .milliseconds(5), idle: .milliseconds(5)) }
        try await eventually("both screens follow cards") { a.model.cardsFollowed == "alpha" && b.model.cardsFollowed == "beta" }
        server.cards = [("new", cardJSON("new", at: "2027-01-01T00:06:00Z", agent: "beta"))]
        try await eventually("a new card is announced on its screen") { b.model.scroll.hasUnreadBelow }
        try expect(!a.model.scroll.hasUnreadBelow, "a card of another conversation is not announced")
        second.cancel()
        await second.value
        let asked = server.queries.count
        try await eventually("the other screen keeps checking") { server.queries.count > asked + 1 }
        first.cancel()
        await first.value
        let ended = server.queries.count
        try await Task.sleep(for: .milliseconds(30))
        try expect(server.queries.count == ended, "closing both screens stops the checks")
    }

    private static func hiddenConversations(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        await f.server.setHistory(talk(1...30), for: "alpha")
        try await f.open()
        a.model.loadOlderMessages()
        try await eventually("older messages load") { !a.model.loadingOlder }
        a.model.draft = "typed"
        await a.model.switchConversation(toAgentID: "beta", channelID: nil)
        let saved = await f.share("shared", to: "alpha")
        try expect(saved && a.model.draft.isEmpty, "text shared to a hidden conversation does not appear in the open one")
        a.model.draft = "for beta"
        await a.model.switchConversation(toAgentID: "alpha", channelID: nil)
        try expect(a.model.draft.hasPrefix("typed") && a.model.draft.hasSuffix("shared"), "shared text waits in its own conversation, not \(a.model.draft)")
        a.model.stop()
        try await eventually("the draft is saved with the shared text") { a.model.cachedSnapshot.draftsByConversation["alpha"]?.hasSuffix("shared") == true }
        try await f.open()
        try expect(a.model.messages == talk(1...30), "older messages stay loaded after coming back")

        await f.server.setHistory(talk(1...80), for: "alpha")
        _ = try await a.model.client.fetchMessages(agentID: "alpha")
        await f.server.hold("alpha")
        a.model.stop()
        await a.model.load()
        try expect(a.model.messages == talk(61...80) && a.model.nextBefore == nil, "saved messages that do not reach the loaded ones replace them")
        await f.server.release("alpha")
        try await eventually("the chat refreshes") { !a.model.busy }
        try expect(a.model.messages == talk(61...80) && a.model.nextBefore != nil, "older messages can be loaded again after a gap")

        let store = a.model.client.store
        try await store.update { $0.agents.removeAll { $0.id == "alpha" } }
        await a.model.closeIfAccessLost()
        try expect(a.model.messages.isEmpty && a.model.hasMissingSelection, "a lost agent closes its conversation")
        try await store.update { $0.agents.insert(BridgeAgent(id: "alpha", name: "Alpha"), at: 0) }
        await a.model.closeIfAccessLost()
        try await eventually("the conversation opens again") { !a.model.busy }
        try expect(a.model.messages == talk(61...80) && a.model.currentConversationKey == "alpha", "an agent that returns can be used at once")
    }

    private static func endingOnEveryScreen(_ folder: URL) async throws {
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("MobileDeskAttachments", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        for revoked in [false, true] {
            let f = try await Fixture(folder), a = f.screen
            try await f.open()
            let file = staged.appendingPathComponent(UUID().uuidString)
            try Data("note".utf8).write(to: file)
            a.model.pendingAttachments = [try BridgeAttachmentPayload(filename: "note.txt", mimeType: "text/plain", fileURL: file, thumbnailData: nil)]
            a.model.draft = "hidden"
            await a.model.switchConversation(toAgentID: "beta", channelID: nil)
            let b = try await f.openScreen("beta")
            if revoked {
                a.model.disconnectBridge()
            } else {
                await f.server.setStatus(401, for: "GET agents")
                a.model.refreshAll()
                b.model.refreshAll()
            }
            try await eventually("the connection ends") { !a.model.busy && !b.model.busy && !a.model.connected }
            let notice: LocalizedStringKey = revoked ? "deviceRevoked" : "deviceDenied"
            for screen in [a, b] {
                await screen.model.closeIfAccessLost()
                try expect(screen.model.selectedAgentID == nil && screen.model.messages.isEmpty && screen.model.draft.isEmpty && screen.model.notice == notice, "every screen closes and says why")
                try expect(screen.count("disconnected") == 1, "every screen hears about it once, not \(screen.count("disconnected")) times")
            }
            try expect(!FileManager.default.fileExists(atPath: file.path), "files of a hidden conversation are deleted")
        }
    }

    private static func latePages(_ folder: URL) async throws {
        let f = try await Fixture(folder), a = f.screen
        try await f.open()
        await f.server.setMessages(talk(1...1), for: "alpha")
        await f.server.holdAnswer("alpha")
        a.model.refreshAll()
        try await eventually("an early page waits") { await f.server.heldAnswers == 1 }
        await f.server.setMessages(talk(1...2), for: "alpha")
        await f.server.setNextTurnID("turn-2")
        a.model.draft = "user 2"
        a.model.sendDraft()
        try await eventually("the reply arrives first") { a.count("reply:assistant 2") == 1 && !a.model.waitingForReply }
        await f.server.releaseAnswers()
        try await eventually("the early page arrives last") { !a.model.busy }
        try expect(a.model.messages == talk(1...2), "a page asked for before the reply does not hide it, not \(a.model.messages.map(\.text))")
    }
}

private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
