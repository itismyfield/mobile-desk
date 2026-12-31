# Mobile Desk

Read `README.md` first, then the spec in `Docs/Specs` for the area you change.

## Build and test

```sh
python3 -B Tools/test.py --quick
python3 -B Tools/secret_scan.py --all
xcodegen generate
xcodebuild build -scheme MobileDesk -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
```

Run `python3 -B Tools/test.py` without `--quick` for the full set. If you change Rust code, run these in `Bridge` or `ControlEngine`:

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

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
