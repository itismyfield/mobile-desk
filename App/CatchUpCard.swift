import Foundation

enum AgentTaskStatus: String, Sendable, Codable, Equatable, CaseIterable {
    case inProgress
    case needsReply
    case stalled
    case completed
    case failed
    case skipped

    var localizedLabel: String {
        switch self {
        case .inProgress: AppStrings.text("catchUpStatusInProgress", defaultValue: "진행 중")
        case .needsReply: AppStrings.text("catchUpStatusNeedsReply", defaultValue: "답이 필요함")
        case .stalled: AppStrings.text("catchUpStatusStalled", defaultValue: "멈춤")
        case .completed: AppStrings.text("catchUpStatusCompleted", defaultValue: "끝남")
        case .failed: AppStrings.text("catchUpStatusFailed", defaultValue: "실패")
        case .skipped: AppStrings.text("catchUpStatusSkipped", defaultValue: "건너뜀")
        }
    }

    var englishLabel: String {
        switch self {
        case .inProgress: "In progress"
        case .needsReply: "Needs reply"
        case .stalled: "Stalled"
        case .completed: "Done"
        case .failed: "Failed"
        case .skipped: "Skipped"
        }
    }
}

enum CatchUpTriageState: String, Sendable, Codable, Equatable {
    case unread
    case acknowledged
    case snoozed
    case pendingSend
    case answered
    case awaitingAgentReply
    case agentReplyArrived
}

enum EvidenceStatus: String, Sendable, Codable, Equatable {
    case neutral
    case warning
    case pending
    case done
    case failed
}

struct CatchUpEvidenceItem: Identifiable, Sendable, Codable, Equatable {
    let id: String
    var title: String
    var subtitle: String?
    var metric: String?
    var status: EvidenceStatus

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        metric: String? = nil,
        status: EvidenceStatus = .neutral
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.metric = metric
        self.status = status
    }
}

struct CatchUpChoiceOption: Identifiable, Sendable, Codable, Equatable {
    let id: String
    let ordinal: Int
    let label: String
    let detail: String?
    let recommended: Bool
    let recommendationPercent: Int?

    init(
        id: String,
        ordinal: Int,
        label: String,
        detail: String? = nil,
        recommended: Bool = false,
        recommendationPercent: Int? = nil
    ) {
        self.id = id
        self.ordinal = ordinal
        self.label = label
        self.detail = detail
        self.recommended = recommended
        self.recommendationPercent = recommendationPercent
    }

    var isRecommended: Bool {
        recommended
    }

    var recommendationBadgeText: String {
        if let pct = recommendationPercent {
            return AppStrings.format("catchUpRecommendedPercentFormat", defaultValue: "추천 %lld%%", Int64(pct))
        }
        return AppStrings.text("catchUpRecommended", defaultValue: "추천")
    }
}

struct CatchUpQuestion: Sendable, Codable, Equatable {
    let prompt: String
    let options: [CatchUpChoiceOption]
    let multiple: Bool

    init(prompt: String, options: [CatchUpChoiceOption], multiple: Bool = false) {
        self.prompt = prompt
        self.options = options
        self.multiple = multiple
    }

    var recommendedOptions: [CatchUpChoiceOption] {
        options.filter(\.recommended)
    }

    var effectiveRecommendedOptions: [CatchUpChoiceOption] {
        let explicit = recommendedOptions
        if !explicit.isEmpty {
            return explicit
        }
        let positivePercent = options.filter { ($0.recommendationPercent ?? 0) > 0 }
        guard let maxPercent = positivePercent.compactMap(\.recommendationPercent).max() else {
            return []
        }
        let top = positivePercent.filter { $0.recommendationPercent == maxPercent }
        return top.count == 1 ? top : []
    }

    var primaryRecommendedOption: CatchUpChoiceOption? {
        let candidates = effectiveRecommendedOptions
        guard !candidates.isEmpty else { return nil }
        return candidates.enumerated().max { lhs, rhs in
            let lPct = lhs.element.recommendationPercent ?? -1
            let rPct = rhs.element.recommendationPercent ?? -1
            if lPct == rPct {
                return lhs.offset > rhs.offset
            }
            return lPct < rPct
        }?.element
    }

    func isEffectiveRecommended(_ option: CatchUpChoiceOption) -> Bool {
        effectiveRecommendedOptions.contains { $0.id == option.id }
    }

    var hasRecommendation: Bool {
        !effectiveRecommendedOptions.isEmpty
    }

    var allowsDecisionSwipe: Bool {
        hasRecommendation && !options.isEmpty
    }
}

typealias CatchUpSwipeDirection = KitSwipeDirection

enum CatchUpOverlayTint: String, Sendable, Codable, Equatable {
    case positive
    case caution
    case deferNeutral
}

enum CatchUpGestureCategory: String, Sendable, Codable, Equatable {
    case decision
    case buttonOnly
    case review
}

enum CatchUpSendFailureKind: String, Sendable, Codable, Equatable {
    case confirmedNotSent
    case uncertainDelivery
}

enum CatchUpSubmissionKind: Sendable, Codable, Equatable {
    case selection(ordinals: [Int], labels: [String])
    case rejectAllOpinion(text: String)
    case freeformReply(text: String)
    case retrySkipped
    case retryFailed
}

struct CatchUpSwipeAction: Sendable, Equatable {
    let direction: CatchUpSwipeDirection
    let badgeTitle: String
    let badgeDetail: String?
    let hintLabel: String
    let submission: CatchUpSubmissionKind?
    let triageResult: CatchUpTriageState
    let tint: CatchUpOverlayTint

    var isDecisionSubmission: Bool {
        submission != nil
    }

    var isRejectAction: Bool {
        guard let submission else { return false }
        switch submission {
        case .rejectAllOpinion:
            return true
        case .selection(let ordinals, _):
            return ordinals.isEmpty
        case .freeformReply, .retrySkipped, .retryFailed:
            return false
        }
    }

    var accessibilityHintText: String {
        switch direction {
        case .left: AppStrings.text("catchUpSwipeLeftHint", defaultValue: "왼쪽으로 밀어도 됩니다")
        case .up: AppStrings.text("catchUpSwipeUpHint", defaultValue: "위로 밀어도 됩니다")
        case .right: AppStrings.text("catchUpSwipeRightHint", defaultValue: "오른쪽으로 밀어도 됩니다")
        }
    }
}

struct CatchUpExchange: Identifiable, Sendable, Codable, Equatable {
    let id: String
    let idempotencyKey: String
    let userText: String
    var agentReply: String?
    var isSending: Bool
    var failureReason: String?
    var uncertainDelivery: Bool
    var decisionClosedElsewhere: Bool
    let keepsDecisionOpen: Bool
    let submission: CatchUpSubmissionKind?

    init(
        id: String,
        idempotencyKey: String? = nil,
        userText: String,
        agentReply: String? = nil,
        isSending: Bool = false,
        failureReason: String? = nil,
        uncertainDelivery: Bool = false,
        decisionClosedElsewhere: Bool = false,
        keepsDecisionOpen: Bool = false,
        submission: CatchUpSubmissionKind? = nil
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey ?? id
        self.userText = userText
        self.agentReply = agentReply
        self.isSending = isSending
        self.failureReason = failureReason
        self.uncertainDelivery = uncertainDelivery
        self.decisionClosedElsewhere = decisionClosedElsewhere
        self.keepsDecisionOpen = keepsDecisionOpen
        self.submission = submission
    }

    private enum CodingKeys: String, CodingKey {
        case id, idempotencyKey, userText, agentReply, isSending, failureReason,
             uncertainDelivery, decisionClosedElsewhere, keepsDecisionOpen, submission
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        idempotencyKey = try container.decode(String.self, forKey: .idempotencyKey)
        userText = try container.decode(String.self, forKey: .userText)
        agentReply = try container.decodeIfPresent(String.self, forKey: .agentReply)
        isSending = try container.decode(Bool.self, forKey: .isSending)
        failureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
        uncertainDelivery = try container.decode(Bool.self, forKey: .uncertainDelivery)
        decisionClosedElsewhere = try container.decodeIfPresent(Bool.self, forKey: .decisionClosedElsewhere) ?? false
        keepsDecisionOpen = try container.decode(Bool.self, forKey: .keepsDecisionOpen)
        submission = try container.decodeIfPresent(CatchUpSubmissionKind.self, forKey: .submission)
    }
}

struct CatchUpPendingOpinionRecord: Codable, Sendable, Equatable {
    let userText: String
    let baselineAgentReply: String?
    let idempotencyKey: String
}

struct CatchUpTriageSnapshot: Codable, Sendable, Equatable {
    var acknowledgedIDs: Set<String> = []
    var snoozedIDs: Set<String> = []
    var suppressedDecisionIDs: Set<String> = []
    var pendingOpinionCardIDs: Set<String> = []
    var pendingOpinions: [String: CatchUpPendingOpinionRecord] = [:]
}

