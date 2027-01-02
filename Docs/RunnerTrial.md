# UI Test Runner Trial (Issue #190)

This document describes the clean-room UI test runner trial prepared before Step 3 (Airplane Mode shortcut) of issue #190. Step 3 is held until the physical device results below are recorded and decided.

## What Was Built

The trial lives outside the main `MobileDesk` app so it can be removed cleanly if the trial fails:

- `Tools/runner_project.yml`: standalone XcodeGen spec producing two `bundle.ui-testing` variants:
  - `MobileDeskRunner`: embeds `XCTest.framework`, `XCUIAutomation.framework`, `XCTAutomationSupport.framework`, `XCTestCore.framework`, `XCTestSupport.framework`, and `libXCTestSwiftSupport.dylib` into `MobileDeskRunner-Runner.app/Frameworks` so `@executable_path/Frameworks` can resolve them without a mounted Developer Disk Image.
  - `MobileDeskRunnerStripped`: strips embedded XCTest frameworks so `devicectl` / Xcode can load them from the device's mounted Developer Disk Image.
- `Runner/RunnerProtocol.swift`: TCP newline-delimited JSON protocol with per-connection 256-bit random nonce, monotonic sequence numbers, HMAC-SHA256 signing (`nonce + "\n" + seq + "\n" + body`), lock gating (`tap` and `open` return `locked` while locked; `status` and `screenshot` run and report their actual result), and connect-failure classification (`no_route`, `refused`, `timeout`).
- `Runner/RunnerLog.swift`: 5-second JSONL heartbeat log (`ts`, `pid`, `boot_ts`, `locked`, `memory_bytes`, `network`, `event`) and post-restart analyzer separating confirmed termination causes (`completed` on clean test return, `terminated` on `SIGTERM`, `test_failed` via `XCTestCase.record(_:)` issue interception, `reboot` on boot timestamp change) from unobservable exits (`unobserved_exit` / `no_end_marker` on same boot; check device Jetsam logs over cable to see if memory caused a kill), plus `suspended` (>15 s heartbeat gap).
- `Runner/RunnerTest.swift`: clean-room `XCTestCase` using public `XCUIApplication`, `XCUIScreen`, `NWConnection`, and `NWPathMonitor`. Runs a fresh random two-number Calculator multiplication check locally (no Mac required), then connects to the Mac over Mobile Desk VPN (retrying every 5 s) to serve `status`, `open`, `read`, `tap`, and `screenshot`.
- `Tools/runner_trial.py`: Mac-side TCP server that signs commands with the shared 32-byte key from `RUNNER_SHARED_KEY_HEX` and prints per-step pass/fail and timing JSON.

### Second App & No-Touch Start Notes

- **Second signed app required:** Yes. An iOS `bundle.ui-testing` target builds as a separate `*-Runner.app` with its own bundle identifier and signing profile. Merging it into the main app is out of scope for this trial.
- **Background mode:** The built `MobileDeskRunner-Runner.app/Info.plist` preserves `UIBackgroundModes: [continuous]` from Xcode 27.3's `XCTRunner.app`. Whether iOS honors it without an active Xcode session must be measured on physical hardware. No audio workaround is added in this baseline trial.
- **Candidate no-touch launch:** An iOS Shortcuts automation using the **Open App** action targeting the runner app is the main candidate for launching without a touch. This is documented as a candidate only; no Shortcut or App Intent is implemented yet.

## Automated & Simulator Checks Completed

Checked with Xcode 27.3 on iOS 27.3 Simulator:

