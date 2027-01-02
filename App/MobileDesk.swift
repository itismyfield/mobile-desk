import AppIntents
import AVFAudio
import BackgroundTasks
#if canImport(NetworkExtension)
import NetworkExtension
#endif
import SwiftUI
import WidgetKit

private extension SharedHandoffInbox {
    private static let workingWindow: TimeInterval = 2 * 60 * 60
    private static let refreshInterval: TimeInterval = 30 * 60
    static let refreshTaskID = (Bundle.main.bundleIdentifier ?? "MobileDesk") + ".widgetRefresh"

    private static func hasWidgets() async -> Bool {
        await withCheckedContinuation { continuation in
            WidgetCenter.shared.getCurrentConfigurations { result in
                continuation.resume(returning: (try? result.get())?.isEmpty == false)
            }
        }
    }

    @discardableResult
    func scheduleRefresh() async -> Bool {
        guard store.loadSnapshot() != nil, await Self.hasWidgets() else { return false }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: Self.refreshInterval)
        try? await BGTaskScheduler.shared.submitTaskRequest(request)
        return true
    }

    func refresh(catchUp: CatchUpStore, client: BridgeClient, locale: Locale) async {
        guard await scheduleRefresh() else { return }
        do {
            try await client.refreshLatestMessages()
        } catch where (error as? BridgeError)?.isTransportOffline == true {
            return
        } catch {}
        await catchUp.refreshFromBridge()
        await publish(catchUp: catchUp, client: client, locale: locale)
    }

    func stopWidgetRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskID)
        let hadSnapshot = store.loadSnapshot() != nil
        clear()
        if hadSnapshot { WidgetCenter.shared.reloadAllTimelines() }
    }

    func publish(catchUp: CatchUpStore, client: BridgeClient, locale: Locale) async {
        guard catchUp.demoMode == nil else { return }
        let bridge = await client.cachedSnapshot()
        guard let grantVersion = bridge.grantVersion else {
            stopWidgetRefresh()
            return
        }
        guard catchUp.lastSyncedAt != nil || !catchUp.engine.cards.isEmpty,
              let syncedAt = store.syncDate(latest: catchUp.lastSyncedAt, grantVersion: grantVersion) else { return }
        let snapshot = Self.makeSnapshot(
            engine: catchUp.engine, bridge: bridge, grantVersion: grantVersion, locale: locale, syncedAt: syncedAt
        )
        guard (try? store.saveSnapshot(snapshot)) == true else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func makeSnapshot(
        engine: CatchUpDeckEngine,
        bridge: BridgeCacheSnapshot,
        grantVersion: String,
        locale: Locale,
        syncedAt: Date
    ) -> SharedAgentStatusSnapshot {
        let now = Date()
        let sorted = AgentPickerMetrics.sortedEntries(bridge.agents, snapshot: bridge, locale: locale)
        let entries = sorted.map {
            SharedAgentEntry(id: $0.agent.id, name: $0.agent.title(locale), channelID: $0.agent.channels.first?.id)
        }
        let cards = engine.cards
        let waiting = cards.filter(\.isUnansweredQuestion)
        let attention = cards.filter {
            $0.needsAttentionInBundle && ($0.status == .failed || $0.status == .stalled)
        }
        let waitingAgentIDs = Set(waiting.map(\.agentID))
        let repliedAgentIDs = Set(cards.filter { $0.triage == .awaitingAgentReply }.map(\.agentID))
        let working = entries.filter { entry in
            guard !waitingAgentIDs.contains(entry.id) else { return false }
            if repliedAgentIDs.contains(entry.id) { return true }
            guard let message = bridge.latestMessage(for: entry.id), message.role == "user",
                  let sentAt = BridgeTimestamp.date(message.createdAt) else { return false }
            return now.timeIntervalSince(sentAt) < workingWindow
        }
        let channels = Dictionary(entries.map { ($0.id, $0.channelID) }, uniquingKeysWith: { first, _ in first })
        let cardItems = (waiting + attention).map { card in
            let state: SharedAgentState = switch card.status {
            case .failed: .failed
            case .stalled: .stalled
            default: .waiting
            }
            return SharedStatusItem(
                id: card.id, agentID: card.agentID, channelID: channels[card.agentID] ?? nil,
                agentName: card.sourceLabel, title: card.title, state: state
            )
        }
        let workingItems = working.map {
            SharedStatusItem(id: "working-\($0.id)", agentID: $0.id, channelID: $0.channelID,
                             agentName: $0.name, title: "", state: .working)
        }
        return SharedAgentStatusSnapshot(
            grantVersion: grantVersion,
            bridgeURL: bridge.bridgeURL,
            agents: entries,
            unreadCount: engine.unseenCount,
            pendingDecisionCount: waiting.count,
            workingCount: working.count,
            updatedAt: syncedAt,
            items: cardItems + workingItems,
            knownIDs: cards.map(\.id)
        )
    }
}

