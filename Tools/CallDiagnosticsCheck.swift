import Foundation

private struct CheckFailure: Error {
    let scenario: String
    let line: Int
}

@main
@MainActor
enum CallDiagnosticsCheck {
    private static var count = 0

    private static func check(_ condition: Bool, _ scenario: String, line: Int = #line) throws {
        guard condition else { throw CheckFailure(scenario: scenario, line: line) }
        count += 1
    }

    static func main() throws {
        try verifyAllErrorCodesAndGuidance()
        try verifyErrorMappings()
        try verifyPrivacySanitization()
        try verifyTimestampComputedAtCopyTime()
        try verifySensitivePatternDetector()
        try verifyAppBuildIdentityAndDiagnosticsReport()
        print("CallDiagnosticsCheck passed \(count) scenarios")
    }

    private static func verifyAllErrorCodesAndGuidance() throws {
        let koLocale = Locale(identifier: "ko_KR")
        let enLocale = Locale(identifier: "en_US")
        var seenRawValues = Set<String>()

        for code in DiagnosticErrorCode.allCases {
            try check(code.rawValue.hasPrefix("MD-"), "code prefix \(code.rawValue)")
            try check(seenRawValues.insert(code.rawValue).inserted, "unique code \(code.rawValue)")
            let koSteps = code.troubleshootingSteps(locale: koLocale)
            let enSteps = code.troubleshootingSteps(locale: enLocale)
            try check((1...3).contains(koSteps.count), "1..3 Korean steps for \(code.rawValue)")
            try check((1...3).contains(enSteps.count), "1..3 English steps for \(code.rawValue)")
            try check(koSteps.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, "non-empty Korean steps")
            try check(enSteps.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, "non-empty English steps")
            try check(koSteps != enSteps, "localized Korean and English steps differ for \(code.rawValue)")
        }
    }

