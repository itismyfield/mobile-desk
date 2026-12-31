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
    static func text(for outcome: CallIntentOutcome) -> String {
        switch outcome {
        case .started:
            "화면 공유 통화를 시작했습니다."
        case .startedVoiceOnly:
            "음성 통화를 시작했습니다."
        case .alreadyActive:
            "이미 통화 중입니다."
        case .pickerAlreadyOpen:
            "화면 공유 선택 창이 이미 열려 있습니다."
        case .waitingAirplaneMode:
            "비행기 모드를 잠깐 켜 주세요."
        case .preparingControlLink:
            "기기 제어 연결을 준비하고 있습니다."
        case .ended:
            "통화를 끝냈습니다."
        case .cancelledPrep:
            "통화 준비를 취소했습니다."
        case .alreadyIdle:
            "진행 중인 통화가 없습니다."
        }
    }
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

    var message: String {
        switch self {
        case .unavailable:
            "지금은 통화를 시작할 수 없습니다."
        case .notSignedIn:
            "ChatGPT 로그인이 필요합니다. Mobile Desk에서 로그인해 주세요."
        case .accountRestoreFailed:
            "계정 정보를 불러오지 못했습니다. Mobile Desk를 열어 확인해 주세요."
        case .microphoneDenied:
            "마이크 권한이 필요합니다. Mobile Desk에서 마이크 권한을 허용해 주세요."
        case .microphoneRequired:
            "화면 공유에서 마이크를 켜야 통화를 시작할 수 있습니다."
        case .fullScreenRequired:
            "전체 화면 공유를 선택해야 통화를 시작할 수 있습니다."
        case .outputTimeout:
            "화면 공유 시작 시간이 지났습니다. 다시 시도해 주세요."
        case .notEnrolled:
            "기기 등록이 필요합니다. Mobile Desk 설정에서 기기를 등록해 주세요."
        case .pcBridgeUnreachable:
            "맥북에 연결되지 않습니다. ChatGPT로 통화하거나 맥북이 켜져 있는지 확인해 주세요."
        case .pcAgentNotSelected:
            "통화할 PC 에이전트가 선택되지 않았습니다. Mobile Desk에서 에이전트를 골라 주세요."
        case .deviceLocked:
            "기기 잠금을 먼저 풀어 주세요."
        case .noInternet:
            "인터넷 연결을 기다렸지만 돌아오지 않았습니다."
        case .failed:
            "통화 요청을 처리하지 못했습니다."
        }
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
        LocalizedStringResource(stringLiteral: message)
    }
}

@available(iOS 17.0, *)
private extension AppIntent {
    func performCallAction(
        _ action: () async throws -> CallIntentOutcome
    ) async throws -> some IntentResult & ProvidesDialog {
        do {
            let outcome = try await action()
            let text = CallIntentDialog.text(for: outcome)
            let dialog = IntentDialog(LocalizedStringResource(stringLiteral: text))
            return .result(dialog: dialog)
        } catch let intentError as CallIntentError {
            if intentError.requiresForegroundSetup {
                if #available(iOS 26.0, *),
                   systemContext.currentMode != .foreground,
                   systemContext.currentMode.canContinueInForeground {
                    let dialog = IntentDialog(LocalizedStringResource(stringLiteral: intentError.message))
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
    static let title: LocalizedStringResource = "와이파이 연결 확인"
    static let description = IntentDescription("현재 와이파이에 연결돼 있는지 확인합니다.")
    static let openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let connected = await CallIntentBus.shared.checkWiFi()
        let dialog: IntentDialog = connected
            ? "와이파이에 연결돼 있습니다."
            : "와이파이에 연결돼 있지 않습니다."
        return .result(value: connected, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct PrepareControlLinkIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "기기 제어 연결 준비"
    static let description = IntentDescription("비행기 모드나 와이파이에서 기기 제어 연결을 먼저 엽니다.")
    static let openAppWhenRun = false

    @Parameter(title: "대기 시간(초)")
    var timeoutSeconds: Int?

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let timeout: Duration? = timeoutSeconds.flatMap { $0 > 0 ? .seconds($0) : nil }
        let ready = await CallIntentBus.shared.prepareControlLink(timeout: timeout)
        let dialog: IntentDialog = ready
            ? "연결됐습니다. 비행기 모드를 꺼도 됩니다."
            : "기기 제어 연결을 열지 못했습니다."
        return .result(value: ready, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct WaitForControlLinkIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "기기 제어 연결 대기"
    static let description = IntentDescription("기기 제어 연결이 열릴 때까지 기다립니다.")
    static let openAppWhenRun = false

    @Parameter(title: "대기 시간(초)")
    var timeoutSeconds: Int?

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let timeout: Duration? = timeoutSeconds.flatMap { $0 > 0 ? .seconds($0) : nil }
        let ready = await CallIntentBus.shared.waitForControlLink(timeout: timeout)
        let dialog: IntentDialog = ready
            ? "연결됐습니다. 비행기 모드를 꺼도 됩니다."
            : "기기 제어 연결을 확인하지 못했습니다."
        return .result(value: ready, dialog: dialog)
    }
}

@available(iOS 17.0, *)
struct StartCallIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "통화 시작"
    static let description = IntentDescription("앱을 열지 않고 화면 공유와 기기 제어로 Mobile Desk 통화를 시작합니다.")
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
    static let title: LocalizedStringResource = "화면 공유 통화 시작"
    static let description = IntentDescription("앱을 열지 않고 화면 공유와 기기 제어로 Mobile Desk 통화를 시작합니다.")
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
    static let title: LocalizedStringResource = "통화 종료"
    static let description = IntentDescription("진행 중인 Mobile Desk 통화를 끝냅니다.")
    static let openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = try await CallIntentBus.shared.endCall()
        let text = CallIntentDialog.text(for: outcome)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}

@available(iOS 17.0, *)
struct ToggleCallIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "통화 전환"
    static let description = IntentDescription("통화 중이면 끝내고, 대기 중이면 앱을 열지 않고 화면 공유와 기기 제어 통화를 시작합니다.")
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
