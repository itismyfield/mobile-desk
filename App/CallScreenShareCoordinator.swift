import Foundation
#if canImport(NetworkExtension)
import NetworkExtension
#endif
#if os(iOS)
import UIKit
#endif

#if os(iOS) && canImport(WebRTC)
final class ActivePeerSlot: @unchecked Sendable {
    private let lock = NSLock()
    private weak var peer: WebRTCPeerAdapter?
    private var connectionID: Int?

    func set(_ value: WebRTCPeerAdapter?, connectionID: Int?) {
        lock.withLock {
            peer = value
            self.connectionID = connectionID
        }
    }

    func get(connectionID expected: Int? = nil) -> WebRTCPeerAdapter? {
        lock.withLock {
            guard expected == nil || connectionID == expected else { return nil }
            return peer
        }
    }
}
#endif

extension CallRuntime {
    func beginScreenShareBackgroundTask() {
        #if os(iOS)
        guard screenShareBGTask == .invalid else { return }
        screenShareBGTask = UIApplication.shared.beginBackgroundTask(withName: "MobileDeskScreenShareStart") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.screenSharePending || (self.isScreenSharing && !self.hasSession) {
                    let message = CallLocalization.text(
                        ko: "백그라운드 대기 시간이 지났습니다. Mobile Desk에서 다시 시도하세요.",
                        en: "Background wait time expired. Please try again in Mobile Desk.",
                        defaults: self.defaults
                    )
                    self.postBackgroundFailureNotice(message)
                }
                self.endScreenShareBackgroundTask()
            }
        }
        #endif
    }

    func endScreenShareBackgroundTask() {
        #if os(iOS)
        guard screenShareBGTask != .invalid else { return }
        let id = screenShareBGTask
        screenShareBGTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
        #endif
    }

    func beginCellularBackgroundTask() {
        #if os(iOS)
        guard cellularBGTask == .invalid else { return }
        cellularBGTask = UIApplication.shared.beginBackgroundTask(withName: "MobileDeskCellularPrep") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.cellularControlPhase.isActive || self.pendingScreenShare != nil {
                    let message = CallLocalization.text(
                        ko: "비행기 모드 전환 대기 시간이 지났습니다. Mobile Desk에서 다시 시도하세요.",
                        en: "Waiting for Airplane Mode timed out. Try again in Mobile Desk.",
                        defaults: self.defaults
                    )
                    self.postBackgroundFailureNotice(message)
                    await self.cancelCellularPreparation()
                }
                self.endCellularBackgroundTask()
            }
        }
        #endif
    }

    func endCellularBackgroundTask() {
        #if os(iOS)
        guard cellularBGTask != .invalid else { return }
        let id = cellularBGTask
        cellularBGTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
        #endif
    }

    private func reportScreenShare(_ accepted: Bool?) {
        let report = screenShareReport
        screenShareReport = nil
        if let accepted { report?(accepted) }
    }

    func completeScreenShareStart(id: UUID?, result: ScreenShareStartResult) {
        switch result {
        case .started: reportScreenShare(true)
        case .failed: reportScreenShare(false)
        default: reportScreenShare(nil)
        }
        guard let waiter = screenShareWaiter else { return }
        if let id, waiter.id != id { return }
        screenShareWaiter = nil
        waiter.continuation.resume(returning: result)
    }

    func waitForScreenShareStart(id: UUID) async -> ScreenShareStartResult {
        if screenShareID != id {
            if let error = screenShareError, error != .cancelled {
                return .failed(error)
            }
            return .cancelled
        }
        if isScreenSharing && hasSession && screenDial == nil {
            return .started
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if self.screenShareID != id {
                    if let error = self.screenShareError, error != .cancelled {
                        continuation.resume(returning: .failed(error))
                    } else {
                        continuation.resume(returning: .cancelled)
                    }
                    return
                }
                if self.isScreenSharing && self.hasSession && self.screenDial == nil {
                    continuation.resume(returning: .started)
                    return
                }
                self.screenShareWaiter?.continuation.resume(returning: .interrupted)
                self.screenShareWaiter = (id: id, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.screenShareWaiter?.id == id else { return }
                let waiter = self.screenShareWaiter
                self.screenShareWaiter = nil
                waiter?.continuation.resume(returning: .interrupted)
            }
        }
    }

    func isPrewarmedControlGrant(_ grantID: UUID, expiresAt: ContinuousClock.Instant) -> Bool {
        prewarmedGrantID == grantID && expiresAt == ControlConsentGuard.noDeadline
    }

    func ensureNetworkObservation() {
        guard networkPathTask == nil, let monitor = networkMonitor else { return }
        networkPathTask = Task { [weak self] in
            var isBaseline = true
            for await path in monitor.updates() {
                guard !Task.isCancelled, let self else { break }
                self.cellularMachine?.updatePath(path)
                self.syncCellularPhase()
                if !isBaseline { self.callNetworkChanged(path) }
                isBaseline = false
            }
        }
    }

    private func callNetworkChanged(_ path: NetworkPathKind) {
        guard path.hasInternet else {
            reconnect.stopWatching()
            return
        }
        if case .live = state {
            watchCallAfterNetworkChange()
        } else {
            reconnect.networkChanged()
        }
    }

    private func watchCallAfterNetworkChange() {
        guard case .live(let live) = state, live.request.route == .skydive,
              let id = connectionID, let skydive = transport as? SkydiveTransport else { return }
        reconnect.watchAfterNetworkChange(
            connectionID: id,
            received: { await skydive.receivedPacketCount(connectionID: id) },
            onSilent: { [weak self] in
                guard let self else { return }
                await self.connectionFailed(connectionID: id)
                self.reconnect.networkChanged()
            }
        )
    }

    func syncCellularPhase() {
        let next = cellularMachine?.phase ?? .idle
        cellularControlPhase = next
        switch next {
        case .idle:
            cellularControlNotice = nil
        case .awaitingAirplaneMode:
            cellularControlNotice = CellularControlNotification.askAirplaneMode.message
        case .openingControlLink:
            cellularControlNotice = "기기 제어 연결을 여는 중…"
        case .controlLinkReadyWaitingInternet:
            cellularControlNotice = CellularControlNotification.controlLinkReadyTurnOffAirplaneMode.message
        case .controlLinkReady:
            cellularControlNotice = CellularControlNotification.controlLinkReadyCanContinue.message
        case .failed(let error):
            cellularControlNotice = CellularControlNotification.failed(error).message
        }
    }

    func handleCellularNotification(_ notification: CellularControlNotification) {
        syncCellularPhase()
        cellularNotificationCallback?(notification)
        switch notification {
        case .failed:
            reportScreenShare(false)
            if !coordinator.isForeground {
                lastBackgroundNotice = notification.message
                #if os(iOS)
                notifications.postCellularNotice(notification.message)
                #endif
            }
            endCellularBackgroundTask()
        case .controlLinkReadyTurnOffAirplaneMode, .askAirplaneMode:
            #if os(iOS)
            if !coordinator.isForeground {
                notifications.postCellularNotice(notification.message)
            }
            #endif
        case .internetReturnedContinueCall, .controlLinkReadyCanContinue:
            Task { @MainActor [weak self] in
                await self?.resumePendingScreenShare()
            }
        }
    }

    func openPrewarmedControlLink(awaitCleanup: Bool = true) async throws {
        if awaitCleanup, let cleanup = screenSharePrewarmCleanupTask {
            await cleanup.value
        }
        if hasPrewarmedControlLink { return }
        if let customPrewarmControlLink {
            try await customPrewarmControlLink()
            prewarmedExternalLink = true
            return
        }
        let grantID = UUID()
        prewarmedGrantID = grantID
        do {
            try await connectedTunnel.arm(grantID: grantID, expiresAt: ControlConsentGuard.noDeadline)
            let live = LiveControlDriver()
            connectedTunnel.attach(live, grantID: grantID)
            let reason = await live.prewarm(limit: ControlConsentGuard.noDeadline)
            if let reason {
                await live.close()
                await connectedTunnel.disarm(grantID: grantID)
                if prewarmedGrantID == grantID { prewarmedGrantID = nil }
                if let problem = ControlImageProblem(detail: live.prepareDetail) {
                    throw problem == .missing ? CellularControlError.imageMissing : .imageMountFailed
                }
                switch reason {
                case .trustRejected, .identityUnverified, .identityMismatch:
                    throw CellularControlError.notEnrolled
                case .expired:
                    throw CellularControlError.timedOut
                case .cancelled:
                    throw CellularControlError.cancelled
                default:
                    throw CellularControlError.failed
                }
            }
            guard prewarmedGrantID == grantID else {
                await live.close()
                await connectedTunnel.disarm(grantID: grantID)
                throw CellularControlError.cancelled
            }
            prewarmedDriver = live
        } catch let error as CellularControlError {
            if prewarmedGrantID == grantID {
                prewarmedGrantID = nil
                await connectedTunnel.disarm(grantID: grantID)
            }
            throw error
        } catch let routeError as ControlRouteError {
            if prewarmedGrantID == grantID {
                prewarmedGrantID = nil
                await connectedTunnel.disarm(grantID: grantID)
            }
            switch routeError {
            case .tunnelUnavailable, .subnetConflict, .vpnConflict:
                throw CellularControlError.tunnelUnavailable
            case .expired:
                throw CellularControlError.timedOut
            default:
                throw CellularControlError.failed
            }
        } catch {
            if prewarmedGrantID == grantID {
                prewarmedGrantID = nil
                await connectedTunnel.disarm(grantID: grantID)
            }
            if error is CancellationError {
                throw CellularControlError.cancelled
            }
            throw CellularControlError.failed
        }
    }

    func closePrewarmedControlLink() async {
        let task = screenSharePrewarmTask
        screenSharePrewarmTask = nil
        screenShareOwnedPrewarm = false
        task?.cancel()
        await task?.value
        if let cleanup = screenSharePrewarmCleanupTask {
            await cleanup.value
        }
        await closePrewarmedControlLinkBody()
    }

    private func closePrewarmedControlLinkBody() async {
        let hadExternal = prewarmedExternalLink
        prewarmedExternalLink = false
        let driver = prewarmedDriver
        prewarmedDriver = nil
        let grant = prewarmedGrantID
        prewarmedGrantID = nil
        await driver?.close()
        if let grant {
            await connectedTunnel.disarm(grantID: grant)
        }
        if hadExternal {
            await customClosePrewarmedLink?()
        }
    }

    func adoptPrewarmedControlLinkIfReady() {
        guard coordinator.canControl else { return }
        if let grantID = prewarmedGrantID, let driver = prewarmedDriver, !driver.closed {
            combinedRoute.adoptPrewarmed(grantID: grantID)
            coordinator.adoptPrewarmedRoute(grantID)
            liveDriver = driver
            prewarmedGrantID = nil
            prewarmedDriver = nil
            screenShareOwnedPrewarm = false
            cellularMachine?.consumeReadyLink()
            syncCellularPhase()
        } else if prewarmedExternalLink {
            prewarmedExternalLink = false
            screenShareOwnedPrewarm = false
            cellularMachine?.consumeReadyLink()
            syncCellularPhase()
        }
    }

    func waitForScreenSharePrewarm() async {
        if let cleanup = screenSharePrewarmCleanupTask {
            await cleanup.value
        }
        if let task = screenSharePrewarmTask {
            await task.value
        }
    }

    func currentApplicationState() -> CallApplicationState {
        if let customApplicationState { return customApplicationState() }
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        @unknown default: return .inactive
        }
        #else
        return coordinator.isForeground ? .active : .inactive
        #endif
    }

    private var isControlPausedForPanelDismiss: Bool {
        screenShareControlStopped || (hasSession && coordinator.controlStopped)
    }

    var screenSharePanelStillOpenMessage: String {
        let fallback = CallLocalization.text(
            ko: "공유 창이 아직 열려 있습니다. 창 바깥을 누르면 닫히고 통화가 이어집니다.",
            en: "The sharing panel is still open. Tap outside it to close it and continue the call.",
            defaults: defaults
        )
        return AppStrings.text(
            "callScreenSharePanelStillOpen",
            defaultValue: fallback,
            defaults: defaults ?? .standard
        )
    }

    func cancelScreenSharePanelDismiss(clearNotice: Bool) {
        screenSharePanelDismissTask?.cancel()
        screenSharePanelDismissTask = nil
        if clearNotice {
            screenSharePanelNotice = nil
        }
    }

    private func startScreenSharePrewarmIfNeeded(id: UUID) {
        guard screenShareDismissEligible, !hasPrewarmedControlLink,
              screenSharePrewarmTask == nil, isDeviceEnrolled() else { return }
        let previousCleanup = screenSharePrewarmCleanupTask
        screenSharePrewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.screenShareID == id { self.screenSharePrewarmTask = nil }
            }
            await previousCleanup?.value
            guard !Task.isCancelled, self.screenShareID == id, !self.hasPrewarmedControlLink else { return }
            guard await self.connectedTunnel.isVPNConnected() else { return }
            guard !Task.isCancelled, self.screenShareID == id, !self.hasPrewarmedControlLink else { return }
            self.screenShareOwnedPrewarm = true
            do {
                try await self.openPrewarmedControlLink(awaitCleanup: false)
            } catch {
                if self.screenShareID == id, !self.hasPrewarmedControlLink {
                    self.screenShareOwnedPrewarm = false
                }
            }
        }
    }

    private func panelDismissDriver() -> (any ControlActionDriver)? {
        if let prewarmedDriver, prewarmedDriver.isConnected { return prewarmedDriver }
        if let liveDriver, liveDriver.isConnected { return liveDriver }
        if let controlDriver, prewarmedExternalLink || hasSession { return controlDriver }
        return nil
    }

    func handleScreenShareChosen(id: UUID) {
        guard screenShareID == id, screenShareDismissEligible, !screenSharePanelDismissStarted else { return }
        screenSharePanelDismissStarted = true
        let stateAtChoice = currentApplicationState()
        let connectedAtChoice = hasPrewarmedControlLink
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordSharePanel(
            "chosen fg=\(coordinator.isForeground ? 1 : 0) state=\(stateAtChoice.rawValue) link=\(connectedAtChoice ? 1 : 0)"
        )
        #endif
        guard connectedAtChoice, !coordinator.isForeground, coordinator.isUnlocked,
              !isControlPausedForPanelDismiss else { return }
        screenShareForegroundReturnedAfterChoice = false
        let timings = screenSharePanelDismissTimings
        let deadline = ContinuousClock.now + timings.deadline
        screenSharePanelDismissTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.screenShareID == id { self.screenSharePanelDismissTask = nil }
            }
            @MainActor func canStillDismiss() -> Bool {
                !Task.isCancelled
                    && self.screenShareID == id
                    && !self.screenShareForegroundReturnedAfterChoice
                    && !self.coordinator.isForeground
                    && self.currentApplicationState() == stateAtChoice
                    && self.coordinator.isUnlocked
                    && !self.isControlPausedForPanelDismiss
            }
            @MainActor func sleepFor(_ duration: Duration) async -> Bool {
                guard duration > .zero else { return !Task.isCancelled }
                do {
                    try await Task.sleep(for: duration, clock: .continuous)
                    return true
                } catch {
                    return false
                }
            }
            @MainActor func attemptDismiss(_ index: Int) async {
                guard canStillDismiss(), ContinuousClock.now < deadline,
                      let driver = self.panelDismissDriver() else { return }
                let step = ControlStep.openApp(name: "Mobile Desk", bundleID: self.ownBundleID)
                let delivery = await driver.execute(step, stepID: UUID(), screenRevision: 0, deadline: deadline)
                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                self.testHarness.recordSharePanel(
                    "attempt=\(index) outcome=\(delivery.outcome.rawValue) state=\(self.currentApplicationState().rawValue)"
                )
                #else
                _ = (index, delivery)
                #endif
            }
            guard await sleepFor(timings.initialDelay), canStillDismiss() else { return }
            await attemptDismiss(1)
            let beforeRetry = min(timings.retryDelay, max(.zero, ContinuousClock.now.duration(to: deadline)))
            guard await sleepFor(beforeRetry), canStillDismiss() else { return }
            await attemptDismiss(2)
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            guard await sleepFor(remaining), canStillDismiss() else { return }
            let notice = self.screenSharePanelStillOpenMessage
            self.screenSharePanelNotice = notice
            self.postBackgroundFailureNotice(notice)
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            self.testHarness.recordSharePanel("notice_shown state=\(self.currentApplicationState().rawValue)")
            #endif
        }
    }

    func resumePendingScreenShare() async {
        #if os(iOS)
        if !UIApplication.shared.isProtectedDataAvailable {
            await screenLocked()
            return
        }
        #endif
        guard let pending = pendingScreenShare,
              cellularControlPhase == .controlLinkReady,
              canStartScreenShare,
              (!pending.requiresForeground || coordinator.isForeground),
              coordinator.isUnlocked,
              pending.canInteract() else { return }
        pendingScreenShare = nil
        endCellularBackgroundTask()
        await startScreenShare(
            audioMode: pending.audioMode,
            canInteract: pending.canInteract,
            capture: pending.capture,
            bypassCellularCheck: true,
            requiresForeground: pending.requiresForeground
        )
        settleScreenShareReport(started: false)
    }

    func resumePendingScreenShareIfReady() async {
        await resumePendingScreenShare()
    }

    func continueScreenShareWithoutAirplaneMode(report: ((Bool) -> Void)? = nil) async {
        let pending = pendingScreenShare
        screenShareReport = report
        pendingScreenShare = nil
        endCellularBackgroundTask()
        await cellularMachine?.cancel()
        syncCellularPhase()
        if let pending {
            await startScreenShare(
                audioMode: pending.audioMode,
                canInteract: pending.canInteract,
                capture: pending.capture,
                bypassCellularCheck: true,
                requiresForeground: pending.requiresForeground
            )
        }
        settleScreenShareReport(started: false)
    }

    func cancelCellularPreparation() async {
        screenShareReport = nil
        pendingScreenShare = nil
        endCellularBackgroundTask()
        await cellularMachine?.cancel()
        syncCellularPhase()
    }

    func dismissCellularFailure() {
        pendingScreenShare = nil
        endCellularBackgroundTask()
        cellularMachine?.dismissFailure()
        syncCellularPhase()
    }

    func checkWiFiConnected() async -> Bool {
        if let monitor = networkMonitor {
            let path = await monitor.currentPath()
            cellularMachine?.updatePath(path)
            syncCellularPhase()
            return path.isWiFiConnected
        }
        #if canImport(Network)
        return await SystemNetworkPathMonitor.snapshot().isWiFiConnected
        #else
        return false
        #endif
    }

    func hasOpenProxyInnerLink() async -> Bool {
        if let customProxyInnerConnected {
            return await customProxyInnerConnected()
        }
        return await connectedTunnel.isProxyInnerConnected()
    }

    func prepareControlLinkForIntent(timeout: Duration? = nil) async -> Bool {
        ensureNetworkObservation()
        let path: NetworkPathKind
        if let monitor = networkMonitor {
            path = await monitor.currentPath()
        } else {
            path = .offline
        }
        if path.needsAirplaneModeForControlLink, await hasOpenProxyInnerLink() {
            return true
        }
        cellularMachine?.beginPreparation(currentPath: path)
        syncCellularPhase()
        let ready = await cellularMachine?.waitForControlLinkReady(timeout: timeout) ?? false
        if !ready, cellularMachine?.phase.isActive == true {
            await cancelCellularPreparation()
        } else {
            syncCellularPhase()
        }
        return ready
    }

    func waitForControlLinkForIntent(timeout: Duration? = nil) async -> Bool {
        ensureNetworkObservation()
        if let monitor = networkMonitor {
            let path = await monitor.currentPath()
            cellularMachine?.updatePath(path)
            if cellularMachine?.phase == .idle {
                if path.needsAirplaneModeForControlLink, await hasOpenProxyInnerLink() {
                    return true
                }
                cellularMachine?.beginPreparation(currentPath: path)
            }
        } else if cellularMachine?.phase == .idle {
            cellularMachine?.beginPreparation(currentPath: .offline)
        }
        syncCellularPhase()
        let ready = await cellularMachine?.waitForControlLinkReady(timeout: timeout) ?? false
        if !ready, cellularMachine?.phase.isActive == true {
            await cancelCellularPreparation()
        } else {
            syncCellularPhase()
        }
        return ready
    }

    func startScreenShare(
        audioMode: CallAudioRouteMode,
        canInteract: @escaping @MainActor () -> Bool,
        capture: ScreenShareCapture.Start? = nil,
        report: @escaping (Bool) -> Void
    ) async {
        let hadSession = hasSession
        screenShareReport = report
        await startScreenShare(audioMode: audioMode, canInteract: canInteract, capture: capture)
        settleScreenShareReport(started: hasSession && !hadSession)
    }

    private func settleScreenShareReport(started: Bool) {
        guard screenShareID == nil, pendingScreenShare == nil else { return }
        reportScreenShare(started)
    }

    func startScreenShare(
        audioMode: CallAudioRouteMode = .a2dpMediaCoexistence,
        canInteract: @escaping @MainActor () -> Bool = { true },
        capture: ScreenShareCapture.Start? = nil,
        bypassCellularCheck: Bool = false,
        requiresForeground: Bool = true
    ) async {
        guard activeBridgeCall == nil else { return }
        if !hasSession && (callAISelection.backend == .pcAgent || callAISelection.unknownBackendRawValue != nil) {
            if pcBridgeProbe != nil {
                await refreshPCBridgeStatus()
            }
            switch CallAISelectionStore.evaluateStart(selection: callAISelection, bridgeStatus: pcBridgeStatus) {
            case .blockedUnsupportedBackend(let raw):
                setupNotice = CallLocalization.text(
                    ko: "저장된 AI 설정(\(raw))은 이 버전에서 지원하지 않습니다. 통화할 AI를 다시 고르세요.",
                    en: "The saved AI setting (\(raw)) is not supported in this version. Choose another call AI.",
                    defaults: defaults
                )
                return
            case .blockedPCBridgeUnreachable:
                setupNotice = CallIntentError.pcBridgeUnreachable.message
                return
            case .blockedPCAgentNotSelected:
                setupNotice = CallIntentError.pcAgentNotSelected.message
                return
            case .allowPCAgent(let agentID, let model, let effort):
                do {
                    try await startPCAgentCall(
                        agentID: agentID,
                        model: model,
                        effort: effort,
                        audioMode: audioMode,
                        canInteract: canInteract
                    )
                } catch Failure.pcBridgeUnreachable {
                    setupNotice = CallIntentError.pcBridgeUnreachable.message
                } catch Failure.pcAgentNotSelected {
                    setupNotice = CallIntentError.pcAgentNotSelected.message
                } catch Failure.microphoneDenied {
                    setupNotice = CallIntentError.microphoneDenied.message
                } catch CallInstructionError.tooLong, CallProfileError.tooLong {
                    setupNotice = CallLocalization.text(
                        ko: "개인 지침이나 스킬이 너무 길어 통화를 시작할 수 없습니다. 스킬 탭에서 줄이세요.",
                        en: "Your instructions or skills exceed the size limit. Shorten them in the Skills tab.",
                        defaults: defaults
                    )
                } catch is CallProfileError {
                    setupNotice = CallLocalization.text(
                        ko: "프로필 설정을 읽지 못했습니다. 기기 잠금을 풀고 다시 시도하세요.",
                        en: "Could not read your profile settings. Unlock your device and try again.",
                        defaults: defaults
                    )
                } catch is CancellationError {
                    break
                } catch {
                    setupNotice = CallIntentError.failed.message
                }
                return
            case .allowChatGPTDirect:
                break
            }
        }
        guard canStartScreenShare, canInteract(), coordinator.isUnlocked else { return }
        if !bypassCellularCheck,
           let monitor = networkMonitor {
            ensureNetworkObservation()
            let path = await monitor.currentPath()
            guard canStartScreenShare, canInteract(), coordinator.isUnlocked else { return }
            cellularMachine?.updatePath(path)
            syncCellularPhase()
            var hasOpenLink = hasPrewarmedControlLink
            if !hasOpenLink && path.needsAirplaneModeForControlLink {
                hasOpenLink = await hasOpenProxyInnerLink()
                guard canStartScreenShare, canInteract(), coordinator.isUnlocked else { return }
            }
            let needsPrep = (!hasOpenLink && path.needsAirplaneModeForControlLink) || !path.hasInternet
            if needsPrep {
                pendingScreenShare = PendingScreenShare(
                    audioMode: audioMode,
                    canInteract: canInteract,
                    capture: capture,
                    requiresForeground: requiresForeground
                )
                if !requiresForeground || !coordinator.isForeground {
                    beginCellularBackgroundTask()
                }
                cellularMachine?.beginPreparation(currentPath: path)
                syncCellularPhase()
                return
            }
        }
        pendingScreenShare = nil
        if !coordinator.isForeground {
            beginScreenShareBackgroundTask()
        }
        let id = UUID()
        let startedInForeground = requiresForeground && coordinator.isForeground
        screenShareID = id
        screenShareError = nil
        screenShareDetail = nil
        screenSharePanelNotice = nil
        screenShareControlStopped = false
        screenShareDismissEligible = startedInForeground
        screenSharePanelDismissStarted = false
        screenShareForegroundReturnedAfterChoice = false
        cancelScreenSharePanelDismiss(clearNotice: true)
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordSharePanel(
            "start fg=\(startedInForeground ? 1 : 0) state=\(currentApplicationState().rawValue)"
        )
        #endif
        let callbacks = ScreenShareCapture.Callbacks(chosen: { [weak self] in
            self?.handleScreenShareChosen(id: id)
        }, ready: { [weak self] layout in
            guard let self, self.screenShareID == id, !self.isScreenSharing else { return }
            self.isScreenSharing = true
            #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
            self.liveActivityReconnecting = true
            _ = self.liveActivity.start(goalText: CallLocalization.text(
                ko: "화면 공유 연결 중", en: "Connecting screen share", defaults: self.defaults
            ))
            #endif
            self.screenDial = Task { [weak self] in
                guard let self, self.screenShareID == id else { return }
                defer { if self.screenShareID == id { self.screenDial = nil } }
                do {
                    try await self.startCall(audioMode: audioMode,
                        computerVideoSize: (layout.videoWidth, layout.videoHeight))
                    guard self.screenShareID == id else { return }
                    self.completeScreenShareStart(id: id, result: .started)
                    self.endScreenShareBackgroundTask()
                } catch {
                    let ns = error as NSError
                    self.screenShareDetail = "stage=call_connect err=\(ns.domain):\(ns.code) (\(error))"
                    guard self.screenShareID == id else { return }
                    self.screenShareError = .captureFailed
                    if !self.coordinator.isForeground {
                        self.postBackgroundFailureNotice(for: .captureFailed)
                    }
                    self.completeScreenShareStart(id: id, result: .failed(.captureFailed))
                    self.clearScreenShare()
                    if case .reconnecting = self.state { await self.stop() }
                }
            }
        }, sent: { [weak self] frame in
            guard let self, self.screenShareID == id, let connectionID = self.connectionID,
                  case .live(let live) = self.state, live.request.computerVideoSize != nil else { return }
            self.lastScreenFrameSentAt = .now
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            self.testHarness.recordScreenFrame(frame)
            #endif
            self.computerFrameSent(connectionID: connectionID, layout: frame.layout,
                                   capturedAt: frame.capturedAt, ntpMilliseconds: frame.ntpMilliseconds)
        }, ended: { [weak self] error in
            guard let self, self.screenShareID == id else { return }
            self.screenShareError = error
            if error == .cancelled {
                self.screenShareDetail = nil
                self.completeScreenShareStart(id: id, result: .cancelled)
            } else {
                if !self.coordinator.isForeground {
                    self.postBackgroundFailureNotice(for: error)
                }
                self.completeScreenShareStart(id: id, result: .failed(error))
            }
            if self.isScreenSharing {
                Task { [weak self] in
                    guard let self, self.screenShareID == id else { return }
                    await self.stop()
                }
            } else {
                self.clearScreenShare()
            }
        }, diagnostic: { [weak self] detail in
            guard let self, self.screenShareID == id else { return }
            self.screenShareDetail = detail
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            self.testHarness.recordGeometry(detail)
            #endif
        })
        do {
            let session = try await (capture ?? startCapture)(callbacks)
            guard screenShareID == id else {
                session.stop()
                return
            }
            screenShareSession = session
            startScreenSharePrewarmIfNeeded(id: id)
        } catch {
            guard screenShareID == id else { return }
            let ns = error as NSError
            if screenShareDetail == nil {
                screenShareDetail = "stage=start err=\(ns.domain):\(ns.code)"
            }
            let resolved = error as? ScreenShareError ?? .captureFailed
            screenShareError = resolved
            if !coordinator.isForeground {
                postBackgroundFailureNotice(for: resolved)
            }
            completeScreenShareStart(id: id, result: .failed(resolved))
            clearScreenShare()
        }
    }

    private func startCapture(_ callbacks: ScreenShareCapture.Callbacks) async throws -> any ScreenShareSession {
        #if os(iOS) && canImport(WebRTC)
        try ScreenShareCapture.requireSupport()
        let slot = peerSlot
        let tracker = micTracker
        return try await ScreenShareCapture.start(video: { [weak self] buffer, frame in
            guard let id = self?.connectionID, let peer = slot.get(connectionID: id),
                  peer.videoInput.send(buffer) else { return }
            callbacks.sent(frame)
        }, microphone: { [weak self] sample in
            if let peer = slot.get(), peer.config.allowScreenTrack { peer.externalMicrophone.inject(sample) }
            if let rms = CallIdleMonitor.pcmRMS(sample),
               tracker.record(rms: rms) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.idleMonitor.recordMicrophoneActivity(rms: rms, connectionID: self.connectionID)
                }
            }
        }, onChosen: callbacks.chosen, onReady: callbacks.ready, onEnd: callbacks.ended, onDiagnostic: callbacks.diagnostic)
        #else
        throw ScreenShareError.unsupportedOS
        #endif
    }

    func clearScreenShare() {
        micTracker.reset()
        screenShareID = nil
        isScreenSharing = false
        lastScreenFrameSentAt = nil
        screenShareDismissEligible = false
        screenSharePanelDismissStarted = false
        screenShareForegroundReturnedAfterChoice = false
        screenShareControlStopped = false
        cancelScreenSharePanelDismiss(clearNotice: true)
        let prewarmTask = screenSharePrewarmTask
        screenSharePrewarmTask = nil
        let ownedPrewarm = screenShareOwnedPrewarm
        screenShareOwnedPrewarm = false
        prewarmTask?.cancel()
        if prewarmTask != nil || ownedPrewarm {
            let previousCleanup = screenSharePrewarmCleanupTask
            let cleanupID = UUID()
            screenSharePrewarmCleanupID = cleanupID
            screenSharePrewarmCleanupTask = Task { @MainActor [weak self] in
                await previousCleanup?.value
                await prewarmTask?.value
                guard let self else { return }
                if ownedPrewarm {
                    await self.closePrewarmedControlLinkBody()
                }
                if self.screenSharePrewarmCleanupID == cleanupID {
                    self.screenSharePrewarmCleanupTask = nil
                }
            }
        }
        reconnect.cancel()
        screenDial?.cancel()
        screenDial = nil
        screenShareSession?.stop()
        screenShareSession = nil
        completeScreenShareStart(id: nil, result: .cancelled)
        endScreenShareBackgroundTask()
        goalText = nil
        liveActivityText = nil
        transientNoticeTask?.cancel()
        transientNoticeTask = nil
        #if os(iOS) && canImport(ActivityKit) && canImport(AppIntents)
        liveActivityReconnecting = false
        liveActivity.end()
        #endif
    }

    func stopScreenShare() async {
        if isScreenSharing { await stop() }
        else { clearScreenShare() }
    }

    func scheduleScreenShareReconnectIfNeeded() {
        guard screenDial == nil, !stopping,
              case .reconnecting = state,
              connectionID == nil, !connecting else { return }
        let audioMode = activeAudioMode ?? savedAudioRouteMode
        let hadScreenShare = isScreenSharing
        reconnect.scheduleIfNeeded(
            canContinue: { [weak self] in
                guard let self, !self.stopping, (!hadScreenShare || self.isScreenSharing),
                      case .reconnecting = self.state, self.connectionID == nil, !self.connecting else {
                    return false
                }
                return true
            },
            attempt: { [weak self] in
                guard let self else { return false }
                try await self.startCall(audioMode: audioMode, resume: true)
                guard case .live = self.state else { return false }
                if self.reconnect.networkChangePending { self.watchCallAfterNetworkChange() }
                return true
            },
            onAttemptTimedOut: { [weak self] in
                guard let self else { return }
                self.dialID = nil
                if let id = self.coordinator.connectionID {
                    await self.coordinator.connectionFailed(connectionID: id)
                    self.publish()
                }
            },
            onGiveUp: { [weak self] in
                guard let self else { return }
                await self.coordinator.reconnectFailed()
                self.publish()
            }
        )
    }

    func startPlaceholderVideoPumpIfNeeded() {
        #if os(iOS) && canImport(WebRTC)
        guard case .live = state, placeholderVideoPump == nil else { return }
        let slot = peerSlot
        let connID = connectionID
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        let synthetic = testHarnessPlaceholderVideoConfig()
        let useButtons = synthetic.useButtons
        let videoMode = synthetic.mode
        #else
        let useButtons = false
        #endif
        let layout = ScreenVideoLayout(screenWidth: PlaceholderVideoFrame.width,
                                       screenHeight: PlaceholderVideoFrame.height)
        placeholderVideoPump = Task { [weak self] in
            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
            let buffer = Self.makeTestHarnessPlaceholderBuffer(useButtons: useButtons, mode: videoMode)
            #else
            let buffer = PlaceholderVideoFrame.makeSolidPixelBuffer()
            #endif
            while !Task.isCancelled {
                if let self, let connID, let peer = slot.get(connectionID: connID) {
                    #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                    await self.testHarness.pollPeerStats(peer)
                    #endif
                    if self.isScreenSharing {
                        let stale = self.lastScreenFrameSentAt.map { ContinuousClock.now - $0 >= .seconds(1) } ?? true
                        if stale {
                            if self.screenShareSession?.layout != nil {
                                self.screenShareSession?.resendCurrentFrame()
                            } else if let buffer, peer.videoInput.send(buffer) {
                                #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                                self.testHarness.recordVideoFrameSent()
                                #endif
                            }
                        }
                    } else if let buffer, peer.videoInput.send(buffer) {
                        if useButtons, let layout {
                            let info = ScreenFrameInfo(layout: layout, capturedAt: .now)
                            self.computerFrameSent(connectionID: connID, layout: layout,
                                                   capturedAt: info.capturedAt, ntpMilliseconds: info.ntpMilliseconds)
                        } else {
                            #if MOBILE_DESK_LOCAL_TUNNEL_TEST
                            self.testHarness.recordVideoFrameSent()
                            #endif
                        }
                    }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        #endif
    }

    func computerFrameSent(connectionID: Int, layout: ScreenVideoLayout, capturedAt: ContinuousClock.Instant,
                           ntpMilliseconds: Int64) {
        guard coordinator.connectionID == connectionID, coordinator.isUnlocked else { return }
        #if MOBILE_DESK_LOCAL_TUNNEL_TEST
        testHarness.recordVideoFrameSent()
        #endif
        commands?.frameSent(layout: layout, capturedAt: capturedAt, ntpMilliseconds: ntpMilliseconds)
    }
}

@MainActor
final class ConnectedTunnel: TunnelControlMessenger {
    typealias ChannelFactory = @MainActor (@escaping (UUID) -> TunnelPorts?) async throws -> TunnelIPC
    weak var runtime: CallRuntime?
    private let makeChannel: ChannelFactory
    private let discover: LiveControlDriver.Discover
    private let bind: ControlEngineSocket.Bind
    var vpnConnectedOverride: (@MainActor () async -> Bool)?
    private var channel: TunnelIPC?
    private var seed: ControlEngineSocket?
    private var window: (id: UUID, ports: TunnelPorts)?
    private var driver: LiveControlDriver?

    init(bind: @escaping ControlEngineSocket.Bind = ControlEngineSocket.bound,
         discover: @escaping LiveControlDriver.Discover = LiveControlDriver.discoverDevice,
         makeChannel: @escaping ChannelFactory = ConnectedTunnel.connectedChannel) {
        self.bind = bind
        self.discover = discover
        self.makeChannel = makeChannel
    }

    func isVPNConnected() async -> Bool {
        if let vpnConnectedOverride {
            return await vpnConnectedOverride()
        }
        if let channel {
            return (try? await channel.status().ready) == true
        }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return false }
        return (try? await TunnelIPC(manager: manager, ports: { _ in nil }).status().ready) == true
        #else
        return false
        #endif
    }

    private static func connectedChannel(ports: @escaping (UUID) -> TunnelPorts?) async throws -> TunnelIPC {
        #if canImport(NetworkExtension)
        guard let identifier = TunnelIPC.providerBundleIdentifier(),
              let existing = try await TunnelIPC.existing(providerBundleIdentifier: identifier)
        else { throw ControlRouteError.tunnelUnavailable }
        let manager: NETunnelProviderManager
        if existing.connection.status == .connected {
            manager = existing
        } else {
            manager = try await TunnelIPC.start(providerBundleIdentifier: identifier)
            let limit = ContinuousClock.now + .seconds(10)
            while manager.connection.status != .connected {
                guard ContinuousClock.now < limit, manager.connection.status != .invalid else {
                    throw ControlRouteError.tunnelUnavailable
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let ipc = TunnelIPC(manager: manager, ports: ports)
        Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline, manager.connection.status == .connected {
                if let current = try? await ipc.status() {
                    if TunnelIPC.shouldEnableOnDemand(tailscaleState: current.state) {
                        try? await TunnelIPC.setOnDemand(manager, enabled: true)
                        return
                    }
                    if current.state == "NeedsLogin" || current.state == "Stopped" {
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        return ipc
        #else
        throw ControlRouteError.tunnelUnavailable
        #endif
    }

    func pauseMacControl() async throws {
        if let channel {
            try await channel.setMacControlPaused(true)
            return
        }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return }
        try await TunnelIPC(manager: manager, ports: { _ in nil }).setMacControlPaused(true)
        #endif
    }

    @discardableResult
    func setCallActive(_ active: Bool) async -> Bool {
        if let channel {
            do {
                try await channel.setCallActive(active)
                return true
            } catch {
                return false
            }
        }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return false }
        do {
            try await TunnelIPC(manager: manager, ports: { _ in nil }).setCallActive(active)
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    func isProxyInnerConnected() async -> Bool {
        if let channel, let status = try? await channel.proxyStatus() {
            return status.innerConnected
        }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return false }
        return (try? await TunnelIPC(manager: manager, ports: { _ in nil }).proxyStatus().innerConnected) == true
        #else
        return false
        #endif
    }

    func controlAddresses() async -> [String] {
        if let channel, let status = try? await channel.status() { return status.controlAddresses }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return [] }
        return (try? await TunnelIPC(manager: manager, ports: { _ in nil }).status())?.controlAddresses ?? []
        #else
        return []
        #endif
    }

    func setActivityPushTokens(_ tokens: ActivityPushTokens) async {
        if let channel {
            try? await channel.setActivityPushTokens(tokens)
            return
        }
        #if os(iOS) && canImport(NetworkExtension)
        guard let id = TunnelIPC.providerBundleIdentifier(),
              let manager = try? await TunnelIPC.existing(providerBundleIdentifier: id),
              manager.connection.status == .connected else { return }
        try? await TunnelIPC(manager: manager, ports: { _ in nil }).setActivityPushTokens(tokens)
        #endif
    }

    private func openChannel() async throws -> TunnelIPC {
        try await makeChannel { [weak self] id in
            guard let window = self?.window, window.id == id else { return nil }
            return window.ports
        }
    }

    func arm(grantID: UUID, expiresAt: ContinuousClock.Instant) async throws {
        var ipc: TunnelIPC
        if let channel {
            ipc = channel
        } else {
            ipc = try await openChannel()
            channel = ipc
        }
        let status: TunnelStatus
        do {
            status = try await ipc.status()
        } catch {
            channel = nil
            ipc = try await openChannel()
            channel = ipc
            status = try await ipc.status()
        }
        guard !status.subnetConflict else { throw ControlRouteError.subnetConflict }
        guard status.ready else { throw ControlRouteError.tunnelUnavailable }
        let armedForCall: Bool
        if case .armed(grantID, _, expiresAt, true) = runtime?.coordinator.controlState {
            armedForCall = true
        } else {
            armedForCall = runtime?.isPrewarmedControlGrant(grantID, expiresAt: expiresAt) == true
        }
        guard armedForCall, window == nil else { throw ControlRouteError.invalidGrant }
        let initial = try ControlEngineSocket.controlSeed(bind: bind)
        seed = initial.socket
        let pair = initial.ports
        guard pair.isValid else { throw ControlRouteError.invalidGrant }
        window = (grantID, pair)
        try await ipc.open(grantID: grantID, expiresAt: expiresAt, purpose: .deviceControl)
    }

    func attach(_ driver: LiveControlDriver, grantID: UUID) {
        guard let channel, let window, window.id == grantID else { return }
        self.driver = driver
        driver.bind(channel: channel, grantID: grantID, discover: discover)
    }

    func disarm(grantID: UUID) async {
        guard window?.id == grantID else { return }
        let previous = driver
        driver = nil
        window = nil
        seed?.closeSocket()
        seed = nil
        await previous?.close()
        await channel?.disarm(grantID: grantID)
    }
}
