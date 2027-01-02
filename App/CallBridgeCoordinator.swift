import Foundation
import Observation
#if os(iOS)
import AVFAudio
import Speech
#endif
#if canImport(os)
import os
#endif

struct PendingBridgeConnect: Sendable {
    let agentID: String
    let model: String
    let effort: String
    let audioMode: CallAudioRouteMode
}

struct ActiveEarlyAppOpen {
    let id: UUID
    let cycleID: UUID
    let decision: EarlyAppOpenDecision
    let heard: String
    let prefixWordCount: Int
    let step: ControlStep
    let task: Task<ScreenControlCallLoop.EarlyOpenResult, Never>
}

@MainActor
@Observable
final class ActiveBridgeCallState {
    let connectionID: Int
    enum Backend {
        case pc(any BridgeCallSessionProtocol)
        case screenControl(ScreenControlCallLoop)
    }
    let backend: Backend
    var session: (any BridgeCallSessionProtocol)? {
        if case .pc(let session) = backend { return session }
        return nil
    }
    var screenControl: ScreenControlCallLoop? {
        if case .screenControl(let loop) = backend { return loop }
        return nil
    }
    var screenControlTurn: UUID?
    let audioPolicy: CallAudioPolicy
    var eventTask: Task<Void, Never>?
    var dictationSession: (any DictationBackendSession)?
    var dictationRestartTask: Task<Void, Never>?
    var pendingStopTask: Task<Bool, Never>?
    var installedApps: [InstalledAppEntry] = []
    var installedAppsTask: Task<Void, Never>?
    var earlyOpenRule: EarlyAppOpenRule?
    var earlyOpenSession: EarlyAppOpenSession?
    var earlyOpenWaitTask: Task<Void, Never>?
    var earlyOpenWaitReadyAtMS: Int?
    var earlyOpenPendingPrefixWordCount: Int?
    var earlyOpenStopPrefixWordCount: Int?
    var earlyOpen: ActiveEarlyAppOpen?
    var earlyOpenCycleOrigin: ContinuousClock.Instant?
    var earlyOpenEnabled = true
    #if MOBILE_DESK_DEVICE_CHECK
    var isDeviceCheckReplayCycle = false
    #endif
    var dictationCycleID: UUID?
    var partialStopInCycle: String?
    var hasActiveTurn = false
    var isSpeaking = false
    var isAnnouncingTask = false
    var currentPlaybackText: String?
    var cycleSpokenText: String?
    var consecutiveDictationFailures = 0
    var dictationStoppedByError = false
    var spokenAckTurns = Set<String>()
    var spokenSteerTurns = Set<String>()
    var spokenInterimTurns = Set<String>()
    var heardSpeechInCycle = false
    var audioPause: UUID?
    var unreadResults: [String] = []
    var heldResults: [String] = []
    var awaitingAnswer = false
    var utterancesInFlight = 0
    var turnBeforeUtterances: (active: Bool, awaitingAnswer: Bool)?
    var agentWorking = false

    init(
        connectionID: Int,
        backend: Backend,
        audioPolicy: CallAudioPolicy
    ) {
        self.connectionID = connectionID
        self.backend = backend
        self.audioPolicy = audioPolicy
    }

    var isReplying: Bool {
        isSpeaking && !isAnnouncingTask
    }

    var canInterceptStop: Bool {
        hasActiveTurn || isReplying || earlyOpen != nil || earlyOpenWaitTask != nil
    }

    func beginSpeaking(_ text: String, replace: Bool) {
        isSpeaking = true
        isAnnouncingTask = false
        if replace || currentPlaybackText == nil {
            currentPlaybackText = text
        } else if let existing = currentPlaybackText {
            currentPlaybackText = "\(existing) \(text)"
        }
        if let existing = cycleSpokenText {
            cycleSpokenText = "\(existing) \(text)"
        } else {
            cycleSpokenText = text
        }
    }

    func endSpeaking() {
        isSpeaking = false
        isAnnouncingTask = false
        currentPlaybackText = nil
    }

    func prepareCycleEchoFilter() {
        cycleSpokenText = isSpeaking ? currentPlaybackText : nil
    }
}

extension CallRuntime {
    #if canImport(os)
    private static let bridgeLogger = Logger(subsystem: "org.example.MobileDesk", category: "CallBridge")
    #endif

    static func makeBridgeProbe(client: BridgeClient = .shared) -> @Sendable (Bool) async -> CallPCBridgeStatus {
        { force in
            do {
                let agents = try await client.loadSharedAgents(force: force, retryOnServiceUnavailable: false)
                return .reachable(agents: agents)
            } catch {
                return .unreachable
            }
        }
    }

    func requestOpenCallAISelector() {
        incrementCallAISelectorNonce()
    }

    func updateCallAISelection(_ next: CallAISelection) {
        setCallAISelection(next)
        CallAISelectionStore.save(next, to: defaults)
        if next.unknownBackendRawValue == nil && next.backend == .chatgptDirect {
            if setupNotice == CallIntentError.pcBridgeUnreachable.message ||
               setupNotice == CallIntentError.pcAgentNotSelected.message {
                setupNotice = nil
            }
        }
    }

    func switchToChatGPTDirect() {
        var next = callAISelection
        next.backend = .chatgptDirect
        next.unknownBackendRawValue = nil
        updateCallAISelection(next)
    }

    func setPCBridgeStatus(_ status: CallPCBridgeStatus) {
        applyPCBridgeStatus(status)
    }

    func refreshPCBridgeStatus(force: Bool = true) async {
        guard let pcBridgeProbe else { return }
        let previous = pcBridgeStatus
        if !previous.isReachable {
            applyPCBridgeStatus(.checking)
        }
        let next = await pcBridgeProbe(force)
        if Task.isCancelled {
            if pcBridgeStatus == .checking {
                applyPCBridgeStatus(previous)
            }
            return
        }
        setPCBridgeStatus(next)
    }

    func refreshPCBridgeStatusIfNeeded() async {
        #if DEBUG
        if modelSheetDemoActive { return }
        #endif
        await refreshPCBridgeStatus(force: false)
    }

    #if DEBUG
    func applyModelSheetDemo(_ mode: CallAISelectorDemoMode) {
        modelSheetDemoActive = true
        switch mode {
        case .chatgpt:
            setPCBridgeStatus(.reachable(agents: CallAISelectorDemoMode.demoAgents))
            setCallAISelection(CallAISelection(
                backend: .chatgptDirect,
                pcAgentID: "alpha",
                pcModel: CallPCModelPreset.sonnetLow.modelID,
                pcEffort: CallPCModelPreset.sonnetLow.effort
            ))
        case .pcReachable:
            setPCBridgeStatus(.reachable(agents: CallAISelectorDemoMode.demoAgents))
            setCallAISelection(CallAISelection(
                backend: .pcAgent,
                pcAgentID: "alpha",
                pcModel: CallPCModelPreset.sonnetLow.modelID,
                pcEffort: CallPCModelPreset.sonnetLow.effort
            ))
        case .pcUnreachable:
            setPCBridgeStatus(.unreachable)
            setCallAISelection(CallAISelection(
                backend: .pcAgent,
                pcAgentID: "alpha",
                pcModel: CallPCModelPreset.sonnetLow.modelID,
                pcEffort: CallPCModelPreset.sonnetLow.effort
            ))
        }
        requestOpenCallAISelector()
    }
    #endif

