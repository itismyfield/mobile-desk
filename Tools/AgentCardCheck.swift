import Foundation

@MainActor private final class Server: AgentCardTransport {
    var card: AgentCard
    var replies = [AgentCardReply]()
    var readings = [AgentCardReading]()
    var sent = [Data]()
    var reads = 0
    var duringSend: (() async -> Void)?

    init(_ card: AgentCard) { self.card = card }

    func send(_ body: Data, to id: String) async -> AgentCardReply {
        precondition(id == card.id)
        sent.append(body)
        await duringSend?()
        return replies.removeFirst()
    }

    func read(_ id: String) async -> AgentCardReading {
        reads += 1
        return readings.removeFirst()
    }

    func session() throws -> AgentCardSession { try AgentCardSession(card, transport: self) }

    func next(_ state: AgentCard.State, by: String? = nil, answer: String? = nil, model: String? = nil) throws -> AgentCard {
        card.revision += 1
        card.state = state
        card.answeredBy = by
        card.answer = answer
        if let model {
            var source = card.surface["createSurface"].fields
            source["dataModel"] = try AgentCardCheck.json(model)
            card.surface = .object(["version": .string("1.0"), "createSurface": .object(source)])
        }
        return card
    }
}

@main struct AgentCardCheck {
    static func json(_ source: String) throws -> CardValue {
        try JSONDecoder().decode(CardValue.self, from: Data(source.utf8))
    }