private struct SharedDataSync: ViewModifier {
    let inbox: SharedHandoffInbox
    let catchUpStore: CatchUpStore
    let client: BridgeClient
    let router: ChatNavigationRouter
    let locale: Locale
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onChange(of: phase, initial: true) {
                switch phase {
                case .active:
                    consume()
                case .background:
                    inbox.retryDeferredOnNextOpen()
                    publish()
                    Task { await inbox.scheduleRefresh() }
                default:
                    break
                }
            }
            .onChange(of: catchUpStore.isRefreshingFromBridge) { _, refreshing in
                guard !refreshing else { return }
                publish()
                consume()
            }
            .onChange(of: catchUpStore.engine.cards.filter(\.isUnansweredQuestion).count) { publish() }
            .onChange(of: catchUpStore.engine.unseenCount) { publish() }
            .task {
                for await _ in NotificationCenter.default.notifications(named: .bridgeGrantCleared).map({ _ in () }) {
                    inbox.stopWidgetRefresh()
                }
            }
            .onChange(of: inbox.presentedFailure == nil) { _, dismissed in
                guard dismissed else { return }
                Task { inbox.presentNextFailure() }
            }
            .alert(
                "handoffFailedTitle",
                isPresented: Binding(
                    get: { inbox.presentedFailure != nil },
                    set: { if !$0 { inbox.dismissFailure() } }
                ),
                presenting: inbox.presentedFailure
            ) { failure in
                ForEach(failure.channels) { channel in
                    Button("handoffDeliverTo \(channel.name)") {
                        inbox.redirect(failure, to: channel.id)
                        consume()
                    }
                }
                Button("handoffKeep", role: .cancel) { inbox.dismissFailure() }
                Button("handoffDelete", role: .destructive) { inbox.delete(failure) }
            } message: { failure in
                if failure.channels.isEmpty {
                    Text("handoffFailedBody \(failure.item.agentName)")
                } else {
                    Text("handoffChannelMissingBody \(failure.item.agentName)")
                }
            }
    }

    private func publish() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-chat-demo") { return }
        #endif
        Task { await inbox.publish(catchUp: catchUpStore, client: client, locale: locale) }
    }

    private func consume() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-chat-demo") { return }
        #endif
        guard phase == .active else { return }
        Task { await inbox.consume(client: client, router: router) }
    }
}

@MainActor
@Observable
private final class CallLifecycle {
    private var foreground = false
    private var unlocked = false
    private var pending = 0
    @ObservationIgnored private var tail: Task<Void, Never>?

    var canInteract: Bool { foreground && unlocked && pending == 0 }

    func update(_ runtime: CallRuntime, active: Bool? = nil, protectedDataAvailable: Bool? = nil) {
        let nextForeground = active ?? foreground
        let nextUnlocked = protectedDataAvailable ?? unlocked
        let phaseChanged = foreground != nextForeground
        let lockChanged = unlocked != nextUnlocked
        guard phaseChanged || lockChanged else { return }
        foreground = nextForeground
        unlocked = nextUnlocked
        let previous = pending == 0 ? nil : tail
        pending += 1
        tail = Task.immediate {
            await previous?.value
            if phaseChanged {
                if nextForeground { runtime.enteredForeground() }
                else { await runtime.enteredBackground() }
            }
            if lockChanged {
                if nextUnlocked { runtime.screenUnlocked() }
                else { await runtime.screenLocked() }
            }
            self.pending -= 1
        }
    }
}

private enum DeskTab {
    case chat, call, automations, skills, settings
}

