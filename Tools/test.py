import argparse
import os
import sys
from pathlib import Path
from subprocess import DEVNULL, PIPE, STDOUT, CalledProcessError, run


def check(*command, output=DEVNULL):
    return run(command, check=True, stdout=output, stderr=PIPE if output == PIPE else STDOUT).stdout


def call_runtime_check():
    sdk_flags = ()
    if sys.platform == "darwin":
        sdk = check("xcrun", "--sdk", "iphoneos", "--show-sdk-path", output=PIPE).decode().strip()
        sdk_flags = ("-sdk", sdk)
    runtime_sources = (
        "App/FreefallAuth.swift", "App/FreefallClient.swift", "App/FreefallLoop.swift",
        "App/CallProfile.swift", "App/SkillDocument.swift",
        "App/CallSessionCore.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
        "App/SkydiveHistory.swift", "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift",
        "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift", "App/ControlExecutor.swift",
        "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift",
        "App/SkydiveChannelCodec.swift", "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift",
        "App/SystemCallAudio.swift", "App/WebRTCPeerAdapter.swift",
        "App/SkydiveBrowserAuth.swift", "App/TunnelProtocol.swift", "App/TunnelIPC.swift",
        "App/ControlEngineBridge.swift", "App/DeviceImageCache.swift", "App/ControlTrustStore.swift", "App/ControlPairing.swift",
        "App/LiveControlDriver.swift", "App/CallTestDiagnostics.swift", "App/CallTestSyntheticVideo.swift",
        "App/ControlEnrollment.swift", "App/ControlEnrollmentView.swift", "App/ControlDeviceHarness.swift",
        "App/LocalControlSocket.swift", "App/PinnedControlDriver.swift", "App/ControlLiveActivity.swift",
        "App/CellularControlStart.swift", "App/CallAppIntents.swift", "App/CallIdleMonitor.swift",
        "App/BridgeClient.swift", "App/BridgeCallSession.swift",
        "App/DictationEvent.swift", "App/DictationEndpoint.swift", "App/DictationBackend.swift",
        "App/CallAISelector.swift", "App/CallDiagnosticsSupport.swift", "App/CallRuntime.swift",
        "App/CallScreenShareCoordinator.swift", "App/CallMemoryCoordinator.swift",
        "App/CallFeedbackCoordinator.swift", "App/CallBridgeCoordinator.swift", "App/CallRuntimeTestHarness.swift",
        "App/ScreenShareCapture.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
    )
    for flags, suffix in [((), ""), (("-D", "MOBILE_DESK_LOCAL_TUNNEL_TEST"), "-local")]:
        check("swiftc", "-frontend", "-parse", *sdk_flags, "-target", "arm64-apple-ios17.0",
              "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "MOBILE_DESK_CONTROL_ENGINE", *flags, *sorted(Path("App").glob("*.swift")), output=None)
        if sys.platform == "darwin":
            check("swiftc", "-typecheck", *sdk_flags, "-target", "arm64-apple-ios17.0",
                  "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                  "App/ControlLiveActivity.swift", "App/CellularControlStart.swift",
                  "App/CallAppIntents.swift", "App/SharedWidgetStore.swift",
                  "Widgets/AgentStatusWidget.swift", "Widgets/ControlLiveActivityWidget.swift", output=None)
        binary = "build/call-runtime-check" + suffix
        check("swiftc", *flags, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "CALL_RUNTIME_CHECK", *runtime_sources,
              "Tools/CallRuntimeCheck.swift", "-o", binary, output=None)
        check(binary, output=PIPE)
        print(f"{binary} passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallIdleMonitor.swift", "Tools/CallIdleMonitorCheck.swift",
          "-o", "build/call-idle-monitor-check", output=None)
    check("build/call-idle-monitor-check", output=PIPE)
    print("build/call-idle-monitor-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *runtime_sources, "Tools/CallDiagnosticsCheck.swift", "-o", "build/call-diagnostics-check", output=None)
    check("build/call-diagnostics-check", output=PIPE)
    print("build/call-diagnostics-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CELLULAR_ANYWHERE_CHECK",
          *runtime_sources, "Tools/CellularAnywhereCheck.swift", "-o", "build/cellular-anywhere-check", output=None)
    check("build/cellular-anywhere-check", output=PIPE)
    print("build/cellular-anywhere-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CALL_AI_SELECTOR_CHECK",
          *runtime_sources, "Tools/CallAISelectorCheck.swift", "-o", "build/call-ai-selector-check", output=None)
    check("build/call-ai-selector-check", output=PIPE)
    print("build/call-ai-selector-check passed")


def control_enrollment_check():
    binary = "build/control-enrollment-check"
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/ControlTrustStore.swift", "App/ControlEnrollment.swift", "App/ControlEnrollmentView.swift",
          "Tools/ControlEnrollmentCheck.swift", "-o", binary, output=None)
    check(binary, output=None)


def swift_check(debug=False):
    if sys.platform.startswith("linux") and not debug:
        print("Linux Swift checks. Apple integration requires Darwin, CryptoKit and VoiceTests.")
        return portable_swift_checks()
    binary = "build/integration" if debug else "build/check"
    flags = ("-D", "DEBUG") if debug else ()
    check("swiftc", "-swift-version", "6", *flags,
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/MementoClient.swift",
          "App/CallContextLoader.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/CallSessionCore.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/SkydiveAccount.swift", "App/SkydiveAuth.swift",
          "Tools/CallProfileCheck.swift", "Tools/MementoCheck.swift",
          "App/DictationEvent.swift", "App/DictationEndpoint.swift", "App/SpeechLocale.swift",
          "Tools/Check.swift", "-o", binary, output=None)
    for line in check(binary, output=PIPE).splitlines():
        if line.startswith(b"Synthetic endpoints:"):
            print(line.decode())
    print(f"{binary} passed")
    if not debug:
        portable_swift_checks()


def portable_swift_checks():
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentCardSurface.swift", "Tools/AgentCardCheck.swift", "-o", "build/agent-card-check", output=None)
    check("build/agent-card-check", output=None)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentBotAvatar.swift", "Tools/AgentBotAvatarCheck.swift",
          "-o", "build/agent-bot-avatar-check", output=None)
    check("build/agent-bot-avatar-check", output=None)
    print("build/agent-bot-avatar-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SPEECH_VOICE_CHECK",
          "App/SpeechLocale.swift", "App/SpeechVoice.swift", "App/CallVoiceSpeaker.swift", "Tools/SpeechVoiceCheck.swift",
          "-o", "build/speech-voice-check", output=None)
    check("build/speech-voice-check", output=PIPE)
    print("build/speech-voice-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/DictationEvent.swift", "App/DictationBackend.swift", "Tools/DictationBackendCheck.swift",
          "-o", "build/dictation-backend-check", output=None)
    check("build/dictation-backend-check", output=PIPE)
    print("build/dictation-backend-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CALL_PROFILE_CHECK", "App/CallProfile.swift", "App/SkillDocument.swift", "Tools/CallProfileCheck.swift",
          "App/MementoClient.swift", "App/CallContextLoader.swift",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "Tools/CallSessionCheck.swift",
          "-o", "build/call-session-check", output=None)
    check("build/call-session-check", output=PIPE)
    print("build/call-session-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/InstalledAppResolver.swift", "Tools/InstalledAppResolverCheck.swift",
          "-o", "build/installed-app-resolver-check", output=None)
    check("build/installed-app-resolver-check", output=PIPE)
    print("build/installed-app-resolver-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/ControlLiveActivity.swift", "Tools/ControlLiveActivityCheck.swift",
          "-o", "build/control-live-activity-check", output=None)
    check("build/control-live-activity-check", output=PIPE)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "DEBUG",
          "App/ControlLiveActivity.swift", "Tools/ControlLiveActivityCheck.swift",
          "-o", "build/control-live-activity-debug-check", output=None)
    check("build/control-live-activity-debug-check", output=PIPE)
    print("build/control-live-activity-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift", "App/CallTransport.swift",
          "App/ControlConsentGuard.swift", "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift",
          "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift", "Tools/SkydiveCommandAdapterCheck.swift",
          "-o", "build/skydive-command-adapter-check", output=None)
    check("build/skydive-command-adapter-check", output=PIPE)
    print("build/skydive-command-adapter-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_TRANSPORT_CHECK",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/CallAudioPolicy.swift", "Tools/SkydiveTransportCheck.swift",
          "-o", "build/skydive-transport-check", output=None)
    check("build/skydive-transport-check", output=PIPE)
    print("build/skydive-transport-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_ACCOUNT_CHECK",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/SkydiveAccount.swift", "Tools/SkydiveAccountCheck.swift",
          "-o", "build/skydive-account-check", output=None)
    check("build/skydive-account-check", output=PIPE)
    print("build/skydive-account-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CALL_COORDINATOR_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "Tools/CallCoordinatorCheck.swift", "-o", "build/call-coordinator-check", output=None)
    check("build/call-coordinator-check", output=PIPE)
    print("build/call-coordinator-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_EXECUTOR_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "Tools/ControlExecutorCheck.swift",
          "-o", "build/control-executor-check", output=None)
    check("build/control-executor-check", output=PIPE)
    print("build/control-executor-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_AUTH_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift", "App/SkydiveAuth.swift",
          "App/SkydiveChannelCodec.swift", "Tools/SkydiveAuthCheck.swift",
          "-o", "build/skydive-auth-check", output=None)
    check("build/skydive-auth-check", output=PIPE)
    print("build/skydive-auth-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_ROUTE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/DeviceControlRoute.swift",
          "Tools/ControlRouteCheck.swift", "-o", "build/control-route-check", output=None)
    check("build/control-route-check", output=PIPE)
    print("build/control-route-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/BridgeClient.swift", "App/ChatTimeline.swift", "App/TunnelProtocol.swift", "Tools/BridgeClientCheck.swift",
          "-o", "build/bridge-client-check", output=None)
    check("build/bridge-client-check", output=PIPE)
    print("build/bridge-client-check passed")
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "App/BridgeClient.swift", "App/CrateDeviceIdentity.swift", "App/TunnelProtocol.swift", "Tools/CrateDeviceCheck.swift",
              "-o", "build/crate-device-check", output=None)
        check("build/crate-device-check", output=None)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/BridgeClient.swift", "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          "App/SharedHandoffInbox.swift", "ShareExtension/ShareModel.swift", "Tools/WidgetShareCheck.swift",
          "-o", "build/widget-share-check", output=None)
    print(check("build/widget-share-check", output=PIPE).decode().strip())
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_LIVE_BRIDGE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift",
          "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift", "App/SkydiveChannelCodec.swift",
          "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift",
          "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift", "App/ScreenShareCapture.swift",
          "Tools/SkydiveLiveBridgeCheck.swift", "-o", "build/skydive-live-bridge-check", output=None)
    check("build/skydive-live-bridge-check", output=PIPE)
    print("build/skydive-live-bridge-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "TUNNEL_PROTOCOL_CHECK",
          "App/CallTransport.swift", "App/CallSessionCore.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift",
          "App/SkydiveHistory.swift", "App/DeviceControlRoute.swift", "App/TunnelProtocol.swift",
          "App/TunnelIPC.swift", "Tools/TunnelProtocolCheck.swift",
          "-o", "build/tunnel-protocol-check", output=None)
    check("build/tunnel-protocol-check", output=PIPE)
    print("build/tunnel-protocol-check passed")
    if Path("Route/Extension").is_dir() or sys.platform != "linux":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "TUNNEL_PROTOCOL_CHECK", "-D", "TUNNEL_EXTENSION_CHECK",
              "App/CallTransport.swift", "App/CallSessionCore.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift",
              "App/SkydiveHistory.swift", "App/DeviceControlRoute.swift", "App/TunnelProtocol.swift",
              "App/TunnelIPC.swift", "Route/Extension/LocalPacketReflector.swift", "Route/Extension/Reflect.swift",
              "Route/Extension/NetworkPlan.swift", "Route/Extension/TunnelMemory.swift",
              "Route/Extension/MacGoalPresenter.swift",
              "Tools/TunnelProtocolCheck.swift", "-o", "build/tunnel-extension-check", output=None)
        check("build/tunnel-extension-check", output=PIPE)
        print("build/tunnel-extension-check passed")
    else:
        print("Tunnel extension check requires Route/Extension sources.")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_SOCKET_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/LocalControlSocket.swift", "App/PinnedControlDriver.swift",
          "Tools/ControlSocketCheck.swift", "-o", "build/control-socket-check", output=None)
    check("build/control-socket-check", output=PIPE)
    print("build/control-socket-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "WEBRTC_PEER_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift",
          "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift", "App/SkydiveChannelCodec.swift",
          "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift", "App/SystemCallAudio.swift",
          "App/WebRTCPeerAdapter.swift", "App/SkydiveBrowserAuth.swift", "Tools/WebRTCPeerCheck.swift",
          "-o", "build/webrtc-peer-check", output=None)
    check("build/webrtc-peer-check", output=PIPE)
    print("build/webrtc-peer-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift",
          "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift", "App/SkydiveChannelCodec.swift",
          "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift", "App/SystemCallAudio.swift",
          "App/WebRTCPeerAdapter.swift", "App/SkydiveBrowserAuth.swift", "App/ScreenShareCapture.swift",
          "Tools/ScreenShareCaptureCheck.swift", "-o", "build/screen-share-capture-check", output=None)
    check("build/screen-share-capture-check", output=PIPE)
    print("build/screen-share-capture-check passed")
    control_enrollment_check()
    call_runtime_check()
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_ENGINE_BRIDGE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/DeviceControlRoute.swift", "App/LocalControlSocket.swift",
          "App/PinnedControlDriver.swift", "App/TunnelProtocol.swift", "App/TunnelIPC.swift",
          "App/ControlEngineBridge.swift", "Tools/ControlEngineBridgeCheck.swift",
          "-o", "build/control-engine-bridge-check", output=None)
    check("build/control-engine-bridge-check", output=PIPE)
    print("build/control-engine-bridge-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "CONTROL_TRUST_STORE_CHECK",
          "App/ControlTrustStore.swift", "Tools/ControlTrustStoreCheck.swift",
          "-o", "build/control-trust-store-check", output=None)
    check("build/control-trust-store-check", output=PIPE)
    print("build/control-trust-store-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/DeviceImageCache.swift", "Tools/DeviceImageCacheCheck.swift",
          "-o", "build/device-image-cache-check", output=None)
    check("build/device-image-cache-check", output=PIPE)
    print("build/device-image-cache-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "CATCHUP_CARD_CHECK",
          "App/BridgeClient.swift", "App/CatchUpCard.swift", "App/CatchUpSampleData.swift", "App/CatchUpStore.swift", "App/AppHaptics.swift", "App/AppMotion.swift", "Tools/CatchUpCardCheck.swift",
          "-o", "build/catchup-card-check", output=None)
    check("build/catchup-card-check", output=PIPE)
    print("build/catchup-card-check passed")


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--quick", action="store_true", help="Run only the non-debug Swift CLI check.")
    args = parser.parse_args()
    os.chdir(Path(__file__).resolve().parents[1])
    Path("build").mkdir(exist_ok=True)
    if args.quick:
        return swift_check()
    check(sys.executable, "-B", "Tools/test_device_packaging.py", output=None)
    swift_check()
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "App/ControlConsentGuard.swift", "App/DictationEvent.swift", "App/BridgeClient.swift",
              "App/BridgeCallSession.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
              "App/CallTransport.swift", "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift",
              "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
              "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift", "App/FreefallAuth.swift",
              "App/FreefallClient.swift", "App/FreefallLoop.swift", "Tools/FreefallCheck.swift", "-o", "build/freefall-check", output=None)
        check("build/freefall-check", output=None)
    swift_check(debug=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except CalledProcessError as error:
        for log in (error.stdout, error.stderr):
            if log:
                print(log.decode(errors="replace")[-4000:], file=sys.stderr)
        sys.exit(f"{error.cmd[0]} failed")