    func bridgeSpeechPlaybackDidFinish(finished: Bool = true) {
        #if os(iOS)
        if inkSpeaker.isSpeaking { return }
        #endif
        activeBridgeCall?.endSpeaking()
        if finished, let active = activeBridgeCall, !active.unreadResults.isEmpty {
            active.unreadResults.removeFirst()
            speakNextBridgeResult(active)
            if active.isSpeaking { return }
        }
        if !taskStatus.pendingAnnouncements.isEmpty {
            flushTaskAnnouncementsIfReady()
        }
    }

    func startPCAgentCall(
        agentID: String,
        model: String,
        effort: String,
        audioMode: CallAudioRouteMode = .a2dpMediaCoexistence,
        canInteract: @MainActor () -> Bool = { true }
    ) async throws {
        guard !screenSharePending, !connecting, !changingAccount, !stopping, !hasSession, canInteract() else {
            throw Failure.busy
        }
        let id = beginBridgeDial()
        endedForInactivityFlag(false)
        screenShareError = nil
        notificationReplyNotice = nil
        setupNotice = nil
        failedBridgeUtterance = nil
        failedBridgeUtteranceOriginID = nil
        let previousInjectedMemories = injectedMemories
        let previousInjectedMemoryState = injectedMemoryState
        taskStatus.resetCard()
        injectedMemories = []
        injectedMemoryState = .loading
        defer {
            pendingBridgeConnect = nil
            endBridgeDial(id: id)
            publish()
        }

        let resolved: (profile: CallProfile, memories: [CallInstructionAssembler.MemoryNote], packet: CallInstructionPacket, memoryFetchFailed: Bool)
        do {
            resolved = try await resolveBridgeCallContext(dialID: id, canInteract: canInteract)
        } catch {
            injectedMemories = hasSession ? previousInjectedMemories : []
            injectedMemoryState = hasSession ? previousInjectedMemoryState : .idle
            throw error
        }

        guard await microphone() else {
            injectedMemories = []
            injectedMemoryState = .idle
            throw Failure.microphoneDenied
        }
        guard isCurrentBridgeDial(id), canInteract(), !Task.isCancelled else {
            injectedMemories = []
            injectedMemoryState = .idle
            throw CancellationError()
        }

        setActiveAudioModeForBridge(audioMode)
        pendingBridgeConnect = PendingBridgeConnect(
            agentID: agentID,
            model: model,
            effort: effort,
            audioMode: audioMode
        )

        do {
            try await coordinator.startCall(
                route: .agentDesk,
                baseRules: Self.baseRules,
                profile: resolved.profile,
                memories: resolved.memories
            )
        } catch {
            injectedMemories = []
            injectedMemoryState = .idle
            throw error
        }

        let approvedInitial = resolved.memories.filter(\.approved)
        clearKnownMemories()
        recordKnownMemories(resolved.memories)
        if resolved.memoryFetchFailed {
            injectedMemories = []
            injectedMemoryState = .failed
        } else {
            injectedMemories = approvedInitial
            injectedMemoryState = .loaded(approvedInitial.count)
        }

        let initialGoal = CallLocalization.text(ko: "요청 대기 중", en: "Listening", defaults: defaults)
        goalText = initialGoal
        liveActivityText = initialGoal
        publish()

        if let active = activeBridgeCall {
            await beginBridgeDictationIfPermitted(for: active)
        }
    }

    func pauseBridgeAudio(_ active: ActiveBridgeCallState) {
        active.audioPause = UUID()
        cancelPendingEarlyOpenWait(active)
        stopBridgeDictation(active)
        active.heardSpeechInCycle = false
        stopInkSpeech()
        announceHeldResults(active)
    }

    @discardableResult
    func resumeBridgeAudio() async -> Bool {
        guard let active = activeBridgeCall, let pause = active.audioPause else { return false }
        do {
            try await bridgeAudioActivator?.activate(policy: active.audioPolicy)
        } catch {
            return false
        }
        guard activeBridgeCall === active else {
            if coordinator.connectionID == nil { await bridgeAudioActivator?.deactivate(policy: active.audioPolicy) }
            return false
        }
        guard active.audioPause == pause else { return active.audioPause == nil }
        active.audioPause = nil
        if active.consecutiveDictationFailures > 0 {
            active.consecutiveDictationFailures = 0
            active.dictationStoppedByError = false
        }
        speakNextBridgeResult(active)
        if !active.dictationStoppedByError { await beginBridgeDictationIfPermitted(for: active) }
        flushTaskAnnouncementsIfReady()
        return true
    }

    private func stopBridgeDictation(_ active: ActiveBridgeCallState) {
        active.dictationRestartTask?.cancel()
        active.dictationRestartTask = nil
        active.dictationCycleID = nil
        active.dictationSession?.cancel()
        active.dictationSession = nil
    }