#if os(iOS) && canImport(UIKit)
import UIKit

final class MobileDeskAppDelegate: NSObject, UIApplicationDelegate {
    private final class TaskIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid
        func store(_ value: UIBackgroundTaskIdentifier) { lock.withLock { id = value } }
        func take() -> UIBackgroundTaskIdentifier {
            lock.withLock {
                let current = id
                id = .invalid
                return current
            }
        }
    }

    @MainActor
    private static func syncActivityPushTokens(_ snapshot: ActivityPushTokenSnapshot) async {
        let box = TaskIDBox()
        let started = UIApplication.shared.beginBackgroundTask(withName: "MobileDeskActivityPushTokenSync") {
            let expired = box.take()
            if expired != .invalid {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(expired)
                }
            }
        }
        box.store(started)
        await TunnelIPC.setActivityPushTokensIfConnected(ActivityPushTokens(
            environment: snapshot.environment,
            bundleID: snapshot.bundleID,
            pushToStartToken: snapshot.pushToStartToken,
            activityPushToken: snapshot.activityPushToken,
            activityID: snapshot.activityID
        ))
        let remaining = box.take()
        if remaining != .invalid {
            UIApplication.shared.endBackgroundTask(remaining)
        }
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        #if canImport(ActivityKit) && canImport(AppIntents)
        ControlActivityStopBus.shared.registerFallback {
            await TunnelIPC.pauseMacControlIfConnected()
            await ControlLiveActivityManager.endAllHomeAgentImmediate()
        }
        ActivityPushTokenObserver.shared.start { snapshot in
            await Self.syncActivityPushTokens(snapshot)
        }
        #if canImport(NetworkExtension)
        Task {
            for await _ in TunnelVPNStatus.connections() {
                ActivityPushTokenObserver.shared.pushCurrentIfAvailable(force: true)
            }
        }
        #endif
        #endif
        return true
    }
}
#endif

