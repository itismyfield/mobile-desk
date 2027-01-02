# Device checks

Each JSON file here is one check that a runner plays on a test iPad before a change is merged. The runner is not part of this repository.

- `basic.json` runs for every app change.
- Another file runs when the change adds or edits it. Add or edit a file when a change needs its own proof on a device.

`python3 -B Tools/test.py` checks the files without a device.

## Before a check can run

- The iPad and the app use Korean, because steps find things by the text on the screen.
- The app is signed in to ChatGPT, **ChatGPT** with **화면 조작** (Screen control) is chosen for calls, and device control is set up. `screen-sharing-control.json` also needs a Skydive sign-in. It switches to Skydive and restores Screen control afterward.
- The app is built with the `MOBILE_DESK_DEVICE_CHECK` compilation condition, so nearby voices do not reach the call and the check makes no noise. Typed text works in every call type. Other builds do not change.

| Call type | Microphone | Voice |
| --- | --- | --- |
| Skydive, with or without screen sharing | The call sends silence from start to end. Reconnecting or turning the microphone back on does not change this. | The voice from ChatGPT arrives but makes no sound. |
| Screen control | The app ignores what dictation hears. | The app speaks at volume 0. |
| Agent on a Mac | The app ignores what dictation hears. | The app speaks at volume 0. |

## File

| Field | Meaning |
| --- | --- |
| `steps` | The steps, played in order. Required. The check fails at the first step that fails. |
| `numbers` | Random whole numbers, picked again each time the steps are played. Each name is one lowercase letter with its lowest and highest value: `{"a": [12, 31]}`. |
| `repeat` | How many times to play all the steps, from 1 to 5. The default is 1. |

Write `{a}` in `tap`, `see`, `gone`, `say`, `timeout_shows` or the text of a `batch` action to use a number, and `{a*b}` to use a product. A product has no thousands separator, but Calculator shows one, so pick numbers with a product below 1000 or use text that does not depend on it.

## Steps

A step is an object with exactly one of these:

| Step | Value | What it does |
| --- | --- | --- |
| `open` | `"app"`, `"calculator"` or `"safari"` | Opens Mobile Desk or that app. No other app is allowed. |
| `tap` | pattern | Scrolls until a label matches, then taps it. The runner refuses labels that sign out, delete, pay, approve, reject, enroll or reset. |
| `see` | pattern | Waits until the text is on the screen. It does not scroll. |
| `gone` | pattern | Waits until the text is no longer on the screen. |
| `share` | `true` | Opens the call tab and shares the screen. Starts a call or adds sharing to a voice-only call. Fails if the screen is already shared. |
| `lock` | `true` | Locks the iPad, verifies that it requires a passcode, waits 20 seconds and unlocks it. |
| `say` | text | Types the text in the call and sends it. Mobile Desk must be open on the call tab. |
| `hang_up` | `true` | Opens Mobile Desk and ends the call. |
| `start` | name | Starts a timer. |
| `stop` | name | Stops the timer that `start` began and records the seconds. |
| `clear_calculator` | `true` | Opens Calculator and clears it, so an old result cannot pass the check. |
| `batch` | list of actions | Runs the actions in one `control-ctl batch`, built from the commit being checked. Fails if the batch fails. |
| `restart` | `true` | Quits Mobile Desk and opens it again. The iPad does not restart. |

These fields can be added to a step:

| Field | Used by | Meaning |
| --- | --- | --- |
| `within` | `see`, `gone` | Seconds to wait. The default is 15. |
| `max` | `stop` | The check fails if the timer shows more seconds than this. Without it, the time is only recorded. |
| `timeout_shows` | `batch` | Pattern. The step passes only if the last wait times out, the result names the text it waited for, and the screen in the result has text that matches the pattern. |

A pattern is a Python regular expression that can match part of a label. Use `^` and `$` to match a whole label or line. In JSON, write a backslash twice.

The actions in `batch` are `open`, `tap_text`, `type`, `wait_for_text`, `wait_for_text_gone` and `wait_for_stable`, written as `control-ctl` takes them. `open` takes `"app"` with one of the names above instead of a bundle ID, and `tap_text` needs `"exact": true`. The other steps use a fixed copy of `control-ctl`, so only `batch` checks changes to it.

After the last step, or when a step fails, the runner ends the call and goes to the Home Screen.

In `screen-sharing-control.json`, the runner looks for the paste permission prompt during the `korean` timer. Each `paste_prompt` result reports how many screen samples it checked and whether any showed the prompt. A prompt that appears and disappears between samples can go unnoticed. If the runner identifies a Safari request to paste from the test clipboard, it records the prompt before allowing the paste. The check still requires the exact Korean text and number in Safari. It never submits the text.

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
