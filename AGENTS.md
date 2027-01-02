# Mobile Desk

Read `README.md` first, then the spec in `Docs/Specs` for the area you change.

## Build and test

```sh
python3 -B Tools/test.py --quick
python3 -B Tools/secret_scan.py --all
xcodegen generate
xcodebuild build -scheme MobileDesk -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
```

`AccessibilityAuditTests` takes about an hour on a simulator, so GitHub does not run it. When you change a screen it covers, run it yourself with `-only-testing:MobileDeskUITests/AccessibilityAuditTests`.

Run `python3 -B Tools/test.py` without `--quick` for the full set, or add `--only App/CardInbox.swift` to run only the checks that use that file. GitHub runs the full set on `main` after each merge, and on pull requests from forks. On other pull requests it runs only the Rust tests and the secret scan, so run the checks for what you changed before you open one. If you change Rust code, run these in `Bridge` or `ControlEngine`:

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

## Device checks

A runner on the owner's Mac plays the steps in `Tests/Device` on a test iPad before a change is merged. `basic.json` runs for every app change.

Add or edit a file there when `basic.json` does not reach what you changed and the simulator cannot prove it, such as a change to calls, screen sharing, screen control, the VPN or what the app does in another app. Text, layout, tools and documents do not need one. See `Tests/Device/README.md` for the steps. Do not play them yourself.

## Exploratory test

To use the merged app like an owner and look for bugs in the simulator, follow `Docs/ExploratoryTest.md`.

## Do not

- Commit signing teams, bundle IDs, device names or identifiers, private addresses, pairing files, tokens, account data or personal screenshots. This repository is public.
- Copy code from reference projects. Write what it should do, then implement it from that description.
- Add limits, confirmations or warnings that nobody asked for.
- Use a physical device, a real account or a paid service without the owner's approval.
- Add code comments, except safety notes for `unsafe`, license notices and markers that tools read. Explain reasons in the commit.
- Build a text key from parts. Write the full key, and change Korean and English together.

## Before you say it is done

- The checks above pass, and every criterion in the issue is met. Say what you could not check.
- You looked at the changed screen on a small iPhone and an iPad, at normal and largest text size.
- You know what happens when the network drops, the app goes to the background, a phone call arrives or the device locks.
- A device test has a picture from before and after, and uses a value that an earlier test could not have left behind.
- If the same place breaks a third time, fix the cause instead of adding another guard.