@main
struct MobileDesk: App {
    #if os(iOS) && canImport(UIKit)
    @UIApplicationDelegateAdaptor(MobileDeskAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("language") private var language = "auto"
    @State private var selectedTab: DeskTab
    @State private var showingEnrollmentSheet = false
    @State private var callRuntime: CallRuntime
    @State private var callLifecycle = CallLifecycle()
    @State private var catchUpStore: CatchUpStore
    @State private var chatNavigationRouter = ChatNavigationRouter()
    @State private var conversations: Conversations
    @State private var sharedInbox: SharedHandoffInbox
    private let bridgeClient: BridgeClient = .shared

    init() {
        ControlEnrollmentController.onEnrollmentDeleted = {
            await TunnelProxyProvisioner.clearProxyIfConnected()
        }
        let runtime = CallRuntime()
        let catchUp = CatchUpStore(), sharedInbox = SharedHandoffInbox()
        let conversations = Conversations(
            client: .shared, isDemo: Chat.isDemo,
            inbox: CardInbox { await CrateDeviceSession.configured?.send($0) ?? .unsent }
        )
        runtime.agentActions = AgentActions(conversations: conversations, catchUp: catchUp) {
            if catchUp.lastSyncedAt == nil { await catchUp.refreshFromBridge() }
            let language = UserDefaults.standard.string(forKey: "language") ?? "auto"
            await sharedInbox.publish(catchUp: catchUp, client: .shared, locale: Self.locale(for: language))
        }
        let shortcuts = AgentShortcuts(
            host: runtime, catchUp: catchUp, client: .shared,
            post: { notification in
                await withCheckedContinuation { continuation in
                    notification.post { _ in continuation.resume() }
                }
            },
            show: { [weak runtime] in runtime?.notifications.deliverRoute(.catchUp(decisionID: $0)) }
        )
        runtime.notifications.shortcuts = shortcuts
        AppDependencyManager.shared.add(dependency: shortcuts)
        _catchUpStore = State(initialValue: catchUp)
        _conversations = State(initialValue: conversations)
        _sharedInbox = State(initialValue: sharedInbox)
        #if DEBUG
        if let log = ProcessInfo.processInfo.environment["HAPTIC_LOG"] {
            AppHaptics.shared.onEvent = { _ in
                let events = AppHaptics.shared.recordedEvents.map { "\($0)" }
                try? events.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
            }
        }
        if let demo = CallAISelectorDemoMode.fromProcessArguments() {
            runtime.applyModelSheetDemo(demo)
            _selectedTab = State(initialValue: .call)
        } else if let taskDemo = CallTaskStatusController.demoState() {
            runtime.taskStatus.applyDemoCard(taskDemo)
            _selectedTab = State(initialValue: .call)
        } else if ProcessInfo.processInfo.arguments.contains("-call-panel-notice-demo") {
            _selectedTab = State(initialValue: .call)
        } else {
            _selectedTab = State(initialValue: AutomationsDemoMode.current() == nil ? .chat : .automations)
        }
        #else
        _selectedTab = State(initialValue: AutomationsDemoMode.current() == nil ? .chat : .automations)
        #endif
        _callRuntime = State(initialValue: runtime)
    }

    private var resolvedLocale: Locale { Self.locale(for: language) }

    private static func locale(for language: String) -> Locale {
        language == "auto" ? .autoupdatingCurrent : Locale(identifier: language)
    }

    private func openWidgetLink(_ url: URL) {
        switch SharedWidgetLink(url: url) {
        case .catchUp:
            selectedTab = .chat
            catchUpStore.openDeck(reduceMotion: reduceMotion)
        case .agent(let id, let channelID):
            chatNavigationRouter.open(agentID: id, channelID: channelID)
        case nil:
            break
        }
    }

    private func handlePendingSetupIfReady() {
        guard callLifecycle.canInteract,
              let destination = callRuntime.consumePendingSetupDestination() else { return }
        switch destination {
        case .signIn:
            selectedTab = .call
        case .microphone:
            selectedTab = .call
            Task { await callRuntime.promptMicrophoneSetupIfNeeded() }
        case .enrollment:
            selectedTab = .settings
            showingEnrollmentSheet = true
        case .callAISelector:
            selectedTab = .call
            callRuntime.requestOpenCallAISelector()
        }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
            if ProcessInfo.processInfo.arguments.contains("-bot-avatar-stage") {
                BotAvatarStageView()
            } else {
                desk
            }
            #else
            desk
            #endif
        }
        .backgroundTask(.appRefresh(SharedHandoffInbox.refreshTaskID)) {
            await sharedInbox.refresh(catchUp: catchUpStore, client: bridgeClient, locale: resolvedLocale)
        }
    }

