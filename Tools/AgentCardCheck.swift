import Foundation

@MainActor private final class Fake: AgentCardTransport {
    var sent = [AgentCardPress]()
    var duringSend: (() async -> Void)?
    func send(_ press: AgentCardPress) async throws {
        sent.append(press)
        await duringSend?()
        if sent.count == 1 { throw CardError.invalid }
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
        let fake = Fake(), session = AgentCardSession(card, transport: fake)
        let send = card.components["send"]!
        fake.duringSend = {
            precondition(session.phase == .sending)
            await session.press(send)
        }
        await session.press(send)
        precondition(session.phase == .failed && fake.sent.count == 1)
        let action = fake.sent[0].payload["action"]
        precondition(action["context"] == card.dataModel && !action["timestamp"].text.isEmpty)
        await session.retry()
        fake.duringSend = nil
        await session.press(send)
        precondition(session.phase == .closed("Red, Small") && fake.sent.count == 2 && fake.sent[0] == fake.sent[1])
        let expired = AgentCardSession(card, transport: fake)
        expired.expire()
        await expired.press(send)
        precondition(fake.sent.count == 2)
        let writing = AgentCardSession(card, transport: fake)
        let draft = AgentCardDraft(inputs: fields, choices: ["size": ["s"]])
        precondition(writing.draft(form).inputs["note"] != "ok")
        writing.drafts["form"] = draft
        precondition(writing.draft(form) == draft)
        await writing.press(form, inputs: draft.inputs, choices: draft.choices)
        precondition(fake.sent.count == 3 && writing.drafts["form"] == nil)
        print("AgentCardCheck passed")
    }
}
