#if os(iOS) && canImport(AppIntents)
import AppIntents

@available(iOS 17.0, *)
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
            shortTitle: "통화 시작",
            systemImageName: "phone.fill"
        )
        AppShortcut(
            intent: ToggleCallIntent(),
            phrases: [
                "\(.applicationName) 통화 전환",
                "Toggle \(.applicationName) call"
            ],
            shortTitle: "통화 전환",
            systemImageName: "phone.arrow.up.right"
        )
        AppShortcut(
            intent: EndCallIntent(),
            phrases: [
                "\(.applicationName) 통화 종료",
                "\(.applicationName) 통화 끝내기",
                "End \(.applicationName) call"
            ],
            shortTitle: "통화 종료",
            systemImageName: "phone.down.fill"
        )
    }
}
#endif
