import Foundation
#if os(iOS) && canImport(AppIntents)
import AppIntents
#endif

enum CallIntentOutcome: Sendable, Equatable, CaseIterable {
    case started
    case startedVoiceOnly
    case alreadyActive
    case pickerAlreadyOpen
    case waitingAirplaneMode
    case preparingControlLink
    case ended
    case cancelledPrep
    case alreadyIdle
}

enum CallSetupDestination: Sendable, Equatable {
    case signIn
    case microphone
    case enrollment
    case callAISelector
}

enum CallIntentDialog {
    static func localizationKey(for outcome: CallIntentOutcome) -> StaticString {
        switch outcome {
        case .started: "intentOutcomeStarted"
        case .startedVoiceOnly: "intentOutcomeStartedVoiceOnly"
        case .alreadyActive: "intentOutcomeAlreadyActive"
        case .pickerAlreadyOpen: "intentOutcomePickerAlreadyOpen"
        case .waitingAirplaneMode: "intentOutcomeWaitingAirplaneMode"
        case .preparingControlLink: "intentOutcomePreparingControlLink"
        case .ended: "intentOutcomeEnded"
        case .cancelledPrep: "intentOutcomeCancelledPrep"
        case .alreadyIdle: "intentOutcomeAlreadyIdle"
        }
    }

    private static func defaultText(for outcome: CallIntentOutcome) -> String {
        switch outcome {
        case .started: "화면 공유 통화를 시작했습니다."
        case .startedVoiceOnly: "음성 통화를 시작했습니다."
        case .alreadyActive: "이미 통화 중입니다."
        case .pickerAlreadyOpen: "화면 공유 선택 창이 이미 열려 있습니다."
        case .waitingAirplaneMode: "비행기 모드를 잠깐 켜 주세요."
        case .preparingControlLink: "기기 제어 연결을 준비하고 있습니다."
        case .ended: "통화를 끝냈습니다."
        case .cancelledPrep: "통화 준비를 취소했습니다."
        case .alreadyIdle: "진행 중인 통화가 없습니다."
        }
    }

    static func text(for outcome: CallIntentOutcome) -> String {
        AppStrings.text(localizationKey(for: outcome), defaultValue: defaultText(for: outcome))
    }

    #if os(iOS) && canImport(AppIntents)
    @available(iOS 17.0, *)
    static func resource(for outcome: CallIntentOutcome) -> LocalizedStringResource {
        LocalizedStringResource(
            localizationKey(for: outcome),
            defaultValue: String.LocalizationValue(defaultText(for: outcome))
        )
    }
    #endif
}

enum CallIntentError: Error, Sendable, Equatable, CaseIterable {
    case unavailable
    case notSignedIn
    case accountRestoreFailed
    case microphoneDenied
    case microphoneRequired
    case fullScreenRequired
    case outputTimeout
    case notEnrolled
    case pcBridgeUnreachable
    case pcAgentNotSelected
    case deviceLocked
    case noInternet
    case failed

    var setupDestination: CallSetupDestination? {
        switch self {
        case .notSignedIn:
            .signIn
        case .microphoneDenied:
            .microphone
        case .notEnrolled:
            .enrollment
        case .pcBridgeUnreachable, .pcAgentNotSelected:
            .callAISelector
        case .unavailable, .accountRestoreFailed, .microphoneRequired,
             .fullScreenRequired, .outputTimeout, .deviceLocked, .noInternet, .failed:
            nil
        }
    }

    var requiresForegroundSetup: Bool {
        setupDestination != nil
    }

    var localizationKey: StaticString {
        switch self {
        case .unavailable: "intentErrorUnavailable"
        case .notSignedIn: "intentErrorNotSignedIn"
        case .accountRestoreFailed: "intentErrorAccountRestoreFailed"
        case .microphoneDenied: "intentErrorMicrophoneDenied"
        case .microphoneRequired: "intentErrorMicrophoneRequired"
        case .fullScreenRequired: "intentErrorFullScreenRequired"
        case .outputTimeout: "intentErrorOutputTimeout"
        case .notEnrolled: "intentErrorNotEnrolled"
        case .pcBridgeUnreachable: "intentErrorPCBridgeUnreachable"
        case .pcAgentNotSelected: "intentErrorPCAgentNotSelected"
        case .deviceLocked: "intentErrorDeviceLocked"
        case .noInternet: "intentErrorNoInternet"
        case .failed: "intentErrorFailed"
        }
    }

