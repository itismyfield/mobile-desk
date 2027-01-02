#!/usr/bin/env python3
"""Stage the private iOS dependencies without changing the simulator project."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from xml.parsers.expat import ExpatError

ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / "Tools/device_project.yml"
BUILD = ROOT / "Route/Engine/build-ios.sh"
CONTROL = ROOT / "ControlEngine"
CONTROL_LIB = "libmobile_desk_control.a"
CONTROL_HEADER = "mobile_desk_control.h"
RUST_TARGET = "aarch64-apple-ios"
DEPLOYMENT_TARGET = "27.0"
CARGO_BUILD = ["cargo", "build", "--target", RUST_TARGET, "--release", "--locked"]
DEFAULT_OUTPUT = ROOT / "build/DeviceDeps"
WEBRTC = "WebRTC.xcframework"
OFFLINE = {
    "GOENV": "off",
    "GOFLAGS": "",
    "GOTOOLCHAIN": "local",
    "GOPROXY": "off",
    "GONOPROXY": "none",
    "GOVCS": "*:off",
    "GOSUMDB": "off",
    "CARGO_NET_OFFLINE": "true",
}


def validate_spec(path=SPEC):
    text = path.read_text(encoding="utf-8")
    expected = {
        "DEVELOPMENT_TEAM": "$(MOBILE_DESK_SIGNING_TEAM)",
        "MOBILE_DESK_APP_ID": "org.example.MobileDesk",
        "MOBILE_DESK_ROUTE_ID": "org.example.MobileDesk.route",
        "MOBILE_DESK_WIDGETS_ID": "org.example.MobileDesk.widgets",
        "MOBILE_DESK_APP_GROUP": "group.$(MOBILE_DESK_APP_ID)",
    }
    for key, value in expected.items():
        values = re.findall(rf"(?m)^ *{key}: *([^\n]*)$", text)
        if [item.strip('"\' ') for item in values] != [value]:
            raise ValueError(f"Unexpected or missing {key} placeholder")
    ids = re.findall(r"(?m)^ *PRODUCT_BUNDLE_IDENTIFIER: *([^\n]*)$", text)
    if [item.strip('"\' ') for item in ids] != [
        "$(MOBILE_DESK_APP_ID)", "$(MOBILE_DESK_ROUTE_ID)", "$(MOBILE_DESK_WIDGETS_ID)",
        "$(MOBILE_DESK_APP_ID).share",
    ]:
        raise ValueError("Unexpected product bundle identifier")

    allowed = {
        "org.example.MobileDesk", "org.example.MobileDesk.route", "org.example.MobileDesk.widgets",
        "com.apple.developer.networking.networkextension",
        "com.apple.networkextension.packet-tunnel",
        "com.apple.widgetkit-extension", "com.apple.share-services",
        "com.apple.security.application-groups",
        "MobileDesk.plist", "MobileDeskRoute.plist", "MobileDeskWidgets.plist",
        "MobileDeskShare.plist", "MobileDeskWidgets.entitlements", "MobileDeskShare.entitlements",
        "SharedWidgetStore.swift", "Localizable.strings", "AppHaptics.swift", "TouchTargetButtonStyle.swift",
        "MobileDesk.entitlements", "MobileDeskRoute.entitlements",
        "NetworkExtension.framework", "Security.framework", "CoreFoundation.framework",
        "SystemConfiguration.framework", "BackgroundTasks.framework",
        "ActivityKit.framework", "AppIntents.framework", "WidgetKit.framework",
        "control.enroll",
        "_remotepairing-pairable-host._tcp", "_remotepairing._tcp",
        "TunnelProtocol.swift", "DecisionNotification.swift", "ControlLiveActivity.swift",
        "AppStrings.swift", "CellularControlStart.swift", "CallAppIntents.swift",
        "RouteLab.a", "RouteLab.h", WEBRTC, "Linkage.yml", "GoalAlert.yml",
        CONTROL_LIB, CONTROL_HEADER,
    }
    names = re.findall(r"[\w-]+(?:\.[\w-]+)+", text)
    if any(name not in allowed and not re.fullmatch(r"\d+\.\d+", name) for name in names):
        raise ValueError("Unapproved domain, host or identifier in device spec")
    if re.search(r"\b[A-Z0-9]{10}\b|\b[\da-fA-F-]{24,}\b|@|://|/Users/|/home/", text):
        raise ValueError("Possible personal identifier in device spec")
    if re.search(r"(?i)password|secret|token|api[_-]?key|private[ _-]?key|bearer|udid|"
                 r"provisioning_profile|code_sign_identity|sk-[\w-]{12,}", text):
        raise ValueError("Possible credential in device spec")


def validate_webrtc(root):
    if not root.is_dir() or root.name != WEBRTC:
        raise ValueError(f"Expected an existing {WEBRTC} directory")
    try:
        with (root / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException, ValueError, ExpatError) as error:
        raise ValueError(f"Cannot read {WEBRTC}/Info.plist") from error
    libraries = info.get("AvailableLibraries") if isinstance(info, dict) else None
    if not isinstance(libraries, list):
        raise ValueError("Missing AvailableLibraries in Info.plist")
    for entry in libraries:
        if not isinstance(entry, dict) or entry.get("SupportedPlatform") != "ios":
            continue
        archs = entry.get("SupportedArchitectures")
        if entry.get("SupportedPlatformVariant") or not isinstance(archs, list) or "arm64" not in archs:
            continue
        identifier = entry.get("LibraryIdentifier")
        library = entry.get("LibraryPath")
        if not isinstance(identifier, str) or not re.fullmatch(r"[\w-]+", identifier):
            raise ValueError("Invalid iOS LibraryIdentifier")
        if library not in ("WebRTC.framework", "libWebRTC.a", "WebRTC.a"):
            raise ValueError("Invalid WebRTC LibraryPath")
        binary = root / identifier / library
        if library.endswith(".framework"):
            binary /= "WebRTC"
        if root not in binary.resolve().parents or not binary.is_file():
            raise ValueError("Missing iOS arm64 slice binary")
        with binary.open("rb") as stream:
            magic = stream.read(8)
        if not magic:
            raise ValueError("Empty WebRTC slice binary")
        return identifier, library.endswith(".framework") and magic != b"!<arch>\n"
    raise ValueError("WebRTC requires an iOS arm64 device slice")


def validate_output(output):
    if output.is_relative_to(ROOT) and not output.is_relative_to(ROOT / "build"):
        raise ValueError("Device products must stay under build/ or outside the source tree")


def prepare(output, env, webrtc, embed, cargo_command):
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        stage = Path(temporary)
        subprocess.run([str(BUILD), str(stage)], cwd=ROOT, env=env, check=True)
        target_dir = stage / "cargo"
        subprocess.run([*cargo_command, "--target-dir", str(target_dir)], cwd=CONTROL,
                       env=dict(env, IPHONEOS_DEPLOYMENT_TARGET=DEPLOYMENT_TARGET), check=True)
        archive = target_dir / RUST_TARGET / "release" / CONTROL_LIB
        header = CONTROL / "include" / CONTROL_HEADER
        for path in (stage / "RouteEngine.a", stage / "bridge.h", archive, header):
            if not path.is_file() or path.is_symlink() or not path.stat().st_size:
                raise ValueError(f"Missing or empty build product: {path.name}")
        shutil.copyfile(header, stage / CONTROL_HEADER)
        products = {stage / "RouteEngine.a": "RouteLab.a", stage / "bridge.h": "RouteLab.h",
                    archive: CONTROL_LIB, stage / CONTROL_HEADER: CONTROL_HEADER}

        dependencies = []
        if webrtc:
            dependencies.append({"framework": WEBRTC, "link": True, "embed": embed})
            dest = output / WEBRTC
            if webrtc != dest:
                shutil.copytree(webrtc, stage / WEBRTC, symlinks=True)
                previous = stage / "previous"
                if dest.exists() or dest.is_symlink():
                    dest.rename(previous)
                try:
                    (stage / WEBRTC).rename(dest)
                except OSError:
                    if previous.exists() or previous.is_symlink():
                        previous.rename(dest)
                    raise
        linkage = {"targets": {"MobileDesk": {"dependencies": dependencies}}}
        (stage / "Linkage.yml").write_text(json.dumps(linkage) + "\n", encoding="utf-8")
        for source, name in products.items():
            source.replace(output / name)
        (stage / "Linkage.yml").replace(output / "Linkage.yml")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--dry-run", action="store_true", help="Validate and print the plan without writes")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--route-only", action="store_true", help="Build device libraries with WebRTC stubs")
    mode.add_argument("--webrtc-path", type=Path, help="Local WebRTC.xcframework")
    parser.add_argument("--gomodcache", type=Path)
    parser.add_argument("--control-features", default="", help="Comma-separated ControlEngine features for private tests")
    parser.add_argument("--output-dir", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--allow-network", action="store_true", help="Use the caller's Go and Cargo download settings")
    args = parser.parse_args()
    try:
        validate_spec()
        cargo_command = CARGO_BUILD.copy()
        if args.control_features:
            if not re.fullmatch(r"[a-z0-9_][a-z0-9_-]*(,[a-z0-9_][a-z0-9_-]*)*", args.control_features):
                raise ValueError("Expected comma-separated ControlEngine feature names")
            cargo_command.extend(["--features", args.control_features])
        output = args.output_dir.expanduser().resolve()
        validate_output(output)
        env = os.environ.copy()
        env.pop("MOBILE_DESK_SIGNING_TEAM", None)
        if not args.allow_network:
            env.update(OFFLINE)
        if args.gomodcache:
            env["GOMODCACHE"] = str(args.gomodcache.expanduser().resolve())
        webrtc = None
        embed = False
        plan = {
            "dry_run": args.dry_run,
            "safety": "passed: signing and bundle placeholders only, no private hosts or secrets detected",
            "build": str(BUILD),
            "output_dir": str(output),
            "products": ["RouteLab.a", "RouteLab.h", CONTROL_LIB, CONTROL_HEADER, "Linkage.yml"],
            "ControlEngine": {"directory": str(CONTROL), "command": cargo_command,
                              "header": str(CONTROL / "include" / CONTROL_HEADER),
                              "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET},
            "CARGO_NET_OFFLINE": "inherited" if args.allow_network else env["CARGO_NET_OFFLINE"],
            "GOPROXY": "inherited" if args.allow_network else env["GOPROXY"],
            "GOMODCACHE": env.get("GOMODCACHE", "Go default"),
            "WebRTC": "stub mode (real calls unavailable)",
        }
        if args.webrtc_path:
            webrtc = args.webrtc_path.expanduser().resolve()
            if output == webrtc or webrtc in output.parents or output / WEBRTC in webrtc.parents:
                raise ValueError("Input and output XCFrameworks cannot contain each other")
            identifier, embed = validate_webrtc(webrtc)
            plan["WebRTC"] = {"source": str(webrtc), "slice": identifier, "embed": embed}
            plan["products"].append(WEBRTC)
        if not args.dry_run:
            prepare(output, env, webrtc, embed, cargo_command)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(json.dumps(plan, indent=2))


if __name__ == "__main__":
    main()