final class CatchUpTriageStore: Sendable {
    private let fileURL: URL

    init(directory: URL? = nil, fileName: String = "catchup-triage.json") {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = support.appendingPathComponent("MobileDesk", isDirectory: true)
        }
        self.fileURL = dir.appendingPathComponent(fileName)
    }

    func load() -> CatchUpTriageSnapshot {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(CatchUpTriageSnapshot.self, from: data) else {
            return CatchUpTriageSnapshot()
        }
        return decoded
    }

    func save(_ snapshot: CatchUpTriageSnapshot) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: [.atomic])
        #endif
    }
}

struct CatchUpDispatchedSubmission: Sendable, Equatable {
    let entryID: String
    let cardID: String
    let exchangeID: String
    let idempotencyKey: String
    let previousTriage: CatchUpTriageState
    let submission: CatchUpSubmissionKind
    let checkBeforeRetry: Bool

    init(
        entryID: String,
        cardID: String,
        exchangeID: String,
        idempotencyKey: String,
        previousTriage: CatchUpTriageState,
        submission: CatchUpSubmissionKind,
        checkBeforeRetry: Bool = false
    ) {
        self.entryID = entryID
        self.cardID = cardID
        self.exchangeID = exchangeID
        self.idempotencyKey = idempotencyKey
        self.previousTriage = previousTriage
        self.submission = submission
        self.checkBeforeRetry = checkBeforeRetry
    }
}

enum CatchUpReplyPhase: Sendable, Codable, Equatable {
    case idle
    case sending(replyText: String)
    case delivered(replyText: String, resultSummary: String, keepsDecisionOpen: Bool)
    case failed(replyText: String, reason: String)

    var isSettled: Bool {
        if case .delivered(_, _, let keepsOpen) = self {
            return !keepsOpen
        }
        return false
    }

    var hasReplyContent: Bool {
        switch self {
        case .idle: false
        case .sending, .delivered, .failed: true
        }
    }
}

struct CatchUpCard: Identifiable, Sendable, Codable, Equatable {
    static var rejectAllDeliveredSummary: String {
        AppStrings.text("catchUpRejectAllDelivered", defaultValue: "거절했다고 전했습니다. 에이전트가 다시 정리합니다")
    }

    static var decisionClosedElsewhereMessage: String {
        AppStrings.text("catchUpDecisionClosedElsewhere", defaultValue: "이미 마감된 결정입니다")
    }

    let id: String
    var sourceLabel: String
    var agentID: String
    var title: String
    var summary: String
    var status: AgentTaskStatus
    var headlineMetric: String?
    var headlineBadge: String?
    var headlineBadgeStatus: EvidenceStatus
    var evidence: [CatchUpEvidenceItem]
    var skipReason: String?
    var failureReason: String?
    var question: CatchUpQuestion?
    var triage: CatchUpTriageState
    var replyPhase: CatchUpReplyPhase
    var exchanges: [CatchUpExchange]
    var suppressedDecisionLocally: Bool
    var failedDraftText: String?
    var createdAtLabel: String
    var decisionRequestID: String?
    var latestAgentReply: String?
    var threadID: String?
    var simulatedReplySummary: String?
    var simulatedReplyBadge: String?
    var simulatedFailureReason: String?

    init(
        id: String,
        sourceLabel: String,
        agentID: String,
        title: String,
        summary: String,
        status: AgentTaskStatus,
        headlineMetric: String? = nil,
        headlineBadge: String? = nil,
        headlineBadgeStatus: EvidenceStatus = .neutral,
        evidence: [CatchUpEvidenceItem] = [],
        skipReason: String? = nil,
        failureReason: String? = nil,
        question: CatchUpQuestion? = nil,
        triage: CatchUpTriageState = .unread,
        replyPhase: CatchUpReplyPhase = .idle,
        exchanges: [CatchUpExchange] = [],
        suppressedDecisionLocally: Bool = false,
        failedDraftText: String? = nil,
        createdAtLabel: String = "",
        decisionRequestID: String? = nil,
        latestAgentReply: String? = nil,
        threadID: String? = nil,
        simulatedReplySummary: String? = nil,
        simulatedReplyBadge: String? = nil,
        simulatedFailureReason: String? = nil
    ) {
        self.id = id
        self.sourceLabel = sourceLabel
        self.agentID = agentID
        self.title = title
        self.summary = summary
        self.status = status
        self.headlineMetric = headlineMetric
        self.headlineBadge = headlineBadge
        self.headlineBadgeStatus = headlineBadgeStatus
        self.evidence = evidence
        self.skipReason = skipReason
        self.failureReason = failureReason
        self.question = question
        self.triage = triage
        self.replyPhase = replyPhase
        self.exchanges = exchanges
        self.suppressedDecisionLocally = suppressedDecisionLocally
        self.failedDraftText = failedDraftText
        self.createdAtLabel = createdAtLabel
        self.decisionRequestID = decisionRequestID
        self.latestAgentReply = latestAgentReply
        self.threadID = threadID
        self.simulatedReplySummary = simulatedReplySummary
        self.simulatedReplyBadge = simulatedReplyBadge
        self.simulatedFailureReason = simulatedFailureReason
    }

    var isDecisionCard: Bool {
        decisionRequestID != nil || id.hasPrefix("decision:")
    }

    var bridgeTargetID: String {
        if let decisionRequestID, !decisionRequestID.isEmpty {
            return "decision:\(decisionRequestID)"
        }
        return id
    }

    static func fromBridgeItem(
        _ item: CatchUpItem,
        agentName: String? = nil,
        now: Date = Date(),
        timeZone: TimeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
    ) -> CatchUpCard {
        let status: AgentTaskStatus
        let badge: String
        let badgeStatus: EvidenceStatus
        let evidenceStatus: EvidenceStatus
        switch item.kind {
        case .needsReply:
            status = .needsReply
            badge = item.multiple
                ? AppStrings.text("catchUpBadgeMultiSelect", defaultValue: "복수 선택")
                : AppStrings.text("catchUpBadgeAwaitingReply", defaultValue: "답변 대기")
            badgeStatus = .pending
            evidenceStatus = .neutral
        case .completed:
            status = .completed
            badge = AppStrings.text("catchUpStatusCompleted", defaultValue: "끝남")
            badgeStatus = .done
            evidenceStatus = .done
        case .failed:
            status = .failed
            badge = AppStrings.text("catchUpStatusFailed", defaultValue: "실패")
            badgeStatus = .failed
            evidenceStatus = .failed
        case .stalled, .skipped:
            status = item.kind == .stalled ? .stalled : .skipped
            badge = status.localizedLabel
            badgeStatus = .warning
            evidenceStatus = .warning
        }

        let mappedEvidence: [CatchUpEvidenceItem] = item.evidence.enumerated().map { idx, line in
            CatchUpEvidenceItem(
                id: "\(item.id)-ev-\(idx)",
                title: line,
                status: evidenceStatus
            )
        }

        let mappedQuestion: CatchUpQuestion?
        if item.kind == .needsReply {
            let mappedOptions = item.options.map { opt in
                CatchUpChoiceOption(
                    id: "\(item.id)-opt-\(opt.ordinal)",
                    ordinal: opt.ordinal,
                    label: opt.label,
                    detail: opt.detail,
                    recommended: opt.recommended,
                    recommendationPercent: opt.recommendationPercent
                )
            }
            mappedQuestion = CatchUpQuestion(
                prompt: "",
                options: mappedOptions,
                multiple: item.multiple
            )
        } else {
            mappedQuestion = nil
        }

        let trimmedName = agentName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedSource = trimmedName.isEmpty ? item.agentID : trimmedName
        let trimmedSummary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let skipReason = item.kind == .skipped ? (trimmedSummary.isEmpty ? item.evidence.first : trimmedSummary) : nil
        let failureReason = item.kind == .failed ? (trimmedSummary.isEmpty ? item.evidence.first : trimmedSummary) : nil
        let metric = (item.kind == .needsReply && !item.options.isEmpty)
            ? AppStrings.format("catchUpOptionCountFormat", defaultValue: "%lld개 선택지", Int64(item.options.count))
            : nil

        return CatchUpCard(
            id: item.id,
            sourceLabel: resolvedSource,
            agentID: item.agentID,
            title: item.title.isEmpty
                ? AppStrings.text("autoEditorTitle", defaultValue: "자동 작업")
                : item.title,
            summary: item.summary,
            status: status,
            headlineMetric: metric,
            headlineBadge: badge,
            headlineBadgeStatus: badgeStatus,
            evidence: mappedEvidence,
            skipReason: skipReason,
            failureReason: failureReason,
            question: mappedQuestion,
            triage: .unread,
            replyPhase: .idle,
            exchanges: [],
            suppressedDecisionLocally: false,
            failedDraftText: nil,
            createdAtLabel: formatTimestamp(item.createdAt, now: now, timeZone: timeZone),
            decisionRequestID: item.decisionRequestID,
            latestAgentReply: item.latestAgentReply,
            threadID: item.threadID
        )
    }