    private var desk: some View {
        Group {
            ZStack {
                TabView(selection: $selectedTab) {
                    Chat(
                        conversations: conversations,
                        catchUpStore: catchUpStore,
                        navigationRouter: chatNavigationRouter
                    )
                        .tabItem { Label("chat", systemImage: "bubble.left.and.bubble.right") }
                        .tag(DeskTab.chat)
                    CallView(runtime: callRuntime, canInteract: {
                        callLifecycle.canInteract
                    })
                    .tabItem { Label("callTab", systemImage: "phone") }
                    .tag(DeskTab.call)
                    NavigationStack {
                        AutomationsView(client: bridgeClient)
                    }
                    .tabItem { Label("autoTitle", systemImage: "calendar.badge.clock") }
                    .tag(DeskTab.automations)
                    CallProfileView()
                        .tabItem { Label("profileSkills", systemImage: "list.bullet.rectangle") }
                        .tag(DeskTab.skills)
                    VoicePreview(
                        language: $language,
                        onRequestNotificationPermission: {
                            #if os(iOS)
                            await callRuntime.requestNotificationPermissionIfNeeded()
                            #endif
                        }
                    )
                        .tabItem { Label("settings", systemImage: "slider.horizontal.3") }
                        .tag(DeskTab.settings)
                }
                .accessibilityHidden(catchUpStore.isDeckPresented)

                if catchUpStore.isDeckPresented {
                    CatchUpDeckOverlay(store: catchUpStore)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("catchUpDeck")
                        .zIndex(10)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .move(edge: .top)
                                        .combined(with: .scale(scale: 0.94, anchor: .top))
                                        .combined(with: .opacity),
                                    removal: .scale(scale: 0.92, anchor: .top)
                                        .combined(with: .opacity)
                                )
                        )
                }
            }
            .environment(chatNavigationRouter)
            .toggleStyle(TouchTargetToggleStyle())
            .labeledContentStyle(ReadableLabeledContentStyle())
            .tint(.accentText)
            .task(id: phase == .active ? CrateDeviceSession.configured?.revision : nil) {
                guard phase == .active else { return }
                await CrateDeviceSession.configured?.run()
            }
            #if os(iOS) && canImport(NetworkExtension)
            .task(id: phase == .active) {
                guard phase == .active, CrateDeviceSession.configured != nil else { return }
                let retainedManager: NETunnelProviderManager? = if let id = TunnelIPC.providerBundleIdentifier() {
                    try? await TunnelIPC.existing(providerBundleIdentifier: id)
                } else {
                    nil
                }
                for await note in NotificationCenter.default.notifications(named: .NEVPNStatusDidChange) {
                    if let conn = note.object as? NEVPNConnection, conn.status != .connected { continue }
                    if CrateDeviceSession.configured?.notice == "crateVPNRequired" {
                        CrateDeviceSession.configured?.retry()
                    }
                }
                _ = retainedManager
            }
            #endif
            #if DEBUG && os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
            .task {
                guard let demo = GoalDemoMode.current() else { return }
                await ControlLiveActivityManager.endAllHomeAgentImmediate()
                if case .start(let goalText) = demo {
                    callRuntime.liveActivity.start(goalText: goalText, source: .homeAgent)
                }
            }
            #endif
            .onChange(of: chatNavigationRouter.pendingTarget) { _, target in
                guard target != nil else { return }
                selectedTab = .chat
                if catchUpStore.isDeckPresented {
                    catchUpStore.closeDeck(reduceMotion: reduceMotion)
                }
            }
            .onAppear {
                #if os(iOS)
                callRuntime.notifications.setRouteHandler { route in
                    switch route {
                    case .chat(let agentID, let channelID):
                        chatNavigationRouter.open(agentID: agentID, channelID: channelID)
                    case .catchUp(let decisionID):
                        if let decisionID {
                            Task { await catchUpStore.openDecision(decisionID, reduceMotion: reduceMotion) }
                        } else {
                            catchUpStore.openDeck(reduceMotion: reduceMotion)
                        }
                    }
                }
                #endif
                catchUpStore.reduceMotion = reduceMotion
                #if DEBUG || MOBILE_DESK_LOCAL_TUNNEL_TEST
                catchUpStore.startMotionTourIfNeeded()
                #endif
                #if DEBUG && canImport(UIKit)
                let args = ProcessInfo.processInfo.arguments
                if let idx = args.firstIndex(of: "-appearance-demo"), idx + 1 < args.count {
                    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                        scene.windows.forEach { $0.overrideUserInterfaceStyle = args[idx + 1] == "dark" ? .dark : .light }
                    }
                }
                if let idx = args.firstIndex(of: "-catchup-orientation"),
                   idx + 1 < args.count,
                   args[idx + 1] == "landscape" {
                    for scene in UIApplication.shared.connectedScenes {
                        if let windowScene = scene as? UIWindowScene {
                            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                        }
                    }
                }
                #endif
            }
            .onChange(of: reduceMotion) { _, newValue in
                catchUpStore.reduceMotion = newValue
            }
            .onChange(of: conversations.agents, initial: true) {
                MobileDeskAppShortcuts.updateAppShortcutParameters()
            }
            .onChange(of: callRuntime.pendingSetupDestination) { _, _ in
                handlePendingSetupIfReady()
            }
            .onChange(of: callLifecycle.canInteract) { _, ready in
                guard ready else { return }
                handlePendingSetupIfReady()
                Task {
                    await callRuntime.resumePendingScreenShareIfReady()
                }
            }
            .sheet(isPresented: $showingEnrollmentSheet) {
                ControlEnrollmentView(embedded: false)
            }
            .sheet(item: Binding(get: { callRuntime.ownerConsent }, set: { _ in })) { request in
                ControlConsentSheet(runtime: callRuntime, request: request, canInteract: { callLifecycle.canInteract })
                    .interactiveDismissDisabled()
            }
            .onOpenURL(perform: openWidgetLink)
            .modifier(SharedDataSync(
                inbox: sharedInbox,
                catchUpStore: catchUpStore,
                client: bridgeClient,
                router: chatNavigationRouter,
                locale: resolvedLocale
            ))
            .environment(\.locale, resolvedLocale)
            .onChange(of: phase, initial: true) {
                callLifecycle.update(
                    callRuntime, active: phase == .active,
                    protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
                )
                if phase == .active {
                    Task {
                        let proxyStatus = await TunnelProxyProvisioner.syncIfReady()
                        #if os(iOS)
                        if proxyStatus?.authorizedMacIPs.isEmpty == false || proxyStatus?.pendingClaimIPs.isEmpty == false {
                            await callRuntime.requestNotificationPermissionIfNeeded()
                        }
                        #endif
                    }
                    Task {
                        await catchUpStore.refreshFromBridge()
                    }
                    Task.detached(priority: .utility) {
                        _ = await DeviceImageCache.shared.proactiveRefreshIfNeeded()
                    }
                } else if phase == .background {
                    catchUpStore.flushPendingDispatchesNow()
                }
            }
            .observeVPNStatusForProxy()
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                guard let id = callRuntime.connectionID else { return }
                let began = notification.beganAudioInterruption
                Task {
                    if began { await callRuntime.interrupted(connectionID: id, routeLost: false) }
                    else { await callRuntime.resumeBridgeAudio() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
                guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                      let id = callRuntime.connectionID else { return }
                Task { await callRuntime.interrupted(connectionID: id, routeLost: true) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                callLifecycle.update(callRuntime, protectedDataAvailable: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                callLifecycle.update(callRuntime, protectedDataAvailable: true)
            }
        }
    }
}

