import Foundation
import Observation

enum CardValue: Codable, Equatable, Sendable {
    case object([String: Self]), array([Self]), string(String), number(Decimal), bool(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let n = try? c.decode(Decimal.self) { self = .number(n) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode([String: Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var fields: [String: Self] { if case .object(let v) = self { v } else { [:] } }
    var items: [Self] { if case .array(let v) = self { v } else { [] } }
    var text: String {
        switch self {
        case .string(let v): v
        case .number(let n): n.description
        case .bool(let b): String(b)
        default: ""
        }
    }
    subscript(_ key: String) -> Self { fields[key] ?? .null }
    var id: String { self["id"].text }
    var kind: String { self["component"].text }
    var multiple: Bool { self["variant"].text == "multipleSelection" }
    var picker: Bool { kind == "Select" || kind == "ChoicePicker" }
    var required: Bool { self["required"] != .bool(false) }
    var path: String { self["value"]["@path"].text }

    var https: URL? {
        guard text.hasPrefix("https://"), !text.contains("\\"), !text.contains(where: \.isWhitespace),
              let url = URL(string: text), url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    static func decimal(_ raw: String) -> Self? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^-?(?:(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              let number = Decimal(string: value.replacingOccurrences(of: ",", with: ""), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return .number(number)
    }

    static func keys(_ path: String) throws -> [String] {
        guard path.hasPrefix("/"), path.range(of: "~(?![01])", options: .regularExpression) == nil else { throw CardError.invalid }
        return path == "/" ? [] : path.dropFirst().components(separatedBy: "/").map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    func child(_ key: String) throws -> Self {
        if let v = fields[key] { return v }
        if let i = Int(key), String(i) == key, items.indices.contains(i) { return items[i] }
        throw CardError.invalid
    }

    mutating func replace(_ keys: ArraySlice<String>, with value: Self) throws {
        guard let key = keys.first else { self = value; return }
        var next = value
        if keys.count > 1 {
            next = try child(key)
            try next.replace(keys.dropFirst(), with: value)
        }
        switch self {
        case .object(var dict):
            dict[key] = next == .null ? nil : next
            self = .object(dict)
        case .array(var list):
            guard let i = Int(key), String(i) == key, list.indices.contains(i) else { throw CardError.invalid }
            if next == .null { list.remove(at: i) } else { list[i] = next }
            self = .array(list)
        default: throw CardError.invalid
        }
    }
}

enum CardError: Error { case invalid }

struct AgentCardSurface {
    let surfaceId: String
    let catalogId: String
    private(set) var dataModel: CardValue
    private(set) var components: [String: CardValue] = [:]

    init(_ envelope: CardValue) throws {
        let source = envelope["createSurface"]
        surfaceId = source["surfaceId"].text
        catalogId = source["catalogId"].text
        guard envelope["version"].text == "1.0", !surfaceId.isEmpty,
              ["https://openui.com/catalogs/channels", "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"].contains(catalogId) else { throw CardError.invalid }
        dataModel = source.fields["dataModel"] ?? .object([:])
        try install(source["components"].items)
    }

    private mutating func install(_ nodes: [CardValue]) throws {
        for node in nodes { components[node.id] = node }
        for node in nodes where node.kind == "Modal" {
            let fields = node["fields"].items
            let inputs = fields.filter { $0["type"].text != "select" }
            let selects = fields.filter { $0["type"].text == "select" }
            guard !selects.isEmpty else { continue }
            var modal = node.fields
            modal["fields"] = .array(inputs)
            var selections = [CardValue]()
            for field in selects {
                let id = node.id + "." + field.id
                let key = id.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                let binding = CardValue.object(["@path": .string("/" + key)])
                let initial = resolve(field["value"])
                try dataModel.replace([id], with: .array(initial.text.isEmpty ? initial.items : [initial]))
                var menu = field.fields
                menu["component"] = .string("Select")
                menu["id"] = .string(id)
                menu["value"] = binding
                menu["submitOnSelect"] = .bool(inputs.isEmpty)
                components[id] = .object(menu)
                selections.append(.object(["id": field["id"], "menu": .string(id), "value": binding,
                                           "required": .bool(field.required), "multiple": .bool(field.multiple)]))
            }
            modal["selections"] = .array(selections)
            components[node.id] = .object(modal)
        }
    }

    func bound(_ value: CardValue) throws -> CardValue {
        guard value.fields.keys.contains(where: { $0.hasPrefix("@") }) else { return value }
        return try CardValue.keys(value["@path"].text).reduce(dataModel) { try $0.child($1) }
    }

    func resolve(_ value: CardValue) -> CardValue { (try? bound(value)) ?? .null }

    func menus(answering node: CardValue) -> [CardValue] {
        let event = node["action"]["event"]
        let sources = event.fields["context"].map { [event["userMessage"]] + Array($0.fields.values) }
        let paths = sources?.map { $0["@path"].text }.filter { !$0.isEmpty }
        let chosen = Set(node["selections"].items.map { $0["menu"].text })
        return mounted.filter { menu in
            guard menu.picker else { return false }
            guard node.kind == "Button" else { return menu.id == node.id || chosen.contains(menu.id) }
            return paths?.contains { $0 == "/" || menu.path == $0 || menu.path.hasPrefix($0 + "/") } ?? true
        }
    }

    func name(of value: CardValue, in menu: CardValue) -> String? {
        menu["options"].items.first { $0["value"] == value }.map { resolve($0["label"]).text }
    }

    func summary(of answer: String) -> String? {
        let offered = dataModel["answers"].items.map(\.text).filter { answer == $0 || answer.hasSuffix("\n\n" + $0) }
        if let chosen = offered.max(by: { $0.count < $1.count }), !chosen.isEmpty { return chosen }
        let body = answer.components(separatedBy: "\n\n").last ?? answer
        guard body.hasPrefix("{"), let sent = try? JSONDecoder().decode(CardValue.self, from: Data(body.utf8)) else { return answer }
        var shown: [String]
        if let action = sent.fields["action"] {
            guard let node = mounted.first(where: { $0.id == action["sourceComponentId"].text }) else { return nil }
            if node.picker {
                shown = action["context"]["values"].items.compactMap { name(of: $0, in: node) }
            } else {
                shown = menus(answering: node).flatMap { menu in
                    resolve(menu["value"]).items.compactMap { name(of: $0, in: menu) }
                }
                if shown.isEmpty { shown = [label(node)] }
            }
        } else {
            let form = mounted.first { node in
                node.kind == "Modal" && Set((node["fields"].items + node["selections"].items).map(\.id)) == Set(sent.fields.keys)
            }
            guard let form else { return answer }
            shown = form["selections"].items.flatMap { field in
                let value = sent[field.id], menu = components[field["menu"].text] ?? .null
                return (value.items.isEmpty ? [value] : value.items).compactMap { name(of: $0, in: menu) }
            } + form["fields"].items.map { sent[$0.id].text }
        }
        shown.removeAll(where: \.isEmpty)
        return shown.isEmpty ? nil : shown.joined(separator: ", ")
    }

    func label(_ node: CardValue) -> String {
        resolve(components[node["child"].text]?["text"] ?? node["label"]).text
    }

    var mounted: [CardValue] {
        var pending = ["root"], seen = Set<String>(), result = [CardValue]()
        while let id = pending.popLast() {
            guard let node = components[id], seen.insert(id).inserted else { continue }
            result.append(node)
            let children: [String]
            switch node.kind {
            case "Card", "Column", "Row", "Details": children = node["children"].items.map(\.text)
            case "List": children = node["items"].items.compactMap { $0.fields["action"]?.text }
            case "Overflow": children = node["options"].items.map(\.text)
            case "Modal": children = node["selections"].items.map { $0["menu"].text }
            case "Button": children = [node["child"].text]
            default: children = []
            }
            pending.append(contentsOf: children.reversed())
        }
        return result
    }

    var searchableText: String {
        mounted.flatMap { node in
            visibleText(node, hiding: node["options"].items.isEmpty ? Self.hiddenFields : Self.hiddenFields.union(["value"]))
        }.joined(separator: "\n")
    }

    private func visibleText(_ value: CardValue, hiding hidden: Set<String>) -> [String] {
        switch resolve(value) {
        case .object(let fields):
            fields.filter { !hidden.contains($0.key) }.sorted { $0.key < $1.key }.flatMap { visibleText($0.value, hiding: hidden) }
        case .array(let items): items.flatMap { visibleText($0, hiding: hidden) }
        case .string(let text): [text]
        case .number(let number): [number.description]
        case .bool, .null: []
        }
    }

    private static let hiddenFields: Set<String> = [
        "id", "component", "child", "children", "action", "actions", "variant", "accentColor", "url", "type", "menu", "selections",
        "submitOnSelect", "oneShot"
    ]

    mutating func updateDataModel(path: String = "/", value: CardValue) throws {
        var copy = self
        try copy.dataModel.replace(CardValue.keys(path)[...], with: value)
        for node in copy.mounted where node.picker {
            guard case .array(let selected) = try copy.bound(node["value"]), node.multiple || selected.count <= 1,
                  Set(selected.map(\.text)).count == selected.count,
                  selected.allSatisfy({ v in node["options"].items.contains { $0["value"] == v } }) else { throw CardError.invalid }
        }
        self = copy
    }

    mutating func apply(_ envelope: CardValue) throws {
        let change = envelope.fields["updateComponents"] ?? envelope["updateDataModel"]
        guard envelope["version"].text == "1.0", change["surfaceId"].text == surfaceId else { throw CardError.invalid }
        if let nodes = change.fields["components"] { try install(nodes.items) }
        else { try updateDataModel(path: change.fields["path"]?.text ?? "/", value: change["value"]) }
    }

    func ready(_ modal: CardValue) -> Bool {
        modal["selections"].items.allSatisfy { !$0.required || !resolve($0["value"]).items.isEmpty }
    }

    func modalValues(_ node: CardValue, inputs: [String: String]) throws -> CardValue {
        guard ready(node), !node["fields"].items.isEmpty else { throw CardError.invalid }
        var values = [String: CardValue]()
        for field in node["fields"].items {
            let raw = inputs[field.id] ?? ""
            guard !field.required || !raw.isEmpty else { throw CardError.invalid }
            if field["type"].text != "number" { values[field.id] = .string(raw) }
            else if !field.required && raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { values[field.id] = .null }
            else if let n = CardValue.decimal(raw) { values[field.id] = n }
            else { throw CardError.invalid }
        }
        for field in node["selections"].items {
            let chosen = resolve(field["value"]).items
            values[field.id] = field["multiple"] == .bool(true) ? .array(chosen) : chosen.first ?? .null
        }
        return .object(values)
    }

    mutating func activate(_ id: String, selection: [String]? = nil, inputs: [String: String]? = nil,
                           choices: [String: [String]] = [:], publication: Bool = true, now: Date = .now) throws -> CardValue? {
        guard let node = mounted.first(where: { $0.id == id }) else { throw CardError.invalid }
        var action: [String: CardValue] = ["surfaceId": .string(surfaceId), "sourceComponentId": .string(id)]
        if node.picker, let selection, !selection.isEmpty || node["submitOnSelect"] == .bool(false) {
            let values = CardValue.array(selection.map(CardValue.string))
            try updateDataModel(path: node.path, value: values)
            guard publication, node["submitOnSelect"] != .bool(false) else { return nil }
            action["name"] = .string("select")
            action["context"] = .object(["path": .string(node.path), "values": values])
        } else if node.kind == "Button", selection == nil {
            let event = node["action"]["event"]
            action["name"] = event["name"]
            if let context = event.fields["context"] { action["context"] = .object(try context.fields.mapValues(bound)) }
            else { action["context"] = publication && components.values.contains(where: \.picker) ? dataModel : .object([:]) }
            if let message = event.fields["userMessage"] { action["userMessage"] = try bound(message) }
            if publication { action["timestamp"] = .string(now.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))) }
        } else if node.kind == "Modal", let inputs {
            var draft = self
            for field in node["selections"].items {
                if let choice = choices[field.id] {
                    try draft.updateDataModel(path: field.path, value: .array(choice.map(CardValue.string)))
                }
            }
            let values = try draft.modalValues(node, inputs: inputs)
            self = draft
            return values
        }
        else { throw CardError.invalid }
        return .object(["version": .string("1.0"), "action": .object(action)])
    }
}

struct CardProse: Equatable {
    static let pieceLength = 400

    let text: String
    let code: Bool

    var pieces: [String] {
        text.components(separatedBy: "\n").flatMap { line in
            guard !line.isEmpty else { return [""] }
            return stride(from: 0, to: line.count, by: Self.pieceLength).map { String(line.dropFirst($0).prefix(Self.pieceLength)) }
        }
    }

    static func parts(_ source: String) -> [Self] {
        var parts = [Self](), lines = [String](), fence = 0
        func close(code: Bool) {
            if !lines.isEmpty { parts.append(Self(text: lines.joined(separator: "\n"), code: code)) }
            lines = []
        }
        for line in source.components(separatedBy: "\n") {
            let ticks = line.prefix { $0 == "`" }.count
            if fence == 0, ticks >= 3, !line.dropFirst(ticks).contains("`") {
                close(code: false)
                fence = ticks
            } else if fence > 0, ticks >= fence, line.dropFirst(ticks).allSatisfy(\.isWhitespace) {
                close(code: true)
                fence = 0
            } else {
                lines.append(line)
            }
        }
        close(code: fence > 0)
        return parts
    }
}

struct AgentCard: Decodable, Equatable, Sendable {
    enum State: String, Decodable, Sendable { case open, view, sending, answered, unknown, expired, withdrawn }

    static let permission = "permission"

    let id: String
    let agentID: String
    let channelID: String
    let parentChannelID: String
    let kind: String
    let createdAt: String
    var mark = ""
    var question: String?
    var afterTurnID: String?
    var surface: CardValue
    var revision: Int64
    var state: State
    var refused: String?
    var answeredBy: String?
    var answer: String?

    private enum CodingKeys: String, CodingKey {
        case id = "card_id", agentID = "agent_id", channelID = "channel_id", parentChannelID = "parent_channel_id"
        case kind, createdAt = "created_at", mark, question, afterTurnID = "after_turn_id"
        case surface, revision, state, refused, answeredBy = "answered_by", answer
    }
}

enum AgentCardReply {
    case taken(AgentCard), refused, invalid, off, unsent, lost
}

enum AgentCardReading {
    case card(AgentCard), gone, unavailable
}

@MainActor protocol AgentCardTransport: AnyObject {
    func send(_ body: Data, to card: String) async -> AgentCardReply
    func read(_ card: String) async -> AgentCardReading
}

struct AgentCardDraft: Equatable {
    var inputs = [String: String]()
    var choices = [String: [String]]()
}

@MainActor @Observable final class AgentCardSession: Identifiable {
    enum Phase: Equatable { case live, sending, answered, unknown, expired, withdrawn, failed }
    enum Notice { case invalid, changed, off }
    enum Ending { case sent, discord, device, answered, expired, timedOut, ended, withdrawn }

    private struct Step {
        let component: String
        let kind: String
        var values: CardValue?
    }

    private struct Pending {
        let steps: [Step]
        let body: Data
    }

    let id: String
    private(set) var card: AgentCard
    private(set) var surface: AgentCardSurface
    private(set) var phase: Phase
    private(set) var notice: Notice?
    private(set) var busy = false
    private(set) var pressed = false
    private(set) var results = 0
    private(set) var succeeded = false
    private var accepted: Bool?
    var drafts = [String: AgentCardDraft]()
    var writing = false
    private var served: AgentCardSurface
    private var picks = [String: [String]]()
    private var pending: Pending?
    private var awaitingResult = false
    private weak var transport: (any AgentCardTransport)?

    init(_ card: AgentCard, transport: any AgentCardTransport) throws {
        id = card.id
        self.card = card
        self.transport = transport
        let parsed = try AgentCardSurface(card.surface)
        served = parsed
        surface = parsed
        phase = Self.phase(card.state)
    }

    private static func phase(_ state: AgentCard.State) -> Phase {
        switch state {
        case .open, .view: .live
        case .sending: .sending
        case .answered: .answered
        case .unknown: .unknown
        case .expired: .expired
        case .withdrawn: .withdrawn
        }
    }

    var answer: String? { card.answer.flatMap(surface.summary) }

    var permission: Bool { card.kind == AgentCard.permission }

    var ending: Ending? {
        switch phase {
        case .answered, .live:
            guard phase == .answered || card.answer != nil else { return nil }
            if card.answeredBy == "discord" { return .discord }
            guard permission, accepted != true else { return .sent }
            return accepted == false && card.answeredBy == "app" ? .device : .answered
        case .expired: return permission ? .timedOut : .expired
        case .withdrawn: return permission && card.state == .withdrawn ? .ended : .withdrawn
        case .sending, .unknown, .failed: return nil
        }
    }

    var hidden: Bool { card.kind == "answer" && !pressed && (phase == .withdrawn || phase == .expired) }

    func draft(_ node: CardValue) -> AgentCardDraft {
        let saved = drafts[node.id]
        var draft = AgentCardDraft()
        for field in node["fields"].items {
            draft.inputs[field.id] = saved?.inputs[field.id] ?? surface.resolve(field["value"]).text
        }
        for field in node["selections"].items {
            let options = surface.components[field["menu"].text]?["options"].items.map { $0["value"].text } ?? []
            draft.choices[field.id] = saved?.choices[field.id]?.filter(options.contains)
                ?? surface.resolve(field["value"]).items.map(\.text)
        }
        return draft
    }

    @discardableResult func update(_ fresh: AgentCard) -> Bool {
        guard !busy, fresh.revision >= card.revision else { return false }
        settle(fresh)
        finish()
        return true
    }

    func remove() {
        guard !busy, phase != .answered else { return }
        pending = nil
        notice = nil
        phase = .withdrawn
        finish()
    }

    private func finish() {
        guard awaitingResult, phase != .sending else { return }
        awaitingResult = false
        succeeded = (phase == .answered && card.answeredBy != "discord" && accepted != false)
            || (phase == .live && notice == nil && card.refused == nil)
        results += 1
    }

    func press(_ node: CardValue, selection: [String]? = nil, inputs: [String: String]? = nil, choices: [String: [String]] = [:]) async {
        guard phase == .live, !busy else { return }
        notice = nil
        do {
            var next = surface
            guard try next.activate(node.id, selection: selection, inputs: inputs, choices: choices) != nil else {
                picks[node.id] = next.resolve(node["value"]) == served.resolve(node["value"]) ? nil : selection
                surface = next
                return
            }
            var steps = [Step]()
            if let selection {
                steps = [Step(component: node.id, kind: "choice", values: .array(selection.map(CardValue.string)))]
            } else {
                for menu in next.menus(answering: node) {
                    let chosen = next.resolve(menu["value"])
                    guard chosen != served.resolve(menu["value"]) else { continue }
                    guard !chosen.items.isEmpty else { throw CardError.invalid }
                    steps.append(Step(component: menu.id, kind: "choice", values: chosen))
                }
                let written = inputs.map { inputs in
                    CardValue.object(Dictionary(uniqueKeysWithValues: node["fields"].items.map { ($0.id, .string(inputs[$0.id] ?? "")) }))
                }
                steps.append(Step(component: node.id, kind: written == nil ? "button" : "form", values: written))
            }
            pending = try prepare(steps)
            pressed = true
            accepted = nil
            awaitingResult = true
            await deliver()
        } catch {
            notice = .invalid
            awaitingResult = true
        }
        finish()
    }

    func retry() async {
        guard phase == .failed, !busy else { return }
        awaitingResult = true
        await deliver()
        finish()
    }

    func recheck() async {
        guard phase == .unknown, !busy else { return }
        busy = true
        awaitingResult = true
        await check()
        busy = false
        finish()
    }

    private func prepare(_ steps: [Step]) throws -> Pending {
        var body: [String: CardValue] = [
            "channel_id": .string(card.channelID), "revision": .number(Decimal(card.revision)),
            "component_id": .string(steps[0].component), "kind": .string(steps[0].kind)
        ]
        body["values"] = steps[0].values
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Pending(steps: steps, body: try encoder.encode(CardValue.object(body)))
    }

    private func deliver() async {
        busy = true
        phase = .sending
        defer { busy = false }
        while let sent = pending {
            switch await transport?.send(sent.body, to: id) ?? .unsent {
            case .taken(let fresh):
                accepted = true
                show(fresh)
                let left = Array(sent.steps.dropFirst())
                pending = fresh.state == .open && !left.isEmpty ? try? prepare(left) : nil
                if left.isEmpty { drafts[sent.steps[0].component] = nil }
            case .invalid: reject(.invalid)
            case .off: reject(.off)
            case .unsent:
                phase = .failed
                return
            case .refused:
                accepted = false
                await check(refused: true)
                return
            case .lost:
                await check()
                return
            }
        }
        phase = Self.phase(card.state)
    }

    private func reject(_ reason: Notice) {
        pending = nil
        notice = reason
    }

    private func check(refused: Bool = false) async {
        switch await transport?.read(id) ?? .unavailable {
        case .card(let fresh): settle(fresh, refused: refused)
        case .gone:
            pending = nil
            phase = .withdrawn
        case .unavailable: phase = .unknown
        }
    }

    private func settle(_ fresh: AgentCard, refused: Bool = false) {
        let waiting = pending
        let changed = fresh.revision != card.revision
        let delivered = !refused && fresh.revision == card.revision + 1 && fresh.answer != nil && fresh.answeredBy == "app"
        let answering = waiting != nil || writing || !drafts.isEmpty || !picks.isEmpty
        show(fresh)
        phase = Self.phase(fresh.state)
        guard phase == .live else {
            pending = nil
            notice = nil
            return
        }
        guard changed else {
            if waiting != nil { phase = .failed }
            return
        }
        pending = nil
        if let waiting, waiting.steps.count > 1, let menu = served.components[waiting.steps[0].component],
           served.resolve(menu["value"]) == waiting.steps[0].values,
           let rest = try? prepare(Array(waiting.steps.dropFirst())) {
            pending = rest
            phase = .failed
        } else if let waiting, delivered {
            drafts[waiting.steps.last?.component ?? ""] = nil
            notice = nil
        } else if answering {
            notice = .changed
        }
    }

    private func show(_ fresh: AgentCard) {
        card = fresh
        guard let next = try? AgentCardSurface(fresh.surface) else { return }
        var merged = next
        picks = picks.filter { id, values in
            guard let old = served.components[id], let menu = next.components[id],
                  served.resolve(old["value"]) == next.resolve(menu["value"]) else { return false }
            return (try? merged.updateDataModel(path: menu.path, value: .array(values.map(CardValue.string)))) != nil
        }
        served = next
        surface = merged
    }
}
