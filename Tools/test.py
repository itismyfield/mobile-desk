import argparse
import os
import re
import sys
from pathlib import Path
from subprocess import DEVNULL, PIPE, STDOUT, CalledProcessError, run

ROOT = Path(__file__).resolve().parents[1]
BRIDGE_SOURCES = tuple(sorted(str(path.relative_to(ROOT)) for path in (ROOT / "App/Bridge").glob("*.swift")))
CHAT_MODEL_SOURCES = tuple(f"App/Chat/{name}.swift" for name in (
    "ChatModel", "ChatModelConnection", "ChatModelSending", "ChatNavigation", "ChatScroll", "ChatTimeline",
))


def parse_strings_file(path):
    text = path.read_text(encoding="utf-8")
    entries = {}
    duplicates = []
    pos = 0
    n = len(text)
    string_re = re.compile(r'"((?:[^"\\]|\\.)*)"')
    while pos < n:
        while pos < n and text[pos].isspace():
            pos += 1
        if pos >= n:
            break
        if text.startswith("/*", pos):
            end = text.find("*/", pos + 2)
            if end == -1:
                raise ValueError(f"{path}: unterminated block comment")
            pos = end + 2
            continue
        if text.startswith("//", pos):
            end = text.find("\n", pos + 2)
            pos = n if end == -1 else end + 1
            continue
        key_match = string_re.match(text, pos)
        if not key_match:
            line = text.count("\n", 0, pos) + 1
            raise ValueError(f"{path}:{line}: expected string key")
        key = key_match.group(1)
        pos = key_match.end()
        while pos < n and text[pos].isspace():
            pos += 1
        if pos >= n or text[pos] != "=":
            line = text.count("\n", 0, pos) + 1
            raise ValueError(f"{path}:{line}: expected '=' after key {key!r}")
        pos += 1
        while pos < n and text[pos].isspace():
            pos += 1
        val_match = string_re.match(text, pos)
        if not val_match:
            line = text.count("\n", 0, pos) + 1
            raise ValueError(f"{path}:{line}: expected string value for key {key!r}")
        val = val_match.group(1)
        pos = val_match.end()
        while pos < n and text[pos].isspace():
            pos += 1
        if pos >= n or text[pos] != ";":
            line = text.count("\n", 0, pos) + 1
            raise ValueError(f"{path}:{line}: expected ';' after value for key {key!r}")
        pos += 1
        if key in entries:
            duplicates.append(key)
        entries[key] = val
    return entries, duplicates


def extract_format_specifiers(value):
    spec_re = re.compile(r'%(?:%|(\d+)\$)?([+\-#0 ]*\d*(?:\.\d+)?(?:ll|l|hh|h|z|t|j)?[@dDuUxXoOfeEgGcCsSpaf])')
    positional = {}
    sequential = []
    pos = 0
    while pos < len(value):
        if value[pos] != "%":
            pos += 1
            continue
        if pos + 1 < len(value) and value[pos + 1] == "%":
            pos += 2
            continue
        match = spec_re.match(value, pos)
        if not match:
            pos += 1
            continue
        idx_str, spec = match.groups()
        if idx_str is not None:
            positional[int(idx_str)] = spec
        else:
            sequential.append(spec)
        pos = match.end()
    if positional:
        return [positional[k] for k in sorted(positional)]
    return sequential


def strip_pure_debug_blocks(text):
    kept = []
    stack = []
    for line_no, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if stripped.startswith("#if "):
            cond = stripped[4:].split("//", 1)[0].strip()
            stack.append(cond == "DEBUG")
            continue
        if stripped.startswith("#else") or stripped.startswith("#elseif "):
            if stack:
                stack[-1] = False
            continue
        if stripped.startswith("#endif"):
            if stack:
                stack.pop()
            continue
        if not any(stack):
            kept.append((line_no, line))
    return kept


def strip_default_value_blocks(text, file_rel):
    cleaned = re.sub(r'defaultValue:\s*"(?:[^"\\]|\\.)*"', 'defaultValue: ""', text, flags=re.DOTALL)
    if file_rel != "App/CallAppIntents.swift":
        return cleaned
    out_lines = []
    in_default_helper = False
    depth = 0
    for line in cleaned.splitlines():
        if not in_default_helper and (
            "private static func defaultText(" in line or "private var defaultMessage: String {" in line
        ):
            in_default_helper = True
            depth = line.count("{") - line.count("}")
            out_lines.append("")
            if depth <= 0:
                in_default_helper = False
            continue
        if in_default_helper:
            depth += line.count("{") - line.count("}")
            out_lines.append("")
            if depth <= 0:
                in_default_helper = False
            continue
        out_lines.append(line)
    return "\n".join(out_lines)


