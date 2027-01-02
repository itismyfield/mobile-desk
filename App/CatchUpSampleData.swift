import Foundation

enum CatchUpDemoMode: String, Sendable, Equatable {
    case bundle
    case done
    case skipped
    case needsReply = "needs-reply"
    case manyCards = "many-cards"
    case swiping
    case afterReply = "after-reply"
    case summary
    case empty
    case motionTour = "motion-tour"
    case motionTourV2 = "motion-tour-v2"
    case motionTourV3 = "motion-tour-v3"

    static func current(arguments: [String] = ProcessInfo.processInfo.arguments) -> CatchUpDemoMode? {
        #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
        guard let index = arguments.firstIndex(of: "-catchup-demo"),
              index + 1 < arguments.count else { return nil }
        return CatchUpDemoMode(rawValue: arguments[index + 1])
        #else
        return nil
        #endif
    }
}

#if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST || CATCHUP_CARD_CHECK
enum CatchUpSampleData {
    static func defaultDeck() -> [CatchUpCard] {
        [twoOptionReplyCard(), threeOptionReplyCard(), doneCard(), skippedCard()]
    }

    static func twelveCardDeck() -> [CatchUpCard] {
        let template = doneCard()
        let completed = (1...10).map { idx in
            CatchUpCard(
                id: "card-done-\(idx)",
                sourceLabel: template.sourceLabel,
                agentID: template.agentID,
                title: "\(template.title) #\(idx)",
                summary: template.summary,
                status: .completed,
                headlineMetric: template.headlineMetric,
                headlineBadge: template.headlineBadge,
                headlineBadgeStatus: template.headlineBadgeStatus,
                evidence: template.evidence,
                createdAtLabel: template.createdAtLabel
            )
        }
        return [twoOptionReplyCard(), threeOptionReplyCard()] + completed
    }

