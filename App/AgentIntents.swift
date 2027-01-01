import AppIntents
import Foundation

@MainActor
final class AgentShortcuts {
    private weak var host: (any CallActionHost)?
    let catchUp: CatchUpStore
    private let client: BridgeClient
    private let post: @MainActor (ProxyNotificationRequest) async -> Void
    private let show: @MainActor (String) -> Void

    init(
        host: any CallActionHost, catchUp: CatchUpStore, client: BridgeClient,
        post: @escaping @MainActor (ProxyNotificationRequest) async -> Void,
        show: @escaping @MainActor (String) -> Void
    ) {
        self.host = host
        self.catchUp = catchUp
        self.client = client
        self.post = post
        self.show = show
    }

    func run(_ name: String, _ values: [String: String] = [:]) async -> CallActionResult {
        guard let host, let action = CallAction.named(name), let request = CallActionRequest(action: action, values: values) else {
            return .init(succeeded: false, lines: [
                AppStrings.text("callActionInvalid", defaultValue: "요청이 올바르지 않아 실행하지 않았습니다.")
            ])
        }
        return await AgentActions.$waitsForWidgets.withValue(true) {
            await request.run(on: host, callID: nil)
        }
    }

    func respond(toAction action: String, on decision: ProxyNotificationRequest) async -> Bool {
        guard let ordinal = NotificationCategories.ordinal(action: action),
              decision.options?.contains(where: { $0.ordinal == ordinal }) == true else { return false }
        _ = await answer(decision, with: [ordinal])
        return true
    }

    func answer(_ decision: ProxyNotificationRequest, with ordinals: [Int]) async -> CallActionResult {
        let options = ordinals.map(String.init).joined(separator: ",")
        return await reply(to: decision, action: AnswerDecisionIntent.action, values: ["options": options])
    }

    func reply(to decision: ProxyNotificationRequest, action: String, values: [String: String]) async -> CallActionResult {
        var values = values
        values["decision"] = decision.id
        let result = await run(action, values)
        if !result.succeeded {
            let title = catchUp.engine.card(for: decision.id).map { CallMarker.removed(from: $0.title) + ": " } ?? ""
            let reason = result.text.hasPrefix(title) ? String(result.text.dropFirst(title.count)) : result.text
            await post(decision.failed(reason: reason, hint: CatchUpStore.openDecisionHint))
        }
        return result
    }

    func open(_ decisionID: String) { show(decisionID) }

    func agents(_ ids: [String]? = nil) async throws -> [BridgeAgent] {
        func known() async -> [BridgeAgent] {
            let agents = await client.cachedSnapshot().agents
            return ids.map { ids in agents.filter { ids.contains($0.id) } } ?? agents
        }
        if let ids {
            let found = await known()
            if found.count == ids.count { return found }
        }
        try check(await run(AgentEntityQuery.action))
        return await known()
    }

    func waitingDecisions() async throws -> [CatchUpCard] {
        try check(await run(WaitingDecisionsIntent.action))
        return catchUp.engine.cards.filter(\.isUnansweredQuestion)
    }

    func decisions(_ ids: [String]) async throws -> [CatchUpCard] {
        if ids.contains(where: { catchUp.engine.card(for: $0) == nil }) { try check(await run(WaitingDecisionsIntent.action)) }
        return ids.compactMap { catchUp.engine.card(for: $0) }
    }

    func publicDecision(_ id: String) async throws -> CatchUpCard? {
        try check(await run(WaitingDecisionsIntent.action, ["decision": id]))
        guard let card = catchUp.engine.card(for: id), !card.wasSentPrivately else { return nil }
        return card
    }

    private func check(_ result: CallActionResult) throws {
        if !result.succeeded { throw AgentIntentError(message: result.text) }
    }
}

struct AgentIntentError: Error {
    let message: String
}

extension CatchUpCard {
    static var selectNoneLabel: String {
        AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
    }

    var wasSentPrivately: Bool { threadID == nil }

    var optionLabels: [String] {
        guard !wasSentPrivately, let question, !question.options.isEmpty else { return [] }
        return question.options.map(\.label) + (question.multiple ? [Self.selectNoneLabel] : [])
    }

    func ordinals(labels: [String]) -> [Int]? {
        guard !labels.isEmpty, let question, question.multiple || labels.count == 1 else { return nil }
        if question.multiple, labels == [Self.selectNoneLabel] { return [0] }
        let ordinals = labels.compactMap { label in question.options.first { $0.label == label }?.ordinal }
        return ordinals.count == labels.count ? ordinals : nil
    }

