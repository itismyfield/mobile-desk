import Foundation
#if os(iOS)
import AVFAudio
import UIKit
import UserNotifications
#endif

enum CallLocalization {
    static func resolvedLocale(defaults: UserDefaults?) -> Locale {
        let code = defaults?.string(forKey: "language")
        if let code, !code.isEmpty, code != "auto" {
            return Locale(identifier: code)
        }
        return .autoupdatingCurrent
    }

    static func isKorean(defaults: UserDefaults?) -> Bool {
        resolvedLocale(defaults: defaults).language.languageCode?.identifier == "ko"
    }

    static func text(ko: String, en: String, defaults: UserDefaults?) -> String {
        isKorean(defaults: defaults) ? ko : en
    }
}

enum CallNotificationAction {
    static let category = "mobileDesk.question"
    static let messageCategory = "mobileDesk.message"
    static let allow = "allow"
    static let deny = "deny"
    static let reply = "reply"
}

enum NotificationReplyOutcome: Sendable, Equatable {
    case ignoredEmpty
    case ignoredStale
    case tooLong
    case deliveredToCall(answeredConsent: Bool)
    case answeredConsentOnly
    case unavailable
}

extension CallRuntime {
    func registerIntentHandlers() {
        CallIntentBus.shared.register(.init(
            checkWiFi: { [weak self] in
                guard let self else { return false }
                return await self.checkWiFiConnected()
            },
            prepareControlLink: { [weak self] timeout in
                guard let self else { return false }
                return await self.prepareControlLinkForIntent(timeout: timeout)
            },
            waitForControlLink: { [weak self] timeout in
                guard let self else { return false }
                return await self.waitForControlLinkForIntent(timeout: timeout)
            },
            startCall: { [weak self] includeScreenShare in
                guard let self else { throw CallIntentError.unavailable }
                return try await self.handleStartCallIntent(includeScreenShare: includeScreenShare)
            },
            endCall: { [weak self] in
                guard let self else { return .alreadyIdle }
                return await self.handleEndCallIntent()
            },
            toggleCall: { [weak self] includeScreenShare in
                guard let self else { throw CallIntentError.unavailable }
                return try await self.handleToggleCallIntent(includeScreenShare: includeScreenShare)
            },
            isCallActive: { [weak self] in
                guard let self else { return false }
                return self.hasSession || self.connecting || self.isScreenSharing || self.screenSharePending
            },
            notifyBackgroundFailure: { [weak self] message in
                self?.postBackgroundFailureNotice(message)
            }
        ))
    }

    func consumePendingSetupDestination() -> CallSetupDestination? {
        let current = pendingSetupDestination
        pendingSetupDestination = nil
        return current
    }

    func clearSetupNotice() {
        setupNotice = nil
    }

    func postBackgroundFailureNotice(_ message: String) {
        guard !coordinator.isForeground else { return }
        lastBackgroundNotice = message
        #if os(iOS)
        notifyNotice(message)
        #endif
    }

    func postBackgroundFailureNotice(for error: ScreenShareError) {
        guard error != .cancelled else { return }
        let message: String
        switch error {
        case .microphoneRequired:
            message = CallLocalization.text(
                ko: "화면 공유에서 마이크를 켜야 통화를 시작할 수 있습니다.",
                en: "Turn on the microphone in screen share to start a call.",
                defaults: defaults
            )
        case .fullScreenRequired:
            message = CallLocalization.text(
                ko: "전체 화면 공유를 선택해야 통화를 시작할 수 있습니다.",
                en: "Select full-screen sharing to start a call.",
                defaults: defaults
            )
        case .microphoneDenied:
            message = CallLocalization.text(
                ko: "마이크 권한이 필요합니다. Mobile Desk에서 마이크 권한을 허용하세요.",
                en: "Microphone permission is required. Allow microphone access in Mobile Desk.",
                defaults: defaults
            )
        case .outputTimeout:
            message = CallLocalization.text(
                ko: "화면 공유 시작 시간이 지났습니다. 다시 시도하세요.",
                en: "Screen share timed out before starting. Please try again.",
                defaults: defaults
            )
        case .unsupportedOS:
            message = CallLocalization.text(
                ko: "이 iOS 버전에서는 화면 공유를 쓸 수 없습니다.",
                en: "Screen sharing is not supported on this iOS version.",
                defaults: defaults
            )
        case .captureFailed, .stopped, .cancelled:
            message = CallLocalization.text(
                ko: "화면 공유 통화를 시작하지 못했습니다. Mobile Desk에서 상태를 확인하세요.",
                en: "Could not start the screen-share call. Check Mobile Desk.",
                defaults: defaults
            )
        }
        postBackgroundFailureNotice(message)
    }