    func connectScreenControl(request: CallStartRequest, connectionID id: Int) async throws {
        guard let screenControlModel, request.computerVideoSize != nil, isScreenSharing,
              let audioMode = activeAudioMode else { throw Failure.unavailable }
        let policy = CallAudioPolicy(routeMode: audioMode)
        try await bridgeAudioActivator?.activate(policy: policy)
        guard coordinator.connectionID == id, !Task.isCancelled else {
            await bridgeAudioActivator?.deactivate(policy: policy)
            throw CancellationError()
        }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let onTurn: (@Sendable (ScreenControlStepLog) async -> Void)? = { @MainActor [weak self] log in
            guard let self else { return }
            self.diagnostics.screenControlStatus = "step \(log.step)"
            self.diagnostics.screenControlSteps.append(log.line)
        }
        let onFinish: (@Sendable (String, Int, Int) async -> Void)? = { @MainActor [weak self] outcome, turns, totalMs in
            guard let self else { return }
            self.diagnostics.screenControlStatus = "\(outcome) (\(turns) steps, \(totalMs)ms)"
            self.diagnostics.screenControlTotalMs = totalMs
            if outcome.hasPrefix("error:") {
                self.diagnostics.screenControlError = outcome
            }
        }
        #else
        let onTurn: (@Sendable (ScreenControlStepLog) async -> Void)? = nil
        let onFinish: (@Sendable (String, Int, Int) async -> Void)? = nil
        #endif
        let hooks = ScreenControlCallLoop.Hooks(capture: { @MainActor [weak self] action in
            guard let self, self.connectionID == id, self.canControl, self.isScreenSharing,
                  let session = self.screenShareSession else { throw ScreenShareError.captureFailed }
            let shot = try await session.snapshot(after: action) { await self.frontApp() }
            guard self.connectionID == id, self.canControl, self.screenShareSession === session else { throw CancellationError() }
            return ScreenControlFrame(format: .jpeg, bytes: shot.bytes, layout: shot.info.layout,
                                      look: shot.look, settled: shot.settled)
        }, look: { @MainActor [weak self] in
            guard let self else { return .init(front: .init(pid: nil, isMobileDesk: false), picture: nil) }
            guard let session = self.screenShareSession else { return .init(front: await self.frontApp(), picture: nil) }
            return await session.look { await self.frontApp() }
        }, dispatch: { @MainActor [weak self] step in
            guard let self, self.connectionID == id, self.isScreenSharing, !Task.isCancelled else {
                throw ScreenControlError.notSent("screen sharing is not on")
            }
            #if MOBILE_DESK_DEVICE_CHECK
            let isOpenAppStep: Bool
            if case .openApp = step { isOpenAppStep = true } else { isOpenAppStep = false }
            if !isOpenAppStep {
                self.earlyAppOpenProbe?.recordNextActionStarted(at: .now)
                if let line = self.earlyAppOpenProbe?.line { self.earlyAppOpenDiagnosticLine = line }
            }
            #endif
            let result = await self.execute(step)
            if case .blocked(let reason, let report) = result, reason != .textUnconfirmed, report.effect == .notChecked {
                throw ScreenControlError.notSent(ControlImageProblem(detail: report.lastDelivery?.detail)?.modelReason
                    ?? "device control was not available (\(reason))")
            }
            let delivered = try result.deliveredToScreen()
            #if MOBILE_DESK_DEVICE_CHECK
            if delivered && isOpenAppStep {
                self.earlyAppOpenProbe?.recordOpenFinished(at: .now)
                if let line = self.earlyAppOpenProbe?.line { self.earlyAppOpenDiagnosticLine = line }
            }
            #endif
            return delivered
        }, speak: { @MainActor [weak self] text in
            guard let self, self.connectionID == id, !Task.isCancelled else { return }
            self.inkText = text
            self.speakBridgeText(text, replace: true)
        }, goal: { @MainActor [weak self] text in
            let goal = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard let self, self.connectionID == id, !Task.isCancelled,
                  !CallInstructionAssembler.containsSensitiveData(text),
                  !CallInstructionAssembler.containsSensitiveData(goal) else { return }
            self.updateGoal(goal)
        }, act: { @MainActor [weak self] request in
            await self?.runAction(request, callID: id) ?? .init(succeeded: false, lines: [])
        }, hardStop: {}, teardown: {}, onTurn: onTurn, onFinish: onFinish, onAsk: { @MainActor [weak self] question in
            guard let self, self.connectionID == id, !Task.isCancelled else { return }
            self.taskStatus.requestAnswer(question: question)
            self.syncLiveActivityOnPublish()
        }, onFail: { @MainActor [weak self] reason in
            guard let self, self.connectionID == id, !Task.isCancelled else { return }
            self.failCurrentTask(reason: reason, speak: false)
        })
        let loop = ScreenControlCallLoop(model: screenControlModel, instructions: request.packet.instructions,
                                         context: screenControlContext, hooks: hooks)
        screenControlContext = .init()
        let active = ActiveBridgeCallState(connectionID: id, backend: .screenControl(loop), audioPolicy: policy)
        activeBridgeCall = active
        sessionStartedConnectionID = id
        preloadInstalledAppsIfNeeded(for: active)
        await flushPendingMemories(connectionID: id)
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        scheduleAutoPromptIfNeeded(connectionID: id)
        #endif
    }

    private func frontApp() async -> FrontApp {
        let pid = await liveDriver?.frontAppPID()
        return .init(pid: pid, isMobileDesk: coordinator.isForeground)
    }

    func connectPCAgentBridge(request: CallStartRequest, connectionID: Int) async throws {
        guard let connect = pendingBridgeConnect else {
            throw Failure.pcAgentNotSelected
        }
        let policy = CallAudioPolicy(routeMode: connect.audioMode)
        if let bridgeAudioActivator {
            do {
                try await bridgeAudioActivator.activate(policy: policy)
                #if os(iOS) && canImport(AVFAudio)
                try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
                #endif
            } catch {
                throw Failure.unavailable
            }
        }

        let session = bridgeCallSessionFactory()
        do {
            _ = try await session.start(
                agentID: connect.agentID,
                controlAddresses: await connectedTunnel.controlAddresses(),
                callInstructionPacket: request.packet.instructions,
                model: connect.model,
                effort: connect.effort
            )
        } catch let bridgeError as BridgeError {
            await bridgeAudioActivator?.deactivate(policy: policy)
            switch bridgeError {
            case .notPaired, .unauthorized, .timedOut, .unreachable, .serviceUnavailable, .unavailable:
                applyPCBridgeStatus(.unreachable)
                throw Failure.pcBridgeUnreachable
            case .notFound, .forbidden:
                throw Failure.pcAgentNotSelected
            case .invalidInput, .conflict, .rateLimited, .ownerSessionRequired, .invalidResponse,
                 .storageFailed, .invalidURL, .pairingPending, .payloadTooLarge, .serverRejected,
                 .sendFailed, .deliveryUnknown:
                throw Failure.unavailable
            }
        } catch is CancellationError {
            await bridgeAudioActivator?.deactivate(policy: policy)
            throw CancellationError()
        } catch is URLError {
            await bridgeAudioActivator?.deactivate(policy: policy)
            applyPCBridgeStatus(.unreachable)
            throw Failure.pcBridgeUnreachable
        } catch {
            await bridgeAudioActivator?.deactivate(policy: policy)
            throw Failure.unavailable
        }

        guard coordinator.connectionID == connectionID, !Task.isCancelled else {
            await bridgeAudioActivator?.deactivate(policy: policy)
            _ = await session.close()
            throw CancellationError()
        }

        let active = ActiveBridgeCallState(
            connectionID: connectionID,
            backend: .pc(session),
            audioPolicy: policy
        )
        activeBridgeCall = active
        await session.setStreamStateHandler { [weak self, weak active] reconnecting in
            Task { @MainActor [weak self, weak active] in
                guard let self, let active, self.activeBridgeCall === active else { return }
                guard self.reconnect.setStreamReconnecting(reconnecting) else { return }
                self.publish()
            }
        }

        let stream = await session.events()
        active.eventTask = Task { @MainActor [weak self, weak active] in
            for await event in stream {
                guard let self, let active, self.activeBridgeCall === active else { break }
                await self.handleBridgeCallEvent(event, active: active)
            }
            guard let self, let active, self.activeBridgeCall === active else { return }
            await self.endPCAgentCallFromRemote(connectionID: active.connectionID, reason: nil)
        }
    }

    func teardownActiveBridgeCall(_ active: ActiveBridgeCallState, suppressDeleteNotice: Bool = false) async {
        if activeBridgeCall === active {
            activeBridgeCall = nil
            _ = reconnect.setStreamReconnecting(false)
        }
        stopBridgeDictation(active)
        cancelPendingEarlyOpenWait(active)
        active.installedAppsTask?.cancel()
        active.installedAppsTask = nil
        let earlyTask = active.earlyOpen?.task
        active.earlyOpen = nil
        earlyTask?.cancel()
        active.pendingStopTask?.cancel()
        active.pendingStopTask = nil
        active.eventTask?.cancel()
        active.eventTask = nil
        stopInkSpeech()
        failedBridgeUtterance = nil
        failedBridgeUtteranceOriginID = nil
        if let loop = active.screenControl { screenControlContext = await loop.close() }
        await bridgeAudioActivator?.deactivate(policy: active.audioPolicy)
        let deleteError = await active.session?.close()
        if let deleteError {
            #if canImport(os)
            Self.bridgeLogger.error("PC agent call DELETE failed: \(String(describing: deleteError), privacy: .public)")
            #endif
            if !suppressDeleteNotice {
                setupNotice = CallLocalization.text(
                    ko: "통화는 끝났지만 Mac 쪽 정리를 확인하지 못했습니다.",
                    en: "The call ended, but cleanup on your Mac could not be confirmed.",
                    defaults: defaults
                )
            }
        }
    }