    static func formatTimestamp(
        _ raw: String,
        now: Date = Date(),
        timeZone: TimeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: trimmed) ?? standard.date(from: trimmed) else {
            return trimmed
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.month, .day, .hour, .minute], from: date)
        let hh = String(format: "%02d", comps.hour ?? 0)
        let mm = String(format: "%02d", comps.minute ?? 0)
        if cal.isDate(date, inSameDayAs: now) {
            return AppStrings.format("catchUpTimeTodayFormat", defaultValue: "오늘 %@:%@", hh, mm)
        }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) {
            return AppStrings.format("catchUpTimeYesterdayFormat", defaultValue: "어제 %@:%@", hh, mm)
        }
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return AppStrings.format(
            "catchUpTimeMonthDayFormat",
            defaultValue: "%1$lld월 %2$lld일 %3$@:%4$@",
            Int64(month),
            Int64(day),
            hh,
            mm
        )
    }

    var hasConversationContent: Bool {
        !exchanges.isEmpty || replyPhase.hasReplyContent
    }

    var latestReturnedAgentExchange: CatchUpExchange? {
        guard triage == .agentReplyArrived else { return nil }
        return exchanges.last { ($0.agentReply?.isEmpty == false) && $0.keepsDecisionOpen }
    }

    func matchingUncertainExchange(for submission: CatchUpSubmissionKind) -> CatchUpExchange? {
        guard let last = exchanges.last,
              last.uncertainDelivery,
              last.failureReason != nil else {
            return nil
        }
        if last.submission == submission {
            return last
        }
        if case .rejectAllOpinion = last.submission,
           case .rejectAllOpinion = submission {
            return last
        }
        if last.submission == nil,
           case .freeformReply(let text) = submission,
           last.keepsDecisionOpen,
           last.userText.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) {
            return last
        }
        return nil
    }

    var isDecisionSubmissionInFlight: Bool {
        if case .sending = replyPhase {
            if let last = exchanges.last, last.keepsDecisionOpen {
                return false
            }
            return true
        }
        return false
    }

    var isUnansweredQuestion: Bool {
        guard status == .needsReply else { return false }
        if suppressedDecisionLocally {
            return false
        }
        if triage == .answered || triage == .pendingSend {
            return false
        }
        if isDecisionSubmissionInFlight {
            return false
        }
        return !replyPhase.isSettled
    }

    var needsAttentionInBundle: Bool {
        if suppressedDecisionLocally {
            return false
        }
        switch triage {
        case .unread, .snoozed, .agentReplyArrived:
            return true
        case .awaitingAgentReply:
            return false
        case .acknowledged, .answered, .pendingSend:
            return isUnansweredQuestion
        }
    }

    var swipeGestureCategory: CatchUpGestureCategory {
        if status == .needsReply && !isDecisionSubmissionInFlight && !replyPhase.isSettled {
            if question?.allowsDecisionSwipe == true {
                return .decision
            }
            return .buttonOnly
        }
        return .review
    }

    func swipeAction(for direction: CatchUpSwipeDirection) -> CatchUpSwipeAction? {
        if isUnansweredQuestion, let question {
            switch direction {
            case .up:
                return CatchUpSwipeAction(
                    direction: .up,
                    badgeTitle: AppStrings.text("catchUpActionDeferTitle", defaultValue: "나중에 보기"),
                    badgeDetail: AppStrings.text("catchUpActionDeferDetail", defaultValue: "답하지 않고 보류"),
                    hintLabel: AppStrings.text("catchUpActionDeferHint", defaultValue: "나중에"),
                    submission: nil,
                    triageResult: .snoozed,
                    tint: .deferNeutral
                )
            case .right:
                guard question.allowsDecisionSwipe else { return nil }
                if question.multiple {
                    let recs = question.effectiveRecommendedOptions
                    let title = recs.count == 1
                        ? AppStrings.format("catchUpActionRecommendedSingleFormat", defaultValue: "추천대로 · %@", recs[0].label)
                        : AppStrings.format("catchUpActionRecommendedMultiFormat", defaultValue: "추천 %lld개 선택", Int64(recs.count))
                    let detail = recs.count > 1 ? recs.map(\.label).joined(separator: ", ") : nil
                    let hint = recs.count == 1
                        ? recs[0].label
                        : AppStrings.text("catchUpActionRecommendedHint", defaultValue: "추천대로")
                    return CatchUpSwipeAction(
                        direction: .right,
                        badgeTitle: title,
                        badgeDetail: detail,
                        hintLabel: hint,
                        submission: .selection(ordinals: recs.map(\.ordinal), labels: recs.map(\.label)),
                        triageResult: .pendingSend,
                        tint: .positive
                    )
                }
                guard let rec = question.primaryRecommendedOption else { return nil }
                let detail = rec.recommendationPercent.map {
                    AppStrings.format("catchUpRecommendedPercentFormat", defaultValue: "추천 %lld%%", Int64($0))
                }
                return CatchUpSwipeAction(
                    direction: .right,
                    badgeTitle: AppStrings.format("catchUpActionRecommendedSingleFormat", defaultValue: "추천대로 · %@", rec.label),
                    badgeDetail: detail,
                    hintLabel: rec.label,
                    submission: .selection(ordinals: [rec.ordinal], labels: [rec.label]),
                    triageResult: .pendingSend,
                    tint: .positive
                )
            case .left:
                guard question.allowsDecisionSwipe else { return nil }
                if question.multiple {
                    let noneLabel = AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
                    return CatchUpSwipeAction(
                        direction: .left,
                        badgeTitle: noneLabel,
                        badgeDetail: nil,
                        hintLabel: noneLabel,
                        submission: .selection(ordinals: [], labels: []),
                        triageResult: .pendingSend,
                        tint: .caution
                    )
                }
                if question.options.count == 2,
                   let rec = question.primaryRecommendedOption,
                   let other = question.options.first(where: { $0.id != rec.id }) {
                    return CatchUpSwipeAction(
                        direction: .left,
                        badgeTitle: other.label,
                        badgeDetail: AppStrings.text("catchUpActionOtherOption", defaultValue: "다른 선택지"),
                        hintLabel: other.label,
                        submission: .selection(ordinals: [other.ordinal], labels: [other.label]),
                        triageResult: .pendingSend,
                        tint: .caution
                    )
                }
                if question.options.count >= 3 {
                    let rejectLabel = AppStrings.text("catchUpActionRejectAll", defaultValue: "모두 거절")
                    return CatchUpSwipeAction(
                        direction: .left,
                        badgeTitle: rejectLabel,
                        badgeDetail: AppStrings.text("catchUpActionRejectAllDetail", defaultValue: "의견만 보내고 결정은 남겨 둠"),
                        hintLabel: rejectLabel,
                        submission: .rejectAllOpinion(text: rejectLabel),
                        triageResult: .pendingSend,
                        tint: .caution
                    )
                }
                return nil
            }
        }

        switch direction {
        case .right:
            let ackLabel = AppStrings.text("catchUpActionAcknowledge", defaultValue: "확인함")
            return CatchUpSwipeAction(
                direction: .right,
                badgeTitle: ackLabel,
                badgeDetail: nil,
                hintLabel: ackLabel,
                submission: nil,
                triageResult: .acknowledged,
                tint: .positive
            )
        case .left:
            let deferLabel = AppStrings.text("catchUpActionDeferTitle", defaultValue: "나중에 보기")
            return CatchUpSwipeAction(
                direction: .left,
                badgeTitle: deferLabel,
                badgeDetail: nil,
                hintLabel: deferLabel,
                submission: nil,
                triageResult: .snoozed,
                tint: .caution
            )
        case .up:
            return nil
        }
    }
}

struct CatchUpPendingUndo: Identifiable, Sendable, Equatable {
    var window: UUID?
    let id: String
    let cardID: String
    let previousTriage: CatchUpTriageState
    let action: CatchUpSwipeAction?
    let isOpinionAdvance: Bool
    let createdAt: Date
    let dispatchAt: Date?
    var dispatched: Bool

    var isDecisionGraceWindow: Bool {
        dispatchAt != nil && !dispatched
    }

    func remainingFraction(at now: Date, graceInterval: TimeInterval) -> Double {
        guard let dispatchAt, !dispatched, graceInterval > 0 else { return 0 }
        let remaining = dispatchAt.timeIntervalSince(now)
        return max(0, min(1, remaining / graceInterval))
    }
}

struct CatchUpDeckSummary: Sendable, Equatable {
    let snoozedCount: Int
    let unansweredReplyCount: Int
    let awaitingAgentReplyCount: Int
    let arrivedAgentReplyCount: Int
    let totalRemainingCount: Int