    static func doneCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-done-tests",
                sourceLabel: "Nightly check",
                agentID: "agent-qa",
                title: "All 42 nightly tests passed",
                summary: "Fixed the 3 voice path tests that failed overnight and re-ran the full suite.",
                status: .completed,
                headlineMetric: "42 / 42",
                headlineBadge: "All passed",
                headlineBadgeStatus: .done,
                evidence: [
                    .init(id: "ev-voice", title: "Voice input recovery", subtitle: "Fixed 3 failures and re-verified", metric: "Passed", status: .done),
                    .init(id: "ev-policy", title: "Offline policy checks", subtitle: "Permission and revoke boundaries", metric: "19 passed", status: .done),
                    .init(id: "ev-leak", title: "Memory and session cleanup", subtitle: "No warnings or leaks", metric: "Healthy", status: .done)
                ],
                createdAtLabel: "Today 06:40",
                simulatedReplySummary: "Attached the 3 voice input fix logs and verification results."
            )
        }
        return CatchUpCard(
            id: "card-done-tests",
            sourceLabel: "백그라운드 점검",
            agentID: "agent-qa",
            title: "야간 테스트 42개 모두 통과",
            summary: "어젯밤 실패했던 음성 경로 테스트 3건을 고치고 전체 검사를 다시 마쳤습니다.",
            status: .completed,
            headlineMetric: "42 / 42",
            headlineBadge: "모두 통과",
            headlineBadgeStatus: .done,
            evidence: [
                .init(id: "ev-voice", title: "음성 입력 복구", subtitle: "실패 3건 수정 후 재검증", metric: "통과", status: .done),
                .init(id: "ev-policy", title: "오프라인 정책 검증", subtitle: "권한·회수 경계 검사", metric: "19건", status: .done),
                .init(id: "ev-leak", title: "메모리·세션 정리", subtitle: "경고 및 누수 없음", metric: "정상", status: .done)
            ],
            createdAtLabel: "오늘 06:40",
            simulatedReplySummary: "음성 입력 3건의 수정 로그와 재검증 결과를 함께 남겼습니다."
        )
    }

    static func skippedCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-skipped-cache",
                sourceLabel: "Auto cleanup",
                agentID: "agent-ops",
                title: "Skipped build cache cleanup",
                summary: "Skipped freeing disk space because another build was still running.",
                status: .skipped,
                headlineMetric: "4.2 GB",
                headlineBadge: "Skipped",
                headlineBadgeStatus: .warning,
                evidence: [
                    .init(id: "ev-dir", title: "Target cache", subtitle: "Temporary DerivedData artifacts", metric: "4.2 GB", status: .warning),
                    .init(id: "ev-lock", title: "Reason", subtitle: "Local build process active", metric: "Avoided conflict", status: .warning)
                ],
                skipReason: "Skipped to avoid file conflicts while a local build was running.",
                createdAtLabel: "Today 07:15",
                simulatedReplySummary: "Confirmed the build finished and cleared 4.2 GB of cache.",
                simulatedReplyBadge: "Cleaned"
            )
        }
        return CatchUpCard(
            id: "card-skipped-cache",
            sourceLabel: "자동 정리",
            agentID: "agent-ops",
            title: "빌드 캐시 정리 건너뜀",
            summary: "여유 공간을 확보하려 했지만 다른 작업이 돌아가고 있어 실행하지 않았습니다.",
            status: .skipped,
            headlineMetric: "4.2 GB",
            headlineBadge: "건너뜀",
            headlineBadgeStatus: .warning,
            evidence: [
                .init(id: "ev-dir", title: "대상 캐시", subtitle: "DerivedData 임시 산출물", metric: "4.2 GB", status: .warning),
                .init(id: "ev-lock", title: "중단 이유", subtitle: "로컬 빌드 프로세스 실행 중", metric: "충돌 방지", status: .warning)
            ],
            skipReason: "로컬 빌드 프로세스가 실행 중이어서 파일 충돌을 피하려고 건너뛰었습니다.",
            createdAtLabel: "오늘 07:15",
            simulatedReplySummary: "빌드가 끝난 상태를 확인하고 캐시 4.2 GB를 정리했습니다.",
            simulatedReplyBadge: "정리 완료"
        )
    }

    static func twoOptionReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-release",
                sourceLabel: "Release helper",
                agentID: "agent-release",
                title: "Upload the test build now?",
                summary: "6 changes passed verification. Choose when to upload to TestFlight.",
                status: .needsReply,
                headlineMetric: "6 verified",
                headlineBadge: "Ready to upload",
                headlineBadgeStatus: .pending,
                evidence: [
                    .init(id: "ev-sign", title: "Signing & bundle check", subtitle: "Waiting for pre-upload confirmation", metric: "Pending", status: .pending),
                    .init(id: "ev-notes", title: "Release notes draft", subtitle: "6 changes summarized", metric: "Review needed", status: .warning),
                    .init(id: "ev-testers", title: "Testers", subtitle: "Internal testing group", metric: "2 people", status: .neutral)
                ],
                question: CatchUpQuestion(
                    prompt: "Upload right now, or schedule for tomorrow morning?",
                    options: [
                        .init(id: "opt-now", ordinal: 1, label: "Upload now", detail: "Send the verified build to TestFlight right away.", recommended: true, recommendationPercent: 86),
                        .init(id: "opt-tomorrow", ordinal: 2, label: "Tomorrow at 9:00", detail: "Schedule the upload for tomorrow morning.", recommended: false, recommendationPercent: 14)
                    ],
                    multiple: false
                ),
                createdAtLabel: "Today 08:20",
                simulatedReplySummary: "Started uploading to TestFlight. I’ll let you know once it’s done.",
                simulatedReplyBadge: "Uploading"
            )
        }
        return CatchUpCard(
            id: "card-reply-release",
            sourceLabel: "배포 도우미",
            agentID: "agent-release",
            title: "테스트 빌드를 지금 올릴까요?",
            summary: "변경 6건이 검증됐습니다. TestFlight 업로드 시점을 골라 주세요.",
            status: .needsReply,
            headlineMetric: "6건 검증",
            headlineBadge: "업로드 대기",
            headlineBadgeStatus: .pending,
            evidence: [
                .init(id: "ev-sign", title: "서명·번들 검사", subtitle: "업로드 전 확인 대기", metric: "대기", status: .pending),
                .init(id: "ev-notes", title: "릴리스 노트 초안", subtitle: "변경 6건 요약 반영", metric: "확인 필요", status: .warning),
                .init(id: "ev-testers", title: "대상 테스터", subtitle: "내부 테스트 그룹", metric: "2명", status: .neutral)
            ],
            question: CatchUpQuestion(
                prompt: "지금 바로 업로드할까요, 내일 오전에 예약할까요?",
                options: [
                    .init(id: "opt-now", ordinal: 1, label: "지금 올리기", detail: "검증된 빌드를 바로 TestFlight로 보냅니다.", recommended: true, recommendationPercent: 86),
                    .init(id: "opt-tomorrow", ordinal: 2, label: "내일 오전 9시", detail: "아침 일정에 맞춰 업로드를 예약합니다.", recommended: false, recommendationPercent: 14)
                ],
                multiple: false
            ),
            createdAtLabel: "오늘 08:20",
            simulatedReplySummary: "TestFlight 업로드를 시작했습니다. 완료되면 다시 알려 드립니다.",
            simulatedReplyBadge: "전송 시작"
        )
    }

    static func threeOptionReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-shopping",
                sourceLabel: "Schedule assistant",
                agentID: "agent-family",
                title: "Where should I save the weekend packing list?",
                summary: "Organized 8 items for the trip. Choose where to share the list.",
                status: .needsReply,
                headlineMetric: "8 items",
                headlineBadge: "Needs reply",
                headlineBadgeStatus: .pending,
                evidence: [
                    .init(id: "ev-food", title: "Food & drinks", subtitle: "Groceries, produce, bottled water", metric: "5 items", status: .pending),
                    .init(id: "ev-gear", title: "Camp supplies", subtitle: "Firewood, fuel canisters, paper cups", metric: "3 items", status: .pending)
                ],
                question: CatchUpQuestion(
                    prompt: "Where should I save this list?",
                    options: [
                        .init(id: "opt-note", ordinal: 1, label: "Add to shared note", detail: "Add as a checklist in the shared note.", recommended: true, recommendationPercent: 74),
                        .init(id: "opt-reminder", ordinal: 2, label: "Save to Reminders", detail: "Save with a Friday afternoon reminder.", recommended: false, recommendationPercent: 19),
                        .init(id: "opt-chat", ordinal: 3, label: "Keep in chat only", detail: "Leave it in chat without writing to another app.", recommended: false, recommendationPercent: 7)
                    ],
                    multiple: false
                ),
                createdAtLabel: "Today 08:55",
                simulatedReplySummary: "Added all 8 items to the shared note.",
                simulatedReplyBadge: "Saved"
            )
        }
        return CatchUpCard(
            id: "card-reply-shopping",
            sourceLabel: "일정 비서",
            agentID: "agent-family",
            title: "주말 캠핑 장보기 목록을 어디에 둘까요?",
            summary: "필요한 품목 8개를 정리했습니다. 가족과 공유할 위치를 골라 주세요.",
            status: .needsReply,
            headlineMetric: "8개 품목",
            headlineBadge: "답변 대기",
            headlineBadgeStatus: .pending,
            evidence: [
                .init(id: "ev-food", title: "식재료 · 음료", subtitle: "고기, 채소, 생수 등", metric: "5개", status: .pending),
                .init(id: "ev-gear", title: "캠핑 소모품", subtitle: "장작, 부탄가스, 종이컵", metric: "3개", status: .pending)
            ],
            question: CatchUpQuestion(
                prompt: "정리한 목록을 어디에 저장할까요?",
                options: [
                    .init(id: "opt-note", ordinal: 1, label: "가족 메모에 추가", detail: "공유 메모에 체크리스트로 넣습니다.", recommended: true, recommendationPercent: 74),
                    .init(id: "opt-reminder", ordinal: 2, label: "미리 알림 저장", detail: "금요일 오후 알림과 함께 저장합니다.", recommended: false, recommendationPercent: 19),
                    .init(id: "opt-chat", ordinal: 3, label: "대화창에만 남기기", detail: "외부 앱에 쓰지 않고 대화 기록만 둡니다.", recommended: false, recommendationPercent: 7)
                ],
                multiple: false
            ),
            createdAtLabel: "오늘 08:55",
            simulatedReplySummary: "가족 공유 메모에 장보기 8개 항목을 추가했습니다.",
            simulatedReplyBadge: "저장 완료"
        )
    }

    static func multiSelectReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-multi",
                sourceLabel: "Cleanup helper",
                agentID: "agent-multi",
                title: "Choose items to clean up automatically",
                summary: "Found 3 old temporary groups. Pick the ones you want to remove.",
                status: .needsReply,
                headlineMetric: "3 groups",
                headlineBadge: "Multiple choice",
                headlineBadgeStatus: .pending,
                question: CatchUpQuestion(
                    prompt: "Select every item you want to clean up.",
                    options: [
                        .init(id: "m1", ordinal: 1, label: "Old logs", recommended: true),
                        .init(id: "m2", ordinal: 2, label: "Temp screenshots", recommended: true),
                        .init(id: "m3", ordinal: 3, label: "Downloaded archives", recommended: false)
                    ],
                    multiple: true
                ),
                createdAtLabel: "Today 09:05",
                simulatedReplySummary: "Cleaned up the selected items.",
                simulatedReplyBadge: "Cleaned"
            )
        }
        return CatchUpCard(
            id: "card-reply-multi",
            sourceLabel: "정리 도우미",
            agentID: "agent-multi",
            title: "자동 정리할 항목을 골라 주세요",
            summary: "오래된 임시 항목 3개를 찾았습니다. 원하는 항목만 골라 정리할 수 있습니다.",
            status: .needsReply,
            headlineMetric: "3개 후보",
            headlineBadge: "복수 선택",
            headlineBadgeStatus: .pending,
            question: CatchUpQuestion(
                prompt: "정리할 항목을 모두 골라 주세요.",
                options: [
                    .init(id: "m1", ordinal: 1, label: "오래된 로그", recommended: true),
                    .init(id: "m2", ordinal: 2, label: "임시 스크린샷", recommended: true),
                    .init(id: "m3", ordinal: 3, label: "내려받은 압축파일", recommended: false)
                ],
                multiple: true
            ),
            createdAtLabel: "오늘 09:05",
            simulatedReplySummary: "선택한 항목을 정리했습니다.",
            simulatedReplyBadge: "정리 완료"
        )
    }

    static func percentOnlyRecommendedReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-pct-only",
                sourceLabel: "Performance",
                agentID: "agent-perf",
                title: "Adjust the background sync interval?",
                summary: "The option with better battery savings has the higher score.",
                status: .needsReply,
                headlineMetric: "2 options",
                headlineBadge: "Needs review",
                headlineBadgeStatus: .pending,
                question: CatchUpQuestion(
                    prompt: "Choose a sync interval.",
                    options: [
                        .init(id: "p1", ordinal: 1, label: "Every 15 min", recommended: false, recommendationPercent: 78),
                        .init(id: "p2", ordinal: 2, label: "Every 5 min", recommended: false, recommendationPercent: 22)
                    ],
                    multiple: false
                ),
                createdAtLabel: "Today 09:08",
                simulatedReplySummary: "Updated the sync interval.",
                simulatedReplyBadge: "Applied"
            )
        }
        return CatchUpCard(
            id: "card-reply-pct-only",
            sourceLabel: "성능 분석",
            agentID: "agent-perf",
            title: "백그라운드 동기화 주기를 조정할까요?",
            summary: "배터리 절감 효과가 큰 쪽에 점수가 더 높습니다.",
            status: .needsReply,
            headlineMetric: "2가지 안",
            headlineBadge: "검토 대기",
            headlineBadgeStatus: .pending,
            question: CatchUpQuestion(
                prompt: "동기화 주기를 골라 주세요.",
                options: [
                    .init(id: "p1", ordinal: 1, label: "15분 간격", recommended: false, recommendationPercent: 78),
                    .init(id: "p2", ordinal: 2, label: "5분 간격", recommended: false, recommendationPercent: 22)
                ],
                multiple: false
            ),
            createdAtLabel: "오늘 09:08",
            simulatedReplySummary: "동기화 주기를 반영했습니다.",
            simulatedReplyBadge: "적용 완료"
        )
    }

    static func tiedPercentReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-tied",
                sourceLabel: "Schedule assistant",
                agentID: "agent-tie",
                title: "Which meeting time works better?",
                summary: "Both time slots have the same score.",
                status: .needsReply,
                headlineMetric: "Tied",
                headlineBadge: "Choose manually",
                headlineBadgeStatus: .neutral,
                question: CatchUpQuestion(
                    prompt: "Choose a time slot.",
                    options: [
                        .init(id: "t1", ordinal: 1, label: "2:00 PM", recommended: false, recommendationPercent: 50),
                        .init(id: "t2", ordinal: 2, label: "4:00 PM", recommended: false, recommendationPercent: 50)
                    ],
                    multiple: false
                ),
                createdAtLabel: "Today 09:09"
            )
        }
        return CatchUpCard(
            id: "card-reply-tied",
            sourceLabel: "일정 비서",
            agentID: "agent-tie",
            title: "회의 시간을 어느 쪽으로 잡을까요?",
            summary: "두 시간대 모두 조건이 같습니다.",
            status: .needsReply,
            headlineMetric: "동점",
            headlineBadge: "직접 선택",
            headlineBadgeStatus: .neutral,
            question: CatchUpQuestion(
                prompt: "시간대를 골라 주세요.",
                options: [
                    .init(id: "t1", ordinal: 1, label: "오후 2시", recommended: false, recommendationPercent: 50),
                    .init(id: "t2", ordinal: 2, label: "오후 4시", recommended: false, recommendationPercent: 50)
                ],
                multiple: false
            ),
            createdAtLabel: "오늘 09:09"
        )
    }

    static func unrecommendedReplyCard() -> CatchUpCard {
        if AppStrings.isEnglish() {
            return CatchUpCard(
                id: "card-reply-norec",
                sourceLabel: "Schedule assistant",
                agentID: "agent-neutral",
                title: "Where should I book lunch?",
                summary: "Both spots are open. Pick the one you prefer.",
                status: .needsReply,
                headlineMetric: "2 available",
                headlineBadge: "Choose manually",
                headlineBadgeStatus: .neutral,
                question: CatchUpQuestion(
                    prompt: "Which restaurant should I book?",
                    options: [
                        .init(id: "u1", ordinal: 1, label: "Bistro A", recommended: false),
                        .init(id: "u2", ordinal: 2, label: "Pasta B", recommended: false)
                    ],
                    multiple: false
                ),
                createdAtLabel: "Today 09:10",
                simulatedReplySummary: "Requested a reservation at the restaurant you chose.",
                simulatedReplyBadge: "Requested"
            )
        }
        return CatchUpCard(
            id: "card-reply-norec",
            sourceLabel: "일정 비서",
            agentID: "agent-neutral",
            title: "점심 식당을 어디로 예약할까요?",
            summary: "두 곳 모두 예약 가능합니다. 취향에 맞는 곳을 직접 골라 주세요.",
            status: .needsReply,
            headlineMetric: "2곳 가능",
            headlineBadge: "직접 선택",
            headlineBadgeStatus: .neutral,
            question: CatchUpQuestion(
                prompt: "어느 식당으로 예약할까요?",
                options: [
                    .init(id: "u1", ordinal: 1, label: "한식당 A", recommended: false),
                    .init(id: "u2", ordinal: 2, label: "파스타 B", recommended: false)
                ],
                multiple: false
            ),
            createdAtLabel: "오늘 09:10",
            simulatedReplySummary: "선택한 식당으로 예약을 요청했습니다.",
            simulatedReplyBadge: "예약 요청"
        )
    }

    static func summaryDemoEngine(now: Date = Date()) -> CatchUpDeckEngine {
        var engine = CatchUpDeckEngine(cards: defaultDeck())
        _ = engine.swipeCurrentCard(.up, in: CatchUpDeckEngine.initialWindow, now: now)
        _ = engine.swipeCurrentCard(.right, in: CatchUpDeckEngine.initialWindow, now: now)
        _ = engine.swipeCurrentCard(.right, in: CatchUpDeckEngine.initialWindow, now: now)
        _ = engine.swipeCurrentCard(.left, in: CatchUpDeckEngine.initialWindow, now: now)
        let expired = engine.flushExpiredDispatches(now: now.addingTimeInterval(4.0))
        for item in expired {
            engine.confirmDispatchedDecision(
                cardID: item.cardID,
                exchangeID: item.exchangeID,
                submission: item.submission
            )
        }
        return engine
    }

    static func afterReplyDemoEngine() -> CatchUpDeckEngine {
        let english = AppStrings.isEnglish()
        var card = twoOptionReplyCard()
        let replyChoice = english ? "Upload now" : "지금 올리기"
        let summary = card.simulatedReplySummary ?? (english
            ? "Started uploading to TestFlight. I’ll let you know once it’s done."
            : "TestFlight 업로드를 시작했습니다. 완료되면 다시 알려 드립니다.")
        card.replyPhase = .delivered(replyText: replyChoice, resultSummary: summary, keepsDecisionOpen: false)
        card.exchanges = [
            CatchUpExchange(id: "demo-ex-1", userText: replyChoice, agentReply: summary, isSending: false, failureReason: nil, keepsDecisionOpen: false)
        ]
        card.status = .completed
        card.triage = .answered
        card.headlineBadge = card.simulatedReplyBadge ?? (english ? "Uploading" : "전송 시작")
        card.headlineBadgeStatus = .done
        card.evidence = card.evidence.map { item in
            var copy = item
            if copy.status == .pending || copy.status == .warning {
                copy.status = .done
                copy.metric = AppStrings.text("catchUpEvidenceDone", defaultValue: "완료")
            }
            return copy
        }
        var engine = CatchUpDeckEngine(cards: [card, threeOptionReplyCard()])
        engine[CatchUpDeckEngine.initialWindow] = CatchUpDeck([card.id, threeOptionReplyCard().id])
        return engine
    }

    static func demoOpinionReplySummary(for card: CatchUpCard?, text: String) -> String {
        guard let card else {
            return AppStrings.text(
                "catchUpDemoOpinionFallback",
                defaultValue: "의견을 확인했습니다. 반영해서 이어서 정리하겠습니다."
            )
        }
        if card.status == .needsReply {
            let lower = text.lowercased()
            if text.contains("노트") || text.contains("정리") || lower.contains("notes") || lower.contains("summary") {
                return AppStrings.text(
                    "catchUpDemoReleaseNotesReply",
                    defaultValue: "릴리스 노트를 6건 요약으로 정리했습니다."
                )
            }
            return AppStrings.text("catchUpDemoOpinionApplied", defaultValue: "남겨 주신 의견을 반영했습니다.")
        }
        return card.simulatedReplySummary
            ?? AppStrings.text("catchUpDemoRequestPrepared", defaultValue: "요청한 내용을 정리해 두었습니다.")
    }

    static func demoVoicePartials() -> [String] {
        if AppStrings.isEnglish() {
            return [
                "Summarize",
                "Summarize the release",
                "Summarize the release notes",
                "Summarize the release notes first"
            ]
        }
        return [
            "릴리스",
            "릴리스 노트",
            "릴리스 노트 먼저",
            "릴리스 노트 먼저 정리해 줘"
        ]
    }
}