struct VoicePreview: View {
    @Binding var language: String
    var onRequestNotificationPermission: (@MainActor @Sendable () async -> Void)? = nil
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("preferredKoreanVoiceID") private var preferredKoreanVoiceID = ""
    @AppStorage("speechRateMultiplier") private var speechRateMultiplier = 1.0
    @AppStorage("callAudioRouteMode") private var callAudioRouteMode: CallAudioRouteMode = .a2dpMediaCoexistence
    @State private var voice = Voice()
    @State private var koreanVoices: [SpeechVoiceDescriptor] = []
    @State private var recommendsEnhancedKoreanVoice = false
    @State private var sample = ""
    @State private var draggedRate: Double?

    private var selectedVoice: Binding<String> {
        Binding(get: {
            koreanVoices.contains { $0.identifier == preferredKoreanVoiceID } ? preferredKoreanVoiceID : ""
        }, set: { preferredKoreanVoiceID = $0 })
    }

    private var selectedVoiceLabel: Text {
        koreanVoices.first { $0.identifier == selectedVoice.wrappedValue }.map(voiceLabel) ?? Text("automaticVoice")
    }

    private var speechSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            MenuPickerField(title: "koreanVoice", selection: selectedVoice, value: selectedVoiceLabel) {
                Text("automaticVoice").tag("")
                ForEach(koreanVoices, id: \.identifier) { descriptor in
                    voiceLabel(descriptor).tag(descriptor.identifier)
                }
            }
            .accessibilityIdentifier("preferredKoreanVoiceID")
            if recommendsEnhancedKoreanVoice {
                Text("enhancedKoreanVoiceHelp").font(.footnote).foregroundStyle(.secondaryText)
            }
            let rate = speechRateMultiplier.formatted(.number.precision(.fractionLength(2)).locale(locale)) + "×"
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text("speechRate")
                    Text(verbatim: rate).foregroundStyle(.secondaryText).monospacedDigit().accessibilityHidden(true)
                }
            } else {
                LabeledContent("speechRate", value: rate).monospacedDigit()
            }
            Slider(value: $speechRateMultiplier, in: 0.75...1.35, step: 0.05) {
                Text("speechRate")
            }
            .frame(minHeight: 44)
            .background { speechRateTouchArea }
            .accessibilityValue(rate)
            .accessibilityIdentifier("speechRateMultiplier")
        }
    }

    private var speechRateTouchArea: some View {
        GeometryReader { geometry in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { drag in
                            let start = draggedRate ?? speechRateMultiplier
                            draggedRate = start
                            let moved = start + drag.translation.width / geometry.size.width * 0.6
                            speechRateMultiplier = min(1.35, max(0.75, (moved / 0.05).rounded() * 0.05))
                        }
                        .onEnded { _ in draggedRate = nil }
                )
        }
    }

    private func voiceLabel(_ descriptor: SpeechVoiceDescriptor) -> Text {
        switch descriptor.quality {
        case .premium: Text("premiumVoice \(descriptor.name)")
        case .enhanced: Text("enhancedVoice \(descriptor.name)")
        case .default: Text("compactVoice \(descriptor.name)")
        }
    }

    private var audioSettings: some View {
        VStack(alignment: .leading) {
            Text("callAudioMode").font(.headline)
            SegmentedChoice(title: Text("callAudioMode"), selection: $callAudioRouteMode, options: [
                (.a2dpMediaCoexistence, Text("carMedia")),
                (.bluetoothHandsFree, Text("handsFree"))
            ])
            .accessibilityIdentifier("callAudioRouteMode")
            Text(callAudioRouteMode == .a2dpMediaCoexistence ? "carMediaHelp" : "handsFreeHelp")
                .font(.footnote).foregroundStyle(.secondaryText)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Label("offline", systemImage: "iphone")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondaryText)
                    VStack(spacing: 24) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 76))
                            .foregroundStyle(.activeText)
                            .accessibilityHidden(true)
                        TextField("sample", text: $sample, axis: .vertical)
                            .lineLimit(2...5)
                            .font(.title2.weight(.medium))
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("sample")
                        if voice.playing {
                            Text("speechPlaying").foregroundStyle(.secondaryText).accessibilityIdentifier("speechPlaying")
                        }
                        Button {
                            if voice.playing { voice.stop() }
                            else { voice.play(sample) }
                        } label: {
                            Label(voice.playing ? "stop" : "preview", systemImage: voice.playing ? "stop.fill" : "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.accentFill)
                        .controlSize(.large)
                        .accessibilityIdentifier(voice.playing ? "stopPreview" : "preview")
                        .disabled(sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let warning = voice.warning { Text(warning).foregroundStyle(.secondaryText) }
                    }
                    .padding(24)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 28))
                    Text("privacy").font(.footnote).foregroundStyle(.secondaryText)
                    VStack(alignment: .leading) {
                        Text("language").font(.headline)
                        SegmentedChoice(title: Text("language"), selection: $language, options: [
                            ("auto", Text("system")),
                            ("en", Text(verbatim: "English")),
                            ("ko", Text(verbatim: "한국어"))
                        ])
                    }
                    speechSettings
                    audioSettings
                    NavigationLink {
                        TailscaleSettingsView(onMacPeerAuthorized: { _ in
                            Task {
                                await onRequestNotificationPermission?()
                            }
                        })
                    } label: {
                        LabeledContent {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondaryText)
                        } label: {
                            Text(verbatim: "Mobile Desk VPN")
                        }
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settingsTailscaleLink")
                    NavigationLink {
                        ControlEnrollmentView(embedded: true)
                    } label: {
                        LabeledContent("enrollmentTitle") {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondaryText)
                        }
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settingsEnrollmentLink")
                    Text(verbatim: AppBuildIdentity.current().settingsFooter(locale: locale))
                        .font(.footnote)
                        .foregroundStyle(.secondaryText)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityIdentifier("settingsBuildVersion")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 22)
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
            }
            .opacity(phase == .active ? 1 : 0)
            .background(Color(uiColor: .systemGroupedBackground))
            .modifier(RegularWidthOpaqueTopBar())
            .navigationTitle("Mobile Desk")
            .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .inline : .automatic)
            .onDisappear { voice.stop() }
            .onAppear {
                if sample.isEmpty { sample = String(localized: "sample", locale: locale) }
                (koreanVoices, recommendsEnhancedKoreanVoice) = Voice.koreanVoiceOptions()
            }
            .onChange(of: sample) {
                voice.stop()
                voice.warning = nil
            }
            .onChange(of: phase) {
                if phase != .active { voice.stop() }
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func observeVPNStatusForProxy() -> some View {
        #if canImport(NetworkExtension)
        task {
            for await _ in TunnelVPNStatus.connections() {
                await TunnelProxyProvisioner.syncIfReady()
            }
        }
        #else
        self
        #endif
    }
}