    var notification: ProxyNotificationRequest {
        let options = question.map { question in
            question.multiple || question.options.count > 4 || wasSentPrivately
                ? [] : question.options.map { NotificationOption(ordinal: $0.ordinal, label: $0.label) }
        }
        return ProxyNotificationRequest(
            id: id, kind: ProxyNotificationRequest.decisionKind, agentID: agentID, channelID: threadID ?? "",
            title: "\(sourceLabel): \(title)", body: "", options: options
        )
    }
}

extension AgentIntentError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

struct AgentEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "intentAgentType"
    static let defaultQuery = AgentEntityQuery()

    let id: String
    let name: String
    let otherNames: [String]

    init(_ agent: BridgeAgent, locale: Locale) {
        id = agent.id
        name = agent.title(locale)
        otherNames = [agent.nameKo, agent.name, agent.displayName].compactMap(\.self).filter { [name] in !$0.isEmpty && $0 != name }
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", synonyms: otherNames.map { "\($0)" })
    }
}

struct AgentEntityQuery: EnumerableEntityQuery {
    static let action = "agents"

    @Dependency var shortcuts: AgentShortcuts

    @MainActor
    func entities(for identifiers: [String]) async throws -> [AgentEntity] {
        try await shortcuts.agents(identifiers).map { AgentEntity($0, locale: shortcuts.catchUp.locale) }
    }

    @MainActor
    func allEntities() async throws -> [AgentEntity] {
        try await shortcuts.agents().map { AgentEntity($0, locale: shortcuts.catchUp.locale) }
    }
}

struct DecisionEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "intentDecisionType"
    static let defaultQuery = DecisionEntityQuery()

    let id: String
    let title: String
    let agent: String

    init(_ card: CatchUpCard) {
        id = card.id
        title = card.title
        agent = card.sourceLabel
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(agent)")
    }
}

struct DecisionEntityQuery: EnumerableEntityQuery {
    @Dependency var shortcuts: AgentShortcuts

    @MainActor
    func entities(for identifiers: [String]) async throws -> [DecisionEntity] {
        try await shortcuts.decisions(identifiers).map(DecisionEntity.init)
    }

    @MainActor
    func allEntities() async throws -> [DecisionEntity] {
        try await shortcuts.waitingDecisions().map(DecisionEntity.init)
    }
}

struct DecisionOptionsProvider: DynamicOptionsProvider {
    @Dependency var shortcuts: AgentShortcuts
    @IntentParameterDependency<AnswerDecisionIntent>(\.$decision) var intent

    @MainActor
    func results() async throws -> [String] {
        guard let id = intent?.decision.id else { return [] }
        return try await labels(for: id)
    }

    @MainActor
    func labels(for decisionID: String) async throws -> [String] {
        try await shortcuts.decisions([decisionID]).first?.optionLabels ?? []
    }
}

protocol AgentActionIntent: AppIntent {
    static var action: String { get }
}

extension AgentActionIntent {
    @MainActor
    fileprivate func result(of run: CallActionResult) throws -> String {
        guard run.succeeded else { throw AgentIntentError(message: run.text) }
        return run.lines.first ?? ""
    }

    @MainActor
    fileprivate func openDecision(_ id: String, in shortcuts: AgentShortcuts) async -> String {
        shortcuts.open(id)
        #if os(iOS)
        if systemContext.currentMode != .foreground, systemContext.currentMode.canContinueInForeground {
            try? await continueInForeground(alwaysConfirm: false)
        }
        #endif
        return AppStrings.text("intentDecisionInApp", defaultValue: "이 결정은 앱에서 확인하세요.")
    }
}

