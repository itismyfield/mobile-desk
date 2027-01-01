# Korean speech quality

Mobile Desk reads Korean with the iOS system voices. Before considering other voices, use the `SpeechQuality` app to check how well the system voices read numbers, dates, English product names, and sentences that mix Korean and English.

`SpeechQuality` is a separate app and is not included in Mobile Desk. It needs no server, account or microphone access. The sentences are in [sentences.json](../Tools/SpeechQuality/sentences.json).

## Measure on an iPhone

1. Run `xcodegen generate` in the repository root and open `MobileDesk.xcodeproj`.
2. Under **Signing & Capabilities** for the `SpeechQuality` target, choose your team and change the bundle ID if it is taken. Git ignores the generated project.
3. Choose the `SpeechQuality` scheme and your iPhone, then run it.
4. Choose a **Voice**, then tap **Play Remaining Sentences**.
5. Mark each sentence **Correct** or **Wrong**. For a wrong one, write what you heard. The small text is an example reading. Another natural reading with the same meaning is also correct.
6. Start with the automatic voice, then repeat with downloaded enhanced or premium voices.
7. Tap **Share Results** to get a Markdown table with the device model identifier, iOS version, voice, audio start time and your pronunciation notes.

Playback stops when the app leaves the foreground, the device locks, a call arrives or headphones disconnect. A sentence that did not finish is not recorded, so tap **Play Remaining Sentences** to continue. Results stay after you close the app, and replaying a sentence keeps its first time. To start over, delete the app and install it again.

## What is measured

The app picks a voice with `SpeechVoice.chatUtterance`, as chat does. Calls pick a voice by the same rule but do not remove symbols such as `#` first. A voice that is not Korean is shown in red. Sentences play at normal speed with the playback audio session, so the results do not include delays from the audio session of a live call.

The audio start time runs from the playback request to the first `willSpeakRangeOfSpeechString` callback. It includes choosing the voice and preparing audio. It is a callback time, not a recording of the sound. `didStart` is not used because it comes too early: on a Mac it arrived 3 to 30 ms after the request, while the first word came after 430 ms or more.

The first playback after launch also loads the voice, so it is listed separately from the median and maximum.
