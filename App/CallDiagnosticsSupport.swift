import Foundation
#if canImport(NetworkExtension)
import NetworkExtension
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit)
import UIKit
#endif

enum DiagnosticErrorCode: String, Sendable, Equatable, CaseIterable {
    case authRequired = "MD-AUTH-01"
    case authSignInFailed = "MD-AUTH-02"
    case authReadFailed = "MD-AUTH-03"
    case microphoneDenied = "MD-MIC-01"
    case profileTooLong = "MD-CFG-01"
    case profileReadFailed = "MD-CFG-02"
    case callConnectionFailed = "MD-NET-01"
    case callUnavailable = "MD-NET-02"
    case pcBridgeUnreachable = "MD-NET-03"
    case screenSharePermission = "MD-SCR-01"
    case screenShareFailed = "MD-SCR-02"
    case screenShareUnsupported = "MD-SCR-03"
    case vpnPermissionOrConfig = "MD-VPN-01"
    case vpnTunnelUnavailable = "MD-VPN-02"
    case vpnSubnetConflict = "MD-VPN-03"
    case vpnLoginTimeout = "MD-VPN-04"
    case vpnOperationFailed = "MD-VPN-05"
    case enrollmentUnsupported = "MD-CTL-01"
    case enrollmentBackgroundUnavailable = "MD-CTL-02"
    case enrollmentExpired = "MD-CTL-03"
    case enrollmentRejected = "MD-CTL-04"
    case enrollmentStorageFailed = "MD-CTL-05"
    case enrollmentCancelled = "MD-CTL-06"
    case enrollmentBusy = "MD-CTL-07"

    static func forCallError(_ error: Error) -> DiagnosticErrorCode? {
        switch error {
        case is CancellationError:
            return nil
        case CallInstructionError.tooLong, CallProfileError.tooLong:
            return .profileTooLong
        case is CallProfileError:
            return .profileReadFailed
        case CallRuntime.Failure.microphoneDenied:
            return .microphoneDenied
        case CallRuntime.Failure.unavailable, CallRuntime.Failure.busy:
            return .callUnavailable
        case CallRuntime.Failure.pcBridgeUnreachable, CallRuntime.Failure.pcAgentNotSelected:
            return .pcBridgeUnreachable
        case SkydiveAuthError.unauthorized, SkydiveAuthError.accountChanged, SkydiveAccountError.unauthorized:
            return .authRequired
        case SkydiveAuthError.storage:
            return .authReadFailed
        case is SkydiveAuthError, is SkydiveOAuthError:
            return .authSignInFailed
        case is SkydiveAccountError:
            return .callConnectionFailed
        case let screenError as ScreenShareError:
            return forScreenShareError(screenError)
        case let routeError as ControlRouteError:
            return forControlRouteError(routeError)
        default:
            return .callConnectionFailed
        }
    }

    static func forScreenShareError(_ error: ScreenShareError) -> DiagnosticErrorCode? {
        switch error {
        case .cancelled, .stopped:
            return nil
        case .microphoneDenied:
            return .microphoneDenied
        case .microphoneRequired, .fullScreenRequired:
            return .screenSharePermission
        case .unsupportedOS:
            return .screenShareUnsupported
        case .captureFailed, .outputTimeout:
            return .screenShareFailed
        }
    }

    static func forEnrollmentIssue(_ issue: ControlEnrollmentIssue) -> DiagnosticErrorCode {
        switch issue {
        case .unsupported: return .enrollmentUnsupported
        case .backgroundUnavailable: return .enrollmentBackgroundUnavailable
        case .expired: return .enrollmentExpired
        case .cancelled: return .enrollmentCancelled
        case .rejected: return .enrollmentRejected
        case .storageFailed: return .enrollmentStorageFailed
        case .busy: return .enrollmentBusy
        }
    }