    var isAllClear: Bool {
        totalRemainingCount == 0 && awaitingAgentReplyCount == 0 && arrivedAgentReplyCount == 0
    }

    var headlineText: String {
        if isAllClear {
            return AppStrings.text("catchUpSummaryAllClear", defaultValue: "모두 확인했습니다")
        }
        var parts: [String] = []
        if arrivedAgentReplyCount > 0 {
            parts.append(AppStrings.format("catchUpCountNewReplyFormat", defaultValue: "새 답 %lld개", Int64(arrivedAgentReplyCount)))
        }
        if awaitingAgentReplyCount > 0 {
            parts.append(AppStrings.format("catchUpCountAwaitingFormat", defaultValue: "답 기다리는 중 %lld개", Int64(awaitingAgentReplyCount)))
        }
        if snoozedCount > 0 {
            parts.append(AppStrings.format("catchUpCountSnoozedFormat", defaultValue: "나중에 볼 것 %lld개", Int64(snoozedCount)))
        }
        if unansweredReplyCount > 0 {
            parts.append(AppStrings.format("catchUpCountUnansweredFormat", defaultValue: "답할 것 %lld개", Int64(unansweredReplyCount)))
        }
        if parts.isEmpty {
            return AppStrings.format("catchUpCountRemainingFormat", defaultValue: "남은 소식 %lld개", Int64(totalRemainingCount))
        }
        return parts.joined(separator: " · ")
    }
}

struct CatchUpProgressDot: Identifiable, Sendable, Equatable {
    let index: Int
    let cardID: String?
    let triage: CatchUpTriageState
    let isCurrent: Bool

    var id: Int { index }
}

struct CatchUpPassStep: Sendable, Equatable {
    let cardID: String
    var triage: CatchUpTriageState
}

struct CatchUpDeck: Sendable, Equatable {
    var activeOrder: [String]
    var completedPassSteps: [CatchUpPassStep] = []
    var isPresented = false
    var requestedDecisionID: String?
    var blockedSwipeNotice: String?
    var shakeTrigger = 0
    var slideAsideOffset: CGSize = .zero

    init(_ order: [String]) {
        activeOrder = order
    }

    var progressTotal: Int { completedPassSteps.count + activeOrder.count }

    var progressCurrentPosition: Int {
        completedPassSteps.count + (activeOrder.isEmpty ? 0 : 1)
    }

    mutating func complete(_ id: String, as triage: CatchUpTriageState) {
        guard let index = activeOrder.firstIndex(of: id) else { return }
        activeOrder.remove(at: index)
        completedPassSteps.append(CatchUpPassStep(cardID: id, triage: triage))
    }

    mutating func bringToFront(_ cardID: String) {
        activeOrder.removeAll { $0 == cardID }
        activeOrder.insert(cardID, at: 0)
    }

    mutating func restore(_ id: String, undo: Bool) {
        if !activeOrder.contains(id) {
            if (undo || activeOrder.isEmpty), let index = completedPassSteps.lastIndex(where: { $0.cardID == id }) {
                completedPassSteps.remove(at: index)
            }
        } else if !undo {
            return
        }
        bringToFront(id)
    }

    mutating func appendIfMissing(_ id: String) {
        guard !activeOrder.contains(id) else { return }
        activeOrder.append(id)
    }
}

struct CatchUpDeckEngine: Sendable, Equatable {
    static let defaultGraceInterval: TimeInterval = 3.5

    static let initialWindow = UUID()
    private(set) var decks: [UUID: CatchUpDeck]
    var cards: [CatchUpCard]
    var undoStack: [CatchUpPendingUndo]
    var acknowledgedIDs: Set<String>
    var snoozedIDs: Set<String>
    var suppressedDecisionIDs: Set<String>
    var pendingOpinions: [String: CatchUpPendingOpinionRecord]
    var graceInterval: TimeInterval

    init(
        cards: [CatchUpCard],
        graceInterval: TimeInterval = CatchUpDeckEngine.defaultGraceInterval,
        triageSnapshot: CatchUpTriageSnapshot? = nil
    ) {
        self.cards = cards
        let initialQueue = Self.orderedQueueIDs(from: cards)
        self.decks = [Self.initialWindow: CatchUpDeck(initialQueue)]
        self.undoStack = []
        self.acknowledgedIDs = Set(cards.filter { $0.triage == .acknowledged }.map(\.id))
        self.snoozedIDs = Set(cards.filter { $0.triage == .snoozed }.map(\.id))
        self.suppressedDecisionIDs = Set(cards.filter(\.suppressedDecisionLocally).map(\.id))
        self.pendingOpinions = [:]
        self.graceInterval = graceInterval
        if let triageSnapshot {
            applyTriageSnapshot(triageSnapshot)
        }
    }

    func triageSnapshot() -> CatchUpTriageSnapshot {
        CatchUpTriageSnapshot(
            acknowledgedIDs: acknowledgedIDs,
            snoozedIDs: snoozedIDs,
            suppressedDecisionIDs: suppressedDecisionIDs,
            pendingOpinionCardIDs: Set(pendingOpinions.keys),
            pendingOpinions: pendingOpinions
        )
    }

    mutating func applyTriageSnapshot(_ snapshot: CatchUpTriageSnapshot) {
        acknowledgedIDs.formUnion(snapshot.acknowledgedIDs)
        snoozedIDs.formUnion(snapshot.snoozedIDs)
        suppressedDecisionIDs.formUnion(snapshot.suppressedDecisionIDs)
        for (cardID, record) in snapshot.pendingOpinions {
            pendingOpinions[cardID] = record
        }
        for cardID in snapshot.pendingOpinionCardIDs where pendingOpinions[cardID] == nil {
            pendingOpinions[cardID] = CatchUpPendingOpinionRecord(
                userText: "",
                baselineAgentReply: nil,
                idempotencyKey: "pending-\(cardID)"
            )
        }
    }

    static func orderedQueueIDs(from cards: [CatchUpCard]) -> [String] {
        let attention = cards.filter(\.needsAttentionInBundle)
        let replyCards = attention.filter { $0.isUnansweredQuestion && $0.triage != .agentReplyArrived }
        let reviewCards = attention.filter { !$0.isUnansweredQuestion && $0.triage != .agentReplyArrived }
        let returnedCards = attention.filter { $0.triage == .agentReplyArrived }
        return (replyCards + reviewCards + returnedCards).map(\.id)
    }

    static func didGestureCategoryChange(from previous: CatchUpCard?, to current: CatchUpCard?) -> Bool {
        guard let previous, let current, previous.id != current.id else { return false }
        return previous.swipeGestureCategory != current.swipeGestureCategory
    }

    subscript(window: UUID) -> CatchUpDeck {
        get { decks[window] ?? CatchUpDeck([]) }
        set { decks[window] = newValue }
    }

    mutating func register(_ window: UUID, keeping windows: Set<UUID>) {
        if !windows.contains(Self.initialWindow), let first = decks.removeValue(forKey: Self.initialWindow) {
            decks[window] = first
            for index in undoStack.indices where undoStack[index].window == Self.initialWindow {
                undoStack[index].window = window
            }
        } else if decks[window] == nil {
            decks[window] = CatchUpDeck(Self.orderedQueueIDs(from: cards))
        }
        decks = decks.filter { windows.contains($0.key) }
        undoStack.removeAll { entry in
            guard let owner = entry.window else { return false }
            return !windows.contains(owner) && entry.dispatchAt == nil
        }
    }

    func card(at position: Int = 0, in window: UUID) -> CatchUpCard? {
        guard let order = decks[window]?.activeOrder, order.indices.contains(position) else { return nil }
        return card(for: order[position])
    }

    func progressDots(in window: UUID) -> [CatchUpProgressDot] {
        let deck = self[window]
        guard !deck.activeOrder.isEmpty else { return [] }
        var dots: [CatchUpProgressDot] = []
        dots.reserveCapacity(deck.progressTotal)
        for step in deck.completedPassSteps {
            dots.append(CatchUpProgressDot(index: dots.count, cardID: step.cardID, triage: step.triage, isCurrent: false))
        }
        for (offset, id) in deck.activeOrder.enumerated() {
            let triage = card(for: id)?.triage ?? .unread
            dots.append(CatchUpProgressDot(index: dots.count, cardID: id, triage: triage, isCurrent: offset == 0))
        }
        return dots
    }

    private mutating func removeFromQueues(_ id: String, advancing window: UUID?) {
        for key in decks.keys {
            if key == window, let card = card(for: id) {
                decks[key]?.complete(id, as: card.triage)
            } else if self[key].activeOrder.first != id || (!self[key].isPresented && window != nil) {
                decks[key]?.activeOrder.removeAll { $0 == id }
            }
        }
    }