@MainActor
enum TunnelProxyProvisioner {
    private static var lastConfigured: TunnelProxyConfiguration?
    private static var activeTask: Task<TunnelProxyStatus?, Never>?

    static func clearProxyIfConnected() async {
        if let prior = activeTask {
            _ = await prior.value
        }
        lastConfigured = nil
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else { return }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        try? await ipc.clearProxy()
        #endif
    }

    @discardableResult
    static func syncIfReady(forceConfigure: Bool = false, openInner: Bool = true) async -> TunnelProxyStatus? {
        if let prior = activeTask {
            _ = await prior.value
        }
        let task = Task<TunnelProxyStatus?, Never> {
            await performSync(forceConfigure: forceConfigure, openInner: openInner)
        }
        activeTask = task
        let result = await task.value
        activeTask = nil
        return result
    }

    static func authorizeMacPeer(_ peer: TailscalePeer) async throws -> (expiresAtEpoch: Int64, status: TunnelProxyStatus?) {
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else {
            throw ControlRouteError.tunnelUnavailable
        }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        if let record = try? ControlTrustStore.default.load() {
            let config = TunnelProxyConfiguration(trustData: record.bytes)
            let current = try? await ipc.proxyStatus()
            if lastConfigured != config || current?.configured != true {
                try await ipc.configureProxy(config)
                lastConfigured = config
            }
        }
        let expiresAt = try await ipc.authorizeMacPeer(peerIP: peer.ip, peerName: peer.name)
        return (expiresAt, try? await ipc.proxyStatus())
        #else
        throw ControlRouteError.tunnelUnavailable
        #endif
    }