    private var defaultMessage: String {
        switch self {
        case .unavailable: "지금은 통화를 시작할 수 없습니다."
        case .notSignedIn: "ChatGPT 로그인이 필요합니다. Mobile Desk에서 로그인해 주세요."
        case .accountRestoreFailed: "계정 정보를 불러오지 못했습니다. Mobile Desk를 열어 확인해 주세요."
        case .microphoneDenied: "마이크 권한이 필요합니다. Mobile Desk에서 마이크 권한을 허용해 주세요."
        case .microphoneRequired: "화면 공유에서 마이크를 켜야 통화를 시작할 수 있습니다."
        case .fullScreenRequired: "전체 화면 공유를 선택해야 통화를 시작할 수 있습니다."
        case .outputTimeout: "화면 공유 시작 시간이 지났습니다. 다시 시도해 주세요."
        case .notEnrolled: "기기 등록이 필요합니다. Mobile Desk 설정에서 기기를 등록해 주세요."
        case .pcBridgeUnreachable: "맥북에 연결되지 않습니다. ChatGPT로 통화하거나 맥북이 켜져 있는지 확인해 주세요."
        case .pcAgentNotSelected: "통화할 PC 에이전트가 선택되지 않았습니다. Mobile Desk에서 에이전트를 골라 주세요."
        case .deviceLocked: "기기 잠금을 먼저 풀어 주세요."
        case .noInternet: "인터넷 연결을 기다렸지만 돌아오지 않았습니다."
        case .failed: "통화 요청을 처리하지 못했습니다."
        }
    }

    var message: String {
        AppStrings.text(localizationKey, defaultValue: defaultMessage)
    }
}

final class CallIntentBus: @unchecked Sendable {
    struct Handlers: Sendable {
        let checkWiFi: @Sendable () async -> Bool
        let prepareControlLink: @MainActor @Sendable (Duration?) async -> Bool
        let waitForControlLink: @MainActor @Sendable (Duration?) async -> Bool
        let startCall: @MainActor @Sendable (Bool) async throws -> CallIntentOutcome
        let endCall: @MainActor @Sendable () async -> CallIntentOutcome
        let toggleCall: @MainActor @Sendable (Bool) async throws -> CallIntentOutcome
        let isCallActive: @MainActor @Sendable () -> Bool
        let notifyBackgroundFailure: @MainActor @Sendable (String) -> Void
    }

    static let shared = CallIntentBus()
    private let lock = NSLock()
    private var handlers: Handlers?
    private var waiters: [UUID: CheckedContinuation<Handlers?, Never>] = [:]

    func register(_ handlers: Handlers) {
        let pending = lock.withLock { () -> [CheckedContinuation<Handlers?, Never>] in
            self.handlers = handlers
            let current = Array(waiters.values)
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume(returning: handlers) }
    }

    func clear() {
        let pending = lock.withLock { () -> [CheckedContinuation<Handlers?, Never>] in
            self.handlers = nil
            let current = Array(waiters.values)
            waiters.removeAll()
            return current
        }
        for waiter in pending { waiter.resume(returning: nil) }
    }

    private func resolveHandlers(timeout: Duration = .seconds(2)) async -> Handlers? {
        if let existing = lock.withLock({ handlers }) {
            return existing
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let existing = lock.withLock { () -> Handlers? in
                    if let current = handlers { return current }
                    waiters[id] = continuation
                    return nil
                }
                if let existing {
                    continuation.resume(returning: existing)
                    return
                }
                Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    let target = self?.lock.withLock { self?.waiters.removeValue(forKey: id) }
                    target?.resume(returning: self?.lock.withLock { self?.handlers })
                }
            }
        } onCancel: { [weak self] in
            let target = self?.lock.withLock { self?.waiters.removeValue(forKey: id) }
            target?.resume(returning: nil)
        }
    }

    func checkWiFi() async -> Bool {
        if let handler = lock.withLock({ handlers?.checkWiFi }) {
            return await handler()
        }
        #if canImport(Network)
        return await SystemNetworkPathMonitor.snapshot().isWiFiConnected
        #else
        return false
        #endif
    }

    func prepareControlLink(timeout: Duration? = nil) async -> Bool {
        guard let resolved = await resolveHandlers() else { return false }
        return await resolved.prepareControlLink(timeout)
    }

    func waitForControlLink(timeout: Duration? = nil) async -> Bool {
        guard let resolved = await resolveHandlers() else { return false }
        return await resolved.waitForControlLink(timeout)
    }

    func startCall(includeScreenShare: Bool = true) async throws -> CallIntentOutcome {
        guard let resolved = await resolveHandlers() else { throw CallIntentError.unavailable }
        return try await resolved.startCall(includeScreenShare)
    }

    func endCall() async throws -> CallIntentOutcome {
        guard let resolved = await resolveHandlers() else { throw CallIntentError.unavailable }
        return await resolved.endCall()
    }

    func toggleCall(includeScreenShare: Bool = true) async throws -> CallIntentOutcome {
        guard let resolved = await resolveHandlers() else { throw CallIntentError.unavailable }
        return try await resolved.toggleCall(includeScreenShare)
    }

    func isCallActive() async -> Bool {
        guard let resolved = await resolveHandlers(timeout: .milliseconds(300)) else { return false }
        return await resolved.isCallActive()
    }

    func notifyBackgroundFailure(_ message: String) async {
        guard let resolved = await resolveHandlers(timeout: .milliseconds(300)) else { return }
        await resolved.notifyBackgroundFailure(message)
    }
}

