import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

struct CatchUpDemoChoreography: Identifiable, Equatable {
    enum Kind: Equatable {
        case threeBeatSwipe(
            direction: CatchUpSwipeDirection,
            fingerY: CGFloat,
            beat1Duration: Double,
            beat2Duration: Double,
            beat3Duration: Double
        )
        case pullBack(peakFraction: CGFloat, fingerY: CGFloat)
    }

    let id: UUID
    let cardID: String
    let kind: Kind
    let startTime: TimeInterval
}

@MainActor
@Observable
final class CatchUpStore {
    static var confirmedSendFailureMessage: String {
        AppStrings.text("catchUpErrorSendFailed", defaultValue: "보내지 못했습니다.")
    }
    static var uncertainDeliveryMessage: String {
        AppStrings.text("catchUpErrorUncertainDelivery", defaultValue: "전달됐는지 확인하지 못했습니다.")
    }
    static var ownerSessionRequiredMessage: String {
        AppStrings.text("catchUpErrorOwnerSessionRequired", defaultValue: "답을 보내려면 Mac에서 Discord 연결이 필요합니다.")
    }
    static var pairingRequiredMessage: String {
        AppStrings.text("catchUpErrorPairingRequired", defaultValue: "Mac 연결이 필요합니다.")
    }
    static var decisionClosedElsewhereMessage: String {
        CatchUpCard.decisionClosedElsewhereMessage
    }
    static var loadErrorMessage: String {
        AppStrings.text("catchUpErrorLoadFailed", defaultValue: "새 소식을 불러오지 못했습니다")
    }
    static var partialErrorMessage: String {
        AppStrings.text("catchUpErrorPartialLoad", defaultValue: "일부 소식을 불러오지 못했습니다")
    }

    private struct CardReplyTaskEntry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private enum UncertainRetryCheckResult {
        case retryNeeded
        case alreadyResolved
        case decisionClosedElsewhere
    }

    var engine: CatchUpDeckEngine
    var isDeckPresented: Bool
    var now: Date
    var ownerSessionReady: Bool = true
    var isRefreshingFromBridge: Bool = false
    private(set) var lastSyncedAt: Date?
    var loadErrorMessage: String?
    var partialErrors: [CatchUpSourceError] = []
    var draftsByCardID: [String: String] = [:]
    var syntheticDragOffset: CGSize = .zero
    var syntheticFingerY: CGFloat = 0.5
    var syntheticSlideAsideOffset: CGSize = .zero
    var syntheticDragDirectionOverride: CatchUpSwipeDirection?
    var activeDemoChoreography: CatchUpDemoChoreography?
    var demoVoiceCardID: String?
    var demoVoiceListening: Bool = false
    var demoVoiceDraft: String = ""
    var blockedSwipeNotice: String?
    var shakeTrigger: Int = 0
    var reduceMotion: Bool = false
    var simulateNextReplyFailure: Bool = false
    var simulateNextReplyUncertainDelivery: Bool = false
    let demoMode: CatchUpDemoMode?
    let haptics: AppHaptics
    let bridgeClient: BridgeClient
    let triageStore: CatchUpTriageStore
    let locale: Locale

    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var replyTasks: [String: CardReplyTaskEntry] = [:]
    @ObservationIgnored private var tourTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var demoContinuation: CheckedContinuation<Void, Never>?

    init(
        demoMode: CatchUpDemoMode? = CatchUpDemoMode.current(),
        haptics: AppHaptics = .shared,
        bridgeClient: BridgeClient = .shared,
        triageStore: CatchUpTriageStore = CatchUpTriageStore(),
        locale: Locale = .autoupdatingCurrent
    ) {
        self.demoMode = demoMode
        self.haptics = haptics
        self.bridgeClient = bridgeClient
        self.triageStore = triageStore
        self.locale = locale
        let currentNow = Date()
        self.now = currentNow
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
        switch demoMode {
        case .empty:
            self.engine = CatchUpDeckEngine(cards: [])
            self.isDeckPresented = false
        case .bundle:
            self.engine = CatchUpDeckEngine(cards: CatchUpSampleData.defaultDeck())
            self.isDeckPresented = false
        case .done:
            self.engine = CatchUpDeckEngine(cards: CatchUpSampleData.defaultDeck())
            self.isDeckPresented = true
        case .skipped:
            self.engine = CatchUpDeckEngine(cards: [
                CatchUpSampleData.skippedCard(),
                CatchUpSampleData.doneCard()
            ])
            self.isDeckPresented = true
        case .needsReply:
            self.engine = CatchUpDeckEngine(cards: [
                CatchUpSampleData.twoOptionReplyCard(),
                CatchUpSampleData.threeOptionReplyCard(),
                CatchUpSampleData.doneCard()
            ])
            self.isDeckPresented = true
        case .swiping:
            self.engine = CatchUpDeckEngine(cards: [
                CatchUpSampleData.twoOptionReplyCard(),
                CatchUpSampleData.threeOptionReplyCard(),
                CatchUpSampleData.doneCard()
            ])
            self.isDeckPresented = true
            self.syntheticDragOffset = CGSize(width: 86, height: 4)
            self.syntheticFingerY = 0.58
        case .afterReply:
            self.engine = CatchUpSampleData.afterReplyDemoEngine()
            self.isDeckPresented = true
        case .summary:
            self.engine = CatchUpSampleData.summaryDemoEngine(now: currentNow)
            self.isDeckPresented = true
        case .motionTour:
            self.engine = CatchUpDeckEngine(cards: CatchUpSampleData.defaultDeck())
            self.isDeckPresented = false
        case .motionTourV2, .motionTourV3:
            self.engine = CatchUpDeckEngine(cards: CatchUpSampleData.defaultDeck())
            self.isDeckPresented = true
        case .none:
            self.engine = CatchUpDeckEngine(cards: [], triageSnapshot: triageStore.load())
            self.isDeckPresented = false
        }
        #else
        self.engine = CatchUpDeckEngine(cards: [], triageSnapshot: triageStore.load())
        self.isDeckPresented = false
        #endif
    }