    static func resumeMacControl() async throws -> TunnelProxyStatus {
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else { throw ControlRouteError.tunnelUnavailable }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        try await ipc.setMacControlPaused(false)
        return try await ipc.proxyStatus()
        #else
        throw ControlRouteError.tunnelUnavailable
        #endif
    }

    static func revokeMacPeer(ip: String) async throws -> TunnelProxyStatus? {
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else {
            throw ControlRouteError.tunnelUnavailable
        }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        try await ipc.revokeMacPeer(peerIP: ip)
        return try? await ipc.proxyStatus()
        #else
        throw ControlRouteError.tunnelUnavailable
        #endif
    }

    static func openInnerNow() async throws -> TunnelProxyStatus {
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else {
            throw ControlRouteError.tunnelUnavailable
        }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        let record: ControlTrustRecord
        do {
            record = try ControlTrustStore.default.load()
        } catch ControlTrustError.missing {
            lastConfigured = nil
            try? await ipc.clearProxy()
            throw ControlTrustError.missing
        }
        let config = TunnelProxyConfiguration(trustData: record.bytes)
        try await ipc.configureProxy(config)
        lastConfigured = config
        return try await ipc.openProxyInner(candidatePorts: [49152])
        #else
        throw ControlRouteError.tunnelUnavailable
        #endif
    }

    private static func performSync(forceConfigure: Bool, openInner: Bool) async -> TunnelProxyStatus? {
        #if canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let saved = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              saved.connection.status == .connected else { return nil }
        let ipc = TunnelIPC(manager: saved, ports: { _ in nil })
        let record: ControlTrustRecord
        do {
            record = try ControlTrustStore.default.load()
        } catch ControlTrustError.missing {
            lastConfigured = nil
            try? await ipc.clearProxy()
            return try? await ipc.proxyStatus()
        } catch {
            return nil
        }
        let config = TunnelProxyConfiguration(trustData: record.bytes)
        let currentStatus = try? await ipc.proxyStatus()
        if forceConfigure || lastConfigured != config || currentStatus?.configured != true {
            guard (try? await ipc.configureProxy(config)) != nil else { return nil }
            lastConfigured = config
        }
        if openInner, (forceConfigure || currentStatus?.innerConnected != true) {
            if let opened = try? await ipc.openProxyInner(candidatePorts: [49152]) {
                return opened
            }
        }
        return try? await ipc.proxyStatus()
        #else
        return nil
        #endif
    }
}
