# Exploratory test

One person or agent uses the merged app the way an owner would, in the simulator, and writes down what is broken or confusing. It finds what the done-when list of an issue does not ask about. It does not replace the tests in `Tests` or the device checks in [Tests/Device](../Tests/Device/README.md).

The simulator cannot show the VPN, screen sharing, control of other apps or a real call. Leave those to the device checks.

## Rules

- Test one commit of `main` and write it in the report. Do not change the app while you test.
- Give every journey a new simulator and delete the simulator when the journey ends.
- Finish a journey in 10 minutes. Keep the last minute for closing the session and deleting the simulator.
- Use sample data and the stand-in server below. Never use a real account, a real AgentDesk server, a physical device or a paid service.
- A finding comes from what you saw in the running app. Read the source only afterwards, to explain it or to rule out the sample data.
- Write a finding down with its screenshot as soon as you see it.
- Look at every screenshot. The element list does not show text that is cut off, covered or in the wrong color.
- Do not count what an open issue already describes. List it as known.
- Do not fix anything and do not open issues. Hand in the report.
- Keep screenshots and the report out of this repository.

## Tools

Screens are driven with [agent-device](https://github.com/callstack/agent-device) 0.22.23 (MIT). Install this version in its own folder, never globally. Do not use its `connect`, `auth` or `cloud` commands, because they send data out. Its help pages `dogfood`, `accessibility` and `voiceover` explain the commands.

You need a Mac with Xcode, an iOS 27.3 simulator runtime, Node.js, Rust, Python 3 and XcodeGen.

```sh
mkdir -p build/explore/shots && cd build/explore
npm init -y && npm install --ignore-scripts agent-device@0.22.23
export AGENT_DEVICE_NO_UPDATE_NOTIFIER=1
./node_modules/.bin/agent-device prepare ios-runner --build-only --platform ios
```

If the tool does not work, write that down as a tool failure and do the journey with a temporary test in `MobileDeskUITests` instead.

## Build

From the repository root, build with ad hoc signing. A build with `CODE_SIGNING_ALLOWED=NO` has no keychain in the simulator, so pairing and memory cannot work.

```sh
xcodegen generate
xcodebuild build -scheme MobileDesk -destination "generic/platform=iOS Simulator" \
  -derivedDataPath build/dd ARCHS=arm64 CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES
cp -R build/dd/Build/Products/Debug-iphonesimulator/MobileDesk.app build/explore/
(cd Bridge && cargo build --locked && cp target/debug/mobile-call-bridge ../build/explore/)
```

## Stand-in server

The sample screens cannot send a chat message or search memory. For journeys 1, 4, 5 and 6, run the real bridge against this stand-in for AgentDesk and Memento. It listens on loopback only. The number after the key file is how many seconds a reply takes.

```sh
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout key.pem -out cert.pem -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" -addext "extendedKeyUsage=serverAuth"
sed -n '/^```python$/,/^```$/p' ../../Docs/ExploratoryTest.md | sed '1d;$d' > standin.py
cat > agents.yaml <<'YAML'
agents:
  - { id: alpha, name: Alpha, channels: { claude: { id: "1001", name: alpha, provider: claude } } }
  - { id: beta, name: Beta, channels: { claude: { id: "2001", name: beta, provider: claude } } }
  - { id: gamma, name: Gamma, channels: { claude: { id: "3001", name: gamma, provider: claude } } }
YAML
STATE=$(mktemp -d)
python3 -u standin.py cert.pem key.pem 12 > standin.log 2>&1 &
./mobile-call-bridge --state-dir "$STATE" --adk-config agents.yaml --adk-url http://127.0.0.1:28791 \
  --device-bind 127.0.0.1:28447 --owner-bind 127.0.0.1:28448 --public-origin http://127.0.0.1:28447 \
  --claude-bin /usr/bin/false --owner-discord-user-id 1 > bridge.log 2>&1 &
```

Start both again for each journey so that it begins with the same data. To pair, enter `http://127.0.0.1:28447` in the chat tab, tap the button that asks for a code and approve the code:

```sh
./mobile-call-bridge --state-dir "$STATE" --owner-bind 127.0.0.1:28448 approve <code>
```

For memory, enter `https://localhost:28443/` as the server address and any text as the key. Stop both processes when the run ends.

```python
import json, ssl, sys, threading, time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

CERT, KEY, REPLY_SECONDS = sys.argv[1], sys.argv[2], float(sys.argv[3])
LOCK = threading.RLock()
CHANNELS = {"alpha": "1001", "beta": "2001", "gamma": "3001"}
ROWS, TURNS, ROUTINES, NOTES, SERIAL = {}, {}, [], [], [1000]


def stamp(seconds=0):
    return (datetime.now(timezone.utc) + timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def add(agent, user, reply, at=None, origin=None, turn=None):
    SERIAL[0] += 1
    ROWS.setdefault(agent, []).append({
        "id": SERIAL[0], "turn_id": turn or f"turn-{SERIAL[0]}", "channel_id": CHANNELS[agent],
        "model": "claude-sonnet-5-6", "created_at": at or stamp(), "origin": origin,
        "user_message": user, "assistant_message": reply})


for n in range(1, 71):
    add("alpha", f"Question {n}", f"Answer {n}\n\n- first point\n- second point", stamp(-90000 - (71 - n) * 1800))
add("alpha", "Check the steps.\n" + "\n".join(f"Step {n}: look at the screen again." for n in range(1, 41)),
    "All 40 steps are done.", stamp(-7200), "decision")
add("alpha", "Show a table and code", "| Name | Count |\n|---|---|\n| apples | 3 |\n\n```swift\nlet total = [1, 2, 3].reduce(0, +)\n```", stamp(-3600))
add("beta", "Hello Beta", "Hello from Beta.", stamp(-5400))
add("gamma", "Hello Gamma", "Hello from Gamma.", stamp(-4800))
for n in range(1, 4):
    NOTES.append({"id": f"note-{n}", "type": "fact", "topic": f"topic {n}", "content": f"Sample memory number {n}", "workspace": "general"})


def finish():
    while True:
        time.sleep(0.2)
        with LOCK:
            for agent, queue in TURNS.items():
                if queue and queue[0]["ends"] is None:
                    queue[0]["ends"] = time.time() + REPLY_SECONDS
                if queue and queue[0]["ends"] <= time.time():
                    turn = queue.pop(0)
                    add(agent, turn["text"], f"Reply to: {turn['text']}", turn=turn["id"])


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, form, *args):
        print(stamp(), self.server.server_port, form % args, flush=True)

    def answer(self, code, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        return json.loads(raw) if raw else {}

    def do_DELETE(self):
        self.answer(200, {})

    def do_GET(self):
        url, parts = urlsplit(self.path), urlsplit(self.path).path.strip("/").split("/")
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        with LOCK:
            if url.path == "/api/agents":
                talks = []
                for agent, rows in ROWS.items():
                    last = rows[-1]
                    talks.append({"id": agent, "last_talk": {"role": "assistant", "text": last["assistant_message"],
                                                            "channel_id": last["channel_id"], "created_at": last["created_at"]}})
                return self.answer(200, {"agents": talks})
            if parts[-1] == "transcripts":
                before, limit = int(query.get("before") or 10**9), int(query["limit"])
                rows = [r for r in reversed(ROWS.get(parts[2], [])) if r["id"] < before]
                page = rows[:limit]
                more = str(page[-1]["id"]) if len(rows) > limit else None
                return self.answer(200, {"agent_id": parts[2], "next_before": more, "channels": [], "transcripts": page})
            if parts[-1] == "turn":
                state = "turn_active" if TURNS.get(parts[2]) else "idle"
                return self.answer(200, {"status": state, "provider": "claude", "thread_channel_id": None, "active_sessions": []})
            if url.path == "/api/sessions":
                return self.answer(200, {"sessions": [{"agent_id": a, "channel_id": c, "provider": "claude", "model": "sonnet",
                                                      "status": "turn_active" if TURNS.get(a) else "idle"} for a, c in CHANNELS.items()]})
            if url.path == "/api/routines":
                return self.answer(200, {"routines": ROUTINES})
            if url.path == "/api/decision-inbox":
                return self.answer(200, {"open_count": 0, "next_cursor": None, "decisions": []})
            if url.path == "/api/routines/runs/archive":
                return self.answer(200, {"date": query.get("date"), "days": [], "runs": []})
        self.answer(404, {"error": "not_found"})

    def do_POST(self):
        body, parts = self.body(), urlsplit(self.path).path.strip("/").split("/")
        if self.server.server_port == 28443:
            return self.memory(body)
        with LOCK:
            if parts[-1] == "deliver":
                SERIAL[0] += 1
                turn = f"turn-{SERIAL[0]}"
                TURNS.setdefault(parts[2], []).append({"id": turn, "text": body["text"], "ends": None})
                return self.answer(200, {"ok": True, "delivery": "started", "turn_id": turn,
                                         "channel_id": CHANNELS[parts[2]], "reason": "accepted"})
            if parts[-1] in ("cancel", "stop", "clear"):
                agent = next((a for a, c in CHANNELS.items() if c == parts[2]), parts[2])
                stopped = bool(TURNS.pop(agent, None))
                return self.answer(200, {"ok": True, "cleared": True, "turn_stopped": stopped})
            if parts[-1] == "settings":
                return self.answer(200, {"ok": True, "provider": "claude", "model": body["model"], "outcome": "applied"})
        self.answer(404, {"error": "not_found"})

    def memory(self, call):
        if call["method"] == "notifications/initialized":
            return self.answer(202)
        if call["method"] == "initialize":
            return self.answer(200, {"jsonrpc": "2.0", "id": call["id"], "result": {
                "protocolVersion": "2025-11-25", "capabilities": {"tools": {}}, "serverInfo": {"name": "stand-in", "version": "1"}}})
        name, args, result = call["params"]["name"], call["params"]["arguments"], {"success": True}
        with LOCK:
            if name == "recall":
                words = (args.get("query") or args.get("text") or "").lower().split()
                result["fragments"] = [n for n in NOTES if all(w in (n["topic"] + n["content"]).lower() for w in words)]
            elif name == "remember":
                SERIAL[0] += 1
                NOTES.insert(0, {"id": f"note-{SERIAL[0]}", "type": args["type"], "topic": args["topic"],
                                 "content": args["content"], "workspace": args["workspace"]})
            elif name == "forget":
                NOTES[:] = [n for n in NOTES if n["id"] != args["id"]]
        self.answer(200, {"jsonrpc": "2.0", "id": call["id"], "result": {"structuredContent": result}})


threading.Thread(target=finish, daemon=True).start()
memory = ThreadingHTTPServer(("127.0.0.1", 28443), Handler)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(CERT, KEY)
memory.socket = tls.wrap_socket(memory.socket, server_side=True)
threading.Thread(target=memory.serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", 28791), Handler).serve_forever()
```

## Simulator

Run everything from `build/explore`. Define these once per shell:

```sh
export PATH="$PWD/node_modules/.bin:$PATH"
APP=org.example.MobileDesk
new_device() {
  DEVICE=$(xcrun simctl create "explore-$1" "$2" com.apple.CoreSimulator.SimRuntime.iOS-27-3)
  xcrun simctl boot "$DEVICE" && xcrun simctl bootstatus "$DEVICE" -b
  xcrun simctl keychain "$DEVICE" add-root-cert cert.pem
  xcrun simctl install "$DEVICE" MobileDesk.app
}
ad() { agent-device "$@" --udid "$DEVICE" --session explore; }
launch() {
  language=$1 region=$2; shift 2
  ad open "$APP" --relaunch --launch-args -AppleLanguages --launch-args "($language)" \
    --launch-args -AppleLocale --launch-args "$region" "$@"
}
shot() { ad screenshot "shots/$1.png" --pixel-density 1; }
end_device() { ad close; xcrun simctl shutdown "$DEVICE"; xcrun simctl delete "$DEVICE"; }
```

Use one simulator at a time. Journeys 1 to 5 use `com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation`, journey 6 uses `com.apple.CoreSimulator.SimDeviceType.iPad-A16`.

```sh
new_device 2 com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation
launch ko ko_KR --launch-args -catchup-demo --launch-args needs-reply
ad snapshot -i
ad press 'label="나중에"' --settle
ad gesture swipe right --settle
ad gesture pan 180 520 0 -380 400
shot 2-later
end_device
```

- `snapshot -i` lists what can be used and gives each element a reference such as `@e12`. A reference is valid until the next action.
- `--settle` waits until the screen is quiet and prints what changed.
- After a `pan`, wait a second before the next tap. The list is still moving and the tap is lost.
- If a control is refused as covered by an element with its own name, or a field does not take the focus, tap its coordinates with `ad press <x> <y>`.
- `scroll` fails when several scrolling areas overlap, as on the decision cards. Use `pan`.
- While the decision cards are open, the list also has the buttons of the chat behind them. Use the last match.

## Journeys

Use Korean for journeys 1 to 3 and 5, and English for 4 and 6. Swap them on the next run. Note the start and end time of each journey. Try what a hurried owner would do: tap twice, go back halfway, type nothing, type something wrong.

1. **Chat.** Start the server, `launch ko ko_KR` and pair. Scroll to the oldest message and load older ones. Unfold the decision answer. Open the keyboard at the bottom of the list. Send two messages within 12 seconds. Leave the tab, switch to another agent and come back. Stop a reply. Stop the bridge, send a message, start the bridge and send it again. Search.
2. **Decision cards.** `launch ko ko_KR --launch-args -catchup-demo --launch-args needs-reply`. Swipe right and left. Undo before and after the three seconds run out. Skip a card and go back to it. Pick the third option of the second card. Ask a question and read the answer. Finish the deck. Close it halfway.
3. **Automations.** `launch ko ko_KR --launch-args -automations-demo --launch-args list`. Save an empty form. Leave with unsaved text through Cancel and by swiping down. Create one. Pause and resume it. Delete one from its page and one by swiping, then undo. Open the finished ones. The app has no way to edit an automation.
4. **Settings.** `launch en en_US`. Change the language and relaunch. Set `xcrun simctl ui "$DEVICE" content_size accessibility-extra-extra-extra-large`, relaunch and scroll every tab to the end. Set `xcrun simctl ui "$DEVICE" appearance dark` at the normal text size. In the chat tab, try an address without `https://`, a host that does not exist, a closed port and a server that is not a bridge.
5. **Skills, memory and personal instructions.** Start the server and `launch ko ko_KR`. Write instructions, cancel, then write and save them. Save an empty skill, then add, edit and delete one. Connect memory, add a note, search for it with the Return key and with the button, then delete it.
6. **iPad.** Start the server, `launch en en_US` and pair. Use `ad orientation landscape-left` and `ad orientation portrait` with and without the keyboard. Go home with `ad home`, hold the app icon and choose the new window. Change the tab and type in one window, then look at the other. Resize a window by its lower right corner. Try `ad keyboard press return --modifiers command`, `n` and `1` to `5`. The app defines no shortcuts of its own; `a` with Command shows that keys arrive.

## VoiceOver

Turn VoiceOver on in the simulator, open one screen and read it in order. Compare the speech with the screen: order, names, roles and states, and that nothing behind a sheet is read.

```sh
xcrun simctl spawn "$DEVICE" defaults write com.apple.Accessibility VoiceOverTouchEnabled -bool true
xcrun simctl spawn "$DEVICE" notifyutil -p com.apple.accessibility.voiceover.status
ad voiceover --json
ad keyboard press right --modifiers control,option
ad voiceover --json
```

The first `voiceover` must answer `"enabled": true`. The end of the screen is reached when the speech stays the same. If this does not work, write down what you tried.

## Report

Before you write the report, repeat every finding yourself: reinstall the app, start the server again and follow only the steps you wrote down. Then give the steps to someone who has not seen the finding. If they cannot repeat it from a clean start, it is a suspected problem, not a bug.

For each finding write:

- a number, a title and a severity
- the steps from a clean start, with the launch arguments
- what you expected and what happened
- the screenshot, and how often it was repeated

| Severity | Meaning |
| --- | --- |
| Critical | Loses data, crashes or blocks a main task |
| High | A main feature gives a wrong result and there is no easy way around it |
| Medium | Gets in the way or misleads, but there is a way around it |
| Low | Looks wrong, and the task still works |

Also write the commit, the language and device of each journey, the time each one took, what it could not reach, and the VoiceOver speech in order. Count confirmed bugs, suspected problems and tool failures separately. End with whether another run is worth the time.