    static func forControlRouteError(_ error: ControlRouteError) -> DiagnosticErrorCode {
        switch error {
        case .subnetConflict: return .vpnSubnetConflict
        case .tunnelUnavailable: return .vpnTunnelUnavailable
        case .vpnConflict: return .vpnPermissionOrConfig
        case .expired, .invalidGrant, .routeBusy: return .vpnOperationFailed
        }
    }

    static func forVPNError(_ error: Error, saving: Bool = false) -> DiagnosticErrorCode {
        if let routeError = error as? ControlRouteError {
            return forControlRouteError(routeError)
        }
        #if canImport(NetworkExtension)
        if let vpnError = error as? NEVPNError {
            switch vpnError.code {
            case .configurationReadWriteFailed, .configurationDisabled,
                 .configurationInvalid, .configurationStale, .configurationUnknown:
                return .vpnPermissionOrConfig
            case .connectionFailed:
                return .vpnTunnelUnavailable
            @unknown default:
                return .vpnOperationFailed
            }
        }
        #endif
        _ = saving
        return .vpnOperationFailed
    }

    func troubleshootingSteps(locale: Locale) -> [String] {
        let ko = locale.language.languageCode?.identifier == "ko"
        switch self {
        case .authRequired:
            return ko ? [
                "아래 계정 항목에서 ChatGPT에 다시 로그인하세요.",
                "로그인 뒤 통화를 다시 시작하세요."
            ] : [
                "Sign in to ChatGPT again in the account section below.",
                "Start the call again after signing in."
            ]
        case .authSignInFailed:
            return ko ? [
                "네트워크 연결을 확인한 뒤 로그인을 다시 누르세요.",
                "브라우저 창이 닫혔다면 로그인 화면에서 승인을 마치세요."
            ] : [
                "Check your network connection and tap Sign in again.",
                "If the browser window closed early, complete approval on the sign-in page."
            ]
        case .authReadFailed:
            return ko ? [
                "기기 잠금을 푼 뒤 통화 탭을 다시 여세요.",
                "계속 읽지 못하면 아래에서 다시 로그인하세요."
            ] : [
                "Unlock this device, then open the Call tab again.",
                "If it still can’t be read, sign in again below."
            ]
        case .microphoneDenied:
            return ko ? [
                "iOS 설정 › 개인정보 보호 및 보안 › 마이크에서 Mobile Desk를 켜세요.",
                "앱으로 돌아와 통화를 다시 시작하세요."
            ] : [
                "Turn on Mobile Desk in iOS Settings › Privacy & Security › Microphone.",
                "Return to the app and start the call again."
            ]
        case .profileTooLong:
            return ko ? [
                "스킬 탭에서 개인 지침을 줄이거나 쓰지 않는 스킬을 끄세요.",
                "저장한 뒤 통화를 다시 시작하세요."
            ] : [
                "Shorten your system prompt or turn off unused skills in the Skills tab.",
                "Save your changes and start the call again."
            ]
        case .profileReadFailed:
            return ko ? [
                "기기 잠금을 푼 뒤 앱을 다시 여세요.",
                "계속 열리지 않으면 저장 공간이 남아 있는지 확인하세요."
            ] : [
                "Unlock this device and reopen the app.",
                "If settings still fail to load, check available storage."
            ]
        case .callConnectionFailed:
            return ko ? [
                "Wi-Fi나 셀룰러 연결 상태를 확인하세요.",
                "다른 VPN을 쓰고 있다면 잠시 끄고 다시 연결하세요.",
                "같은 오류가 반복되면 진단 기록을 복사해 남겨 두세요."
            ] : [
                "Check your Wi-Fi or cellular connection.",
                "If another VPN is active, turn it off and try connecting again.",
                "If the error repeats, copy diagnostics for troubleshooting."
            ]
        case .callUnavailable:
            return ko ? [
                "진행 중인 통화나 화면 공유가 끝날 때까지 잠시 기다리세요.",
                "오프라인 미리보기 빌드라면 실시간 통화 기능이 포함된 빌드로 설치하세요."
            ] : [
                "Wait for any active call or screen share to finish.",
                "If this is an offline preview build, install a build with live calling enabled."
            ]
        case .pcBridgeUnreachable:
            return ko ? [
                "Mac이 켜져 있고 모바일 브리지가 실행 중인지 확인하세요.",
                "바로 통화하려면 통화할 AI에서 ChatGPT로 전환하세요."
            ] : [
                "Check that your Mac is awake and the mobile call bridge is running.",
                "Switch to ChatGPT in Call AI selector if you want to call right away."
            ]
        case .screenSharePermission:
            return ko ? [
                "화면 공유 시작을 다시 누르세요.",
                "선택 창에서 전체 화면을 고르고 마이크를 켠 뒤 시작하세요."
            ] : [
                "Tap Start screen share again.",
                "Choose Full Screen and turn on the microphone in the picker."
            ]
        case .screenShareFailed:
            return ko ? [
                "화면 공유를 멈춘 뒤 다시 시작하세요.",
                "화면 잠금이 켜지지 않게 두고 네트워크 연결을 확인하세요.",
                "계속 끊기면 진단 기록을 복사해 확인하세요."
            ] : [
                "Stop screen share and start it again.",
                "Keep the device unlocked and verify your network connection.",
                "If it keeps dropping, copy diagnostics to inspect the state."
            ]
        case .screenShareUnsupported:
            return ko ? [
                "iOS 또는 iPadOS 27 이상이 설치된 기기인지 확인하세요."
            ] : [
                "Verify this device is running iOS or iPadOS 27 or later."
            ]
        case .vpnPermissionOrConfig:
            return ko ? [
                "iOS 설정 › VPN에서 Mobile Desk VPN이 켜져 있는지 확인하세요.",
                "권한 창이 뜨면 허용을 누른 뒤 새로고침하세요."
            ] : [
                "Check that Mobile Desk VPN is enabled in iOS Settings › VPN.",
                "Allow the VPN configuration prompt when shown, then tap Refresh."
            ]
        case .vpnTunnelUnavailable:
            return ko ? [
                "VPN 시작을 눌러 터널 연결을 다시 시도하세요.",
                "다른 VPN이 켜져 있다면 끄고 잠시 뒤 새로고침하세요.",
                "계속 연결되지 않으면 진단 기록을 복사해 확인하세요."
            ] : [
                "Tap Start VPN to reconnect the tunnel.",
                "Turn off any other active VPN and tap Refresh.",
                "If the tunnel still will not connect, copy diagnostics."
            ]
        case .vpnSubnetConflict:
            return ko ? [
                "현재 Wi-Fi 대역이 로컬 제어 대역(10.7.0.1/2)과 겹칩니다.",
                "다른 Wi-Fi나 셀룰러로 바꾼 뒤 새로고침하세요."
            ] : [
                "The current Wi-Fi subnet conflicts with the local control route (10.7.0.1/2).",
                "Switch to a different Wi-Fi network or cellular data, then tap Refresh."
            ]
        case .vpnLoginTimeout:
            return ko ? [
                "네트워크 연결을 확인한 뒤 Tailscale 로그인을 다시 누르세요.",
                "열린 브라우저에서 로그인을 마치면 앱으로 돌아오세요."
            ] : [
                "Check your network connection and tap Sign in to Tailscale again.",
                "Complete sign-in in the browser window, then return to the app."
            ]
        case .vpnOperationFailed:
            return ko ? [
                "새로고침을 눌러 현재 VPN 상태를 다시 확인하세요.",
                "계속 실패하면 VPN을 껐다가 다시 켜세요."
            ] : [
                "Tap Refresh to check the current VPN status.",
                "If it keeps failing, stop the VPN and start it again."
            ]
        case .enrollmentUnsupported:
            return ko ? [
                "iOS 또는 iPadOS 27 이상과 기기 제어 엔진이 포함된 앱인지 확인하세요."
            ] : [
                "Verify this device runs iOS or iPadOS 27 or later with the control engine linked."
            ]
        case .enrollmentBackgroundUnavailable:
            return ko ? [
                "iOS 설정 › 일반 › 백그라운드 앱 새로고침을 확인하세요.",
                "잠시 뒤 기기 등록 시작을 다시 누르세요."
            ] : [
                "Check Background App Refresh in iOS Settings › General.",
                "Wait a moment and tap Start Device Enrollment again."
            ]
        case .enrollmentExpired:
            return ko ? [
                "기기 등록 시작을 다시 누르세요.",
                "4분 안에 설정 › 개인정보 보호 및 보안 › 개발자 모드에서 페어링을 마치세요."
            ] : [
                "Tap Start Device Enrollment again.",
                "Finish pairing in Settings › Privacy & Security › Developer Mode within 4 minutes."
            ]
        case .enrollmentRejected:
            return ko ? [
                "기기가 Wi-Fi에 연결돼 있는지 확인하세요.",
                "iOS 설정 › Mobile Desk에서 로컬 네트워크 권한을 켜세요.",
                "개발자 모드에서 페어링을 허용하고 기기 암호를 입력하세요."
            ] : [
                "Make sure this device is connected to Wi-Fi.",
                "Turn on Local Network access in iOS Settings › Mobile Desk.",
                "Allow pairing in Developer Mode and enter your device passcode."
            ]
        case .enrollmentStorageFailed:
            return ko ? [
                "기기 잠금을 푼 뒤 등록 상태 다시 확인을 누르세요.",
                "앱을 다시 설치했다면 기기 등록 지우기를 먼저 누른 뒤 새로 등록하세요."
            ] : [
                "Unlock this device and tap Check Enrollment Status Again.",
                "If you reinstalled the app, tap Delete Device Enrollment first, then enroll again."
            ]
        case .enrollmentCancelled:
            return ko ? [
                "등록을 진행하려면 기기 등록 시작을 다시 누르세요."
            ] : [
                "Tap Start Device Enrollment again when ready."
            ]
        case .enrollmentBusy:
            return ko ? [
                "진행 중인 등록이 끝날 때까지 기다리거나 등록 취소를 누르세요."
            ] : [
                "Wait for the active enrollment to finish or tap Cancel Enrollment."
            ]
        }
    }
}