- **Protocol & log checks (`Tools/RunnerProtocolCheck.swift`):** Passed — verified HMAC-SHA256 signing, Swift/Python signature parity with `Tools/runner_trial.py`, replay/zero-seq/bad-signature/wrong-nonce rejection, lock gating, and log classification (`suspended`, `completed`, `terminated`, `test_failed`, `reboot`, `unobserved_exit`).
- **Unsigned iOS device builds (`CODE_SIGNING_ALLOWED=NO` with temporary `-xcconfig` outside repo):** Both `MobileDeskRunner` (6 XCTest binaries embedded in `Frameworks/`) and `MobileDeskRunnerStripped` (no embedded `Frameworks/`) built cleanly for `generic/platform=iOS`, and both resulting `PlugIns/*.xctest/Info.plist` files and runner bundle identifiers matched the temporary xcconfig overrides (`RunnerMacHost`, 64-hex `RunnerSharedKeyHex`, custom bundle IDs).
- **Direct launch without test configuration (`xcrun simctl launch` on iOS 27.3 Simulator):**
  - Without embedded XCTest frameworks: process aborts immediately in `dyld` (`Library not loaded: @rpath/XCTest.framework/XCTest`).
  - With XCTest frameworks supplied via `DYLD_FRAMEWORK_PATH` and no `.xctestconfiguration`: `MobileDeskRunner-Runner.app` launched, entered `MobileDeskRunnerTrial.testRunTrial()`, and wrote a `start` record to `runner-trial.jsonl`, then exited (code 0) when invoking `XCUIApplication` without a `testmanagerd` session (an unobservable exit with no end marker; recorded as `unobserved_exit` / `no_end_marker` under the updated analyzer). Physical iOS launch behavior may differ and must be checked on device.
- **Simulator round-trip (`com.apple.Preferences`, iOS 27.3 Simulator — Calculator is absent on Simulator):**
  - `hello`: 11 ms, prior direct-launch PID reported in `previous_runs`
  - `status`: passed (7 ms, ~34.4 MB footprint)
  - `open`: passed (57 ms)
  - `read`: passed (27 elements, 11.8 s)
  - `tap`: passed (1.6 s)
  - `screenshot`: passed (121,971-byte valid PNG, 69 ms)

> Calculator screen read/tap, real background/lock survival durations, post-restart icon launch, and cellular-only Mac-over-VPN reachability are **unverified** until tested on physical hardware below.

## Building for a Physical Device

`xcodebuild` does not override project-level build settings from shell environment variables alone. Write private signing and Mac endpoint values to a temporary `0600` `.xcconfig` file outside the repository and pass it with `-xcconfig` to both builds (never commit real values or pass the shared key in command-line arguments):

```sh
RUNNER_XCCONFIG="$(mktemp -t mobile-desk-runner.XXXXXX.xcconfig)"
chmod 600 "$RUNNER_XCCONFIG"
trap 'rm -f "$RUNNER_XCCONFIG"' EXIT

export RUNNER_SHARED_KEY_HEX="$(openssl rand -hex 32)"
export RUNNER_MAC_PORT="49210"

cat > "$RUNNER_XCCONFIG" <<EOF
MOBILE_DESK_SIGNING_TEAM = <your-team-id>
MOBILE_DESK_RUNNER_ID = <your-runner-bundle-id>
MOBILE_DESK_RUNNER_HOST_ID = <your-runner-bundle-id>.host
RUNNER_MAC_HOST = <mac-tailscale-ip>
RUNNER_MAC_PORT = ${RUNNER_MAC_PORT}
RUNNER_SHARED_KEY_HEX = ${RUNNER_SHARED_KEY_HEX}
EOF

xcodegen --spec Tools/runner_project.yml --project Tools
xcodebuild build-for-testing -project Tools/MobileDeskRunner.xcodeproj \
  -scheme MobileDeskRunner -destination "generic/platform=iOS" \
  -xcconfig "$RUNNER_XCCONFIG" -derivedDataPath build/dd-runner-ios
xcodebuild build-for-testing -project Tools/MobileDeskRunner.xcodeproj \
  -scheme MobileDeskRunnerStripped -destination "generic/platform=iOS" \
  -xcconfig "$RUNNER_XCCONFIG" -derivedDataPath build/dd-runner-ios
```

Verify both built `.xctest/Info.plist` files contain your host, a 64-character key, and custom bundle ID without printing the key:

