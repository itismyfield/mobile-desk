import Foundation
import Observation
#if os(iOS)
import AVFAudio
import UIKit
import UserNotifications
#endif

enum CallMemoryLoadState: Sendable, Equatable {
    case idle
    case loading
    case loaded(Int)
    case failed
}

enum CallApplicationState: String, Sendable, Equatable {
    case active, inactive, background
}

struct ScreenSharePanelDismissTimings: Sendable, Equatable {
    let initialDelay: Duration
    let retryDelay: Duration
    let deadline: Duration

    static let standard = Self(
        initialDelay: .milliseconds(500),
        retryDelay: .seconds(1),
        deadline: .seconds(3)
    )
}

@MainActor
@Observable
final class CallRuntime: SkydiveCommandHost {
    typealias Context = (profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote])
    typealias Browser = @MainActor (SkydivePKCE) async throws -> URL
    typealias PeerFactory = @Sendable (
        Bool, @escaping @Sendable (Data) async -> Void, @escaping @Sendable () async -> Void
    ) -> any SkydivePeerConnection

    struct Media {
        let account: SkydiveAccountClient
        let audio: any CallAudioActivator
        let peer: PeerFactory

        init(account: SkydiveAccountClient, audio: any CallAudioActivator, peer: @escaping PeerFactory = {
            WebRTCPeerAdapter(config: .init(allowVideoTrack: true, allowScreenTrack: $0), onMessage: $1, onDisconnected: $2)
        }) {
            self.account = account
            self.audio = audio
            self.peer = peer
        }
    }

    struct Summary: Sendable {
        let hasPrompt: Bool
        let skills: Int
        let memories: Int
        let remainingBudgetBytes: Int
    }

    struct Question: Identifiable {
        let id = UUID()
        let text: String
    }

    enum Failure: Error {
        case unavailable, microphoneDenied, busy, pcBridgeUnreachable, pcAgentNotSelected, unsupportedBackend
    }

    enum ScreenShareStartResult: Sendable {
        case started
        case cancelled
        case failed(ScreenShareError)
        case interrupted
    }

    struct InFlightAutoRemember {
        let id: UUID
        let task: Task<Bool, Never>
    }

    struct PendingScreenShare {
        let audioMode: CallAudioRouteMode
        let canInteract: @MainActor () -> Bool
        let capture: ScreenShareCapture.Start?
        let requiresForeground: Bool
    }

    nonisolated static let baseRules = "사용자의 언어로 답한다."

    #if canImport(WebRTC)
    static let webRTCLinked = true
    #else
    static let webRTCLinked = false
    #endif

    let isLiveCallSupported: Bool
    private var skydiveSignedIn = false
    var screenControlSignedIn = false
    let screenControlCredentials: ScreenControlCredentials?
    let screenControlModel: OpenAIResponsesScreenControlClient?
    var screenControlContext = ScreenControlCallLoop.Context()
    private var usesScreenControl: Bool {
        switch state {
        case .connecting(let request): request.route == .direct
        case .live(let live), .reconnecting(let live, _): live.request.route == .direct
        case .idle, .ended: callAISelection.usesScreenControl
        }
    }
    var isSignedIn: Bool { usesScreenControl ? screenControlSignedIn : skydiveSignedIn }
    private(set) var changingAccount = false
    private(set) var state = CallSessionState.idle
    private(set) var connectionID: Int?
    private(set) var canControl = false
    private(set) var lastRejection: SkydiveRejectionReason?
    var commands: SkydiveCommandAdapter?
    private(set) var ownerConsent: Question?
    private var answer: CheckedContinuation<Bool, Never>?
    #if os(iOS)
    let notifications = QuestionNotifications()
    var notificationError: String?
    #endif
    #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
    let liveActivity = ControlLiveActivityManager()
    let pushTokenObserver = ActivityPushTokenObserver.shared
    var liveActivityReconnecting = false
    #endif
    var desiredCallActive = false
    var lastSyncedCallActive: Bool?
    var callActiveSyncTask: Task<Void, Never>?
    var inkText: String?
    var goalText: String?
    var liveActivityText: String?
    var memoryNotice: String?
    var injectedMemories = [CallInstructionAssembler.MemoryNote]()
    var injectedMemoryState = CallMemoryLoadState.idle
    var memoryNoticeTask: Task<Void, Never>?
    var transientNoticeTask: Task<Void, Never>?
    var spokenInkText: String?
    var isScreenSharing = false
    var screenShareError: ScreenShareError?
    var screenShareDetail: String?
    var screenSharePanelNotice: String?
    var screenShareID: UUID?
    var screenShareSession: (any ScreenShareSession)?
    var screenDial: Task<Void, Never>?
    var lastScreenFrameSentAt: ContinuousClock.Instant?
    var screenShareWaiter: (id: UUID, continuation: CheckedContinuation<ScreenShareStartResult, Never>)?
    @ObservationIgnored var screenSharePrewarmTask: Task<Void, Never>?
    @ObservationIgnored var screenSharePrewarmCleanupTask: Task<Void, Never>?
    @ObservationIgnored var screenSharePrewarmCleanupID: UUID?
    @ObservationIgnored var screenShareOwnedPrewarm = false
    @ObservationIgnored var screenShareDismissEligible = false
    @ObservationIgnored var screenSharePanelDismissStarted = false
    @ObservationIgnored var screenShareForegroundReturnedAfterChoice = false
    @ObservationIgnored var screenShareControlStopped = false
    @ObservationIgnored var screenSharePanelDismissTask: Task<Void, Never>?
    #if os(iOS)
    var screenShareBGTask: UIBackgroundTaskIdentifier = .invalid
    var cellularBGTask: UIBackgroundTaskIdentifier = .invalid
    var requestedNotificationPermission = false
    #endif
    var pendingSetupDestination: CallSetupDestination?
    var setupNotice: String?
    @ObservationIgnored private var controlImageNotice: String?
    @ObservationIgnored private var explainedImages = Set<ControlImageProblem>()
    #if os(iOS) && canImport(WebRTC)
    let peerSlot = ActivePeerSlot()
    var placeholderVideoPump: Task<Void, Never>?
    #endif
    #if os(iOS)
    let inkSpeaker = CallVoiceSpeaker()
    #endif
    private(set) var summary: Summary?
    private(set) var macControlPauseFailed = false
    private(set) var callAISelection: CallAISelection
    private(set) var pcBridgeStatus: CallPCBridgeStatus
    private(set) var activeAudioMode: CallAudioRouteMode?
    private(set) var stopping = false
    private(set) var endedForInactivity = false
    var notificationReplyNotice: String?
    var lastBackgroundNotice: String?
    var lastBackgroundInkNotification: String?
    let idleMonitor: CallIdleMonitor
    let micTracker = MicrophoneActivityTracker()
    var dialID: UUID?
    var sessionStartedConnectionID: Int?
    private var consecutiveRemoteErrors = 0
    var restoredAccount = false
    let controlDriver: (any ControlActionDriver)?
    var liveDriver: LiveControlDriver?
    let ownBundleID: String?
    let customApplicationState: (@MainActor () -> CallApplicationState)?
    let screenSharePanelDismissTimings: ScreenSharePanelDismissTimings
    private let authStore: SkydiveAuthStore
    private let keychain: (any SkydiveKeychainBox)?
    private let oauth: SkydiveOAuthClient
    private let browser: Browser
    let microphone: @MainActor () async -> Bool
    let isDeviceEnrolled: @Sendable () -> Bool
    let isScreenShareSupported: @Sendable () -> Bool
    let defaultScreenShareCapture: ScreenShareCapture.Start?
    private let loadProfile: @Sendable () throws -> CallProfile
    private let loadContext: (@Sendable () async throws -> Context)?
    private let loadMemories: @Sendable () async -> [CallInstructionAssembler.MemoryNote]?
    let saveMemory: @Sendable (MementoNote, String) async throws -> Void
    let recallQuery: @Sendable (String) async throws -> MementoQueryResult
    @ObservationIgnored var agentActions: (any AgentActionHost)?
    private let memoryGraceTimeout: Duration
    let memoryNoticeDuration: Duration
    let networkMonitor: (any NetworkPathObserving)?
    let customPrewarmControlLink: (@MainActor () async throws -> Void)?
    let customClosePrewarmedLink: (@MainActor () async -> Void)?
    var cellularMachine: CellularControlStartMachine?
    var networkPathTask: Task<Void, Never>?
    var pendingScreenShare: PendingScreenShare?
    @ObservationIgnored var screenShareReport: ((Bool) -> Void)?
    var prewarmedGrantID: UUID?
    var prewarmedDriver: LiveControlDriver?
    var prewarmedExternalLink = false
    var cellularControlPhase: CellularControlStartPhase = .idle
    var cellularControlNotice: String?
    let cellularNotificationCallback: (@MainActor (CellularControlNotification) -> Void)?
    var cachedMemories: [CallInstructionAssembler.MemoryNote]?
    private var summaryPrefetch: CallMemoryPrefetch?
    private var summaryMemoryTask: Task<Void, Never>?
    private var callHasInitialMemories = false
    var memoryTask: Task<Void, Never>?
    var pendingInjectedMemories = [CallInstructionAssembler.MemoryNote]()
    var knownMemoryKeys = Set<String>()
    var knownTopiclessMemoryKeys = Set<String>()
    var inFlightAutoRemember = [String: InFlightAutoRemember]()
    var autoRememberTasks = [UUID: Task<Bool, Never>]()
    var recallTasks = [UUID: Task<Void, Never>]()
    let defaults: UserDefaults?
    let pcBridgeProbe: (@Sendable (Bool) async -> CallPCBridgeStatus)?
    @ObservationIgnored private let readPCAgents: @MainActor () -> [BridgeAgent]
    var savedPCAgents: [BridgeAgent] { readPCAgents() }
    let bridgeCallSessionFactory: @Sendable () -> any BridgeCallSessionProtocol
    let dictationBackend: (any DictationBackend)?
    let bridgeAudioActivator: (any CallAudioActivator)?
    let onBridgeSpeak: (@MainActor (String) -> Void)?
    let bridgeSpeechPermission: (@MainActor () async -> Bool)?
    let bridgeDictationRetryDelays: [Duration]
    let installedAppsProvider: (@MainActor () async -> [InstalledAppEntry])?
    let earlyAppOpenSettleDelay: Duration
    #if MOBILE_DESK_DEVICE_CHECK
    var earlyAppOpenDiagnosticLine: String?
    @ObservationIgnored var earlyAppOpenProbe: EarlyAppOpenProbe?
    @ObservationIgnored var deviceCheckReplayLeadIn: Duration = .seconds(1)
    @ObservationIgnored var deviceCheckReplayWordInterval: Duration = .milliseconds(300)
    #endif
    var activeBridgeCall: ActiveBridgeCallState?
    var pendingBridgeConnect: PendingBridgeConnect?
    var failedBridgeUtterance: String?
    var failedBridgeUtteranceOriginID: String?
    #if DEBUG
    var modelSheetDemoActive = false
    #endif
    let connectedTunnel: ConnectedTunnel
    let combinedRoute: CombinedTunnelControlAdapter
    let transport: (any CallTransport)?
    let coordinator: CallCoordinator
    let reconnect: CallReconnectController
    let taskStatus = CallTaskStatusController()
    let taskEventBridgeClient: BridgeClient
    let taskEventStream: (@Sendable (UInt64?) async -> AsyncStream<BridgeTaskFinishedEvent>)?
    let onAckTaskEvent: (@Sendable (String) async -> Void)?
    let onUnspokenTaskNotification: (@MainActor (BridgeTaskFinishedEvent) -> Void)?
    var taskEventStreamTask: Task<Void, Never>?
    var taskAnnouncementRetryTask: Task<Void, Never>?
    var lastTaskEventSeq: UInt64?
    var isTaskAnnouncementSpeaking = false
    var taskResultConnectionID: Int?
    var skydiveReplyPending = false
    let taskAnnouncementPollInterval: Duration
    var callCommandLedger = [String: SkydiveCommandResult]()
    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
    var testHarness = CallRuntimeTestHarness()
    #endif

    var connecting: Bool { dialID != nil }
    var screenSharePending: Bool { screenShareID != nil && !isScreenSharing }
    var hasPrewarmedControlLink: Bool {
        prewarmedExternalLink || (prewarmedGrantID != nil && prewarmedDriver?.isConnected == true)
    }
    var canStartScreenShare: Bool {
        guard activeBridgeCall == nil else { return false }
        if !hasSession && (callAISelection.backend == .pcAgent || callAISelection.unknownBackendRawValue != nil) {
            return canConfigure
        }
        guard isLiveCallSupported, isSignedIn, !changingAccount, !stopping, !connecting,
              screenShareID == nil else { return false }
        switch state {
        case .live(let live): return live.request.route == .skydive && live.request.computerVideoSize == nil
        case .reconnecting(let live, _): return live.request.route == .skydive && live.request.computerVideoSize == nil && connectionID == nil
        default: return !hasSession
        }
    }

    var savedAudioRouteMode: CallAudioRouteMode {
        defaults?.string(forKey: "callAudioRouteMode").flatMap(CallAudioRouteMode.init(rawValue:))
            ?? .a2dpMediaCoexistence
    }

    var isPCAgentCallActive: Bool { activeBridgeCall?.session != nil }
    var isCallAudioPaused: Bool { activeBridgeCall?.audioPause != nil }
    var isReconnecting: Bool { isCallAudioPaused || reconnect.isReconnecting(sessionState: state) }
    var isAutoReconnectActive: Bool { reconnect.isAutoReconnectActive }
    var endedAfterReconnectTimeout: Bool { reconnect.timedOut }

    var hasSession: Bool {
        switch state {
        case .idle, .ended: return false
        case .connecting, .live, .reconnecting: return true
        }
    }

    var canConfigure: Bool { screenShareID == nil && !hasSession && !connecting && !stopping && !changingAccount }
    var canStart: Bool {
        if callAISelection.unknownBackendRawValue != nil {
            return canConfigure
        }
        switch callAISelection.backend {
        case .chatgptDirect:
            return isLiveCallSupported && isSignedIn && canConfigure && (summary?.remainingBudgetBytes ?? 0) >= 0
        case .pcAgent:
            return canConfigure
        }
    }
    var hasPCBridgeProbe: Bool { pcBridgeProbe != nil }

    #if os(iOS)
    convenience init() {
        let oauth = SkydiveOAuthClient()
        let keychain = SkydiveKeychain()
        let store = SkydiveAuthStore(keychain: keychain, refresh: { try await oauth.refresh(session: $0) })
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let harness = CallRuntimeTestHarness()
        let account = harness.makeAccount(tokenProvider: store)
        #else
        let account = SkydiveAccountClient(tokenProvider: store)
        #endif
        let media = Media(account: account, audio: SystemCallAudio())
        self.init(
            authStore: store, media: media,
            keychain: keychain, oauth: oauth, browser: { pkce in
                #if canImport(AuthenticationServices)
                try await CallLogin.authenticate(pkce)
                #else
                throw Failure.unavailable
                #endif
            },
            microphone: {
                switch AVAudioApplication.shared.recordPermission {
                case .granted:
                    return true
                case .denied:
                    return false
                case .undetermined:
                    guard UIApplication.shared.applicationState == .active else { return false }
                    return await AVAudioApplication.requestRecordPermission()
                @unknown default:
                    return await AVAudioApplication.requestRecordPermission()
                }
            },
            isDeviceEnrolled: {
                do {
                    _ = try ControlTrustStore.default.load()
                    return true
                } catch ControlTrustError.locked {
                    return true
                } catch {
                    return false
                }
            },
            defaults: .standard,
            networkMonitor: SystemNetworkPathMonitor(),
            registerIntents: true,
            pcBridgeProbe: Self.makeBridgeProbe(client: .shared),
            readPCAgents: { BridgeClient.shared.store.state.access.agents },
            bridgeCallSessionFactory: { BridgeCallSession(client: .shared) },
            dictationBackend: AppleDictationBackend(),
            bridgeAudioActivator: SystemCallAudio(),
            screenControlCredentials: ScreenControlCredentials()
        )
        if UIApplication.shared.isProtectedDataAvailable {
            coordinator.screenUnlocked()
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        self.testHarness = harness
        #endif
    }
    #endif

    init(
        authStore: SkydiveAuthStore, transport: (any CallTransport)? = nil,
        media: Media? = nil, keychain: (any SkydiveKeychainBox)? = nil,
        oauth: SkydiveOAuthClient = SkydiveOAuthClient(),
        browser: @escaping Browser = { _ in throw Failure.unavailable },
        microphone: @escaping @MainActor () async -> Bool = { true },
        isDeviceEnrolled: @escaping @Sendable () -> Bool = { true },
        isScreenShareSupported: (@Sendable () -> Bool)? = nil,
        screenShareCapture: ScreenShareCapture.Start? = nil,
        defaults: UserDefaults? = nil, isLiveCallSupported: Bool = CallRuntime.webRTCLinked,
        tunnel: (any TunnelControlMessenger)? = nil,
        controlDriver: (any ControlActionDriver)? = nil,
        loadContext: (@Sendable () async throws -> Context)? = nil,
        loadProfile: @escaping @Sendable () throws -> CallProfile = { CallContextLoader.loadLocalProfile() },
        loadMemories: @escaping @Sendable () async -> [CallInstructionAssembler.MemoryNote]? = {
            let outcome = await CallContextLoader.loadOutcome()
            return outcome.memoryError == nil ? outcome.memories : nil
        },
        saveMemory: @escaping @Sendable (MementoNote, String) async throws -> Void = { note, origin in
            let settings = try MementoSettings.load()
            guard !settings.endpoint.isEmpty else { throw MementoError.invalidEndpoint }
            try await settings.client().remember(
                note, origin: origin, allowIdempotentReplay: origin == "agent_inferred",
                timeout: origin == "agent_inferred" ? 15 : 5
            )
        },
        recallQuery: @escaping @Sendable (String) async throws -> MementoQueryResult = { query in
            let settings = try MementoSettings.load()
            guard !settings.endpoint.isEmpty else { throw MementoError.invalidEndpoint }
            return try await settings.client().recallForQuery(query)
        },
        memoryGraceTimeout: Duration = .milliseconds(500),
        memoryNoticeDuration: Duration = .seconds(6),
        idleTimeout: Duration = CallIdleMonitor.defaultTimeout,
        idleGracePeriod: Duration = CallIdleMonitor.defaultGracePeriod,
        idleSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        idleNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        isMicrophoneActive: (@MainActor () -> Bool)? = nil,
        networkMonitor: (any NetworkPathObserving)? = nil,
        prewarmControlLink: (@MainActor () async throws -> Void)? = nil,
        closePrewarmedLink: (@MainActor () async -> Void)? = nil,
        onCellularNotification: (@MainActor (CellularControlNotification) -> Void)? = nil,
        registerIntents: Bool = false,
        screenShareReconnectDelays: [Duration] = CallReconnectController.defaultDelays,
        callReconnectWindow: Duration? = nil,
        callSilenceLimit: Duration = CallReconnectController.defaultSilenceLimit,
        callWatchWindow: Duration = CallReconnectController.defaultWatchWindow,
        initialPCBridgeStatus: CallPCBridgeStatus = .unreachable,
        pcBridgeProbe: (@Sendable (Bool) async -> CallPCBridgeStatus)? = nil,
        readPCAgents: @escaping @MainActor () -> [BridgeAgent] = { [] },
        bridgeCallSessionFactory: @escaping @Sendable () -> any BridgeCallSessionProtocol = {
            BridgeCallSession(client: .shared)
        },
        dictationBackend: (any DictationBackend)? = nil,
        bridgeAudioActivator: (any CallAudioActivator)? = nil,
        onBridgeSpeak: (@MainActor (String) -> Void)? = nil,
        bridgeSpeechPermission: (@MainActor () async -> Bool)? = nil,
        bridgeDictationRetryDelays: [Duration] = [.milliseconds(300), .milliseconds(800)],
        screenControlCredentials: ScreenControlCredentials? = nil,
        screenControlSend: @escaping ScreenControlTransport = ScreenControlCredentials.send,
        taskEventBridgeClient: BridgeClient = .shared,
        taskEventStream: (@Sendable (UInt64?) async -> AsyncStream<BridgeTaskFinishedEvent>)? = nil,
        onAckTaskEvent: (@Sendable (String) async -> Void)? = nil,
        onUnspokenTaskNotification: (@MainActor (BridgeTaskFinishedEvent) -> Void)? = nil,
        taskAnnouncementPollInterval: Duration = .milliseconds(350),
        ownBundleID: String? = Bundle.main.bundleIdentifier,
        applicationState: (@MainActor () -> CallApplicationState)? = nil,
        screenSharePanelDismissTimings: ScreenSharePanelDismissTimings = .standard,
        loadInstalledApps: (@MainActor () async -> [InstalledAppEntry])? = nil,
        earlyAppOpenSettleDelay: Duration = .milliseconds(EarlyAppOpenSession.defaultSettleDelayMS)
    ) {
        self.ownBundleID = ownBundleID
        self.customApplicationState = applicationState
        self.screenSharePanelDismissTimings = screenSharePanelDismissTimings
        self.taskEventBridgeClient = taskEventBridgeClient
        self.taskEventStream = taskEventStream
        self.onAckTaskEvent = onAckTaskEvent
        self.onUnspokenTaskNotification = onUnspokenTaskNotification
        self.taskAnnouncementPollInterval = taskAnnouncementPollInterval
        self.installedAppsProvider = loadInstalledApps
        self.earlyAppOpenSettleDelay = earlyAppOpenSettleDelay
        self.screenControlCredentials = screenControlCredentials
        self.screenControlModel = screenControlCredentials.map {
            OpenAIResponsesScreenControlClient(keychain: $0, send: screenControlSend)
        }
        self.reconnect = CallReconnectController(
            delays: screenShareReconnectDelays, window: callReconnectWindow,
            silenceLimit: callSilenceLimit, watchWindow: callWatchWindow
        )
        self.callAISelection = CallAISelectionStore.load(from: defaults)
        self.pcBridgeStatus = initialPCBridgeStatus
        self.pcBridgeProbe = pcBridgeProbe
        self.readPCAgents = readPCAgents
        self.bridgeCallSessionFactory = bridgeCallSessionFactory
        self.dictationBackend = dictationBackend
        self.bridgeAudioActivator = bridgeAudioActivator
        self.onBridgeSpeak = onBridgeSpeak
        self.bridgeSpeechPermission = bridgeSpeechPermission
        self.bridgeDictationRetryDelays = bridgeDictationRetryDelays
        let tracker = micTracker
        idleMonitor = CallIdleMonitor(
            timeout: idleTimeout,
            gracePeriod: idleGracePeriod,
            sleep: idleSleep,
            now: idleNow,
            isMicrophoneActive: isMicrophoneActive ?? {
                tracker.hasRecentSpeech(within: idleGracePeriod, at: idleNow())
            }
        )
        connectedTunnel = tunnel as? ConnectedTunnel ?? ConnectedTunnel()
        self.controlDriver = controlDriver
        self.authStore = authStore
        self.keychain = keychain
        self.oauth = oauth
        self.browser = browser
        self.microphone = microphone
        self.isDeviceEnrolled = isDeviceEnrolled
        self.isScreenShareSupported = isScreenShareSupported ?? {
            screenShareCapture != nil || ScreenShareCapture.isSupported
        }
        self.defaultScreenShareCapture = screenShareCapture
        self.defaults = defaults
        self.loadContext = loadContext
        self.loadProfile = loadProfile
        self.loadMemories = loadMemories
        self.saveMemory = saveMemory
        self.recallQuery = recallQuery
        self.memoryGraceTimeout = memoryGraceTimeout
        self.memoryNoticeDuration = memoryNoticeDuration
        self.networkMonitor = networkMonitor
        self.customPrewarmControlLink = prewarmControlLink
        self.customClosePrewarmedLink = closePrewarmedLink
        self.cellularNotificationCallback = onCellularNotification
        self.isLiveCallSupported = isLiveCallSupported && (transport != nil || media != nil)
        let bridge = Bridge(audio: media?.audio)
        combinedRoute = CombinedTunnelControlAdapter(
            messenger: tunnel ?? connectedTunnel,
            consent: { [weak bridge] in bridge?.runtime?.coordinator.controlState ?? .disarmed },
            status: { .ready }
        )
        coordinator = CallCoordinator(transport: bridge, routeAdapter: bridge)
        if let transport {
            self.transport = transport
        } else if let media {
            #if os(iOS) && canImport(WebRTC)
            let slot = peerSlot
            #endif
            self.transport = SkydiveTransport(
                account: media.account,
                peerFactory: { [weak bridge] id, video in
                    let peer = media.peer(video, { [weak bridge] data in
                        await bridge?.receive(data, connectionID: id)
                    }, { [weak bridge] in
                        await bridge?.runtime?.connectionFailed(connectionID: id)
                    })
                    #if os(iOS) && canImport(WebRTC)
                    slot.set(peer as? WebRTCPeerAdapter, connectionID: id)
                    #endif
                    return peer
                },
                audioActivator: bridge,
                events: bridge,
                historyProvider: { [weak bridge] in await bridge?.history() ?? .empty },
                historyIngest: { [weak bridge] data, id in
                    await bridge?.ingest(data, connectionID: id) ?? .rejected
                }
            )
        } else {
            self.transport = nil
        }
        bridge.runtime = self
        connectedTunnel.runtime = self
        idleMonitor.setTimeoutHandler { [weak self] expiredConnectionID in
            await self?.handleIdleTimeout(connectionID: expiredConnectionID)
        }
        #if os(iOS)
        inkSpeaker.onPlaybackEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .started:
                self.idleMonitor.beginInkPlayback(connectionID: self.connectionID)
            case .finished:
                self.idleMonitor.endInkPlayback(connectionID: self.connectionID, finished: true)
                self.skydiveReplyDidFinish()
                self.taskAnnouncementPlaybackDidFinish(finished: true)
                self.bridgeSpeechPlaybackDidFinish()
            case .cancelled:
                self.idleMonitor.endInkPlayback(connectionID: self.connectionID, finished: false)
                self.taskAnnouncementPlaybackDidFinish(finished: false)
                self.bridgeSpeechPlaybackDidFinish(finished: false)
            }
        }
        notifications.install(for: self, defaults: defaults)
        #endif
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        liveActivity.endAllStale(onlyVoiceCall: true)
        ControlActivityStopBus.shared.register { [weak self] in
            await self?.stopControlAndPauseMac()
        }
        #endif
        let machine = CellularControlStartMachine(
            openControlLink: { [weak self] in
                guard let self else { throw CellularControlError.cancelled }
                try await self.openPrewarmedControlLink()
            },
            closePrewarmedLink: { [weak self] in
                await self?.closePrewarmedControlLink()
            },
            onNotify: { [weak self] notification in
                self?.handleCellularNotification(notification)
            }
        )
        cellularMachine = machine
        if registerIntents {
            registerIntentHandlers()
        }
    }

    func setCallAISelection(_ next: CallAISelection) {
        callAISelection = next
    }

    func applyPCBridgeStatus(_ status: CallPCBridgeStatus) {
        pcBridgeStatus = status
    }

    func loadLocalProfileForBridge() throws -> CallProfile {
        try loadProfile()
    }

    func resolveBridgeCallContext(
        dialID id: UUID,
        canInteract: @MainActor () -> Bool
    ) async throws -> (profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote], packet: CallInstructionPacket, memoryFetchFailed: Bool) {
        func check() throws {
            guard isCurrentBridgeDial(id), canInteract(), !Task.isCancelled else { throw CancellationError() }
        }
        if let loadContext {
            let snapshot = try await loadContext()
            let next = try await Self.summarize(snapshot)
            try check()
            summary = next
            let packet = try CallContextLoader.load(
                baseRules: Self.baseRules,
                profile: snapshot.profile,
                memories: snapshot.memories,
                route: .agentDesk
            )
            return (snapshot.profile, snapshot.memories, packet, false)
        }
        let profile = try loadProfile()
        let cached = cachedMemories
        let useCached = cached.map { !$0.isEmpty } ?? false
        let graceDeadline = ContinuousClock.now + memoryGraceTimeout
        var prefetchedMemories: CallMemoryPrefetch?
        if !useCached {
            if let existing = summaryPrefetch {
                summaryPrefetch = nil
                summaryMemoryTask?.cancel()
                summaryMemoryTask = nil
                prefetchedMemories = existing
            } else {
                prefetchedMemories = CallMemoryPrefetch(loadMemories)
            }
        }
        let initialMemories = useCached ? (cached ?? []) : []
        let next = try await Self.summarize((profile, initialMemories))
        try check()
        summary = next
        var resolvedMemories = initialMemories
        var memoryFetchFailed = false
        if let prefetch = prefetchedMemories {
            if let outcome = await prefetch.wait(until: graceDeadline) {
                try check()
                prefetchedMemories = nil
                switch outcome {
                case .loaded(let ready):
                    cachedMemories = ready
                    resolvedMemories = ready
                    if !ready.isEmpty,
                       let updated = try? await Self.summarize((profile, ready)) {
                        summary = updated
                    }
                case .failed:
                    memoryFetchFailed = true
                }
            } else {
                let latePrefetch = prefetch
                prefetchedMemories = nil
                Task { @MainActor [weak self] in
                    let outcome = await latePrefetch.waitValue()
                    guard let self, case .loaded(let ready) = outcome else { return }
                    self.cachedMemories = ready
                }
            }
        }
        let packet = try CallContextLoader.load(
            baseRules: Self.baseRules,
            profile: profile,
            memories: resolvedMemories,
            route: .agentDesk
        )
        return (profile, resolvedMemories, packet, memoryFetchFailed)
    }

    var revocationTimeoutNotice: String {
        let korean = CallLocalization.isKorean(defaults: defaults)
        let fallback = korean ? "Mac 연결을 확인하지 못해 통화를 끝냈습니다" : "Ended the call because Mac connection couldn't be verified."
        guard let url = Bundle.main.url(forResource: korean ? "ko" : "en", withExtension: "lproj"),
              let bundle = Bundle(url: url) else { return fallback }
        return bundle.localizedString(forKey: "callRevocationTimeout", value: fallback, table: nil)
    }

    func beginBridgeDial() -> UUID {
        stopInkSpeech()
        inkText = nil
        let id = UUID()
        dialID = id
        return id
    }

    func isCurrentBridgeDial(_ id: UUID) -> Bool {
        dialID == id
    }

    func endBridgeDial(id: UUID) {
        if dialID == id { dialID = nil }
    }

    func endedForInactivityFlag(_ value: Bool) {
        endedForInactivity = value
    }

    func setActiveAudioModeForBridge(_ nextAudioMode: CallAudioRouteMode?) {
        activeAudioMode = nextAudioMode
    }

    func restoreAccount() async throws {
        guard let keychain, !restoredAccount, canConfigure else { return }
        changingAccount = true
        defer { changingAccount = false }
        if let screenControlCredentials {
            do {
                _ = try screenControlCredentials.load()
                screenControlSignedIn = true
            } catch ScreenControlError.unauthorized {
                screenControlSignedIn = false
            }
        }
        skydiveSignedIn = try await Self.hasSession(in: keychain)
        restoredAccount = true
    }

    nonisolated private static func hasSession(in keychain: any SkydiveKeychainBox) async throws -> Bool {
        guard let data = try keychain.read(account: "session") else { return false }
        let session = try JSONDecoder().decode(SkydiveAuthSession.self, from: data)
        return !session.accessToken.isEmpty &&
            ((session.expiresAt ?? .distantFuture) > Date() || session.refreshToken?.isEmpty == false)
    }

    func signIn() async throws {
        guard canConfigure, !isSignedIn else { throw Failure.busy }
        changingAccount = true
        defer { changingAccount = false }
        if callAISelection.usesScreenControl {
            guard let screenControlCredentials else { throw Failure.unavailable }
            await screenControlModel?.reset()
            try await screenControlCredentials.signIn()
            screenControlSignedIn = true
            return
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordLoginStart()
        #endif
        do {
            let pkce = try SkydivePKCE()
            let callback = try await browser(pkce)
            let session = try await oauth.exchange(callback: callback, pkce: pkce)
            try Task.checkCancellation()
            try await authStore.signIn(session: session)
            restoredAccount = true
            skydiveSignedIn = true
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.recordLoginSuccess()
            #endif
        } catch {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.recordLoginError(error)
            #endif
            throw error
        }
    }

    func signOut() async throws {
        guard !changingAccount, !stopping else { throw Failure.busy }
        changingAccount = true
        defer { changingAccount = false }
        summaryMemoryTask?.cancel()
        summaryMemoryTask = nil
        summaryPrefetch?.cancel()
        summaryPrefetch = nil
        cachedMemories = nil
        clearRecallTasks()
        clearMemoryNotice()
        clearKnownMemories()
        injectedMemories = []
        injectedMemoryState = .idle
        endedForInactivity = false
        notificationReplyNotice = nil
        lastBackgroundNotice = nil
        lastBackgroundInkNotification = nil
        let screenControl = usesScreenControl
        if hasSession || connecting || screenShareID != nil { await stop() }
        if screenControl {
            try await screenControlModel?.signOut()
            screenControlSignedIn = false
            return
        }
        try await authStore.signOut()
        skydiveSignedIn = false
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordSignOut()
        #endif
    }

    nonisolated private static func summarize(_ context: Context, computerVideoSize: (width: Int, height: Int)? = nil) async throws -> Summary {
        let remaining: Int
        do {
            remaining = try CallContextLoader.remainingBudgetBytes(
                baseRules: baseRules, profile: context.profile, memories: context.memories, computerVideoSize: computerVideoSize
            )
        } catch CallInstructionError.tooLong(let actual, let limit) {
            remaining = limit - actual
        }
        return Summary(
            hasPrompt: context.profile.hasPrompt,
            skills: context.profile.skills.lazy.filter(\.enabled).count,
            memories: context.memories.lazy.filter(\.approved).count,
            remainingBudgetBytes: remaining
        )
    }

    func refreshSummary() async throws {
        guard !hasSession, !connecting else { return }
        if let loadContext {
            summary = nil
            let next = try await Self.summarize(loadContext())
            try Task.checkCancellation()
            if !hasSession, !connecting { summary = next }
            return
        }
        summaryMemoryTask?.cancel()
        summaryMemoryTask = nil
        summaryPrefetch?.cancel()
        summaryPrefetch = nil
        let profile = try loadProfile()
        let immediate = try await Self.summarize((profile, cachedMemories ?? []))
        try Task.checkCancellation()
        guard !hasSession, !connecting else { return }
        summary = immediate
        let prefetch = CallMemoryPrefetch(loadMemories)
        summaryPrefetch = prefetch
        summaryMemoryTask = Task { [weak self] in
            let outcome = await withTaskCancellationHandler {
                await prefetch.waitValue()
            } onCancel: {
                prefetch.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            if self.summaryPrefetch === prefetch {
                self.summaryPrefetch = nil
            }
            guard case .loaded(let fetched) = outcome else { return }
            self.cachedMemories = fetched
            guard !self.hasSession, !self.connecting else { return }
            if let updated = try? await Self.summarize((profile, fetched)),
               !Task.isCancelled, !self.hasSession, !self.connecting {
                self.summary = updated
            }
        }
    }

    func startCall(
        audioMode: CallAudioRouteMode = .a2dpMediaCoexistence, resume: Bool = false,
        computerVideoSize: (width: Int, height: Int)? = nil,
        canInteract: @MainActor () -> Bool = { true }
    ) async throws {
        if resume, isCallAudioPaused {
            guard await resumeBridgeAudio() else { throw Failure.unavailable }
            return
        }
        if !resume && !hasSession && screenShareID == nil &&
            (callAISelection.backend == .pcAgent || callAISelection.unknownBackendRawValue != nil) {
            if pcBridgeProbe != nil {
                await refreshPCBridgeStatus()
                try Task.checkCancellation()
            }
            switch CallAISelectionStore.evaluateStart(selection: callAISelection, bridgeStatus: pcBridgeStatus) {
            case .blockedUnsupportedBackend:
                throw Failure.unsupportedBackend
            case .blockedPCBridgeUnreachable:
                throw Failure.pcBridgeUnreachable
            case .blockedPCAgentNotSelected:
                throw Failure.pcAgentNotSelected
            case .allowPCAgent(let agentID, let model, let effort):
                try await startPCAgentCall(
                    agentID: agentID,
                    model: model,
                    effort: effort,
                    audioMode: audioMode,
                    canInteract: canInteract
                )
                return
            case .allowChatGPTDirect:
                break
            }
        }
        guard activeBridgeCall == nil else { throw Failure.busy }
        guard isLiveCallSupported else { throw Failure.unavailable }
        guard isSignedIn else { throw SkydiveAuthError.unauthorized }
        guard !screenSharePending, !connecting, !changingAccount, !stopping, canInteract() else { throw Failure.busy }
        let screenControl = usesScreenControl
        if screenControl && !resume && computerVideoSize == nil {
            guard !hasSession else { throw Failure.busy }
            await startScreenShare(audioMode: audioMode, capture: defaultScreenShareCapture)
            return
        }
        if let size = computerVideoSize {
            #if os(iOS)
            if isScreenSharing { try ScreenShareCapture.requireSupport() }
            #endif
            guard !resume, let layout = ScreenVideoLayout(screenWidth: size.width, screenHeight: size.height),
                  layout.videoWidth == size.width, layout.videoHeight == size.height else { throw Failure.unavailable }
        }
        if resume {
            guard case .reconnecting = state, connectionID == nil else { throw Failure.busy }
        } else if hasSession {
            let canUpgrade: Bool
            switch state {
            case .live(let live):
                canUpgrade = live.request.computerVideoSize == nil && computerVideoSize != nil
            case .reconnecting(let live, _):
                canUpgrade = live.request.computerVideoSize == nil && connectionID == nil && computerVideoSize != nil
            default:
                canUpgrade = false
            }
            guard canUpgrade else { throw Failure.busy }
        }
        ensureNetworkObservation()
        if !reconnect.isAttemptInFlight {
            reconnect.cancel(resetTimedOut: true)
        }
        let id = UUID()
        dialID = id
        if !resume {
            Task.detached(priority: .utility) {
                _ = await DeviceImageCache.shared.proactiveRefreshIfNeeded()
            }
        }
        endedForInactivity = false
        reconnect.clearTimedOut()
        screenShareError = nil
        notificationReplyNotice = nil
        let previousInjectedMemories = injectedMemories
        let previousInjectedMemoryState = injectedMemoryState
        if !resume {
            taskStatus.resetCard()
            injectedMemories = []
            injectedMemoryState = .loading
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if !resume { testHarness.resetForCall() }
        #endif
        defer {
            if dialID == id { dialID = nil }
            publish()
            if screenControl, let active = activeBridgeCall, active.screenControl != nil, case .live = state {
                Task { await beginBridgeDictationIfPermitted(for: active) }
            }
        }
        if screenControl && !resume {
            screenControlContext = .init()
            await screenControlModel?.beginCall()
        }
        func check() throws {
            guard dialID == id, screenControl ? screenControlSignedIn : skydiveSignedIn, canInteract(), !Task.isCancelled else { throw CancellationError() }
        }
        var prefetchedMemories: CallMemoryPrefetch?
        do {
            let context: Context?
            if resume {
                context = nil
                if loadContext == nil, !callHasInitialMemories {
                    prefetchedMemories = CallMemoryPrefetch(loadMemories)
                }
            } else if let loadContext {
                let snapshot = try await loadContext()
                let next = try await Self.summarize(snapshot, computerVideoSize: computerVideoSize)
                try check()
                summary = next
                context = snapshot
            } else {
                let profile = try loadProfile()
                let cached = cachedMemories
                let useCached = cached.map { !$0.isEmpty } ?? false
                let graceDeadline = ContinuousClock.now + memoryGraceTimeout
                if !useCached {
                    if let existing = summaryPrefetch {
                        summaryPrefetch = nil
                        summaryMemoryTask?.cancel()
                        summaryMemoryTask = nil
                        prefetchedMemories = existing
                    } else {
                        prefetchedMemories = CallMemoryPrefetch(loadMemories)
                    }
                }
                let initialMemories = useCached ? (cached ?? []) : []
                let next = try await Self.summarize((profile, initialMemories), computerVideoSize: computerVideoSize)
                try check()
                summary = next
                if !screenControl { _ = try await authStore.currentToken() }
                try check()
                guard await microphone() else { throw Failure.microphoneDenied }
                try check()
                var resolvedMemories = initialMemories
                var memoryFetchFailed = false
                if let prefetch = prefetchedMemories, let outcome = await prefetch.wait(until: graceDeadline) {
                    try check()
                    prefetchedMemories = nil
                    switch outcome {
                    case .loaded(let ready):
                        cachedMemories = ready
                        resolvedMemories = ready
                        if !ready.isEmpty,
                           let updated = try? await Self.summarize((profile, ready), computerVideoSize: computerVideoSize) {
                            summary = updated
                        }
                    case .failed:
                        memoryFetchFailed = true
                    }
                }
                let approvedInitial = resolvedMemories.filter(\.approved)
                callHasInitialMemories = !approvedInitial.isEmpty
                activeAudioMode = audioMode
                clearMemoryInjection()
                clearRecallTasks()
                if !hasSession { clearKnownMemories() }
                recordKnownMemories(resolvedMemories)
                try await coordinator.startCall(
                    route: screenControl ? .direct : .skydive, baseRules: Self.baseRules, profile: profile, memories: resolvedMemories,
                    computerVideoSize: computerVideoSize, agents: agentActions?.isConnected == true
                )
                if let prefetched = prefetchedMemories, let activeID = coordinator.connectionID {
                    injectedMemories = []
                    injectedMemoryState = .loading
                    startMemoryInjection(for: activeID, prefetch: prefetched)
                } else {
                    prefetchedMemories?.cancel()
                    if memoryFetchFailed {
                        injectedMemories = []
                        injectedMemoryState = .failed
                    } else {
                        injectedMemories = approvedInitial
                        injectedMemoryState = .loaded(approvedInitial.count)
                    }
                }
                return
            }
            if !screenControl { _ = try await authStore.currentToken() }
            try check()
            guard await microphone() else { throw Failure.microphoneDenied }
            try check()
            activeAudioMode = audioMode
            clearMemoryInjection()
            clearRecallTasks()
            if let context {
                if !hasSession { clearKnownMemories() }
                recordKnownMemories(context.memories)
                try await coordinator.startCall(
                    route: screenControl ? .direct : .skydive, baseRules: Self.baseRules, profile: context.profile, memories: context.memories,
                    computerVideoSize: computerVideoSize, agents: agentActions?.isConnected == true
                )
                let approved = context.memories.filter(\.approved)
                injectedMemories = approved
                injectedMemoryState = .loaded(approved.count)
            } else {
                try await coordinator.ownerResume()
            }
            if let prefetched = prefetchedMemories, let activeID = coordinator.connectionID {
                injectedMemories = []
                injectedMemoryState = .loading
                startMemoryInjection(for: activeID, prefetch: prefetched)
            } else {
                prefetchedMemories?.cancel()
            }
        } catch {
            prefetchedMemories?.cancel()
            if hasSession {
                injectedMemories = previousInjectedMemories
                injectedMemoryState = previousInjectedMemoryState
            } else {
                injectedMemories = []
                injectedMemoryState = .idle
            }
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.recordExchangeError(error)
            #endif
            if !screenControl, dialID == id, CallReconnectController.isTerminalSignInFailure(error) {
                skydiveSignedIn = false
                if case .reconnecting = coordinator.state { await coordinator.scopeChanged() }
            } else if screenControl, dialID == id, CallReconnectController.isTerminalSignInFailure(error) {
                screenControlSignedIn = false
                if case .reconnecting = coordinator.state { await coordinator.scopeChanged() }
            }
            throw error
        }
    }

    @discardableResult
    func sendText(_ rawText: String) async -> Bool {
        if let active = activeBridgeCall {
            #if MOBILE_DESK_DEVICE_CHECK
            if active.screenControl != nil, let replay = EarlyAppOpenReplayRequest.parse(rawText) {
                return await startDeviceCheckDictationReplay(replay, active: active)
            }
            #endif
            guard let sanitized = SkydiveChannelCodec.sanitizedTextInput(rawText) else { return false }
            return await sendPCAgentUtterance(sanitized)
        }
        guard case .live = coordinator.state, let connectionID,
              let transport = transport as? SkydiveTransport,
              SkydiveChannelCodec.sanitizedTextInput(rawText) != nil else { return false }
        let responseToken = idleMonitor.markAwaitingResponse(connectionID: connectionID)
        let sent = await transport.sendText(rawText, connectionID: connectionID)
        if sent {
            stopInkSpeech()
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.recordTextSent()
            #endif
        } else {
            idleMonitor.turnCompleted(connectionID: connectionID, token: responseToken)
        }
        return sent
    }

    private var unsentTextNotice: String {
        CallLocalization.text(
            ko: "보내지 못했습니다. 쓴 글은 입력칸에 다시 넣었습니다.",
            en: "Couldn’t send. Your message is back in the text field.",
            defaults: defaults
        )
    }

    func noticeUnsentText() {
        if setupNotice == nil || (activeBridgeCall == nil && hasSession) { setupNotice = unsentTextNotice }
    }

    func clearUnsentTextNotice() {
        if setupNotice == unsentTextNotice { setupNotice = nil }
    }

    private func handleIdleTimeout(connectionID expected: Int) async {
        guard self.connectionID == expected, case .live = coordinator.state, !stopping else { return }
        endedForInactivity = true
        await stop()
    }

    func stop() async {
        guard !stopping else { return }
        stopping = true
        idleMonitor.stop()
        clearMemoryInjection()
        clearRecallTasks()
        clearMemoryNotice()
        if isScreenSharing || screenShareID != nil || screenShareSession != nil {
            clearScreenShare()
        }
        pendingScreenShare = nil
        screenShareReport = nil
        endCellularBackgroundTask()
        await cellularMachine?.cancel()
        syncCellularPhase()
        await closePrewarmedControlLink()
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.cancelAutoPrompt()
        #endif
        dialID = nil
        reconnect.cancel(resetTimedOut: true)
        _ = reconnect.setStreamReconnecting(false)
        await coordinator.ownerStop()
        publish()
        stopping = false
    }

    func interrupted(connectionID: Int, routeLost: Bool) async {
        guard coordinator.connectionID == connectionID else { return }
        if let active = activeBridgeCall, active.session != nil {
            if routeLost, active.audioPause != nil { return }
            pauseBridgeAudio(active)
            if routeLost { await resumeBridgeAudio() }
            return
        }
        if routeLost { await coordinator.voiceRouteLost() }
        else { await coordinator.audioInterrupted() }
        publish()
        scheduleScreenShareReconnectIfNeeded()
    }

    func connectionFailed(connectionID: Int) async {
        guard coordinator.connectionID == connectionID else { return }
        await coordinator.connectionFailed(connectionID: connectionID)
        publish()
        scheduleScreenShareReconnectIfNeeded()
    }

    func publish() {
        state = coordinator.state
        connectionID = coordinator.connectionID
        canControl = coordinator.canControl
        if connectionID == nil {
            idleMonitor.stop()
            micTracker.reset()
            lastBackgroundInkNotification = nil
            #if os(iOS)
            notifications.removeAllMessages()
            #endif
            clearMemoryInjection()
            clearRecallTasks()
            clearMemoryNotice()
            if !hasSession {
                if case .ended(.connectionFailed) = state {
                    markCurrentTaskUnknownIfInProgress()
                } else if case .ended(.remoteEnded) = state {
                    markCurrentTaskUnknownIfInProgress()
                } else if case .ended(.ownerStop) = state {
                    if taskStatus.isTaskActive {
                        taskStatus.markStopped()
                    }
                }
                callCommandLedger.removeAll()
                clearKnownMemories()
                injectedMemories = []
                injectedMemoryState = .idle
                failedBridgeUtterance = nil
                failedBridgeUtteranceOriginID = nil
                #if MOBILE_DESK_DEVICE_CHECK
                earlyAppOpenProbe = nil
                earlyAppOpenDiagnosticLine = nil
                #endif
                goalText = nil
                liveActivityText = nil
                transientNoticeTask?.cancel()
                transientNoticeTask = nil
            }
            commands?.close()
            commands = nil
            explainedImages.removeAll()
            liveDriver = nil
            sessionStartedConnectionID = nil
            consecutiveRemoteErrors = 0
            cancelConfirmation()
            inkText = nil
            spokenInkText = nil
            #if os(iOS)
            inkSpeaker.stop()
            #endif
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.cancelAutoPrompt()
            #endif
            #if os(iOS) && canImport(WebRTC)
            placeholderVideoPump?.cancel()
            placeholderVideoPump = nil
            peerSlot.set(nil, connectionID: nil)
            #endif
        }
        if activeBridgeCall == nil {
            _ = reconnect.setStreamReconnecting(false)
            startPlaceholderVideoPumpIfNeeded()
        }
        if case .live(let live) = state, let activeID = connectionID,
           (isScreenSharing || live.request.computerVideoSize != nil) {
            idleMonitor.start(connectionID: activeID)
        } else {
            idleMonitor.stop()
        }
        syncLiveActivityOnPublish()
        syncTaskEventSubscription()
        if case .live = state {
            flushTaskAnnouncementsIfReady()
        }
        if let announcement = reconnect.syncPhase(sessionState: state) {
            postReconnectAnnouncement(announcement)
        }
        if !hasSession { activeAudioMode = nil }
        if case .ended(let reason) = state, isScreenSharing, screenDial == nil {
            if reason == .connectionFailed {
                screenShareError = .captureFailed
                if !coordinator.isForeground {
                    postBackgroundFailureNotice(for: .captureFailed)
                }
            }
            clearScreenShare()
        }
    }

    func enteredForeground() {
        coordinator.enteredForeground()
        screenShareForegroundReturnedAfterChoice = true
        cancelScreenSharePanelDismiss(clearNotice: true)
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if screenShareID != nil {
            testHarness.recordSharePanel("fg=1 state=\(currentApplicationState().rawValue)")
        }
        #endif
        lastBackgroundInkNotification = nil
        #if os(iOS)
        if let question = ownerConsent { notifications.remove(question.id) }
        notifications.removeAllMessages()
        #endif
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if activeBridgeCall != nil {
            _ = liveActivity.retryIfNeeded()
        } else if case .live = state, isScreenSharing, canControl {
            _ = liveActivity.retryIfNeeded()
        }
        pushTokenObserver.pushCurrentIfAvailable(force: true)
        #endif
        lastSyncedCallActive = nil
        publish()
        if isCallAudioPaused { Task { await resumeBridgeAudio() } }
        if pendingScreenShare != nil && cellularControlPhase == .controlLinkReady {
            Task { @MainActor [weak self] in
                await self?.resumePendingScreenShare()
            }
        }
    }

    func screenUnlocked() {
        coordinator.screenUnlocked()
        publish()
        if pendingScreenShare != nil && cellularControlPhase == .controlLinkReady {
            Task { @MainActor [weak self] in
                await self?.resumePendingScreenShare()
            }
        }
    }

    func enteredBackground() async {
        coordinator.enteredBackground()
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if screenShareID != nil {
            testHarness.recordSharePanel("fg=0 state=\(currentApplicationState().rawValue)")
        }
        #endif
        #if os(iOS)
        if let question = ownerConsent { notify(question) }
        #endif
        publish()
    }

    func screenLocked() async {
        clearMemoryInjection()
        clearRecallTasks()
        clearMemoryNotice()
        if isScreenSharing || screenShareID != nil || screenShareSession != nil {
            clearScreenShare()
        }
        pendingScreenShare = nil
        screenShareReport = nil
        endCellularBackgroundTask()
        await cellularMachine?.cancel()
        syncCellularPhase()
        await closePrewarmedControlLink()
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.cancelAutoPrompt()
        #endif
        if !coordinator.isPCAgentCall {
            dialID = nil
            reconnect.cancel(resetTimedOut: true)
        }
        await coordinator.screenLocked()
        publish()
    }

    private func postReconnectAnnouncement(_ announcement: CallReconnectController.Announcement) {
        #if os(iOS)
        let store = defaults ?? .standard
        let message: String
        switch announcement {
        case .reconnecting:
            message = AppStrings.text("callReconnecting", defaultValue: "Reconnecting…", defaults: store)
        case .reconnected:
            message = AppStrings.text("callReconnectedAnnouncement", defaultValue: "Reconnected to call.", defaults: store)
        case .connectionLost:
            message = AppStrings.text("callConnectionLost", defaultValue: "Connection lost. Call ended.", defaults: store)
        }
        UIAccessibility.post(notification: .announcement, argument: message)
        #else
        _ = announcement
        #endif
    }

    func stopControl() async {
        screenShareControlStopped = true
        cancelScreenSharePanelDismiss(clearNotice: true)
        if activeBridgeCall != nil {
            let pcAgent = isPCAgentCallActive
            await stopPCAgentCurrentTurn()
            if pcAgent { return }
        }
        goalText = nil
        liveActivityText = nil
        if taskStatus.isTaskActive {
            taskStatus.markStopped()
        }
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        liveActivityReconnecting = false
        liveActivity.end()
        #endif
        commands?.revoke()
        cancelConfirmation()
        let live = liveDriver
        liveDriver = nil
        await live?.close()
        await cellularMachine?.cancel()
        syncCellularPhase()
        await closePrewarmedControlLink()
        await coordinator.stopControl()
        publish()
    }

    func stopControlAndPauseMac() async {
        let pause = Task { try await connectedTunnel.pauseMacControl() }
        await stopControl()
        do {
            try await pause.value
            macControlPauseFailed = false
        } catch {
            macControlPauseFailed = true
        }
        publish()
    }

    func cancelCurrentControl() async {
        goalText = nil
        liveActivityText = nil
        if taskStatus.isTaskActive {
            taskStatus.markStopped()
        }
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if isScreenSharing, canControl {
            liveActivity.update(goalText: ControlLiveActivityFormatting.defaultGoalText)
        }
        #endif
        commands?.cancelPending()
        cancelConfirmation()
        coordinator.cancelCurrentControl()
        publish()
    }

    func confirm(_ text: String) async -> Bool {
        guard coordinator.canControl, ownerConsent == nil, !Task.isCancelled else { return false }
        let activeConnectionID = connectionID
        idleMonitor.beginCommandExecution(connectionID: activeConnectionID)
        defer { idleMonitor.endCommandExecution(connectionID: activeConnectionID) }
        let question = Question(text: text)
        taskStatus.requestAnswer(question: text)
        syncLiveActivityOnPublish()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer = continuation
                ownerConsent = question
                #if os(iOS)
                if !coordinator.isForeground { notify(question) }
                #endif
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.respond(to: question.id, allow: false, userInitiated: false) }
        }
    }

    @discardableResult
    func respond(to id: UUID, allow: Bool, userInitiated: Bool = true) -> Bool {
        guard ownerConsent?.id == id else { return false }
        let allowed = allow && coordinator.canControl
        ownerConsent = nil
        if allowed {
            taskStatus.clearAnswerRequest()
        } else if taskStatus.card?.state == .needsAnswer {
            taskStatus.markStopped()
        }
        syncLiveActivityOnPublish()
        if userInitiated {
            stopInkSpeech()
            idleMonitor.recordUserRequest(connectionID: connectionID, expectsResponse: false)
        }
        #if os(iOS)
        notifications.remove(id)
        #endif
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordConfirm(allowed: allowed)
        #endif
        answer?.resume(returning: allowed)
        answer = nil
        return allowed
    }

    func cancelConfirmation() {
        if let question = ownerConsent { respond(to: question.id, allow: false, userInitiated: false) }
    }

    func execute(_ step: ControlStep) async -> ControlExecutionResult {
        guard coordinator.canControl, ownerConsent == nil, !Task.isCancelled else { return .rejected(.cancelled) }
        guard step.isValid else { return .rejected(.invalidRequest) }
        let activeConnectionID = connectionID
        idleMonitor.beginCommandExecution(connectionID: activeConnectionID)
        defer { idleMonitor.endCommandExecution(connectionID: activeConnectionID) }
        let driver: any ControlActionDriver
        let route: UUID
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        if let dryResult = await testHarnessDryRunIfSynthetic(step) {
            return dryResult
        }
        #endif
        do {
            await waitForScreenSharePrewarm()
            guard coordinator.canControl, ownerConsent == nil, !Task.isCancelled else {
                return .rejected(.cancelled)
            }
            adoptPrewarmedControlLinkIfReady()
            let id = try await coordinator.prepareRoute()
            route = id
            if let controlDriver {
                driver = controlDriver
            } else if let liveDriver {
                driver = liveDriver
            } else {
                let live = LiveControlDriver()
                connectedTunnel.attach(live, grantID: id)
                liveDriver = live
                driver = live
            }
        } catch {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            testHarness.recordRouteError(error)
            #endif
            return .rejected(error is CancellationError ? .cancelled : .routeLost)
        }
        let result = await perform(step, driver: driver)
        if connectionID == activeConnectionID { noteControlImage(result) }
        let routeBroken: Bool
        switch result {
        case .blocked(.routeLost, _), .rejected(.routeLost):
            routeBroken = true
        default:
            routeBroken = false
        }
        if let live = driver as? LiveControlDriver, live === liveDriver, live.closed || routeBroken {
            await live.close()
            liveDriver = nil
            await coordinator.resetRoute(route)
        }
        return result
    }

    func perform(_ step: ControlStep, driver: any ControlActionDriver) async -> ControlExecutionResult {
        let result = await ControlExecutor(coordinator: coordinator, driver: driver).execute([step])
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordExecutionResult(result)
        #endif
        publish()
        return result
    }

    private func noteControlImage(_ result: ControlExecutionResult) {
        let delivery: ControlStepDelivery?
        switch result {
        case .completed(let report), .blocked(_, let report): delivery = report.lastDelivery
        }
        guard let delivery else { return }
        if let problem = ControlImageProblem(detail: delivery.detail) {
            controlImageNotice = problem.notice(defaults: defaults ?? .standard)
            setupNotice = controlImageNotice
        } else if delivery.outcome != .notSent, let controlImageNotice {
            if setupNotice == controlImageNotice { setupNotice = nil }
            self.controlImageNotice = nil
        }
    }

    private func explainControlImage(
        in results: [SkydiveCommandResult], through transport: SkydiveTransport, connectionID: Int
    ) async {
        for result in results {
            guard let problem = ControlImageProblem(detail: result.unsentDetail), !explainedImages.contains(problem),
                  self.connectionID == connectionID, canControl else { continue }
            let text = "[Mobile Desk] For this screen control step, nothing was sent because \(problem.modelReason)."
            if await transport.sendText(text, connectionID: connectionID), self.connectionID == connectionID {
                explainedImages.insert(problem)
            }
        }
    }

    func recordRejection(_ reason: SkydiveRejectionReason) {
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordRejection(reason)
        #endif
        lastRejection = reason
    }

    @MainActor
    private final class Bridge: CallTransport, ControlRouteAdapter, SkydiveTransportEvents, CallAudioActivator {
        weak var runtime: CallRuntime?
        private let audio: (any CallAudioActivator)?
        private var appliedPolicy: CallAudioPolicy?

        init(audio: (any CallAudioActivator)?) {
            self.audio = audio
        }

        func activate(policy: CallAudioPolicy) async throws {
            guard let mode = runtime?.activeAudioMode, let audio else { throw Failure.unavailable }
            let selected = CallAudioPolicy(routeMode: mode)
            appliedPolicy = selected
            try await audio.activate(policy: selected)
        }

        func deactivate(policy: CallAudioPolicy) async {
            guard let selected = appliedPolicy else { return }
            appliedPolicy = nil
            await audio?.deactivate(policy: selected)
        }

        func connect(request: CallStartRequest, connectionID: Int) async throws {
            guard let runtime else { throw CancellationError() }
            if request.route == .direct {
                runtime.publish()
                try await runtime.connectScreenControl(request: request, connectionID: connectionID)
                return
            }
            if request.route == .agentDesk {
                runtime.publish()
                try await runtime.connectPCAgentBridge(request: request, connectionID: connectionID)
                return
            }
            let layout = request.computerVideoSize.flatMap {
                ScreenVideoLayout(screenWidth: $0.width, screenHeight: $0.height)
            }
            runtime.lastRejection = nil
            runtime.commands = SkydiveCommandAdapter(
                host: runtime,
                layout: layout,
                callID: connectionID,
                initialLedger: runtime.callCommandLedger,
                onLedgerUpdate: { [weak runtime] id, result in
                    runtime?.callCommandLedger[id] = result
                }
            )
            #if os(iOS)
            if layout != nil {
                Task {
                    do {
                        runtime.notificationError = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                            ? nil : "알림이 꺼져 있어 질문은 앱에서만 볼 수 있습니다."
                    } catch {
                        runtime.notificationError = error.localizedDescription
                    }
                }
            }
            #endif
            runtime.publish()
            guard let transport = runtime.transport else { throw CancellationError() }
            try await transport.connect(request: request, connectionID: connectionID)
        }

        func disconnect(connectionID: Int) async {
            if let runtime, let active = runtime.activeBridgeCall, active.connectionID == connectionID {
                await runtime.teardownActiveBridgeCall(active)
                runtime.publish()
                return
            }
            let pending = runtime?.commands?.endQuestion()
            runtime?.publish()
            if let pending, let transport = runtime?.transport as? SkydiveTransport {
                await transport.sendResults([pending], connectionID: connectionID)
            }
            await runtime?.transport?.disconnect(connectionID: connectionID)
        }

        func prepare(grantID: UUID) async throws {
            guard let runtime else { throw CancellationError() }
            try await runtime.combinedRoute.prepare(grantID: grantID)
        }

        func release(grantID: UUID) async {
            await runtime?.combinedRoute.release(grantID: grantID)
        }

        func receive(_ data: Data, connectionID: Int) async {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            if let runtime, runtime.coordinator.connectionID == connectionID {
                runtime.testHarness.recordInboundEvent(data)
            }
            #endif
            if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = body["type"] as? String, type == "computer.confirm" || type == "computer.confirm.cancel",
               let id = body["command_id"] as? String ?? body["id"] as? String, !id.isEmpty {
                await onComputer(.commands([.init(id: id, type: type, body: data)]), connectionID: connectionID)
                return
            }
            await (runtime?.transport as? SkydiveTransport)?.receiveDataChannel(data, connectionID: connectionID)
        }

        func history() -> SkydiveHistorySnapshot { runtime?.coordinator.historySnapshot ?? .empty }

        func ingest(_ data: Data, connectionID: Int) -> SkydiveHistoryIngestResult {
            runtime?.coordinator.ingestHistory(data, connectionID: connectionID) ?? .rejected
        }

        func onComputer(_ event: SkydiveInboundEvent, connectionID: Int) async {
            guard let runtime, runtime.coordinator.connectionID == connectionID,
                  let adapter = runtime.commands, let transport = runtime.transport as? SkydiveTransport else { return }
            switch event {
            case .sessionCreated:
                let firstReady = runtime.sessionStartedConnectionID != connectionID
                runtime.sessionStartedConnectionID = connectionID
                runtime.consecutiveRemoteErrors = 0
                if firstReady {
                    await runtime.flushPendingMemories(connectionID: connectionID)
                }
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                runtime.testHarnessRecordSessionCreated(connectionID: connectionID)
                #endif
            case .commands(let list):
                let firstReady = runtime.sessionStartedConnectionID != connectionID
                runtime.sessionStartedConnectionID = connectionID
                runtime.consecutiveRemoteErrors = 0
                if firstReady {
                    await runtime.flushPendingMemories(connectionID: connectionID)
                }
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                runtime.testHarness.recordCommands(list)
                #endif
            default:
                break
            }
            let isCommandBatch: Bool
            let expectsFollowUp: Bool
            if case .commands(let list) = event, !list.isEmpty {
                isCommandBatch = true
                expectsFollowUp = list.contains {
                    $0.type != "computer.ink" && $0.type != "computer.annotations.clear" && $0.type != "computer.hangup"
                }
                runtime.idleMonitor.beginCommandExecution(connectionID: connectionID)
                if expectsFollowUp { runtime.skydiveTaskContinues() }
            } else {
                isCommandBatch = false
                expectsFollowUp = false
            }
            let commandTask = adapter.receive(event) { [weak runtime] results in
                guard let runtime else { return }
                let shouldHangup = adapter.hangupID.map { id in
                    results.contains(where: { $0.commandID == id })
                } ?? false
                if runtime.commands === adapter {
                    let responseToken = expectsFollowUp
                        ? runtime.idleMonitor.markAwaitingResponse(connectionID: connectionID)
                        : nil
                    let sent = await transport.sendResults(results, heldModifiers: adapter.activeHeldModifiers, connectionID: connectionID)
                    if !sent, let responseToken {
                        runtime.idleMonitor.turnCompleted(connectionID: connectionID, token: responseToken)
                    }
                    if sent, !shouldHangup {
                        await runtime.explainControlImage(in: results, through: transport, connectionID: connectionID)
                    }
                    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                    if sent { runtime.testHarness.recordResultsSent(results.count) }
                    #endif
                }
                if shouldHangup,
                   runtime.commands === adapter || (runtime.commands == nil && runtime.isReconnecting) {
                    await runtime.stop()
                }
            }
            if isCommandBatch {
                if let commandTask {
                    Task { @MainActor [weak runtime] in
                        _ = await commandTask.value
                        runtime?.idleMonitor.endCommandExecution(connectionID: connectionID)
                    }
                } else {
                    runtime.idleMonitor.endCommandExecution(connectionID: connectionID)
                }
            }
        }

        func onTurnCompleted(connectionID: Int) async {
            guard let runtime, runtime.coordinator.connectionID == connectionID,
                  case .live(let live) = runtime.coordinator.state else { return }
            runtime.consecutiveRemoteErrors = 0
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            runtime.testHarness.recordTurnCompleted()
            #endif
            runtime.coordinator.turnCompleted(connectionID: connectionID, turn: live.turn)
            runtime.idleMonitor.turnCompleted(connectionID: connectionID)
            if runtime.taskStatus.card?.state == .inProgress {
                runtime.taskStatus.markDone()
            }
            runtime.publish()
        }

        func onBargeIn(connectionID: Int) async {
            guard let runtime, runtime.coordinator.connectionID == connectionID else { return }
            #if os(iOS)
            let wasSpeaking = runtime.inkSpeaker.isSpeaking
            #else
            let wasSpeaking = false
            #endif
            runtime.stopInkSpeech()
            runtime.idleMonitor.recordUserRequest(connectionID: connectionID, expectsResponse: false)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            runtime.testHarness.recordBargeIn(wasSpeaking: wasSpeaking)
            #else
            _ = wasSpeaking
            #endif
            runtime.coordinator.bargeIn()
            runtime.publish()
        }

        func onRemoteError(connectionID: Int, code: String, param: String?) async {
            guard let runtime, runtime.coordinator.connectionID == connectionID else { return }
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            runtime.testHarness.recordRemoteError(code: code, param: param)
            #endif
            let fatalCodes: Set<String> = ["usage_limit_reached", "insufficient_quota", "session_expired"]
            guard runtime.sessionStartedConnectionID == connectionID else {
                await runtime.connectionFailed(connectionID: connectionID)
                return
            }
            if fatalCodes.contains(code) {
                if runtime.taskStatus.isTaskActive {
                    runtime.failCurrentTask(reason: code, speak: true)
                }
                await runtime.connectionFailed(connectionID: connectionID)
                return
            }
            runtime.consecutiveRemoteErrors += 1
            if runtime.consecutiveRemoteErrors >= 12 {
                await runtime.connectionFailed(connectionID: connectionID)
                return
            }
            runtime.screenShareSession?.resendCurrentFrame()
        }
    }
}
