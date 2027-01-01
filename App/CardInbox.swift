import Foundation
import Observation

@MainActor @Observable
final class CardInbox: AgentCardTransport {
    typealias Post = @MainActor (CrateDeviceIdentity.Endpoint) async -> CrateDeviceSession.Delivery

    private struct Page: Decodable {
        let order: [String]
        let cards: [AgentCard]
        let more: Bool
        let next_after: String?
    }

    private struct Pressed: Decodable { let card: AgentCard }

    private struct Refusal: Decodable {
        struct Context: Decodable { let reason: String }
        let context: Context
    }

    private struct Query: Encodable {
        let known: [String: String]
        let after: String?
    }

    private struct Known {
        let at: Date
        var mark: String?
    }

    private static let pageSize = 100

    private(set) var sessions: [String: AgentCardSession] = [:]
    @ObservationIgnored private var known: [String: Known] = [:]
    @ObservationIgnored private let post: Post

    init(post: @escaping Post = { _ in .unsent }) { self.post = post }

    func clear() {
        sessions = [:]
        known = [:]
    }

    func refresh(back oldest: Date?) async {
        var cursor: String?, from: Date?
        while let page = await fetch(after: cursor, from: from) {
            let last = (page.more ? page.cards.last?.id : page.order.last).flatMap { known[$0]?.at }
            if let oldest, let last, last < oldest { return }
            if page.more { continue }
            guard oldest != nil, let next = page.next_after else { return }
            (cursor, from) = (next, last)
        }
    }

    func read(_ id: String) async -> AgentCardReading {
        known[id]?.mark = nil
        var cursor: String?, from: Date?
        while let page = await fetch(after: cursor, from: from) {
            if let card = page.cards.first(where: { $0.id == id }) {
                known[id]?.mark = card.mark
                return .card(card)
            }
            if page.more { continue }
            guard !page.order.contains(id) else { return .unavailable }
            let last = page.order.last.flatMap { known[$0]?.at }
            guard let next = page.next_after, let last, let at = known[id]?.at, at <= last else { return .gone }
            (cursor, from) = (next, last)
        }
        return .unavailable
    }

    func send(_ body: Data, to id: String) async -> AgentCardReply {
        switch await post(.press(card: id, body: body)) {
        case .unsent: return .unsent
        case .lost: return .lost
        case .answered(200, let data):
            guard let card = try? JSONDecoder().decode(Pressed.self, from: data).card else { return .lost }
            known[id]?.mark = card.mark
            return .taken(card)
        case .answered(let status, let data):
            let reason = try? JSONDecoder().decode(Refusal.self, from: data).context.reason
            switch status {
            case _ where reason == "cards_not_open": return .off
            case 400: return .invalid
            case 404, 409: return .refused
            case 500...: return .lost
            default: return .unsent
            }
        }
    }

    private func fetch(after cursor: String?, from: Date?) async -> Page? {
        let asked = known.filter { from == nil || $0.value.at <= from! }
            .sorted { ($1.value.at, $0.key) < ($0.value.at, $1.key) }.prefix(Self.pageSize)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let marks = Dictionary(uniqueKeysWithValues: asked.compactMap { id, card in card.mark.map { (id, $0) } })
        guard let body = try? encoder.encode(Query(known: marks, after: cursor)),
              case .answered(200, let data) = await post(.cards(body)), !Task.isCancelled,
              let page = try? JSONDecoder().decode(Page.self, from: data) else { return nil }
        for card in page.cards {
            var shown = true
            if let session = sessions[card.id] { shown = session.update(card) }
            else { sessions[card.id] = try? AgentCardSession(card, transport: self) }
            known[card.id] = Known(at: BridgeTimestamp.date(card.createdAt) ?? .distantPast, mark: shown ? card.mark : nil)
        }
        let end = page.order.count < Self.pageSize ? .distantPast : page.order.last.flatMap { known[$0]?.at } ?? .distantFuture
        for (id, card) in asked where card.at > end && !page.order.contains(id) {
            known[id] = nil
            guard let session = sessions[id] else { continue }
            if session.pressed { session.remove() } else { sessions[id] = nil }
        }
        return page
    }

    #if DEBUG
    @ObservationIgnored private var sample: AgentCardSample?

    func showSample(_ card: AgentCard) {
        let sample = AgentCardSample(card)
        self.sample = sample
        sessions[card.id] = try? AgentCardSession(card, transport: sample)
    }
    #endif
}