    var partialErrorsNotice: String? {
        partialErrors.isEmpty ? nil : Self.partialErrorMessage
    }

    var bannerWarningMessage: String? {
        loadErrorMessage ?? partialErrorsNotice
    }

    var showsBundleBanner: Bool {
        engine.showsBundleBanner || loadErrorMessage != nil || !partialErrors.isEmpty
    }

    var canUndo: Bool {
        engine.canUndo(at: now)
    }

    var activePendingDispatch: CatchUpPendingUndo? {
        engine.activePendingDispatch
    }

    func draftText(for cardID: String) -> String {
        draftsByCardID[cardID] ?? ""
    }

    func setDraftText(_ text: String, for cardID: String) {
        if text.isEmpty {
            draftsByCardID.removeValue(forKey: cardID)
        } else {
            draftsByCardID[cardID] = text
        }
    }

    func waitForPendingReplies() async {
        while true {
            let entries = Array(replyTasks.values)
            guard !entries.isEmpty else { break }
            for entry in entries {
                await entry.task.value
            }
        }
    }

    private func enqueueReplyTask(
        for cardID: String,
        operation: @escaping @MainActor () async -> Void
    ) {
        let previous = replyTasks[cardID]?.task
        let taskID = UUID()
        let task = Task { @MainActor in
            if let previous {
                await previous.value
            }
            defer {
                if self.replyTasks[cardID]?.id == taskID {
                    self.replyTasks.removeValue(forKey: cardID)
                }
            }
            await operation()
        }
        replyTasks[cardID] = CardReplyTaskEntry(id: taskID, task: task)
    }

    func persistTriageState() {
        guard demoMode == nil else { return }
        try? triageStore.save(engine.triageSnapshot())
    }

    func bridgeDisconnected() {
        guard demoMode == nil else { return }
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshingFromBridge = false
        lastSyncedAt = nil
        graceTask?.cancel()
        graceTask = nil
        loadErrorMessage = nil
        partialErrors = []
        ownerSessionReady = false
        isDeckPresented = false
        engine = CatchUpDeckEngine(cards: [], triageSnapshot: triageStore.load())
    }

