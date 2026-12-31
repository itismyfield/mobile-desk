import Foundation

enum ChatTimeline {
    static let timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func timeLabel(_ raw: String, locale: Locale) -> String? {
        guard let date = BridgeTimestamp.date(raw) else { return nil }
        return date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone).hour().minute())
    }

    static func startsNewDay(_ raw: String, after previous: String?) -> Bool {
        guard let date = BridgeTimestamp.date(raw) else { return false }
        guard let previous, let previousDate = BridgeTimestamp.date(previous) else { return true }
        return !calendar.isDate(date, inSameDayAs: previousDate)
    }

    static func dayLabel(_ raw: String, now: Date = Date(), locale: Locale) -> String? {
        guard let date = BridgeTimestamp.date(raw) else { return nil }
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: date)
        ).day
        if let days, days == 0 || days == -1 {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.dateTimeStyle = .named
            formatter.formattingContext = .beginningOfSentence
            return formatter.localizedString(from: DateComponents(day: days))
        }
        let style = Date.FormatStyle(locale: locale, timeZone: timeZone).month(.wide).day().weekday(.wide)
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return date.formatted(sameYear ? style : style.year())
    }
}

extension BridgeMessage {
    var isDecisionReceipt: Bool {
        role == "user" && text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[사용자 결정 ref=")
    }
}

extension Sequence where Element == BridgeMessage {
    func latestConversationMessage() -> BridgeMessage? {
        filter { message in
            !message.isDecisionReceipt
                && (!message.attachments.isEmpty
                    || !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .map { (date: BridgeTimestamp.date($0.createdAt) ?? .distantPast, message: $0) }
        .max { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.message.role == "user" && rhs.message.role == "assistant"
        }?
        .message
    }
}

extension BridgeCacheSnapshot {
    func latestMessage(for agentID: String) -> BridgeMessage? {
        let prefix = "\(agentID)#"
        var candidates = messagesByAgent
            .filter { $0.key == agentID || $0.key.hasPrefix(prefix) }
            .flatMap(\.value)
        if let fetched = latestMessageByAgent[agentID] {
            candidates.append(fetched)
        }
        return candidates.latestConversationMessage()
    }

    func hasUnread(for agent: BridgeAgent, channelID: String?) -> Bool {
        let key = BridgeClient.conversationKey(agentID: agent.id, channelID: channelID)
        let cached = messagesByAgent[key]?.last { $0.role == "assistant" }
        let latest = [cached, fetchedReply(for: agent, channelID: channelID)]
            .compactMap(\.self)
            .latestConversationMessage() ?? cached
        guard let latest else { return false }
        return lastReadMessageIDByConversation[key] != latest.id
    }

    func hasAnyUnread(for agent: BridgeAgent) -> Bool {
        hasUnread(for: agent, channelID: nil)
            || agent.channels.contains { hasUnread(for: agent, channelID: $0.id) }
            || catchUp?.items.contains { $0.agentID == agent.id && $0.kind == .needsReply } == true
    }

    private func fetchedReply(for agent: BridgeAgent, channelID: String?) -> BridgeMessage? {
        guard let fetched = latestMessageByAgent[agent.id], fetched.role == "assistant" else { return nil }
        if agent.channels.isEmpty { return channelID == nil ? fetched : nil }
        guard let channel = agent.channel(for: fetched.channelID), channel.id == channelID else { return nil }
        return fetched
    }
}

extension BridgeClient {
    private static let latestMessagePageLimit = 3

    func refreshLatestMessages(agentIDs: [String]) async throws -> BridgeCacheSnapshot {
        let latest = try await withThrowingTaskGroup(of: (String, BridgeMessage?).self) { group in
            for agentID in agentIDs {
                group.addTask {
                    do {
                        return (agentID, try await self.fetchLatestConversationMessage(agentID: agentID))
                    } catch BridgeError.unauthorized {
                        throw BridgeError.unauthorized
                    } catch {
                        return (agentID, nil)
                    }
                }
            }
            var found: [String: BridgeMessage] = [:]
            for try await (agentID, message) in group {
                found[agentID] = message
            }
            return found
        }
        try? await store.update { state in
            guard state.grantVersion != nil else { return }
            state.latestMessageByAgent.merge(latest) { _, fresh in fresh }
        }
        return await cachedSnapshot()
    }

    private func fetchLatestConversationMessage(agentID: String) async throws -> BridgeMessage? {
        var before: String?
        for _ in 0..<Self.latestMessagePageLimit {
            let page = try await fetchMessages(agentID: agentID, limit: 5, before: before, caching: false)
            if let message = page.messages.latestConversationMessage() { return message }
            guard let next = page.nextBefore, !next.isEmpty else { return nil }
            before = next
        }
        return nil
    }
}