struct WaitingDecisionsIntent: AgentActionIntent {
    static let action = "decisions"
    static let title: LocalizedStringResource = "intentDecisionsTitle"
    static let description = IntentDescription("intentDecisionsDescription")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentDecisionType") var decision: DecisionEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[DecisionEntity]> & ProvidesDialog {
        guard let decision else {
            let cards = try await shortcuts.waitingDecisions()
            var lines = cards.map { "\($0.sourceLabel): \($0.title)" }
            if let missing = shortcuts.catchUp.partialErrorsNotice { lines.append(missing) }
            if lines.isEmpty { lines = [AppStrings.text("callActionNoDecisions", defaultValue: "기다리는 결정이 없습니다.")] }
            return .result(value: cards.map(DecisionEntity.init), dialog: "\(lines.joined(separator: "\n"))")
        }
        guard let card = try await shortcuts.publicDecision(decision.id) else {
            let text = await openDecision(decision.id, in: shortcuts)
            return .result(value: [decision], dialog: "\(text)")
        }
        let options = (card.question?.options ?? []).map { option in
            [option.label, option.detail].compactMap(\.self).joined(separator: ": ")
        }
        let text = ([card.title, card.summary] + options).filter { !$0.isEmpty }.joined(separator: "\n")
        return .result(value: [decision], dialog: "\(text)")
    }
}

struct AnswerDecisionIntent: AgentActionIntent {
    static let action = "choose_option"
    static let title: LocalizedStringResource = "intentAnswerDecisionTitle"
    static let description = IntentDescription("intentAnswerDecisionDescription")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentDecisionType") var decision: DecisionEntity
    @Parameter(title: "intentOptionsTitle", optionsProvider: DecisionOptionsProvider()) var options: [String]?

    static var parameterSummary: some ParameterSummary {
        Summary("intentAnswerDecisionSummary \(\.$decision) \(\.$options)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let card = try await shortcuts.publicDecision(decision.id), !card.optionLabels.isEmpty else {
            return .result(dialog: "\(await openDecision(decision.id, in: shortcuts))")
        }
        guard let ordinals = card.ordinals(labels: options ?? []) else {
            throw $options.needsValueError("intentChooseOptionPrompt")
        }
        return .result(dialog: "\(try result(of: await shortcuts.answer(card.notification, with: ordinals)))")
    }
}

struct SendOpinionIntent: AgentActionIntent {
    static let action = "send_opinion"
    static let title: LocalizedStringResource = "intentSendOpinionTitle"
    static let description = IntentDescription("intentSendOpinionDescription")
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentDecisionType") var decision: DecisionEntity
    @Parameter(title: "intentOpinionTitle", requestValueDialog: "intentOpinionPrompt") var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("intentSendOpinionSummary \(\.$text) \(\.$decision)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let card = try await shortcuts.publicDecision(decision.id) else {
            return .result(dialog: "\(await openDecision(decision.id, in: shortcuts))")
        }
        let reply = await shortcuts.reply(to: card.notification, action: Self.action, values: ["text": text])
        return .result(dialog: "\(try result(of: reply))")
    }
}

struct SendMessageIntent: AgentActionIntent {
    static let action = "send_message"
    static let title: LocalizedStringResource = "intentSendMessageTitle"
    static let description = IntentDescription("intentSendMessageDescription")

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentAgentType") var agent: AgentEntity
    @Parameter(title: "intentMessageTitle", requestValueDialog: "intentMessagePrompt") var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("intentSendMessageSummary \(\.$text) \(\.$agent)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "\(try result(of: await shortcuts.run(Self.action, ["to": agent.id, "text": text])))")
    }
}

struct LastAnswerIntent: AgentActionIntent {
    private struct Answer: Decodable {
        let answer: String?
    }

    static let action = "last_answer"
    static let title: LocalizedStringResource = "intentLastAnswerTitle"
    static let description = IntentDescription("intentLastAnswerDescription")

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentAgentType") var agent: AgentEntity

    static var parameterSummary: some ParameterSummary {
        Summary("intentLastAnswerSummary \(\.$agent)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let response = await shortcuts.run(Self.action, ["of": agent.id])
        let line = try result(of: response)
        let text = (try? JSONDecoder().decode(Answer.self, from: Data(line.utf8)))?.answer ?? line
        let spoken = ([text] + response.lines.dropFirst()).joined(separator: "\n")
        return .result(value: text, dialog: "\(spoken)")
    }
}

struct StopAgentIntent: AgentActionIntent {
    static let action = "stop_agent"
    static let title: LocalizedStringResource = "intentStopAgentTitle"
    static let description = IntentDescription("intentStopAgentDescription")

    @Dependency var shortcuts: AgentShortcuts
    @Parameter(title: "intentAgentType") var agent: AgentEntity

    static var parameterSummary: some ParameterSummary {
        Summary("intentStopAgentSummary \(\.$agent)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "\(try result(of: await shortcuts.run(Self.action, ["of": agent.id])))")
    }
}