    func beginBridgeDictationIfPermitted(for active: ActiveBridgeCallState) async {
        guard activeBridgeCall === active, let backend = dictationBackend else { return }
        if backend.requiresLegacySpeechPermission {
            let granted = await requestBridgeSpeechPermission()
            guard activeBridgeCall === active else { return }
            if !granted {
                active.dictationStoppedByError = true
                let notice = CallLocalization.text(
                    ko: "음성 인식 권한이 필요합니다. 설정에서 음성 인식을 허용하거나 아래 입력창에 글로 보내세요.",
                    en: "Speech recognition permission is required. Allow Speech Recognition in Settings or type a message below.",
                    defaults: defaults
                )
                surfaceBridgeErrorNotice(notice, speak: true)
                return
            }
        }
        startBridgeDictationCycle(for: active)
    }

    @discardableResult
    func sendPCAgentUtterance(_ rawText: String, originID explicitOriginID: String? = nil) async -> Bool {
        guard let active = activeBridgeCall else { return false }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return false }

        if let loop = active.screenControl {
            if BridgeCallStopDetector.isStopUtterance(trimmed)
                || active.earlyOpenRule?.isStopAfterAppOpen(trimmed) == true {
                return await stopPCAgentCurrentTurn()
            }
            if let pending = active.pendingStopTask { _ = await pending.value }
            let isAcknowledgement = await loop.isAcknowledgementDuringWork(trimmed)
            guard activeBridgeCall === active else { return false }
            if isAcknowledgement { return true }
            stopInkSpeech()
            cancelPendingEarlyOpenWait(active)
            let early = takeEarlyOpen(from: active)
            if early == nil {
                coordinator.cancelCurrentControl()
            }
            if taskStatus.card?.state == .needsAnswer {
                taskStatus.clearAnswerRequest()
                syncLiveActivityOnPublish()
            }
            let id = UUID()
            active.screenControlTurn = id
            active.hasActiveTurn = true
            let (delivery, outcome) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
            Task {
                outcome.yield(await runScreenControlTurn(trimmed, early: early, id: id, loop: loop, active: active) { outcome.yield(true) })
                outcome.finish()
            }
            for await sent in delivery { return sent }
            return false
        }
        guard let session = active.session else { return false }
        if active.canInterceptStop && BridgeCallStopDetector.isStopUtterance(trimmed) {
            return await stopPCAgentCurrentTurn(spoken: trimmed)
        }

        if let pendingStop = active.pendingStopTask {
            _ = await pendingStop.value
            guard activeBridgeCall === active else { return false }
        }