    private mutating func restore(_ id: String, in window: UUID?, undo: Bool = false) {
        for key in decks.keys {
            if key == window || window == nil {
                decks[key]?.restore(id, undo: undo)
            } else if card(for: id)?.needsAttentionInBundle == true,
                      !undoStack.contains(where: { $0.window == key && $0.cardID == id && $0.action?.triageResult == .snoozed }) {
                decks[key]?.appendIfMissing(id)
            }
        }
    }

    func card(for id: String) -> CatchUpCard? {
        cards.first { $0.id == id }
    }

    func isSuppressedDecision(_ cardID: String) -> Bool {
        suppressedDecisionIDs.contains(cardID)
    }

    var unseenCount: Int {
        cards.filter(\.needsAttentionInBundle).count
    }

    var awaitingAgentReplyCount: Int {
        cards.filter { $0.triage == .awaitingAgentReply && !$0.suppressedDecisionLocally }.count
    }

    var arrivedAgentReplyCount: Int {
        cards.filter { $0.triage == .agentReplyArrived && !$0.suppressedDecisionLocally }.count
    }

    var showsBundleBanner: Bool {
        unseenCount > 0 || awaitingAgentReplyCount > 0
    }

    var summary: CatchUpDeckSummary {
        let arrived = arrivedAgentReplyCount
        let awaiting = awaitingAgentReplyCount
        let snoozedOnly = cards.filter { $0.triage == .snoozed && !$0.isUnansweredQuestion && !$0.suppressedDecisionLocally }.count
        let unanswered = cards.filter {
            $0.isUnansweredQuestion && $0.triage != .awaitingAgentReply && $0.triage != .agentReplyArrived
        }.count
        let total = cards.filter(\.needsAttentionInBundle).count
        return CatchUpDeckSummary(
            snoozedCount: snoozedOnly,
            unansweredReplyCount: unanswered,
            awaitingAgentReplyCount: awaiting,
            arrivedAgentReplyCount: arrived,
            totalRemainingCount: total
        )
    }

    var bundleHeadline: String {
        if arrivedAgentReplyCount > 0 && cards.filter({ $0.triage == .unread && !$0.suppressedDecisionLocally }).isEmpty {
            return summary.headlineText
        }
        let untouched = cards.filter { $0.triage == .unread && !$0.suppressedDecisionLocally }.count
        if untouched > 0 {
            return AppStrings.format("catchUpBundleHeadlineFormat", defaultValue: "자리를 비운 동안 · 소식 %lld개", Int64(unseenCount))
        }
        return summary.headlineText
    }

    var bundleSubtitle: String {
        let remainingCards = cards.filter(\.needsAttentionInBundle)
        let arrivedCount = arrivedAgentReplyCount
        let awaitingCount = awaitingAgentReplyCount
        let replyCount = remainingCards.filter { $0.isUnansweredQuestion && $0.triage != .agentReplyArrived }.count
        let doneCount = remainingCards.filter { $0.status == .completed && $0.triage != .agentReplyArrived }.count
        let stalledCount = remainingCards.filter { $0.status == .stalled && $0.triage != .agentReplyArrived }.count
        let skippedCount = remainingCards.filter { $0.status == .skipped && $0.triage != .agentReplyArrived }.count
        var parts: [String] = []
        if arrivedCount > 0 {
            parts.append(AppStrings.format("catchUpCountNewReplyFormat", defaultValue: "새 답 %lld개", Int64(arrivedCount)))
        }
        if awaitingCount > 0 {
            parts.append(AppStrings.format("catchUpCountAwaitingFormat", defaultValue: "답 기다리는 중 %lld개", Int64(awaitingCount)))
        }
        if replyCount > 0 {
            parts.append(AppStrings.format("catchUpCountUnansweredFormat", defaultValue: "답할 것 %lld개", Int64(replyCount)))
        }
        if doneCount > 0 {
            parts.append(AppStrings.format("catchUpCountDoneFormat", defaultValue: "끝낸 것 %lld개", Int64(doneCount)))
        }
        if stalledCount > 0 {
            parts.append(AppStrings.format("catchUpCountStalledFormat", defaultValue: "멈춤 %lld개", Int64(stalledCount)))
        }
        if skippedCount > 0 {
            parts.append(AppStrings.format("catchUpCountSkippedFormat", defaultValue: "건너뛴 것 %lld개", Int64(skippedCount)))
        }
        if parts.isEmpty {
            return remainingCards.first?.title ?? ""
        }
        return parts.joined(separator: " · ")
    }

    var activePendingDispatch: CatchUpPendingUndo? {
        undoStack.last { $0.isDecisionGraceWindow }
    }

    func activePendingDispatch(in window: UUID) -> CatchUpPendingUndo? {
        undoStack.last { $0.window == window && $0.isDecisionGraceWindow }
    }

    func canUndo(at now: Date, in window: UUID) -> Bool {
        undoStack.contains { entry in
            guard entry.window == window, !entry.dispatched else { return false }
            if let dispatchAt = entry.dispatchAt, now >= dispatchAt {
                return false
            }
            return true
        }
    }

    @discardableResult
    mutating func swipeCurrentCard(
        _ direction: CatchUpSwipeDirection,
        in window: UUID,
        now: Date
    ) -> CatchUpSwipeAction? {
        flushExpiredDispatches(now: now)
        guard let id = self[window].activeOrder.first,
              let index = cards.firstIndex(where: { $0.id == id }) else { return nil }
        let current = cards[index]
        guard let action = current.swipeAction(for: direction) else {
            return nil
        }
        if current.triage == .pendingSend {
            decks[window]?.complete(id, as: .pendingSend)
            return action
        }
        let previousTriage: CatchUpTriageState
        if action.triageResult == .snoozed {
            previousTriage = undoStack.first {
                $0.cardID == id && $0.window != window && $0.action?.triageResult == .snoozed
            }?.previousTriage ?? current.triage
        } else {
            undoStack.removeAll { $0.cardID == id && $0.window != window && !$0.dispatched }
            previousTriage = current.triage
        }
        cards[index].triage = action.triageResult
        if action.triageResult == .acknowledged {
            acknowledgedIDs.insert(id)
            snoozedIDs.remove(id)
        } else if action.triageResult == .snoozed {
            snoozedIDs.insert(id)
            acknowledgedIDs.remove(id)
        }
        if cards[index].needsAttentionInBundle {
            decks[window]?.complete(id, as: action.triageResult)
        } else {
            removeFromQueues(id, advancing: window)
        }

        let dispatchAt = action.isDecisionSubmission ? now.addingTimeInterval(graceInterval) : nil
        let entry = CatchUpPendingUndo(
            window: window,
            id: "\(id)-\(undoStack.count)-\(Int(now.timeIntervalSince1970 * 1000))",
            cardID: id,
            previousTriage: previousTriage,
            action: action,
            isOpinionAdvance: false,
            createdAt: now,
            dispatchAt: dispatchAt,
            dispatched: false
        )
        undoStack.append(entry)
        return action
    }

    @discardableResult
    mutating func advanceAfterOpinionSent(
        cardID: String,
        in window: UUID?,
        now: Date
    ) -> Bool {
        flushExpiredDispatches(now: now)
        guard let index = cards.firstIndex(where: { $0.id == cardID }) else { return false }
        let previousTriage = cards[index].triage
        cards[index].triage = .awaitingAgentReply
        cards[index].failedDraftText = nil
        acknowledgedIDs.remove(cardID)
        snoozedIDs.remove(cardID)
        let lastExchange = cards[index].exchanges.last
        pendingOpinions[cardID] = CatchUpPendingOpinionRecord(
            userText: lastExchange?.userText ?? "",
            baselineAgentReply: cards[index].latestAgentReply,
            idempotencyKey: lastExchange?.idempotencyKey ?? "opinion-\(cardID)"
        )
        if let window {
            removeFromQueues(cardID, advancing: window)
        } else {
            for key in decks.keys { decks[key]?.complete(cardID, as: .awaitingAgentReply) }
        }

        let entry = CatchUpPendingUndo(
            window: window,
            id: "opinion-\(cardID)-\(undoStack.count)-\(Int(now.timeIntervalSince1970 * 1000))",
            cardID: cardID,
            previousTriage: previousTriage,
            action: nil,
            isOpinionAdvance: true,
            createdAt: now,
            dispatchAt: nil,
            dispatched: false
        )
        undoStack.append(entry)
        return true
    }