```sh
for target in MobileDeskRunner MobileDeskRunnerStripped; do
  plist="build/dd-runner-ios/Build/Products/Debug-iphoneos/${target}-Runner.app/PlugIns/${target}.xctest/Info.plist"
  python3 - "$plist" <<'PY'
import os, plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
key = info.get("RunnerSharedKeyHex", "")
assert info.get("RunnerMacHost"), "missing RunnerMacHost"
assert len(key) == 64 and key == os.environ["RUNNER_SHARED_KEY_HEX"], "key mismatch"
print(sys.argv[1], "bundle:", info.get("CFBundleIdentifier"), "host_set:", bool(info.get("RunnerMacHost")), "key_len:", len(key))
PY
done
```

Start the Mac server before launching the runner on the device:

```sh
RUNNER_SHARED_KEY_HEX="$RUNNER_SHARED_KEY_HEX" \
  python3 -B Tools/runner_trial.py --listen-host 0.0.0.0 --listen-port "$RUNNER_MAC_PORT" \
  --target-bundle com.apple.calculator --screenshot-out /tmp/runner-device-shot.png
```

To pull `runner-trial.jsonl` over USB if the runner cannot reach the Mac:

```sh
xcrun devicectl device copy from --device "<device-id>" \
  --domain-type appDataContainer --domain-identifier "${MOBILE_DESK_RUNNER_ID}.xctrunner" \
  --source Documents/runner-trial.jsonl --destination /tmp/runner-trial.jsonl
```

## Physical Device Test Procedure

Record the iOS version, build variant (`MobileDeskRunner` vs `MobileDeskRunnerStripped`), and commit hash alongside every result.

### 1. Physical iPad mini

Note: iPad mini cannot substitute for cellular-only iPhone checks, and signing the runner for the first time requires registering its bundle ID on the developer account.

1. Install the runner (`MobileDeskRunner`, then repeat with `MobileDeskRunnerStripped`), unplug USB, and tap its Home Screen icon. Record whether it starts without Xcode and whether the local random Calculator multiplication check passes.
2. Leave it behind another app for 30 minutes, then with the device locked for 30 minutes. Record actual survival time, suspension gaps, and termination reason (`runner-trial.jsonl` + Jetsam logs over cable if `killed`).
3. Put the Mac on a different network, keep Mobile Desk VPN on, and run `Tools/runner_trial.py` to verify `status`, `open`, `read`, `tap`, and `screenshot` over Mobile Desk VPN. Note any connection failure class (`no_route`, `refused`, `timeout`).
4. Reboot the iPad mini while unplugged and repeat step 1 for both `MobileDeskRunner` and `MobileDeskRunnerStripped`.

### 2. Owner Cellular-Only iPhone (Track Under Issue #119 / #190)

Do not block automated pipelines on these checks; the owner runs them on a physical cellular iPhone:

1. **Runner on cellular only (Wi-Fi off, USB unplugged):** Repeat steps 1–4 above on cellular only, including unplugged reboot and Mac-over-VPN screenshot delivery.
2. **Step 2 (Cellular tunnel / Personal Hotspot check):** On cellular only with no pre-opened link, test which tunnel settings (and Personal Hotspot enabled) allow iOS to accept a new RemotePairing connection. Record the iOS version and each setting tried.
3. **Step 1 verification (`Last Disconnect` & `control-ctl link-status`):** Note that `Tests/Device/control-link.json` only verifies navigating to **Settings > Mobile Desk VPN > Remote Control Relay** and rendering the current relay status row without stopping the test runner's active VPN (the `Last Disconnect` row itself is UI-tested by `ControlLinkSettingsTests`). After a real disconnect on a physical device (VPN toggle, app update, or drop), verify that **Settings > Mobile Desk VPN > Remote Control Relay > Last Disconnect** and Mac `control-ctl --proxy-addr <ip>:49202 link-status` both report the expected reason and lifetime.
4. **Consecutive restore check:** The "three consecutive restores on app open" check from issue #190 runs only after choosing between the UI test runner route and the Step 3 Airplane Mode shortcut.

## Decision Gate

- If all four runner checks pass on physical cellular iOS 27 (icon launch Calculator read/tap, post-restart cellular launch, acceptable background/lock survival, and Mac-over-VPN screenshot), decide whether the runner becomes the fallback or main control route.
- If any check fails, proceed with Step 3 (Airplane Mode shortcut).