def localization_check():
    ko_path = Path("App/ko.lproj/Localizable.strings")
    en_path = Path("App/en.lproj/Localizable.strings")
    if sys.platform == "darwin":
        for path in (ko_path, en_path, Path("App/ko.lproj/InfoPlist.strings"), Path("App/en.lproj/InfoPlist.strings")):
            if path.is_file():
                check("plutil", "-lint", str(path), output=PIPE)

    ko_entries, ko_dups = parse_strings_file(ko_path)
    en_entries, en_dups = parse_strings_file(en_path)
    errors = []
    if ko_dups:
        errors.append(f"{ko_path}: duplicate keys: {sorted(set(ko_dups))[:10]}")
    if en_dups:
        errors.append(f"{en_path}: duplicate keys: {sorted(set(en_dups))[:10]}")

    ko_keys = set(ko_entries)
    en_keys = set(en_entries)
    only_ko = sorted(ko_keys - en_keys)
    only_en = sorted(en_keys - ko_keys)
    if only_ko:
        errors.append(f"Keys only in {ko_path}: {only_ko[:10]}")
    if only_en:
        errors.append(f"Keys only in {en_path}: {only_en[:10]}")

    hangul_re = re.compile(r"[가-힣]")
    for key, val in en_entries.items():
        if not val.strip():
            errors.append(f"{en_path}: empty value for key {key!r}")
        if hangul_re.search(val):
            errors.append(f"{en_path}: Hangul found in English value for key {key!r}")
    for key, val in ko_entries.items():
        if not val.strip():
            errors.append(f"{ko_path}: empty value for key {key!r}")
    for key in sorted(ko_keys & en_keys):
        ko_specs = extract_format_specifiers(ko_entries[key])
        en_specs = extract_format_specifiers(en_entries[key])
        if ko_specs != en_specs:
            errors.append(f"Format specifier mismatch for {key!r}: ko={ko_specs} en={en_specs}")

    key_ref_patterns = (
        re.compile(r'AppStrings\.(?:text|format)\(\s*"([^"]+)"'),
        re.compile(r'String\(\s*localized:\s*"([^"]+)"'),
        re.compile(r'LocalizedStringResource\(\s*"([^"]+)"'),
        re.compile(r'\b(?:LocalizedStringKey|Text|Label|Button|Toggle|Picker|Section|LabeledContent|TextField|NavigationLink|navigationTitle|accessibilityLabel)\(\s*"([a-z]+[A-Z][A-Za-z0-9]*)"'),
    )
    swift_files = sorted(
        list(Path("App").rglob("*.swift"))
        + list(Path("Widgets").glob("*.swift"))
        + list(Path("ShareExtension").glob("*.swift"))
    )
    for swift_file in swift_files:
        content = swift_file.read_text(encoding="utf-8")
        if re.search(r'LocalizedString(?:Key|Resource)\(\s*"[^"]*"\s*\+', content):
            errors.append(f"{swift_file}: write localization keys in full so missing keys are found")
        for pat in key_ref_patterns:
            for match in pat.finditer(content):
                key = match.group(1)
                if r"\(" in key:
                    continue
                if key not in ko_keys or key not in en_keys:
                    errors.append(f"{swift_file}: localization key {key!r} missing from Localizable.strings")

    strict_localized_files = {
        "App/CatchUpCard.swift",
        "App/CatchUpStore.swift",
        "App/CatchUpDeckView.swift",
        "App/CatchUpCardContentView.swift",
        "App/CallAppIntents.swift",
        "App/CellularControlStart.swift",
        "App/CallMemoryCoordinator.swift",
        "App/ControlLiveActivity.swift",
        "Widgets/AgentStatusWidget.swift",
        "Widgets/ControlLiveActivityWidget.swift",
    }
    strict_key_patterns = (
        re.compile(r'\b(?:Text|Label|Button|ProgressView|TextField|accessibilityLabel)\(\s*"((?:catchUp|intent|goal|callControl|widget)[A-Za-z0-9_ ]*(?:\\\([^)]*\))?)"'),
        re.compile(r'\?\s*"((?:catchUp|intent|goal|callControl|widget)[A-Za-z0-9_]+)"\s*:\s*"((?:catchUp|intent|goal|callControl|widget)[A-Za-z0-9_]+)"'),
        re.compile(r'labelKey:\s*"((?:catchUp|intent|goal|callControl|widget)[A-Za-z0-9_]+)"'),
        re.compile(r'case \.[^:]+:\s*"((?:intent)[A-Za-z0-9_]+)"'),
        re.compile(r'LocalizedStringResource\s*=\s*"((?:intent|goal|callControl)[A-Za-z0-9_]+)"'),
        re.compile(r'IntentDescription\(\s*"((?:intent|goal|callControl)[A-Za-z0-9_]+)"'),
        re.compile(r'@Parameter\(\s*title:\s*"((?:intent)[A-Za-z0-9_]+)"'),
    )
    for rel in sorted(strict_localized_files):
        path = Path(rel)
        if not path.is_file():
            continue
        content = path.read_text(encoding="utf-8")
        for pat in strict_key_patterns:
            for match in pat.finditer(content):
                for raw_key in match.groups():
                    if not raw_key:
                        continue
                    normalized = re.sub(r'\\\([^)]*\)', '%lld', raw_key)
                    if normalized not in ko_keys and re.sub(r'\\\([^)]*\)', '%@', raw_key) not in ko_keys:
                        errors.append(f"{rel}: localization key {normalized!r} missing from Localizable.strings")

    strict_line_allowlist = {
        "App/CallMemoryCoordinator.swift": (
            "recallResultPrefix =",
            "recallEmptyResult =",
            "lateMemoryPrefix =",
            'let label = topic.isEmpty ? "기억" : topic',
        ),
    }
    legacy_or_non_ui_hangul_files = {
        "App/AgentCardGallery.swift",
        "App/AutomationsView.swift",
        "App/AutomationTriggerSheet.swift",
        "App/BridgeCallSession.swift",
        "App/CallAISelector.swift",
        "App/CallAISelectorSheet.swift",
        "App/CallAppShortcuts.swift",
        "App/CallBridgeCoordinator.swift",
        "App/CallContextLoader.swift",
        "App/CallDiagnosticsSupport.swift",
        "App/CallFeedbackCoordinator.swift",
        "App/CallInstructionAssembler.swift",
        "App/CallProfileView.swift",
        "App/CallRuntime.swift",
        "App/CallRuntimeTestHarness.swift",
        "App/CallScreenShareCoordinator.swift",
        "App/CallTestSyntheticVideo.swift",
        "App/CallView.swift",
        "App/CatchUpSampleData.swift",
        "App/Chat/ChatTimeline.swift",
        "App/ControlConsentGuard.swift",
        "App/ControlDeviceHarness.swift",
        "App/ControlDeviceLabView.swift",
        "App/ControlTargetTestView.swift",
        "App/DictationEndpoint.swift",
        "App/EchoBargeInFilter.swift",
        "App/ScreenControlLoop.swift",
        "App/InstalledAppResolver.swift",
        "App/MementoView.swift",
        "App/MobileDesk.swift",
        "App/SkydiveCommandAdapter.swift",
        "App/SpeechVoice.swift",
        "App/TailscaleSettingsView.swift",
        "App/TunnelProtocol.swift",
    }

    for swift_file in swift_files:
        rel = swift_file.as_posix()
        if rel in legacy_or_non_ui_hangul_files:
            continue
        raw_text = swift_file.read_text(encoding="utf-8")
        cleaned_text = strip_default_value_blocks(raw_text, rel)
        allowed_markers = strict_line_allowlist.get(rel, ())
        for line_no, line in strip_pure_debug_blocks(cleaned_text):
            if any(marker in line for marker in allowed_markers):
                continue
            if hangul_re.search(line):
                errors.append(f"{rel}:{line_no}: hardcoded single-language Hangul text")

    if errors:
        raise SystemExit("localization check failed:\n" + "\n".join(errors[:25]))
    print(f"localization check passed ({len(ko_keys)} keys)")


