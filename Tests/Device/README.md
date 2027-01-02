# Device checks

Each JSON file here is one check that a runner plays on a test iPad before a change is merged. The runner is not part of this repository.

- `basic.json` runs for every app change.
- Another file runs when the change adds or edits it. Add or edit a file when a change needs its own proof on a device.

`python3 -B Tools/test.py` checks the files without a device.

## Before a check can run

- The iPad and the app use Korean, because steps find things by the text on the screen.
- The app is signed in to ChatGPT, **ChatGPT** with **화면 조작** (Screen control) is chosen for calls, and device control is set up. `share` cannot start a call in Skydive mode.
- The app is built with the `MOBILE_DESK_DEVICE_CHECK` compilation condition, so nearby voices do not reach the call and the check makes no noise. Typed text works in every call type. Other builds do not change.

| Call type | Microphone | Voice |
| --- | --- | --- |
| Skydive, with or without screen sharing | The call sends silence from start to end. Reconnecting or turning the microphone back on does not change this. | The voice from ChatGPT arrives but makes no sound. |
| Screen control | The app ignores what the microphone hears, except for a single replay cycle started with `말하듯:` or `말하듯 기준:` in `say`. | The app speaks at volume 0. |
| Agent on a Mac | The app ignores what dictation hears. | The app speaks at volume 0. |

## File

| Field | Meaning |
| --- | --- |
| `steps` | The steps, played in order. Required. The check fails at the first step that fails. |
| `numbers` | Random whole numbers, picked again each time the steps are played. Each name is one lowercase letter with its lowest and highest value: `{"a": [12, 31]}`. |
| `repeat` | How many times to play all the steps, from 1 to 5. The default is 1. |

Write `{a}` in `tap`, `see`, `gone` or `say` to use a number, and `{a*b}` to use a product. A product has no thousands separator, but Calculator shows one, so pick numbers with a product below 1000 or use text that does not depend on it.

## Steps

A step is an object with exactly one of these:

| Step | Value | What it does |
| --- | --- | --- |
| `open` | `"app"`, `"calculator"` or `"safari"` | Opens Mobile Desk or that app. No other app is allowed. |
| `tap` | pattern | Scrolls until a label matches, then taps it. The runner refuses labels that sign out, delete, pay, approve, reject, enroll or reset. |
| `see` | pattern | Waits until the text is on the screen. It does not scroll. |
| `gone` | pattern | Waits until the text is no longer on the screen. |
| `share` | `true` | Opens the call tab, starts a screen-sharing call and returns to Mobile Desk. Fails if a call is already on. |
| `say` | text | Types the text in the call and sends it. Mobile Desk must be open on the call tab. |
| `hang_up` | `true` | Opens Mobile Desk and ends the call. |
| `start` | name | Starts a timer. |
| `stop` | name | Stops the timer that `start` began and records the seconds. |
| `clear_calculator` | `true` | Opens Calculator and clears it, so an old result cannot pass the check. |
| `restart` | `true` | Quits Mobile Desk and opens it again. The iPad does not restart. |

In Screen control calls built with `MOBILE_DESK_DEVICE_CHECK`, a `say` value starting with `말하듯:` streams the remaining words one by one (after a 1 second lead-in, 300 ms per word) through `DictationEndpoint` with early app opening enabled, while `말하듯 기준:` streams the exact same words with early app opening disabled. Ambient microphone speech stays ignored outside that replay cycle. The call screen displays a diagnostic line `E on|off speech=<ms> open=<ms> next=<ms> opens=<count>` where `open` and `next` are measured relative to the end of speech (negative means before speech ended).

These fields can be added to a step:

| Field | Used by | Meaning |
| --- | --- | --- |
| `within` | `see`, `gone` | Seconds to wait. The default is 15. |
| `max` | `stop` | The check fails if the timer shows more seconds than this. Without it, the time is only recorded. |

A pattern is a Python regular expression that can match part of a label. Use `^` and `$` to match a whole label or line. In JSON, write a backslash twice.

After the last step, or when a step fails, the runner ends the call and goes to the Home Screen.

## Example

```json
{
  "numbers": {"a": [2, 9], "b": [2, 9]},
  "repeat": 3,
  "steps": [
    {"clear_calculator": true},
    {"share": true},
    {"see": "^화면 조작 가능$", "within": 40},
    {"say": "계산기 앱에서 {a} 곱하기 {b} 계산해 줘."},
    {"start": "multiply"},
    {"see": "^\\W*{a*b}\\W*$", "within": 90},
    {"stop": "multiply", "max": 60},
    {"hang_up": true}
  ]
}
```
