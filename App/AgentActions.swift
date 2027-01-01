import Foundation

@MainActor
final class AgentActions: AgentActionHost {
    private struct Refusal: Error {
        let text: String
    }

    private struct ConversationEntry: Encodable {
        let id: String
        let name: String
        let provider: String

        init(_ channel: BridgeAgentChannel) {
            id = channel.id
            name = CallMarker.removed(from: channel.name)
            provider = channel.provider
        }
    }

    private struct AgentEntry: Encodable {
        let id: String
        let names: [String]
        let conversations: [ConversationEntry]
    }

    private struct OptionEntry: Encodable {
        let number: Int
        let label: String
        var detail: String?
        var recommended: Bool?
        var recommendationPercent: Int?
    }

    private struct DecisionEntry: Encodable {
        let id: String
        let agentID: String
        let agent: String
        let title: String
        let options: [OptionEntry]
        let canChooseSeveral: Bool
        var opinionSent: Bool?
        var summary: String?
        var evidence: [String]?
        var latestAgentReply: String?
    }

    private struct ChoiceEntry: Encodable {
        let decision: String
        var chosen: [String]?
    }

    private struct TargetEntry: Encodable {
        let agent: String
        let conversation: String
        var answer: String?
        var answeredAt: String?
        var waitingForReplyTo: String?
        var otherConversations: [ConversationEntry]?
    }

    private struct Target {
        let agent: BridgeAgent
        let channelID: String?
    }

    private let conversations: Conversations
    private let catchUp: CatchUpStore
    @TaskLocal static var waitsForWidgets = false

    private let updateWidgets: @MainActor () async -> Void
    private var requestIDs: [String: String] = [:]

    private var client: BridgeClient { conversations.client }

    init(conversations: Conversations, catchUp: CatchUpStore, updateWidgets: @escaping @MainActor () async -> Void) {
        self.conversations = conversations
        self.catchUp = catchUp
        self.updateWidgets = updateWidgets
    }

    var isConnected: Bool {
        !conversations.isDemo && catchUp.demoMode == nil && conversations.grantVersion != nil
    }