def check(*command, output=DEVNULL):
    return run(command, check=True, stdout=output, stderr=PIPE if output == PIPE else STDOUT).stdout


def call_runtime_check():
    sdk_flags = ()
    if sys.platform == "darwin":
        sdk = check("xcrun", "--sdk", "iphoneos", "--show-sdk-path", output=PIPE).decode().strip()
        sdk_flags = ("-sdk", sdk)
    runtime_sources = (
        "App/ScreenControlAuth.swift", "App/ScreenControlClient.swift", "App/ScreenControlLoop.swift",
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
        "App/AppStrings.swift", "App/CellularControlStart.swift", "App/CallAppIntents.swift", "App/CallIdleMonitor.swift",
        *BRIDGE_SOURCES, "App/BridgeCallSession.swift",
        "App/DictationEvent.swift", "App/DictationEndpoint.swift", "App/DictationBackend.swift",
        "App/CallAISelector.swift", "App/CallDiagnosticsSupport.swift", "App/CallReconnectController.swift",
        "App/CallTaskStatusController.swift", "App/CallTaskCoordinator.swift",
        "App/CallRuntime.swift",
        "App/CallScreenShareCoordinator.swift", "App/CallMemoryCoordinator.swift",
        "App/CallFeedbackCoordinator.swift", "App/CallBridgeCoordinator.swift", "App/CallRuntimeTestHarness.swift",
        "App/ScreenShareCapture.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
    )
    for flags, suffix in [((), ""), (("-D", "MOBILE_DESK_LOCAL_TUNNEL_TEST"), "-local")]:
        check("swiftc", "-frontend", "-parse", *sdk_flags, "-target", "arm64-apple-ios17.0",
              "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "MOBILE_DESK_CONTROL_ENGINE", *flags, *sorted(Path("App").rglob("*.swift")), output=None)
        if sys.platform == "darwin":
            check("swiftc", "-typecheck", *sdk_flags, "-target", "arm64-apple-ios17.0",
                  "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                  "App/AppStrings.swift", "App/ControlLiveActivity.swift", "App/CellularControlStart.swift",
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
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift",
          "App/ScreenControlAuth.swift", "App/CallReconnectController.swift",
          "Tools/CallReconnectControllerCheck.swift",
          "-o", "build/call-reconnect-controller-check", output=None)
    check("build/call-reconnect-controller-check", output=PIPE)
    print("build/call-reconnect-controller-check passed")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AppStrings.swift", "App/ControlLiveActivity.swift",
          "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          *BRIDGE_SOURCES, "App/CallTaskStatusController.swift",
          "Tools/CallTaskStatusCheck.swift",
          "-o", "build/call-task-status-check", output=None)
    check("build/call-task-status-check", output=PIPE)
    print("build/call-task-status-check passed")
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