struct AppBuildIdentity: Sendable, Equatable {
    let marketingVersion: String
    let buildVersion: String
    let commit: String?

    init(marketingVersion: String = "0.0", buildVersion: String, commit: String? = nil) {
        self.marketingVersion = DiagnosticSnapshot.sanitizeVersionToken(marketingVersion, fallback: "0.0")
        self.buildVersion = DiagnosticSnapshot.sanitizeVersionToken(buildVersion, fallback: "0")
        self.commit = Self.sanitizeCommit(commit)
    }

    static func current(bundle: Bundle = .main) -> AppBuildIdentity {
        let info = bundle.infoDictionary
        return AppBuildIdentity(
            marketingVersion: info?["CFBundleShortVersionString"] as? String ?? "0.0",
            buildVersion: info?["CFBundleVersion"] as? String ?? "0",
            commit: info?["MobileDeskCommit"] as? String
        )
    }

    var formattedBuild: String {
        Self.formatBuildVersion(buildVersion)
    }

    var formattedSummary: String {
        if let commit {
            return "\(formattedBuild) · \(commit)"
        }
        return formattedBuild
    }

    func settingsFooter(locale: Locale) -> String {
        let prefix = locale.language.languageCode?.identifier == "ko" ? "버전" : "Version"
        return "\(prefix) \(formattedSummary)"
    }