    mutating func deliverOpinionAgentReply(
        cardID: String,
        exchangeID: String? = nil,
        replyText: String,
        updatedEvidence: [CatchUpEvidenceItem]? = nil
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let userText: String
        if let idx = resolvedExIndex {
            userText = card.exchanges[idx].userText
            card.exchanges[idx].agentReply = replyText
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = nil
            card.exchanges[idx].uncertainDelivery = false
        } else {
            userText = ""
        }
        card.replyPhase = .delivered(
            replyText: userText,
            resultSummary: replyText,
            keepsDecisionOpen: true
        )
        if let updatedEvidence {
            card.evidence = updatedEvidence
        }
        card.triage = .agentReplyArrived
        card.latestAgentReply = replyText
        card.failedDraftText = nil
        cards[cardIndex] = card

        pendingOpinions.removeValue(forKey: cardID)
        snoozedIDs.remove(cardID)
        acknowledgedIDs.remove(cardID)
        undoStack.removeAll { $0.cardID == cardID && $0.isOpinionAdvance }

        for key in decks.keys where !self[key].activeOrder.isEmpty {
            decks[key]?.appendIfMissing(cardID)
        }
    }

    mutating func failOpinionSend(
        cardID: String,
        exchangeID: String? = nil,
        reason: String,
        uncertainDelivery: Bool = false
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let preservedText: String
        if let idx = resolvedExIndex {
            preservedText = card.exchanges[idx].userText
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = reason
            card.exchanges[idx].uncertainDelivery = uncertainDelivery
        } else {
            switch card.replyPhase {
            case .sending(let text), .failed(let text, _), .delivered(let text, _, _):
                preservedText = text
            case .idle:
                preservedText = ""
            }
        }
        let advance = undoStack.last { $0.cardID == cardID && $0.isOpinionAdvance }
        let restoredTriage = advance?.previousTriage ?? .unread
        undoStack.removeAll { $0.cardID == cardID && $0.isOpinionAdvance }
        pendingOpinions.removeValue(forKey: cardID)

        card.triage = restoredTriage
        if restoredTriage == .snoozed {
            snoozedIDs.insert(cardID)
        }
        card.replyPhase = .failed(replyText: preservedText, reason: reason)
        if card.status != .failed {
            card.failureReason = reason
        }
        card.failedDraftText = preservedText
        cards[cardIndex] = card

        restore(cardID, in: advance?.window)
    }

    @discardableResult
    mutating func flushExpiredDispatches(now: Date) -> [CatchUpDispatchedSubmission] {
        var flushed: [CatchUpDispatchedSubmission] = []
        for idx in undoStack.indices {
            guard !undoStack[idx].dispatched,
                  let dispatchAt = undoStack[idx].dispatchAt,
                  now >= dispatchAt else { continue }
            undoStack[idx].dispatched = true
            let entry = undoStack[idx]
            if let dispatch = beginDispatchedSubmission(for: entry) {
                flushed.append(dispatch)
            }
        }
        return flushed
    }

    private mutating func beginDispatchedSubmission(for entry: CatchUpPendingUndo) -> CatchUpDispatchedSubmission? {
        guard let cardIndex = cards.firstIndex(where: { $0.id == entry.cardID }),
              let submission = entry.action?.submission else { return nil }
        let userText: String
        let keepsOpen: Bool
        switch submission {
        case .selection(_, let labels):
            userText = labels.isEmpty
                ? AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
                : labels.joined(separator: ", ")
            keepsOpen = false
        case .rejectAllOpinion(let text):
            userText = text
            keepsOpen = true
        case .freeformReply(let text):
            userText = text
            keepsOpen = true
        case .retrySkipped, .retryFailed:
            userText = AppStrings.text("catchUpRetryRequestText", defaultValue: "다시 해 줘")
            keepsOpen = false
        }
        if let uncertain = cards[cardIndex].matchingUncertainExchange(for: submission),
           let lastIdx = cards[cardIndex].exchanges.indices.last,
           cards[cardIndex].exchanges[lastIdx].id == uncertain.id {
            cards[cardIndex].exchanges[lastIdx].isSending = true
            cards[cardIndex].exchanges[lastIdx].failureReason = nil
            cards[cardIndex].exchanges[lastIdx].uncertainDelivery = false
            cards[cardIndex].replyPhase = .sending(replyText: userText)
            cards[cardIndex].triage = .pendingSend
            return CatchUpDispatchedSubmission(
                entryID: entry.id,
                cardID: entry.cardID,
                exchangeID: uncertain.id,
                idempotencyKey: uncertain.idempotencyKey,
                previousTriage: entry.previousTriage,
                submission: submission,
                checkBeforeRetry: true
            )
        }
        let exchangeID = "dispatch-\(entry.cardID)-\(cards[cardIndex].exchanges.count)"
        let idempotencyKey = UUID().uuidString.lowercased()
        cards[cardIndex].exchanges.append(
            CatchUpExchange(
                id: exchangeID,
                idempotencyKey: idempotencyKey,
                userText: userText,
                agentReply: nil,
                isSending: true,
                failureReason: nil,
                uncertainDelivery: false,
                keepsDecisionOpen: keepsOpen,
                submission: submission
            )
        )
        cards[cardIndex].replyPhase = .sending(replyText: userText)
        cards[cardIndex].triage = .pendingSend
        return CatchUpDispatchedSubmission(
            entryID: entry.id,
            cardID: entry.cardID,
            exchangeID: exchangeID,
            idempotencyKey: idempotencyKey,
            previousTriage: entry.previousTriage,
            submission: submission,
            checkBeforeRetry: false
        )
    }

    mutating func confirmDispatchedDecision(
        cardID: String,
        exchangeID: String? = nil,
        submission: CatchUpSubmissionKind,
        resultSummary: String? = nil,
        updatedHeadlineBadge: String? = nil,
        updatedEvidence: [CatchUpEvidenceItem]? = nil
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        switch submission {
        case .selection(_, let labels):
            let text = labels.isEmpty
                ? AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
                : labels.joined(separator: ", ")
            let summaryText = resultSummary
                ?? card.simulatedReplySummary
                ?? AppStrings.text("catchUpSelectionApplied", defaultValue: "선택을 반영했습니다.")
            card.triage = .answered
            card.status = .completed
            card.replyPhase = .delivered(replyText: text, resultSummary: summaryText, keepsDecisionOpen: false)
            if let idx = resolvedExIndex {
                card.exchanges[idx].agentReply = summaryText
                card.exchanges[idx].isSending = false
                card.exchanges[idx].failureReason = nil
                card.exchanges[idx].uncertainDelivery = false
            } else {
                card.exchanges.append(
                    CatchUpExchange(
                        id: "dispatch-\(card.id)-\(card.exchanges.count)",
                        userText: text,
                        agentReply: summaryText,
                        isSending: false,
                        failureReason: nil,
                        keepsDecisionOpen: false,
                        submission: submission
                    )
                )
            }
            if let badge = updatedHeadlineBadge ?? card.simulatedReplyBadge {
                card.headlineBadge = badge
                card.headlineBadgeStatus = .done
            }
            if let updatedEvidence {
                card.evidence = updatedEvidence
            }
            snoozedIDs.remove(card.id)
            acknowledgedIDs.remove(card.id)
            pendingOpinions.removeValue(forKey: card.id)
        case .rejectAllOpinion(let text):
            let summaryText = resultSummary ?? CatchUpCard.rejectAllDeliveredSummary
            card.triage = .answered
            card.suppressedDecisionLocally = true
            card.replyPhase = .delivered(
                replyText: text,
                resultSummary: summaryText,
                keepsDecisionOpen: true
            )
            if let idx = resolvedExIndex {
                card.exchanges[idx].agentReply = summaryText
                card.exchanges[idx].isSending = false
                card.exchanges[idx].failureReason = nil
                card.exchanges[idx].uncertainDelivery = false
            } else {
                card.exchanges.append(
                    CatchUpExchange(
                        id: "reject-\(card.id)-\(card.exchanges.count)",
                        userText: text,
                        agentReply: summaryText,
                        isSending: false,
                        failureReason: nil,
                        keepsDecisionOpen: true,
                        submission: submission
                    )
                )
            }
            suppressedDecisionIDs.insert(card.id)
            snoozedIDs.remove(card.id)
            acknowledgedIDs.remove(card.id)
            pendingOpinions.removeValue(forKey: card.id)
        case .freeformReply(let text):
            let summaryText = resultSummary ?? AppStrings.text("catchUpOpinionSent", defaultValue: "의견을 전달했습니다.")
            card.replyPhase = .delivered(replyText: text, resultSummary: summaryText, keepsDecisionOpen: true)
            if let idx = resolvedExIndex {
                card.exchanges[idx].agentReply = summaryText
                card.exchanges[idx].isSending = false
                card.exchanges[idx].failureReason = nil
                card.exchanges[idx].uncertainDelivery = false
            }
        case .retrySkipped, .retryFailed:
            card.triage = .answered
            card.status = .completed
            if let idx = resolvedExIndex {
                card.exchanges[idx].agentReply = resultSummary
                    ?? AppStrings.text("catchUpRetryRequested", defaultValue: "다시 실행을 요청했습니다.")
                card.exchanges[idx].isSending = false
                card.exchanges[idx].failureReason = nil
                card.exchanges[idx].uncertainDelivery = false
            }
            snoozedIDs.remove(card.id)
        }
        if card.triage == .answered {
            for key in decks.keys {
                if let index = self[key].completedPassSteps.lastIndex(where: { $0.cardID == cardID && $0.triage == .pendingSend }) {
                    decks[key]?.completedPassSteps[index].triage = .answered
                }
            }
        }
        cards[cardIndex] = card
    }

