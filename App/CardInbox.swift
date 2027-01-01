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

    private struct Position: Comparable {
        let at: String
        let id: String

        init(_ card: AgentCard) {
            at = card.createdAt.hasSuffix("Z") ? String(card.createdAt.dropLast()) : card.createdAt
            id = card.id
        }

        var date: Date? { BridgeTimestamp.date(at + "Z") }

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.at == rhs.at ? lhs.id < rhs.id : lhs.at > rhs.at }
    }

    private struct Known {
        let position: Position
        var mark: String?
    }

    private static let pageSize = 100

    private(set) var sessions: [String: AgentCardSession] = [:]
    @ObservationIgnored private var known: [String: Known] = [:]
    @ObservationIgnored private let post: Post
    @ObservationIgnored var onRevoked: @MainActor () -> Void = {}

    init(post: @escaping Post = { _ in .unsent }) { self.post = post }

    func clear() {
        sessions = [:]
        known = [:]
    }

    func refresh(back oldest: Date?) async {
        var cursor: String?, from: Position?
        while let page = await fetch(after: cursor, from: from) {
            let last = (page.more ? page.cards.last?.id : page.order.last).flatMap { known[$0]?.position }
            if let oldest, let date = last?.date, date < oldest { return }
            if page.more { continue }
            guard oldest != nil, let next = page.next_after else { return }
            (cursor, from) = (next, last)
        }
    }

    func read(_ id: String) async -> AgentCardReading {
        known[id]?.mark = nil
        var cursor: String?, from: Position?
        while let page = await fetch(after: cursor, from: from) {
            if let card = page.cards.first(where: { $0.id == id }) {
                known[id]?.mark = card.mark
                return .card(card)
            }
            if page.more { continue }
            guard !page.order.contains(id) else { return .unavailable }
            let last = page.order.last.flatMap { known[$0]?.position }
            guard let next = page.next_after, let last, let wanted = known[id]?.position, last < wanted else { return .gone }
            (cursor, from) = (next, last)
        }
        return .unavailable
    }

    func send(_ body: Data, to id: String) async -> AgentCardReply {
        switch await deliver(.press(card: id, body: body)) {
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

    private func deliver(_ endpoint: CrateDeviceIdentity.Endpoint) async -> CrateDeviceSession.Delivery {
        let delivery = await post(endpoint)
        if case .answered(401, let data) = delivery,
           let reason = try? JSONDecoder().decode(Refusal.self, from: data).context.reason,
           CrateDeviceSession.endings.contains(reason) {
            clear()
            onRevoked()
        }
        return delivery
    }

    private func fetch(after cursor: String?, from: Position?) async -> Page? {
        let asked = known.filter { card in from.map { $0 < card.value.position } ?? true }
            .sorted { $0.value.position < $1.value.position }.prefix(Self.pageSize)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let marks = Dictionary(uniqueKeysWithValues: asked.compactMap { id, card in card.mark.map { (id, $0) } })
        guard let body = try? encoder.encode(Query(known: marks, after: cursor)),
              case .answered(200, let data) = await deliver(.cards(body)), !Task.isCancelled,
              let page = try? JSONDecoder().decode(Page.self, from: data) else { return nil }
        for card in page.cards {
            var shown = true
            if let session = sessions[card.id] { shown = session.update(card) }
            else { sessions[card.id] = try? AgentCardSession(card, transport: self) }
            known[card.id] = Known(position: Position(card), mark: shown ? card.mark : nil)
        }
        let end = page.order.last.flatMap { known[$0]?.position }
        for (id, card) in asked where !page.order.contains(id) {
            guard page.order.count < Self.pageSize || end.map({ card.position < $0 }) == true,
                  sessions[id]?.busy != true else { continue }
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
