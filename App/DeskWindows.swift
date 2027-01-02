import Foundation
import Observation

enum DeskTab {
    case chat, call, automations, skills, settings
}

@MainActor
@Observable
final class DeskWindowState {
    let id = UUID()
    let router = ChatNavigationRouter()
    var tab: DeskTab = AutomationsDemoMode.current() == nil ? .chat : .automations
    var showsEnrollment = false
    var showsCallAISelector = false

    func open(_ url: URL, catchUp: CatchUpStore) {
        switch SharedWidgetLink(url: url) {
        case .catchUp:
            tab = .chat
            catchUp.openDeck(in: id, reduceMotion: catchUp.reduceMotion)
        case .agent(let id, let channelID):
            router.open(agentID: id, channelID: channelID)
        case nil:
            break
        }
    }
}

@MainActor
final class DeskWindows {
    private struct Window {
        weak var state: DeskWindowState?
    }

    private var windows: [Window] = []
    var front: DeskWindowState? { windows.reversed().compactMap(\.state).first }
    let catchUp: CatchUpStore

    init(catchUp: CatchUpStore) {
        self.catchUp = catchUp
    }

    func register(_ state: DeskWindowState, notifications: QuestionNotifications) {
        windows.removeAll { $0.state == nil }
        if !windows.contains(where: { $0.state === state }) {
            #if DEBUG
            if windows.isEmpty {
                state.showsCallAISelector = CallAISelectorDemoMode.fromProcessArguments() != nil
                if state.showsCallAISelector || CallTaskStatusController.demoState() != nil
                    || ProcessInfo.processInfo.arguments.contains("-call-panel-notice-demo")
                    || ProcessInfo.processInfo.arguments.contains("-call-reply-demo") {
                    state.tab = .call
                }
            }
            #endif
            windows.insert(Window(state: state), at: 0)
        }
        catchUp.register(state.id, keeping: Set(windows.compactMap { $0.state?.id }))
        state.router.onOpen = { [weak state, weak catchUp] in
            guard let state, let catchUp else { return }
            state.tab = .chat
            if catchUp.engine[state.id].isPresented {
                catchUp.closeDeck(in: state.id, reduceMotion: catchUp.reduceMotion)
            }
        }
        notifications.setRouteHandler { [weak self] route in
            guard let self, let front else { return false }
            switch route {
            case .chat(let agentID, let channelID):
                front.router.open(agentID: agentID, channelID: channelID)
            case .catchUp(let decisionID):
                if let decisionID {
                    Task.immediate { [catchUp, id = front.id] in
                        await catchUp.openDecision(decisionID, in: id, reduceMotion: catchUp.reduceMotion)
                    }
                } else {
                    catchUp.openDeck(in: front.id, reduceMotion: catchUp.reduceMotion)
                }
            }
            return true
        }
    }

    func activate(_ state: DeskWindowState) {
        windows.removeAll { $0.state == nil || $0.state === state }
        windows.append(Window(state: state))
    }

    func consume(_ inbox: SharedHandoffInbox, client: BridgeClient) async {
        guard let front else { return }
        await inbox.consume(client: client, router: front.router)
    }

    func handleSetupIfReady(_ lifecycle: CallLifecycle) {
        guard lifecycle.canInteract, let front,
              let destination = lifecycle.runtime.consumePendingSetupDestination() else { return }
        switch destination {
        case .signIn:
            front.tab = .call
        case .microphone:
            front.tab = .call
            Task { await lifecycle.runtime.promptMicrophoneSetupIfNeeded() }
        case .enrollment:
            front.tab = .settings
            front.showsEnrollment = true
        case .callAISelector:
            front.tab = .call
            front.showsCallAISelector = lifecycle.runtime.ownerConsent == nil
        }
    }
}
