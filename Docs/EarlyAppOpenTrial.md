# Early App Open Trial (Step 1)

This document records the offline Step 1 trial for issue #173: deciding whether to open one installed app from partial speech transcripts before the owner finishes speaking.

Live calls are **not** changed in Step 1. `App/` has no changes and `ScreenControlCallLoop` still ignores ordinary partial speech until the owner reviews these numbers and decides whether to proceed to Step 2.

## Rule

`Tools/EarlyAppOpenRule.swift` evaluates each partial transcript without a device and can produce at most one undoable action per utterance: opening a single visible installed app (`InstalledAppResolver.matches`).

- **Unique visible match only:** Hidden, internal, app-clip, uninstalled, and duplicate-name apps are never opened early.
- **Prefix-ambiguity guard:** When an app name at the end of an English partial transcript is a word-prefix of another installed app (such as `YouTube` when `YouTube Music` is also installed), the rule waits until a following word confirms the shorter name or completes the longer one.
- **Korean verb and correction handling:** Korean requires an explicit connective (`열어서`, `열고`, `켜서`, `켜고`, `실행해서`, `띄워서`, `들어가서`) or complete request verb (`열어 줘`, `켜 줘`, `실행해 줘`, etc.) after the app name. Bare stems (`열어`, `켜`), negative forms (`열지 마`, `안 열어도 돼`, `열어 두지 마`), questions (`열어 볼까?`), and location mentions (`사파리에서`) are ignored. Correction boundaries (`말고`, `아니라`, `대신`, `아니`) reset earlier candidates.
- **English clause handling:** English requires an imperative open verb (`open`, `launch`, `start`, `switch to`, `go to`, `bring up`, `pull up`) in a non-negated, non-conditional, non-question active clause.
- **Sensitive actions never start early:** Typing, sending, paying, and deleting are not representable by the rule output, and any partial containing sensitive action words is ignored. Stop utterances (`BridgeCallStopDetector.isStopUtterance`) are always ignored.

## How timing is measured

`Tools/EarlyAppOpenTrialCheck.swift` replays 66 synthetic Korean and English utterances (33 Korean, 33 English) at 20 ms steps through `App/DictationEndpoint.swift`, `App/BridgeCallSession.swift`, and `App/InstalledAppResolver.swift`.

For each utterance that opens the right app early, two time gains are measured:

- **Gain vs. final transcript:** `finalMS - decidedAtMS`, where `finalMS` is when `DictationEndpoint.shouldFinish` first triggers.
- **Gain vs. speech end:** `speechEndMS - decidedAtMS`, measuring time saved while the owner is still talking (0 ms when the decision happens at the end of a short sentence and only the endpoint pause is saved).

## Step 1 results

Reproduce with:

```sh
python3 -B Tools/test.py --only EarlyAppOpen
build/early-app-open-trial-check
```

### Summary counts

| Slice | Total | Right | Wrong | No decision (Hold / Missed) | Gain vs. final (min / med / mean / max) | Gain vs. speech end (min / med / mean / max) |
| --- | ---: | ---: | ---: | --- | --- | --- |
| All | 66 | 31 | 3 | 32 (31 / 1) | 1140 / 2460 / 2058 / 3140 ms | 0 / 1060 / 740 / 1740 ms |
| Korean | 33 | 16 | 1 | 16 (16 / 0) | 1180 / 1350 / 1876 / 2860 ms | 0 / 0 / 571 / 1480 ms |
| English | 33 | 15 | 2 | 16 (15 / 1) | 1140 / 2720 / 2252 / 3140 ms | 0 / 1340 / 921 / 1740 ms |

### By category

| Category | Total | Right | Wrong | No decision (Hold / Missed) | Gain vs. final (min / med / mean / max) | Gain vs. speech end (min / med / mean / max) |
| --- | ---: | ---: | ---: | --- | --- | --- |
| Multi-clause open | 14 | 14 | 0 | 0 (0 / 0) | 2580 / 2860 / 2835 / 3140 ms | 1240 / 1470 / 1455 / 1740 ms |
| Short open | 10 | 9 | 0 | 1 (0 / 1) | 1140 / 1180 / 1195 / 1240 ms | 0 / 0 / 0 / 0 ms |
| Corrections | 10 | 8 | 2 | 0 (0 / 0) | 1260 / 1350 / 1667 / 2540 ms | 0 / 0 / 322 / 1120 ms |
| Negations | 8 | 0 | 0 | 8 (8 / 0) | — | — |
| Mentions and questions | 10 | 0 | 0 | 10 (10 / 0) | — | — |
| Sensitive (type/send/pay/delete) | 8 | 0 | 0 | 8 (8 / 0) | — | — |
| Ambiguous or blocked | 6 | 0 | 1 | 5 (5 / 0) | — | — |

### Wrong and missed cases

- **Wrong (3 of 66, 3 of 34 early openings):**
  - `ko-corr-post-verb-5`: `"사파리 열어 줘 아니 유튜브 열어 줘"` — opened Safari at 1060 ms after the complete request `"사파리 열어 줘"`, before the owner corrected to YouTube at 1740 ms.
  - `en-corr-post-verb-5`: `"Open Safari, actually no, open Notes"` — opened Safari at 800 ms before the owner corrected to Notes at 1480 ms.
  - `en-ambig-stream-or-3`: `"Open Safari or Chrome"` — opened Safari at 780 ms before `"or"` arrived at 1040 ms.
- **Missed early open (1 of 34 open requests):**
  - `en-open-short-prefix-4`: `"Open YouTube"` — held safely because `YouTube Music` is also installed and no following word arrived before speech ended.

## Limits of Step 1

- Transcripts and timestamps are synthetic, not recordings from Apple `SpeechTranscriber` or real callers.
- App launch latency and live-call recovery when the final sentence asks for another app are not measured here; those belong to Step 2 if the owner decides to continue.