        if active.audioPause == nil { active.unreadResults.removeAll() }
        let originID = explicitOriginID ?? UUID().uuidString
        if active.utterancesInFlight == 0 {
            active.turnBeforeUtterances = (active.hasActiveTurn, active.awaitingAnswer)
        }
        active.utterancesInFlight += 1
        defer { active.utterancesInFlight -= 1 }
        active.hasActiveTurn = true
        active.awaitingAnswer = true
        do {
            let receipt = try await session.sendUtterance(trimmed, originID: originID)
            guard activeBridgeCall === active else { return false }
            active.turnBeforeUtterances = nil
            failedBridgeUtterance = nil
            failedBridgeUtteranceOriginID = nil
            if receipt.stopped { return true }
            if let ackText = receipt.ackText?.trimmingCharacters(in: .whitespacesAndNewlines), !ackText.isEmpty {
                let keys = turnDedupKeys(turnID: receipt.turnID, originID: receipt.originID)
                if !keys.contains(where: { active.spokenSteerTurns.contains($0) }) {
                    active.spokenSteerTurns.formUnion(keys)
                    active.spokenAckTurns.formUnion(keys)
                    inkText = ackText
                    speakBridgeText(ackText, replace: true)
                }
            }
            return true
        } catch {
            guard activeBridgeCall === active else { return false }
            if active.utterancesInFlight == 1, let previous = active.turnBeforeUtterances {
                active.hasActiveTurn = previous.active
                active.awaitingAnswer = previous.awaitingAnswer
            }
            failedBridgeUtterance = trimmed
            failedBridgeUtteranceOriginID = originID
            let notice = CallLocalization.text(
                ko: "요청을 보내지 못했습니다. 다시 말하거나 다시 보내기를 누르세요.",
                en: "Could not send your request. Say it again or tap Retry.",
                defaults: defaults
            )
            surfaceBridgeErrorNotice(notice, speak: false)
            announceBridgeResult(notice, active: active)
            announceHeldResults(active)
            return false
        }
    }

    private func runScreenControlTurn(
        _ text: String, early: ScreenControlCallLoop.EarlyOpen?, id: UUID, loop: ScreenControlCallLoop, active: ActiveBridgeCallState,
        onSent: @escaping @Sendable () -> Void
    ) async -> Bool {
        let token = idleMonitor.markAwaitingResponse(connectionID: active.connectionID)
        defer {
            if active.screenControlTurn == id { active.hasActiveTurn = false }
            idleMonitor.turnCompleted(connectionID: active.connectionID, token: token)
        }
        do {
            try await loop.receive(.final(text), early: early, onSent: onSent)
            if activeBridgeCall === active && active.screenControlTurn == id && taskStatus.card?.state == .inProgress {
                taskStatus.markDone()
                syncLiveActivityOnPublish()
            }
            return activeBridgeCall === active
        } catch {
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            diagnostics.screenControlError = "\(error)"
            #endif
            guard activeBridgeCall === active else { return false }
            guard active.screenControlTurn == id else { return true }
            if error is CancellationError { return false }
            if error is URLError {
                await connectionFailed(connectionID: active.connectionID)
                return false
            }
            let message: (String, String)
            switch error {
            case ScreenControlError.rateLimited(_, true):
                message = ("ChatGPT 사용 한도에 도달했어요. 나중에 다시 시도해 주세요.", "ChatGPT usage limit reached. Try again later.")
            case ScreenControlError.rateLimited(_, false), ScreenControlError.http(429):
                message = ("요청이 너무 많아요. 잠시 후 다시 시도해 주세요.", "Too many requests. Try again shortly.")
            case ScreenControlError.usageUnavailable, ScreenControlError.http(503):
                message = ("지금은 ChatGPT를 사용할 수 없어요. 잠시 후 다시 시도해 주세요.", "ChatGPT is unavailable. Try again later.")
            case ScreenControlError.unauthorized:
                screenControlSignedIn = false
                message = ("통화를 끝내고 ChatGPT에 다시 로그인해 주세요.", "End the call and sign in to ChatGPT again.")
            default:
                message = ("요청을 처리하지 못했어요. 다시 말씀해 주세요.", "I couldn't complete the request. Please try again.")
            }
            let localized = CallLocalization.text(ko: message.0, en: message.1, defaults: defaults)
            failCurrentTask(reason: localized, speak: false)
            surfaceBridgeErrorNotice(localized, speak: true)
            return false
        }
    }

    @discardableResult
    func retryFailedPCAgentUtterance() async -> Bool {
        guard let text = failedBridgeUtterance else { return false }
        let originID = failedBridgeUtteranceOriginID
        return await sendPCAgentUtterance(text, originID: originID)
    }

    @discardableResult
    func stopPCAgentCurrentTurn(spoken: String? = nil) async -> Bool {
        guard let active = activeBridgeCall else { return false }
        stopInkSpeech()
        if let loop = active.screenControl {
            cancelPendingEarlyOpenWait(active)
            let earlyTask = active.earlyOpen?.task
            active.earlyOpen = nil
            earlyTask?.cancel()
            active.screenControlTurn = nil
            active.hasActiveTurn = false
            coordinator.cancelCurrentControl()
            await loop.stop(clearContext: true)
            if activeBridgeCall === active {
                taskStatus.markStopped()
                let stoppedLabel = CallLocalization.text(ko: "중지됨", en: "Stopped", defaults: defaults)
                goalText = stoppedLabel
                liveActivityText = stoppedLabel
                syncLiveActivityOnPublish()
            }
            return true
        }
        guard let session = active.session else { return false }
        defer { announceHeldResults(active) }
        for attempt in 0..<2 {
            do {
                try await session.stopCurrentTurn(spoken: spoken)
                guard activeBridgeCall === active, !active.agentWorking else { return true }
                active.hasActiveTurn = false
                taskStatus.markStopped()
                updateBridgeGoal(CallLocalization.text(ko: "중지됨", en: "Stopped", defaults: defaults))
                return true
            } catch {
                if attempt == 0, activeBridgeCall === active, !Task.isCancelled {
                    continue
                }
            }
        }
        guard activeBridgeCall === active else { return false }
        let notice = CallLocalization.text(
            ko: "중지 요청을 보내지 못했습니다. 다시 시도하세요.",
            en: "Could not send the stop request. Please try again.",
            defaults: defaults
        )
        surfaceBridgeErrorNotice(notice, speak: false)
        announceBridgeResult(notice, active: active)
        return false
    }

    private func endPCAgentCallFromRemote(connectionID: Int, reason: String?) async {
        guard let active = activeBridgeCall, active.connectionID == connectionID else { return }
        if reason == "server_shutdown" || reason == "grant_revoked" {
            applyPCBridgeStatus(.unreachable)
        }
        let notice: String
        switch reason {
        case "revocation_check_timeout":
            notice = revocationTimeoutNotice
        case "server_shutdown":
            notice = CallLocalization.text(
                ko: "Mac 브리지가 꺼져 통화가 끝났습니다.",
                en: "The call ended because the Mac bridge stopped.",
                defaults: defaults
            )
        case "grant_revoked":
            notice = CallLocalization.text(
                ko: "기기 연결 권한이 해제되어 통화가 끝났습니다.",
                en: "The call ended because device access was revoked.",
                defaults: defaults
            )
        default:
            notice = CallLocalization.text(
                ko: "Mac과의 통화 연결이 끊겨 통화를 끝냈습니다.",
                en: "The call ended because the connection to your Mac closed.",
                defaults: defaults
            )
        }
        await coordinator.remoteEnded(connectionID: connectionID)
        publish()
        setupNotice = notice
        inkText = notice
        spokenInkText = notice
        onBridgeSpeak?(notice)
        #if os(iOS)
        inkSpeaker.speak(notice, useCallAudio: false)
        #endif
    }

    private func handleBridgeCallEvent(_ event: BridgeCallEvent, active: ActiveBridgeCallState) async {
        switch event {
        case .ack(_, let turnID, let originID, let text):
            active.hasActiveTurn = true
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let keys = turnDedupKeys(turnID: turnID, originID: originID)
            if !keys.contains(where: { active.spokenAckTurns.contains($0) }) {
                active.spokenAckTurns.formUnion(keys)
                inkText = trimmed
                speakBridgeText(trimmed, replace: false)
            }
        case .interim(_, let turnID, let originID):
            guard active.hasActiveTurn, !active.heardSpeechInCycle else { return }
            let keys = turnDedupKeys(turnID: turnID, originID: originID)
            guard active.spokenInterimTurns.isDisjoint(with: keys) else { return }
            active.spokenInterimTurns.formUnion(keys)
            speakBridgeText(CallLocalization.text(
                ko: "잠시만요, 처리하고 있어요.",
                en: "One moment, I’m working on it.",
                defaults: defaults
            ), replace: false)
        case .goal(_, let turnID, let originID, let text):
            active.hasActiveTurn = true
            if turnID == nil && originID == nil { active.agentWorking = true }
            taskStatus.beginTask(goal: text)
            updateBridgeGoal(text)
        case .steered(_, let turnID, let originID, _, let ackText):
            active.hasActiveTurn = true
            let trimmed = ackText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let keys = turnDedupKeys(turnID: turnID, originID: originID)
            if !keys.contains(where: { active.spokenSteerTurns.contains($0) }) {
                active.spokenSteerTurns.formUnion(keys)
                active.spokenAckTurns.formUnion(keys)
                inkText = trimmed
                speakBridgeText(trimmed, replace: true)
            }
        case .answer(_, let turnID, let originID, let text, _, _):
            let unprompted = turnID == nil && originID == nil
            active.agentWorking = false
            if !unprompted { active.awaitingAnswer = false }
            if !active.awaitingAnswer {
                active.hasActiveTurn = false
                taskStatus.markDone()
                syncLiveActivityOnPublish()
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                inkText = trimmed
                if unprompted && active.heardSpeechInCycle {
                    active.heldResults.append(trimmed)
                } else {
                    announceBridgeResult(trimmed, active: active)
                }
            }
            announceHeldResults(active)
        case .action(_, _, _, let actionID, let name, let value):
            runBridgeAction(actionID, name: name, value: value, active: active)
        case .stopped(_, _, _, let reason, _):
            active.hasActiveTurn = false
            active.awaitingAnswer = false
            active.agentWorking = false
            stopInkSpeech()
            if let reason, BridgeCallSession.terminalStopReasons.contains(reason) {
                markCurrentTaskUnknownIfInProgress()
                await endPCAgentCallFromRemote(connectionID: active.connectionID, reason: reason)
            } else {
                taskStatus.markStopped()
                updateBridgeGoal(CallLocalization.text(ko: "중지됨", en: "Stopped", defaults: defaults))
                announceHeldResults(active)
            }
        case .error(_, _, _, let message):
            active.hasActiveTurn = false
            active.awaitingAnswer = false
            active.agentWorking = false
            let display = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let notice: String
            if display.isEmpty {
                notice = CallLocalization.text(
                    ko: "PC 에이전트에서 오류가 생겼습니다.",
                    en: "The PC agent encountered an error.",
                    defaults: defaults
                )
            } else {
                notice = CallLocalization.text(
                    ko: "PC 에이전트 오류: \(display)",
                    en: "PC agent error: \(display)",
                    defaults: defaults
                )
            }
            failCurrentTask(reason: display.isEmpty ? notice : display, speak: false)
            surfaceBridgeErrorNotice(notice, speak: false)
            announceBridgeResult(notice, active: active)
            announceHeldResults(active)
        }
    }

    private func runBridgeAction(_ actionID: String, name: String, value: String, active: ActiveBridgeCallState) {
        let request = CallActionRequest(name: name, markerValue: value)
        let callID = active.connectionID
        Task {
            let result: CallActionResult
            if let request {
                result = await runAction(request, callID: callID)
            } else {
                result = .init(succeeded: false, lines: [
                    AppStrings.text("callActionInvalid", defaultValue: "요청 형식이 맞지 않아 실행하지 못했습니다.")
                ])
            }
            guard request?.action.waits != false else { return }
            await active.session?.finishAction(actionID, result: result)
        }
    }

    private func surfaceBridgeErrorNotice(_ notice: String, speak: Bool) {
        setupNotice = notice
        inkText = notice
        if speak {
            speakBridgeText(notice, replace: true)
        }
    }

    private func updateBridgeGoal(_ raw: String) {
        let normalized = ControlLiveActivityFormatting.normalizeGoal(raw)
        guard !normalized.isEmpty else { return }
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        goalText = normalized
        liveActivityText = normalized
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        if liveActivity.isActive {
            liveActivity.update(goalText: normalized, source: .voiceCall)
        } else {
            _ = liveActivity.start(goalText: normalized, source: .voiceCall)
        }
        #endif
    }

    private func announceBridgeResult(_ text: String, active: ActiveBridgeCallState) {
        active.unreadResults.append(text)
        if active.unreadResults.count == 1 || !active.isSpeaking { speakNextBridgeResult(active) }
    }

    private func announceHeldResults(_ active: ActiveBridgeCallState) {
        guard activeBridgeCall === active, !active.heardSpeechInCycle, !active.awaitingAnswer else { return }
        let held = active.heldResults
        active.heldResults.removeAll()
        held.forEach { announceBridgeResult($0, active: active) }
    }

    private func speakNextBridgeResult(_ active: ActiveBridgeCallState) {
        guard active.audioPause == nil, let text = active.unreadResults.first else { return }
        inkText = text
        speakBridgeText(text, replace: true)
    }

    func speakBridgeText(_ text: String, replace: Bool) {
        guard !isCallAudioPaused else { return }
        spokenInkText = text
        activeBridgeCall?.beginSpeaking(text, replace: replace)
        onBridgeSpeak?(text)
        #if os(iOS)
        if replace {
            inkSpeaker.stop()
        }
        inkSpeaker.speak(text)
        #else
        _ = replace
        #endif
    }

    private func shouldAcceptBridgeTranscript(_ text: String, active: ActiveBridgeCallState) -> Bool {
        #if MOBILE_DESK_DEVICE_CHECK
        guard active.isDeviceCheckReplayCycle else { return false }
        #endif
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let playback = active.cycleSpokenText ?? active.currentPlaybackText
        guard let playback, !playback.isEmpty else {
            return true
        }
        let decision = EchoBargeInFilter(playback: playback).classify(trimmed)
        switch decision {
        case .echo:
            return false
        case .noise:
            return !active.isSpeaking
        case .bargeIn, .speech:
            return true
        }
    }

    private func requestBridgeSpeechPermission() async -> Bool {
        if let bridgeSpeechPermission {
            return await bridgeSpeechPermission()
        }
        #if os(iOS)
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { return true }
        if current == .denied || current == .restricted { return false }
        let resolved = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status)
            }
        }
        return resolved == .authorized
        #else
        return true
        #endif
    }

    private func turnDedupKeys(turnID: String?, originID: String?) -> [String] {
        var keys: [String] = []
        if let turnID, !turnID.isEmpty { keys.append("t:\(turnID)") }
        if let originID, !originID.isEmpty { keys.append("o:\(originID)") }
        if keys.isEmpty { keys.append("anon:\(UUID().uuidString)") }
        return keys
    }

    private func resolvedBridgeDictationLanguage() -> String {
        CallLocalization.isKorean(defaults: defaults) ? "ko-KR" : "en-US"
    }

    private func startBridgeDictationCycle(
        for active: ActiveBridgeCallState,
        using overrideBackend: (any DictationBackend)? = nil,
        isReplay: Bool = false
    ) {
        guard activeBridgeCall === active,
              (!active.dictationStoppedByError || isReplay), active.audioPause == nil,
              let backend = overrideBackend ?? dictationBackend else { return }
        active.dictationRestartTask?.cancel()
        active.dictationRestartTask = nil
        active.dictationSession?.cancel()
        active.dictationSession = nil
        cancelPendingEarlyOpenWait(active)

        let cycleID = UUID()
        active.dictationCycleID = cycleID
        active.partialStopInCycle = nil
        active.earlyOpenStopPrefixWordCount = nil
        active.heardSpeechInCycle = false
        active.earlyOpenCycleOrigin = .now
        active.earlyOpenSession?.reset()
        #if MOBILE_DESK_DEVICE_CHECK
        active.isDeviceCheckReplayCycle = isReplay
        #else
        _ = isReplay
        #endif
        if !isReplay {
            active.earlyOpenEnabled = true
        }
        active.prepareCycleEchoFilter()
        preloadInstalledAppsIfNeeded(for: active)

        let config = DictationBackendConfiguration(
            language: resolvedBridgeDictationLanguage(),
            autoFinish: true
        )
        let session = backend.start(
            configuration: config,
            onEvent: { [weak self, weak active] event in
                guard let self, let active,
                      self.activeBridgeCall === active,
                      active.dictationCycleID == cycleID else { return }
                self.handleBridgeDictationEvent(event, active: active, cycleID: cycleID)
            },
            onAutoFinish: { [weak self, weak active] in
                guard let self, let active,
                      self.activeBridgeCall === active,
                      active.dictationCycleID == cycleID else { return }
                active.dictationSession?.finish()
            }
        )
        if active.dictationCycleID == cycleID {
            active.dictationSession = session
        } else {
            session.cancel()
        }
    }

    private func preloadInstalledAppsIfNeeded(for active: ActiveBridgeCallState) {
        guard active.screenControl != nil,
              !active.hasActiveTurn,
              active.installedApps.isEmpty,
              active.installedAppsTask == nil,
              canControl else { return }
        let connID = active.connectionID
        active.installedAppsTask = Task { @MainActor [weak self, weak active] in
            defer { active?.installedAppsTask = nil }
            guard let self, let active, self.activeBridgeCall === active,
                  self.connectionID == connID, self.canControl else { return }
            let apps: [InstalledAppEntry]
            if let provider = self.installedAppsProvider {
                apps = await provider()
            } else {
                guard self.controlDriver == nil else { return }
                if self.liveDriver == nil {
                    self.adoptPrewarmedControlLinkIfReady()
                    if self.liveDriver == nil {
                        guard let id = try? await self.coordinator.prepareRoute() else { return }
                        guard self.activeBridgeCall === active, self.connectionID == connID, self.canControl else { return }
                        let live = LiveControlDriver()
                        self.connectedTunnel.attach(live, grantID: id)
                        self.liveDriver = live
                    }
                }
                guard let live = self.liveDriver else { return }
                apps = await live.loadInstalledApps()
                if live.closed && self.liveDriver === live {
                    self.liveDriver = nil
                }
            }
            guard self.activeBridgeCall === active, self.connectionID == connID, !apps.isEmpty else { return }
            active.installedApps = apps
            let rule = EarlyAppOpenRule(installedApps: apps)
            active.earlyOpenRule = rule
            let delayMS = Int(self.earlyAppOpenSettleDelay.components.seconds * 1000
                + self.earlyAppOpenSettleDelay.components.attoseconds / 1_000_000_000_000_000)
            active.earlyOpenSession = EarlyAppOpenSession(rule: rule, settleDelayMS: max(0, delayMS))
        }
    }

    private func elapsedCycleMS(for active: ActiveBridgeCallState) -> Int {
        guard let origin = active.earlyOpenCycleOrigin else { return 0 }
        let elapsed = origin.duration(to: .now)
        return max(0, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    private func cancelPendingEarlyOpenWait(_ active: ActiveBridgeCallState) {
        active.earlyOpenWaitTask?.cancel()
        active.earlyOpenWaitTask = nil
        active.earlyOpenWaitReadyAtMS = nil
        active.earlyOpenPendingPrefixWordCount = nil
    }

    private func isStopInCycle(_ text: String, active: ActiveBridgeCallState, cycleID: UUID) -> Bool {
        if BridgeCallStopDetector.isStopUtterance(text) {
            return true
        }
        if active.earlyOpenRule?.isStopAfterAppOpen(text) == true {
            return true
        }
        let prefixCount: Int?
        if let early = active.earlyOpen, early.cycleID == cycleID {
            prefixCount = early.prefixWordCount
        } else if let count = active.earlyOpenStopPrefixWordCount {
            prefixCount = count
        } else if let count = active.earlyOpenPendingPrefixWordCount {
            prefixCount = count
        } else {
            prefixCount = nil
        }
        guard let prefixCount else { return false }
        let suffix = EarlyAppOpenRule.textAfterPrefixWords(text, count: prefixCount)
        guard !suffix.isEmpty else { return false }
        return BridgeCallStopDetector.isStopUtterance(suffix)
    }

    private func considerEarlyAppOpen(partial trimmed: String, active: ActiveBridgeCallState, cycleID: UUID) {
        guard active.screenControl != nil,
              active.earlyOpenEnabled,
              !active.hasActiveTurn,
              active.earlyOpen == nil,
              active.partialStopInCycle == nil,
              canControl,
              isScreenSharing,
              active.earlyOpenSession != nil else { return }
        let nowMS = elapsedCycleMS(for: active)
        if let decision = active.earlyOpenSession?.observe(.partial(trimmed), atMS: nowMS) {
            cancelPendingEarlyOpenWait(active)
            startEarlyAppOpen(decision, heard: trimmed, active: active, cycleID: cycleID)
            return
        }
        if let pending = active.earlyOpenSession?.pending {
            active.earlyOpenPendingPrefixWordCount = pending.decision.prefixWordCount > 0
                ? pending.decision.prefixWordCount
                : EarlyAppOpenRule.wordCount(pending.heard)
            guard active.earlyOpenWaitReadyAtMS != pending.readyAtMS else { return }
            active.earlyOpenWaitTask?.cancel()
            active.earlyOpenWaitReadyAtMS = pending.readyAtMS
            let remainingMS = max(0, pending.readyAtMS - nowMS)
            active.earlyOpenWaitTask = Task { @MainActor [weak self, weak active] in
                do {
                    try await Task.sleep(for: .milliseconds(remainingMS))
                } catch {
                    return
                }
                guard let self, let active,
                      self.activeBridgeCall === active,
                      active.dictationCycleID == cycleID,
                      !active.hasActiveTurn,
                      active.earlyOpen == nil,
                      active.partialStopInCycle == nil,
                      self.canControl,
                      self.isScreenSharing else { return }
                let settleMS = self.elapsedCycleMS(for: active)
                guard let settled = active.earlyOpenSession?.settle(atMS: settleMS) else { return }
                let heard = active.earlyOpenSession?.decidedHeard ?? pending.heard
                self.cancelPendingEarlyOpenWait(active)
                self.startEarlyAppOpen(settled, heard: heard, active: active, cycleID: cycleID)
            }
        } else {
            cancelPendingEarlyOpenWait(active)
        }
    }

    private func startEarlyAppOpen(
        _ decision: EarlyAppOpenDecision,
        heard: String,
        active: ActiveBridgeCallState,
        cycleID: UUID
    ) {
        let id = UUID()
        let step = ControlStep.openApp(name: decision.app.name, bundleID: decision.app.bundleID)
        let connID = active.connectionID
        let prefixWords = decision.prefixWordCount > 0 ? decision.prefixWordCount : EarlyAppOpenRule.wordCount(heard)
        active.earlyOpenStopPrefixWordCount = prefixWords
        #if MOBILE_DESK_DEVICE_CHECK
        earlyAppOpenProbe?.recordEarlyOpenStarted()
        if let line = earlyAppOpenProbe?.line { earlyAppOpenDiagnosticLine = line }
        #endif
        let task = Task { @MainActor [weak self, weak active] () -> ScreenControlCallLoop.EarlyOpenResult in
            guard let self, let active, self.activeBridgeCall === active,
                  self.connectionID == connID, self.canControl, self.isScreenSharing, !Task.isCancelled else {
                return .init(before: nil, completed: .now, succeeded: false,
                             failure: "\(step.screenControlSummary) was not sent because the call was stopped.")
            }
            let before: ScreenLook
            if let session = self.screenShareSession {
                before = await session.look { await self.frontApp() }
            } else {
                before = .init(front: await self.frontApp(), picture: nil)
            }
            guard !Task.isCancelled, self.activeBridgeCall === active,
                  self.connectionID == connID, self.canControl, self.isScreenSharing else {
                return .init(before: nil, completed: .now, succeeded: false,
                             failure: "\(step.screenControlSummary) was not sent because the call was stopped.")
            }
            let result = await self.execute(step)
            let finished = ContinuousClock.now
            if case .blocked(let reason, let report) = result, reason != .textUnconfirmed, report.effect == .notChecked {
                let detail = ControlImageProblem(detail: report.lastDelivery?.detail)?.modelReason
                    ?? "device control was not available (\(reason))"
                return .init(before: nil, completed: finished, succeeded: false,
                             failure: "\(step.screenControlSummary) was not sent because \(detail).")
            }
            do {
                if try result.deliveredToScreen() {
                    #if MOBILE_DESK_DEVICE_CHECK
                    self.earlyAppOpenProbe?.recordOpenFinished(at: finished)
                    if let line = self.earlyAppOpenProbe?.line { self.earlyAppOpenDiagnosticLine = line }
                    #endif
                    return .init(before: before, completed: finished, succeeded: true, failure: nil)
                }
                return .init(before: before, completed: finished, succeeded: false,
                             failure: "\(step.screenControlSummary) failed and may have partly run.")
            } catch {
                return .init(before: before, completed: finished, succeeded: false,
                             failure: "\(step.screenControlSummary) failed (\(error)) and may have partly run.")
            }
        }
        active.earlyOpen = ActiveEarlyAppOpen(
            id: id,
            cycleID: cycleID,
            decision: decision,
            heard: heard,
            prefixWordCount: prefixWords,
            step: step,
            task: task
        )
    }

    private func takeEarlyOpen(from active: ActiveBridgeCallState) -> ScreenControlCallLoop.EarlyOpen? {
        guard let current = active.earlyOpen else { return nil }
        active.earlyOpen = nil
        let task = current.task
        return ScreenControlCallLoop.EarlyOpen(
            appName: current.decision.app.name,
            heard: current.heard,
            step: current.step,
            wait: { await task.value },
            cancel: { task.cancel() }
        )
    }

    #if MOBILE_DESK_DEVICE_CHECK
    func startDeviceCheckDictationReplay(_ replay: EarlyAppOpenReplayRequest, active: ActiveBridgeCallState) async -> Bool {
        guard activeBridgeCall === active, let loop = active.screenControl else { return false }
        cancelPendingEarlyOpenWait(active)
        let oldEarly = active.earlyOpen?.task
        active.earlyOpen = nil
        oldEarly?.cancel()
        if active.hasActiveTurn || active.screenControlTurn != nil {
            active.screenControlTurn = nil
            active.hasActiveTurn = false
            coordinator.cancelCurrentControl()
            await loop.stop(clearContext: true)
        }
        guard activeBridgeCall === active else { return false }
        if replay.earlyOpenEnabled && active.installedApps.isEmpty {
            preloadInstalledAppsIfNeeded(for: active)
            if let task = active.installedAppsTask {
                await task.value
            }
            guard activeBridgeCall === active else { return false }
        }
        taskStatus.resetCard()
        active.earlyOpenEnabled = replay.earlyOpenEnabled
        earlyAppOpenProbe = EarlyAppOpenProbe(enabled: replay.earlyOpenEnabled, startedAt: .now)
        earlyAppOpenDiagnosticLine = earlyAppOpenProbe?.line
        let backend = DeviceCheckDictationReplayBackend(
            text: replay.text,
            leadIn: deviceCheckReplayLeadIn,
            wordInterval: deviceCheckReplayWordInterval,
            onSpeechEnd: { [weak self] instant, durationMs in
                guard let self else { return }
                self.earlyAppOpenProbe?.recordSpeechEnd(at: instant, durationMs: durationMs)
                if let line = self.earlyAppOpenProbe?.line { self.earlyAppOpenDiagnosticLine = line }
            }
        )
        startBridgeDictationCycle(for: active, using: backend, isReplay: true)
        return true
    }
    #endif

    private func handleBridgeDictationEvent(
        _ event: DictationEvent,
        active: ActiveBridgeCallState,
        cycleID: UUID
    ) {
        switch event {
        case .partial(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                active.consecutiveDictationFailures = 0
            }
            guard shouldAcceptBridgeTranscript(trimmed, active: active) else { return }
            active.heardSpeechInCycle = true
            let trailingAppStop = active.earlyOpenRule?.isStopAfterAppOpen(trimmed) == true
            if (active.canInterceptStop || trailingAppStop),
               active.partialStopInCycle == nil,
               isStopInCycle(trimmed, active: active, cycleID: cycleID) {
                active.partialStopInCycle = trimmed
                active.earlyOpenStopPrefixWordCount = active.earlyOpen?.prefixWordCount
                    ?? active.earlyOpenStopPrefixWordCount
                    ?? active.earlyOpenPendingPrefixWordCount
                cancelPendingEarlyOpenWait(active)
                stopInkSpeech()
                active.pendingStopTask?.cancel()
                active.pendingStopTask = Task { @MainActor [weak self, weak active] in
                    guard let self, let active, self.activeBridgeCall === active else { return false }
                    return await self.stopPCAgentCurrentTurn(spoken: trimmed)
                }
                return
            }
            considerEarlyAppOpen(partial: trimmed, active: active, cycleID: cycleID)
        case .final(let text):
            active.dictationSession = nil
            active.heardSpeechInCycle = false
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                active.consecutiveDictationFailures = 0
            }
            let accepted = !trimmed.isEmpty && shouldAcceptBridgeTranscript(trimmed, active: active)
            let trailingAppStop = accepted && active.earlyOpenRule?.isStopAfterAppOpen(trimmed) == true
            let stopDetected = accepted && (trailingAppStop || isStopInCycle(trimmed, active: active, cycleID: cycleID))
            let canStop = active.canInterceptStop || trailingAppStop
            cancelPendingEarlyOpenWait(active)
            _ = active.earlyOpenSession?.observe(.final(text), atMS: elapsedCycleMS(for: active))
            if accepted {
                if let partial = active.partialStopInCycle, stopDetected {
                    let sameWords = trimmed.filter(\.isLetter) == partial.filter(\.isLetter)
                    let pending = active.pendingStopTask
                    active.pendingStopTask = Task { @MainActor [weak self, weak active] in
                        let stopped = await pending?.value ?? false
                        guard let self, let active, self.activeBridgeCall === active else { return false }
                        guard sameWords else { return await self.stopPCAgentCurrentTurn(spoken: trimmed) }
                        self.announceHeldResults(active)
                        return stopped
                    }
                } else if stopDetected && canStop {
                    stopInkSpeech()
                    active.pendingStopTask?.cancel()
                    active.pendingStopTask = Task { @MainActor [weak self, weak active] in
                        guard let self, let active, self.activeBridgeCall === active else { return false }
                        return await self.stopPCAgentCurrentTurn(spoken: trimmed)
                    }
                } else {
                    if active.isReplying {
                        stopInkSpeech()
                    }
                    Task { @MainActor [weak self, weak active] in
                        guard let self, let active, self.activeBridgeCall === active else { return }
                        _ = await self.sendPCAgentUtterance(trimmed)
                    }
                }
            } else {
                announceHeldResults(active)
            }
            flushTaskAnnouncementsIfReady()
            if activeBridgeCall === active, active.dictationCycleID == cycleID, !active.dictationStoppedByError {
                startBridgeDictationCycle(for: active)
            }
        case .failure:
            active.dictationSession = nil
            active.heardSpeechInCycle = false
            cancelPendingEarlyOpenWait(active)
            _ = active.earlyOpenSession?.observe(.failure, atMS: elapsedCycleMS(for: active))
            announceHeldResults(active)
            active.dictationRestartTask?.cancel()
            active.dictationRestartTask = nil
            active.consecutiveDictationFailures += 1
            if active.consecutiveDictationFailures <= bridgeDictationRetryDelays.count {
                let delay = bridgeDictationRetryDelays[active.consecutiveDictationFailures - 1]
                active.dictationRestartTask = Task { @MainActor [weak self, weak active] in
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                    guard let self, let active,
                          self.activeBridgeCall === active,
                          active.dictationCycleID == cycleID else { return }
                    self.startBridgeDictationCycle(for: active)
                }
            } else {
                active.dictationStoppedByError = true
                let notice = CallLocalization.text(
                    ko: "음성 인식이 멈췄습니다. 마이크와 음성 인식 권한을 확인하거나 아래 입력창에 글로 보내세요.",
                    en: "Speech recognition stopped. Check microphone and speech permissions, or type a message below.",
                    defaults: defaults
                )
                surfaceBridgeErrorNotice(notice, speak: true)
            }
        }
    }
}