    mutating func failDispatchedDecision(
        entryID: String,
        cardID: String,
        exchangeID: String? = nil,
        previousTriage: CatchUpTriageState = .unread,
        reason: String,
        uncertainDelivery: Bool = false
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let userText: String
        var isFreeform = false
        if let idx = resolvedExIndex {
            userText = card.exchanges[idx].userText
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = reason
            card.exchanges[idx].uncertainDelivery = uncertainDelivery
            if case .freeformReply = card.exchanges[idx].submission {
                isFreeform = true
            }
        } else {
            switch card.replyPhase {
            case .sending(let text), .failed(let text, _), .delivered(let text, _, _):
                userText = text
            case .idle:
                userText = ""
            }
        }
        let restoredTriage = (previousTriage == .pendingSend || previousTriage == .answered) ? .unread : previousTriage
        card.triage = restoredTriage
        if restoredTriage == .snoozed {
            snoozedIDs.insert(cardID)
        }
        card.replyPhase = .failed(replyText: userText, reason: reason)
        if card.status != .failed {
            card.failureReason = reason
        }
        card.failedDraftText = isFreeform ? userText : nil
        cards[cardIndex] = card

        restore(cardID, in: undoStack.last { $0.id == entryID }?.window)
    }

    @discardableResult
    mutating func undo(in window: UUID, now: Date) -> CatchUpCard? {
        flushExpiredDispatches(now: now)
        guard let targetIndex = undoStack.lastIndex(where: { $0.window == window && !$0.dispatched }) else { return nil }
        return undoEntry(at: targetIndex)
    }

    @discardableResult
    mutating func undo(id: String, in window: UUID, now: Date) -> CatchUpCard? {
        flushExpiredDispatches(now: now)
        guard let targetIndex = undoStack.firstIndex(where: { $0.id == id && $0.window == window && !$0.dispatched }) else {
            return nil
        }
        return undoEntry(at: targetIndex)
    }

    private mutating func undoEntry(at targetIndex: Int) -> CatchUpCard? {
        let entry = undoStack.remove(at: targetIndex)
        guard let cardIndex = cards.firstIndex(where: { $0.id == entry.cardID }) else { return nil }
        let deferredElsewhere = undoStack.contains {
            $0.cardID == entry.cardID && $0.window != entry.window && $0.action?.triageResult == .snoozed
        }
        if !entry.isOpinionAdvance && !deferredElsewhere {
            cards[cardIndex].triage = entry.previousTriage
            if entry.previousTriage == .acknowledged {
                acknowledgedIDs.insert(entry.cardID)
                snoozedIDs.remove(entry.cardID)
            } else if entry.previousTriage == .snoozed {
                snoozedIDs.insert(entry.cardID)
                acknowledgedIDs.remove(entry.cardID)
            } else {
                acknowledgedIDs.remove(entry.cardID)
                snoozedIDs.remove(entry.cardID)
            }
        }
        restore(entry.cardID, in: entry.window, undo: true)
        return cards[cardIndex]
    }

    @discardableResult
    mutating func beginInlineReply(
        cardID: String,
        replyText: String,
        keepsDecisionOpen: Bool = false
    ) -> Bool {
        beginInlineExchange(cardID: cardID, replyText: replyText, keepsDecisionOpen: keepsDecisionOpen) != nil
    }