    static func formatBuildVersion(_ raw: String) -> String {
        let sanitized = DiagnosticSnapshot.sanitizeVersionToken(raw, fallback: "0")
        let bytes = Array(sanitized.utf8)
        guard bytes.count == 10, bytes.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            return sanitized
        }
        let month = Int(bytes[2] - 48) * 10 + Int(bytes[3] - 48)
        let day = Int(bytes[4] - 48) * 10 + Int(bytes[5] - 48)
        let hour = Int(bytes[6] - 48) * 10 + Int(bytes[7] - 48)
        let minute = Int(bytes[8] - 48) * 10 + Int(bytes[9] - 48)
        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute) else {
            return sanitized
        }
        let chars = Array(sanitized)
        let mm = String(chars[2..<4])
        let dd = String(chars[4..<6])
        let hh = String(chars[6..<8])
        let min = String(chars[8..<10])
        return "\(mm)/\(dd) \(hh):\(min)"
    }

    static func sanitizeCommit(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.lowercased() != "dev",
              trimmed.count <= 16,
              !DiagnosticSnapshot.containsSensitivePattern(trimmed),
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 90) ||
                  ($0.value >= 97 && $0.value <= 122) ||
                  $0 == "-" || $0 == "_"
              }) else {
            return nil
        }
        return trimmed
    }
}