def bridge_event_check():
    runner = Path("Bridge/src/bridge/runner.rs").read_text(encoding="utf-8").split("#[cfg(test)]")[0]
    sent = set(re.findall(r'(?:\bemit|\blog\.push)\(\s*"([a-z_]+)"', runner))
    session = Path("App/BridgeCallSession.swift").read_text(encoding="utf-8")
    handled = set(re.findall(r'^        case "([a-z_]+)":$', session, re.MULTILINE))
    missing = sorted(sent - handled)
    if not sent or missing:
        raise SystemExit(f"bridge call events the app does not handle: {', '.join(missing) or 'no events found'}")
    print(f"bridge event check passed ({len(sent)} events)")


def chat_model_check():
    check("swiftc", "-D", "DEBUG", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, *CHAT_MODEL_SOURCES, "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          "App/AgentCardSurface.swift", "Tools/ChatModelCheck.swift", "-o", "build/chat-model-check", output=None)
    check("build/chat-model-check", output=None)


def portable_swift_checks():
    localization_check()
    bridge_event_check()
    if sys.platform == "darwin":
        chat_model_check()
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentCardSurface.swift", "Tools/AgentCardCheck.swift", "-o", "build/agent-card-check", output=None)
    check("build/agent-card-check", output=None)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentBotAvatar.swift", "Tools/AgentBotAvatarCheck.swift",
          "-o", "build/agent-bot-avatar-check", output=None)
    check("build/agent-bot-avatar-check", output=None)
    print("build/agent-bot-avatar-check passed")
    check("swiftc", "-swift-version", "5", "-O",
          *(f"ThirdParty/BotAvatarsKit/Sources/BotAvatarsKit/{name}.swift" for name in ("BotAvatarEngine", "BotAvatarTypes")),
          "Tools/BotAvatarMotionCheck.swift", "-o", "build/bot-avatar-motion-check", output=None)
    check("build/bot-avatar-motion-check", output=None)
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
          *BRIDGE_SOURCES, "App/Chat/ChatNavigation.swift", "App/Chat/ChatTimeline.swift", "App/TunnelProtocol.swift", "Tools/BridgeClientCheck.swift",
          "-o", "build/bridge-client-check", output=None)
    check("build/bridge-client-check", output=PIPE)
    print("build/bridge-client-check passed")
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              *BRIDGE_SOURCES, "App/CrateDeviceIdentity.swift", "App/TunnelProtocol.swift", "Tools/CrateDeviceCheck.swift",
              "-o", "build/crate-device-check", output=None)
        check("build/crate-device-check", output=None)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, "App/Chat/ChatNavigation.swift", "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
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
          "App/AppStrings.swift", *BRIDGE_SOURCES, "App/CatchUpCard.swift", "App/CatchUpSampleData.swift", "App/CatchUpStore.swift", "App/AppHaptics.swift", "App/AppMotion.swift", "Tools/CatchUpCardCheck.swift",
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
              "App/ControlConsentGuard.swift", "App/DictationEvent.swift", *BRIDGE_SOURCES,
              "App/BridgeCallSession.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallInstructionAssembler.swift",
              "App/CallTransport.swift", "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift",
              "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
              "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift", "App/ScreenControlAuth.swift",
              "App/ScreenControlClient.swift", "App/ScreenControlLoop.swift", "Tools/ScreenControlCheck.swift", "-o", "build/screen-control-check", output=None)
        check("build/screen-control-check", output=None)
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