    #if os(iOS)
    func requestNotificationPermissionIfNeeded() async {
        guard !requestedNotificationPermission else { return }
        requestedNotificationPermission = true
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else {
            if settings.authorizationStatus == .denied {
                notificationError = CallLocalization.text(
                    ko: "알림이 꺼져 있어 백그라운드 안내를 받지 못할 수 있습니다.",
                    en: "Notifications are off, so background alerts may not appear.",
                    defaults: defaults
                )
            }
            return
        }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            notificationError = granted ? nil : CallLocalization.text(
                ko: "알림이 꺼져 있어 백그라운드 안내를 받지 못할 수 있습니다.",
                en: "Notifications are off, so background alerts may not appear.",
                defaults: defaults
            )
        } catch {
            notificationError = error.localizedDescription
        }
    }

    func promptMicrophoneSetupIfNeeded() async {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
    }
    #endif

    private static func intentError(for error: ScreenShareError) -> CallIntentError {
        switch error {
        case .microphoneDenied:
            .microphoneDenied
        case .microphoneRequired:
            .microphoneRequired
        case .fullScreenRequired:
            .fullScreenRequired
        case .outputTimeout:
            .outputTimeout
        case .unsupportedOS:
            .unavailable
        case .captureFailed, .stopped, .cancelled:
            .failed
        }
    }

    func handleStartCallIntent(
        includeScreenShare: Bool = true,
        audioMode: CallAudioRouteMode? = nil,
        internetWaitTimeout: Duration? = nil
    ) async throws -> CallIntentOutcome {
        func failSetup(_ error: CallIntentError) -> CallIntentError {
            if let destination = error.setupDestination {
                pendingSetupDestination = destination
                setupNotice = error.message
            }
            return error
        }

        #if os(iOS)
        if UIApplication.shared.isProtectedDataAvailable {
            if !coordinator.isUnlocked { coordinator.screenUnlocked() }
        } else if coordinator.isUnlocked {
            await screenLocked()
        }
        #endif
        if hasSession || connecting || isScreenSharing {
            return .alreadyActive
        }
        if screenSharePending {
            return .pickerAlreadyOpen
        }
        let resolvedAudioMode = audioMode ?? savedAudioRouteMode
        if callAISelection.backend == .pcAgent || callAISelection.unknownBackendRawValue != nil {
            if pcBridgeProbe != nil {
                await refreshPCBridgeStatus()
            }
            switch CallAISelectionStore.evaluateStart(selection: callAISelection, bridgeStatus: pcBridgeStatus) {
            case .blockedUnsupportedBackend:
                throw failSetup(.pcAgentNotSelected)
            case .blockedPCBridgeUnreachable:
                throw failSetup(.pcBridgeUnreachable)
            case .blockedPCAgentNotSelected:
                throw failSetup(.pcAgentNotSelected)
            case .allowPCAgent(let agentID, let model, let effort):
                guard coordinator.isUnlocked else { throw CallIntentError.deviceLocked }
                guard await microphone() else { throw failSetup(.microphoneDenied) }
                do {
                    try await startPCAgentCall(
                        agentID: agentID,
                        model: model,
                        effort: effort,
                        audioMode: resolvedAudioMode,
                        canInteract: { true }
                    )
                    return .startedVoiceOnly
                } catch Failure.pcBridgeUnreachable {
                    throw failSetup(.pcBridgeUnreachable)
                } catch Failure.pcAgentNotSelected {
                    throw failSetup(.pcAgentNotSelected)
                } catch Failure.microphoneDenied {
                    throw failSetup(.microphoneDenied)
                } catch CallInstructionError.tooLong, CallProfileError.tooLong {
                    setupNotice = CallLocalization.text(
                        ko: "개인 지침이나 스킬이 너무 길어 통화를 시작할 수 없습니다. 스킬 탭에서 줄이세요.",
                        en: "Your instructions or skills exceed the size limit. Shorten them in the Skills tab.",
                        defaults: defaults
                    )
                    throw CallIntentError.failed
                } catch is CallProfileError {
                    setupNotice = CallLocalization.text(
                        ko: "프로필 설정을 읽지 못했습니다. 기기 잠금을 풀고 다시 시도하세요.",
                        en: "Could not read your profile settings. Unlock your device and try again.",
                        defaults: defaults
                    )
                    throw CallIntentError.failed
                } catch {
                    throw CallIntentError.failed
                }
            case .allowChatGPTDirect:
                break
            }
        }
        if !restoredAccount {
            do {
                try await restoreAccount()
            } catch {
                #if os(iOS)
                if !UIApplication.shared.isProtectedDataAvailable {
                    throw CallIntentError.deviceLocked
                }
                #endif
                throw CallIntentError.accountRestoreFailed
            }
        }
        guard isLiveCallSupported else { throw CallIntentError.unavailable }
        guard isSignedIn else { throw failSetup(.notSignedIn) }
        let wantsScreenShare = callAISelection.usesScreenControl || (includeScreenShare && isScreenShareSupported())
        if wantsScreenShare {
            guard coordinator.isUnlocked else { throw CallIntentError.deviceLocked }
            if !isDeviceEnrolled() {
                throw failSetup(.notEnrolled)
            }
            guard await microphone() else { throw failSetup(.microphoneDenied) }
            if let monitor = networkMonitor {
                ensureNetworkObservation()
                let path = await monitor.currentPath()
                cellularMachine?.updatePath(path)
                syncCellularPhase()
                if hasPrewarmedControlLink, !path.hasInternet {
                    pendingScreenShare = PendingScreenShare(
                        audioMode: resolvedAudioMode,
                        canInteract: { true },
                        capture: defaultScreenShareCapture,
                        requiresForeground: false
                    )
                    beginCellularBackgroundTask()
                    let online = await cellularMachine?.waitForInternet(timeout: internetWaitTimeout) ?? false
                    syncCellularPhase()
                    guard online else {
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        if pendingScreenShare == nil && !hasPrewarmedControlLink {
                            return .cancelledPrep
                        }
                        pendingScreenShare = nil
                        endCellularBackgroundTask()
                        postBackgroundFailureNotice(CallIntentError.noInternet.message)
                        throw CallIntentError.noInternet
                    }
                    endCellularBackgroundTask()
                    pendingScreenShare = nil
                }
            }
            if !coordinator.isForeground {
                beginScreenShareBackgroundTask()
                #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
                _ = liveActivity.start(goalText: "화면 공유 준비 중")
                #endif
            }
            if !screenSharePending && !isScreenSharing && !hasSession {
                await startScreenShare(
                    audioMode: resolvedAudioMode,
                    canInteract: { true },
                    capture: defaultScreenShareCapture,
                    requiresForeground: false
                )
            }
            if cellularControlPhase == .awaitingAirplaneMode {
                endScreenShareBackgroundTask()
                #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
                liveActivity.end()
                #endif
                return .waitingAirplaneMode
            }
            if cellularControlPhase == .openingControlLink || cellularControlPhase == .controlLinkReadyWaitingInternet {
                endScreenShareBackgroundTask()
                #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
                liveActivity.end()
                #endif
                return .preparingControlLink
            }
            if let error = screenShareError {
                endScreenShareBackgroundTask()
                #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
                liveActivity.end()
                #endif
                let mapped = Self.intentError(for: error)
                if mapped.requiresForegroundSetup {
                    throw failSetup(mapped)
                }
                throw mapped
            }
            if let activeID = screenShareID, screenSharePending || (isScreenSharing && !hasSession) {
                let result = await waitForScreenShareStart(id: activeID)
                switch result {
                case .started:
                    endScreenShareBackgroundTask()
                    return .started
                case .cancelled:
                    endScreenShareBackgroundTask()
                    return .cancelledPrep
                case .failed(let error):
                    endScreenShareBackgroundTask()
                    let mapped = Self.intentError(for: error)
                    if mapped.requiresForegroundSetup {
                        throw failSetup(mapped)
                    }
                    throw mapped
                case .interrupted:
                    throw CancellationError()
                }
            }
            endScreenShareBackgroundTask()
            guard isScreenSharing || hasSession else {
                throw CallIntentError.failed
            }
            return .started
        }
        guard await microphone() else { throw failSetup(.microphoneDenied) }
        if let monitor = networkMonitor {
            ensureNetworkObservation()
            let path = await monitor.currentPath()
            cellularMachine?.updatePath(path)
            syncCellularPhase()
            if !path.hasInternet {
                let online = await cellularMachine?.waitForInternet(timeout: internetWaitTimeout) ?? false
                syncCellularPhase()
                guard online else { throw CallIntentError.noInternet }
            }
        }
        do {
            try await startCall(audioMode: resolvedAudioMode, canInteract: { true })
            return .startedVoiceOnly
        } catch SkydiveAuthError.unauthorized {
            throw failSetup(.notSignedIn)
        } catch Failure.microphoneDenied {
            throw failSetup(.microphoneDenied)
        } catch Failure.unavailable {
            throw CallIntentError.unavailable
        } catch {
            throw CallIntentError.failed
        }
    }

    func handleEndCallIntent() async -> CallIntentOutcome {
        let hadLiveCall = hasSession || connecting || isScreenSharing
        let hadPendingShare = screenSharePending || pendingScreenShare != nil
        let hadPrewarm = cellularControlPhase.isActive || cellularControlPhase.hasReadyControlLink || hasPrewarmedControlLink
        guard hadLiveCall || hadPendingShare || hadPrewarm else { return .alreadyIdle }
        if hadPrewarm {
            await cancelCellularPreparation()
            await closePrewarmedControlLink()
        }
        if hadLiveCall || hadPendingShare {
            await stop()
        }
        return hadLiveCall ? .ended : .cancelledPrep
    }

    func handleToggleCallIntent(
        includeScreenShare: Bool = true,
        audioMode: CallAudioRouteMode? = nil
    ) async throws -> CallIntentOutcome {
        if hasSession || connecting || isScreenSharing || screenSharePending || pendingScreenShare != nil {
            return await handleEndCallIntent()
        }
        return try await handleStartCallIntent(includeScreenShare: includeScreenShare, audioMode: audioMode)
    }

    @discardableResult
    func handleNotificationTextReply(questionID: UUID?, rawText: String) async -> NotificationReplyOutcome {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .ignoredEmpty
        }
        guard trimmed.utf8.count <= SkydiveChannelCodec.maxTextInputUTF8Bytes else {
            let notice = CallLocalization.text(
                ko: "답장이 너무 길어 보내지 못했습니다. 4,000바이트 이하로 줄여 다시 보내세요.",
                en: "Your reply is too long to send. Shorten it to 4,000 bytes or less and try again.",
                defaults: defaults
            )
            surfaceReplyFailureNotice(notice)
            return .tooLong
        }
        var answeredConsent = false
        if let questionID, ownerConsent?.id == questionID {
            respond(to: questionID, allow: false, userInitiated: true)
            answeredConsent = true
        } else if let questionID {
            #if os(iOS)
            notifications.remove(questionID)
            #endif
            return .ignoredStale
        }
        if case .live = state, await sendText(trimmed) {
            notificationReplyNotice = nil
            return .deliveredToCall(answeredConsent: answeredConsent)
        }
        let outcome: NotificationReplyOutcome = answeredConsent ? .answeredConsentOnly : .unavailable
        let notice = answeredConsent
            ? CallLocalization.text(
                ko: "요청은 취소했지만 통화가 끊겨 답장을 보내지 못했습니다.",
                en: "The request was cancelled, but your reply could not be sent because the call is not active.",
                defaults: defaults
            )
            : CallLocalization.text(
                ko: "진행 중인 통화가 없어 답장을 보내지 못했습니다.",
                en: "No active call is running, so your reply could not be sent.",
                defaults: defaults
            )
        surfaceReplyFailureNotice(notice)
        return outcome
    }

    private func surfaceReplyFailureNotice(_ notice: String) {
        notificationReplyNotice = notice
        if !coordinator.isForeground {
            lastBackgroundNotice = notice
            #if os(iOS)
            notifyNotice(notice)
            #endif
        }
    }

    #if os(iOS)
    func notify(_ question: Question) {
        Task {
            do {
                try await notifications.post(question)
                if ownerConsent?.id != question.id || coordinator.isForeground {
                    notifications.remove(question.id)
                }
            } catch {
                notificationError = error.localizedDescription
            }
        }
    }

    private func notifyMessage(_ text: String, connectionID expected: Int) {
        Task {
            do {
                try await notifications.postMessage(text, connectionID: expected)
                if self.connectionID != expected || coordinator.isForeground {
                    notifications.removeMessage(connectionID: expected)
                }
            } catch {
                notificationError = error.localizedDescription
            }
        }
    }

    func notifyNotice(_ text: String) {
        Task {
            do {
                try await notifications.postNotice(text)
            } catch {
                notificationError = error.localizedDescription
            }
        }
    }
    #endif

    func syncLiveActivityOnPublish() {
        let callActive = isPCAgentCallActive || isScreenSharing || hasSession
        desiredCallActive = callActive
        if callActive {
            #if os(iOS)
            notifications.removeMacGoal()
            #endif
            #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
            liveActivity.endAllHomeAgent()
            #endif
        }
        if lastSyncedCallActive != desiredCallActive, callActiveSyncTask == nil {
            let tunnel = connectedTunnel
            callActiveSyncTask = Task { [weak self] in
                defer { self?.callActiveSyncTask = nil }
                while let self, self.lastSyncedCallActive != self.desiredCallActive {
                    let target = self.desiredCallActive
                    let ok = await tunnel.setCallActive(target)
                    if ok {
                        self.lastSyncedCallActive = target
                    } else {
                        break
                    }
                }
            }
        }
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if !callActive {
            pushTokenObserver.pushCurrentIfAvailable()
        }
        if isPCAgentCallActive {
            let reconnectingText = AppStrings.text(
                "callReconnecting",
                defaultValue: "Reconnecting…",
                defaults: defaults ?? .standard
            )
            let goal = reconnect.isStreamReconnecting
                ? reconnectingText
                : (liveActivityText ?? goalText ?? CallLocalization.text(
                    ko: "요청 대기 중", en: "Listening", defaults: defaults
                ))
            let urgency = reconnect.isStreamReconnecting ? .normal : taskStatus.liveActivityUrgency
            liveActivityReconnecting = reconnect.isStreamReconnecting
            if !liveActivity.isActive {
                _ = liveActivity.start(goalText: goal, source: .voiceCall, urgency: urgency)
            } else {
                liveActivity.update(goalText: goal, source: .voiceCall, urgency: urgency)
            }
            return
        }
        if case .live = state, isScreenSharing, canControl {
            let initialGoal = liveActivityText ?? ControlLiveActivityFormatting.defaultGoalText
            let urgency = taskStatus.liveActivityUrgency
            if !liveActivity.isActive {
                liveActivityReconnecting = false
                if let error = liveActivity.start(goalText: initialGoal, urgency: urgency), screenShareDetail == nil {
                    screenShareDetail = error
                }
            } else {
                liveActivityReconnecting = false
                liveActivity.update(goalText: initialGoal, urgency: urgency)
            }
        } else if case .live = state, liveActivityReconnecting {
            liveActivityReconnecting = false
            liveActivity.end(onlyVoiceCall: true)
        } else if case .reconnecting = state {
            liveActivityReconnecting = true
            let reconnectingText = AppStrings.text(
                "callReconnecting",
                defaultValue: "Reconnecting…",
                defaults: defaults ?? .standard
            )
            if liveActivity.isActive {
                liveActivity.update(goalText: reconnectingText, urgency: .normal)
            } else {
                _ = liveActivity.start(goalText: reconnectingText, source: .voiceCall, urgency: .normal)
            }
        } else if !hasSession && !isScreenSharing && !screenSharePending {
            liveActivityReconnecting = false
            liveActivity.end(onlyVoiceCall: true)
        }
        #endif
    }

    func showTransientLiveActivityNotice(_ notice: String) {
        transientNoticeTask?.cancel()
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if isScreenSharing, canControl {
            liveActivity.update(goalText: notice)
        }
        #endif
        let duration = memoryNoticeDuration
        transientNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.transientNoticeTask = nil
            #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
            if self.isScreenSharing, self.canControl {
                self.liveActivity.update(
                    goalText: self.liveActivityText ?? ControlLiveActivityFormatting.defaultGoalText
                )
            }
            #endif
        }
    }

    func stopInkSpeech() {
        spokenInkText = nil
        taskAnnouncementPlaybackDidFinish(finished: false)
        activeBridgeCall?.endSpeaking()
        if !isCallAudioPaused { activeBridgeCall?.unreadResults.removeAll() }
        #if os(iOS)
        inkSpeaker.stop()
        #endif
    }

    nonisolated static func incrementalSpeechText(
        previous: String?, next: String, isSpeaking: Bool
    ) -> (text: String, replace: Bool) {
        guard isSpeaking, let previous, !previous.isEmpty else {
            return (next, true)
        }
        if next == previous { return ("", false) }
        guard next.hasPrefix(previous), next.count > previous.count else {
            return (next, true)
        }
        let suffix = String(next.dropFirst(previous.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else { return ("", false) }
        return (suffix, false)
    }

    func showInk(_ text: String?) async {
        guard let text, !text.isEmpty, let activeConnectionID = connectionID else { return }
        let isTransientFeedback = InstalledAppFeedback.current?.message == text
        #if os(iOS)
        let speaking = inkSpeaker.isSpeaking
        #else
        let speaking = false
        #endif
        let plan = Self.incrementalSpeechText(previous: spokenInkText, next: text, isSpeaking: speaking)
        inkText = text
        spokenInkText = text
        skydiveReplyPending = activeBridgeCall == nil && !isTransientFeedback
        if !coordinator.isForeground, text != lastBackgroundInkNotification {
            lastBackgroundInkNotification = text
            #if os(iOS)
            notifyMessage(text, connectionID: activeConnectionID)
            #else
            _ = activeConnectionID
            #endif
        }
        if isTransientFeedback {
            showTransientLiveActivityNotice(text)
        } else {
            let normalized = ControlLiveActivityFormatting.normalizeGoal(text)
            if !normalized.isEmpty {
                transientNoticeTask?.cancel()
                transientNoticeTask = nil
                liveActivityText = normalized
                #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
                if isScreenSharing, canControl {
                    liveActivity.update(goalText: normalized)
                }
                #endif
            }
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordInk(text)
        #endif
        #if os(iOS)
        if plan.replace {
            inkSpeaker.stop()
            inkSpeaker.speak(plan.text)
        } else if !plan.text.isEmpty {
            inkSpeaker.speak(plan.text)
        }
        #endif
    }

    func clearAnnotations() {
        inkText = nil
        if liveActivityText != goalText {
            liveActivityText = goalText
        }
    }

    func reportTaskFailure(_ reason: String) {
        guard connectionID != nil else { return }
        failCurrentTask(reason: reason, speak: false)
    }

    func updateGoal(_ goal: String) {
        guard connectionID != nil else { return }
        let normalized = ControlLiveActivityFormatting.normalizeGoal(goal)
        guard !normalized.isEmpty else { return }
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        goalText = normalized
        liveActivityText = normalized
        taskStatus.beginTask(goal: normalized)
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if isScreenSharing, canControl {
            liveActivity.update(goalText: normalized, urgency: taskStatus.liveActivityUrgency)
        }
        #endif
    }
}

#if os(iOS)
@MainActor
final class QuestionNotifications: NSObject, UNUserNotificationCenterDelegate {
    enum NotificationRoute: Equatable, Sendable {
        case chat(agentID: String, channelID: String?)
        case catchUp(decisionID: String?)
    }

    private weak var runtime: CallRuntime?
    private var defaults: UserDefaults?
    private let center = UNUserNotificationCenter.current()
    private let category = CallNotificationAction.category
    private let messageCategory = CallNotificationAction.messageCategory
    private var activeMessageIdentifiers = Set<String>()
    private var routeHandler: ((NotificationRoute) -> Void)?
    private var pendingRoute: NotificationRoute?
    var shortcuts: AgentShortcuts?

    func setRouteHandler(_ handler: @escaping (NotificationRoute) -> Void) {
        routeHandler = handler
        if let queued = pendingRoute {
            pendingRoute = nil
            handler(queued)
        }
    }

    func deliverRoute(_ route: NotificationRoute) {
        if let routeHandler {
            routeHandler(route)
        } else {
            pendingRoute = route
        }
    }

    func install(for runtime: CallRuntime, defaults: UserDefaults?) {
        self.runtime = runtime
        self.defaults = defaults
        center.delegate = self
        NotificationCategories.register(categories, droppingRemovedDecisions: true)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(protectedDataWillBecomeUnavailable),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(protectedDataDidBecomeAvailable),
            name: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func protectedDataWillBecomeUnavailable() {
        Task { @MainActor [weak self] in
            await self?.runtime?.screenLocked()
        }
    }

    @objc private func protectedDataDidBecomeAvailable() {
        Task { @MainActor [weak self] in
            self?.runtime?.screenUnlocked()
        }
    }

    private var categories: [UNNotificationCategory] {
        let store = defaults ?? .standard
        let allowAction = UNNotificationAction(
            identifier: CallNotificationAction.allow,
            title: CallLocalization.text(ko: "허용", en: "Allow", defaults: store),
            options: []
        )
        let denyAction = UNNotificationAction(
            identifier: CallNotificationAction.deny,
            title: CallLocalization.text(ko: "허용 안 함", en: "Deny", defaults: store),
            options: []
        )
        let replyAction = UNTextInputNotificationAction(
            identifier: CallNotificationAction.reply,
            title: CallLocalization.text(ko: "답장", en: "Reply", defaults: store),
            options: [],
            textInputButtonTitle: CallLocalization.text(ko: "보내기", en: "Send", defaults: store),
            textInputPlaceholder: CallLocalization.text(ko: "답변 입력", en: "Type a reply", defaults: store)
        )
        let stopMacGoalAction = UNNotificationAction(
            identifier: MacGoalNotification.stopAction,
            title: CallLocalization.text(ko: "멈추기", en: "Stop", defaults: store),
            options: [.destructive]
        )
        return [
            UNNotificationCategory(
                identifier: category,
                actions: [allowAction, denyAction, replyAction],
                intentIdentifiers: [],
                options: []
            ),
            UNNotificationCategory(
                identifier: messageCategory,
                actions: [replyAction],
                intentIdentifiers: [],
                options: []
            ),
            UNNotificationCategory(
                identifier: MacGoalNotification.category,
                actions: [stopMacGoalAction],
                intentIdentifiers: [],
                options: []
            )
        ]
    }

    private func registerCategories() async {
        let categories = categories
        await withCheckedContinuation { continuation in
            NotificationCategories.register(categories) { continuation.resume() }
        }
    }

    func post(_ question: CallRuntime.Question) async throws {
        await registerCategories()
        let content = UNMutableNotificationContent()
        content.body = question.text
        content.categoryIdentifier = category
        try await center.add(.init(identifier: question.id.uuidString, content: content, trigger: nil))
    }

    func postMessage(_ text: String, connectionID: Int) async throws {
        await registerCategories()
        let identifier = "\(messageCategory).\(connectionID)"
        activeMessageIdentifiers.insert(identifier)
        let content = UNMutableNotificationContent()
        content.body = text
        content.categoryIdentifier = messageCategory
        try await center.add(.init(identifier: identifier, content: content, trigger: nil))
    }

    func postNotice(_ text: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Mobile Desk"
        content.body = text
        content.sound = .default
        try await center.add(.init(identifier: "mobileDesk.notice.\(UUID().uuidString)", content: content, trigger: nil))
    }

    func postCellularNotice(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = "Mobile Desk"
        content.body = message
        content.sound = .default
        let request = UNNotificationRequest(identifier: "mobileDesk.cellularControl", content: content, trigger: nil)
        center.add(request)
    }

    func remove(_ id: UUID) {
        center.removePendingNotificationRequests(withIdentifiers: [id.uuidString])
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    func removeMessage(connectionID: Int) {
        let identifier = "\(messageCategory).\(connectionID)"
        activeMessageIdentifiers.remove(identifier)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func removeAllMessages() {
        guard !activeMessageIdentifiers.isEmpty else { return }
        let ids = Array(activeMessageIdentifiers)
        activeMessageIdentifiers.removeAll()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func removeMacGoal() {
        center.removePendingNotificationRequests(withIdentifiers: [MacGoalNotification.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [MacGoalNotification.identifier])
    }

    private final class NotificationCompletion: @unchecked Sendable {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.identifier == MacGoalNotification.identifier {
            if notification.request.content.interruptionLevel == .passive {
                completionHandler([.list])
            } else {
                completionHandler([.banner, .list])
            }
        } else if notification.request.identifier.hasPrefix(ProxyNotificationRequest.identifierPrefix) {
            completionHandler([.banner, .list, .sound])
        } else {
            completionHandler([])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        let categoryID = response.notification.request.content.categoryIdentifier
        let id = UUID(uuidString: response.notification.request.identifier)
        let replyText = (response as? UNTextInputNotificationResponse)?.userText
        let userInfo = response.notification.request.content.userInfo
        let isDecision = userInfo["kind"] as? String == ProxyNotificationRequest.decisionKind
        let decision = ProxyNotificationRequest(decision: response.notification.request.content)
        let agentID = (userInfo["agent_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let channelID = (userInfo["channel_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let turn = ControlActivitySource.homeAgent.stopTarget(turn: userInfo[MacGoalNotification.turn] as? String)
        let completion = NotificationCompletion(completionHandler)
        Task { @MainActor in
            if let decision, action != UNNotificationDefaultActionIdentifier {
                _ = await self.shortcuts?.respond(toAction: action, on: decision)
            } else if categoryID == MacGoalNotification.category && action == MacGoalNotification.stopAction {
                if let runtime = self.runtime {
                    await runtime.stopControlAndMac(turn: turn)
                } else {
                    await TunnelIPC.stopMacControlIfConnected(turn: turn)
                }
            } else if categoryID == CallNotificationAction.messageCategory {
                if action == CallNotificationAction.reply {
                    _ = await self.runtime?.handleNotificationTextReply(questionID: nil, rawText: replyText ?? "")
                }
            } else if action == CallNotificationAction.reply {
                _ = await self.runtime?.handleNotificationTextReply(questionID: id, rawText: replyText ?? "")
            } else if let id, action == CallNotificationAction.allow || action == CallNotificationAction.deny {
                self.runtime?.respond(to: id, allow: action == CallNotificationAction.allow)
            } else if action == UNNotificationDefaultActionIdentifier {
                if isDecision {
                    self.deliverRoute(.catchUp(decisionID: decision?.id))
                } else if let agentID, !agentID.isEmpty {
                    let cleanChannel = channelID?.isEmpty == true ? nil : channelID
                    self.deliverRoute(.chat(agentID: agentID, channelID: cleanChannel))
                }
            }
            completion.finish()
        }
    }
}
#endif