extension CatchUpStore {
    func startMotionTourIfNeeded(in window: UUID) {
        guard tourTask == nil else { return }
        tourWindow = window
        switch demoMode {
        case .motionTour: tourTask = Task { await tourWholeDeck() }
        case .motionTourV2: tourTask = Task { await tourVoiceOpinion() }
        case .motionTourV3: tourTask = Task { await tourSwipes() }
        default: break
        }
    }

    private func tourWholeDeck() async {
        guard await pause(0.9) else { return }
        openDeck(in: tourWindow, reduceMotion: reduceMotion)
        guard await pause(1.1) else { return }
        if let first = engine.card(in: tourWindow), let option = first.question?.primaryRecommendedOption {
            applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
                submitChoice(cardID: first.id, option: option)
            }
        }
        guard await pause(1.7) else { return }
        await swipe(.right, fingerY: 0.56)
        guard await pause(0.85) else { return }
        await swipe(.left, fingerY: 0.42)
        guard await pause(0.9) else { return }
        applyAnimation(AppMotion.resolve(AppMotion.appear, reduceMotion: reduceMotion)) {
            undoLastSwipe(in: tourWindow)
        }
        guard await pause(0.95) else { return }
        closeDeck(in: tourWindow, reduceMotion: reduceMotion)
    }

    private func tourVoiceOpinion() async {
        guard await pause(1.2) else { return }
        await swipe(.right, fingerY: 0.56)
        guard await pause(0.85) else { return }
        await swipe(.left, fingerY: 0.42)
        guard await pause(0.75) else { return }
        await runDemoChoreography(kind: .pullBack(peakFraction: -0.18, fingerY: 0.50))
        guard await pause(0.5) else { return }
        if let card = engine.card(in: tourWindow) {
            await dictateOpinion(cardID: card.id, partials: CatchUpSampleData.demoVoicePartials())
        }
        guard await pause(2) else { return }
        await flick(.right, fingerY: 0.52)
    }

    private func tourSwipes() async {
        guard await pause(0.95) else { return }
        await swipe(.right, fingerY: 0.56)
        guard await pause(0.85) else { return }
        await swipe(.left, fingerY: 0.42)
        guard await pause(0.8) else { return }
        await runDemoChoreography(kind: .pullBack(peakFraction: -0.17, fingerY: 0.50))
        guard await pause(0.65) else { return }
        await flick(.right, fingerY: 0.52)
    }

    private func pause(_ seconds: Double) async -> Bool {
        try? await Task.sleep(for: .seconds(seconds))
        return !Task.isCancelled
    }

    private func swipe(_ direction: CatchUpSwipeDirection, fingerY: CGFloat) async {
        await threeBeatSwipe(direction, fingerY: fingerY, beat1: 0.28, beat2: 0.17)
    }

    private func flick(_ direction: CatchUpSwipeDirection, fingerY: CGFloat) async {
        await threeBeatSwipe(
            direction, fingerY: fingerY, beat1: 0.18, beat2: AppMotion.SwipeChoreography.beat2FastFlickDuration
        )
    }

    private func threeBeatSwipe(
        _ direction: CatchUpSwipeDirection, fingerY: CGFloat, beat1: Double, beat2: Double
    ) async {
        await runDemoChoreography(
            kind: .threeBeatSwipe(
                direction: direction,
                fingerY: fingerY,
                beat1Duration: beat1,
                beat2Duration: beat2,
                beat3Duration: AppMotion.SwipeChoreography.beat3ExitDuration
            )
        )
    }

    private func runDemoChoreography(kind: CatchUpDemoChoreography.Kind) async {
        guard let cardID = engine.card(in: tourWindow)?.id else { return }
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

    private func dictateOpinion(cardID: String, partials: [String]) async {
        demoVoiceCardID = cardID
        demoVoiceDraft = ""
        applyAnimation(AppMotion.resolve(AppMotion.press, reduceMotion: reduceMotion)) {
            demoVoiceListening = true
        }
        guard await pause(0.26) else { return }
        for partial in partials {
            applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
                demoVoiceDraft = partial
            }
            guard await pause(0.32) else { return }
        }
        guard await pause(0.34) else { return }
        applyAnimation(AppMotion.resolve(AppMotion.morph, reduceMotion: reduceMotion)) {
            demoVoiceListening = false
            demoVoiceDraft = ""
            demoVoiceCardID = nil
            submitFreeformReply(cardID: cardID, in: tourWindow, text: partials.last ?? "")
        }
    }
}
#endif