    func refreshFromBridge() async {
        guard demoMode == nil else { return }
        if let existing = refreshTask {
            await existing.value
            return
        }
        isRefreshingFromBridge = true
        let task = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    self.isRefreshingFromBridge = false
                    self.refreshTask = nil
                }
            }
            let snapshot = await self.bridgeClient.cachedSnapshot()
            guard !Task.isCancelled else { return }
            guard snapshot.grantVersion != nil else {
                self.bridgeDisconnected()
                return
            }
            let cachedAgentNames = Self.agentNameMap(from: snapshot.agents, locale: self.locale)
            if self.engine.cards.isEmpty, let cachedFeed = snapshot.catchUp {
                let mappedCached = cachedFeed.items.map { item in
                    CatchUpCard.fromBridgeItem(item, agentName: cachedAgentNames[item.agentID], now: Date())
                }
                self.ownerSessionReady = cachedFeed.ownerSessionReady
                self.partialErrors = cachedFeed.partialErrors
                self.engine.mergeIncomingCards(mappedCached, removeAbsent: false)
            }
            do {
                let feed = try await self.bridgeClient.fetchCatchUp()
                let updatedSnapshot = await self.bridgeClient.cachedSnapshot()
                guard !Task.isCancelled else { return }
                let agentNames = Self.agentNameMap(from: updatedSnapshot.agents, locale: self.locale)
                let currentNow = Date()
                let mapped = feed.items.map { item in
                    CatchUpCard.fromBridgeItem(item, agentName: agentNames[item.agentID], now: currentNow)
                }
                self.lastSyncedAt = currentNow
                self.loadErrorMessage = nil
                self.partialErrors = feed.partialErrors
                self.ownerSessionReady = feed.ownerSessionReady
                self.engine.mergeIncomingCards(mapped, removeAbsent: feed.partialErrors.isEmpty)
                self.persistTriageState()
            } catch where Task.isCancelled || Self.isCancellation(error) {
                return
            } catch BridgeError.unauthorized, BridgeError.notPaired {
                self.bridgeDisconnected()
            } catch {
                self.loadErrorMessage = Self.loadErrorMessage
            }
        }
        refreshTask = task
        await task.value
    }

    private static func agentNameMap(from agents: [BridgeAgent], locale: Locale) -> [String: String] {
        Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0.title(locale)) })
    }

    func openDeck(reduceMotion: Bool = false) {
        self.reduceMotion = reduceMotion
        now = Date()
        flushAndDispatchExpired(now: now)
        if engine.activeOrder.isEmpty && engine.unseenCount > 0 {
            engine.reopenRemaining()
        }
        haptics.deckOpened()
        applyAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            isDeckPresented = true
        }
    }

    func closeDeck(reduceMotion: Bool = false) {
        self.reduceMotion = reduceMotion
        now = Date()
        flushAndDispatchExpired(now: now)
        applyAnimation(AppMotion.resolve(AppMotion.dismiss, reduceMotion: reduceMotion)) {
            isDeckPresented = false
        }
    }

    func reopenRemaining() {
        now = Date()
        flushAndDispatchExpired(now: now)
        engine.reopenRemaining()
        haptics.deckOpened()
    }

    @discardableResult
    func commitSwipe(_ direction: CatchUpSwipeDirection, playCommitHaptic: Bool = true) -> Bool {
        now = Date()
        flushAndDispatchExpired(now: now)
        guard let action = engine.swipeCurrentCard(direction, now: now) else {
            notifyBlockedSwipe()
            return false
        }
        if playCommitHaptic {
            haptics.swipeCommitted(direction: direction)
        }
        if action.isDecisionSubmission {
            startGraceTicker()
        } else {
            persistTriageState()
        }
        return true
    }

    func flushPendingDispatchesNow(at date: Date = Date()) {
        now = date
        flushAndDispatchExpired(now: .distantFuture)
    }

    func undoLastSwipe() {
        now = Date()
        flushAndDispatchExpired(now: now)
        guard engine.undo(now: now) != nil else {
            haptics.swipeBlocked()
            return
        }
        haptics.undo()
        persistTriageState()
        if engine.activePendingDispatch == nil {
            graceTask?.cancel()
            graceTask = nil
        }
    }

    func undoPending(id: String) {
        now = Date()
        flushAndDispatchExpired(now: now)
        guard engine.undo(id: id, now: now) != nil else {
            haptics.swipeBlocked()
            return
        }
        haptics.undo()
        persistTriageState()
        if engine.activePendingDispatch == nil {
            graceTask?.cancel()
            graceTask = nil
        }
    }

    func triggerFullFillCommitHaptic(direction: CatchUpSwipeDirection) {
        haptics.swipeCommitted(direction: direction)
    }

    func triggerThresholdCrossedHaptic() {
        haptics.swipeThresholdCrossed()
    }

    func triggerThresholdRetreatedHaptic() {
        haptics.swipeThresholdRetreated()
    }

    func triggerSwipeExitStartedHaptic() {
        haptics.swipeExitStarted()
    }

    func triggerGestureModeChangedHaptic() {
        haptics.gestureModeChanged()
    }

    func notifyBlockedSwipe() {
        haptics.swipeBlocked()
        shakeTrigger += 1
        blockedSwipeNotice = AppStrings.text(
            "catchUpBlockedSwipeNotice",
            defaultValue: "추천이 없는 질문은 카드 안 버튼으로 고르세요."
        )
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            applyAnimation(AppMotion.reducedFade) {
                blockedSwipeNotice = nil
            }
        }
    }

    func submitChoice(cardID: String, option: CatchUpChoiceOption, reduceMotion: Bool? = nil) {
        submitInlineDecision(
            cardID: cardID,
            replyText: option.label,
            submission: .selection(ordinals: [option.ordinal], labels: [option.label]),
            suppressDecisionLocally: false,
            customReplySummary: nil,
            reusingIdempotencyKey: nil,
            checkBeforeRetry: false,
            reduceMotion: reduceMotion
        )
    }

    func submitMultipleChoices(cardID: String, options: [CatchUpChoiceOption], reduceMotion: Bool? = nil) {
        let label = options.isEmpty
            ? AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
            : options.map(\.label).joined(separator: ", ")
        submitInlineDecision(
            cardID: cardID,
            replyText: label,
            submission: .selection(ordinals: options.map(\.ordinal), labels: options.map(\.label)),
            suppressDecisionLocally: false,
            customReplySummary: nil,
            reusingIdempotencyKey: nil,
            checkBeforeRetry: false,
            reduceMotion: reduceMotion
        )
    }

    func submitRejectAllOpinion(cardID: String, reduceMotion: Bool? = nil) {
        let rejectLabel = AppStrings.text("catchUpActionRejectAll", defaultValue: "모두 거절")
        submitInlineDecision(
            cardID: cardID,
            replyText: rejectLabel,
            submission: .rejectAllOpinion(text: rejectLabel),
            suppressDecisionLocally: true,
            customReplySummary: CatchUpCard.rejectAllDeliveredSummary,
            reusingIdempotencyKey: nil,
            checkBeforeRetry: false,
            reduceMotion: reduceMotion
        )
    }

    func submitRetrySkipped(cardID: String, reduceMotion: Bool? = nil) {
        submitInlineDecision(
            cardID: cardID,
            replyText: AppStrings.text("catchUpRetryRequestText", defaultValue: "다시 해 줘"),
            submission: .retrySkipped,
            suppressDecisionLocally: false,
            customReplySummary: nil,
            reusingIdempotencyKey: nil,
            checkBeforeRetry: false,
            reduceMotion: reduceMotion
        )
    }

    private func sendCardMessage(_ card: CatchUpCard, text: String, originID: String) async throws {
        let snapshot = await bridgeClient.cachedSnapshot()
        let channels = snapshot.agents.first { $0.id == card.agentID }?.channels ?? []
        let channel = channels.first { $0.id == card.threadID } ?? channels.first
        _ = try await bridgeClient.sendMessage(
            agentID: card.agentID,
            text: text,
            originID: originID,
            channelID: channel?.id
        )
    }

    func submitFreeformReply(
        cardID: String,
        text: String,
        reusingIdempotencyKey: String? = nil,
        checkBeforeRetry: Bool = false,
        reduceMotion: Bool? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let useReduceMotion = reduceMotion ?? self.reduceMotion
        let matchedUncertain = reusingIdempotencyKey == nil
            ? engine.card(for: cardID)?.matchingUncertainExchange(for: .freeformReply(text: trimmed))
            : nil
        let resolvedKey = reusingIdempotencyKey ?? matchedUncertain?.idempotencyKey
        let resolvedCheckBeforeRetry = checkBeforeRetry || matchedUncertain != nil
        guard let exchangeID = engine.beginInlineExchange(
            cardID: cardID,
            replyText: trimmed,
            keepsDecisionOpen: true,
            reusingIdempotencyKey: resolvedKey,
            submission: .freeformReply(text: trimmed)
        ) else { return }
        let idempotencyKey = engine.card(for: cardID)?.exchanges.last(where: { $0.id == exchangeID })?.idempotencyKey
            ?? resolvedKey
            ?? UUID().uuidString.lowercased()
        draftsByCardID.removeValue(forKey: cardID)

        if demoMode != nil {
            #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
            runDemoFreeformReply(
                cardID: cardID,
                exchangeID: exchangeID,
                text: trimmed,
                useReduceMotion: useReduceMotion
            )
            #endif
            return
        }

        guard let snapshotCard = engine.card(for: cardID) else { return }
        let targetID = snapshotCard.bridgeTargetID
        let isDecision = snapshotCard.isDecisionCard
        let cardTitle = snapshotCard.title
        let baselineReply = snapshotCard.latestAgentReply

        enqueueReplyTask(for: cardID) {
            do {
                if resolvedCheckBeforeRetry {
                    switch try await self.checkUncertainStatusBeforeRetry(
                        cardID: cardID,
                        isDecision: isDecision,
                        isSelection: false,
                        baselineReply: baselineReply
                    ) {
                    case .alreadyResolved:
                        self.haptics.replySent()
                        self.persistTriageState()
                        return
                    case .decisionClosedElsewhere:
                        self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                            self.engine.markOpinionDecisionClosedElsewhere(
                                cardID: cardID,
                                exchangeID: exchangeID
                            )
                        }
                        self.haptics.replyFailed()
                        self.persistTriageState()
                        return
                    case .retryNeeded:
                        break
                    }
                }

                if isDecision {
                    _ = try await self.bridgeClient.submitCatchUpOpinion(
                        id: targetID,
                        text: trimmed,
                        originID: idempotencyKey
                    )
                    guard !Task.isCancelled else { return }

                    if self.isDeckPresented && self.engine.currentCard?.id == cardID {
                        self.applyAnimation(AppMotion.resolve(AppMotion.dismiss(duration: 0.24), reduceMotion: useReduceMotion)) {
                            self.syntheticSlideAsideOffset = CGSize(width: -520, height: -18)
                        }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled else { return }
                    }

                    self.now = Date()
                    self.flushAndDispatchExpired(now: self.now)
                    self.withoutAnimation {
                        if let cardIdx = self.engine.cards.firstIndex(where: { $0.id == cardID }),
                           let exIdx = self.engine.cards[cardIdx].exchanges.firstIndex(where: { $0.id == exchangeID }) {
                            self.engine.cards[cardIdx].exchanges[exIdx].isSending = false
                            self.engine.cards[cardIdx].exchanges[exIdx].failureReason = nil
                            self.engine.cards[cardIdx].exchanges[exIdx].uncertainDelivery = false
                        }
                        _ = self.engine.advanceAfterOpinionSent(cardID: cardID, now: self.now)
                        self.syntheticSlideAsideOffset = .zero
                    }
                    self.haptics.replySent()
                    self.persistTriageState()
                } else {
                    let messageBody = cardTitle.isEmpty ? trimmed : "[\(cardTitle)] \(trimmed)"
                    try await self.sendCardMessage(snapshotCard, text: messageBody, originID: idempotencyKey)
                    guard !Task.isCancelled else { return }
                    self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                        self.engine.completeInlineReply(
                            cardID: cardID,
                            exchangeID: exchangeID,
                            resultSummary: AppStrings.text("catchUpDeliveredToAgent", defaultValue: "에이전트에게 전달했습니다."),
                            keepsDecisionOpen: true
                        )
                    }
                    self.haptics.replySent()
                    self.persistTriageState()
                }
            } catch where Self.isCancellation(error) {
                return
            } catch {
                let info = Self.failureInfo(for: error)
                self.draftsByCardID[cardID] = trimmed
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.failInlineReply(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        reason: info.reason,
                        uncertainDelivery: info.uncertainDelivery
                    )
                }
                self.haptics.replyFailed()
                self.persistTriageState()
            }
        }
    }

    func retryFailedReply(cardID: String, reduceMotion: Bool? = nil) {
        guard let card = engine.card(for: cardID),
              case .failed(let text, _) = card.replyPhase else { return }
        let lastExchange = card.exchanges.last
        let existingKey = lastExchange?.idempotencyKey
        let wasUncertain = lastExchange?.uncertainDelivery ?? false
        simulateNextReplyFailure = false
        simulateNextReplyUncertainDelivery = false

        if let submission = lastExchange?.submission {
            switch submission {
            case .selection(let ordinals, let labels):
                let label = labels.isEmpty
                    ? AppStrings.text("catchUpActionSelectNone", defaultValue: "모두 선택 안 함")
                    : labels.joined(separator: ", ")
                submitInlineDecision(
                    cardID: cardID,
                    replyText: label,
                    submission: .selection(ordinals: ordinals, labels: labels),
                    suppressDecisionLocally: false,
                    customReplySummary: nil,
                    reusingIdempotencyKey: existingKey,
                    checkBeforeRetry: wasUncertain,
                    reduceMotion: reduceMotion
                )
            case .rejectAllOpinion(let rejectText):
                submitInlineDecision(
                    cardID: cardID,
                    replyText: rejectText,
                    submission: .rejectAllOpinion(text: rejectText),
                    suppressDecisionLocally: true,
                    customReplySummary: CatchUpCard.rejectAllDeliveredSummary,
                    reusingIdempotencyKey: existingKey,
                    checkBeforeRetry: wasUncertain,
                    reduceMotion: reduceMotion
                )
            case .freeformReply(let opinionText):
                submitFreeformReply(
                    cardID: cardID,
                    text: opinionText,
                    reusingIdempotencyKey: existingKey,
                    checkBeforeRetry: wasUncertain,
                    reduceMotion: reduceMotion
                )
            case .retrySkipped:
                submitInlineDecision(
                    cardID: cardID,
                    replyText: text,
                    submission: .retrySkipped,
                    suppressDecisionLocally: false,
                    customReplySummary: nil,
                    reusingIdempotencyKey: existingKey,
                    checkBeforeRetry: wasUncertain,
                    reduceMotion: reduceMotion
                )
            case .retryFailed:
                submitInlineDecision(
                    cardID: cardID,
                    replyText: text,
                    submission: .retryFailed,
                    suppressDecisionLocally: false,
                    customReplySummary: nil,
                    reusingIdempotencyKey: existingKey,
                    checkBeforeRetry: wasUncertain,
                    reduceMotion: reduceMotion
                )
            }
            return
        }

        if lastExchange?.keepsDecisionOpen == true {
            submitFreeformReply(
                cardID: cardID,
                text: text,
                reusingIdempotencyKey: existingKey,
                checkBeforeRetry: wasUncertain,
                reduceMotion: reduceMotion
            )
        } else {
            submitInlineDecision(
                cardID: cardID,
                replyText: text,
                submission: nil,
                suppressDecisionLocally: false,
                customReplySummary: nil,
                reusingIdempotencyKey: existingKey,
                checkBeforeRetry: wasUncertain,
                reduceMotion: reduceMotion
            )
        }
    }

    private func submitInlineDecision(
        cardID: String,
        replyText: String,
        submission: CatchUpSubmissionKind?,
        suppressDecisionLocally: Bool,
        customReplySummary: String?,
        reusingIdempotencyKey: String?,
        checkBeforeRetry: Bool,
        reduceMotion: Bool?
    ) {
        let useReduceMotion = reduceMotion ?? self.reduceMotion
        let matchedUncertain: CatchUpExchange?
        if reusingIdempotencyKey == nil, let submission {
            matchedUncertain = engine.card(for: cardID)?.matchingUncertainExchange(for: submission)
        } else {
            matchedUncertain = nil
        }
        let resolvedKey = reusingIdempotencyKey ?? matchedUncertain?.idempotencyKey
        let resolvedCheckBeforeRetry = checkBeforeRetry || matchedUncertain != nil
        guard let exchangeID = engine.beginInlineExchange(
            cardID: cardID,
            replyText: replyText,
            keepsDecisionOpen: suppressDecisionLocally,
            reusingIdempotencyKey: resolvedKey,
            submission: submission
        ) else { return }
        let idempotencyKey = engine.card(for: cardID)?.exchanges.last(where: { $0.id == exchangeID })?.idempotencyKey
            ?? resolvedKey
            ?? UUID().uuidString.lowercased()

        if demoMode != nil {
            #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
            runDemoInlineDecision(
                cardID: cardID,
                exchangeID: exchangeID,
                suppressDecisionLocally: suppressDecisionLocally,
                customReplySummary: customReplySummary,
                useReduceMotion: useReduceMotion
            )
            #endif
            return
        }

        guard let snapshotCard = engine.card(for: cardID), let submission else {
            engine.failInlineReply(
                cardID: cardID,
                exchangeID: exchangeID,
                reason: Self.confirmedSendFailureMessage,
                uncertainDelivery: false
            )
            haptics.replyFailed()
            return
        }

        let targetID = snapshotCard.bridgeTargetID
        let isMultiple = snapshotCard.question?.multiple ?? false
        let isDecision = snapshotCard.isDecisionCard
        let cardTitle = snapshotCard.title
        let baselineReply = snapshotCard.latestAgentReply

        enqueueReplyTask(for: cardID) {
            do {
                if resolvedCheckBeforeRetry {
                    let isSelection: Bool
                    if case .selection = submission { isSelection = true } else { isSelection = false }
                    switch try await self.checkUncertainStatusBeforeRetry(
                        cardID: cardID,
                        isDecision: isDecision,
                        isSelection: isSelection,
                        baselineReply: baselineReply
                    ) {
                    case .alreadyResolved:
                        self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                            self.engine.completeInlineReply(
                                cardID: cardID,
                                exchangeID: exchangeID,
                                resultSummary: customReplySummary
                                    ?? AppStrings.text("catchUpAlreadyApplied", defaultValue: "이미 반영된 내용을 확인했습니다."),
                                updatedHeadlineBadge: suppressDecisionLocally
                                    ? AppStrings.text("catchUpBadgeReorganizeRequested", defaultValue: "재정리 요청")
                                    : AppStrings.text("catchUpBadgeAnswered", defaultValue: "답변 완료"),
                                keepsDecisionOpen: suppressDecisionLocally,
                                suppressDecisionLocally: suppressDecisionLocally
                            )
                        }
                        self.haptics.replySent()
                        self.persistTriageState()
                        return
                    case .decisionClosedElsewhere:
                        self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                            self.engine.markOpinionDecisionClosedElsewhere(
                                cardID: cardID,
                                exchangeID: exchangeID
                            )
                        }
                        self.haptics.replyFailed()
                        self.persistTriageState()
                        return
                    case .retryNeeded:
                        break
                    }
                }

                let deliveredSummary: String
                let badge: String
                switch submission {
                case .selection(let ordinals, _):
                    if isMultiple || ordinals.count != 1 {
                        _ = try await self.bridgeClient.submitCatchUpSelection(
                            id: targetID,
                            optionOrdinals: ordinals
                        )
                    } else {
                        _ = try await self.bridgeClient.submitCatchUpSelection(
                            id: targetID,
                            optionOrdinal: ordinals[0]
                        )
                    }
                    deliveredSummary = customReplySummary
                        ?? AppStrings.text("catchUpSelectionApplied", defaultValue: "선택을 반영했습니다.")
                    badge = AppStrings.text("catchUpBadgeAnswered", defaultValue: "답변 완료")
                case .rejectAllOpinion(let text):
                    _ = try await self.bridgeClient.submitCatchUpOpinion(
                        id: targetID,
                        text: text,
                        originID: idempotencyKey
                    )
                    deliveredSummary = customReplySummary ?? CatchUpCard.rejectAllDeliveredSummary
                    badge = AppStrings.text("catchUpBadgeReorganizeRequested", defaultValue: "재정리 요청")
                case .freeformReply(let text):
                    _ = try await self.bridgeClient.submitCatchUpOpinion(
                        id: targetID,
                        text: text,
                        originID: idempotencyKey
                    )
                    deliveredSummary = customReplySummary
                        ?? AppStrings.text("catchUpOpinionSent", defaultValue: "의견을 전달했습니다.")
                    badge = AppStrings.text("catchUpBadgeOpinionSent", defaultValue: "의견 전달")
                case .retrySkipped, .retryFailed:
                    let prompt = cardTitle.isEmpty
                        ? AppStrings.text("catchUpRetryPromptEmpty", defaultValue: "다시 실행해 주세요.")
                        : AppStrings.format("catchUpRetryPromptFormat", defaultValue: "%@ 작업을 다시 실행해 주세요.", cardTitle)
                    try await self.sendCardMessage(snapshotCard, text: prompt, originID: idempotencyKey)
                    deliveredSummary = customReplySummary
                        ?? AppStrings.text("catchUpRetryRequested", defaultValue: "다시 실행을 요청했습니다.")
                    badge = AppStrings.text("catchUpBadgeRetryRequested", defaultValue: "재실행 요청")
                }

                guard !Task.isCancelled else { return }
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.completeInlineReply(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        resultSummary: deliveredSummary,
                        updatedHeadlineBadge: badge,
                        keepsDecisionOpen: suppressDecisionLocally,
                        suppressDecisionLocally: suppressDecisionLocally
                    )
                }
                self.haptics.replySent()
                self.persistTriageState()
            } catch where Self.isCancellation(error) {
                return
            } catch {
                let info = Self.failureInfo(for: error)
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.failInlineReply(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        reason: info.reason,
                        uncertainDelivery: info.uncertainDelivery
                    )
                }
                self.haptics.replyFailed()
                self.persistTriageState()
            }
        }
    }

    private func flushAndDispatchExpired(now: Date) {
        let expired = engine.flushExpiredDispatches(now: now)
        guard !expired.isEmpty else { return }
        if demoMode != nil {
            for item in expired {
                engine.confirmDispatchedDecision(
                    cardID: item.cardID,
                    exchangeID: item.exchangeID,
                    submission: item.submission
                )
            }
            haptics.replySent()
            return
        }
        for item in expired {
            dispatchExpiredBridgeSubmission(item)
        }
    }

    private func dispatchExpiredBridgeSubmission(_ item: CatchUpDispatchedSubmission) {
        guard let card = engine.card(for: item.cardID) else { return }
        let targetID = card.bridgeTargetID
        let isMultiple = card.question?.multiple ?? false
        let isDecision = card.isDecisionCard
        let cardTitle = card.title
        let baselineReply = card.latestAgentReply

        enqueueReplyTask(for: item.cardID) {
            do {
                if item.checkBeforeRetry {
                    let isSelection: Bool
                    if case .selection = item.submission { isSelection = true } else { isSelection = false }
                    switch try await self.checkUncertainStatusBeforeRetry(
                        cardID: item.cardID,
                        isDecision: isDecision,
                        isSelection: isSelection,
                        baselineReply: baselineReply
                    ) {
                    case .alreadyResolved:
                        if isSelection {
                            self.engine.confirmDispatchedDecision(
                                cardID: item.cardID,
                                exchangeID: item.exchangeID,
                                submission: item.submission,
                                resultSummary: AppStrings.text("catchUpAlreadyApplied", defaultValue: "이미 반영된 내용을 확인했습니다."),
                                updatedHeadlineBadge: AppStrings.text("catchUpBadgeAnswered", defaultValue: "답변 완료")
                            )
                        } else if case .rejectAllOpinion = item.submission {
                            self.engine.confirmDispatchedDecision(
                                cardID: item.cardID,
                                exchangeID: item.exchangeID,
                                submission: item.submission,
                                resultSummary: CatchUpCard.rejectAllDeliveredSummary,
                                updatedHeadlineBadge: AppStrings.text("catchUpBadgeReorganizeRequested", defaultValue: "재정리 요청")
                            )
                        }
                        self.haptics.replySent()
                        self.persistTriageState()
                        return
                    case .decisionClosedElsewhere:
                        self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: self.reduceMotion)) {
                            self.engine.markOpinionDecisionClosedElsewhere(
                                cardID: item.cardID,
                                exchangeID: item.exchangeID
                            )
                        }
                        self.haptics.replyFailed()
                        self.persistTriageState()
                        return
                    case .retryNeeded:
                        break
                    }
                }

                let summary: String
                let badge: String
                switch item.submission {
                case .selection(let ordinals, _):
                    if isMultiple || ordinals.count != 1 {
                        _ = try await self.bridgeClient.submitCatchUpSelection(
                            id: targetID,
                            optionOrdinals: ordinals
                        )
                    } else {
                        _ = try await self.bridgeClient.submitCatchUpSelection(
                            id: targetID,
                            optionOrdinal: ordinals[0]
                        )
                    }
                    summary = AppStrings.text("catchUpSelectionApplied", defaultValue: "선택을 반영했습니다.")
                    badge = AppStrings.text("catchUpBadgeAnswered", defaultValue: "답변 완료")
                case .rejectAllOpinion(let text):
                    _ = try await self.bridgeClient.submitCatchUpOpinion(
                        id: targetID,
                        text: text,
                        originID: item.idempotencyKey
                    )
                    summary = CatchUpCard.rejectAllDeliveredSummary
                    badge = AppStrings.text("catchUpBadgeReorganizeRequested", defaultValue: "재정리 요청")
                case .freeformReply(let text):
                    _ = try await self.bridgeClient.submitCatchUpOpinion(
                        id: targetID,
                        text: text,
                        originID: item.idempotencyKey
                    )
                    summary = AppStrings.text("catchUpOpinionSent", defaultValue: "의견을 전달했습니다.")
                    badge = AppStrings.text("catchUpBadgeOpinionSent", defaultValue: "의견 전달")
                case .retrySkipped, .retryFailed:
                    let prompt = cardTitle.isEmpty
                        ? AppStrings.text("catchUpRetryPromptEmpty", defaultValue: "다시 실행해 주세요.")
                        : AppStrings.format("catchUpRetryPromptFormat", defaultValue: "%@ 작업을 다시 실행해 주세요.", cardTitle)
                    try await self.sendCardMessage(card, text: prompt, originID: item.idempotencyKey)
                    summary = AppStrings.text("catchUpRetryRequested", defaultValue: "다시 실행을 요청했습니다.")
                    badge = AppStrings.text("catchUpBadgeRetryRequested", defaultValue: "재실행 요청")
                }

                guard !Task.isCancelled else { return }
                self.engine.confirmDispatchedDecision(
                    cardID: item.cardID,
                    exchangeID: item.exchangeID,
                    submission: item.submission,
                    resultSummary: summary,
                    updatedHeadlineBadge: badge
                )
                self.haptics.replySent()
                self.persistTriageState()
            } catch where Self.isCancellation(error) {
                return
            } catch {
                let info = Self.failureInfo(for: error)
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: self.reduceMotion)) {
                    self.engine.failDispatchedDecision(
                        cardID: item.cardID,
                        exchangeID: item.exchangeID,
                        previousTriage: item.previousTriage,
                        reason: info.reason,
                        uncertainDelivery: info.uncertainDelivery
                    )
                }
                self.haptics.replyFailed()
                self.persistTriageState()
            }
        }
    }

    private func checkUncertainStatusBeforeRetry(
        cardID: String,
        isDecision: Bool,
        isSelection: Bool,
        baselineReply: String?
    ) async throws -> UncertainRetryCheckResult {
        let feed: CatchUpFeed
        do {
            feed = try await bridgeClient.fetchCatchUp()
        } catch {
            throw BridgeError.timedOut
        }
        loadErrorMessage = nil
        partialErrors = feed.partialErrors
        ownerSessionReady = feed.ownerSessionReady
        let snapshot = await bridgeClient.cachedSnapshot()
        let agentNames = Self.agentNameMap(from: snapshot.agents, locale: locale)
        let currentNow = Date()
        let mapped = feed.items.map { item in
            CatchUpCard.fromBridgeItem(item, agentName: agentNames[item.agentID], now: currentNow)
        }
        engine.mergeIncomingCards(mapped, removeAbsent: false)

        guard isDecision, let freshItem = feed.items.first(where: { $0.id == cardID }) else {
            return .retryNeeded
        }
        if freshItem.kind != .needsReply {
            return isSelection ? .alreadyResolved : .decisionClosedElsewhere
        }
        if !isSelection {
            let trimmedReply = freshItem.latestAgentReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedReply.isEmpty && trimmedReply != baselineReply {
                engine.deliverOpinionAgentReply(cardID: cardID, replyText: trimmedReply)
                return .alreadyResolved
            }
        }
        return .retryNeeded
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private static func failureInfo(for error: Error) -> (reason: String, uncertainDelivery: Bool) {
        if let bridgeError = error as? BridgeError {
            switch bridgeError {
            case .ownerSessionRequired:
                return (ownerSessionRequiredMessage, false)
            case .timedOut, .deliveryUnknown:
                return (uncertainDeliveryMessage, true)
            case .notPaired, .unauthorized:
                return (pairingRequiredMessage, false)
            default:
                return (confirmedSendFailureMessage, false)
            }
        }
        return (confirmedSendFailureMessage, false)
    }

    #if canImport(SwiftUI)
    private func applyAnimation(_ animation: Animation?, _ body: () -> Void) {
        withAnimation(animation, body)
    }

    private func withoutAnimation(_ body: () -> Void) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx, body)
    }
    #else
    private func applyAnimation(_ animation: Any?, _ body: () -> Void) {
        body()
    }

    private func withoutAnimation(_ body: () -> Void) {
        body()
    }
    #endif

    #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
    private func demoOpinionReplySummary(for cardID: String, text: String) -> String {
        CatchUpSampleData.demoOpinionReplySummary(for: engine.card(for: cardID), text: text)
    }

    private func runDemoFreeformReply(
        cardID: String,
        exchangeID: String,
        text: String,
        useReduceMotion: Bool
    ) {
        let shouldFail = simulateNextReplyFailure
        let shouldBeUncertain = simulateNextReplyUncertainDelivery
        simulateNextReplyFailure = false
        simulateNextReplyUncertainDelivery = false
        let replyText = demoOpinionReplySummary(for: cardID, text: text)

        enqueueReplyTask(for: cardID) {
            try? await Task.sleep(nanoseconds: 340_000_000)
            guard !Task.isCancelled else { return }

            if self.engine.currentCard?.id == cardID {
                self.applyAnimation(AppMotion.resolve(AppMotion.dismiss(duration: 0.24), reduceMotion: useReduceMotion)) {
                    self.syntheticSlideAsideOffset = CGSize(width: -520, height: -18)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
            }

            self.now = Date()
            self.flushAndDispatchExpired(now: self.now)
            self.withoutAnimation {
                _ = self.engine.advanceAfterOpinionSent(cardID: cardID, now: self.now)
                self.syntheticSlideAsideOffset = .zero
            }

            try? await Task.sleep(nanoseconds: 1_250_000_000)
            guard !Task.isCancelled else { return }

            if shouldFail || shouldBeUncertain {
                let reason = shouldBeUncertain
                    ? Self.uncertainDeliveryMessage
                    : (self.engine.card(for: cardID)?.simulatedFailureReason ?? Self.confirmedSendFailureMessage)
                self.draftsByCardID[cardID] = text
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.failOpinionSend(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        reason: reason,
                        uncertainDelivery: shouldBeUncertain
                    )
                }
                self.haptics.replyFailed()
                return
            }

            var updatedEvidence = self.engine.card(for: cardID)?.evidence
            if var ev = updatedEvidence,
               let warnIdx = ev.firstIndex(where: { $0.status == .warning }) {
                ev[warnIdx].status = .done
                ev[warnIdx].metric = AppStrings.text("catchUpDemoOrganized", defaultValue: "정리됨")
                updatedEvidence = ev
            }

            self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                self.engine.deliverOpinionAgentReply(
                    cardID: cardID,
                    exchangeID: exchangeID,
                    replyText: replyText,
                    updatedEvidence: updatedEvidence
                )
            }
            self.haptics.replySent()
        }
    }

    private func runDemoInlineDecision(
        cardID: String,
        exchangeID: String,
        suppressDecisionLocally: Bool,
        customReplySummary: String?,
        useReduceMotion: Bool
    ) {
        let shouldFail = simulateNextReplyFailure
        let shouldBeUncertain = simulateNextReplyUncertainDelivery
        simulateNextReplyFailure = false
        simulateNextReplyUncertainDelivery = false

        enqueueReplyTask(for: cardID) {
            try? await Task.sleep(nanoseconds: 380_000_000)
            guard !Task.isCancelled else { return }
            if shouldFail || shouldBeUncertain {
                let reason = shouldBeUncertain
                    ? Self.uncertainDeliveryMessage
                    : (self.engine.card(for: cardID)?.simulatedFailureReason ?? Self.confirmedSendFailureMessage)
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.failInlineReply(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        reason: reason,
                        uncertainDelivery: shouldBeUncertain
                    )
                }
                self.haptics.replyFailed()
                return
            }

            if let card = self.engine.card(for: cardID) {
                var progressiveEvidence = card.evidence
                if !suppressDecisionLocally {
                    for idx in progressiveEvidence.indices {
                        if progressiveEvidence[idx].status == .pending || progressiveEvidence[idx].status == .warning {
                            progressiveEvidence[idx].status = .done
                            progressiveEvidence[idx].metric = AppStrings.text("catchUpEvidenceDone", defaultValue: "완료")
                            if let cardIdx = self.engine.cards.firstIndex(where: { $0.id == cardID }) {
                                self.applyAnimation(AppMotion.resolve(AppMotion.celebrate, reduceMotion: useReduceMotion)) {
                                    self.engine.cards[cardIdx].evidence = progressiveEvidence
                                }
                            }
                            try? await Task.sleep(nanoseconds: 85_000_000)
                            guard !Task.isCancelled else { return }
                        }
                    }
                }
                let summaryText = customReplySummary
                    ?? card.simulatedReplySummary
                    ?? AppStrings.text("catchUpDemoApplied", defaultValue: "요청한 내용을 반영했습니다.")
                let badge = suppressDecisionLocally
                    ? AppStrings.text("catchUpBadgeReorganizeRequested", defaultValue: "재정리 요청")
                    : (card.simulatedReplyBadge ?? AppStrings.text("catchUpEvidenceDone", defaultValue: "완료"))
                self.applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: useReduceMotion)) {
                    self.engine.completeInlineReply(
                        cardID: cardID,
                        exchangeID: exchangeID,
                        resultSummary: summaryText,
                        updatedHeadlineBadge: badge,
                        updatedEvidence: progressiveEvidence,
                        keepsDecisionOpen: suppressDecisionLocally,
                        suppressDecisionLocally: suppressDecisionLocally
                    )
                }
                self.haptics.replySent()
            }
        }
    }
    #endif

    func completeActiveDemoChoreography(id: UUID) {
        guard activeDemoChoreography?.id == id else { return }
        activeDemoChoreography = nil
        let continuation = demoContinuation
        demoContinuation = nil
        continuation?.resume()
    }

    private func runDemoChoreography(kind: CatchUpDemoChoreography.Kind) async {
        guard let cardID = engine.currentCard?.id else { return }
        let run = CatchUpDemoChoreography(
            id: UUID(),
            cardID: cardID,
            kind: kind,
            startTime: Date.timeIntervalSinceReferenceDate
        )
        await withCheckedContinuation { continuation in
            demoContinuation?.resume()
            demoContinuation = continuation
            activeDemoChoreography = run
        }
    }

    func startMotionTourIfNeeded() {
        guard tourTask == nil else { return }
        if demoMode == .motionTourV3 {
            startMotionTourV3()
            return
        }
        if demoMode == .motionTourV2 {
            startMotionTourV2()
            return
        }
        guard demoMode == .motionTour else { return }
        tourTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            openDeck(reduceMotion: self.reduceMotion)

            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            if let first = engine.currentCard, let opt = first.question?.primaryRecommendedOption {
                applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: self.reduceMotion)) {
                    submitChoice(cardID: first.id, option: opt)
                }
            }

            try? await Task.sleep(nanoseconds: 1_700_000_000)
            guard !Task.isCancelled else { return }
            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .right,
                    fingerY: 0.56,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }
            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .left,
                    fingerY: 0.42,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            applyAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: self.reduceMotion)) {
                undoLastSwipe()
            }

            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }
            closeDeck(reduceMotion: self.reduceMotion)
        }
    }

    private func startMotionTourV3() {
        tourTask = Task {
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .right,
                    fingerY: 0.56,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .left,
                    fingerY: 0.42,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(kind: .pullBack(peakFraction: -0.17, fingerY: 0.50))

            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .right,
                    fingerY: 0.52,
                    beat1Duration: 0.18,
                    beat2Duration: AppMotion.SwipeChoreography.beat2FastFlickDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )
        }
    }

    private func startMotionTourV2() {
        tourTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .right,
                    fingerY: 0.56,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 850_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .left,
                    fingerY: 0.42,
                    beat1Duration: AppMotion.SwipeChoreography.beat1DemoDuration,
                    beat2Duration: AppMotion.SwipeChoreography.beat2DemoDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )

            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(kind: .pullBack(peakFraction: -0.18, fingerY: 0.50))

            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }

            #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
            if let card = engine.currentCard {
                await animateDemoVoiceOpinion(cardID: card.id, partials: CatchUpSampleData.demoVoicePartials())
            }
            #endif

            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }

            await runDemoChoreography(
                kind: .threeBeatSwipe(
                    direction: .right,
                    fingerY: 0.52,
                    beat1Duration: 0.18,
                    beat2Duration: AppMotion.SwipeChoreography.beat2FastFlickDuration,
                    beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
                )
            )
        }
    }

    private func animateDemoVoiceOpinion(cardID: String, partials: [String]) async {
        demoVoiceCardID = cardID
        demoVoiceDraft = ""
        applyAnimation(AppMotion.resolve(AppMotion.press, reduceMotion: self.reduceMotion)) {
            demoVoiceListening = true
        }
        try? await Task.sleep(nanoseconds: 260_000_000)
        if Task.isCancelled { return }

        for partial in partials {
            applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: self.reduceMotion)) {
                demoVoiceDraft = partial
            }
            try? await Task.sleep(nanoseconds: 320_000_000)
            if Task.isCancelled { return }
        }
        try? await Task.sleep(nanoseconds: 340_000_000)
        if Task.isCancelled { return }

        let finalText = partials.last ?? ""
        applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: self.reduceMotion)) {
            demoVoiceListening = false
            demoVoiceDraft = ""
            demoVoiceCardID = nil
            submitFreeformReply(cardID: cardID, text: finalText)
        }
    }

    private func startGraceTicker() {
        graceTask?.cancel()
        graceTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
                let tickNow = Date()
                now = tickNow
                flushAndDispatchExpired(now: tickNow)
                if engine.activePendingDispatch == nil {
                    break
                }
            }
        }
    }
}
