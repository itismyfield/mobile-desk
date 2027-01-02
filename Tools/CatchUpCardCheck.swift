import Foundation

@main
@MainActor
enum CatchUpCardCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let first = CatchUpDeckEngine.initialWindow

    static func main() async throws {
        var checks = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(name) }
            checks += 1
        }

        let allStatuses = AgentTaskStatus.allCases
        try check(allStatuses == [.inProgress, .needsReply, .stalled, .completed, .failed, .skipped], "unified task statuses")
        try check(AgentTaskStatus.inProgress.localizedLabel == "진행 중", "inProgress label")
        try check(AgentTaskStatus.needsReply.localizedLabel == "답이 필요함", "needsReply label")
        try check(AgentTaskStatus.completed.localizedLabel == "끝남", "completed label")
        try check(AgentTaskStatus.failed.localizedLabel == "실패", "failed label")
        try check(AgentTaskStatus.skipped.localizedLabel == "건너뜀", "skipped label")
        let stalled = CatchUpItem(
            id: "routine:stalled", kind: .stalled, agentID: "alpha", title: "", summary: "",
            createdAt: "", evidence: [], options: [], multiple: false, decisionRequestID: nil,
            latestAgentReply: nil, threadID: nil
        )
        try check(CatchUpCard.fromBridgeItem(stalled).status == .stalled, "mapped stalled status")
        try check(CatchUpCard.fromBridgeItem(stalled).title == "자동 작업", "unnamed automation title")

        let encoded = try JSONEncoder().encode(CatchUpSampleData.defaultDeck())
        let decoded = try JSONDecoder().decode([CatchUpCard].self, from: encoded)
        try check(decoded == CatchUpSampleData.defaultDeck(), "CatchUpCard Codable roundtrip")

        let emptyEngine = CatchUpDeckEngine(cards: [])
        try check(!emptyEngine.showsBundleBanner, "bundle hidden when count == 0")
        try check(emptyEngine.unseenCount == 0, "empty unseenCount == 0")
        try check(emptyEngine.summary.isAllClear, "empty summary isAllClear")

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let twoOpt = CatchUpSampleData.twoOptionReplyCard()
        let twoRight = twoOpt.swipeAction(for: .right)
        let twoLeft = twoOpt.swipeAction(for: .left)
        let twoUp = twoOpt.swipeAction(for: .up)
        try check(twoOpt.question?.primaryRecommendedOption?.recommendationBadgeText == "추천 86%", "recommendation badge keeps percent when present")
        try check(twoRight?.badgeTitle == "추천대로 · 지금 올리기", "2-opt right shows real recommended label")
        try check(twoRight?.badgeDetail == "추천 86%", "2-opt right badgeDetail shows 추천 86%")
        try check(twoRight?.hintLabel == "지금 올리기", "2-opt right hintLabel concise")
        try check(twoRight?.submission == .selection(ordinals: [1], labels: ["지금 올리기"]), "2-opt right submits ordinal 1")
        try check(twoLeft?.badgeTitle == "내일 오전 9시", "2-opt left shows real other label")
        try check(twoLeft?.tint == .caution, "2-opt left preserves red/terracotta tint")
        try check(twoLeft?.isRejectAction == false, "2-opt left is NOT a reject X action")
        try check(twoLeft?.submission == .selection(ordinals: [2], labels: ["내일 오전 9시"]), "2-opt left submits ordinal 2")
        try check(twoUp?.badgeTitle == "나중에 보기" && twoUp?.hintLabel == "나중에" && twoUp?.triageResult == .snoozed && twoUp?.submission == nil, "question swipe up defers")

        let threeOpt = CatchUpSampleData.threeOptionReplyCard()
        let threeRight = threeOpt.swipeAction(for: .right)
        let threeLeft = threeOpt.swipeAction(for: .left)
        try check(threeRight?.badgeTitle == "추천대로 · 가족 메모에 추가", "3-opt right shows recommended")
        try check(threeLeft?.badgeTitle == "모두 거절", "3-opt left shows 모두 거절")
        try check(threeLeft?.badgeDetail == "의견만 보내고 결정은 남겨 둠", "3-opt left badgeDetail uses clear Korean microcopy")
        try check(threeLeft?.isRejectAction == true, "3-opt left IS reject X action")
        try check(threeLeft?.submission == .rejectAllOpinion(text: "모두 거절"), "3-opt left submits rejectAllOpinion")

        let multi = CatchUpSampleData.multiSelectReplyCard()
        let multiRight = multi.swipeAction(for: .right)
        let multiLeft = multi.swipeAction(for: .left)
        try check(multi.question?.options.first?.recommendationBadgeText == "추천", "recommendation badge omits percent when nil")
        try check(multiRight?.submission == .selection(ordinals: [1, 2], labels: ["오래된 로그", "임시 스크린샷"]), "multi right selects all recommended")
        try check(multiLeft?.submission == .selection(ordinals: [], labels: []), "multi left selects none")
        try check(multiLeft?.badgeTitle == "모두 선택 안 함", "multi left label")
        try check(multiLeft?.badgeDetail == nil, "multi left omits redundant 선택 없이 확정")
        try check(multiLeft?.isRejectAction == true, "multi left IS reject X action")

        let pctOnly = CatchUpSampleData.percentOnlyRecommendedReplyCard()
        try check(pctOnly.question?.recommendedOptions.isEmpty == true, "pct-only has no explicit recommended flag")
        try check(pctOnly.question?.allowsDecisionSwipe == true, "pct-only falls back to highest recommendationPercent")
        try check(pctOnly.question?.primaryRecommendedOption?.id == "p1", "pct-only selects highest percent option")
        try check(pctOnly.swipeAction(for: .right)?.submission == .selection(ordinals: [1], labels: ["15분 간격"]), "pct-only right submits highest percent option")
        try check(pctOnly.swipeAction(for: .left)?.submission == .selection(ordinals: [2], labels: ["5분 간격"]), "pct-only left submits other option")

        let tied = CatchUpSampleData.tiedPercentReplyCard()
        try check(tied.question?.allowsDecisionSwipe == false, "tied recommendationPercent disables decision swipe")
        try check(tied.swipeAction(for: .right) == nil && tied.swipeAction(for: .left) == nil, "tied percent is button-only")

        let noRec = CatchUpSampleData.unrecommendedReplyCard()
        try check(noRec.question?.allowsDecisionSwipe == false, "no-rec disables decision swipe")
        try check(noRec.swipeAction(for: .right) == nil, "no-rec right swipe nil")
        try check(noRec.swipeAction(for: .left) == nil, "no-rec left swipe nil")
        try check(noRec.swipeAction(for: .up)?.triageResult == .snoozed, "no-rec up defer allowed")
        var noRecEngine = CatchUpDeckEngine(cards: [noRec])
        try check(noRecEngine.swipeCurrentCard(.right, in: first, now: t0) == nil, "no-rec engine refuses right swipe")
        try check(noRecEngine.swipeCurrentCard(.left, in: first, now: t0) == nil, "no-rec engine refuses left swipe")
        try check(noRecEngine.card(in: first)?.id == noRec.id, "no-rec card stays active")

        let windows = CatchUpStore(demoMode: .bundle, haptics: AppHaptics())
        let left = UUID(), right = UUID()
        windows.engine = CatchUpDeckEngine(cards: [twoOpt, threeOpt, CatchUpSampleData.doneCard()])
        windows.register(left, keeping: [left])
        windows.register(right, keeping: [left, right])
        windows.openDeck(in: left)
        windows.openDeck(in: right)
        windows.commitSwipe(.up, in: left)
        try check(windows.engine.card(in: left)?.id == threeOpt.id && windows.engine.card(in: right)?.id == twoOpt.id, "defer belongs to one window")
        try check(windows.engine.progressDots(in: left).firstIndex(where: \.isCurrent) == 1, "only the swiping window moves its dot")
        try check(windows.engine.progressDots(in: right).firstIndex(where: \.isCurrent) == 0, "the other window keeps its current dot")
        windows.undoLastSwipe(in: left)
        try check(windows.engine[left].completedPassSteps.isEmpty, "undo removes the matching step")
        try check(windows.engine.card(in: left)?.id == twoOpt.id && windows.engine.card(in: right)?.id == twoOpt.id, "undo restores only the first window")
        windows.commitSwipe(.up, in: left)
        windows.commitSwipe(.up, in: right)
        windows.undoLastSwipe(in: right)
        try check(!windows.engine[left].activeOrder.contains(twoOpt.id), "undo in one window preserves another window's defer")
        windows.undoLastSwipe(in: left)
        try check(windows.engine.card(in: left)?.id == twoOpt.id, "both windows can undo their own defer")
        try check(windows.engine.card(in: left)?.triage == .unread, "undoing both deferrals restores the original triage")
        windows.commitSwipe(.up, in: left)
        windows.commitSwipe(.right, in: left)
        try check(!windows.engine[right].activeOrder.contains(threeOpt.id), "a pending decision leaves other queues")
        try check(windows.engine.progressDots(in: right).count == 2 && windows.engine[right].progressCurrentPosition == 1, "removed decisions do not count as swipes in another window")
        try check(windows.engine.progressDots(in: left).map(\.triage).prefix(2) == [.snoozed, .pendingSend], "the sender retains its own swipe history")
        windows.undoLastSwipe(in: left)
        try check(windows.engine[right].activeOrder.last == threeOpt.id && windows.engine.card(in: left)?.id == threeOpt.id, "undo restores the other queue at the back")
        try check(windows.engine[right].progressTotal == 3, "restoring another queue does not count the same card twice")
        windows.undoLastSwipe(in: left)
        windows.engine.advanceAfterOpinionSent(cardID: twoOpt.id, in: left, now: t0)
        try check(windows.engine.card(in: left)?.id == threeOpt.id && windows.engine.card(in: right)?.id == twoOpt.id, "only the sending window advances")
        windows.engine.advanceAfterOpinionSent(cardID: twoOpt.id, in: nil, now: t0)
        try check(!windows.engine[right].activeOrder.contains(twoOpt.id), "a windowless opinion advances every open copy")
        for window in [left, right] {
            try check(windows.engine[window].completedPassSteps.map(\.cardID) == [twoOpt.id], "a voice opinion never double-counts a step")
        }
        windows.closeDeck(in: left)
        try check(windows.engine[right].isPresented, "closing one deck keeps the other open")

        var graceEngine = CatchUpDeckEngine(cards: [twoOpt, CatchUpSampleData.doneCard()], graceInterval: 3.5)
        let swiped = graceEngine.swipeCurrentCard(.right, in: first, now: t0)
        try check(swiped != nil, "decision swipe accepted")
        let pendingAID = graceEngine.activePendingDispatch?.id ?? ""
        try check(!pendingAID.isEmpty, "pending dispatch A has id")
        _ = graceEngine.swipeCurrentCard(.right, in: first, now: t0.addingTimeInterval(0.5))
        try check(graceEngine.card(for: CatchUpSampleData.doneCard().id)?.triage == .acknowledged, "card B acknowledged")
        let restoredA = graceEngine.undo(id: pendingAID, in: first, now: t0.addingTimeInterval(1.0))
        try check(restoredA?.id == twoOpt.id, "undo(id:) reverts Decision A specifically, not Card B")
        try check(graceEngine.card(for: CatchUpSampleData.doneCard().id)?.triage == .acknowledged, "Card B stays acknowledged when A is undone")
        try check(graceEngine.card(in: first)?.id == twoOpt.id, "restored A returns to front")
        try check(graceEngine.card(for: twoOpt.id)?.triage == .unread, "restored A triage back to unread")

        _ = graceEngine.swipeCurrentCard(.right, in: first, now: t0)
        try check(!graceEngine.canUndo(at: t0.addingTimeInterval(3.6), in: first) || graceEngine.undo(id: graceEngine.activePendingDispatch?.id ?? "x", in: first, now: t0.addingTimeInterval(3.6)) == nil, "cannot undo expired decision")
        let latePendingID = graceEngine.undoStack.last?.id ?? ""
        try check(graceEngine.undo(id: latePendingID, in: first, now: t0.addingTimeInterval(3.6)) == nil, "undo refuses already-dispatched decision")
        try check(graceEngine.card(for: twoOpt.id)?.triage == .pendingSend, "expired decision stays in-flight pendingSend until transport confirms")
        try check(graceEngine.card(for: twoOpt.id)?.exchanges.last?.agentReply == nil, "expired decision must NEVER fabricate fake delivered reply before transport confirms")
        if let pendingEx = graceEngine.card(for: twoOpt.id)?.exchanges.last,
           let submission = pendingEx.submission {
            graceEngine.confirmDispatchedDecision(cardID: twoOpt.id, exchangeID: pendingEx.id, submission: submission)
        }
        try check(graceEngine.card(for: twoOpt.id)?.triage == .answered, "dispatched decision marked answered only after transport confirmation")

        try check(graceEngine[first].completedPassSteps.last?.triage == .answered, "a confirmed swipe updates its pending dot")

        var sendingEngine = CatchUpDeckEngine(cards: [twoOpt, threeOpt])
        try check(sendingEngine.beginInlineReply(cardID: twoOpt.id, replyText: "내일 오전 9시"), "begin option decision send")
        try check(sendingEngine.card(for: twoOpt.id)?.isUnansweredQuestion == false, ".sending decision is not unanswered")
        let sendingRight = sendingEngine.card(for: twoOpt.id)?.swipeAction(for: .right)
        let sendingLeft = sendingEngine.card(for: twoOpt.id)?.swipeAction(for: .left)
        try check(sendingRight?.badgeTitle == "확인함" && sendingRight?.submission == nil && sendingRight?.triageResult == .acknowledged, "right swipe during .sending acknowledges without double-submit")
        try check(sendingLeft?.badgeTitle == "나중에 보기" && sendingLeft?.submission == nil && sendingLeft?.triageResult == .snoozed, "left swipe during .sending snoozes without double-submit")
        try check(sendingEngine.card(for: twoOpt.id)?.swipeAction(for: .up) == nil, "up swipe is not offered while .sending")
        let swipedWhileSending = sendingEngine.swipeCurrentCard(.right, in: first, now: t0)
        try check(swipedWhileSending?.submission == nil && sendingEngine.activePendingDispatch == nil && sendingEngine.card(in: first)?.id == threeOpt.id, "swiping while .sending advances cleanly without duplicate decision dispatch")

        var undoPreserveEngine = CatchUpDeckEngine(cards: [CatchUpSampleData.doneCard(), CatchUpSampleData.skippedCard()])
        let doneID = CatchUpSampleData.doneCard().id
        _ = undoPreserveEngine.swipeCurrentCard(.right, in: first, now: t0)
        _ = undoPreserveEngine.beginInlineReply(cardID: doneID, replyText: "로그 보여 줘", keepsDecisionOpen: true)
        undoPreserveEngine.completeInlineReply(cardID: doneID, resultSummary: "로그 첨부 완료", keepsDecisionOpen: true)
        let undoneDone = undoPreserveEngine.undo(in: first, now: t0.addingTimeInterval(0.5))
        try check(undoneDone?.id == doneID, "undo brings card back")
        try check(undoPreserveEngine.card(for: doneID)?.triage == .unread, "undo restores triage only")
        try check(undoPreserveEngine.card(for: doneID)?.exchanges.last?.agentReply == "로그 첨부 완료", "undo preserves finished reply instead of overwriting with stale snapshot")

        var rejectEngine = CatchUpDeckEngine(cards: [threeOpt], graceInterval: 3.5)
        _ = rejectEngine.swipeCurrentCard(.left, in: first, now: t0)
        let rejectDispatches = rejectEngine.flushExpiredDispatches(now: t0.addingTimeInterval(4.0))
        try check(rejectDispatches.count == 1, "expired reject swipe produces 1 dispatch")
        try check(rejectEngine.card(for: threeOpt.id)?.suppressedDecisionLocally == false, "rejectAllOpinion must not suppress before transport confirms")
        rejectEngine.confirmDispatchedDecision(
            cardID: rejectDispatches[0].cardID,
            exchangeID: rejectDispatches[0].exchangeID,
            submission: rejectDispatches[0].submission
        )
        let rejectedCard = rejectEngine.card(for: threeOpt.id)
        try check(rejectedCard?.suppressedDecisionLocally == true, "3-opt rejectAllOpinion marks card locally suppressed after transport confirms")
        try check(rejectedCard?.isUnansweredQuestion == false, "suppressed rejectAllOpinion is not re-counted as unanswered")
        try check(rejectedCard?.needsAttentionInBundle == false, "suppressed rejectAllOpinion does not re-surface in bundle")
        try check(rejectedCard?.exchanges.last?.agentReply == CatchUpCard.rejectAllDeliveredSummary, "rejectAllOpinion shows exact message inside card")
        try check(rejectEngine.summary.unansweredReplyCount == 0, "suppressed rejected decision not in 답할 것")
        rejectEngine.mergeIncomingCards([threeOpt])
        try check(rejectEngine[first].activeOrder.isEmpty && rejectEngine.unseenCount == 0, "still-open rejected decision is NOT re-surfaced on incoming sync")

        var opinionEngine = CatchUpDeckEngine(cards: [twoOpt, threeOpt])
        let exID = opinionEngine.beginInlineExchange(cardID: twoOpt.id, replyText: "릴리스 노트 먼저 정리해 줘", keepsDecisionOpen: true)
        try check(exID != nil, "opinion exchange begins")
        try check(opinionEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0), "opinion send slides card aside and advances")
        try check(opinionEngine.card(in: first)?.id == threeOpt.id, "immediately advances to next card without waiting")
        try check(opinionEngine.card(for: twoOpt.id)?.triage == .awaitingAgentReply, "asked card marked awaitingAgentReply")
        try check(opinionEngine.card(for: twoOpt.id)?.isUnansweredQuestion == true, "needsReply stays unanswered after opinion/question")
        try check(opinionEngine.summary.awaitingAgentReplyCount == 1, "summary counts 1 awaitingAgentReply")
        try check(opinionEngine.summary.headlineText.contains("답 기다리는 중 1개"), "summary text shows 답 기다리는 중 1개")

        let undoAsked = opinionEngine.undo(in: first, now: t0.addingTimeInterval(0.3))
        try check(undoAsked?.id == twoOpt.id, "cf030a3f #5: undo brings back asked card")
        try check(opinionEngine.card(for: twoOpt.id)?.triage == .awaitingAgentReply, "cf030a3f #5: undo does NOT cancel already-sent question")
        _ = opinionEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0.addingTimeInterval(0.4))
        try check(opinionEngine.card(in: first)?.id == threeOpt.id, "back on next card")

        opinionEngine.deliverOpinionAgentReply(
            cardID: twoOpt.id,
            exchangeID: exID,
            replyText: "릴리스 노트를 정리했습니다."
        )
        try check(opinionEngine.card(in: first)?.id == threeOpt.id, "cf030a3f #3: arriving reply NEVER interrupts currently viewed card")
        try check(opinionEngine[first].activeOrder.last == twoOpt.id, "cf030a3f #3: returned card appended to BACK of deck")
        try check(opinionEngine.card(for: twoOpt.id)?.triage == .agentReplyArrived, "returned card marked agentReplyArrived")
        try check(opinionEngine.card(for: twoOpt.id)?.latestReturnedAgentExchange?.agentReply == "릴리스 노트를 정리했습니다.", "returned card exposes agent reply prominently")
        try check(opinionEngine.card(for: twoOpt.id)?.swipeAction(for: .right) != nil, "returned needsReply card remains decidable via swipe")

        var summaryWaitEngine = CatchUpDeckEngine(cards: [twoOpt])
        let waitExID = summaryWaitEngine.beginInlineExchange(cardID: twoOpt.id, replyText: "잠깐 확인", keepsDecisionOpen: true)
        _ = summaryWaitEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0)
        try check(summaryWaitEngine[first].activeOrder.isEmpty, "deck finished while reply pending")
        try check(summaryWaitEngine.summary.headlineText == "답 기다리는 중 1개", "summary shows 답 기다리는 중 1개")
        try check(summaryWaitEngine.showsBundleBanner, "bundle stays visible while awaiting reply")
        summaryWaitEngine.deliverOpinionAgentReply(cardID: twoOpt.id, exchangeID: waitExID, replyText: "확인 완료했습니다.")
        try check(summaryWaitEngine.summary.arrivedAgentReplyCount == 1, "summary switches to arrivedAgentReplyCount == 1")
        try check(summaryWaitEngine.summary.headlineText == "새 답 1개", "summary text switches to 새 답 1개")
        summaryWaitEngine.reopenRemaining(in: first)
        try check(summaryWaitEngine.card(in: first)?.id == twoOpt.id, "reopenRemaining opens arrived reply card")

        var failOpinionEngine = CatchUpDeckEngine(cards: [twoOpt, threeOpt])
        let failExID = failOpinionEngine.beginInlineExchange(cardID: twoOpt.id, replyText: "배포 일정 확인해 줘", keepsDecisionOpen: true)
        _ = failOpinionEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0)
        failOpinionEngine.failOpinionSend(cardID: twoOpt.id, exchangeID: failExID, reason: "네트워크 끊김")
        try check(failOpinionEngine.card(in: first)?.id == twoOpt.id, "cf030a3f #5: failed opinion send returns card to deck")
        try check(failOpinionEngine.card(for: twoOpt.id)?.failedDraftText == "배포 일정 확인해 줘", "cf030a3f #5: failed opinion preserves user draft text")
        try check(failOpinionEngine.card(for: twoOpt.id)?.triage == .unread, "cf030a3f #5: failed opinion restores previous triage")

        var inlineEngine = CatchUpDeckEngine(cards: [CatchUpSampleData.skippedCard(), CatchUpSampleData.doneCard()])
        let skippedID = CatchUpSampleData.skippedCard().id
        try check(inlineEngine.beginInlineReply(cardID: skippedID, replyText: "다시 해 줘"), "begin inline reply")
        try check(inlineEngine.card(in: first)?.id == skippedID, "inline reply stays on same card")
        inlineEngine.failInlineReply(cardID: skippedID, reason: "일시 오류")
        if case .failed(let text, let reason) = inlineEngine.card(for: skippedID)?.replyPhase {
            try check(text == "다시 해 줘" && reason == "일시 오류", "failed phase keeps text and reason")
        } else {
            throw Failure("expected failed reply phase")
        }
        try check(inlineEngine.beginInlineReply(cardID: skippedID, replyText: "다시 해 줘"), "retry failed reply")
        inlineEngine.completeInlineReply(cardID: skippedID, resultSummary: "정리 완료", updatedHeadlineBadge: "정리 완료")
        try check(inlineEngine.card(in: first)?.id == skippedID, "completed inline reply still stays on same card")
        try check(inlineEngine.card(for: skippedID)?.status == .completed, "skipped card transitions to completed inline")
        try check(inlineEngine.undo(in: first, now: t0) == nil, "undo does not retract direct inline reply")

        let summaryEngine = CatchUpSampleData.summaryDemoEngine(now: t0)
        try check(summaryEngine[first].activeOrder.isEmpty, "summary deck pass finished")
        try check(summaryEngine.summary.snoozedCount == 1, "1 snoozed non-question card")
        try check(summaryEngine.summary.unansweredReplyCount == 1, "1 unanswered deferred question")
        try check(summaryEngine.summary.totalRemainingCount == 2, "2 total remaining")
        try check(summaryEngine.showsBundleBanner, "bundle shown while remaining > 0")

        var clearEngine = CatchUpDeckEngine(cards: [CatchUpSampleData.doneCard()])
        _ = clearEngine.swipeCurrentCard(.right, in: first, now: t0)
        try check(!clearEngine.showsBundleBanner, "bundle hidden once all cards acknowledged")
        try check(clearEngine.summary.isAllClear, "all clear summary")

        let haptics = AppHaptics()
        try check(AppHaptics.discreteUsesSystemFeedbackGenerator == true, "discrete haptics use UIFeedbackGenerator")
        try check(AppHaptics.allowsHapticsDuringRecording == true, "haptics enabled during recording")
        try check(AppHaptics.holdContinuousBaseIntensity == 1.0, "continuous base intensity is 1.0 so ramp scales up")
        try check(AppHaptics.holdUsesLooping == true, "press-and-hold loops without 5s silent cap")
        try check(AppHaptics.holdRampIntensity(for: 0.0) < AppHaptics.holdRampIntensity(for: 0.5) && AppHaptics.holdRampIntensity(for: 0.5) < AppHaptics.holdRampIntensity(for: 1.0), "hold ramp increases monotonically from 0.15 to 1.0")
        haptics.resetRecordedEvents()
        haptics.swipeThresholdCrossed()
        haptics.swipeThresholdRetreated()
        haptics.swipeCommitted(direction: .right)
        haptics.swipeCommitted(direction: .left)
        haptics.swipeCommitted(direction: .up)
        haptics.swipeExitStarted()
        haptics.gestureModeChanged()
        haptics.undo()
        haptics.replySent()
        haptics.replyFailed()
        try check(
            haptics.recordedEvents == [
                .swipeThresholdCrossed,
                .swipeThresholdRetreated,
                .swipeCommitRight,
                .swipeCommitLeft,
                .swipeCommitUp,
                .swipeExitStarted,
                .gestureModeChanged,
                .undo,
                .replySent,
                .replyFailed
            ],
            "AppHaptics records distinct swipe, beat3 exit, gestureModeChanged, undo, and reply events"
        )

        let interleaved = [
            CatchUpSampleData.doneCard(),
            twoOpt,
            CatchUpSampleData.skippedCard(),
            threeOpt
        ]
        var groupedEngine = CatchUpDeckEngine(cards: interleaved)
        try check(
            groupedEngine[first].activeOrder == [twoOpt.id, threeOpt.id, CatchUpSampleData.doneCard().id, CatchUpSampleData.skippedCard().id],
            "Principle #4: needsReply cards grouped first before completed/skipped"
        )
        try check(
            !CatchUpDeckEngine.didGestureCategoryChange(from: twoOpt, to: threeOpt),
            "Principle #4: decision -> decision does not fire gestureModeChanged"
        )
        try check(
            CatchUpDeckEngine.didGestureCategoryChange(from: threeOpt, to: CatchUpSampleData.doneCard()),
            "Principle #4: decision -> review fires gestureModeChanged"
        )
        try check(
            !CatchUpDeckEngine.didGestureCategoryChange(from: CatchUpSampleData.doneCard(), to: CatchUpSampleData.skippedCard()),
            "Principle #4: review -> review does not fire gestureModeChanged"
        )
        let groupedExID = groupedEngine.beginInlineExchange(cardID: twoOpt.id, replyText: "확인 부탁", keepsDecisionOpen: true)
        _ = groupedEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0)
        groupedEngine.deliverOpinionAgentReply(cardID: twoOpt.id, exchangeID: groupedExID, replyText: "정리했습니다.")
        try check(
            groupedEngine[first].activeOrder.last == twoOpt.id,
            "Principle #4 + cf030a3f: returned reply card stays at back of deck"
        )
        if let returnedCard = groupedEngine.card(for: twoOpt.id) {
            try check(
                CatchUpDeckEngine.didGestureCategoryChange(from: CatchUpSampleData.skippedCard(), to: returnedCard),
                "Principle #4: review -> returned decision fires gestureModeChanged"
            )
        } else {
            throw Failure("expected returned card")
        }

        let refWidth = 393.0
        let threshold = AppMotion.SwipeChoreography.thresholdDistance(referenceWidth: refWidth)
        try check(abs(threshold - refWidth * 0.22) < 0.01, "threshold is 22% screen width")
        try check(AppMotion.SwipeChoreography.fillProgress(horizontalOffset: threshold, referenceWidth: refWidth) == 1.0, "full fill 1.0 right at 22% threshold")
        let linearPart = AppMotion.SwipeChoreography.stickyHorizontalOffset(rawTranslation: threshold * 0.5, referenceWidth: refWidth)
        try check(abs(linearPart - threshold * 0.5) < 0.01, "1:1 tracking well before threshold")
        let dampedPart = AppMotion.SwipeChoreography.stickyHorizontalOffset(rawTranslation: threshold * 1.4, referenceWidth: refWidth)
        try check(dampedPart > threshold && dampedPart < threshold * 1.4, "sticky magnetic damping near threshold")
        try check(AppMotion.SwipeChoreography.beat2Duration(flickBoost: 20) == 0.16, "normal drag beat2 is 0.16s")
        try check(AppMotion.SwipeChoreography.beat2Duration(flickBoost: 180) == 0.10, "fast flick beat2 is 0.10s")
        try check(AppMotion.SwipeChoreography.beat2NormalDuration + AppMotion.SwipeChoreography.beat3ExitDuration <= 0.50, "total post-release <= 0.50s")

        let b1Sample = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.14, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        let b2Start = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.29, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        let b2End = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.44, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        let b3Early = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.48, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        let b3Mid = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.55, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        let b3Late = AppMotion.SwipeChoreography.evaluateHorizontal(
            elapsed: 0.62, sign: 1, referenceWidth: refWidth, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.17, beat3Duration: 0.20
        )
        try check(b1Sample.phase == .beat1Push && b1Sample.fillProgress > 0 && b1Sample.fillProgress < 1, "beat1 push progresses fill")
        try check(b2Start.phase == .beat2Hold && b2Start.fillProgress == 1.0 && b2End.fillProgress == 1.0, "beat2 hold stays at 100% fill")
        let microDriftPct = (b2End.offsetX - b2Start.offsetX) / refWidth * 100.0
        try check(microDriftPct > 1.5 && microDriftPct < 3.5, "beat2 micro-drift is ~2-3% screen width")
        try check(b3Early.phase == .beat3Exit && b3Late.phase == .beat3Exit, "beat3 exit phase")
        try check((b3Late.offsetX - b3Mid.offsetX) > (b3Mid.offsetX - b3Early.offsetX), "beat3 accelerates monotonically")

        let upExitOffset = AppMotion.SwipeChoreography.verticalExitOffset(screenHeight: 852.0)
        try check(upExitOffset * AppMotion.SwipeChoreography.verticalOffsetScale > 852.0, "upward swipe visual exit clears full screen height after 0.45 multiplier")
        let upCompleted = AppMotion.SwipeChoreography.evaluateVerticalUp(
            elapsed: 0.70, startX: 0, startY: 0,
            beat1Duration: 0.28, beat2Duration: 0.16, beat3Duration: 0.20,
            screenHeight: 852.0
        )
        try check(upCompleted.phase == .completed && abs(upCompleted.offsetY) * AppMotion.SwipeChoreography.verticalOffsetScale > 852.0, "evaluateVerticalUp reaches off-screen top clearance")

        haptics.resetRecordedEvents()
        haptics.beginHold(expectedDuration: 0.7)
        haptics.updateHold(progress: 0.35)
        haptics.updateHold(progress: 0.82)
        haptics.completeHold()
        try check(
            haptics.recordedEvents == [.holdBegan, .holdProgressed(30), .holdProgressed(80), .holdCompleted],
            "AppHaptics press-and-hold completion ramp"
        )

        haptics.resetRecordedEvents()
        haptics.beginHold(expectedDuration: 0.7)
        haptics.updateHold(progress: 0.42)
        haptics.cancelHold(progressAtRelease: 0.42)
        try check(
            haptics.recordedEvents == [.holdBegan, .holdProgressed(40), .holdCancelled],
            "AppHaptics press-and-hold early release cancellation"
        )

        let bridgeChecks = try await runRealBridgeIntegrationChecks()
        checks += bridgeChecks

        var dotEngine = CatchUpDeckEngine(cards: [twoOpt, threeOpt, CatchUpSampleData.doneCard()])
        try check(
            dotEngine.progressDots(in: first).count == 3 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 0,
            "initial 1/3 shows 3 dots with index 0 highlighted"
        )
        _ = dotEngine.swipeCurrentCard(.right, in: first, now: t0)
        try check(
            dotEngine[first].progressCurrentPosition == 2 && dotEngine[first].progressTotal == 3
                && dotEngine.progressDots(in: first).count == 3 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 1,
            "after first swipe 2/3 shows 3 dots with index 1 highlighted"
        )
        let dotExID = dotEngine.beginInlineExchange(cardID: threeOpt.id, replyText: "질문 있어요", keepsDecisionOpen: true)
        _ = dotEngine.advanceAfterOpinionSent(cardID: threeOpt.id, in: first, now: t0.addingTimeInterval(0.2))
        try check(
            dotEngine[first].progressCurrentPosition == 3 && dotEngine[first].progressTotal == 3
                && dotEngine.progressDots(in: first).count == 3 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 2
                && dotEngine.progressDots(in: first)[1].triage == .awaitingAgentReply,
            "after sending question 3/3 shows 3 dots with index 2 highlighted and question step blue"
        )
        dotEngine.deliverOpinionAgentReply(cardID: threeOpt.id, exchangeID: dotExID, replyText: "정리했습니다.")
        try check(
            dotEngine[first].progressCurrentPosition == 3 && dotEngine[first].progressTotal == 4
                && dotEngine.progressDots(in: first).count == 4 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 2
                && dotEngine.progressDots(in: first)[3].triage == .agentReplyArrived,
            "after reply arrives 3/4 shows 4 dots with index 2 highlighted and returned card at dot 3"
        )
        _ = dotEngine.swipeCurrentCard(.right, in: first, now: t0.addingTimeInterval(1.0))
        try check(
            dotEngine[first].progressCurrentPosition == 4 && dotEngine[first].progressTotal == 4
                && dotEngine.progressDots(in: first).count == 4 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 3,
            "advancing to 4/4 shows 4 dots with last dot highlighted"
        )
        _ = dotEngine.undo(in: first, now: t0.addingTimeInterval(1.2))
        try check(
            dotEngine[first].progressCurrentPosition == 3 && dotEngine[first].progressTotal == 4
                && dotEngine.progressDots(in: first).count == 4 && dotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 2,
            "undoing from 4/4 restores 3/4 dots and index 2"
        )

        var reorderedDotEngine = CatchUpDeckEngine(cards: [CatchUpSampleData.doneCard(), twoOpt])
        try check(
            reorderedDotEngine[first].progressCurrentPosition == 1 && reorderedDotEngine[first].progressTotal == 2
                && reorderedDotEngine.progressDots(in: first).count == 2 && reorderedDotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 0,
            "reordered initial queue highlights first dot for 1/2"
        )
        _ = reorderedDotEngine.swipeCurrentCard(.up, in: first, now: t0)
        _ = reorderedDotEngine.swipeCurrentCard(.right, in: first, now: t0.addingTimeInterval(0.2))
        reorderedDotEngine.reopenRemaining(in: first)
        try check(
            reorderedDotEngine[first].progressCurrentPosition == 1 && reorderedDotEngine[first].progressTotal == 1
                && reorderedDotEngine.progressDots(in: first).count == 1 && reorderedDotEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 0,
            "reopenRemaining resets progress dots to remaining cards only"
        )

        var emptyFailEngine = CatchUpDeckEngine(cards: [twoOpt])
        let emptyFailEx = emptyFailEngine.beginInlineExchange(cardID: twoOpt.id, replyText: "확인", keepsDecisionOpen: true)
        _ = emptyFailEngine.advanceAfterOpinionSent(cardID: twoOpt.id, in: first, now: t0)
        emptyFailEngine.failOpinionSend(cardID: twoOpt.id, exchangeID: emptyFailEx, reason: "실패")
        try check(
            emptyFailEngine[first].progressCurrentPosition == 1 && emptyFailEngine[first].progressTotal == 1
                && emptyFailEngine.progressDots(in: first).count == 1 && emptyFailEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 0,
            "failed opinion on empty activeOrder restores single highlighted dot"
        )

        var twelveEngine = CatchUpDeckEngine(cards: CatchUpSampleData.twelveCardDeck())
        try check(
            twelveEngine[first].progressCurrentPosition == 1 && twelveEngine[first].progressTotal == 12
                && twelveEngine.progressDots(in: first).count == 12 && twelveEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 0,
            "12-card deck starts at 1/12 with 12 dots and index 0 highlighted"
        )
        _ = twelveEngine.swipeCurrentCard(.right, in: first, now: t0)
        let twelveExID = twelveEngine.beginInlineExchange(cardID: threeOpt.id, replyText: "확인 부탁", keepsDecisionOpen: true)
        _ = twelveEngine.advanceAfterOpinionSent(cardID: threeOpt.id, in: first, now: t0.addingTimeInterval(0.2))
        twelveEngine.deliverOpinionAgentReply(cardID: threeOpt.id, exchangeID: twelveExID, replyText: "정리했습니다.")
        try check(
            twelveEngine[first].progressCurrentPosition == 3 && twelveEngine[first].progressTotal == 13
                && twelveEngine.progressDots(in: first).count == 13 && twelveEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 2
                && twelveEngine.progressDots(in: first)[12].cardID == threeOpt.id && twelveEngine.progressDots(in: first)[12].triage == .agentReplyArrived,
            "after question reply on 12-card deck, 3/13 shows all 13 dots with index 2 highlighted"
        )
        for step in 1...5 {
            _ = twelveEngine.swipeCurrentCard(.right, in: first, now: t0.addingTimeInterval(Double(step)))
        }
        try check(
            twelveEngine[first].progressCurrentPosition == 8 && twelveEngine[first].progressTotal == 13
                && twelveEngine.progressDots(in: first).count == 13 && twelveEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 7,
            "advancing to 8/13 keeps all 13 dots with index 7 (8th dot) highlighted"
        )
        for step in 6...10 {
            _ = twelveEngine.swipeCurrentCard(.right, in: first, now: t0.addingTimeInterval(Double(step)))
        }
        try check(
            twelveEngine[first].progressCurrentPosition == 13 && twelveEngine[first].progressTotal == 13
                && twelveEngine.progressDots(in: first).count == 13 && twelveEngine.progressDots(in: first).firstIndex(where: \.isCurrent) == 12,
            "advancing to 13/13 keeps all 13 dots with index 12 (last dot) highlighted"
        )

        try check(
            twoRight?.accessibilityHintText == "오른쪽으로 밀어도 됩니다"
                && twoLeft?.accessibilityHintText == "왼쪽으로 밀어도 됩니다"
                && twoUp?.accessibilityHintText == "위로 밀어도 됩니다",
            "swipe actions expose directional accessibility hints"
        )

        print("CatchUpCardCheck passed \(checks) checks")
    }

    private actor FakeCatchUpBridgeTransport {
        enum Mode: Sendable {
            case ownerSessionRequired
            case confirmedFailure
            case conflict
            case timedOut
            case gateway502
            case gateway504
            case ok
            case idempotentReplayFalse
        }

        var mode: Mode = .ownerSessionRequired
        var failCatchUpFetch = false
        var emptyCatchUpWithPartialError = false
        var partialErrorOnFetch = false
        var threadCardIncluded = false
        var decision1Completed = false
        var decision3Completed = false
        var decision1AgentReply: String? = nil
        var selectionPostCount = 0
        var opinionPostCount = 0
        var messagePostCount = 0
        var opinionIdempotencyKeys: [String] = []
        var messageTexts: [String] = []
        var messageOriginIDs: [String] = []
        var messageChannelIDs: [String?] = []
        var fetchCatchUpCount = 0
        var postDelayNanoseconds: UInt64 = 0
        var executionTrace: [String] = []

        func setMode(_ newMode: Mode) { mode = newMode }
        func setFailCatchUpFetch(_ value: Bool) { failCatchUpFetch = value }
        func setEmptyCatchUpWithPartialError(_ value: Bool) { emptyCatchUpWithPartialError = value }
        func setPartialErrorOnFetch(_ value: Bool) { partialErrorOnFetch = value }
        func setThreadCardIncluded(_ value: Bool) { threadCardIncluded = value }
        func setDecision1Completed(_ value: Bool) { decision1Completed = value }
        func setDecision3Completed(_ value: Bool) { decision3Completed = value }
        func setDecision1AgentReply(_ reply: String?) { decision1AgentReply = reply }
        func setPostDelayNanoseconds(_ value: UInt64) { postDelayNanoseconds = value }
        func clearTrace() { executionTrace = [] }
        func trace() -> [String] { executionTrace }
        func counts() -> (fetch: Int, selection: Int, opinion: Int, keys: [String]) {
            (fetchCatchUpCount, selectionPostCount, opinionPostCount, opinionIdempotencyKeys)
        }

        func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
            guard let url = request.url, let method = request.httpMethod else {
                throw Failure("missing request url/method")
            }
            func respond(_ status: Int, _ json: String) -> (Data, URLResponse) {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
                )!
                return (Data(json.utf8), resp)
            }

            if method == "GET" && url.path == "/api/mobile/v1/catchup" {
                fetchCatchUpCount += 1
                if failCatchUpFetch {
                    throw URLError(.cannotConnectToHost)
                }
                if emptyCatchUpWithPartialError {
                    return respond(200, #"""
                    {
                      "owner_session_ready": true,
                      "partial_errors": [{"source": "decisions_open", "reason": "HTTP 503"}],
                      "items": []
                    }
                    """#)
                }
                let kind1 = decision1Completed ? "completed" : "needs_reply"
                let kind3 = decision3Completed ? "completed" : "needs_reply"
                let replyJSON: String
                if let r = decision1AgentReply {
                    replyJSON = "\"\(r)\""
                } else {
                    replyJSON = "null"
                }
                let threadCard = threadCardIncluded ? #"""
                    {
                      "id": "routine:run-thread",
                      "kind": "stalled",
                      "agent_id": "beta",
                      "title": "로그 정리",
                      "summary": "응답 없음",
                      "created_at": "2026-12-31T00:30:00Z",
                      "evidence": [],
                      "options": [],
                      "multiple": false,
                      "decision_request_id": null,
                      "latest_agent_reply": null,
                      "thread_id": "beta-thread"
                    },
                    """# : ""
                let partialJSON = partialErrorOnFetch
                    ? #"[{"source":"routines_today","reason":"HTTP 503"}]"#
                    : "[]"
                let json = """
                {
                  "owner_session_ready": \((mode == .ok || mode == .idempotentReplayFalse) ? "true" : "false"),
                  "partial_errors": \(partialJSON),
                  "items": [
                    \(threadCard)
                    {
                      "id": "decision:req-1",
                      "kind": "\(kind1)",
                      "agent_id": "alpha",
                      "title": "배포 채널 선택",
                      "summary": "내부 테스트 먼저 할까요?",
                      "created_at": "2026-12-31T04:10:00Z",
                      "evidence": ["검증 완료", "릴리스 노트 대기"],
                      "options": [
                        {"ordinal": 1, "label": "내부 테스트", "detail": "팀 기기에만 설치합니다.", "recommended": true, "recommendation_percent": 85},
                        {"ordinal": 2, "label": "전체 배포", "recommended": false, "recommendation_percent": 15}
                      ],
                      "multiple": false,
                      "decision_request_id": "req-1",
                      "latest_agent_reply": \(replyJSON),
                      "thread_id": "thr-1"
                    },
                    {
                      "id": "decision:req-3",
                      "kind": "\(kind3)",
                      "agent_id": "alpha",
                      "title": "공유 위치 선택",
                      "summary": "장보기 목록을 어디에 둘까요?",
                      "created_at": "2026-12-31T04:05:00Z",
                      "evidence": ["8개 품목"],
                      "options": [
                        {"ordinal": 1, "label": "가족 메모", "recommended": true, "recommendation_percent": 70},
                        {"ordinal": 2, "label": "미리 알림", "recommended": false, "recommendation_percent": 20},
                        {"ordinal": 3, "label": "대화창만", "recommended": false, "recommendation_percent": 10}
                      ],
                      "multiple": false,
                      "decision_request_id": "req-3",
                      "latest_agent_reply": null,
                      "thread_id": "thr-3"
                    },
                    {
                      "id": "routine:run-done",
                      "kind": "completed",
                      "agent_id": "alpha",
                      "title": "아침 브리핑",
                      "summary": "요약 완료",
                      "created_at": "2026-12-31T03:00:00Z",
                      "evidence": [],
                      "options": [],
                      "multiple": false,
                      "decision_request_id": null,
                      "latest_agent_reply": null,
                      "thread_id": null
                    },
                    {
                      "id": "routine:run-fail",
                      "kind": "failed",
                      "agent_id": "beta",
                      "title": "센서 점검",
                      "summary": "느린 응답",
                      "created_at": "2026-12-31T02:00:00Z",
                      "evidence": ["느린 응답"],
                      "options": [],
                      "multiple": false,
                      "decision_request_id": null,
                      "latest_agent_reply": null,
                      "thread_id": "beta-cdx"
                    },
                    {
                      "id": "routine:run-skip",
                      "kind": "skipped",
                      "agent_id": "alpha",
                      "title": "캐시 정리",
                      "summary": "빌드 중이라 건너뜀",
                      "created_at": "2026-12-31T01:00:00Z",
                      "evidence": [],
                      "options": [],
                      "multiple": false,
                      "decision_request_id": null,
                      "latest_agent_reply": null,
                      "thread_id": null
                    }
                  ]
                }
                """
                return respond(200, json)
            }

            if method == "POST" && url.path.hasSuffix("/selection") {
                selectionPostCount += 1
                executionTrace.append("start:selection:\(url.path)")
                if postDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: postDelayNanoseconds)
                }
                executionTrace.append("end:selection:\(url.path)")
                switch mode {
                case .ownerSessionRequired:
                    return respond(403, #"{"error":"owner_session_required","action":"pair_owner_session"}"#)
                case .confirmedFailure:
                    return respond(500, #"{"error":"internal"}"#)
                case .conflict:
                    return respond(409, #"{"error":"conflict"}"#)
                case .timedOut:
                    throw URLError(.timedOut)
                case .gateway502:
                    return respond(502, #"{"error":"bad_gateway"}"#)
                case .gateway504:
                    return respond(504, #"{"error":"gateway_timeout"}"#)
                case .ok:
                    return respond(201, #"{"recorded":true,"lifecycle":"closed"}"#)
                case .idempotentReplayFalse:
                    return respond(200, #"{"recorded":false,"lifecycle":"closed"}"#)
                }
            }

            if method == "POST" && url.path.hasSuffix("/opinion") {
                opinionPostCount += 1
                var textTag = ""
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    if let key = obj["origin_id"] as? String {
                        opinionIdempotencyKeys.append(key)
                    }
                    if let txt = obj["text"] as? String {
                        textTag = txt
                    }
                }
                executionTrace.append("start:opinion:\(textTag)")
                if postDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: postDelayNanoseconds)
                }
                executionTrace.append("end:opinion:\(textTag)")
                switch mode {
                case .ownerSessionRequired:
                    return respond(403, #"{"error":"owner_session_required","action":"pair_owner_session"}"#)
                case .confirmedFailure:
                    return respond(500, #"{"error":"internal"}"#)
                case .conflict:
                    return respond(409, #"{"error":"conflict"}"#)
                case .timedOut:
                    throw URLError(.timedOut)
                case .gateway502:
                    return respond(502, #"{"error":"bad_gateway"}"#)
                case .gateway504:
                    return respond(504, #"{"error":"gateway_timeout"}"#)
                case .ok:
                    return respond(201, #"{"recorded":true,"event_id":"ev-1"}"#)
                case .idempotentReplayFalse:
                    return respond(200, #"{"recorded":false,"event_id":"ev-1"}"#)
                }
            }

            if method == "POST" && url.path.hasSuffix("/messages") {
                messagePostCount += 1
                let agentID = url.deletingLastPathComponent().lastPathComponent
                var originID = ""
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    messageChannelIDs.append(obj["channel_id"] as? String)
                    if let txt = obj["text"] as? String {
                        messageTexts.append(txt)
                    }
                    if let origin = obj["origin_id"] as? String {
                        messageOriginIDs.append(origin)
                        originID = origin
                    }
                }
                switch mode {
                case .ownerSessionRequired:
                    return respond(403, #"{"error":"owner_session_required","action":"pair_owner_session"}"#)
                case .confirmedFailure:
                    return respond(500, #"{"error":"internal"}"#)
                case .conflict:
                    return respond(409, #"{"error":"conflict"}"#)
                case .timedOut:
                    throw URLError(.timedOut)
                case .gateway502:
                    return respond(502, #"{"error":"delivery_unknown"}"#)
                case .gateway504:
                    return respond(504, #"{"error":"gateway_timeout"}"#)
                case .ok, .idempotentReplayFalse:
                    return respond(202, #"{"ok":true,"agent_id":"\#(agentID)","origin_id":"\#(originID)","turn_id":"t-1","delivery":"started","reason":"accepted","mirrored":false}"#)
                }
            }

            return respond(404, #"{"error":"not_found"}"#)
        }
    }

    private static func runRealBridgeIntegrationChecks() async throws -> Int {
        var checks = 0
        func check(_ passed: Bool, _ name: String) throws {
            guard passed else { throw Failure(name) }
            checks += 1
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("catchup-real-bridge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = FakeCatchUpBridgeTransport()
        let bridgeStore = BridgeLocalStore(directory: tempDir)
        let origin = "https:" + String(repeating: "/", count: 2) + "mac.example.ts.net:8446"
        try await bridgeStore.update { state in
            state.bridgeURL = origin
            state.grantVersion = "grant-v1"
            state.agents = [
                BridgeAgent(id: "alpha", name: "Alpha", nameKo: "알파 비서"),
                BridgeAgent(id: "beta", name: "Beta", nameKo: "베타 홈")
            ]
        }
        let client = BridgeClient(
            store: bridgeStore,
            keyStore: InMemoryBridgeKeyStore(),
            now: { 1_798_691_200 },
            transport: { try await mock.handle($0) }
        )
        let triageStore = CatchUpTriageStore(directory: tempDir)
        let haptics = AppHaptics()

        let store = CatchUpStore(
            demoMode: nil,
            haptics: haptics,
            bridgeClient: client,
            triageStore: triageStore,
            locale: Locale(identifier: "ko_KR")
        )
        try check(store.engine.cards.isEmpty && !store.showsBundleBanner, "normal launch starts empty with 0 bundle, never sample data")

        await store.refreshFromBridge()
        try check(store.engine.cards.count == 5, "refreshFromBridge maps all 5 bridge catchup items")
        try check(!store.ownerSessionReady, "ownerSessionReady propagated from bridge feed")
        try check(store.partialErrors.isEmpty && store.bannerWarningMessage?.contains("DM") == true, "a feed without an owner session says that DM decisions are hidden")
        let mappedReq1 = store.engine.card(for: "decision:req-1")
        try check(mappedReq1?.status == .needsReply, "mapped needs_reply status")
        try check(mappedReq1?.sourceLabel == "알파 비서", "mapped Korean agent display name")
        try check(mappedReq1?.decisionRequestID == "req-1", "preserved decision_request_id")
        try check(mappedReq1?.threadID == "thr-1", "preserved thread_id")
        try check(mappedReq1?.evidence.count == 2, "preserved evidence items")
        try check(mappedReq1?.question?.options.count == 2, "preserved options count")
        try check(mappedReq1?.question?.options.first?.recommended == true && mappedReq1?.question?.options.first?.recommendationPercent == 85, "preserved recommended and recommendation_percent")
        try check(mappedReq1?.question?.options.map(\.detail) == ["팀 기기에만 설치합니다.", nil], "option detail from the bridge reaches the card, and an option without one has none")
        try check(store.engine.card(for: "routine:run-done")?.status == .completed, "mapped completed status")
        try check(store.engine.card(for: "routine:run-fail")?.status == .failed, "mapped failed status")
        try check(store.engine.card(for: "routine:run-skip")?.status == .skipped, "mapped skipped status")

        guard let firstOpt = mappedReq1?.question?.options.first else {
            throw Failure("missing first option")
        }
        store.submitChoice(cardID: "decision:req-1", option: firstOpt)
        await store.waitForPendingReplies()
        let afterOwnerReqChoice = store.engine.card(for: "decision:req-1")
        try check(afterOwnerReqChoice?.status == .needsReply, "owner_session_required keeps card needsReply")
        try check(afterOwnerReqChoice?.isUnansweredQuestion == true, "owner_session_required keeps card unanswered in 답할 것")
        try check(afterOwnerReqChoice?.triage != .answered && afterOwnerReqChoice?.triage != .pendingSend, "owner_session_required never marks answered")
        try check(afterOwnerReqChoice?.exchanges.last?.failureReason == CatchUpStore.ownerSessionRequiredMessage, "owner_session_required shows honest Discord link message")
        try check(afterOwnerReqChoice?.exchanges.last?.agentReply == nil, "owner_session_required never fabricates fake sent message")
        try check(afterOwnerReqChoice?.failedDraftText == nil, "choice failure does not pollute freeform opinion draft")
        try check(store.engine.summary.unansweredReplyCount == 2, "both decisions remain in 답할 것")

        let second = UUID()
        store.register(second, keeping: [first, second])
        store.openDeck(in: first)
        try check(!store.engine[second].isPresented, "opening the first deck leaves the second closed")
        store.openDeck(in: second)
        let selectionsBefore = await mock.counts().selection
        let swipeNow = Date()
        store.now = swipeNow
        _ = store.commitSwipe(.right, in: first, playCommitHaptic: false)
        try check(store.engine.activePendingDispatch(in: first) != nil, "swipe starts grace interval")
        try check(store.engine.card(in: second)?.id == "decision:req-1", "a swipe leaves the other open card in place")
        try check(!store.engine.canUndo(at: swipeNow, in: second), "another window cannot undo a swipe")
        store.submitChoice(cardID: "decision:req-1", option: firstOpt)
        try check(store.engine.activePendingDispatch(in: first) != nil, "a second answer must not replace a pending swipe")
        store.flushPendingDispatchesNow()
        try check(store.engine.activePendingDispatch(in: first) == nil, "background flush dispatches during grace interval")
        await store.waitForPendingReplies()
        try check(await mock.counts().selection == selectionsBefore + 1, "the two windows send one selection")
        let afterOwnerReqSwipe = store.engine.card(for: "decision:req-1")
        try check(afterOwnerReqSwipe?.status == .needsReply && afterOwnerReqSwipe?.isUnansweredQuestion == true, "owner_session_required swipe keeps card in 답할 것")
        try check(afterOwnerReqSwipe?.exchanges.last?.failureReason == CatchUpStore.ownerSessionRequiredMessage, "owner_session_required swipe shows honest message")
        try check(store.engine[first].activeOrder.first == "decision:req-1", "failed swipe returns card to activeOrder")

        store.submitFreeformReply(cardID: "decision:req-1", text: "릴리스 노트 먼저 보여 줘")
        await store.waitForPendingReplies()
        let afterOwnerReqOpinion = store.engine.card(for: "decision:req-1")
        try check(afterOwnerReqOpinion?.triage != .awaitingAgentReply, "owner_session_required opinion never marks awaitingAgentReply")
        try check(afterOwnerReqOpinion?.exchanges.last?.failureReason == CatchUpStore.ownerSessionRequiredMessage, "owner_session_required opinion shows honest message")
        try check(store.draftText(for: "decision:req-1") == "릴리스 노트 먼저 보여 줘", "failed opinion preserves user draft")

        await mock.setMode(.confirmedFailure)
        store.retryFailedReply(cardID: "decision:req-1", in: first)
        await store.waitForPendingReplies()
        let afterConfirmedFail = store.engine.card(for: "decision:req-1")
        try check(afterConfirmedFail?.exchanges.last?.failureReason == CatchUpStore.confirmedSendFailureMessage, "500 shows confirmed failure message")
        try check(afterConfirmedFail?.exchanges.last?.uncertainDelivery == false, "500 is confirmed not sent")

        await mock.setMode(.timedOut)
        store.retryFailedReply(cardID: "decision:req-1", in: first)
        await store.waitForPendingReplies()
        let afterTimeout = store.engine.card(for: "decision:req-1")
        let keyBeforeRetry = afterTimeout?.exchanges.last?.idempotencyKey ?? ""
        try check(!keyBeforeRetry.isEmpty, "timeout keeps idempotencyKey")
        try check(afterTimeout?.exchanges.last?.failureReason == CatchUpStore.uncertainDeliveryMessage, "timeout shows uncertain delivery message")
        try check(afterTimeout?.exchanges.last?.uncertainDelivery == true, "timeout flags uncertainDelivery")

        let beforeUncertainRetry = await mock.counts()
        await mock.setMode(.ok)
        store.retryFailedReply(cardID: "decision:req-1", in: first)
        await store.waitForPendingReplies()
        let afterUncertainRetry = await mock.counts()
        try check(afterUncertainRetry.fetch == beforeUncertainRetry.fetch + 1, "uncertain retry checks fetchCatchUp before re-POSTing")
        try check(afterUncertainRetry.keys.last == keyBeforeRetry, "uncertain retry reuses the exact same idempotencyKey")
        try check(store.engine.card(for: "decision:req-1")?.triage == .awaitingAgentReply, "successful opinion transitions to awaitingAgentReply")

        let opened = CatchUpStore(
            demoMode: nil, haptics: haptics, bridgeClient: client,
            triageStore: CatchUpTriageStore(directory: tempDir.appendingPathComponent("opened")), locale: Locale(identifier: "ko_KR")
        )
        await opened.openDecision("decision:req-3", in: first)
        try check(opened.engine[first].isPresented && opened.engine.card(in: first)?.id == "decision:req-3", "a tapped decision loads and comes first")
        try check(opened.engine[first].activeOrder.filter { $0 == "decision:req-3" }.count == 1, "the tapped decision is in the deck once")
        let background = UUID()
        opened.register(background, keeping: [first, background])
        opened.openDeck(in: background)
        let untouched = opened.engine[background]
        opened.closeDeck(in: first)
        opened.engine[first].activeOrder.removeAll { $0 == "decision:req-1" }
        let openedTotal = opened.engine[first].progressTotal
        await opened.openDecision("decision:req-1", in: first)
        try check(opened.engine.card(in: first)?.id == "decision:req-1" && opened.engine[first].progressTotal == openedTotal + 1, "a decision put off earlier comes back first")
        try check(opened.engine[background] == untouched, "a decision link preserves the other window's position")
        await opened.openDecision("routine:run-done", in: first)
        try check(opened.engine.card(in: first)?.id == "decision:req-1", "a card that needs no answer leaves the order alone")
        await mock.setMode(.conflict)
        opened.submitChoice(cardID: "decision:req-3", option: firstOpt)
        await opened.waitForPendingReplies()
        try check(
            opened.engine.card(for: "decision:req-3")?.exchanges.last?.failureReason == CatchUpStore.decisionClosedElsewhereMessage,
            "a decision answered elsewhere says that it is closed"
        )
        await mock.setMode(.ok)

        store.submitRejectAllOpinion(cardID: "decision:req-3")
        await store.waitForPendingReplies()
        try check(store.engine.card(for: "decision:req-3")?.suppressedDecisionLocally == true, "confirmed rejectAllOpinion suppresses locally")

        if let doneIdx = store.engine[first].activeOrder.firstIndex(of: "routine:run-done") {
            store.engine[first].activeOrder.swapAt(0, doneIdx)
        }
        _ = store.commitSwipe(.right, in: first, playCommitHaptic: false)
        if let skipIdx = store.engine[first].activeOrder.firstIndex(of: "routine:run-skip") {
            store.engine[first].activeOrder.swapAt(0, skipIdx)
        }
        _ = store.commitSwipe(.left, in: first, playCommitHaptic: false)

        await mock.setDecision1AgentReply("릴리스 노트 6건 요약을 준비했습니다.")
        let reloadedStore = CatchUpStore(
            demoMode: nil,
            haptics: AppHaptics(),
            bridgeClient: client,
            triageStore: CatchUpTriageStore(directory: tempDir),
            locale: Locale(identifier: "ko_KR")
        )
        await reloadedStore.refreshFromBridge()
        try check(reloadedStore.engine.card(for: "routine:run-done")?.triage == .acknowledged, "acknowledged state persists across store reload")
        try check(reloadedStore.engine.card(for: "routine:run-skip")?.triage == .snoozed, "snoozed state persists across store reload")
        try check(reloadedStore.engine.card(for: "decision:req-3")?.suppressedDecisionLocally == true, "suppressedDecisionIDs persists across reload")
        try check(!reloadedStore.engine[first].activeOrder.contains("decision:req-3"), "suppressed decision stays hidden after reload")
        try check(reloadedStore.engine.card(for: "decision:req-1")?.triage == .agentReplyArrived, "awaitingAgentReply transitions to agentReplyArrived on latest_agent_reply arrival")
        try check(reloadedStore.engine.card(for: "decision:req-1")?.latestReturnedAgentExchange?.agentReply == "릴리스 노트 6건 요약을 준비했습니다.", "returned agent reply surfaces cleanly")

        await mock.setMode(.timedOut)
        guard let opt1 = reloadedStore.engine.card(for: "decision:req-1")?.question?.options.first else {
            throw Failure("missing option on reloaded card")
        }
        reloadedStore.submitChoice(cardID: "decision:req-1", option: opt1)
        await reloadedStore.waitForPendingReplies()
        try check(reloadedStore.engine.card(for: "decision:req-1")?.exchanges.last?.uncertainDelivery == true, "selection timeout sets uncertainDelivery")
        let beforeResolvedCheck = await mock.counts()
        await mock.setDecision1Completed(true)
        await mock.setMode(.ok)
        reloadedStore.retryFailedReply(cardID: "decision:req-1", in: first)
        await reloadedStore.waitForPendingReplies()
        let afterResolvedCheck = await mock.counts()
        try check(afterResolvedCheck.fetch == beforeResolvedCheck.fetch + 1, "uncertain selection retry checks fetchCatchUp first")
        try check(afterResolvedCheck.selection == beforeResolvedCheck.selection, "when fetchCatchUp shows decision already closed, retry does NOT duplicate POST")
        try check(reloadedStore.engine.card(for: "decision:req-1")?.status == .completed, "already-closed decision settles cleanly")

        let fixTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("catchup-review-fixes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fixTempDir) }

        let fixMock = FakeCatchUpBridgeTransport()
        let fixBridgeStore = BridgeLocalStore(directory: fixTempDir)
        try await fixBridgeStore.update { state in
            state.bridgeURL = origin
            state.grantVersion = "grant-v2"
            state.agents = [
                BridgeAgent(id: "alpha", name: "Alpha", nameKo: "알파 비서", channels: [
                    BridgeAgentChannel(id: "alpha-cc", name: "alpha-cc", provider: "claude")
                ]),
                BridgeAgent(id: "beta", name: "Beta", nameKo: "베타 홈", channels: [
                    BridgeAgentChannel(id: "beta-cc", name: "beta-cc", provider: "claude"),
                    BridgeAgentChannel(id: "beta-cdx", name: "beta-cdx", provider: "codex")
                ])
            ]
        }
        let fixClient = BridgeClient(
            store: fixBridgeStore,
            keyStore: InMemoryBridgeKeyStore(),
            now: { 1_798_691_200 },
            transport: { try await fixMock.handle($0) }
        )
        let fixHaptics = AppHaptics()
        let fixStore = CatchUpStore(
            demoMode: nil,
            haptics: fixHaptics,
            bridgeClient: fixClient,
            triageStore: CatchUpTriageStore(directory: fixTempDir),
            locale: Locale(identifier: "ko_KR")
        )

        await fixMock.setFailCatchUpFetch(true)
        await fixStore.refreshFromBridge()
        try check(fixStore.loadErrorMessage == CatchUpStore.loadErrorMessage, "fetchCatchUp failure sets clear loadErrorMessage")
        try check(fixStore.showsBundleBanner, "empty cards with loadErrorMessage still shows banner to distinguish from no news")

        await fixMock.setFailCatchUpFetch(false)
        await fixMock.setEmptyCatchUpWithPartialError(true)
        await fixStore.refreshFromBridge()
        try check(fixStore.loadErrorMessage == nil, "successful partial fetch clears loadErrorMessage")
        try check(fixStore.partialErrors.count == 1 && fixStore.partialErrorsNotice != nil, "partialErrors surfaced")
        try check(fixStore.showsBundleBanner, "0 items with partialErrors still shows banner")
        try check(fixStore.bannerWarningMessage == CatchUpStore.partialErrorMessage, "a ready owner session hides nothing")
        fixStore.ownerSessionReady = false
        try check(
            fixStore.bannerWarningMessage?.contains(CatchUpStore.partialErrorMessage) == true
                && fixStore.bannerWarningMessage?.contains("DM") == true,
            "a partial error does not replace the notice about hidden decisions")
        fixStore.partialErrors = [CatchUpSourceError(source: "owner_session", reason: "upstream_unavailable")]
        try check(fixStore.bannerWarningMessage == CatchUpStore.partialErrorMessage, "an unchecked session is not reported as missing")
        fixStore.partialErrors = []
        try check(fixStore.showsBundleBanner, "0 items without an owner session still shows banner")

        await fixMock.setEmptyCatchUpWithPartialError(false)
        await fixMock.setPartialErrorOnFetch(true)
        await fixStore.refreshFromBridge()
        try check(fixStore.engine.cards.count == 5 && fixStore.partialErrors.count == 1, "partialErrors stored alongside items")

        await fixMock.setFailCatchUpFetch(true)
        await fixStore.refreshFromBridge()
        try check(fixHaptics.recordedEvents.isEmpty, "automatic loading reports nothing")
        await fixStore.reload()
        try check(fixHaptics.recordedEvents == [.replyFailed], "a reload that fails reports one failure")
        try check(fixStore.loadErrorMessage == CatchUpStore.loadErrorMessage, "subsequent fetch error records loadErrorMessage")
        try check(fixStore.engine.cards.count == 5, "fetch failure preserves cached cards")
        await fixMock.setFailCatchUpFetch(false)
        await fixMock.setPartialErrorOnFetch(false)
        await fixStore.reload()
        try check(fixHaptics.recordedEvents == [.replyFailed, .replySent], "a reload that works reports one success")
        try check(fixStore.loadErrorMessage == nil && fixStore.partialErrors.isEmpty, "clean fetch clears loadErrorMessage and partialErrors")

        await fixMock.setMode(.gateway502)
        fixStore.submitFreeformReply(cardID: "decision:req-1", text: "502 확인 테스트")
        await fixStore.waitForPendingReplies()
        let after502 = fixStore.engine.card(for: "decision:req-1")
        let keyFrom502 = after502?.exchanges.last?.idempotencyKey ?? ""
        try check(after502?.exchanges.last?.uncertainDelivery == true && after502?.exchanges.last?.failureReason == CatchUpStore.uncertainDeliveryMessage, "HTTP 502 marks uncertainDelivery=true")

        let beforeComposerResubmit = await fixMock.counts()
        await fixMock.setMode(.gateway504)
        fixStore.submitFreeformReply(cardID: "decision:req-1", text: "502 확인 테스트")
        await fixStore.waitForPendingReplies()
        let after504 = fixStore.engine.card(for: "decision:req-1")
        let afterComposerResubmit = await fixMock.counts()
        try check(afterComposerResubmit.fetch == beforeComposerResubmit.fetch + 1, "composer resubmit of same uncertain text checks fetchCatchUp first")
        try check(afterComposerResubmit.keys.last == keyFrom502, "composer resubmit reuses exact existing idempotencyKey")
        try check(after504?.exchanges.last?.uncertainDelivery == true, "HTTP 504 marks uncertainDelivery=true")

        await fixMock.setMode(.idempotentReplayFalse)
        fixStore.submitFreeformReply(cardID: "decision:req-1", text: "502 확인 테스트")
        await fixStore.waitForPendingReplies()
        try check(fixStore.engine.card(for: "decision:req-1")?.triage == .awaitingAgentReply, "opinion 200 recorded:false replay treated as success")
        try check(fixStore.engine.card(for: "decision:req-1")?.exchanges.last?.failureReason == nil, "opinion recorded:false has no failureReason")

        if let req3Idx = fixStore.engine[first].activeOrder.firstIndex(of: "decision:req-3") {
            fixStore.engine[first].activeOrder.swapAt(0, req3Idx)
        }
        await fixMock.setMode(.gateway504)
        let rejectSwipeT0 = Date()
        fixStore.now = rejectSwipeT0
        _ = fixStore.commitSwipe(.left, in: first, playCommitHaptic: false)
        fixStore.flushPendingDispatchesNow(at: rejectSwipeT0.addingTimeInterval(4.0))
        await fixStore.waitForPendingReplies()
        let rejectKey1 = fixStore.engine.card(for: "decision:req-3")?.exchanges.last?.idempotencyKey ?? ""
        try check(fixStore.engine.card(for: "decision:req-3")?.exchanges.last?.uncertainDelivery == true, "reject-all swipe 504 marks uncertainDelivery=true")

        let beforeReswipe = await fixMock.counts()
        await fixMock.setMode(.idempotentReplayFalse)
        _ = fixStore.commitSwipe(.left, in: first, playCommitHaptic: false)
        fixStore.flushPendingDispatchesNow(at: rejectSwipeT0.addingTimeInterval(8.0))
        await fixStore.waitForPendingReplies()
        let afterReswipe = await fixMock.counts()
        try check(afterReswipe.fetch == beforeReswipe.fetch + 1, "re-swiping uncertain reject-all checks fetchCatchUp first")
        try check(afterReswipe.keys.last == rejectKey1, "re-swiping uncertain reject-all reuses existing idempotencyKey")
        try check(fixStore.engine.card(for: "decision:req-3")?.suppressedDecisionLocally == true, "reject-all recorded:false replay succeeds and suppresses locally")

        let closedStore = CatchUpStore(
            demoMode: nil,
            haptics: AppHaptics(),
            bridgeClient: fixClient,
            triageStore: CatchUpTriageStore(directory: fixTempDir.appendingPathComponent("closed", isDirectory: true)),
            locale: Locale(identifier: "ko_KR")
        )
        await fixMock.setDecision1Completed(false)
        await fixMock.setDecision3Completed(false)
        await closedStore.refreshFromBridge()
        await fixMock.setMode(.timedOut)
        closedStore.submitFreeformReply(cardID: "decision:req-3", text: "마감 전 의견")
        await closedStore.waitForPendingReplies()
        try check(closedStore.engine.card(for: "decision:req-3")?.exchanges.last?.uncertainDelivery == true, "opinion timeout sets uncertainDelivery")
        await fixMock.setDecision3Completed(true)
        await fixMock.setMode(.ok)
        let beforeClosedCheck = await fixMock.counts()
        closedStore.retryFailedReply(cardID: "decision:req-3", in: first)
        await closedStore.waitForPendingReplies()
        let afterClosedCheck = await fixMock.counts()
        try check(afterClosedCheck.opinion == beforeClosedCheck.opinion, "closed-elsewhere decision does not re-POST opinion")
        let closedOpinionCard = closedStore.engine.card(for: "decision:req-3")
        try check(closedOpinionCard?.exchanges.last?.agentReply == nil, "closed-elsewhere opinion is NOT marked as delivered/반영됨")
        try check(closedOpinionCard?.exchanges.last?.failureReason == CatchUpStore.decisionClosedElsewhereMessage, "closed-elsewhere opinion marked honestly as 이미 마감된 결정입니다")
        if case .failed(_, let closedReason) = closedOpinionCard?.replyPhase {
            try check(closedReason == CatchUpStore.decisionClosedElsewhereMessage, "replyPhase reflects 이미 마감된 결정입니다")
        } else {
            throw Failure("expected failed replyPhase for closed-elsewhere opinion")
        }

        await fixMock.setMode(.confirmedFailure)
        let origFailReason = closedStore.engine.card(for: "routine:run-fail")?.failureReason
        try check(origFailReason == "느린 응답", "failed routine starts with original failureReason")
        closedStore.submitFreeformReply(cardID: "routine:run-fail", text: "원인 다시 확인해 줘")
        await closedStore.waitForPendingReplies()
        try check(closedStore.engine.card(for: "routine:run-fail")?.failureReason == "느린 응답", "follow-up reply send failure must NOT overwrite routine failureReason")
        try check(closedStore.engine.card(for: "routine:run-fail")?.exchanges.last?.failureReason == CatchUpStore.cardConversationFailureMessage, "exchange still records reply send failure")

        await fixMock.setMode(.gateway502)
        closedStore.retryFailedReply(cardID: "routine:run-fail", in: first)
        await closedStore.waitForPendingReplies()
        let uncertain = closedStore.engine.card(for: "routine:run-fail")?.exchanges.last
        try check(uncertain?.uncertainDelivery == true, "delivery_unknown preserves uncertain delivery")
        await fixMock.setMode(.ok)
        closedStore.retryFailedReply(cardID: "routine:run-fail", in: first)
        await closedStore.waitForPendingReplies()
        let origins = await fixMock.messageOriginIDs
        try check(origins.count >= 2 && origins.suffix(2).allSatisfy { $0 == uncertain?.idempotencyKey }, "delivery_unknown retry reuses origin_id")
        try check(closedStore.engine.card(for: "routine:run-fail")?.exchanges.last?.failureReason == nil, "matching receipt completes retry")
        closedStore.submitRetrySkipped(cardID: "routine:run-skip")
        await closedStore.waitForPendingReplies()
        let channelIDs = await fixMock.messageChannelIDs
        try check(channelIDs == ["beta-cdx", "beta-cdx", "beta-cdx", "alpha-cc"], "retries use the matching channel and untargeted cards use the agent default")
        let conversations = await fixClient.cachedSnapshot().messagesByAgent
        try check(conversations["beta-cdx"]?.first?.channelID == "beta-cdx", "card reply is cached in its thread")
        try check(conversations["alpha-cc"]?.first?.channelID == "alpha-cc", "retry is cached in the default channel")
        try check(conversations["alpha"] == nil && conversations["beta"] == nil, "channel replies stay out of the agent-wide cache")

        let threadStore = CatchUpStore(
            demoMode: nil,
            haptics: AppHaptics(),
            bridgeClient: fixClient,
            triageStore: CatchUpTriageStore(directory: fixTempDir.appendingPathComponent("thread", isDirectory: true)),
            locale: Locale(identifier: "ko_KR")
        )
        await fixMock.setThreadCardIncluded(true)
        await threadStore.refreshFromBridge()
        let sentBeforeThread = await fixMock.messageChannelIDs.count
        func threadChannelIDs() async -> [String?] { Array(await fixMock.messageChannelIDs.dropFirst(sentBeforeThread)) }

        threadStore.submitRetrySkipped(cardID: "routine:run-thread")
        await threadStore.waitForPendingReplies()
        try check(await threadChannelIDs() == ["beta-thread"], "doing a thread card again goes to its thread, once")
        try check(threadStore.engine.card(for: "routine:run-thread")?.exchanges.last?.failureReason == nil, "the thread accepted the request")
        let afterThread = await fixClient.cachedSnapshot()
        try check(afterThread.messagesByAgent["beta-thread"]?.first?.channelID == "beta-thread", "the message is saved in the thread")
        try check(afterThread.messagesByAgent["beta-cc"] == nil, "nothing is saved in the first channel")
        try check(afterThread.conversation("beta-thread")?.agentID == "beta", "the thread is known by its own ID")

        threadStore.submitFreeformReply(cardID: "routine:run-thread", text: "남은 것만 해 줘")
        await threadStore.waitForPendingReplies()
        try check(await threadChannelIDs() == ["beta-thread", "beta-thread"], "an opinion written on a thread card goes to its thread")

        await fixMock.setMode(.confirmedFailure)
        threadStore.submitFreeformReply(cardID: "routine:run-thread", text: "다시 확인해 줘")
        await threadStore.waitForPendingReplies()
        let refused = threadStore.engine.card(for: "routine:run-thread")?.exchanges.last
        try check(refused?.failureReason == "이 카드의 대화로 보내지 못했습니다. 다른 대화로도 보내지 않았습니다.", "a refused thread says nothing went elsewhere")
        try check(refused?.uncertainDelivery == false, "a refusal is not an unknown delivery")
        threadStore.retryFailedReply(cardID: "routine:run-thread", in: first)
        await threadStore.waitForPendingReplies()
        try check(await threadChannelIDs() == Array(repeating: "beta-thread", count: 4), "a refused message is never sent to another conversation")

        threadStore.submitRetrySkipped(cardID: "routine:run-skip")
        await threadStore.waitForPendingReplies()
        try check(threadStore.engine.card(for: "routine:run-skip")?.exchanges.last?.failureReason == CatchUpStore.confirmedSendFailureMessage, "a card without a conversation keeps the plain failure")
        await fixMock.setThreadCardIncluded(false)
        await fixMock.setMode(.ok)

        let serialStore = CatchUpStore(
            demoMode: nil,
            haptics: AppHaptics(),
            bridgeClient: fixClient,
            triageStore: CatchUpTriageStore(directory: fixTempDir.appendingPathComponent("serial", isDirectory: true)),
            locale: Locale(identifier: "ko_KR")
        )
        await fixMock.setDecision1Completed(false)
        await fixMock.setDecision3Completed(false)
        await serialStore.refreshFromBridge()
        await fixMock.setMode(.idempotentReplayFalse)
        await fixMock.setPostDelayNanoseconds(80_000_000)
        await fixMock.clearTrace()
        guard let optForSerial = serialStore.engine.card(for: "decision:req-1")?.question?.options.first else {
            throw Failure("missing option for serialization test")
        }
        serialStore.submitFreeformReply(cardID: "decision:req-1", text: "첫 번째 의견")
        serialStore.submitChoice(cardID: "decision:req-1", option: optForSerial)
        await serialStore.waitForPendingReplies()
        let serialTrace = await fixMock.trace()
        try check(
            serialTrace == [
                "start:opinion:첫 번째 의견",
                "end:opinion:첫 번째 의견",
                "start:selection:/api/mobile/v1/catchup/decision:req-1/selection",
                "end:selection:/api/mobile/v1/catchup/decision:req-1/selection"
            ],
            "& same-card submissions serialize cleanly without cancelling first task"
        )
        try check(serialStore.engine.card(for: "decision:req-1")?.status == .completed, "selection 200 recorded:false replay marks completed")

        let graceStore = CatchUpStore(
            demoMode: nil,
            haptics: AppHaptics(),
            bridgeClient: fixClient,
            triageStore: CatchUpTriageStore(directory: fixTempDir.appendingPathComponent("grace", isDirectory: true)),
            locale: Locale(identifier: "ko_KR")
        )
        await fixMock.setMode(.ok)
        await fixMock.setPostDelayNanoseconds(60_000_000)
        await graceStore.refreshFromBridge()
        graceStore.engine.graceInterval = 0.03
        let beforeGraceCounts = await fixMock.counts()
        _ = graceStore.commitSwipe(.right, in: first, playCommitHaptic: false)
        graceStore.submitFreeformReply(cardID: "decision:req-3", text: "다른 카드 의견")
        await graceStore.waitForPendingReplies()
        let afterGraceCounts = await fixMock.counts()
        try check(afterGraceCounts.selection == beforeGraceCounts.selection + 1, "expired grace swipe during opinion completion is flushed and dispatched, never dropped")
        try check(graceStore.engine.card(for: "decision:req-1")?.triage == .answered, "concurrently expired swipe card reaches answered state")

        let survivor = UUID()
        let departing = UUID()
        let closing = CatchUpStore(demoMode: nil, haptics: AppHaptics(), bridgeClient: fixClient,
                                  triageStore: CatchUpTriageStore(directory: fixTempDir.appendingPathComponent("closing")))
        await fixMock.setMode(.confirmedFailure)
        await closing.refreshFromBridge()
        closing.register(departing, keeping: [departing])
        closing.register(survivor, keeping: [departing, survivor])
        closing.openDeck(in: departing)
        let beforeClose = await fixMock.counts().selection
        closing.commitSwipe(.right, in: departing)
        closing.register(survivor, keeping: [survivor])
        closing.flushPendingDispatchesNow()
        closing.flushPendingDispatchesNow()
        await closing.waitForPendingReplies()
        try check(await fixMock.counts().selection == beforeClose + 1, "a closed window still dispatches once")
        try check(closing.engine[survivor].activeOrder.last == "decision:req-1", "a failed submission returns to the remaining window")
        try check(closing.engine.decks[departing] == nil, "late failure does not recreate a window")
        try check(closing.engine.progressDots(in: survivor).last?.cardID == "decision:req-1", "a restored decision has a dot in the surviving window")
        try check(closing.engine[survivor].completedPassSteps.isEmpty, "a late failure does not transfer another window's progress")
        try check(closing.haptics.recordedEvents.filter { $0 == .replyFailed }.count == 1, "one failed submission gives one failure haptic")

        await fixMock.setMode(.ok)
        let writer = UUID()
        closing.register(writer, keeping: [writer, survivor])
        closing.openDeck(in: writer)
        closing.openDeck(in: survivor)
        closing.reopenRemaining(in: survivor)
        closing.haptics.resetRecordedEvents()
        let beforeOpinion = await fixMock.counts().opinion
        closing.submitFreeformReply(cardID: "decision:req-1", in: writer, text: "Follow up")
        closing.closeDeck(in: writer)
        await closing.waitForPendingReplies()
        try check(await fixMock.counts().opinion == beforeOpinion + 1, "an opinion completes once even after dismissal")
        try check(closing.engine.card(in: survivor)?.id == "decision:req-1", "the other window stays on its open decision")
        try check(closing.engine.card(in: writer)?.id != "decision:req-1", "the writer advances after delivery")
        try check(closing.haptics.recordedEvents.filter { $0 == .replySent }.count == 1, "one delivered opinion gives one success haptic")

        let (requests, pending) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let delayedClient = BridgeClient(
            store: fixBridgeStore,
            keyStore: InMemoryBridgeKeyStore(),
            transport: { request in
                await withCheckedContinuation { pending.yield($0) }
                return try await fixMock.handle(request)
            }
        )
        var iterator = requests.makeAsyncIterator()
        let routed = CatchUpStore(
            demoMode: nil, bridgeClient: delayedClient,
            triageStore: CatchUpTriageStore(directory: tempDir.appendingPathComponent("routed"))
        )
        let other = UUID()
        routed.register(other, keeping: [first, other])
        let earlier = Task { await routed.openDecision("decision:req-1", in: first) }
        let held = await iterator.next()
        try check(routed.engine.card(for: "decision:req-3") != nil, "a later notification can use the cached feed")
        await routed.openDecision("decision:req-3", in: first)
        await routed.openDecision("decision:req-1", in: other)
        held?.resume()
        await earlier.value
        try check(routed.engine.card(in: first)?.id == "decision:req-3", "a slow notification cannot replace a newer destination")
        try check(routed.engine.card(in: other)?.id == "decision:req-1", "the other window keeps its own destination")

        let delayedStore = CatchUpStore(demoMode: nil, bridgeClient: delayedClient, triageStore: fixStore.triageStore)
        let refresh = Task { await delayedStore.refreshFromBridge() }
        let response = await iterator.next()
        try check(!delayedStore.engine.cards.isEmpty, "refresh first shows cached cards")
        delayedStore.register(other, keeping: [first, other])
        delayedStore.openDeck(in: first, reduceMotion: true)
        delayedStore.openDeck(in: other, reduceMotion: true)
        await delayedClient.clearLocalSession()
        delayedStore.bridgeDisconnected()
        response?.resume()
        await refresh.value
        try check(delayedStore.engine.cards.isEmpty && delayedStore.engine.decks.values.allSatisfy { !$0.isPresented }, "disconnect closes the deck even during refresh")
        try check(!delayedStore.showsBundleBanner && !delayedStore.isRefreshingFromBridge, "disconnect clears the feed and warnings")
        try check(await delayedClient.cachedSnapshot().catchUp == nil, "late response cannot restore a disconnected feed")

        let prevLang = UserDefaults.standard.object(forKey: "language")
        defer {
            if let prevLang {
                UserDefaults.standard.set(prevLang, forKey: "language")
            } else {
                UserDefaults.standard.removeObject(forKey: "language")
            }
        }
        UserDefaults.standard.set("en", forKey: "language")
        let englishDeck = CatchUpSampleData.defaultDeck()
        try check(englishDeck.count == 4, "english sample deck has 4 cards")
        try check(englishDeck.allSatisfy { card in
            card.title.unicodeScalars.allSatisfy { !(0xAC00...0xD7A3).contains($0.value) }
                && card.summary.unicodeScalars.allSatisfy { !(0xAC00...0xD7A3).contains($0.value) }
        }, "english sample cards contain no Hangul")
        UserDefaults.standard.set("ko", forKey: "language")
        let koreanDeck = CatchUpSampleData.defaultDeck()
        try check(koreanDeck[0].title.contains("테스트 빌드"), "korean sample cards stay Korean")

        let lprojBundleDir = fixTempDir.appendingPathComponent("TestL10n.bundle", isDirectory: true)
        let enDir = lprojBundleDir.appendingPathComponent("en.lproj", isDirectory: true)
        let koDir = lprojBundleDir.appendingPathComponent("ko.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: koDir, withIntermediateDirectories: true)
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        try FileManager.default.copyItem(
            at: cwd.appendingPathComponent("App/en.lproj/Localizable.strings"),
            to: enDir.appendingPathComponent("Localizable.strings")
        )
        try FileManager.default.copyItem(
            at: cwd.appendingPathComponent("App/ko.lproj/Localizable.strings"),
            to: koDir.appendingPathComponent("Localizable.strings")
        )
        guard let testBundle = Bundle(url: lprojBundleDir) else {
            throw Failure("failed to create test lproj bundle")
        }
        UserDefaults.standard.set("en", forKey: "language")
        try check(
            AppStrings.text("catchUpStatusNeedsReply", defaultValue: "답이 필요함", bundle: testBundle) == "Needs reply",
            "AppStrings resolves English translation from en.lproj"
        )
        try check(
            AppStrings.format("catchUpTimeMonthDayFormat", defaultValue: "%1$lld월 %2$lld일 %3$@:%4$@", bundle: testBundle, Int64(12), Int64(31), "09", "30") == "12/31 09:30",
            "AppStrings formats positional English specifiers"
        )
        try check(
            AppStrings.format("catchUpRecommendedPercentFormat", defaultValue: "추천 %lld%%", bundle: testBundle, Int64(86)) == "Recommended 86%",
            "AppStrings formats escaped percent sign"
        )
        UserDefaults.standard.set("ko", forKey: "language")
        try check(
            AppStrings.format("catchUpTimeMonthDayFormat", defaultValue: "%1$lld월 %2$lld일 %3$@:%4$@", bundle: testBundle, Int64(12), Int64(31), "09", "30") == "12월 31일 09:30",
            "AppStrings resolves Korean translation from ko.lproj"
        )

        return checks
    }
}
