import argparse
import os
import re
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from subprocess import DEVNULL, PIPE, STDOUT, CalledProcessError, run

import device_checks

ROOT = Path(__file__).resolve().parents[1]
PLAN = {}
DEVICE_CHECK_BUILDS = (((), ""), (("-D", "MOBILE_DESK_DEVICE_CHECK"), "-device"))
BRIDGE_SOURCES = tuple(sorted(str(path.relative_to(ROOT)) for path in (ROOT / "App/Bridge").glob("*.swift")))
CARD_SOURCES = ("App/AgentCardSurface.swift", "App/CardInbox.swift", "App/CrateDeviceIdentity.swift")
PEER_SOURCES = (
    "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
    "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
    "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
    "App/CallCoordinator.swift", "App/ControlExecutor.swift",
    "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift", "App/SkydiveChannelCodec.swift",
    "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift", "App/SystemCallAudio.swift",
    "App/WebRTCPeerAdapter.swift", "App/SkydiveBrowserAuth.swift",
)
CHAT_MODEL_SOURCES = tuple(f"App/Chat/{name}.swift" for name in (
    "ChatCards", "ChatModel", "ChatModelConnection", "ChatNavigation", "ChatScroll", "ChatTimeline",
    "Conversation", "Conversations", "ConversationSending",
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
                tool("plutil", "-lint", str(path), output=PIPE)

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
        "App/CallAction.swift",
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
        "App/PressRequest.swift",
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


def tool(*command, output=DEVNULL):
    return run(command, check=True, stdout=output, stderr=PIPE if output == PIPE else STDOUT).stdout


def check(*command):
    PLAN[tuple(map(str, command))] = None


def run_plan(only=()):
    builds = [command for command in PLAN if command[0] == "swiftc"]
    for name in only:
        if not any(name in part for command in builds for part in command[1:]):
            raise SystemExit(f"no check uses {name}")
    if only:
        builds = [command for command in builds if any(name in part for name in only for part in command[1:])]
    outputs = [command[command.index("-o") + 1] for command in builds if "-o" in command]
    programs = [command for command in PLAN if command[0] != "swiftc" and (not only or command[0] in outputs)]
    if sorted(outputs) != sorted(program[0] for program in programs):
        raise SystemExit("every check must be built once and run once")
    for output in outputs:
        Path(output).unlink(missing_ok=True)
    started = time.monotonic()
    with ThreadPoolExecutor(max(2, (os.cpu_count() or 1) * 2 // 3)) as pool:
        running = [pool.submit(run, command, check=True, stdout=PIPE, stderr=STDOUT) for command in builds]
        try:
            for build in as_completed(running):
                build.result()
        except CalledProcessError:
            pool.shutdown(cancel_futures=True)
            raise
    print(f"{len(builds)} builds finished in {time.monotonic() - started:.0f} seconds")
    for command in programs:
        for line in run(command, check=True, stdout=PIPE, stderr=STDOUT).stdout.splitlines():
            if line.startswith((b"Synthetic endpoints:", b"Early app open trial:")):
                print(line.decode())
        print(f"{command[0]} passed")


def speech_quality_check():
    lab = ("Tools/SpeechQuality/SpeechQualityLog.swift", "Tools/SpeechQuality/SpeechPlayback.swift")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *lab, "Tools/SpeechQualityCheck.swift", "-o", "build/speech-quality-check")
    check("build/speech-quality-check")
    sdk = tool("xcrun", "--sdk", "iphoneos", "--show-sdk-path", output=PIPE).decode().strip()
    check("swiftc", "-typecheck", "-sdk", sdk, "-target", "arm64-apple-ios27.0",
          "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *lab, "Tools/SpeechQuality/SpeechQualityApp.swift",
          "App/AudioInterruption.swift", "App/SpeechLocale.swift", "App/SpeechVoice.swift")


def call_runtime_check():
    sdk_flags = ()
    if sys.platform == "darwin":
        sdk = tool("xcrun", "--sdk", "iphoneos", "--show-sdk-path", output=PIPE).decode().strip()
        sdk_flags = ("-sdk", sdk)
    runtime_sources = (
        "App/ScreenControlAuth.swift", "App/ScreenControlClient.swift", "App/PressRequest.swift", "App/ScreenControlLoop.swift",
        "App/CallProfile.swift", "App/SkillDocument.swift",
        "App/CallSessionCore.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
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
        "App/CallAISelector.swift", "App/DeskColor.swift", "App/TintedButtonStyle.swift", "App/CallDiagnosticsSupport.swift", "App/CallReconnectController.swift",
        "App/CallTaskStatusController.swift", "App/CallTaskCoordinator.swift",
        "App/AppHaptics.swift", "App/CallTextDraft.swift", "App/CallRuntime.swift",
        "App/CallScreenShareCoordinator.swift", "App/CallMemoryCoordinator.swift",
        "App/CallFeedbackCoordinator.swift", "App/DecisionNotification.swift", "App/CallBridgeCoordinator.swift", "App/CallRuntimeTestHarness.swift",
        "App/ScreenShareCapture.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
    )
    for flags, suffix in [((), ""), (("-D", "MOBILE_DESK_LOCAL_TUNNEL_TEST"), "-local")]:
        check("swiftc", "-frontend", "-parse", *sdk_flags, "-target", "arm64-apple-ios27.0",
              "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "MOBILE_DESK_CONTROL_ENGINE", *flags, *sorted(Path("App").rglob("*.swift")))
        if sys.platform == "darwin":
            check("swiftc", "-typecheck", *sdk_flags, "-target", "arm64-apple-ios27.0",
                  "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
                  "App/AppStrings.swift", "App/ControlLiveActivity.swift", "App/CellularControlStart.swift",
                  "App/CallAppIntents.swift", "App/SharedWidgetStore.swift",
                  "Widgets/AgentStatusWidget.swift", "Widgets/ControlLiveActivityWidget.swift")
        binary = "build/call-runtime-check" + suffix
        check("swiftc", *flags, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "CALL_RUNTIME_CHECK", *runtime_sources,
              "Tools/MockNetworkMonitor.swift", "Tools/StandInAgentActions.swift", "Tools/CallRuntimeCheck.swift", "-o", binary)
        check(binary)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallIdleMonitor.swift", "Tools/CallIdleMonitorCheck.swift",
          "-o", "build/call-idle-monitor-check")
    check("build/call-idle-monitor-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift",
          "App/Bridge/ByteStream.swift", "App/ScreenControlAuth.swift", "App/CallReconnectController.swift",
          "Tools/CallReconnectControllerCheck.swift",
          "-o", "build/call-reconnect-controller-check")
    check("build/call-reconnect-controller-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AppStrings.swift", "App/ControlLiveActivity.swift",
          "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          *BRIDGE_SOURCES, "App/CallTaskStatusController.swift",
          "Tools/CallTaskStatusCheck.swift",
          "-o", "build/call-task-status-check")
    check("build/call-task-status-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *runtime_sources, "Tools/CallDiagnosticsCheck.swift", "-o", "build/call-diagnostics-check")
    check("build/call-diagnostics-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CELLULAR_ANYWHERE_CHECK",
          *runtime_sources, "Tools/MockNetworkMonitor.swift", "Tools/CellularAnywhereCheck.swift", "-o", "build/cellular-anywhere-check")
    check("build/cellular-anywhere-check")
    for flags, suffix in DEVICE_CHECK_BUILDS:
        binary = "build/call-ai-selector-check" + suffix
        check("swiftc", *flags, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "CALL_AI_SELECTOR_CHECK",
              *runtime_sources, "Tools/StandInAgentActions.swift", "Tools/CallAISelectorCheck.swift", "-o", binary)
        check(binary)


def control_enrollment_check():
    binary = "build/control-enrollment-check"
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/ControlTrustStore.swift", "App/ControlEnrollment.swift", "App/ControlEnrollmentView.swift",
          "Tools/ControlEnrollmentCheck.swift", "-o", binary)
    check(binary)


def swift_check(debug=False):
    if sys.platform.startswith("linux") and not debug:
        print("Linux Swift checks. Apple integration requires Darwin, CryptoKit and VoiceTests.")
        return portable_swift_checks()
    binary = "build/integration" if debug else "build/check"
    flags = ("-D", "DEBUG") if debug else ()
    check("swiftc", "-swift-version", "6", *flags,
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/MementoClient.swift",
          "App/CallContextLoader.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/CallSessionCore.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/SkydiveAccount.swift", "App/SkydiveAuth.swift",
          "Tools/CallProfileCheck.swift", "Tools/MementoCheck.swift",
          "App/DictationEvent.swift", "App/DictationEndpoint.swift", "App/SpeechLocale.swift",
          "Tools/Check.swift", "-o", binary)
    check(binary)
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


def agent_actions_check():
    sources = (
        *BRIDGE_SOURCES, *CHAT_MODEL_SOURCES, *CARD_SOURCES, "App/SharedWidgetStore.swift", "App/TunnelProtocol.swift",
        "App/CatchUpCard.swift", "App/CatchUpSampleData.swift", "App/CatchUpStore.swift",
        "App/AppHaptics.swift", "App/AppMotion.swift", "App/AppStrings.swift",
        "App/CallAction.swift", "App/AgentActions.swift", "App/BridgeCallSession.swift", "App/CallSessionCore.swift",
        "App/CallInstructionAssembler.swift", "App/CallTransport.swift", "App/ControlConsentGuard.swift", "App/DictationEvent.swift",
        "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift", "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift",
        "App/SkydiveCommandAdapter.swift", "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift",
        "App/ScreenControlAuth.swift", "App/ScreenControlClient.swift",
    )
    for tool_name, extra in (("AgentActions", ()), ("AgentIntents", ("App/AgentIntents.swift", "App/DecisionNotification.swift"))):
        binary = f"build/{tool_name}-check"
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "CATCHUP_CARD_CHECK",
              *sources, *extra, f"Tools/{tool_name}Check.swift", "-o", binary)
        check(binary)


def chat_model_check():
    check("swiftc", "-D", "DEBUG", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, *CHAT_MODEL_SOURCES, "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          *CARD_SOURCES, "App/AgentCardSample.swift", "Tools/ChatModelCheck.swift", "-o", "build/chat-model-check")
    check("build/chat-model-check")


def webrtc_audio_check():
    folder = Path("build/webrtc-stand-in")
    folder.mkdir(exist_ok=True)
    tool("swiftc", "-swift-version", "5", "-parse-as-library", "-module-name", "WebRTC",
         "-emit-module", "-emit-module-path", str(folder / "WebRTC.swiftmodule"),
         "-emit-library", "-static", "Tools/WebRTCStandIn.swift", "-o", str(folder / "libWebRTC.a"), output=PIPE)
    for flags, suffix in DEVICE_CHECK_BUILDS:
        binary = "build/webrtc-audio-check" + suffix
        check("swiftc", *flags, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-I", str(folder), "-L", str(folder), "-lWebRTC", *PEER_SOURCES, "Tools/WebRTCAudioCheck.swift", "-o", binary)
        check(binary)


def portable_swift_checks():
    localization_check()
    bridge_event_check()
    if sys.platform == "darwin":
        chat_model_check()
        speech_quality_check()
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/Chat/ChatMarkdownParser.swift", "Tools/ChatMarkdownCheck.swift",
          "-o", "build/chat-markdown-check")
    check("build/chat-markdown-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentCardSurface.swift", "Tools/AgentCardCheck.swift", "-o", "build/agent-card-check")
    check("build/agent-card-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/AgentBotAvatar.swift", "Tools/AgentBotAvatarCheck.swift",
          "-o", "build/agent-bot-avatar-check")
    check("build/agent-bot-avatar-check")
    check("swiftc", "-swift-version", "5", "-O",
          *(f"ThirdParty/BotAvatarsKit/Sources/BotAvatarsKit/{name}.swift" for name in ("BotAvatarEngine", "BotAvatarTypes")),
          "Tools/BotAvatarMotionCheck.swift", "-o", "build/bot-avatar-motion-check")
    check("build/bot-avatar-motion-check")
    for flags, suffix in DEVICE_CHECK_BUILDS:
        binary = "build/speech-voice-check" + suffix
        check("swiftc", *flags, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "SPEECH_VOICE_CHECK",
              "App/SpeechLocale.swift", "App/SpeechVoice.swift", "App/CallVoiceSpeaker.swift", "Tools/SpeechVoiceCheck.swift",
              "-o", binary)
        check(binary)
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/DictationEvent.swift", "App/DictationBackend.swift", "Tools/DictationBackendCheck.swift",
          "-o", "build/dictation-backend-check")
    check("build/dictation-backend-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CALL_PROFILE_CHECK", "App/CallProfile.swift", "App/SkillDocument.swift", "Tools/CallProfileCheck.swift",
          "App/MementoClient.swift", "App/CallContextLoader.swift",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "Tools/CallSessionCheck.swift",
          "-o", "build/call-session-check")
    check("build/call-session-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/InstalledAppResolver.swift", "Tools/InstalledAppResolverCheck.swift",
          "-o", "build/installed-app-resolver-check")
    check("build/installed-app-resolver-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/DictationEvent.swift", "App/DictationEndpoint.swift", "App/InstalledAppResolver.swift",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift",
          "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift",
          *BRIDGE_SOURCES, "App/BridgeCallSession.swift",
          "Tools/EarlyAppOpenRule.swift", "Tools/EarlyAppOpenTrialCheck.swift",
          "-o", "build/early-app-open-trial-check")
    check("build/early-app-open-trial-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/ControlLiveActivity.swift", "Tools/ControlLiveActivityCheck.swift",
          "-o", "build/control-live-activity-check")
    check("build/control-live-activity-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "DEBUG",
          "App/ControlLiveActivity.swift", "Tools/ControlLiveActivityCheck.swift",
          "-o", "build/control-live-activity-debug-check")
    check("build/control-live-activity-debug-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/CallTransport.swift",
          "App/ControlConsentGuard.swift", "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift",
          "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift", "Tools/SkydiveCommandAdapterCheck.swift",
          "-o", "build/skydive-command-adapter-check")
    check("build/skydive-command-adapter-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_TRANSPORT_CHECK",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/CallAudioPolicy.swift", "Tools/SkydiveTransportCheck.swift",
          "-o", "build/skydive-transport-check")
    check("build/skydive-transport-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_ACCOUNT_CHECK",
          "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift", "App/CallTransport.swift",
          "App/SkydiveHistory.swift", "App/SkydiveAccount.swift", "Tools/SkydiveAccountCheck.swift",
          "-o", "build/skydive-account-check")
    check("build/skydive-account-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CALL_COORDINATOR_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "Tools/CallCoordinatorCheck.swift", "-o", "build/call-coordinator-check")
    check("build/call-coordinator-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_EXECUTOR_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "Tools/ControlExecutorCheck.swift",
          "-o", "build/control-executor-check")
    check("build/control-executor-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_AUTH_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift", "App/SkydiveAuth.swift",
          "App/SkydiveChannelCodec.swift", "Tools/SkydiveAuthCheck.swift",
          "-o", "build/skydive-auth-check")
    check("build/skydive-auth-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_ROUTE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/DeviceControlRoute.swift",
          "Tools/ControlRouteCheck.swift", "-o", "build/control-route-check")
    check("build/control-route-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, "App/Chat/ChatNavigation.swift", "App/Chat/ChatTimeline.swift", "App/TunnelProtocol.swift", "Tools/BridgeClientCheck.swift",
          "-o", "build/bridge-client-check")
    check("build/bridge-client-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, "App/TunnelProtocol.swift", "Tools/GrantBoundaryCheck.swift",
          "-o", "build/grant-boundary-check")
    check("build/grant-boundary-check")
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              *BRIDGE_SOURCES, "App/CrateDeviceIdentity.swift", "App/TunnelProtocol.swift", "Tools/CrateDeviceCheck.swift",
              "-o", "build/crate-device-check")
        check("build/crate-device-check")
        check("swiftc", "-typecheck", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              *BRIDGE_SOURCES, *CARD_SOURCES, *CHAT_MODEL_SOURCES, "App/TunnelProtocol.swift",
              "App/SharedWidgetStore.swift", "Tools/AgentDeskCheck.swift")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *BRIDGE_SOURCES, "App/Chat/ChatNavigation.swift", "App/TunnelProtocol.swift", "App/SharedWidgetStore.swift",
          "App/SharedHandoffInbox.swift", "ShareExtension/ShareModel.swift", "Tools/WidgetShareCheck.swift",
          "-o", "build/widget-share-check")
    check("build/widget-share-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "SKYDIVE_LIVE_BRIDGE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/SkydiveAccount.swift", "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift",
          "App/CallCoordinator.swift", "App/ControlExecutor.swift",
          "App/DeviceControlRoute.swift", "App/SkydiveAuth.swift", "App/SkydiveChannelCodec.swift",
          "App/EchoBargeInFilter.swift", "App/SkydiveTransport.swift",
          "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift", "App/ScreenShareCapture.swift",
          "Tools/SkydiveLiveBridgeCheck.swift", "-o", "build/skydive-live-bridge-check")
    check("build/skydive-live-bridge-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "TUNNEL_PROTOCOL_CHECK",
          "App/CallTransport.swift", "App/CallSessionCore.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift",
          "App/SkydiveHistory.swift", "App/DeviceControlRoute.swift", "App/TunnelProtocol.swift",
          "App/TunnelIPC.swift", "Tools/TunnelProtocolCheck.swift",
          "-o", "build/tunnel-protocol-check")
    check("build/tunnel-protocol-check")
    if Path("Route/Extension").is_dir() or sys.platform != "linux":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "-D", "TUNNEL_PROTOCOL_CHECK", "-D", "TUNNEL_EXTENSION_CHECK",
              "App/CallTransport.swift", "App/CallSessionCore.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift", "App/ControlConsentGuard.swift",
              "App/SkydiveHistory.swift", "App/DeviceControlRoute.swift", "App/TunnelProtocol.swift",
              "App/TunnelIPC.swift", "Route/Extension/LocalPacketReflector.swift", "Route/Extension/Reflect.swift",
              "Route/Extension/NetworkPlan.swift", "Route/Extension/TunnelMemory.swift",
              "Route/Extension/MacGoalPresenter.swift", "App/DecisionNotification.swift",
              "Tools/TunnelProtocolCheck.swift", "-o", "build/tunnel-extension-check")
        check("build/tunnel-extension-check")
    else:
        print("Tunnel extension check requires Route/Extension sources.")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_SOCKET_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/LocalControlSocket.swift", "App/PinnedControlDriver.swift",
          "Tools/ControlSocketCheck.swift", "-o", "build/control-socket-check")
    check("build/control-socket-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "WEBRTC_PEER_CHECK",
          *PEER_SOURCES, "Tools/WebRTCPeerCheck.swift",
          "-o", "build/webrtc-peer-check")
    check("build/webrtc-peer-check")
    if sys.platform == "darwin":
        webrtc_audio_check()
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          *PEER_SOURCES, "App/ScreenShareCapture.swift",
          "Tools/ScreenShareCaptureCheck.swift", "-o", "build/screen-share-capture-check")
    check("build/screen-share-capture-check")
    control_enrollment_check()
    call_runtime_check()
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "-D", "CONTROL_ENGINE_BRIDGE_CHECK",
          "App/CallProfile.swift", "App/SkillDocument.swift", "App/CallSessionCore.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
          "App/ControlConsentGuard.swift", "App/CallTransport.swift", "App/SkydiveHistory.swift",
          "App/CallAudioPolicy.swift", "App/CallContextLoader.swift", "App/MementoClient.swift", "App/CallCoordinator.swift",
          "App/ControlExecutor.swift", "App/DeviceControlRoute.swift", "App/LocalControlSocket.swift",
          "App/PinnedControlDriver.swift", "App/TunnelProtocol.swift", "App/TunnelIPC.swift",
          "App/ControlEngineBridge.swift", "Tools/ControlEngineBridgeCheck.swift",
          "-o", "build/control-engine-bridge-check")
    check("build/control-engine-bridge-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "CONTROL_TRUST_STORE_CHECK",
          "App/ControlTrustStore.swift", "Tools/ControlTrustStoreCheck.swift",
          "-o", "build/control-trust-store-check")
    check("build/control-trust-store-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
          "App/DeviceImageCache.swift", "Tools/DeviceImageCacheCheck.swift",
          "-o", "build/device-image-cache-check")
    check("build/device-image-cache-check")
    check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors", "-D", "CATCHUP_CARD_CHECK",
          "App/AppStrings.swift", "App/TunnelProtocol.swift", *BRIDGE_SOURCES, "App/CatchUpCard.swift", "App/CatchUpSampleData.swift", "App/CatchUpStore.swift", "App/AppHaptics.swift", "App/AppMotion.swift", "Tools/CatchUpCardCheck.swift",
          "-o", "build/catchup-card-check")
    check("build/catchup-card-check")
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "Runner/RunnerLog.swift", "Runner/RunnerProtocol.swift", "Tools/RunnerProtocolCheck.swift",
              "-o", "build/runner-protocol-check")
        check("build/runner-protocol-check")


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--quick", action="store_true", help="Run only the non-debug Swift CLI check.")
    parser.add_argument("--only", action="append", default=[], metavar="NAME",
                        help="Run only the Swift checks that compile a file or have a name containing NAME. Can be repeated.")
    args = parser.parse_args()
    os.chdir(Path(__file__).resolve().parents[1])
    Path("build").mkdir(exist_ok=True)
    device_checks.check()
    if args.quick:
        swift_check()
        return run_plan()
    if not args.only:
        tool(sys.executable, "-B", "Tools/test_device_checks.py", output=None)
        tool(sys.executable, "-B", "Tools/test_device_packaging.py", output=None)
        tool(sys.executable, "-B", "Tools/check_release_contents.py", output=None)
    swift_check()
    if sys.platform == "darwin":
        check("swiftc", "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
              "App/ControlConsentGuard.swift", "App/DictationEvent.swift", *BRIDGE_SOURCES,
              "App/BridgeCallSession.swift", "App/CallSessionCore.swift", "App/TunnelProtocol.swift", "App/CallAction.swift", "App/CallInstructionAssembler.swift",
              "App/CallTransport.swift", "App/SkydiveHistory.swift", "App/ScreenShareCapture.swift",
              "App/SkydiveChannelCodec.swift", "App/InstalledAppResolver.swift", "App/SkydiveCommandAdapter.swift",
              "App/SkydiveAccount.swift", "App/SkydiveAuth.swift", "App/SkydiveBrowserAuth.swift", "App/ScreenControlAuth.swift",
              "App/ScreenControlClient.swift", "App/PressRequest.swift", "App/ScreenControlLoop.swift", "Tools/ScreenControlCheck.swift", "-o", "build/screen-control-check")
        check("build/screen-control-check")
        agent_actions_check()
    swift_check(debug=True)
    run_plan(args.only)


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
