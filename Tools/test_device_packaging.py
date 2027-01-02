#!/usr/bin/env python3
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

if __package__:
    from . import prepare_device_deps as deps
else:
    import prepare_device_deps as deps


def block(text, key):
    match = re.search(rf"^{re.escape(key)}:\n((?: +[^\n]+\n)+)", text, re.MULTILINE)
    if not match:
        raise AssertionError(f"Missing YAML section: {key}")
    return textwrap.dedent(match[1])


class DeviceProjectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.spec = deps.SPEC.read_text(encoding="utf-8")
        targets = block(cls.spec, "targets")
        cls.app = block(targets, "MobileDesk")
        cls.route = block(targets, "MobileDeskRoute")

    def test_app(self):
        self.assertIn("type: application", self.app)
        self.assertIn("path: ../App\n", block(self.app, "sources"))
        info = block(block(self.app, "info"), "properties")
        self.assertEqual(re.findall(r"^UIBackgroundModes: (.+)$", info, re.MULTILINE),
                         ["[audio, fetch, processing, remote-notification, screen-capture]"])
        self.assertIn('- "$(PRODUCT_BUNDLE_IDENTIFIER).widgetRefresh"\n', info)
        self.assertIn('BGTaskSchedulerPermittedIdentifiers: ["$(PRODUCT_BUNDLE_IDENTIFIER).widgetRefresh"]\n',
                      (deps.ROOT / "project.yml").read_text(encoding="utf-8"))
        self.assertIn('+ ".widgetRefresh"', (deps.ROOT / "App/MobileDesk.swift").read_text(encoding="utf-8"))
        self.assertIn("NSMicrophoneUsageDescription:", info)
        self.assertIn("NSSpeechRecognitionUsageDescription:", info)
        self.assertIn("UIFileSharingEnabled: true\n", info)
        self.assertIn("LSSupportsOpeningDocumentsInPlace: true\n", info)
        self.assertIn('NSBonjourServices: ["_remotepairing-pairable-host._tcp.", "_remotepairing._tcp."]\n', info)
        self.assertNotIn("MOBILE_DESK_LOCAL_TUNNEL_TEST", self.spec)
        self.assertIn("- target: MobileDeskRoute\n  embed: true", block(self.app, "dependencies"))

    def test_display_name_override_preserves_release_default(self):
        base = block(block(self.spec, "settings"), "base")
        self.assertIn("MOBILE_DESK_DISPLAY_NAME: Mobile Desk\n", base)
        self.assertIn('MOBILE_DESK_COMMIT: "dev"\n', base)
        app_info = block(block(self.app, "info"), "properties")
        self.assertIn('CFBundleDisplayName: "$(MOBILE_DESK_DISPLAY_NAME)"\n', app_info)
        self.assertIn('MobileDeskCommit: "$(MOBILE_DESK_COMMIT)"\n', app_info)
        route_info = block(block(self.route, "info"), "properties")
        self.assertIn("CFBundleDisplayName: Mobile Desk Route\n", route_info)
        widgets = block(block(self.spec, "targets"), "MobileDeskWidgets")
        widgets_info = block(block(widgets, "info"), "properties")
        self.assertIn("CFBundleDisplayName: Mobile Desk Control\n", widgets_info)
        widgets_sources = block(widgets, "sources")
        self.assertIn("path: ../App/CellularControlStart.swift\n", widgets_sources)
        self.assertIn("path: ../App/CallAppIntents.swift\n", widgets_sources)
        deps.validate_spec()

    def test_extensions_compile_the_same_app_files_as_the_simulator_project(self):
        simulator = block((deps.ROOT / "project.yml").read_text(encoding="utf-8"), "targets")
        device = block(self.spec, "targets")
        for target in ("MobileDeskShare", "MobileDeskWidgets"):
            def files(targets):
                return sorted(re.findall(r"path: (?:\.\./)?(App/\S+)", block(block(targets, target), "sources")))
            self.assertTrue(files(device))
            self.assertEqual(files(device), files(simulator), target)

    def test_control_center_single_widget_and_intents(self):
        widget_src = (deps.ROOT / "Widgets/ControlLiveActivityWidget.swift").read_text(encoding="utf-8")
        control_widgets = re.findall(r"\bstruct\s+(\w+)\s*:\s*ControlWidget\b", widget_src)
        self.assertEqual(control_widgets, ["CallToggleControlWidget"])
        self.assertIn("ControlLiveActivityWidget()", widget_src)
        self.assertIn("CallToggleControlWidget()", widget_src)
        self.assertIn("ControlWidgetButton(action: ToggleCallIntent())", widget_src)
        self.assertNotIn("ScreenShareCallControlWidget", widget_src)
        self.assertNotIn("EndCallControlWidget", widget_src)

        intents_src = (deps.ROOT / "App/CallAppIntents.swift").read_text(encoding="utf-8")
        self.assertNotIn("openAppWhenRun = true", intents_src)
        self.assertNotIn("includeScreenShare: false", intents_src)
        self.assertNotIn("case needsForeground", intents_src)
        for intent_name in ("StartCallIntent", "StartScreenShareCallIntent", "ToggleCallIntent"):
            self.assertRegex(
                intents_src,
                rf"\bstruct\s+{intent_name}\s*:\s*AudioRecordingIntent,\s*LiveActivityIntent\b",
            )
        self.assertIn("CallIntentBus.shared.startCall(includeScreenShare: true)", intents_src)
        self.assertIn("CallIntentBus.shared.toggleCall(includeScreenShare: true)", intents_src)
        self.assertIn("[.background, .foreground(.dynamic)]", intents_src)

        shortcuts_src = (deps.ROOT / "App/CallAppShortcuts.swift").read_text(encoding="utf-8")
        self.assertIn("StartCallIntent()", shortcuts_src)
        self.assertIn("ToggleCallIntent()", shortcuts_src)
        self.assertIn("EndCallIntent()", shortcuts_src)
        self.assertNotIn("StartScreenShareCallIntent()", shortcuts_src)

    def test_extension(self):
        self.assertIn("type: app-extension", self.route)
        sources = block(self.route, "sources")
        self.assertIn("path: ../Route/Extension", sources)
        self.assertIn("path: ../App/TunnelProtocol.swift", sources)
        self.assertIn("path: ../App/SharedWidgetStore.swift", sources)
        self.assertIn("path: ../App/DecisionNotification.swift", sources)
        base = block(block(self.route, "settings"), "base")
        self.assertIn("APPLICATION_EXTENSION_API_ONLY: YES", base)
        self.assertIn("SKIP_INSTALL: YES", base)
        props = block(block(self.route, "info"), "properties")
        self.assertIn('MobileDeskAppGroup: "$(MOBILE_DESK_APP_GROUP)"', props)
        extension = block(props, "NSExtension")
        self.assertIn("NSExtensionPointIdentifier: com.apple.networkextension.packet-tunnel", extension)
        self.assertIn('NSExtensionPrincipalClass: "$(PRODUCT_MODULE_NAME).PacketTunnelProvider"', extension)

    def test_provider_entitlements(self):
        for target in (self.app, self.route):
            props = block(block(target, "entitlements"), "properties")
            self.assertIn("com.apple.developer.networking.networkextension: [packet-tunnel-provider]", props)
            self.assertIn('com.apple.security.application-groups: ["$(MOBILE_DESK_APP_GROUP)"]', props)

    def test_extension_only_engine(self):
        self.assertNotRegex(self.app + block(self.spec, "settings"), r"RouteLab|Route/Engine")
        self.assertNotIn("-lresolv", block(self.spec, "settings"))
        self.assertIn("../Route/Engine/cmd/archive", self.route)
        self.assertIn("build/DeviceDeps/RouteLab.h", self.route)
        self.assertIn("-lresolv", self.route)
        links = block(self.route, "dependencies")
        self.assertIn("framework: ../build/DeviceDeps/RouteLab.a", links)
        for framework in ("NetworkExtension", "Security", "CoreFoundation", "WidgetKit"):
            self.assertIn(f"sdk: {framework}.framework", links)

    def test_app_only_control_engine(self):
        base = block(block(self.app, "settings"), "base")
        self.assertIn('SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) MOBILE_DESK_CONTROL_ENGINE"', base)
        self.assertIn('OTHER_LDFLAGS: "$(inherited) -lresolv"', base)
        self.assertIn("sdk: SystemConfiguration.framework", block(self.app, "dependencies"))
        self.assertIn('SWIFT_OBJC_BRIDGING_HEADER: "$(SRCROOT)/../build/DeviceDeps/mobile_desk_control.h"', base)
        self.assertIn('"$(SRCROOT)/../build/DeviceDeps"', block(base, "HEADER_SEARCH_PATHS"))
        self.assertIn("framework: ../build/DeviceDeps/libmobile_desk_control.a\n  link: true\n  embed: false",
                      block(self.app, "dependencies"))
        self.assertNotRegex(self.route + block(self.spec, "settings"), r"(?i)mobile_desk_control|ControlEngine")
        self.assertEqual(self.spec.count("libmobile_desk_control.a"), 1)

    def test_control_source_distribution(self):
        header = deps.ROOT / "ControlEngine/include/mobile_desk_control.h"
        self.assertIn("#define MD_CONTROL_ABI_VERSION 1u", header.read_text(encoding="utf-8"))
        for directory in (deps.ROOT / "App", deps.ROOT / "Tools", header.parent):
            for suffix in (".a", ".p12", ".mobileprovision"):
                self.assertEqual(list(directory.rglob(f"*{suffix}")), [])

    def test_signing_placeholders(self):
        deps.validate_spec()
        self.assertIn('DEVELOPMENT_TEAM: "$(MOBILE_DESK_SIGNING_TEAM)"', self.spec)
        self.assertNotRegex(self.spec, r"\b[A-Z0-9]{10}\b|@|(?i:\.ts\.net)")
        self.assertEqual(re.findall(r"MOBILE_DESK_\w+_ID: (\S+)", self.spec),
                         ["org.example.MobileDesk", "org.example.MobileDesk.route", "org.example.MobileDesk.widgets"])

    def test_privacy_check_rejects_changes(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "spec.yml"
            for item in ("A" * 10, "@", ".ts.net", "example.invalid", "SECRET", "API_KEY",
                         "private.a", "local.h", "CODE_SIGN_IDENTITY", "PROVISIONING_PROFILE"):
                with self.subTest(item=item), self.assertRaises(ValueError):
                    path.write_text(self.spec + "# " + item + "\n", encoding="utf-8")
                    deps.validate_spec(path)
            for value in ("$(MOBILE_DESK_SIGNING_TEAM)", "org.example.MobileDesk", "$(MOBILE_DESK_APP_ID)"):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    path.write_text(self.spec.replace(value, "changed"), encoding="utf-8")
                    deps.validate_spec(path)


class PreparationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.output = self.root / "device deps"
        self.framework = self.root / deps.WEBRTC
        self.env = dict(os.environ, PATH=f"{self.root}:/usr/bin:/bin", GOPROXY="direct", GONOPROXY="*")
        self.script = Path(deps.__file__)
        for name in ("go", "xcrun", "cargo"):
            self.executable(name, "exit 99")

    def executable(self, name, script):
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + textwrap.dedent(script), encoding="utf-8")
        path.chmod(0o755)

    def cli(self, *args, success=True):
        result = subprocess.run([sys.executable, "-B", str(self.script), *args],
                                cwd=self.root, env=self.env, text=True, capture_output=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        return result.stderr

    def framework_fixture(self, **overrides):
        entry = dict(LibraryIdentifier="ios-arm64", LibraryPath="WebRTC.framework",
                     SupportedPlatform="ios", SupportedArchitectures=["arm64"])
        entry.update(overrides)
        binary = self.framework / "ios-arm64/WebRTC.framework/WebRTC"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_bytes(b"fixture")
        with (self.framework / "Info.plist").open("wb") as stream:
            plistlib.dump({"AvailableLibraries": [entry]}, stream)
        return binary

    def test_offline_default(self):
        plan = self.cli("--dry-run")
        self.assertTrue(plan["dry_run"])
        self.assertEqual(plan["GOPROXY"], "off")
        self.assertIn("passed", plan["safety"])
        self.assertIn("stub", plan["WebRTC"])
        self.assertEqual(Path(plan["output_dir"]), deps.ROOT / "build/DeviceDeps")
        self.assertEqual(Path(plan["build"]), deps.ROOT / "Route/Engine/build-ios.sh")
        self.assertEqual(plan["CARGO_NET_OFFLINE"], "true")
        self.assertEqual(plan["ControlEngine"]["command"],
                         ["cargo", "build", "--target", "aarch64-apple-ios", "--release", "--locked"])
        self.assertEqual(plan["ControlEngine"]["IPHONEOS_DEPLOYMENT_TARGET"], "27.0")
        self.assertEqual(Path(plan["ControlEngine"]["header"]), deps.ROOT / "ControlEngine/include/mobile_desk_control.h")
        self.assertIn("libmobile_desk_control.a", plan["products"])
        self.assertIn("mobile_desk_control.h", plan["products"])

    def test_no_dry_run_writes(self):
        self.framework_fixture()
        plan = self.cli("--dry-run", "--gomodcache", "cache", "--output-dir", self.output,
                        "--webrtc-path", self.framework)
        self.assertEqual(plan["WebRTC"]["slice"], "ios-arm64")
        self.assertEqual(Path(plan["GOMODCACHE"]), self.root / "cache")
        self.assertFalse(self.output.exists())
        self.assertFalse((self.root / "cache").exists())

    def test_control_features_require_explicit_selection(self):
        args = self.build_fixture()
        features = "verified-device"
        for options, selected in (([], ""), (["--control-features", features], features),
                                  (["--control-features", ""], "")):
            with self.subTest(options=options):
                self.env["EXPECTED_FEATURES"] = selected
                expected = deps.CARGO_BUILD + (["--features", selected] if selected else [])
                for mode in (["--dry-run"], []):
                    plan = self.cli(*args, *options, *mode)
                    self.assertEqual(plan["ControlEngine"]["command"], expected)
        self.cli("--dry-run", "--control-features=--all-features", success=False)

    def test_network_requires_explicit_flag(self):
        self.cli("--dry-run", "--allow-net", success=False)
        plan = self.cli("--dry-run", "--allow-network")
        self.assertEqual(plan["GOPROXY"], "inherited")
        self.assertEqual(plan["CARGO_NET_OFFLINE"], "inherited")

    def test_conflicting_modes(self):
        self.cli("--dry-run", "--route-only", "--webrtc-path", self.framework, success=False)

    def test_missing_framework(self):
        error = self.cli("--dry-run", "--webrtc-path", self.framework, success=False)
        self.assertIn(deps.WEBRTC, error)

    def test_bad_plist(self):
        self.framework.mkdir()
        for data in (b"bogus", b"<plist>", plistlib.dumps({})):
            (self.framework / "Info.plist").write_bytes(data)
            self.assertIn("Info.plist", self.cli("--dry-run", "--webrtc-path", self.framework, success=False))

    def test_incompatible_slices(self):
        for change in (dict(SupportedPlatformVariant="simulator"), dict(SupportedPlatform="macos"),
                       dict(SupportedArchitectures=["x86_64"]), dict(SupportedArchitectures="arm64"),
                       dict(LibraryIdentifier=".."), dict(LibraryPath="../WebRTC.framework")):
            with self.subTest(change=change):
                self.framework_fixture(**change)
                self.cli("--dry-run", "--webrtc-path", self.framework, success=False)

    def test_missing_binary(self):
        self.framework_fixture().unlink()
        self.assertIn("binary", self.cli("--dry-run", "--webrtc-path", self.framework, success=False))

    def test_static_framework(self):
        self.framework_fixture().write_bytes(b"!<arch>\n")
        self.assertFalse(self.cli("--dry-run", "--webrtc-path", self.framework)["WebRTC"]["embed"])

    def test_failed_build_preserves_previous_archive(self):
        self.output.mkdir()
        archive = self.output / "RouteLab.a"
        archive.write_bytes(b"previous")
        self.cli("--route-only", "--output-dir", self.output, success=False)
        self.assertEqual(list(self.output.iterdir()), [archive])
        self.assertEqual(archive.read_bytes(), b"previous")

    def build_fixture(self):
        if not deps.BUILD.is_file():
            source = self.root / "source"
            (source / "Tools").mkdir(parents=True)
            self.script = source / "Tools" / self.script.name
            shutil.copyfile(deps.__file__, self.script)
            shutil.copyfile(deps.SPEC, source / "Tools/device_project.yml")
            header = Path("ControlEngine/include/mobile_desk_control.h")
            (source / header).parent.mkdir(parents=True)
            shutil.copyfile(deps.ROOT / header, source / header)
            builder = source / "Route/Engine/build-ios.sh"
            builder.parent.mkdir(parents=True)
            self.executable(builder, """
                GOOS=ios GOARCH=arm64 go build -o "$1/RouteEngine.a"
                printf RouteEngineStart > "$1/bridge.h"
            """)
        self.executable("xcrun", "echo fixture")
        self.executable("go", """
            test "$GOPROXY" = off
            test "$GONOPROXY" = none
            test "$GOTOOLCHAIN" = local
            test "$GOSUMDB" = off
            test "$GOMODCACHE" = "$EXPECTED_CACHE"
            test "$GOOS/$GOARCH" = ios/arm64
            while [ "$1" != -o ]; do shift; done
            printf archive > "$2"
        """)
        self.executable("cargo", """
            test -z "${MOBILE_DESK_SIGNING_TEAM:-}"
            test "$CARGO_NET_OFFLINE" = true
            test "$IPHONEOS_DEPLOYMENT_TARGET" = 27.0
            test "$(basename "$PWD")" = ControlEngine
            test "$1 $2 $3 $4 $5" = "build --target aarch64-apple-ios --release --locked"
            target="$3"
            shift 5
            if test -n "${EXPECTED_FEATURES:-}"; then
                test "$1" = --features
                test "$2" = "$EXPECTED_FEATURES"
                shift 2
            fi
            test "$#" = 2
            test "$1" = --target-dir
            mkdir -p "$2/$target/release"
            printf control > "$2/$target/release/libmobile_desk_control.a"
        """)
        self.env["EXPECTED_CACHE"] = str(self.root / "cache")
        self.env["CARGO_NET_OFFLINE"] = "false"
        self.env["IPHONEOS_DEPLOYMENT_TARGET"] = "13.0"
        return ["--output-dir", self.output, "--gomodcache", "cache"]

    def test_build_script_and_switch_back_to_stub(self):
        args = self.build_fixture()
        binary = self.framework_fixture()
        self.env["MOBILE_DESK_SIGNING_TEAM"] = "fixture-team"
        plan = self.cli(*args, "--webrtc-path", self.framework)
        self.assertNotIn("fixture-team", json.dumps(plan))
        self.assertEqual(sorted(plan["products"]), sorted(path.name for path in self.output.iterdir()))
        self.assertEqual((self.output / "libmobile_desk_control.a").read_bytes(), b"control")
        self.assertEqual((self.output / "mobile_desk_control.h").read_bytes(),
                         (deps.ROOT / "ControlEngine/include/mobile_desk_control.h").read_bytes())
        self.assertEqual((self.output / "RouteLab.a").read_bytes(), b"archive")
        self.assertIn("RouteEngineStart", (self.output / "RouteLab.h").read_text())
        self.assertEqual((self.output / binary.relative_to(self.root)).read_bytes(), b"fixture")
        linkage = self.output / "Linkage.yml"
        self.assertIn("../build/DeviceDeps/Linkage.yml", block(deps.SPEC.read_text(), "include"))
        targets = json.loads(linkage.read_text())["targets"]
        self.assertEqual(targets, {"MobileDesk": {"dependencies": [
            {"framework": deps.WEBRTC, "link": True, "embed": True}]}})
        self.cli(*args, "--route-only")
        self.assertEqual(json.loads(linkage.read_text())["targets"]["MobileDesk"]["dependencies"], [])
        self.assertNotIn("fixture-team", linkage.read_text())
        self.assertNotIn("MOBILE_DESK_LOCAL_TUNNEL_TEST", deps.SPEC.read_text())
        self.assertIn("BGTaskSchedulerPermittedIdentifiers", deps.SPEC.read_text())
        self.assertIn("$(PRODUCT_BUNDLE_IDENTIFIER).control.enroll.*", deps.SPEC.read_text())

    def test_cargo_failure_preserves_installed_products(self):
        args = self.build_fixture()
        self.output.mkdir()
        previous = {"RouteLab.a": b"old route", "libmobile_desk_control.a": b"old control",
                    "mobile_desk_control.h": b"old header", "Linkage.yml": b"old linkage"}
        for name, data in previous.items():
            (self.output / name).write_bytes(data)
        for script in ("exit 1", "exit 0", 'mkdir -p "$7/$3/release" && touch "$7/$3/release/libmobile_desk_control.a"'):
            with self.subTest(script=script):
                self.executable("cargo", script)
                self.cli(*args, success=False)
                self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()}, previous)

    def test_reject_public_output(self):
        error = self.cli("--dry-run", "--output-dir", deps.ROOT / "App", success=False)
        self.assertIn("outside the source tree", error)


if __name__ == "__main__":
    unittest.main()
