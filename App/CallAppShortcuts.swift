#if os(iOS) && canImport(AppIntents)
import AppIntents

struct MobileDeskAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCallIntent(),
            phrases: [
                "\(.applicationName) 통화 시작",
                "\(.applicationName) 화면 공유 통화",
                "\(.applicationName)으로 전화 걸기",
                "Start a \(.applicationName) call",
                "Start \(.applicationName) screen share"
            ],
            shortTitle: "intentStartCallTitle",
            systemImageName: "phone.fill"
        )
        AppShortcut(
            intent: ToggleCallIntent(),
            phrases: [
                "\(.applicationName) 통화 전환",
                "Toggle \(.applicationName) call"
            ],
            shortTitle: "intentToggleCallTitle",
            systemImageName: "phone.arrow.up.right"
        )
        AppShortcut(
            intent: EndCallIntent(),
            phrases: [
                "\(.applicationName) 통화 종료",
                "\(.applicationName) 통화 끝내기",
                "End \(.applicationName) call"
            ],
            shortTitle: "intentEndCallTitle",
            systemImageName: "phone.down.fill"
        )
        AppShortcut(
            intent: WaitingDecisionsIntent(),
            phrases: [
                "\(.applicationName) 결정 보기",
                "\(.applicationName)에서 기다리는 결정 알려 줘",
                "Show \(.applicationName) decisions",
                "What is waiting in \(.applicationName)"
            ],
            shortTitle: "intentDecisionsTitle",
            systemImageName: "tray.full"
        )
        AppShortcut(
            intent: AnswerDecisionIntent(),
            phrases: [
                "\(.applicationName) 결정에 답하기",
                "Answer a \(.applicationName) decision"
            ],
            shortTitle: "intentAnswerDecisionTitle",
            systemImageName: "checkmark.circle"
        )
        AppShortcut(
            intent: SendOpinionIntent(),
            phrases: [
                "\(.applicationName) 결정에 의견 보내기",
                "Send an opinion on a \(.applicationName) decision"
            ],
            shortTitle: "intentSendOpinionTitle",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: SendMessageIntent(),
            phrases: [
                "\(.applicationName)에서 \(\.$agent)에게 글 보내기",
                "\(.applicationName)에서 글 보내기",
                "Message \(\.$agent) in \(.applicationName)",
                "Send a message in \(.applicationName)"
            ],
            shortTitle: "intentSendMessageTitle",
            systemImageName: "paperplane"
        )
        AppShortcut(
            intent: LastAnswerIntent(),
            phrases: [
                "\(.applicationName)에서 \(\.$agent)의 마지막 답 알려 줘",
                "\(.applicationName) 마지막 답 보기",
                "What did \(\.$agent) say in \(.applicationName)",
                "Show the last answer in \(.applicationName)"
            ],
            shortTitle: "intentLastAnswerTitle",
            systemImageName: "quote.bubble"
        )
        AppShortcut(
            intent: StopAgentIntent(),
            phrases: [
                "\(.applicationName)에서 \(\.$agent) 멈추기",
                "\(.applicationName) 에이전트 멈추기",
                "Stop \(\.$agent) in \(.applicationName)",
                "Stop an agent in \(.applicationName)"
            ],
            shortTitle: "intentStopAgentTitle",
            systemImageName: "stop.circle"
        )
    }
}
#endif