struct DiagnosticSnapshot: Sendable, Equatable {
    enum Surface: String, Sendable, Equatable {
        case call
        case tailscaleVPN = "tailscale_vpn"
        case deviceEnrollment = "device_enrollment"
    }

    enum CallStateLabel: String, Sendable, Equatable {
        case idle
        case connecting
        case live
        case reconnecting
        case endedOwnerStop = "ended_owner_stop"
        case endedRemote = "ended_remote"
        case endedConnectionFailed = "ended_connection_failed"
        case endedAudioInterrupted = "ended_audio_interrupted"
        case endedRouteLost = "ended_route_lost"

        init(_ state: CallSessionState) {
            switch state {
            case .idle: self = .idle
            case .connecting: self = .connecting
            case .live: self = .live
            case .reconnecting: self = .reconnecting
            case .ended(.ownerStop): self = .endedOwnerStop
            case .ended(.remoteEnded): self = .endedRemote
            case .ended(.connectionFailed): self = .endedConnectionFailed
            case .ended(.audioInterrupted): self = .endedAudioInterrupted
            case .ended(.routeLost): self = .endedRouteLost
            }
        }
    }

    enum VPNStateLabel: String, Sendable, Equatable {
        case invalid
        case disconnected
        case connecting
        case connected
        case reasserting
        case disconnecting
        case unknown

        #if canImport(NetworkExtension)
        init(_ status: NEVPNStatus) {
            switch status {
            case .invalid: self = .invalid
            case .disconnected: self = .disconnected
            case .connecting: self = .connecting
            case .connected: self = .connected
            case .reasserting: self = .reasserting
            case .disconnecting: self = .disconnecting
            @unknown default: self = .unknown
            }
        }
        #endif
    }

    enum TailscaleStateLabel: String, Sendable, Equatable {
        case notRunning = "not_running"
        case starting
        case needsLogin = "needs_login"
        case running
        case stopped
        case other

        init(rawState: String?) {
            guard let rawState, !rawState.isEmpty else {
                self = .notRunning
                return
            }
            switch rawState {
            case "Running": self = .running
            case "NeedsLogin": self = .needsLogin
            case "Starting": self = .starting
            case "Stopped": self = .stopped
            default: self = .other
            }
        }
    }

    enum EnrollmentStateLabel: String, Sendable, Equatable {
        case enrolled
        case notEnrolled = "not_enrolled"
        case preparing
        case awaitingSettings = "awaiting_settings"
        case completed
        case failed

        init(_ state: ControlEnrollmentState) {
            switch state {
            case .idle(enrolled: true): self = .enrolled
            case .idle(enrolled: false): self = .notEnrolled
            case .preparing: self = .preparing
            case .awaitingSettings: self = .awaitingSettings
            case .completed: self = .completed
            case .failed: self = .failed
            }
        }
    }

    enum AudioRouteLabel: String, Sendable, Equatable {
        case a2dp
        case hfp
        case none

        init(_ mode: CallAudioRouteMode?) {
            switch mode {
            case .a2dpMediaCoexistence: self = .a2dp
            case .bluetoothHandsFree: self = .hfp
            case nil: self = .none
            }
        }
    }