    static func fixtures(_ file: String) throws {
        let cases = try JSONDecoder().decode([CardValue].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        precondition(cases.count == 6)
        for fixture in cases {
            var card = try AgentCardSurface(fixture["create"])
            for step in fixture["steps"].items.map(\.items) {
                switch step[0].text {
                case "apply": try card.apply(step[1])
                case "model": precondition(card.dataModel == step[1])
                case "click", "rejectClick":
                    let id = String(step[1]["custom_id"].text.dropFirst(5))
                    let old = card.dataModel
                    do {
                        let result = try card.activate(id, selection: step[1].fields["values"]?.items.map(\.text), publication: false)
                        precondition(step[0].text == "click" && result ?? .null == step[2])
                    } catch { precondition(step[0].text == "rejectClick" && old == card.dataModel) }
                default: break
                }
            }
        }
    }

    @MainActor static func main() async throws {
        try fixtures(CommandLine.arguments.dropFirst().first ?? "Tests/AgentCardFixtures/cases.json")
        func surface(_ nodes: String) throws -> AgentCardSurface {
            try AgentCardSurface(json(#"{"version":"1.0","createSurface":{"catalogId":"https://openui.com/catalogs/channels","surfaceId":"plan","dataModel":{"pick":[]},"components":[\#(nodes)]}}"#))
        }
        let empty = try surface("")
        precondition(empty.mounted.isEmpty)
        var card = try surface(#"""
        {"id":"root","component":"Card","children":["new","pick","send","form"]},
        {"id":"new","component":"Future"},
        {"id":"pick","component":"Select","value":{"@path":"/pick"},"options":[{"label":"Red","value":"r"}]},
        {"id":"send","component":"Button","child":"title","action":{"event":{"name":"save"}}},
        {"id":"title","component":"Text","text":"Save"},
        {"id":"form","component":"Modal","fields":[{"id":"size","type":"select","options":[{"label":"Small","value":"s"}]},{"id":"cost","type":"number"},{"id":"note"},{"id":"extra","type":"number","required":false}]}
        """#)
        precondition(card.mounted.count == 7)
        for path in ["bad", "/bad~2", "/missing/0", "/pick/01"] {
            precondition((try? card.updateDataModel(path: path, value: .bool(true))) == nil)
            precondition(card.resolve(.object(["@path": .string(path)])) == .null)
        }
        let select = try card.activate("pick", selection: ["r"])
        let expected = try json(#"{"version":"1.0","action":{"surfaceId":"plan","sourceComponentId":"pick","name":"select","context":{"path":"/pick","values":["r"]}}}"#)
        precondition(select == expected)
        let form = card.components["form"]!
        precondition(!card.ready(form))
        var sheet = card
        let fields = ["cost":" -1,200.25 ","note":"ok"]
        precondition((try? sheet.activate("form", inputs: fields, choices: ["size": []])) == nil)
        precondition((try? sheet.activate("form", inputs: [:], choices: ["size": ["s"]])) == nil)
        precondition(sheet.dataModel == card.dataModel)
        let submitted = try sheet.activate("form", inputs: fields, choices: ["size": ["s"]])
        let local = try card.activate("form.size", selection: ["s"])
        precondition(local == nil && card.ready(form))
        let result = try card.activate("form", inputs: ["cost":" -1,200.25 ","note":"ok"])
        let values = try json(#"{"cost":-1200.25,"note":"ok","extra":null,"size":"s"}"#)
        precondition(submitted == result && result == values && CardValue.decimal("1,2") == nil)
        let cleared = try card.activate("form.size", selection: [])
        precondition(cleared == nil && !card.ready(form))
        _ = try card.activate("form.size", selection: ["s"])
        var mixed = try surface(#"""
        {"id":"root","component":"Modal","fields":[
          {"type":"select","id":"tags","variant":"multipleSelection","options":[{"label":"A","value":"a"},{"label":"B","value":"b"}]},
          {"type":"select","id":"size","required":false,"options":[{"label":"Small","value":"s"}]},
          {"id":"note"}]}
        """#)
        let multi = try mixed.activate("root", inputs: ["note":"ok"], choices: ["tags":["b","a"],"size":[]])
        let multiExpected = try json(#"{"note":"ok","tags":["b","a"],"size":null}"#)
        precondition(multi == multiExpected)
        let found = try surface(#"""
        {"id":"root","component":"Card","children":["title","status","pick","go"]},
        {"id":"title","component":"Header","text":"Layout review"},
        {"id":"status","component":"Fields","fields":[{"label":"Left","value":"three"}]},
        {"id":"pick","component":"ChoicePicker","label":"Next","value":{"@path":"/next"},"options":[{"label":"Check photos","value":"hidden-value"}]},
        {"id":"go","component":"Button","child":"label","action":{"event":{"name":"hidden-action"}}},
        {"id":"label","component":"Text","text":"Start now"}
        """#).searchableText
        for shown in ["Layout review", "Left", "three", "Next", "Check photos", "Start now"] { precondition(found.contains(shown)) }
        for hidden in ["hidden-action", "hidden-value", "ChoicePicker", "status"] { precondition(!found.contains(hidden)) }
        let only = try surface(#"{"id":"root","component":"Modal","fields":[{"type":"select","id":"a/b~c","options":[{"label":"One","value":"one"}]}]}"#)
        var menu = only
        let immediate = try menu.activate("root.a/b~c", selection: ["one"])
        precondition(immediate?["action"]["context"]["path"].text == "/root.a~1b~0c")
        for url in ["https:///missing", "http://example.org", "https://user:pass@example.org", "javascript:alert(1)"] {
            precondition(CardValue.string(url).https == nil)
        }
        precondition(CardValue.string("https://example.org/docs").https != nil)
        try await answering()
        try await uncertain()
        try await elsewhere()
        try await permission()
        prose()
        try summaries()
        print("AgentCardCheck passed")
    }

    static let nodes = #"""
    {"id":"root","component":"Card","children":["pick","note","send","form"]},
    {"id":"pick","component":"Select","submitOnSelect":false,"value":{"@path":"/pick"},"options":[{"label":"Red","value":"r"},{"label":"Blue","value":"b"}]},
    {"id":"note","component":"Text","text":"Choose"},
    {"id":"send","component":"Button","child":"title","action":{"event":{"name":"save"}}},
    {"id":"title","component":"Text","text":"Save"},
    {"id":"form","component":"Modal","fields":[{"id":"size","type":"select","options":[{"label":"Small","value":"s"}]},{"id":"cost","type":"number"}]}
    """#

    @MainActor fileprivate static func server(model: String = #"{"pick":[]}"#, state: AgentCard.State = .open) throws -> Server {
        let surface = try json(#"{"version":"1.0","createSurface":{"catalogId":"https://openui.com/catalogs/channels","surfaceId":"plan","dataModel":\#(model),"components":[\#(nodes)]}}"#)
        return Server(AgentCard(id: "card", agentID: "alpha", channelID: "42", parentChannelID: "41", kind: "card",
                                createdAt: "2027-01-01T00:00:00Z", surface: surface, revision: 3, state: state))
    }

    static func body(_ data: Data) throws -> CardValue { try JSONDecoder().decode(CardValue.self, from: data) }

    @MainActor static func answering() async throws {
        let server = try server(), session = try server.session()
        let pick = session.surface.components["pick"]!, send = session.surface.components["send"]!
        await session.press(pick, selection: ["r"])
        precondition(server.sent.isEmpty && session.phase == .live && session.surface.resolve(pick["value"]).items.map(\.text) == ["r"])
        server.replies = [.taken(try server.next(.open, model: #"{"pick":["r"]}"#)),
                          .taken(try server.next(.sending, by: "app", answer: #"{"action":{"sourceComponentId":"send"}}"#))]
        server.duringSend = {
            precondition(session.phase == .sending && session.busy)
            await session.press(send)
            precondition(!session.update(server.card))
        }
        await session.press(send)
        precondition(server.sent.map { String(decoding: $0, as: UTF8.self) } == [
            #"{"channel_id":"42","component_id":"pick","kind":"choice","revision":3,"values":["r"]}"#,
            #"{"channel_id":"42","component_id":"send","kind":"button","revision":4}"#
        ])
        precondition(session.phase == .sending && session.answer == "Red" && session.notice == nil)
        await session.press(send)
        precondition(server.sent.count == 2)
        server.card.state = .answered
        precondition(session.update(server.card) && session.phase == .answered && session.answer == "Red")

        let typed = try Self.server(), form = try typed.session()
        let node = form.surface.components["form"]!
        form.drafts["form"] = AgentCardDraft(inputs: ["cost": "1,200"], choices: ["size": ["s"]])
        typed.replies = [.taken(try typed.next(.open, model: #"{"pick":[],"form.size":["s"]}"#)), .taken(try typed.next(.sending, by: "app"))]
        await form.press(node, inputs: ["cost": "1,200"], choices: ["size": ["s"]])
        let parts = try typed.sent.map(body)
        precondition(parts.map { $0["component_id"].text } == ["form.size", "form"] && parts[1]["kind"].text == "form")
        precondition(parts[1]["values"] == .object(["cost": .string("1,200")]) && form.drafts.isEmpty)

        let preset = try Self.server(model: #"{"pick":["b"]}"#), cleared = try preset.session()
        await cleared.press(pick, selection: [])
        await cleared.press(send)
        precondition(preset.sent.isEmpty && cleared.notice == .invalid && cleared.phase == .live)
        precondition(cleared.results == 1 && !cleared.succeeded)
    }

    @MainActor static func uncertain() async throws {
        let server = try server(), session = try server.session(), send = session.surface.components["send"]!
        server.replies = [.lost]
        server.readings = [.card(server.card)]
        await session.press(send)
        precondition(session.phase == .failed && server.sent.count == 1 && server.reads == 1)
        precondition(session.results == 1 && !session.succeeded)
        server.replies = [.lost]
        server.readings = [.unavailable]
        await session.retry()
        precondition(server.sent.count == 2 && server.sent[0] == server.sent[1] && session.phase == .unknown)
        await session.press(send)
        await session.retry()
        precondition(server.sent.count == 2)
        server.readings = [.unavailable, .card(try server.next(.answered, by: "app", answer: "Done"))]
        await session.recheck()
        precondition(session.phase == .unknown && server.sent.count == 2)
        precondition(session.results == 3 && !session.succeeded)
        await session.recheck()
        precondition(session.phase == .answered && session.answer == "Done" && server.sent.count == 2)
        precondition(session.results == 4 && session.succeeded)

        let polled = try Self.server(), waiting = try polled.session()
        polled.replies = [.lost]
        polled.readings = [.unavailable]
        await waiting.press(send)
        precondition(waiting.phase == .unknown && waiting.update(polled.card) && waiting.phase == .failed)
        precondition(waiting.results == 1 && !waiting.succeeded)
        polled.replies = [.unsent]
        await waiting.retry()
        precondition(waiting.phase == .failed && polled.sent[0] == polled.sent[1] && polled.reads == 1)

        let halfway = try Self.server(), steps = try halfway.session()
        await steps.press(steps.surface.components["pick"]!, selection: ["r"])
        halfway.replies = [.lost]
        halfway.readings = [.card(try halfway.next(.open, model: #"{"pick":["r"]}"#))]
        await steps.press(send)
        precondition(steps.phase == .failed && halfway.sent.count == 1)
        halfway.replies = [.taken(try halfway.next(.sending, by: "app"))]
        await steps.retry()
        let last = try body(halfway.sent[1])
        precondition(halfway.sent.count == 2 && last["component_id"].text == "send" && last["revision"].text == "4")
        precondition(steps.phase == .sending && steps.results == 1)
        let done = try halfway.next(.answered, by: "app", answer: "Done"), closed = try halfway.next(.expired, by: "app", answer: "Done")
        precondition(steps.update(done) && steps.results == 2 && steps.succeeded)
        precondition(steps.update(closed) && steps.results == 2)

        let again = try Self.server(), open = try again.session()
        again.replies = [.lost]
        again.readings = [.card(try again.next(.open, by: "app", answer: "Done"))]
        await open.press(send)
        precondition(open.phase == .live && open.notice == nil && open.answer == "Done")
        precondition(open.results == 1 && open.succeeded)
    }

    @MainActor static func elsewhere() async throws {
        for (state, phase) in [(AgentCard.State.answered, AgentCardSession.Phase.answered), (.expired, .expired), (.withdrawn, .withdrawn)] {
            let server = try server(), session = try server.session(), send = session.surface.components["send"]!
            server.replies = [.refused]
            server.readings = [.card(try server.next(state, by: "discord", answer: "Blue"))]
            await session.press(send)
            precondition(session.phase == phase && session.card.answeredBy == "discord" && session.answer == "Blue")
            precondition(session.results == 1 && !session.succeeded)
            await session.press(send)
            await session.retry()
            precondition(server.sent.count == 1)
            let loaded = try server.session()
            await loaded.press(send)
            precondition(loaded.phase == phase && server.sent.count == 1)
        }
        let server = try server(), session = try server.session(), send = session.surface.components["send"]!
        server.replies = [.refused, .invalid, .off]
        server.readings = [.card(try server.next(.open, model: #"{"pick":["b"]}"#))]
        await session.press(send)
        precondition(session.phase == .live && session.notice == .changed)
        precondition(session.surface.resolve(.object(["@path": .string("/pick")])).items.map(\.text) == ["b"])
        await session.press(send)
        precondition(session.phase == .live && session.notice == .invalid)
        await session.press(send)
        precondition(session.phase == .live && session.notice == .off)
        precondition(session.results == 3 && !session.succeeded)

        let shared = try Self.server(), other = try shared.session()
        shared.replies = [.refused, .lost]
        shared.readings = [.card(try shared.next(.open, by: "app", answer: "First"))]
        await other.press(send)
        precondition(other.phase == .live && other.notice == .changed)
        _ = try shared.next(.open, by: "app", answer: "Second")
        shared.readings = [.card(try shared.next(.open, by: "app", answer: "Second"))]
        await other.press(send)
        precondition(other.phase == .live && other.notice == .changed && other.answer == "Second")

        let form = session.surface.components["form"]!
        session.drafts["form"] = AgentCardDraft(inputs: ["cost": "12", "gone": "x"], choices: ["size": ["s", "old"]])
        let newer = try server.next(.open)
        precondition(session.update(newer) && session.notice == .changed)
        precondition(session.draft(form) == AgentCardDraft(inputs: ["cost": "12"], choices: ["size": ["s"]]))
        var stale = server.card
        stale.revision -= 1
        precondition(!session.update(stale))

        let quiet = try Self.server(), idle = try quiet.session()
        let second = try quiet.next(.open), third = try quiet.next(.open)
        precondition(idle.update(second) && idle.notice == nil)
        await idle.press(idle.surface.components["pick"]!, selection: ["r"])
        precondition(idle.update(third) && idle.notice == .changed && idle.results == 0)
        precondition(idle.surface.resolve(idle.surface.components["pick"]!["value"]).items.map(\.text) == ["r"])
        quiet.replies = [.refused]
        quiet.readings = [.gone]
        await idle.press(idle.surface.components["form"]!, inputs: ["cost": "1"], choices: ["size": ["s"]])
        precondition(idle.phase == .withdrawn && quiet.sent.count == 1)
    }

    @MainActor fileprivate static func asking(state: AgentCard.State = .open) throws -> Server {
        let surface = try json(#"""
        {"version":"1.0","createSurface":{"catalogId":"https://openui.com/catalogs/channels","surfaceId":"ask","components":[
        {"id":"root","component":"Card","children":["command","row"]},
        {"id":"command","component":"Text","text":"```\nls *a* *b*\n```"},
        {"id":"row","component":"Row","children":["allow","deny"]},
        {"id":"allow","component":"Button","label":"Allow","action":{"event":{"name":"allow"}}},
        {"id":"deny","component":"Button","label":"Deny","action":{"event":{"name":"deny"}}}]}}
        """#)
        return Server(AgentCard(id: "card", agentID: "alpha", channelID: "42", parentChannelID: "42", kind: "permission",
                                createdAt: "2027-01-01T00:00:00Z", surface: surface, revision: 3, state: state))
    }

    @MainActor static func permission() async throws {
        let allowed = #"{"action":{"sourceComponentId":"allow"}}"#, denied = #"{"action":{"sourceComponentId":"deny"}}"#
        for (button, answer, shown) in [("allow", allowed, "Allow"), ("deny", denied, "Deny")] {
            let server = try asking(), other = try asking(), session = try server.session(), untouched = try other.session()
            precondition(session.phase == .live && session.ending == nil && server.sent.isEmpty)
            server.replies = [.taken(try server.next(.answered, by: "app", answer: answer))]
            await session.press(session.surface.components[button]!)
            precondition(server.sent.map { String(decoding: $0, as: UTF8.self) } == [
                #"{"channel_id":"42","component_id":"\#(button)","kind":"button","revision":3}"#
            ])
            precondition(session.ending == .sent && session.answer == shown)
            precondition(session.results == 1 && session.succeeded)
            await session.press(session.surface.components["deny"]!)
            precondition(server.sent.count == 1 && other.sent.isEmpty && untouched.phase == .live)
            let reopened = try server.session()
            precondition(reopened.ending == .answered)
        }

        for (by, ending) in [("discord", AgentCardSession.Ending.discord), ("app", .device)] {
            let server = try asking(), session = try server.session(), deny = session.surface.components["deny"]!
            server.replies = [.refused]
            server.readings = [.card(try server.next(.answered, by: by, answer: allowed))]
            await session.press(deny)
            precondition(session.ending == ending && session.answer == "Allow")
            precondition(session.results == 1 && !session.succeeded)
            await session.press(deny)
            await session.retry()
            precondition(server.sent.count == 1)
            let watched = try asking(), watching = try watched.session()
            let answered = try watched.next(.answered, by: by, answer: allowed)
            precondition(watching.update(answered))
            precondition(watching.ending == (by == "discord" ? .discord : .answered))
            precondition(watching.results == 0)
            await watching.press(deny)
            precondition(watched.sent.isEmpty)
        }

        for (state, ending) in [(AgentCard.State.expired, AgentCardSession.Ending.timedOut), (.withdrawn, .ended)] {
            let server = try asking(), session = try server.session(), allow = session.surface.components["allow"]!
            server.replies = [.refused]
            server.readings = [.card(try server.next(state))]
            await session.press(allow)
            precondition(session.ending == ending && server.sent.count == 1)
            await session.press(allow)
            await session.retry()
            precondition(server.sent.count == 1)
            let watched = try asking(), watching = try watched.session()
            let closed = try watched.next(state)
            precondition(watching.update(closed) && watching.ending == ending)
        }

        let server = try asking(), session = try server.session()
        session.remove()
        precondition(session.phase == .withdrawn && session.ending == .withdrawn)
        let plain = try Self.server(state: .expired).session()
        precondition(plain.ending == .expired)
    }

    static func prose() {
        let long = "make " + (1...2_000).map { "target\($0)" }.joined(separator: " ")
        for (source, parts) in [
            ("rm *a* _b_ [c](https://example.org)", [CardProse(text: "rm *a* _b_ [c](https://example.org)", code: false)]),
            ("Run this?\n```sh\n# all\n- x\n\nend\n```\nIn /tmp", [
                CardProse(text: "Run this?", code: false), CardProse(text: "# all\n- x\n\nend", code: true), CardProse(text: "In /tmp", code: false)]),
            ("````\ncat <<E\n```\nhi\n```\nE\n````", [CardProse(text: "cat <<E\n```\nhi\n```\nE", code: true)]),
            ("```\ncut off", [CardProse(text: "cut off", code: true)])
        ] {
            precondition(CardProse.parts(source) == parts, source)
        }
        let pieces = CardProse.parts("```\n\(long)\n```").flatMap(\.pieces)
        precondition(pieces.joined() == long && pieces.count > 1 && pieces.allSatisfy { $0.count <= CardProse.pieceLength })
        let lines = (1...400).map { "echo \($0)" }.joined(separator: "\n")
        precondition(CardProse(text: lines, code: true).pieces.joined(separator: "\n") == lines)
    }

    @MainActor static func summaries() throws {
        let surface = try server(model: #"{"pick":["b"]}"#).session().surface
        for (answer, shown) in [
            ("Use red", "Use red"), (#"{"action":{"sourceComponentId":"send","context":{}}}"#, "Blue"),
            ("Asked yesterday\n\n" + #"{"action":{"sourceComponentId":"pick","context":{"values":["r"]}}}"#, "Red"),
            (#"{"cost":12,"size":"s"}"#, "Small, 12"), (#"{"action":{"sourceComponentId":"missing"}}"#, nil),
            ("{", "{"), ("{note} use red", "{note} use red"), (#"{"my":"json"}"#, #"{"my":"json"}"#), ("One\n\nTwo", "One\n\nTwo")
        ] as [(String, String?)] {
            precondition(surface.summary(of: answer) == shown, answer)
        }
        let buttons = try server(model: #"{"answers":["Yes","Yes, do it"]}"#).session().surface
        for answer in ["Yes, do it", "Asked yesterday\n> Go?\n\nYes, do it"] {
            precondition(buttons.summary(of: answer) == "Yes, do it")
        }
    }
}
