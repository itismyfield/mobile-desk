import Foundation

enum ChatRow: Identifiable {
    static let cardPrefix = "card:"

    case message(BridgeMessage)
    case card(AgentCardSession, question: String?)

    var id: String {
        switch self {
        case .message(let message): message.id
        case .card(let session, _): Self.cardPrefix + session.id
        }
    }

    @MainActor var createdAt: String {
        switch self {
        case .message(let message): message.createdAt
        case .card(let session, _): session.card.createdAt
        }
    }

    @MainActor func matches(_ query: String) -> Bool {
        switch self {
        case .message(let message): BridgeClient.message(message, contains: query)
        case .card(let session, _): BridgeClient.text(session.surface.searchableText, contains: query)
        }
    }
}

struct ChatTurn {
    let id: String
    let start: Date
    let end: Date
    let last: Int
    let reply: Int?

    static func started(_ id: String) -> Date? {
        guard let raw = id.split(separator: ":").last, let number = UInt64(raw), number < 8_000_000_000_000_000_000,
              number >> 22 > 0 else { return nil }
        return Date(timeIntervalSince1970: Double((number >> 22) + 1_420_070_400_000) / 1000)
    }

    static func list(_ messages: [BridgeMessage]) -> [ChatTurn] {
        var turns = [ChatTurn](), first = 0
        while first < messages.count {
            let id = messages[first].turnID
            let last = messages[first...].firstIndex { $0.turnID != id }.map { $0 - 1 } ?? messages.count - 1
            let reply = messages[first...last].firstIndex { $0.role == "assistant" }
            let previous = turns.last?.end ?? .distantPast
            let end = BridgeTimestamp.date(messages[last].createdAt) ?? previous
            let own = started(id) ?? (turns.isEmpty || reply == nil ? end : previous)
            turns.append(ChatTurn(id: id, start: max(own, previous), end: end, last: last, reply: reply))
            first = last + 1
        }
        return turns
    }
}

@MainActor
enum ChatCards {
    static func rows(_ messages: [BridgeMessage], cards: [AgentCardSession], hasOlder: Bool) -> [ChatRow] {
        let turns = ChatTurn.list(messages)
        var slots = [Int: [ChatRow]]()
        let dated = cards.map { (session: $0, at: BridgeTimestamp.date($0.card.createdAt) ?? .distantPast) }
        for (session, at) in dated.sorted(by: { ($0.at, $0.session.id) < ($1.at, $1.session.id) }) {
            let card = session.card
            let slot: Int
            var question: String?
            if let turn = turns.first(where: { $0.id == card.afterTurnID }) {
                slot = turn.last + 1
            } else {
                question = card.kind == "answer" ? card.question : nil
                if let turn = turns.last(where: { $0.start <= at }) {
                    slot = at < turn.end.addingTimeInterval(1) ? turn.reply ?? turn.last + 1 : turn.last + 1
                } else if hasOlder {
                    continue
                } else {
                    slot = 0
                }
            }
            slots[slot, default: []].append(.card(session, question: question))
        }
        var rows = [ChatRow]()
        for index in 0...messages.count {
            rows += slots[index] ?? []
            if index < messages.count { rows.append(.message(messages[index])) }
        }
        return rows
    }
}

struct ChatCardWatch: Equatable {
    let conversation: String?
    let first: String?
    let last: String?
    let hurried: Bool
}

extension ChatModel {
    var conversationCards: [AgentCardSession] {
        guard let ids = activeConversationIDs else { return [] }
        return inbox.sessions.values.filter { session in
            session.card.agentID == ids.agentID && !session.hidden
                && (ids.channelID == nil || session.card.parentChannelID == ids.channelID)
        }
    }

    func rows(showsCards: Bool) -> [ChatRow] {
        ChatCards.rows(messages, cards: showsCards ? conversationCards : [], hasOlder: nextBefore != nil)
    }

    var cardWatch: ChatCardWatch {
        ChatCardWatch(
            conversation: currentConversationKey, first: messages.first?.id, last: messages.last?.id,
            hurried: isSelectedAgentWorking || conversationCards.contains { $0.phase == .sending || ($0.permission && $0.phase == .live) }
        )
    }

    func followCards(settle: Duration = .milliseconds(300), busy: Duration = .seconds(10), idle: Duration = .seconds(30)) async {
        guard currentConversationKey != nil else { return }
        await conversations.followCards(for: self, settle: settle, pause: cardWatch.hurried ? busy : idle)
    }

    func cardsChecked(in key: String?, after last: String?) {
        guard let key, currentConversationKey == key else { return }
        let opened = cardsFollowed != key
        cardsFollowed = key
        if let row = rows(showsCards: true).last, case .card = row, row.id != last { showLatest(quietly: opened) }
    }

    private func showLatest(quietly: Bool) {
        if scroll.isNearBottom {
            scroll.request(to: ChatScroll.bottomID, anchor: .bottom, animated: !quietly)
        } else if !quietly {
            scroll.hasUnreadBelow = true
        }
    }
}

extension Conversations {
    func followCards(for screen: ChatModel, settle: Duration, pause: Duration) async {
        let id = UUID(), place = ObjectIdentifier(screen)
        cardFollowers[place] = CardFollower(id: id, screen: screen, pause: pause)
        checkCards(after: settle)
        while (try? await Task.sleep(for: .seconds(3600))) != nil {}
        guard cardFollowers[place]?.id == id else { return }
        cardFollowers[place] = nil
        if cardFollowers.isEmpty { cardChecks?.cancel() }
    }

    private func checkCards(after settle: Duration) {
        cardChecks?.cancel()
        cardChecks = Task {
            try? await Task.sleep(for: settle)
            while !Task.isCancelled, let pause = cardFollowers.values.map(\.pause).min() {
                let shown = cardFollowers.values.map { follower in
                    (screen: follower.screen, key: follower.screen.currentConversationKey,
                     last: follower.screen.rows(showsCards: true).last?.id)
                }
                await inbox.refresh(back: shown.compactMap { ChatTurn.list($0.screen.messages).first?.start }.min())
                guard !Task.isCancelled else { return }
                for (screen, key, last) in shown {
                    screen.cardsChecked(in: key, after: last)
                }
                try? await Task.sleep(for: pause)
            }
        }
    }
}