    enum ControlRouteLabel: String, Sendable, Equatable {
        case combinedVPN = "combined_vpn"
    }

    let surface: Surface
    let errorCode: DiagnosticErrorCode
    let appVersion: String
    let appBuild: String
    let commit: String?
    let osVersion: String
    let timestampUTC: String?
    let callState: CallStateLabel?
    let isSignedIn: Bool?
    let isScreenSharing: Bool?
    let canControl: Bool?
    let audioRoute: AudioRouteLabel?
    let controlRoute: ControlRouteLabel?
    let activeSkillCount: Int?
    let loadedMemoryCount: Int?
    let vpnState: VPNStateLabel?
    let tailscaleState: TailscaleStateLabel?
    let peerCount: Int?
    let localControlReady: Bool?
    let subnetConflict: Bool?
    let extensionMemoryMB: Int?
    let enrollmentState: EnrollmentStateLabel?
    let idleTimeoutSeconds: Int?

    static func currentAppVersion() -> (version: String, build: String) {
        let identity = AppBuildIdentity.current()
        return (identity.marketingVersion, identity.buildVersion)
    }

    static func currentOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let platform = "iOS"
        #elseif os(macOS)
        let platform = "macOS"
        #else
        let platform = "OS"
        #endif
        return "\(platform) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func currentTimestampUTC(date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func sanitizeVersionToken(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24,
              !containsSensitivePattern(trimmed),
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 90) ||
                  ($0.value >= 97 && $0.value <= 122) ||
                  $0 == "." || $0 == "-" || $0 == "_"
              }) else {
            return fallback
        }
        return trimmed
    }

    static func forCall(
        errorCode: DiagnosticErrorCode,
        state: CallSessionState,
        isSignedIn: Bool,
        isScreenSharing: Bool,
        canControl: Bool,
        audioMode: CallAudioRouteMode?,
        activeSkillCount: Int?,
        loadedMemoryCount: Int?,
        idleTimeoutSeconds: Int = 120,
        appVersion: (version: String, build: String) = currentAppVersion(),
        commit: String? = AppBuildIdentity.current().commit,
        osVersion: String = currentOSVersion(),
        timestampUTC: String? = nil
    ) -> DiagnosticSnapshot {
        DiagnosticSnapshot(
            surface: .call,
            errorCode: errorCode,
            appVersion: sanitizeVersionToken(appVersion.version, fallback: "0.0"),
            appBuild: sanitizeVersionToken(appVersion.build, fallback: "0"),
            commit: AppBuildIdentity.sanitizeCommit(commit),
            osVersion: sanitizeOSVersion(osVersion),
            timestampUTC: timestampUTC.map(sanitizeTimestamp),
            callState: CallStateLabel(state),
            isSignedIn: isSignedIn,
            isScreenSharing: isScreenSharing,
            canControl: canControl,
            audioRoute: AudioRouteLabel(audioMode),
            controlRoute: .combinedVPN,
            activeSkillCount: activeSkillCount.map { max(0, $0) },
            loadedMemoryCount: loadedMemoryCount.map { max(0, $0) },
            vpnState: nil,
            tailscaleState: nil,
            peerCount: nil,
            localControlReady: nil,
            subnetConflict: nil,
            extensionMemoryMB: nil,
            enrollmentState: nil,
            idleTimeoutSeconds: max(0, idleTimeoutSeconds)
        )
    }

    static func forTailscaleVPN(
        errorCode: DiagnosticErrorCode,
        vpnState: VPNStateLabel,
        tunnelStatus: TunnelStatus?,
        appVersion: (version: String, build: String) = currentAppVersion(),
        commit: String? = AppBuildIdentity.current().commit,
        osVersion: String = currentOSVersion(),
        timestampUTC: String? = nil
    ) -> DiagnosticSnapshot {
        let memoryMB = tunnelStatus.map { Int($0.footprint / 1_048_576) }
        return DiagnosticSnapshot(
            surface: .tailscaleVPN,
            errorCode: errorCode,
            appVersion: sanitizeVersionToken(appVersion.version, fallback: "0.0"),
            appBuild: sanitizeVersionToken(appVersion.build, fallback: "0"),
            commit: AppBuildIdentity.sanitizeCommit(commit),
            osVersion: sanitizeOSVersion(osVersion),
            timestampUTC: timestampUTC.map(sanitizeTimestamp),
            callState: nil,
            isSignedIn: nil,
            isScreenSharing: nil,
            canControl: nil,
            audioRoute: nil,
            controlRoute: nil,
            activeSkillCount: nil,
            loadedMemoryCount: nil,
            vpnState: vpnState,
            tailscaleState: TailscaleStateLabel(rawState: tunnelStatus?.state),
            peerCount: tunnelStatus.map { max(0, $0.peers) },
            localControlReady: tunnelStatus?.ready,
            subnetConflict: tunnelStatus?.subnetConflict,
            extensionMemoryMB: memoryMB,
            enrollmentState: nil,
            idleTimeoutSeconds: nil
        )
    }

    static func forEnrollment(
        errorCode: DiagnosticErrorCode,
        enrollmentState: ControlEnrollmentState,
        appVersion: (version: String, build: String) = currentAppVersion(),
        commit: String? = AppBuildIdentity.current().commit,
        osVersion: String = currentOSVersion(),
        timestampUTC: String? = nil
    ) -> DiagnosticSnapshot {
        DiagnosticSnapshot(
            surface: .deviceEnrollment,
            errorCode: errorCode,
            appVersion: sanitizeVersionToken(appVersion.version, fallback: "0.0"),
            appBuild: sanitizeVersionToken(appVersion.build, fallback: "0"),
            commit: AppBuildIdentity.sanitizeCommit(commit),
            osVersion: sanitizeOSVersion(osVersion),
            timestampUTC: timestampUTC.map(sanitizeTimestamp),
            callState: nil,
            isSignedIn: nil,
            isScreenSharing: nil,
            canControl: nil,
            audioRoute: nil,
            controlRoute: nil,
            activeSkillCount: nil,
            loadedMemoryCount: nil,
            vpnState: nil,
            tailscaleState: nil,
            peerCount: nil,
            localControlReady: nil,
            subnetConflict: nil,
            extensionMemoryMB: nil,
            enrollmentState: EnrollmentStateLabel(enrollmentState),
            idleTimeoutSeconds: nil
        )
    }

    private static func sanitizeOSVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              !containsSensitivePattern(trimmed),
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 90) ||
                  ($0.value >= 97 && $0.value <= 122) ||
                  $0 == "." || $0 == " " || $0 == "-"
              }) else {
            return "OS unknown"
        }
        return trimmed
    }

    private static func sanitizeTimestamp(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              trimmed.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  $0 == "-" || $0 == ":" || $0 == "T" || $0 == "Z" || $0 == "+" || $0 == "."
              }) else {
            return "unknown"
        }
        return trimmed
    }

    func formattedReport(now: Date = Date()) -> String {
        let resolvedTimestamp = timestampUTC ?? Self.currentTimestampUTC(date: now)
        let buildIdentity = AppBuildIdentity(
            marketingVersion: appVersion,
            buildVersion: appBuild,
            commit: commit
        )
        var lines = [
            "Mobile Desk Diagnostics",
            "code=\(errorCode.rawValue)",
            "surface=\(surface.rawValue)",
            "app=\(appVersion) (\(appBuild))",
            "build=\(buildIdentity.formattedBuild)"
        ]
        if let commit = buildIdentity.commit {
            lines.append("commit=\(commit)")
        }
        lines.append("os=\(osVersion)")
        lines.append("time=\(resolvedTimestamp)")
        if let callState { lines.append("call_state=\(callState.rawValue)") }
        if let isSignedIn { lines.append("signed_in=\(isSignedIn)") }
        if let isScreenSharing { lines.append("screen_sharing=\(isScreenSharing)") }
        if let canControl { lines.append("can_control=\(canControl)") }
        if let audioRoute { lines.append("audio_route=\(audioRoute.rawValue)") }
        if let controlRoute { lines.append("control_route=\(controlRoute.rawValue)") }
        if let activeSkillCount { lines.append("active_skills=\(activeSkillCount)") }
        if let loadedMemoryCount { lines.append("loaded_memories=\(loadedMemoryCount)") }
        if let idleTimeoutSeconds { lines.append("idle_timeout_s=\(idleTimeoutSeconds)") }
        if let vpnState { lines.append("vpn_state=\(vpnState.rawValue)") }
        if let tailscaleState { lines.append("tailscale_state=\(tailscaleState.rawValue)") }
        if let peerCount { lines.append("peers=\(peerCount)") }
        if let localControlReady { lines.append("local_control_ready=\(localControlReady)") }
        if let subnetConflict { lines.append("subnet_conflict=\(subnetConflict)") }
        if let extensionMemoryMB { lines.append("extension_memory_mb=\(extensionMemoryMB)") }
        if let enrollmentState { lines.append("enrollment_state=\(enrollmentState.rawValue)") }
        let safeLines = lines.filter { !Self.containsSensitivePattern($0) }
        return safeLines.joined(separator: "\n")
    }

    static func containsSensitivePattern(_ text: String) -> Bool {
        if MementoClient.containsSensitiveData(text) {
            return true
        }
        let lower = text.lowercased()
        let urlPrefixes = ["http" + ":" + "/" + "/", "https" + ":" + "/" + "/", "ts.net"]
        if urlPrefixes.contains(where: { lower.contains($0) }) {
            return true
        }
        let patterns = [
            #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
            #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            #"\b[0-9a-fA-F]{24,40}\b"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                return true
            }
        }
        return false
    }
}