    func agents() async -> CallActionResult {
        await result {
            let agents = try await self.client.loadSharedAgents()
            guard !agents.isEmpty else {
                return [AppStrings.text("callActionNoAgents", defaultValue: "쓸 수 있는 에이전트가 없습니다.")]
            }
            return agents.map { agent in
                let names = [agent.nameKo, agent.name, agent.displayName]
                    .compactMap { $0.map(CallMarker.removed)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return Self.line(AgentEntry(
                    id: agent.id,
                    names: names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
                    conversations: agent.channels.map(ConversationEntry.init)
                ))
            }
        }
    }

    func decisions(_ id: String) async -> CallActionResult {
        await result {
            guard id.isEmpty else { return [Self.line(Self.entry(try await self.decision(id), inFull: true))] }
            try await self.refreshDecisions()
            let waiting = self.catchUp.engine.cards.filter(\.isUnansweredQuestion)
            let missing = self.catchUp.partialErrorsNotice
            guard !waiting.isEmpty || missing != nil else {
                return [AppStrings.text("callActionNoDecisions", defaultValue: "기다리는 결정이 없습니다.")]
            }
            return waiting.map { Self.line(Self.entry($0, inFull: false)) } + [missing].compactMap(\.self)
        }
    }

    func choose(_ options: String, for decisionID: String) async -> CallActionResult {
        await change {
            let card = try await self.decision(decisionID)
            guard let question = card.question, !question.options.isEmpty else {
                throw Refusal(text: AppStrings.text(
                    "callActionNoOptions", defaultValue: "선택지가 없는 결정입니다. 아무것도 보내지 않았습니다."
                ))
            }
            let numbers = options.split(separator: ",", omittingEmptySubsequences: false).map {
                Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let chosen = question.options.filter { numbers.contains($0.ordinal) }
            let choosesNone = numbers == [0] && question.multiple
            guard choosesNone || (chosen.count == Set(numbers).count && (question.multiple || chosen.count == 1)) else {
                throw Refusal(text: AppStrings.text(
                    "callActionInvalidOption", defaultValue: "그 번호로는 고를 수 없습니다. 아무것도 보내지 않았습니다."
                ))
            }
            let reply = question.multiple
                ? self.catchUp.submitMultipleChoices(cardID: card.id, options: chosen)
                : self.catchUp.submitChoice(cardID: card.id, option: chosen[0])
            try await self.confirm(reply, to: card)
            return [
                AppStrings.text("catchUpSelectionApplied", defaultValue: "선택을 반영했습니다."),
                Self.line(ChoiceEntry(
                    decision: CallMarker.removed(from: card.title),
                    chosen: chosen.map { CallMarker.removed(from: $0.label) }
                ))
            ]
        }
    }

    func sendOpinion(_ text: String, on decisionID: String) async -> CallActionResult {
        await change {
            let card = try await self.decision(decisionID)
            try await self.confirm(self.catchUp.submitFreeformReply(cardID: card.id, text: text), to: card)
            return [
                card.isDecisionCard
                    ? AppStrings.text("catchUpOpinionSent", defaultValue: "의견을 전달했습니다.")
                    : AppStrings.text("catchUpDeliveredToAgent", defaultValue: "에이전트에게 전달했습니다."),
                Self.line(ChoiceEntry(decision: CallMarker.removed(from: card.title)))
            ]
        }
    }

    func send(_ text: String, to id: String) async -> CallActionResult {
        await change {
            let target = try await self.target(id)
            let name = self.name(of: target.agent)
            let conversation = self.conversation(target.channelID, of: target.agent)
            let request = conversation.key + "\n" + text
            let originID = self.requestIDs[request] ?? UUID().uuidString
            self.requestIDs[request] = originID
            do {
                try await conversation.send(text, originID: originID)
            } catch BridgeError.timedOut, BridgeError.deliveryUnknown {
                throw Refusal(text: AppStrings.format(
                    "callActionSendUnconfirmedFormat", defaultValue: "%@에게 전달됐는지 확인하지 못했습니다.", name
                ))
            } catch let error where !Self.needsPairing(error) {
                throw Refusal(text: AppStrings.format(
                    "callActionSendFailedFormat", defaultValue: "%@에게 보내지 못했습니다.", name
                ))
            }
            self.requestIDs[request] = nil
            return [
                AppStrings.format("callActionSentFormat", defaultValue: "%@에게 보냈습니다.", name),
                Self.line(TargetEntry(agent: name, conversation: conversation.key))
            ]
        }
    }

    func lastAnswer(of id: String) async -> CallActionResult {
        await result {
            let target = try await self.target(id)
            let channels: [String?] = target.agent.id == id && !target.agent.channels.isEmpty
                ? target.agent.channels.map(\.id) : [target.channelID]
            var newest: (at: Date, entry: TargetEntry)?
            var failure: Error?
            for channel in channels {
                let conversation = self.conversation(channel, of: target.agent)
                do {
                    try await conversation.loadNewest(for: nil)
                } catch {
                    failure = error
                    continue
                }
                guard let index = conversation.messages.lastIndex(where: { $0.role == "assistant" }) else { continue }
                let answer = conversation.messages[index]
                let date = BridgeTimestamp.date(answer.createdAt)
                guard newest.map({ $0.at < date ?? .distantPast }) ?? true else { continue }
                let waiting = conversation.messages[(index + 1)...].last { $0.role == "user" }
                newest = (date ?? .distantPast, TargetEntry(
                    agent: self.name(of: target.agent),
                    conversation: conversation.key,
                    answer: CallMarker.removed(from: answer.text),
                    answeredAt: date?.formatted(Date.ISO8601FormatStyle(timeZone: .current)),
                    waitingForReplyTo: waiting.map { CallMarker.removed(from: $0.text) }
                ))
            }
            guard let newest else {
                if let failure { throw failure }
                return [AppStrings.text("callActionNoAnswer", defaultValue: "아직 답이 없습니다.")]
            }
            let missing = failure == nil ? nil : AppStrings.text(
                "callActionSomeConversationsMissing", defaultValue: "일부 대화를 불러오지 못해 더 새로운 답이 있을 수 있습니다."
            )
            return [Self.line(newest.entry), missing].compactMap(\.self)
        }
    }

    func stop(_ id: String) async -> CallActionResult {
        await change {
            let target = try await self.target(id)
            let conversation = self.conversation(target.channelID, of: target.agent)
            let result: BridgeStopReplyResult
            do {
                result = try await conversation.stopReply()
            } catch let error where !Self.needsPairing(error) {
                throw Refusal(text: AppStrings.text(
                    "chatStopReplyFailed", defaultValue: "답변을 중지하지 못했습니다. 다시 시도하세요."
                ))
            }
            try? await conversation.loadNewest(for: nil)
            var entry = TargetEntry(agent: self.name(of: target.agent), conversation: conversation.key)
            guard !result.stopped else {
                return [AppStrings.text("chatStopReplySucceeded", defaultValue: "답변을 중지했습니다."), Self.line(entry)]
            }
            let others = target.agent.channels.filter { $0.id != conversation.key }.map(ConversationEntry.init)
            entry.otherConversations = others.isEmpty ? nil : others
            return [
                AppStrings.text("chatStopReplyAlreadyIdle", defaultValue: "에이전트가 이미 답변을 마쳤습니다."), Self.line(entry)
            ]
        }
    }

    private func result(_ work: @MainActor () async throws -> [String]) async -> CallActionResult {
        let grant = conversations.grantVersion
        do {
            return .init(succeeded: true, lines: try await work())
        } catch {
            if case BridgeError.unauthorized = error { await conversations.deny(since: grant) }
            return .init(succeeded: false, lines: [Self.explanation(of: error)])
        }
    }

    private func change(_ work: @escaping @MainActor () async throws -> [String]) async -> CallActionResult {
        await Task {
            let result = await self.result(work)
            let refresh = Task { await self.updateWidgets() }
            if Self.waitsForWidgets { await refresh.value }
            return result
        }.value
    }

    private func refreshDecisions() async throws {
        await catchUp.refreshFromBridge()
        guard isConnected else { throw BridgeError.notPaired }
        if let message = catchUp.loadErrorMessage { throw Refusal(text: message) }
    }

    private func decision(_ id: String) async throws -> CatchUpCard {
        if catchUp.engine.card(for: id) == nil { try await refreshDecisions() }
        guard let card = catchUp.engine.card(for: id) else {
            throw Refusal(text: AppStrings.text(
                "callActionUnknownDecision", defaultValue: "그 ID의 결정이 없습니다. 아무것도 보내지 않았습니다."
            ))
        }
        guard card.isUnansweredQuestion else {
            throw Refusal(text: AppStrings.text(
                "callActionDecisionDone", defaultValue: "이미 답했거나 마감된 결정입니다. 아무것도 보내지 않았습니다."
            ))
        }
        return card
    }

    private func confirm(_ reply: String?, to card: CatchUpCard) async throws {
        guard let reason = await catchUp.failure(ofReply: reply, cardID: card.id) else { return }
        throw Refusal(text: "\(CallMarker.removed(from: card.title)): \(reason)")
    }

    private func target(_ id: String) async throws -> Target {
        if let known = Self.target(id, in: await client.cachedSnapshot()) { return known }
        _ = try await client.loadSharedAgents()
        if let found = Self.target(id, in: await client.cachedSnapshot()) { return found }
        throw Refusal(text: AppStrings.text(
            "callActionUnknownAgent", defaultValue: "그 ID의 에이전트나 대화가 없습니다. 아무것도 보내지 않았습니다."
        ))
    }

    private static func target(_ id: String, in snapshot: BridgeCacheSnapshot) -> Target? {
        if let agent = snapshot.agents.first(where: { $0.id == id }) {
            return Target(agent: agent, channelID: snapshot.chosenChannelID(agentID: id) ?? agent.channels.first?.id)
        }
        guard let conversation = snapshot.conversation(id),
              let agent = snapshot.agents.first(where: { $0.id == conversation.agentID }) else { return nil }
        return Target(agent: agent, channelID: id)
    }

    private func conversation(_ channelID: String?, of agent: BridgeAgent) -> Conversation {
        conversations.existing(agentID: agent.id, channelID: channelID)
            ?? conversations.open(agentID: agent.id, channelID: channelID)
    }

    private func name(of agent: BridgeAgent) -> String {
        CallMarker.removed(from: agent.title(catchUp.locale))
    }

    private static func entry(_ card: CatchUpCard, inFull: Bool) -> DecisionEntry {
        func clean(_ text: String?) -> String? {
            let cleaned = text.map(CallMarker.removed) ?? ""
            return cleaned.isEmpty ? nil : cleaned
        }
        let options = (card.question?.options ?? []).map { option in
            var entry = OptionEntry(number: option.ordinal, label: CallMarker.removed(from: option.label))
            if inFull {
                entry.detail = clean(option.detail)
                entry.recommended = option.recommended ? true : nil
                entry.recommendationPercent = option.recommendationPercent
            }
            return entry
        }
        var entry = DecisionEntry(
            id: card.id, agentID: card.agentID, agent: CallMarker.removed(from: card.sourceLabel),
            title: CallMarker.removed(from: card.title), options: options,
            canChooseSeveral: card.question?.multiple == true,
            opinionSent: card.triage == .awaitingAgentReply ? true : nil
        )
        if inFull {
            entry.summary = clean(card.summary)
            entry.evidence = card.evidence.isEmpty ? nil : card.evidence.compactMap { clean($0.title) }
            entry.latestAgentReply = clean(card.latestAgentReply)
        }
        return entry
    }

    private static func line(_ entry: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(entry)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func needsPairing(_ error: Error) -> Bool {
        switch error as? BridgeError {
        case .unauthorized, .notPaired: true
        default: false
        }
    }

    private static func explanation(of error: Error) -> String {
        if let refusal = error as? Refusal { return refusal.text }
        if needsPairing(error) { return CatchUpStore.pairingRequiredMessage }
        return Conversation.isTransportOffline(error)
            ? AppStrings.text("callActionMacUnreachable", defaultValue: "Mac에 연결하지 못했습니다.")
            : AppStrings.text("chatServerErrorNotice", defaultValue: "서버에서 요청을 처리하지 못했습니다. 잠시 후 다시 시도하세요.")
    }
}
