import AppIntents
import Foundation
import UserNotifications

private struct CheckFailure: Error { let message: String }

@MainActor private var checks = 0

@MainActor
private func expect(_ condition: Bool, _ message: String, line: Int = #line) throws {
    checks += 1
    guard condition else { throw CheckFailure(message: "line \(line): \(message)") }
}

private actor Server {
    enum Trouble: CaseIterable { case offline, timeout, forbidden, closed }

    private(set) var posts: [String] = []
    private var answered: Set<String> = []
    private var trouble: Trouble?
    private var listFails = false
    private var pending: CheckedContinuation<Void, Never>?
    private var delayPost = false

    func holdPost() { delayPost = true }
    func releasePost() {
        pending?.resume()
        pending = nil
    }

    func set(_ value: Trouble?) { trouble = value }
    func failList() { listFails = true }

    func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let method = request.httpMethod else { throw URLError(.badURL) }
        let segments = url.path.split(separator: "/").map(String.init)
        let last = segments.last ?? "", owner = segments.dropLast().last ?? ""
        func reply(_ text: String, _ status: Int = 200) -> (Data, URLResponse) {
            (Data(text.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        var origin = ""
        if method == "POST" {
            var body = try request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            origin = body.removeValue(forKey: "origin_id") as? String ?? ""
            let fields = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
            posts.append("\(url.path) \(String(decoding: fields, as: UTF8.self))")
            if delayPost {
                await withCheckedContinuation { pending = $0 }
            }
            switch trouble {
            case .offline: throw URLError(.cannotConnectToHost)
            case .timeout: throw URLError(.timedOut)
            case .forbidden: return reply(#"{"error":"owner_session_required"}"#, 403)
            case .closed: return reply(#"{"error":"conflict"}"#, 409)
            case nil: break
            }
        }
        switch "\(method) \(last)" {
        case "GET agents":
            return reply(#"{"agents":["alpha","beta"],"agent_details":[{"id":"alpha","name":"Alpha","name_ko":"알파 비서","channels":[{"id":"41","name":"alpha-cc","provider":"claude"}]},{"id":"beta","name":"Beta","channels":[]}],"grant_version":"grant-1","expires_in":3600}"#)
        case "GET catchup":
            if listFails { throw URLError(.cannotConnectToHost) }
            return reply(#"{"owner_session_ready":true,"partial_errors":[],"items":[\#(decisions)]}"#)
        case "POST selection":
            answered.insert(owner)
            return reply(#"{"recorded":true}"#, 201)
        case "POST opinion":
            return reply(#"{"recorded":true}"#, 201)
        case "GET messages":
            return reply(#"{"agent_id":"alpha","messages":[{"id":"t1:assistant","turn_id":"t1","role":"assistant","text":"다 했습니다.","created_at":"2027-01-01T01:00:00Z"}],"next_before":null}"#)
        case "POST messages":
            return reply(#"{"ok":true,"agent_id":"alpha","origin_id":"\#(origin)","turn_id":"t2","delivery":"started","mirrored":false}"#, 202)
        case "POST stop":
            return reply(#"{"ok":true,"stopped":true,"already_idle":false}"#)
        default:
            return reply("{}", 404)
        }
    }

    private var decisions: String {
        func item(_ id: String, options count: Int, multiple: Bool = false, thread: String = #""9""#) -> String {
            let kind = answered.contains("decision:\(id)") ? "completed" : "needs_reply"
            let options = (0..<count).map { #"{"ordinal":\#($0 + 1),"label":"\#(id) \#($0 + 1)","detail":"설명","recommended":false}"# }
            return #"{"id":"decision:\#(id)","kind":"\#(kind)","agent_id":"alpha","title":"\#(id)","summary":"요약","created_at":"2027-01-01T00:00:00Z","evidence":[],"options":[\#(options.joined(separator: ","))],"multiple":\#(multiple),"decision_request_id":"\#(id)","latest_agent_reply":null,"thread_id":\#(thread)}"#
        }
        return [
            item("one", options: 2), item("five", options: 5), item("many", options: 3, multiple: true),
            item("private", options: 2, thread: "null"), item("open", options: 0)
        ].joined(separator: ",")
    }
}

@MainActor
private final class Host: CallActionHost {
    var agentActions: (any AgentActionHost)?
    func rememberMemory(topic: String, content: String, callID: Int?) async -> CallActionResult { .init(succeeded: false, lines: []) }
    func rememberMemoryAuto(topic: String, content: String, callID: Int?) -> CallActionResult { .init(succeeded: false, lines: []) }
    func lookUpMemory(query: String, callID: Int?) async -> CallActionResult { .init(succeeded: false, lines: []) }
}

@MainActor
private final class Fixture {
    let server = Server()
    let catchUp: CatchUpStore
    let client: BridgeClient
    private let host = Host()
    private(set) var shortcuts: AgentShortcuts!
    private(set) var widgets: [Int] = []
    private(set) var posted: [ProxyNotificationRequest] = []
    private(set) var opened: [String] = []

    init(_ folder: URL) async throws {
        let directory = folder.appendingPathComponent(UUID().uuidString)
        let store = BridgeLocalStore(directory: directory)
        try await store.update {
            $0.bridgeURL = "https://bridge.example"
            $0.grantVersion = "grant-1"
        }
        let server = server
        client = BridgeClient(
            store: store, keyStore: InMemoryBridgeKeyStore(), now: { 1_798_761_600 },
            retryDelay: .milliseconds(1), transport: { try await server.respond(to: $0) }
        )
        let catchUp = CatchUpStore(
            demoMode: nil, haptics: AppHaptics(), bridgeClient: client,
            triageStore: CatchUpTriageStore(directory: directory), locale: Locale(identifier: "ko_KR")
        )
        self.catchUp = catchUp
        let conversations = Conversations(client: client, replyPollInterval: .milliseconds(10))
        host.agentActions = AgentActions(conversations: conversations, catchUp: catchUp) { [unowned self] in
            _ = await client.cachedSnapshot()
            widgets.append(catchUp.engine.cards.filter(\.isUnansweredQuestion).count)
        }
        shortcuts = AgentShortcuts(
            host: host, catchUp: catchUp, client: client,
            post: { [unowned self] in posted.append($0) }, show: { [unowned self] in opened.append($0) }
        )
        _ = try await client.loadSharedAgents()
    }

    func decision(_ id: String) async throws -> DecisionEntity {
        guard let card = try await shortcuts.decisions(["decision:\(id)"]).first else { throw CheckFailure(message: "no \(id)") }
        return DecisionEntity(card)
    }

    func agent(_ id: String) async throws -> AgentEntity {
        let query = AgentEntityQuery()
        query.shortcuts = shortcuts
        guard let agent = try await query.entities(for: [id]).first else { throw CheckFailure(message: "no \(id)") }
        return agent
    }

    func answer(_ id: String, _ labels: [String]?) async throws {
        let intent = AnswerDecisionIntent()
        intent.shortcuts = shortcuts
        intent.decision = try await decision(id)
        intent.options = labels
        _ = try await intent.perform()
    }
}

private enum Entrance: CaseIterable {
    case notification, shortcut

    @MainActor
    func chooseSecond(_ f: Fixture) async throws {
        switch self {
        case .notification:
            let pushed = ProxyNotificationRequest(
                id: "decision:one", kind: "decision", agentID: "alpha", channelID: "9", title: "알파 비서: one", body: "one 1\none 2",
                options: [.init(ordinal: 1, label: "one 1"), .init(ordinal: 2, label: "one 2")]
            )
            guard let button = pushed.category?.actions.last, let decision = ProxyNotificationRequest(decision: pushed.content) else {
                throw CheckFailure(message: "the notification has no buttons")
            }
            guard await f.shortcuts.respond(toAction: button.identifier, on: decision) else {
                throw CheckFailure(message: "the button did nothing")
            }
        case .shortcut:
            try await f.answer("one", ["one 2"])
        }
    }
}

@main
@MainActor
private enum AgentIntentsCheck {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-intents-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try everyActionIsOffered()
        try fallbackNotifications()
        for entrance in Entrance.allCases {
            try await answers(folder, entrance)
            try await undelivered(folder, entrance)
            try await delayedFailure(folder, entrance)
        }
        try await unreachableFromTheStart(folder)
        try await decisionsInShortcuts(folder)
        try await agentsInShortcuts(folder)
        try await opinionsInShortcuts(folder)
        print("AgentIntents check passed (\(checks) checks)")
    }

    private static func fallbackNotifications() throws {
        func event(_ fields: String) throws -> BridgeTaskFinishedEvent {
            let json = #"{"event_id":"decision:one","source":"notifier","kind":"decision","agent_id":"alpha","agent_name":"Alpha","title":"One","summary":"Private description"\#(fields)}"#
            return try JSONDecoder().decode(BridgeTaskFinishedEvent.self, from: Data(json.utf8))
        }
        let many = try event(#","notification_body":"First\nSecond\nThird\nFourth\nFifth""#)
        try expect(many.options == nil && many.decisionNotificationBody == "First\nSecond\nThird\nFourth\nFifth", "show labels without buttons")
        let buttons = try event(#","options":[{"ordinal":1,"label":"First"},{"ordinal":2,"label":"Second"}]"#)
        try expect(buttons.decisionNotificationBody == "First\nSecond", "show the button labels")
        try expect(try event("").decisionNotificationBody.isEmpty, "never show the spoken summary in a notification")
    }

    private static func everyActionIsOffered() throws {
        let intents: [any AgentActionIntent.Type] = [
            WaitingDecisionsIntent.self, AnswerDecisionIntent.self, SendOpinionIntent.self,
            SendMessageIntent.self, LastAnswerIntent.self, StopAgentIntent.self
        ]
        let offered = Set(intents.map { $0.action } + [AgentEntityQuery.action])
        let listed = Set(CallAction.all.filter(\.needsMac).map(\.name))
        try expect(offered == listed, "agent actions missing in Shortcuts: \(listed.symmetricDifference(offered))")
    }

    private static func answers(_ folder: URL, _ entrance: Entrance) async throws {
        let f = try await Fixture(folder)
        try await entrance.chooseSecond(f)
        try expect(f.widgets.count == 1, "\(entrance) finishes after the widget snapshot is saved")
        try expect(
            await f.server.posts == [#"/api/mobile/v1/catchup/decision:one/selection {"option_ordinal":2}"#],
            "\(entrance) sends one answer"
        )
        try expect(f.catchUp.engine.card(for: "decision:one")?.triage == .answered, "\(entrance) changes the open card")
        try expect(f.widgets == [4], "\(entrance) updates the widgets: \(f.widgets)")
        try expect(f.posted.isEmpty && f.opened.isEmpty, "\(entrance) stays quiet when it worked")
    }

    private static func undelivered(_ folder: URL, _ entrance: Entrance) async throws {
        for trouble in Server.Trouble.allCases {
            let f = try await Fixture(folder)
            await f.server.set(trouble)
            do {
                try await entrance.chooseSecond(f)
                try expect(entrance == .notification, "a shortcut stops when its answer fails")
            } catch let error as AgentIntentError {
                try expect(entrance == .shortcut && !error.message.isEmpty, "a shortcut says why")
            }
            try expect(f.widgets.count == 1, "\(entrance) finishes after the widget snapshot is saved")
            try expect(f.posted.count == 1, "\(entrance) \(trouble): one notification says so")
            let reason = switch trouble {
            case .offline: CatchUpStore.confirmedSendFailureMessage
            case .timeout: CatchUpStore.uncertainDeliveryMessage
            case .forbidden: CatchUpStore.ownerSessionRequiredMessage
            case .closed: CatchUpStore.decisionClosedElsewhereMessage
            }
            try expect(
                f.posted[0].body == reason + "\n" + CatchUpStore.openDecisionHint,
                "\(entrance) \(trouble): \(f.posted[0].body)"
            )
            try expect(
                f.posted[0].id == "decision:one" && f.posted[0].title == "알파 비서: one" && f.posted[0].category?.actions.count == 2,
                "\(entrance) \(trouble): it replaces the decision and can be answered again"
            )
            try expect(f.catchUp.engine.card(for: "decision:one")?.isUnansweredQuestion == true, "\(entrance) \(trouble): the decision stays open")
            try expect(f.widgets == [5], "\(entrance) \(trouble): the widgets still count it")
            guard trouble == .timeout || trouble == .offline else { continue }
            await f.server.set(nil)
            try await entrance.chooseSecond(f)
            try expect(f.catchUp.engine.card(for: "decision:one")?.triage == .answered, "\(entrance) \(trouble): the second try works")
            try expect(await f.server.posts.count == 2, "\(entrance) \(trouble): the second try sends one more answer")
        }
    }

    private static func delayedFailure(_ folder: URL, _ entrance: Entrance) async throws {
        let f = try await Fixture(folder)
        await f.server.holdPost()
        let task = Task { try await entrance.chooseSecond(f) }
        let limit = ContinuousClock.now + .seconds(5)
        while await f.server.posts.isEmpty {
            guard ContinuousClock.now < limit else { throw CheckFailure(message: "no request") }
            await Task.yield()
        }
        try expect(f.widgets.isEmpty && f.posted.isEmpty, "nothing is announced while waiting")
        let window = CatchUpDeckEngine.initialWindow
        await f.catchUp.openDecision("decision:five", in: window)
        await f.server.set(.timeout)
        await f.server.releasePost()
        do {
            try await task.value
            try expect(entrance == .notification, "shortcut must stop on late failure")
        } catch is AgentIntentError {
            try expect(entrance == .shortcut, "only the shortcut throws")
        }
        try expect(f.widgets.count == 1, "\(entrance) finishes after the widget snapshot is saved")
        try expect(f.posted.map(\.id) == ["decision:one"], "a late failure still belongs to the original decision")
        try expect(f.catchUp.engine[window].activeOrder.first == "decision:five", "a late failure does not move the card being read")
        try expect(f.widgets == [5], "a late failure leaves the decision open")
    }

    private static func opinionsInShortcuts(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        let opinion = SendOpinionIntent()
        opinion.shortcuts = f.shortcuts
        opinion.decision = try await f.decision("private")
        opinion.text = "내일 해"
        _ = try await opinion.perform()
        try expect(f.opened == ["decision:private"], "a private opinion opens its card")
        try expect(await f.server.posts.isEmpty, "no private reply from Siri")
        opinion.decision = try await f.decision("one")
        await f.server.set(.offline)
        do {
            _ = try await opinion.perform()
            throw CheckFailure(message: "an undelivered opinion succeeded")
        } catch is AgentIntentError {}
        try expect(f.widgets.count == 1, "opinion waits for the widget snapshot")
        try expect(f.posted.map(\.id) == ["decision:one"], "an undelivered opinion gives one notification")
        try expect(f.catchUp.engine.card(for: "decision:one")?.isUnansweredQuestion == true, "an opinion failure keeps the card open")
    }

    private static func unreachableFromTheStart(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        await f.server.failList()
        try await Entrance.notification.chooseSecond(f)
        try expect(await f.server.posts.isEmpty && f.posted.count == 1, "an unreachable Mac fails once, before the answer is sent")
    }

    private static func decisionsInShortcuts(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        let query = DecisionEntityQuery()
        query.shortcuts = f.shortcuts
        try expect(
            try await query.allEntities().map(\.title) == ["one", "five", "many", "private", "open"], "every waiting decision is listed"
        )
        let provider = DecisionOptionsProvider()
        provider.shortcuts = f.shortcuts
        try expect(try await provider.labels(for: "decision:five").count == 5, "five options are offered")
        try expect(
            try await provider.labels(for: "decision:many") == ["many 1", "many 2", "many 3", CatchUpCard.selectNoneLabel],
            "a decision with several answers can also take none"
        )
        try expect(try await provider.labels(for: "decision:private").isEmpty, "options of a private decision are not shown")

        try await f.answer("private", nil)
        try await f.answer("open", nil)
        let details = WaitingDecisionsIntent()
        details.shortcuts = f.shortcuts
        details.decision = try await f.decision("private")
        _ = try await details.perform()
        try expect(
            f.opened == ["decision:private", "decision:open", "decision:private"], "what Siri must not show opens in the app: \(f.opened)"
        )
        try expect(f.catchUp.engine.card(for: "decision:private")?.notification.options == [], "its notification has no options")

        do {
            try await f.answer("one", ["three"])
            throw CheckFailure(message: "an unknown option was accepted")
        } catch is AppIntentError {}
        do {
            try await f.answer("one", ["one 1", "one 2"])
            throw CheckFailure(message: "two options were accepted for a single choice")
        } catch is AppIntentError {}
        try expect(f.posted.isEmpty, "invalid input is corrected before attempting delivery")
        try expect(await f.server.posts.isEmpty, "nothing was sent so far")

        try await f.answer("many", ["many 3", "many 1"])
        try await f.answer("five", ["five 5"])
        let opinion = SendOpinionIntent()
        opinion.shortcuts = f.shortcuts
        opinion.decision = try await f.decision("open")
        opinion.text = "내일 해"
        _ = try await opinion.perform()
        try expect(f.widgets.count == 3, "each answer and opinion waits for its widget snapshot")
        try expect(await f.server.posts == [
            #"/api/mobile/v1/catchup/decision:many/selection {"option_ordinals":[1,3]}"#,
            #"/api/mobile/v1/catchup/decision:five/selection {"option_ordinal":5}"#,
            #"/api/mobile/v1/catchup/decision:open/opinion {"text":"내일 해"}"#
        ], "answers and opinions reach their decisions: \(await f.server.posts)")
        do {
            try await f.answer("five", ["five 1"])
            throw CheckFailure(message: "an answered decision was answered again")
        } catch is AgentIntentError {}
    }

    private static func agentsInShortcuts(_ folder: URL) async throws {
        let f = try await Fixture(folder)
        let query = AgentEntityQuery()
        query.shortcuts = f.shortcuts
        let agents = try await query.allEntities()
        try expect(agents.map(\.name) == ["알파 비서", "Beta"] && agents[0].otherNames == ["Alpha"], "agents go by every name they have")

        let message = SendMessageIntent()
        message.shortcuts = f.shortcuts
        message.agent = try await f.agent("alpha")
        message.text = "일정 알려 줘"
        _ = try await message.perform()
        try expect(f.widgets.count == 1, "send waits for the widget snapshot")
        let stop = StopAgentIntent()
        stop.shortcuts = f.shortcuts
        stop.agent = try await f.agent("alpha")
        _ = try await stop.perform()
        try expect(f.widgets.count == 2, "stop waits for the widget snapshot")
        try expect(await f.server.posts == [
            #"/api/mobile/v1/agents/alpha/messages {"channel_id":"41","text":"일정 알려 줘"}"#,
            #"/api/mobile/v1/agents/alpha/stop {"channel_id":"41"}"#
        ], "a message and a stop reach the agent: \(await f.server.posts)")

        let last = LastAnswerIntent()
        last.shortcuts = f.shortcuts
        last.agent = try await f.agent("alpha")
        try expect(try await last.perform().value == "다 했습니다.", "the last answer is returned as text")
    }
}
