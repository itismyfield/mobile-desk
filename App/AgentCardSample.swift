#if DEBUG
import Foundation

@MainActor final class AgentCardSample: AgentCardTransport {
    private var card: AgentCard
    private var fails: Bool

    init(_ card: AgentCard, fails: Bool = false) {
        self.card = card
        self.fails = fails
    }

    func read(_ card: String) async -> AgentCardReading { .card(self.card) }

    func send(_ body: Data, to id: String) async -> AgentCardReply {
        try? await Task.sleep(for: .milliseconds(600))
        if fails {
            fails = false
            return .lost
        }
        guard let sent = try? JSONDecoder().decode(CardValue.self, from: body),
              var surface = try? AgentCardSurface(card.surface),
              let node = surface.components[sent["component_id"].text] else { return .invalid }
        card.revision += 1
        if sent["kind"].text == "choice" {
            guard (try? surface.updateDataModel(path: node.path, value: sent["values"])) != nil else { return .invalid }
            var fields = card.surface.fields
            var source = fields["createSurface"]?.fields ?? [:]
            source["dataModel"] = surface.dataModel
            fields["createSurface"] = .object(source)
            card.surface = .object(fields)
        }
        guard sent["kind"].text != "choice" || node["submitOnSelect"] != .bool(false) else { return .taken(card) }
        let form = sent["kind"].text == "form"
        let action = CardValue.object(["action": .object([
            "sourceComponentId": sent["component_id"], "context": .object(["values": sent["values"]])
        ])])
        card.state = .answered
        card.answeredBy = "app"
        card.answer = (try? JSONEncoder().encode(form ? sent["values"] : action)).map { String(decoding: $0, as: UTF8.self) }
        return .taken(card)
    }
}
#endif