#if canImport(SwiftUI)
@MainActor
struct DiagnosticIssueView: View {
    @Environment(\.locale) private var locale
    @State private var copied = false
    @State private var resetCopiedTask: Task<Void, Never>?

    let code: DiagnosticErrorCode
    let snapshot: DiagnosticSnapshot
    var summaryText: String? = nil
    var identifierPrefix: String = ""

    private var isKorean: Bool {
        locale.language.languageCode?.identifier == "ko"
    }

    var body: some View {
        let steps = code.troubleshootingSteps(locale: locale)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.dangerText)
                    .accessibilityHidden(true)
                Text(verbatim: code.rawValue)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityIdentifier(identifierPrefix + "diagnosticErrorCode")
                Spacer(minLength: 0)
            }
            if let summaryText, !summaryText.isEmpty {
                Text(verbatim: summaryText)
                    .font(.footnote)
                    .foregroundStyle(.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "\(index + 1).")
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondaryText)
                        Text(verbatim: step)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Button {
                copyDiagnostics()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .accessibilityHidden(true)
                    Text(verbatim: copied
                        ? (isKorean ? "진단 기록을 복사했습니다" : "Diagnostics copied")
                        : (isKorean ? "진단 기록 복사" : "Copy diagnostics"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote.weight(.medium))
                .padding(.leading, -2)
            }
            .buttonStyle(TintedButtonStyle())
            .controlSize(.small)
            .background {
                Color.clear
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: copyDiagnostics)
            }
            .accessibilityIdentifier(identifierPrefix + "copyDiagnosticsButton")
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear {
            resetCopiedTask?.cancel()
            resetCopiedTask = nil
        }
    }

    private func copyDiagnostics() {
        let report = snapshot.formattedReport(now: Date())
        #if os(iOS)
        UIPasteboard.general.string = report
        AppHaptics.shared.replySent()
        #else
        _ = report
        #endif
        copied = true
        resetCopiedTask?.cancel()
        resetCopiedTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
            resetCopiedTask = nil
        }
    }
}
#endif
