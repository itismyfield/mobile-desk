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
    let oneShot: Bool
    private(set) var dataModel: CardValue
    private(set) var components: [String: CardValue] = [:]

    init(_ envelope: CardValue) throws {
        let source = envelope["createSurface"]
        surfaceId = source["surfaceId"].text
        catalogId = source["catalogId"].text
        guard envelope["version"].text == "1.0", !surfaceId.isEmpty,
              ["https://openui.com/catalogs/channels", "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"].contains(catalogId) else { throw CardError.invalid }
        oneShot = source["oneShot"] != .bool(false)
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
                menu["oneShot"] = selects.count == 1 ? node["oneShot"] : .bool(false)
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

struct AgentCardPress: Identifiable, Equatable, Sendable {
    let id = UUID()
    let componentId: String
    let payload: CardValue
    let answer: String
    let oneShot: Bool
}

@MainActor protocol AgentCardTransport {
    func send(_ press: AgentCardPress) async throws
}

struct AgentCardDraft: Equatable {
    var inputs = [String: String]()
    var choices = [String: [String]]()
}

@MainActor @Observable final class AgentCardSession {
    enum Phase: Equatable { case live, sending, closed(String), expired, failed }
    private(set) var invalidSelection = false
    private(set) var phase: Phase
    private(set) var surface: AgentCardSurface
    var drafts = [String: AgentCardDraft]()
    private var pending: AgentCardPress?
    private let transport: any AgentCardTransport

    init(_ surface: AgentCardSurface, transport: any AgentCardTransport, phase: Phase = .live) {
        self.surface = surface
        self.transport = transport
        self.phase = phase
    }

    func apply(_ update: CardValue) throws {
        try surface.apply(update)
    }

    func draft(_ node: CardValue) -> AgentCardDraft {
        if let saved = drafts[node.id] { return saved }
        var draft = AgentCardDraft()
        for field in node["fields"].items { draft.inputs[field.id] = surface.resolve(field["value"]).text }
        for field in node["selections"].items { draft.choices[field.id] = surface.resolve(field["value"]).items.map(\.text) }
        return draft
    }

    func expire() {
        if case .closed = phase { return }
        pending = nil
        phase = .expired
    }

    func press(_ node: CardValue, selection: [String]? = nil, inputs: [String: String]? = nil, choices: [String: [String]] = [:]) async {
        guard phase == .live else { return }
        invalidSelection = false
        do {
            guard let payload = try surface.activate(node.id, selection: selection, inputs: inputs, choices: choices) else { return }
            let context = node["action"]["event"].fields["context"]
            let paths = context?.fields.values.map { $0["@path"].text } ?? []
            let labels = surface.mounted.filter { menu in
                menu.picker && (menu.id == node.id || (node.kind == "Button" && (context == nil || paths.contains(menu.path))) ||
                    node["selections"].items.contains { $0["menu"].text == menu.id })
            }.flatMap { menu in
                surface.resolve(menu["value"]).items.compactMap { value in
                    menu["options"].items.first { $0["value"] == value }.map { surface.resolve($0["label"]).text }
                }
            }
            let once = node["oneShot"] == .null ? surface.oneShot : node["oneShot"] == .bool(true)
            pending = AgentCardPress(componentId: node.id, payload: payload,
                                     answer: labels.isEmpty ? surface.label(node) : labels.joined(separator: ", "), oneShot: once)
            await deliver()
        } catch { invalidSelection = true }
    }

    func retry() async {
        if phase == .failed { await deliver() }
    }

    private func deliver() async {
        guard let press = pending else { return }
        phase = .sending
        do {
            try await transport.send(press)
            guard phase == .sending else { return }
            phase = press.oneShot ? .closed(press.answer) : .live
            drafts[press.componentId] = nil
            pending = nil
        } catch { if phase == .sending { phase = .failed } }
    }
}