#if os(iOS) && canImport(AppIntents)
@available(iOS 17.0, *)
extension CallIntentError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(
            localizationKey,
            defaultValue: String.LocalizationValue(defaultMessage)
        )
    }
}

@available(iOS 17.0, *)
private extension AppIntent {
    func performCallAction(
        _ action: () async throws -> CallIntentOutcome
    ) async throws -> some IntentResult & ProvidesDialog {
        do {
            let outcome = try await action()
            let dialog = IntentDialog(CallIntentDialog.resource(for: outcome))
            return .result(dialog: dialog)
        } catch let intentError as CallIntentError {
            if intentError.requiresForegroundSetup {
                if #available(iOS 26.0, *),
                   systemContext.currentMode != .foreground,
                   systemContext.currentMode.canContinueInForeground {
                    let dialog = IntentDialog(intentError.localizedStringResource)
                    do {
                        try await continueInForeground(dialog, alwaysConfirm: false)
                    } catch {
                        await CallIntentBus.shared.notifyBackgroundFailure(intentError.message)
                    }
                } else {
                    await CallIntentBus.shared.notifyBackgroundFailure(intentError.message)
                }
            } else {
                await CallIntentBus.shared.notifyBackgroundFailure(intentError.message)
            }
            throw intentError
        }
    }
}

@available(iOS 17.0, *)
struct CheckWiFiIntent: AppIntent {
    static let title: LocalizedStringResource = "intentCheckWiFiTitle"
    static let description = IntentDescription("intentCheckWiFiDescription")
    static let openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let connected = await CallIntentBus.shared.checkWiFi()
        let dialog = IntentDialog(
            connected
                ? LocalizedStringResource("intentWiFiConnected", defaultValue: "와이파이에 연결돼 있습니다.")
                : LocalizedStringResource("intentWiFiDisconnected", defaultValue: "와이파이에 연결돼 있지 않습니다.")
        )
        return .result(value: connected, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct PrepareControlLinkIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intentPrepareControlLinkTitle"
    static let description = IntentDescription("intentPrepareControlLinkDescription")
    static let openAppWhenRun = false

    @Parameter(title: "intentTimeoutSecondsTitle")
    var timeoutSeconds: Int?

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let timeout: Duration? = timeoutSeconds.flatMap { $0 > 0 ? .seconds($0) : nil }
        let ready = await CallIntentBus.shared.prepareControlLink(timeout: timeout)
        let dialog = IntentDialog(
            ready
                ? LocalizedStringResource("intentControlLinkReady", defaultValue: "연결됐습니다. 비행기 모드를 꺼도 됩니다.")
                : LocalizedStringResource("intentControlLinkPrepareFailed", defaultValue: "기기 제어 연결을 열지 못했습니다.")
        )
        return .result(value: ready, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct WaitForControlLinkIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intentWaitForControlLinkTitle"
    static let description = IntentDescription("intentWaitForControlLinkDescription")
    static let openAppWhenRun = false

    @Parameter(title: "intentTimeoutSecondsTitle")
    var timeoutSeconds: Int?

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let timeout: Duration? = timeoutSeconds.flatMap { $0 > 0 ? .seconds($0) : nil }
        let ready = await CallIntentBus.shared.waitForControlLink(timeout: timeout)
        let dialog = IntentDialog(
            ready
                ? LocalizedStringResource("intentControlLinkReady", defaultValue: "연결됐습니다. 비행기 모드를 꺼도 됩니다.")
                : LocalizedStringResource("intentControlLinkWaitFailed", defaultValue: "기기 제어 연결을 확인하지 못했습니다.")
        )
        return .result(value: ready, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct StartCallIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "intentStartCallTitle"
    static let description = IntentDescription("intentStartCallDescription")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await performCallAction {
            try await CallIntentBus.shared.startCall(includeScreenShare: true)
        }
    }
}

@available(iOS 17.0, *)
struct StartScreenShareCallIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "intentStartScreenShareCallTitle"
    static let description = IntentDescription("intentStartCallDescription")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await performCallAction {
            try await CallIntentBus.shared.startCall(includeScreenShare: true)
        }
    }
}

@available(iOS 17.0, *)
struct EndCallIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intentEndCallTitle"
    static let description = IntentDescription("intentEndCallDescription")
    static let openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = try await CallIntentBus.shared.endCall()
        return .result(dialog: IntentDialog(CallIntentDialog.resource(for: outcome)))
    }
}

@available(iOS 17.0, *)
struct ToggleCallIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "intentToggleCallTitle"
    static let description = IntentDescription("intentToggleCallDescription")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await performCallAction {
            try await CallIntentBus.shared.toggleCall(includeScreenShare: true)
        }
    }
}
#endif