    private static func verifyErrorMappings() throws {
        try check(DiagnosticErrorCode.forCallError(CancellationError()) == nil, "CancellationError produces nil")
        try check(DiagnosticErrorCode.forCallError(SkydiveAuthError.unauthorized) == .authRequired, "unauthorized -> MD-AUTH-01")
        try check(DiagnosticErrorCode.forCallError(SkydiveAuthError.accountChanged) == .authRequired, "accountChanged -> MD-AUTH-01")
        try check(DiagnosticErrorCode.forCallError(SkydiveAccountError.unauthorized) == .authRequired, "account unauthorized -> MD-AUTH-01")
        try check(DiagnosticErrorCode.forCallError(SkydiveAuthError.storage) == .authReadFailed, "storage -> MD-AUTH-03")
        for (language, network) in [("ko", "네트워크"), ("en", "network")] {
            let steps = DiagnosticErrorCode.authReadFailed.troubleshootingSteps(locale: Locale(identifier: language))
            try check(!steps.contains { $0.lowercased().contains(network) }, "a failed read does not blame the network in \(language)")
        }
        try check(DiagnosticErrorCode.forCallError(SkydiveOAuthError.stateMismatch) == .authSignInFailed, "OAuth error -> MD-AUTH-02")
        try check(DiagnosticErrorCode.forCallError(CallRuntime.Failure.microphoneDenied) == .microphoneDenied, "mic denied -> MD-MIC-01")
        try check(DiagnosticErrorCode.forCallError(CallRuntime.Failure.unavailable) == .callUnavailable, "unavailable -> MD-NET-02")
        try check(DiagnosticErrorCode.forCallError(CallProfileError.tooLong) == .profileTooLong, "profile tooLong -> MD-CFG-01")
        try check(DiagnosticErrorCode.forCallError(CallInstructionError.tooLong(actualBytes: 15000, limit: 12288)) == .profileTooLong, "instruction tooLong -> MD-CFG-01")
        try check(DiagnosticErrorCode.forCallError(CallProfileError.storage) == .profileReadFailed, "profile storage -> MD-CFG-02")
        try check(DiagnosticErrorCode.forCallError(SkydiveAccountError.transportFailed) == .callConnectionFailed, "transport failed -> MD-NET-01")

        try check(DiagnosticErrorCode.forScreenShareError(.cancelled) == nil, "screen share cancelled -> nil")
        try check(DiagnosticErrorCode.forScreenShareError(.stopped) == nil, "screen share stopped -> nil")
        try check(DiagnosticErrorCode.forScreenShareError(.microphoneDenied) == .microphoneDenied, "screen share mic denied -> MD-MIC-01")
        try check(DiagnosticErrorCode.forScreenShareError(.fullScreenRequired) == .screenSharePermission, "full screen required -> MD-SCR-01")
        try check(DiagnosticErrorCode.forScreenShareError(.microphoneRequired) == .screenSharePermission, "mic required -> MD-SCR-01")
        try check(DiagnosticErrorCode.forScreenShareError(.captureFailed) == .screenShareFailed, "capture failed -> MD-SCR-02")
        try check(DiagnosticErrorCode.forScreenShareError(.outputTimeout) == .screenShareFailed, "output timeout -> MD-SCR-02")
        try check(DiagnosticErrorCode.forScreenShareError(.unsupportedOS) == .screenShareUnsupported, "unsupported OS -> MD-SCR-03")

        try check(DiagnosticErrorCode.forEnrollmentIssue(.unsupported) == .enrollmentUnsupported, "enrollment unsupported -> MD-CTL-01")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.backgroundUnavailable) == .enrollmentBackgroundUnavailable, "enrollment bg -> MD-CTL-02")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.expired) == .enrollmentExpired, "enrollment expired -> MD-CTL-03")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.rejected) == .enrollmentRejected, "enrollment rejected -> MD-CTL-04")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.storageFailed) == .enrollmentStorageFailed, "enrollment storage -> MD-CTL-05")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.cancelled) == .enrollmentCancelled, "enrollment cancelled -> MD-CTL-06")
        try check(DiagnosticErrorCode.forEnrollmentIssue(.busy) == .enrollmentBusy, "enrollment busy -> MD-CTL-07")

        try check(DiagnosticErrorCode.forVPNError(ControlRouteError.subnetConflict) == .vpnSubnetConflict, "subnet conflict -> MD-VPN-03")
        try check(DiagnosticErrorCode.forVPNError(ControlRouteError.tunnelUnavailable) == .vpnTunnelUnavailable, "tunnel unavailable -> MD-VPN-02")
        try check(DiagnosticErrorCode.forVPNError(ControlRouteError.vpnConflict) == .vpnPermissionOrConfig, "vpn conflict -> MD-VPN-01")
        try check(DiagnosticErrorCode.forVPNError(ControlRouteError.expired) == .vpnOperationFailed, "expired -> MD-VPN-05")
    }

    private static func verifyPrivacySanitization() throws {
        let secretToken = "sk-proj-" + "SUPERSECRETTOKEN1234567890"
        let secretEmail = "alice.owner@example.com"
        let secretTailscaleIP = "100.64.99.88"
        let secretHostname = "owner-ipad.tail12345.ts.net"
        let secretUDID = "00008130-001A2B3C4D5E6F78"
        let secretServerURL = "https" + ":" + "/" + "/private-memento.example.com/mcp"
        let secretPrompt = "Always call my private broker Jane Doe"
        let secretSkillTitle = "PrivateBankingSkill"
        let secretSkillSteps = "Open secret vault at account 99887766"
        let secretMemory = "Home door entry code is 4829"
        let secretUtterance = "Remind me about Dr Kim at 3pm"

        let poisonedError = NSError(
            domain: "PrivateServerError",
            code: 500,
            userInfo: [
                NSLocalizedDescriptionKey: "Failed with Bearer \(secretToken) for \(secretEmail) at \(secretServerURL) saying \(secretUtterance)"
            ]
        )
        let callCode = DiagnosticErrorCode.forCallError(poisonedError) ?? .callConnectionFailed
        let vpnCode = DiagnosticErrorCode.forVPNError(poisonedError)
        try check(callCode == .callConnectionFailed && vpnCode == .vpnOperationFailed, "poisoned NSError maps to stable error codes")

        let secretProfile = CallProfile(
            systemPrompt: secretPrompt,
            skills: [CallSkill(title: secretSkillTitle, steps: secretSkillSteps, enabled: true)]
        )
        let secretMemories: [CallInstructionAssembler.MemoryNote] = [
            .init(text: secretMemory, approved: true, topic: "HomeAccess")
        ]
        let packet = try CallContextLoader.load(
            baseRules: CallRuntime.baseRules,
            profile: secretProfile,
            memories: secretMemories
        )
        try check(packet.instructions.contains(secretPrompt) && packet.instructions.contains(secretSkillSteps) &&
                  packet.instructions.contains(secretMemory), "input packet actually holds sensitive user content")
        let liveWithSecrets = CallSessionState.live(
            CallLiveState(request: CallStartRequest(route: .skydive, packet: packet, computerVideoSize: (400, 800)))
        )

        let callSnapshot = DiagnosticSnapshot.forCall(
            errorCode: callCode,
            state: liveWithSecrets,
            isSignedIn: true,
            isScreenSharing: true,
            canControl: false,
            audioMode: .a2dpMediaCoexistence,
            activeSkillCount: secretProfile.skills.filter(\.enabled).count,
            loadedMemoryCount: secretMemories.count,
            idleTimeoutSeconds: 120,
            appVersion: (version: "1.2", build: "45"),
            osVersion: "iOS 27.0.1",
            timestampUTC: "2026-12-30T23:45:00Z"
        )
        let callReport = callSnapshot.formattedReport()
        try check(callReport.contains("code=MD-NET-01"), "call report includes error code")
        try check(callReport.contains("call_state=live"), "call report includes state enum only")
        try check(callReport.contains("audio_route=a2dp"), "call report includes audio enum")
        try check(callReport.contains("control_route=combined_vpn"), "call report includes control route enum")
        try check(callReport.contains("active_skills=1"), "call report includes skill count only")
        try check(callReport.contains("loaded_memories=1"), "call report includes memory count only")
        try check(callReport.contains("idle_timeout_s=120"), "call report includes idle timeout seconds")

        let poisonedTunnel = TunnelStatus(
            state: "Unexpected \(secretToken) \(secretHostname)",
            selfName: secretHostname,
            tailscaleIPs: [secretTailscaleIP, "fd7a:115c:a1e0::1"],
            peers: 3,
            ready: false,
            armed: false,
            subnetConflict: true,
            txPackets: 120,
            rxPackets: 95,
            reflectedPackets: 10,
            footprint: 12 * 1_048_576,
            peakFootprint: 15 * 1_048_576
        )

        let vpnSnapshot = DiagnosticSnapshot.forTailscaleVPN(
            errorCode: .vpnSubnetConflict,
            vpnState: .connected,
            tunnelStatus: poisonedTunnel,
            appVersion: (version: secretEmail, build: secretUDID),
            osVersion: secretServerURL,
            timestampUTC: "2026-12-30T23:45:00Z"
        )
        let vpnReport = vpnSnapshot.formattedReport()
        try check(vpnReport.contains("code=MD-VPN-03"), "vpn report includes error code")
        try check(vpnReport.contains("surface=tailscale_vpn"), "vpn report includes surface")
        try check(vpnReport.contains("vpn_state=connected"), "vpn report includes vpn enum")
        try check(vpnReport.contains("tailscale_state=other"), "unknown raw tailscale state mapped to other")
        try check(vpnReport.contains("peers=3"), "vpn report includes peer count")
        try check(vpnReport.contains("subnet_conflict=true"), "vpn report includes subnet conflict flag")
        try check(vpnReport.contains("extension_memory_mb=12"), "vpn report includes memory MB")
        try check(vpnReport.contains("app=0.0 (0)"), "poisoned version/build sanitized to safe fallback")
        try check(vpnReport.contains("os=OS unknown"), "poisoned OS version sanitized to safe fallback")

        let enrollmentSnapshot = DiagnosticSnapshot.forEnrollment(
            errorCode: .enrollmentExpired,
            enrollmentState: .failed(.expired),
            appVersion: (version: "1.2", build: "45"),
            osVersion: "iOS 27.0.1",
            timestampUTC: "2026-12-30T23:45:00Z"
        )
        let enrollmentReport = enrollmentSnapshot.formattedReport()
        try check(enrollmentReport.contains("code=MD-CTL-03"), "enrollment report includes error code")
        try check(enrollmentReport.contains("enrollment_state=failed"), "enrollment report includes state enum")

        let forbiddenValues = [
            secretToken, secretEmail, secretTailscaleIP, secretHostname,
            secretUDID, secretServerURL, secretPrompt, secretSkillTitle,
            secretSkillSteps, secretMemory, secretUtterance, "HomeAccess",
            "fd7a:115c:a1e0::1"
        ]
        for report in [vpnReport, callReport, enrollmentReport] {
            try check(!DiagnosticSnapshot.containsSensitivePattern(report), "report passes sensitive pattern check")
            for forbidden in forbiddenValues {
                try check(!report.contains(forbidden), "report excludes \(forbidden)")
            }
        }
    }

    private static func verifyTimestampComputedAtCopyTime() throws {
        let snapshot = DiagnosticSnapshot.forEnrollment(
            errorCode: .enrollmentExpired,
            enrollmentState: .failed(.expired),
            appVersion: (version: "1.0", build: "1"),
            osVersion: "iOS 27.0"
        )
        try check(snapshot.timestampUTC == nil, "default snapshot defers timestamp until formattedReport")
        let first = snapshot.formattedReport(now: Date(timeIntervalSince1970: 1_700_000_000))
        let second = snapshot.formattedReport(now: Date(timeIntervalSince1970: 1_700_000_060))
        try check(first.contains("time=2023-11-14T22:13:20Z"), "first copy timestamp matches copy time")
        try check(second.contains("time=2023-11-14T22:14:20Z"), "second copy timestamp reflects later tap time")
        try check(first != second, "timestamp is computed at copy time rather than view render time")
    }

    private static func verifySensitivePatternDetector() throws {
        try check(DiagnosticSnapshot.containsSensitivePattern("token=Bearer " + "eyJhbGciOiJIUzI1NiJ9.abc.def"), "detects bearer JWT")
        try check(DiagnosticSnapshot.containsSensitivePattern("user alice@example.com"), "detects email")
        try check(DiagnosticSnapshot.containsSensitivePattern("ip=100.64.12.34"), "detects IPv4")
        try check(DiagnosticSnapshot.containsSensitivePattern("host=device.tail123.ts.net"), "detects Tailscale hostname")
        try check(DiagnosticSnapshot.containsSensitivePattern("udid=550e8400-e29b-41d4-a716-446655440000"), "detects UUID")
        try check(DiagnosticSnapshot.containsSensitivePattern("url=https" + ":" + "/" + "/my.server.local/mcp"), "detects URL")
        try check(!DiagnosticSnapshot.containsSensitivePattern("code=MD-NET-01\napp=1.0 (1)\nos=iOS 27.0.1"), "allows clean metadata")
    }

    private static func verifyAppBuildIdentityAndDiagnosticsReport() throws {
        let koLocale = Locale(identifier: "ko_KR")
        let enLocale = Locale(identifier: "en_US")

        let stamped = AppBuildIdentity(marketingVersion: "1.0", buildVersion: "2612311119", commit: "6252ab6")
        try check(stamped.formattedBuild == "12/31 11:19", "yyMMddHHmm formats as MM/dd HH:mm")
        try check(stamped.formattedSummary == "12/31 11:19 · 6252ab6", "formattedSummary includes commit")
        try check(stamped.settingsFooter(locale: koLocale) == "버전 12/31 11:19 · 6252ab6", "Korean footer formats build and commit")
        try check(stamped.settingsFooter(locale: enLocale) == "Version 12/31 11:19 · 6252ab6", "English footer formats build and commit")

        let devCommit = AppBuildIdentity(buildVersion: "2612311119", commit: "dev")
        try check(devCommit.commit == nil, "dev commit is omitted")
        try check(devCommit.settingsFooter(locale: koLocale) == "버전 12/31 11:19", "Korean footer omits dev commit")
        try check(devCommit.settingsFooter(locale: enLocale) == "Version 12/31 11:19", "English footer omits dev commit")

        let emptyCommit = AppBuildIdentity(buildVersion: "2612311119", commit: "   ")
        try check(emptyCommit.commit == nil, "blank commit is omitted")

        let unexpandedCommit = AppBuildIdentity(buildVersion: "2612311119", commit: "$(MOBILE_DESK_COMMIT)")
        try check(unexpandedCommit.commit == nil, "unexpanded build setting commit is omitted")

        let simBuild = AppBuildIdentity(buildVersion: "1", commit: nil)
        try check(simBuild.formattedBuild == "1", "non-10-digit build falls back to raw value")
        try check(simBuild.settingsFooter(locale: koLocale) == "버전 1", "Korean simulator fallback footer")
        try check(simBuild.settingsFooter(locale: enLocale) == "Version 1", "English simulator fallback footer")

        let invalidTenDigit = AppBuildIdentity(buildVersion: "2699999999", commit: "6252ab6")
        try check(invalidTenDigit.formattedBuild == "2699999999", "invalid calendar digits fall back to raw build")
        try check(invalidTenDigit.settingsFooter(locale: enLocale) == "Version 2699999999 · 6252ab6", "raw fallback preserves commit")

        let snapshotWithCommit = DiagnosticSnapshot.forEnrollment(
            errorCode: .enrollmentExpired,
            enrollmentState: .failed(.expired),
            appVersion: (version: "1.0", build: "2612311119"),
            commit: "6252ab6",
            osVersion: "iOS 27.0.1",
            timestampUTC: "2026-12-31T02:19:00Z"
        )
        let reportWithCommit = snapshotWithCommit.formattedReport()
        try check(reportWithCommit.contains("app=1.0 (2612311119)"), "report includes raw build")
        try check(reportWithCommit.contains("build=12/31 11:19"), "report includes formatted build timestamp")
        try check(reportWithCommit.contains("commit=6252ab6"), "report includes sanitized commit")
        try check(!DiagnosticSnapshot.containsSensitivePattern(reportWithCommit), "report with build and commit passes sensitive check")

        let snapshotPoisonedCommit = DiagnosticSnapshot.forEnrollment(
            errorCode: .enrollmentExpired,
            enrollmentState: .failed(.expired),
            appVersion: (version: "1.0", build: "2612311119"),
            commit: "alice@example.com",
            osVersion: "iOS 27.0.1",
            timestampUTC: "2026-12-31T02:19:00Z"
        )
        let reportPoisonedCommit = snapshotPoisonedCommit.formattedReport()
        try check(!reportPoisonedCommit.contains("commit="), "poisoned commit is excluded from report")
        try check(!reportPoisonedCommit.contains("alice@example.com"), "poisoned commit value never leaks")
    }
}