    @discardableResult
    mutating func beginInlineExchange(
        cardID: String,
        replyText: String,
        keepsDecisionOpen: Bool = false,
        reusingIdempotencyKey: String? = nil,
        submission: CatchUpSubmissionKind? = nil
    ) -> String? {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return nil }
        guard cards[cardIndex].triage != .pendingSend, !cards[cardIndex].isDecisionSubmissionInFlight else { return nil }
        if let reusingIdempotencyKey,
           let lastIdx = cards[cardIndex].exchanges.indices.last,
           cards[cardIndex].exchanges[lastIdx].idempotencyKey == reusingIdempotencyKey,
           cards[cardIndex].exchanges[lastIdx].failureReason != nil {
            cards[cardIndex].exchanges[lastIdx].isSending = true
            cards[cardIndex].exchanges[lastIdx].failureReason = nil
            cards[cardIndex].exchanges[lastIdx].uncertainDelivery = false
            cards[cardIndex].replyPhase = .sending(replyText: trimmed)
            cards[cardIndex].failedDraftText = nil
            if !keepsDecisionOpen {
                undoStack.removeAll { $0.cardID == cardID && !$0.dispatched }
            }
            return cards[cardIndex].exchanges[lastIdx].id
        }
        let exchangeID = "\(cardID)-ex-\(cards[cardIndex].exchanges.count)"
        let key = reusingIdempotencyKey ?? UUID().uuidString.lowercased()
        cards[cardIndex].exchanges.append(
            CatchUpExchange(
                id: exchangeID,
                idempotencyKey: key,
                userText: trimmed,
                agentReply: nil,
                isSending: true,
                failureReason: nil,
                uncertainDelivery: false,
                keepsDecisionOpen: keepsDecisionOpen,
                submission: submission
            )
        )
        cards[cardIndex].replyPhase = .sending(replyText: trimmed)
        cards[cardIndex].failedDraftText = nil
        if !keepsDecisionOpen {
            undoStack.removeAll { $0.cardID == cardID && !$0.dispatched }
        }
        return exchangeID
    }

    mutating func updateStreamingReply(
        cardID: String,
        exchangeID: String,
        partialText: String
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }),
              let exIndex = cards[cardIndex].exchanges.firstIndex(where: { $0.id == exchangeID }) else { return }
        cards[cardIndex].exchanges[exIndex].agentReply = partialText
    }

    mutating func completeInlineReply(
        cardID: String,
        exchangeID: String? = nil,
        resultSummary: String,
        updatedHeadlineBadge: String? = nil,
        updatedEvidence: [CatchUpEvidenceItem]? = nil,
        keepsDecisionOpen: Bool = false,
        suppressDecisionLocally: Bool = false
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let replyText: String
        if let idx = resolvedExIndex {
            replyText = card.exchanges[idx].userText
            card.exchanges[idx].agentReply = resultSummary
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = nil
            card.exchanges[idx].uncertainDelivery = false
        } else {
            switch card.replyPhase {
            case .sending(let text), .failed(let text, _), .delivered(let text, _, _):
                replyText = text
            case .idle:
                replyText = ""
            }
        }
        card.replyPhase = .delivered(
            replyText: replyText,
            resultSummary: resultSummary,
            keepsDecisionOpen: keepsDecisionOpen
        )
        if suppressDecisionLocally {
            card.suppressedDecisionLocally = true
            card.triage = .answered
            suppressedDecisionIDs.insert(cardID)
            snoozedIDs.remove(cardID)
            acknowledgedIDs.remove(cardID)
            pendingOpinions.removeValue(forKey: cardID)
        } else if !keepsDecisionOpen {
            card.triage = .answered
            card.status = .completed
            snoozedIDs.remove(cardID)
            acknowledgedIDs.remove(cardID)
            pendingOpinions.removeValue(forKey: cardID)
        }
        if let updatedHeadlineBadge {
            card.headlineBadge = updatedHeadlineBadge
            card.headlineBadgeStatus = keepsDecisionOpen ? .pending : .done
        }
        if let updatedEvidence {
            card.evidence = updatedEvidence
        }
        cards[cardIndex] = card
        if !card.needsAttentionInBundle { removeFromQueues(cardID, advancing: nil) }
    }

    mutating func failInlineReply(
        cardID: String,
        exchangeID: String? = nil,
        reason: String,
        uncertainDelivery: Bool = false
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let replyText: String
        var shouldRestoreDraft = false
        if let idx = resolvedExIndex {
            replyText = card.exchanges[idx].userText
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = reason
            card.exchanges[idx].uncertainDelivery = uncertainDelivery
            if case .freeformReply = card.exchanges[idx].submission {
                shouldRestoreDraft = true
            } else if card.exchanges[idx].submission == nil && card.exchanges[idx].keepsDecisionOpen {
                shouldRestoreDraft = true
            }
        } else {
            switch card.replyPhase {
            case .sending(let text), .failed(let text, _), .delivered(let text, _, _):
                replyText = text
            case .idle:
                replyText = ""
            }
        }
        if card.triage == .pendingSend || card.triage == .answered {
            card.triage = snoozedIDs.contains(cardID) ? .snoozed : .unread
        }
        card.replyPhase = .failed(replyText: replyText, reason: reason)
        if card.status != .failed {
            card.failureReason = reason
        }
        card.failedDraftText = shouldRestoreDraft ? replyText : nil
        cards[cardIndex] = card
    }

    mutating func markOpinionDecisionClosedElsewhere(
        cardID: String,
        exchangeID: String? = nil,
        reason: String = CatchUpCard.decisionClosedElsewhereMessage
    ) {
        guard let cardIndex = cards.firstIndex(where: { $0.id == cardID }) else { return }
        var card = cards[cardIndex]
        let resolvedExIndex: Int?
        if let exchangeID {
            resolvedExIndex = card.exchanges.firstIndex { $0.id == exchangeID }
        } else {
            resolvedExIndex = card.exchanges.indices.last
        }
        let userText: String
        if let idx = resolvedExIndex {
            userText = card.exchanges[idx].userText
            card.exchanges[idx].agentReply = nil
            card.exchanges[idx].isSending = false
            card.exchanges[idx].failureReason = reason
            card.exchanges[idx].uncertainDelivery = false
            card.exchanges[idx].decisionClosedElsewhere = true
        } else {
            switch card.replyPhase {
            case .sending(let text), .failed(let text, _), .delivered(let text, _, _):
                userText = text
            case .idle:
                userText = ""
            }
        }
        card.replyPhase = .failed(replyText: userText, reason: reason)
        card.failedDraftText = nil
        card.suppressedDecisionLocally = false
        card.triage = .answered
        pendingOpinions.removeValue(forKey: cardID)
        snoozedIDs.remove(cardID)
        for key in decks.keys { decks[key]?.complete(cardID, as: .answered) }
        cards[cardIndex] = card
    }

    mutating func mergeIncomingCards(_ incoming: [CatchUpCard], removeAbsent: Bool = false) {
        let empty = Set(decks.keys.filter { self[$0].activeOrder.isEmpty })
        for item in incoming {
            if suppressedDecisionIDs.contains(item.id) && item.status == .needsReply {
                if !cards.contains(where: { $0.id == item.id }) {
                    var suppressed = item
                    suppressed.suppressedDecisionLocally = true
                    suppressed.triage = .answered
                    cards.append(suppressed)
                }
                continue
            }
            if let existingIndex = cards.firstIndex(where: { $0.id == item.id }) {
                let existing = cards[existingIndex]
                if existing.suppressedDecisionLocally && item.status == .needsReply {
                    continue
                }
                var merged = item
                merged.exchanges = existing.exchanges
                merged.replyPhase = existing.replyPhase
                merged.failedDraftText = existing.failedDraftText
                merged.suppressedDecisionLocally = existing.suppressedDecisionLocally

                if existing.status == .needsReply && item.status != .needsReply {
                    merged.triage = .answered
                    if case .failed = existing.replyPhase {
                        merged.replyPhase = .idle
                        merged.failureReason = item.failureReason
                    } else if case .sending(let text) = existing.replyPhase {
                        if existing.exchanges.last?.keepsDecisionOpen == true {
                            merged.replyPhase = .failed(
                                replyText: text,
                                reason: CatchUpCard.decisionClosedElsewhereMessage
                            )
                            if let lastIdx = merged.exchanges.indices.last {
                                merged.exchanges[lastIdx].isSending = false
                                merged.exchanges[lastIdx].uncertainDelivery = false
                                merged.exchanges[lastIdx].decisionClosedElsewhere = true
                                merged.exchanges[lastIdx].agentReply = nil
                                merged.exchanges[lastIdx].failureReason = CatchUpCard.decisionClosedElsewhereMessage
                            }
                        } else {
                            let applied = AppStrings.text("catchUpAppliedShort", defaultValue: "반영됨")
                            merged.replyPhase = .delivered(replyText: text, resultSummary: applied, keepsDecisionOpen: false)
                            if let lastIdx = merged.exchanges.indices.last {
                                merged.exchanges[lastIdx].isSending = false
                                merged.exchanges[lastIdx].uncertainDelivery = false
                                merged.exchanges[lastIdx].agentReply = applied
                                merged.exchanges[lastIdx].failureReason = nil
                            }
                        }
                    }
                    snoozedIDs.remove(merged.id)
                    pendingOpinions.removeValue(forKey: merged.id)
                    for key in decks.keys { decks[key]?.complete(merged.id, as: .answered) }
                    cards[existingIndex] = merged
                } else if existing.triage == .awaitingAgentReply {
                    let baseline = pendingOpinions[merged.id]?.baselineAgentReply ?? existing.latestAgentReply
                    let trimmedReply = item.latestAgentReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !trimmedReply.isEmpty && trimmedReply != baseline {
                        merged.triage = .awaitingAgentReply
                        cards[existingIndex] = merged
                        deliverOpinionAgentReply(cardID: merged.id, replyText: trimmedReply)
                    } else {
                        merged.triage = .awaitingAgentReply
                        cards[existingIndex] = merged
                    }
                } else if existing.triage == .agentReplyArrived {
                    merged.triage = .agentReplyArrived
                    let trimmedReply = item.latestAgentReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !trimmedReply.isEmpty && trimmedReply != existing.latestAgentReply {
                        if let exIdx = merged.exchanges.indices.last {
                            merged.exchanges[exIdx].agentReply = trimmedReply
                        }
                        merged.latestAgentReply = trimmedReply
                    }
                    cards[existingIndex] = merged
                } else if existing.triage == .pendingSend || existing.isDecisionSubmissionInFlight {
                    merged.triage = existing.triage
                    cards[existingIndex] = merged
                } else {
                    merged.triage = existing.triage
                    cards[existingIndex] = merged
                }
            } else {
                var card = item
                if let pending = pendingOpinions[card.id] {
                    if card.status != .needsReply {
                        card.triage = .answered
                        pendingOpinions.removeValue(forKey: card.id)
                    } else {
                        let trimmedReply = card.latestAgentReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !trimmedReply.isEmpty && trimmedReply != pending.baselineAgentReply {
                            card.exchanges = [
                                CatchUpExchange(
                                    id: "\(card.id)-ex-0",
                                    idempotencyKey: pending.idempotencyKey,
                                    userText: pending.userText,
                                    agentReply: trimmedReply,
                                    isSending: false,
                                    failureReason: nil,
                                    uncertainDelivery: false,
                                    keepsDecisionOpen: true,
                                    submission: pending.userText.isEmpty ? nil : .freeformReply(text: pending.userText)
                                )
                            ]
                            card.replyPhase = .delivered(
                                replyText: pending.userText,
                                resultSummary: trimmedReply,
                                keepsDecisionOpen: true
                            )
                            card.triage = .agentReplyArrived
                            pendingOpinions.removeValue(forKey: card.id)
                        } else {
                            if !pending.userText.isEmpty {
                                card.exchanges = [
                                    CatchUpExchange(
                                        id: "\(card.id)-ex-0",
                                        idempotencyKey: pending.idempotencyKey,
                                        userText: pending.userText,
                                        agentReply: nil,
                                        isSending: false,
                                        failureReason: nil,
                                        uncertainDelivery: false,
                                        keepsDecisionOpen: true,
                                        submission: .freeformReply(text: pending.userText)
                                    )
                                ]
                            }
                            card.triage = .awaitingAgentReply
                        }
                    }
                } else if acknowledgedIDs.contains(card.id) && card.status != .needsReply {
                    card.triage = .acknowledged
                } else if snoozedIDs.contains(card.id) {
                    card.triage = .snoozed
                }
                cards.append(card)
                if card.needsAttentionInBundle {
                    for key in decks.keys where !empty.contains(key) {
                        decks[key]?.appendIfMissing(card.id)
                    }
                }
            }
        }
        if removeAbsent {
            let incomingIDs = Set(incoming.map(\.id))
            let removableIDs = Set(
                cards.filter {
                    !incomingIDs.contains($0.id)
                        && $0.triage != .pendingSend
                        && !$0.isDecisionSubmissionInFlight
                }.map(\.id)
            )
            if !removableIDs.isEmpty {
                cards.removeAll { removableIDs.contains($0.id) }
                for key in decks.keys {
                    for id in self[key].activeOrder where removableIDs.contains(id) {
                        decks[key]?.complete(id, as: .acknowledged)
                    }
                }
            }
        }
        for key in empty { reopenRemaining(in: key) }
    }

    mutating func reopenRemaining(in window: UUID) {
        let remaining = Self.orderedQueueIDs(from: cards)
        decks[window]?.activeOrder = remaining
        decks[window]?.completedPassSteps = []
    }

    mutating func markAllSettledForCallSingleCardCheck(cardID: String, status: AgentTaskStatus, failureReason: String? = nil) {
        guard let index = cards.firstIndex(where: { $0.id == cardID }) else { return }
        cards[index].status = status
        cards[index].failureReason = failureReason
    }
}
