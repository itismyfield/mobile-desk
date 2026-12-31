import Foundation

enum CatchUpDemoMode: String, Sendable, Equatable {
    case bundle
    case done
    case skipped
    case needsReply = "needs-reply"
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

    static func doneCard() -> CatchUpCard {
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        CatchUpCard(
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
        _ = engine.swipeCurrentCard(.up, now: now)
        _ = engine.swipeCurrentCard(.right, now: now)
        _ = engine.swipeCurrentCard(.right, now: now)
        _ = engine.swipeCurrentCard(.left, now: now)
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
        var card = twoOptionReplyCard()
        let summary = "TestFlight 업로드를 시작했습니다. 완료되면 다시 알려 드립니다."
        card.replyPhase = .delivered(replyText: "지금 올리기", resultSummary: summary, keepsDecisionOpen: false)
        card.exchanges = [
            CatchUpExchange(id: "demo-ex-1", userText: "지금 올리기", agentReply: summary, isSending: false, failureReason: nil, keepsDecisionOpen: false)
        ]
        card.status = .completed
        card.triage = .answered
        card.headlineBadge = "전송 시작"
        card.headlineBadgeStatus = .done
        card.evidence = card.evidence.map { item in
            var copy = item
            if copy.status == .pending || copy.status == .warning {
                copy.status = .done
                copy.metric = "완료"
            }
            return copy
        }
        var engine = CatchUpDeckEngine(cards: [card, threeOptionReplyCard()])
        engine.activeOrder = [card.id, threeOptionReplyCard().id]
        engine.passTotal = 2
        return engine
    }
}
#endif
