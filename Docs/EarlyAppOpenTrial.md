# Early App Open Trial (Steps 1 & 2)

This document records the offline evaluation and Step 2 hardening for issue #173: opening at most one visible installed app from partial speech transcripts before the owner finishes speaking during a Screen Control call.

## Rule (`App/EarlyAppOpen.swift`)

`App/EarlyAppOpen.swift` defines `EarlyAppOpenRule` and `EarlyAppOpenSession`, shared between the live Screen Control call coordinator and the offline trial harness.

- **Unique visible match only:** Hidden, internal, app-clip, uninstalled, and duplicate-name apps are never opened early (`InstalledAppResolver.matches`).
- **Wait when later words could reverse intent:**
  - Korean `-서` connectives (`열어서`, `열고서`, `켜서`, `켜고서`, `실행해서`, `띄워서`, `들어가서`) open immediately.
  - Korean `-고` connectives (`열고`, `켜고`, `실행하고`, `띄우고`, `들어가고`) wait `700 ms` when at the end of a partial; when followed by a word starting with an auxiliary stem (`싶`, `있`, `계시`, `계신`, `계셔`, `계셨`, `말`, `나니`, `났`), the candidate is ignored (blocking `사파리 열고 싶지 않아`, `유튜브 켜고 있었어`); otherwise it opens immediately (`사파리 열고 카페 찾아 줘`).
  - Korean complete request verbs (`열어 줘`, `켜 주세요`, etc.) wait `700 ms` so post-verb self-corrections (`사파리 열어 줘 아니 유튜브 열어 줘`) can cancel the pending open.
  - English app names at the end of a partial (`Open Safari`, `Open YouTube`) wait `700 ms` so both longer app names (`YouTube Music`) and noun modifiers (`Open Safari settings`, `Open Safari tab`, `Open Safari history`, `Open Safari or Chrome`) cancel the candidate before opening.
  - English app names followed by an allowed continuation word (`and`, `then`, `to`, `for`, `so`, `please`, `now`, `instead`) or a trailing comma open immediately (`app` is treated as part of the app name and judged by the next word; `and <other app>` is blocked). Any other following word is ignored.
- **Sensitive actions never start early:** The decision type can only represent `.openApp` for one app, and partials containing typing, sending, paying, or deleting words are ignored. Stop utterances (`BridgeCallStopDetector.isStopUtterance`) are always ignored.

## Settle delay comparison (300 / 500 / 700 ms)

`Tools/EarlyAppOpenTrialCheck.swift` replays the original 66 synthetic Korean and English utterances (33 Korean, 33 English) at 20 ms steps through `App/DictationEndpoint.swift`, `App/BridgeCallSession.swift`, `App/InstalledAppResolver.swift`, and `App/EarlyAppOpen.swift`:

| Settle delay | Total | Right | Wrong | No decision (Hold / Missed) | Gain vs. final (min / med / mean / max) | Gain vs. speech end (min / med / mean / max) |
| --- | ---: | ---: | ---: | --- | --- | --- |
| 300 ms | 66 | 31 | 3 | 32 (32 / 0) | 840 / 1440 / 1769 / 2860 ms | -300 / 100 / 461 / 1480 ms |
| 500 ms | 66 | 32 | 2 | 32 (32 / 0) | 640 / 1650 / 1645 / 2860 ms | -500 / 280 / 333 / 1480 ms |
| **700 ms (selected)** | **66** | **34** | **0** | **32 (32 / 0)** | **440 / 1000 / 1466 / 2860 ms** | **-700 / -350 / 154 / 1480 ms** |

`700 ms` is the shortest tested delay with zero wrong opens across the 66-sentence corpus (improving Step 1's 31 right / 3 wrong / 1 missed to 34 right / 0 wrong / 0 missed) while still saving 2040–2860 ms vs. final on multi-clause opens and 440–540 ms vs. final on short single-clause opens.

## Step 2 offline results (700 ms settle delay)

Reproduce with:

```sh
python3 -B Tools/test.py --only EarlyAppOpenTrialCheck
build/early-app-open-trial-check
```

### Summary counts

| Slice | Total | Right | Wrong | No decision (Hold / Missed) | Gain vs. final (min / med / mean / max) | Gain vs. speech end (min / med / mean / max) |
| --- | ---: | ---: | ---: | --- | --- | --- |
| All (Step 1 corpus) | 66 | 34 | 0 | 32 (32 / 0) | 440 / 1000 / 1466 / 2860 ms | -700 / -350 / 154 / 1480 ms |
| Korean | 33 | 17 | 0 | 16 (16 / 0) | 480 / 640 / 1395 / 2860 ms | -700 / -700 / 88 / 1480 ms |
| English | 33 | 17 | 0 | 16 (16 / 0) | 440 / 1760 / 1537 / 2720 ms | -700 / 360 / 221 / 1340 ms |
| Hardening regressions | 14 | 5 | 0 | 9 (9 / 0) | 440 / 1560 / 1256 / 1920 ms | -700 / 380 / 36 / 640 ms |

### By category (66-sentence corpus)

| Category | Total | Right | Wrong | No decision (Hold / Missed) | Gain vs. final (min / med / mean / max) | Gain vs. speech end (min / med / mean / max) |
| --- | ---: | ---: | ---: | --- | --- | --- |
| Multi-clause open | 14 | 14 | 0 | 0 (0 / 0) | 2040 / 2560 / 2500 / 2860 ms | 700 / 1200 / 1120 / 1480 ms |
| Short open | 10 | 10 | 0 | 0 (0 / 0) | 440 / 480 / 490 / 540 ms | -700 / -700 / -700 / -700 ms |
| Corrections | 10 | 10 | 0 | 0 (0 / 0) | 560 / 640 / 996 / 2540 ms | -700 / -700 / -342 / 1120 ms |
| Negations | 8 | 0 | 0 | 8 (8 / 0) | — | — |
| Mentions and questions | 10 | 0 | 0 | 10 (10 / 0) | — | — |
| Sensitive (type/send/pay/delete) | 8 | 0 | 0 | 8 (8 / 0) | — | — |
| Ambiguous or blocked | 6 | 0 | 0 | 6 (6 / 0) | — | — |

## Remaining limits

- Korean causal `-서` statements (for example `유튜브 켜서 배터리가 닳았어`) and mid-sentence target changes after an early open has already started still rely on live mismatch recovery, where the AI is explicitly told which app was opened early and continues from the real screen.
- Physical device checks (`Tests/Device/early-app-open.json`, `Tests/Device/early-app-open-recovery.json`) stream synthetic words through `DictationEndpoint` in `MOBILE_DESK_DEVICE_CHECK` builds so ambient audio stays muted; real spoken-voice partial transcript latency and phrasing from Apple `SpeechTranscriber` still require live voice testing by the owner.
