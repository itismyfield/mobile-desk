# Mobile Desk

[English](#english) · [한국어](#한국어)

## English

Use your iPhone or iPad to call ChatGPT directly or talk to an AI agent on your Mac. Each agent has its own chat. Review decisions on Catch-Up cards, send a choice or an opinion, and manage scheduled or event-driven automations. A separately signed device build adds an on-device Tailscale VPN and, when you turn it on at build time, remote control.

### Read this before you pair a device

**A paired device can make this Mac read and change files and run commands.** Agents started by the bridge run without per-command permission prompts. Restricting the agent list with `--agents` does **not** reduce this access. Pair only devices that you personally control.

To disconnect a paired device, open the agent chat in Mobile Desk, open **Chat settings**, and tap **Disconnect**. This revokes the device's access on the Mac. If the app cannot confirm the revocation, or you no longer have the device, [revoke it from the Mac](#revoke-a-device-from-the-mac). Pairings also expire after 30 days by default.

**Install only on devices you own and control.** Screen sharing and remote control can expose screen contents and perform actions on your device. Starting Mobile Desk VPN can replace your active VPN. It stays on after the call ends. To switch back, select your previous VPN in Settings. See [network behavior](Docs/Network.md).

**Mobile Desk VPN receives Taildrop files by default.** Devices that your tailnet allows can send files to it. Received files move into **Mobile Desk > Taildrop** in the Files app, and you can open, share, save to Files, or delete them from **Settings > Tailscale VPN**. To stop receiving, turn off Receive Files there. See [Taildrop](Docs/TaildropPlan.md).

### Choose a build

Mobile Desk is **not for App Store distribution**. Build it yourself from source.

| | Default build (simulator) | Self-signed device build |
| --- | --- | --- |
| Project | `project.yml` | `Tools/device_project.yml` |
| Apple Developer account | Not needed | Your own account, registered device and profiles |
| Mac agent chat and calls, Catch-Up, automations | Included | Included |
| Share extension and agent status widgets | Included | Included; both need an App Group, and direct sharing needs Keychain Sharing |
| Live ChatGPT calls | Off | Only if you supply a WebRTC framework |
| Screen sharing, device control and enrollment | **Off** | **Off by default.** Needs a [control-enabled build](Docs/DeviceBuild.md) |
| Tailscale VPN with Taildrop, Live Activity | Off | Included |

Every build needs iOS 27 or iPadOS 27 or later.

**Sharing:** Send text, links, photos or files to an agent from another app. When your Mac is reachable and Keychain Sharing is configured, the share sheet sends right away; otherwise it queues delivery for the next time you open Mobile Desk. There is no limit on the number or size of files you attach. Update the app and the bridge on your Mac together.

**Widgets:** Home Screen and Lock Screen widgets show the last status the app saved, not live data. The app updates it when you open it and in the background, at most about every 30 minutes, when iOS allows and your Mac is reachable. Background updates stop if you turn off Background App Refresh or swipe the app away in the app switcher. If your Mac is unreachable, the last status and its time stay. When a notification arrives through Mobile Desk VPN, the widget requests an update without opening the app. iOS may delay the display. Lock Screen widgets show counts without agent names or message titles.

**Decisions in notifications:** A notification about a decision lists its options. Touch and hold it to answer without opening the app. If a decision has more than four options, allows several answers or was sent only by direct message, tap the notification to open its card. If your answer does not go through, a new notification says why and you can answer again. Option names can appear on the Lock Screen. Update the app and the bridge on your Mac together.

**Siri and Shortcuts:** You can see waiting decisions, answer one or send an opinion, message an agent, hear its last answer and stop it. These actions use the connection to your Mac. For decisions sent only by direct message, Siri shows the title and opens the card in the app for details and replies.

**Control during calls:** A screen-sharing call controls the device through the connection that Mobile Desk VPN already keeps open. If that fails before any command is sent, the same call switches to a direct connection. In a call with a Mac agent, the agent controls only the device you called from. With more than one paired device, turn on Mobile Desk VPN on that device and [allow your Mac once on each device](Docs/CellularControl.md#기기가-둘-이상일-때). Update the app, the bridge and `control-ctl` on your Mac together.

**After a restart or an iOS update:** Screen control needs Apple's developer disk image, and iOS removes it each time the device restarts. Connect the device to your Mac, unlock it, open Xcode and wait until Xcode finishes preparing it. After an iOS update, use an Xcode version that supports the new iOS. Your enrollment stays.

To do this without the Mac, keep the image on your own HTTPS server and enter its address in the app under **Settings > Device Enrollment > Developer Disk Image Server**. The app keeps a copy for each iOS version and mounts it when control starts, which needs an internet connection. If the image is missing or cannot be mounted during a call, the call screen and ChatGPT tell you what to do.

**Agents during calls:** In any call, ask which decisions are waiting, answer one, send a message to an agent, hear its last answer, or stop it. ChatGPT calls offer this only on a device paired with your Mac. The decisions and answers you ask about are then sent to ChatGPT.

**Goals without a call:** While your Mac controls the device outside a call, the Lock Screen and Dynamic Island show what it is doing, even when the app is closed. Set this up in the [device build guide](Docs/DeviceBuild.md); it needs an Apple push key. Without the key, or when iOS does not show the Live Activity within 10 seconds, the goal appears as a silent notification. In our test, iOS allowed 10 new Live Activities by push per hour. Changing the goal does not use up that limit.

If your Mac stops controlling the device without clearing the goal, the goal stays for about 10 minutes and then disappears. During that time your Mac does not connect to the device to check it. If iOS never shows a goal, your Mac stops checking after 3 minutes. If iOS shows it more than 2 minutes late, the app removes it.

**Taking turns:** When several agents want the device, they take turns. Settings > Mobile Desk VPN shows who is in control and for what. Calls go first.

Tapping Stop ends the turn of the agent in control at once, and that agent cannot continue the same task. Other agents can still take their turns. To keep all of them out, turn on **Block All Agents** in Settings > Mobile Desk VPN. On a locked device, iOS asks you to unlock first. Goal text passes through Apple's servers, so a goal that seems to contain a password, code or token is not shown, but control continues.

**Off, unfinished or untested:**

- Agent cards appear in chat only when this device is connected directly to an AgentDesk server that has cards on. Chat checks for new cards every 30 seconds while it is open, or every 10 seconds while the agent is working or a permission request is waiting. When an AI asks for permission, you can read the whole command and allow or deny it in chat. Only the first answer counts, whether it comes from the app or Discord. We tested permission requests with sample data only. We tested other cards with a temporary server, not with a real one or a physical device.
- Screen control is a ChatGPT mode that looks at screenshots and controls the device one step at a time. You can choose it instead of the default, Skydive, when you pick the AI for calls. It uses your ChatGPT plan, so you allow that once when you sign in. If the same action would run a third time on an unchanged screen, it stops and asks you what to do. We tested it on an iPad with a real ChatGPT account by having it finish a multiplication in Calculator. We have not tested other apps yet.
- Connecting a device directly to an AgentDesk server, and answering agent cards from the app, is off by default. The server side is still in development. When you turn it on with `--device-status-base-url`, a call ends if the bridge cannot check for revoked devices for 10 minutes.

**Device verification:** Automated checks use synthetic data and do not prove behavior on physical hardware. We have used live ChatGPT calls, enrollment, screen sharing and control on our own iPads, including one over cellular. On an iPad, we also received a 300 MB Taildrop file and a notification while the app was closed, and saw goals appear, change and disappear on the Lock Screen. On an iPhone over cellular, a Mac read the screen and opened apps, a repeated notification appeared only once, a goal appeared expanded in the Dynamic Island and on the Lock Screen, and Stop on the Lock Screen paused control. On a test iPad with a simulated bridge, we checked Home Screen widget updates and the Lock Screen preview. We haven’t verified the scheduled wake time or the widget on a locked device. Treat these as **unverified on device**: every other feature on iPhone, Korean text entry in other apps, sharing, the call Live Activity on a locked device, Bluetooth audio, and the battery and memory use of agent icons.

### Build for the simulator

Use a Mac with Xcode (tested with 27.3), XcodeGen and Python 3. From the repository root, run the following commands. To launch, open the generated project, choose an iOS 27 simulator and press Run. This unsigned build omits the device VPN extension and live WebRTC framework.

```sh
xcodegen generate
xcodebuild build -scheme MobileDesk -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
open MobileDesk.xcodeproj
```

To check how well the iOS system voices read Korean, use the separate `SpeechQuality` app. See [Korean speech quality](Docs/SpeechQuality.md).

### Connect a Mac agent

You need a Mac running `mobile-call-bridge`, stable Rust, AgentDesk or a compatible local bridge, and an agent catalog in AgentDesk YAML format. The local call runner uses the Claude CLI by default. It answers the call in short sentences, knows the recent chat, and hands longer work to the agent's own conversation, so an agent on Codex or Antigravity does that work itself. Sign in separately with the provider you choose. Set `ADK_CONFIG` to the catalog path and `BRIDGE_HOST` to your Mac's full tailnet DNS name. Use a tailnet with HTTPS enabled.

```sh
cd Bridge
cargo build --release
export PATH="$PWD/target/release:$PATH"
mobile-call-bridge --adk-config "${ADK_CONFIG:?}" --adk-url http://127.0.0.1:8791 \
  --device-bind 127.0.0.1:8447 --owner-bind 127.0.0.1:18447 \
  --public-origin "https://${BRIDGE_HOST:?}:8446"
```

Keep the server running. In a second terminal at the repository root, use a TLS front end such as Tailscale Serve for the device listener only. Keep port 18447 on loopback. If the upstream requires a token, supply it to the server through `MOBILE_CALL_BRIDGE_ADK_TOKEN`. For owner actions, complete the AgentDesk approval prompted by login. Until you log in, or after the login expires, Catch-Up hides decisions that AgentDesk sent you only by direct message and says so. Notifications and Home Screen widgets can show the title of these decisions.

```sh
tailscale serve --bg --https=8446 http://127.0.0.1:8447
cd Bridge
./target/release/mobile-call-bridge owner-session login
```

Enter the exact HTTPS origin in Mobile Desk and start pairing. On the Mac, run `./target/release/mobile-call-bridge approve <code>` with the code shown on your device. Add `--agents alpha,beta` to choose which agents appear on the device. This does not limit file or command access on the Mac. Omitting the flag grants all agents. See the [mobile contract](Docs/MobileAccess.md).

### Revoke a device from the Mac

Run these commands on the Mac while the bridge is running. The first request lists paired devices. Replace `<grant_version>` with the value for the device you want to remove. Revoking also ends that device's active calls. Work that an agent already completed is not undone.

```sh
owner_api() {
  printf 'X-Owner-Token: %s\n' "$(cat "$HOME/.local/state/mobile-call-bridge/owner-token")" |
    curl -fsS -H @- "$@"
}
owner_api http://127.0.0.1:18447/api/mobile-owner/v1/grants
owner_api -X DELETE "http://127.0.0.1:18447/api/mobile-owner/v1/grants/<grant_version>"
```

If you started the bridge with `--state-dir` or a different `--owner-bind`, change the path or address to match.

### Build for your device

Use your own Apple Developer account, a registered device, and signing profiles for the app, packet tunnel, widgets and share extension. Register an App Group for the app, packet tunnel, widgets and share extension, and enable Keychain Sharing for the app and share extension to send directly from the share sheet. Install Go matching [go.mod](Route/Engine/go.mod) and run `rustup target add aarch64-apple-ios`. Supply an arm64 iOS WebRTC framework for live ChatGPT calls. Follow the [device build guide](Docs/DeviceBuild.md) for dependency preparation, private signing variables and installation. Generate the separate device project with `xcodegen --spec Tools/device_project.yml --project Tools`. Device control stays off unless you build the control engine with the option in that guide.

### How the screens are made

The screens are written in SwiftUI from this project's own specifications. See [UI references](Docs/UIReference.md). Agent icons use BotAvatarsKit under the MIT License.

Mobile Desk is an independent project. It is not affiliated with, endorsed by, or sponsored by OpenAI, Anthropic, Google, Apple, or Tailscale.

## 한국어

iPhone이나 iPad에서 ChatGPT에 직접 전화를 걸거나 Mac에서 실행 중인 AI 에이전트와 통화할 수 있습니다. 에이전트마다 채팅방이 따로 있습니다. Catch-Up 카드에서 결정할 일을 확인하고 선택이나 의견을 보내세요. 시간이나 이벤트에 따라 실행할 자동 작업도 관리할 수 있습니다. 직접 서명한 기기용 빌드에는 Tailscale VPN이 들어 있고, 빌드할 때 켜면 기기 원격 조작도 쓸 수 있습니다.

### 기기를 연결하기 전에

**기기를 연결하면 그 기기로 이 Mac의 파일을 읽고 바꾸고 명령을 실행할 수 있습니다.** 브리지가 실행하는 에이전트는 명령마다 허락을 묻지 않습니다. `--agents`로 에이전트 목록을 제한해도 이 권한은 **줄지 않습니다**. 직접 관리하는 기기만 연결하세요.

연결을 끊으려면 Mobile Desk의 에이전트 채팅에서 **대화 설정**을 열고 **연결 해제**를 누르세요. Mac에서도 그 기기의 권한이 사라집니다. 앱에서 권한 회수를 확인하지 못했거나 기기가 손에 없으면 [Mac에서 권한을 회수하세요](#mac에서-기기-권한-회수하기). 연결 권한은 기본으로 30일 뒤에 만료됩니다.

**본인이 소유하고 직접 관리하는 기기에만 설치하세요.** 화면을 공유하면 화면 내용이 상대에게 보이고, 원격 조작을 허용하면 상대가 기기에서 작업할 수 있습니다. Mobile Desk VPN을 켜면 기존 VPN 연결이 바뀔 수 있습니다. 통화를 마쳐도 VPN은 켜져 있습니다. 이전 VPN을 다시 쓰려면 설정에서 직접 선택하세요. [VPN 동작 안내](Docs/Network.md)

**Mobile Desk VPN을 켜면 Taildrop 파일 받기도 기본으로 켜집니다.** 내 tailnet에서 허용한 기기가 파일을 보낼 수 있습니다. 받은 파일은 파일 앱의 **Mobile Desk > Taildrop** 폴더로 옮겨지며, 앱의 **설정 > Tailscale VPN**에서도 바로 열거나 공유·파일에 저장·삭제할 수 있습니다. 받지 않으려면 그 화면에서 파일 받기를 끄세요. [Taildrop 안내](Docs/TaildropPlan.md)

### 빌드 고르기

Mobile Desk는 **App Store 배포용이 아닙니다**. 소스를 받아 직접 빌드하세요.

| | 기본 빌드(시뮬레이터) | 직접 서명한 기기용 빌드 |
| --- | --- | --- |
| 프로젝트 | `project.yml` | `Tools/device_project.yml` |
| Apple Developer 계정 | 필요 없음 | 본인 계정, 등록한 기기, 서명 프로파일 필요 |
| Mac 에이전트 채팅과 통화, Catch-Up, 자동 작업 | 포함 | 포함 |
| 다른 앱에서 공유하기, 에이전트 현황 위젯 | 포함 | 포함(App Group 필요, 바로 보내기는 키체인 공유 필요) |
| ChatGPT 실시간 통화 | 꺼짐 | WebRTC를 따로 넣어야 사용 가능 |
| 화면 공유, 기기 조작과 등록 | **꺼짐** | **기본은 꺼짐.** [조작을 켠 빌드](Docs/DeviceBuild.md) 필요 |
| Tailscale VPN과 Taildrop, 실시간 현황 | 꺼짐 | 포함 |

모든 빌드는 iOS 27 또는 iPadOS 27 이상이 필요합니다.

**공유하기:** 다른 앱에서 글, 링크, 사진, 파일을 에이전트에게 보낼 수 있습니다. Mac에 연결돼 있고 키체인 공유가 설정돼 있으면 공유 창에서 바로 보내고, 연결되지 않으면 다음에 Mobile Desk를 열 때 전송합니다. 파일 개수와 크기에는 제한이 없습니다. 앱과 Mac의 브리지는 함께 업데이트하세요.

**위젯:** 홈 화면과 잠금 화면 위젯은 앱이 마지막으로 저장한 상태를 보여 줍니다. 실시간 정보가 아닙니다. 앱을 열 때 새로 고치고, 앱을 열지 않아도 Mac에 닿고 iOS가 허용하면 백그라운드에서 빨라야 30분 간격으로 새로 고칩니다. 백그라운드 앱 새로 고침을 끄거나 앱 전환기에서 앱을 밀어 끄면 멈춥니다. Mac에 닿지 않으면 마지막 상태와 그 시각을 그대로 보여 줍니다. Mobile Desk VPN으로 알림이 오면 앱을 열지 않아도 위젯 갱신을 요청합니다. iOS가 화면에 반영하기까지 시간이 걸릴 수 있습니다. 잠금 화면 위젯에는 개수만 표시하고 에이전트 이름과 메시지 제목은 숨깁니다.

**알림에서 결정에 답하기:** 결정 알림에 선택지 이름이 나옵니다. 알림을 길게 누르면 앱을 열지 않고 답할 수 있습니다. 선택지가 네 개보다 많거나, 여러 개를 고를 수 있거나, DM으로만 온 결정은 알림을 누르면 그 카드가 열립니다. 답이 가지 않으면 이유를 적은 알림이 다시 뜨고, 거기서 다시 답할 수 있습니다. 잠금 화면에 선택지 이름이 보일 수 있습니다. 앱과 Mac의 브리지는 함께 업데이트하세요.

**Siri와 단축어:** 기다리는 결정을 보고, 답하거나 의견을 보낼 수 있습니다. 에이전트에게 글을 보내고, 마지막 답을 듣고, 하던 답변을 멈출 수도 있습니다. Mac에 연결돼 있어야 합니다. DM으로만 온 결정은 제목만 알려 주고, 자세히 보거나 답하려면 앱에서 해당 카드를 엽니다.

**통화 중 조작:** 화면을 공유하는 통화는 Mobile Desk VPN이 이미 열어 둔 연결로 기기를 조작합니다. 명령을 보내기 전에 이 연결이 실패하면 같은 통화에서 직접 연결로 바꿉니다. Mac 에이전트와 통화하면 에이전트는 통화를 건 기기만 조작합니다. 연결한 기기가 둘 이상이면 통화할 기기에서 Mobile Desk VPN을 켜고, [기기마다 한 번씩 Mac 조작을 허용하세요](Docs/CellularControl.md#기기가-둘-이상일-때). 앱과 Mac의 브리지, `control-ctl`은 함께 업데이트하세요.

**기기를 다시 켜거나 iOS를 업데이트한 뒤:** 화면을 조작하려면 Apple의 개발자 지원 이미지가 필요한데, 기기를 다시 켤 때마다 iOS가 이 이미지를 내립니다. 기기를 Mac에 연결해 잠금을 풀고, Xcode를 열어 기기 준비가 끝날 때까지 기다리세요. iOS를 업데이트했다면 새 iOS를 지원하는 Xcode를 쓰세요. 기기 등록은 그대로 남습니다.

Mac 없이 하려면 이미지를 본인의 HTTPS 서버에 두고 앱의 **설정 > 기기 등록 > 개발자 지원 이미지 서버**에 주소를 넣으세요. 앱이 iOS 버전마다 사본을 보관했다가 조작을 시작할 때 올리며, 이때 인터넷 연결이 필요합니다. 통화 중에 이미지가 없거나 올리지 못하면 통화 화면과 ChatGPT가 할 일을 알려 줍니다.

**통화 중 에이전트:** 어떤 통화에서든 기다리는 결정을 듣고 답하거나, 에이전트에게 말을 보내고, 마지막 답을 듣고, 하던 답변을 멈출 수 있습니다. ChatGPT 통화에서는 기기가 Mac과 연결돼 있을 때만 쓸 수 있고, 물어본 결정과 답의 내용이 ChatGPT로 전송됩니다.

**통화 없이 목표 보기:** 통화하지 않을 때 Mac이 기기를 조작하면, 지금 무엇을 하는지 잠금 화면과 다이나믹 아일랜드에 표시합니다. 앱이 꺼져 있어도 됩니다. Apple 푸시 키가 필요하며 설정 방법은 [기기용 빌드 안내](Docs/DeviceBuild.md)에 있습니다. 키가 없거나 iOS가 10초 안에 실시간 현황을 띄우지 않으면 소리 없는 알림으로 보여 줍니다. 저희 시험에서 iOS는 푸시로 새로 띄우는 것을 한 시간에 10번까지 허용했습니다. 떠 있는 목표를 바꾸는 것은 이 횟수에 들어가지 않습니다.

Mac이 목표를 지우지 않고 조작을 멈추면 목표는 약 10분 동안 남아 있다가 사라집니다. 그동안 Mac은 목표를 확인하려고 기기에 연결하지 않습니다. iOS가 목표를 띄우지 않으면 Mac은 3분 뒤 확인을 멈춥니다. 2분 넘게 늦게 뜬 목표는 앱이 지웁니다.

**차례로 쓰기:** 여러 에이전트가 기기를 쓰려고 하면 차례대로 조작합니다. 누가 무엇에 쓰는지는 설정 > Mobile Desk VPN에서 볼 수 있습니다. 통화가 먼저입니다.

`멈추기`를 누르면 지금 조작하는 에이전트의 차례가 바로 끝나고, 그 에이전트는 같은 작업을 이어 할 수 없습니다. 다른 에이전트는 차례가 오면 조작할 수 있습니다. 모두 막으려면 설정 > Mobile Desk VPN에서 `모든 에이전트 막기`를 켜세요. 잠긴 기기에서는 iOS가 먼저 잠금을 풀라고 합니다. 목표 글은 Apple 서버를 거치므로 비밀번호, 인증 번호, 토큰이 든 것으로 보이면 표시하지 않습니다. 그래도 조작은 계속됩니다.

**꺼져 있거나, 완성되지 않았거나, 시험하지 않은 기능:**

- 대화 속 에이전트 카드는 기기를 AgentDesk 서버에 직접 연결하고 그 서버에서 카드를 켰을 때만 보입니다. 대화를 열어 둔 동안 30초마다, 에이전트가 일하거나 권한 요청이 답을 기다리는 동안은 10초마다 새 카드를 확인합니다. AI가 권한을 물으면 대화에서 명령 전체를 읽고 허용하거나 거절할 수 있습니다. 앱과 Discord 중 먼저 한 답만 전달됩니다. 권한 요청은 견본으로만 시험했습니다. 다른 카드는 임시 서버로만 시험했고 실제 서버와 기기에서는 아직 확인하지 않았습니다.
- 화면 보고 조작은 ChatGPT가 화면 사진을 보고 한 단계씩 조작하는 방식입니다. 통화할 AI를 고를 때 기본값인 Skydive 대신 선택할 수 있습니다. ChatGPT 구독 사용량을 쓰므로 로그인할 때 한 번 허용해야 합니다. 화면이 그대로인데 같은 조작을 세 번째 하려고 하면 멈추고 어떻게 할지 묻습니다. iPad에서 실제 ChatGPT 계정으로 계산기 곱셈을 끝까지 시켜 확인했습니다. 다른 앱은 아직 시험하지 않았습니다.
- 기기를 AgentDesk 서버에 직접 연결하는 기능과 앱에서 카드에 답하는 기능은 기본으로 꺼져 있습니다. 서버 쪽은 아직 만들고 있습니다. `--device-status-base-url`로 켜면, 브리지가 연결이 끊긴 기기 목록을 10분 동안 확인하지 못할 때 통화를 끝냅니다.

**실제 기기 확인 상태:** 자동 시험은 가상 데이터로 실행하므로 실제 기기에서 잘 된다는 뜻은 아닙니다. ChatGPT 실시간 통화, 기기 등록, 화면 공유와 조작은 저희 iPad에서 써 봤고, 한 대에서는 셀룰러로도 확인했습니다. iPad에서 Taildrop으로 300MB 파일을 받는 것과 앱이 꺼져 있을 때 알림이 오는 것, 잠금 화면에서 목표가 뜨고 바뀌고 사라지는 것도 확인했습니다. iPhone에서는 셀룰러로 Mac이 화면을 읽고 앱을 여는 것, 같은 알림이 한 번만 뜨는 것, 다이내믹 아일랜드의 펼친 모습과 잠금 화면에 목표가 뜨는 것, 잠금 화면의 `멈추기`로 조작이 멈추는 것을 확인했습니다. 시험용 iPad에서는 가상 브리지로 홈 화면 위젯 갱신과 잠금 화면 미리보기를 확인했습니다. iOS가 예약된 작업을 실행하는 시점과 실제로 잠긴 상태에서의 위젯 표시는 확인하지 못했습니다. 다음은 **실제 기기에서 확인하기 전**입니다. 그 밖에 iPhone에서의 모든 기능, 다른 앱에 한글 입력, 공유하기, 잠긴 기기에서 통화의 실시간 현황, 블루투스 오디오, 에이전트 아이콘의 배터리와 메모리 사용량.

### 시뮬레이터에서 실행하기

Mac에 Xcode(27.3에서 확인), XcodeGen, Python 3을 설치합니다. 저장소 최상위 폴더에서 아래 명령을 실행하고 Xcode에서 iOS 27 시뮬레이터를 선택한 뒤 실행 버튼을 누릅니다. 서명 없이 빌드하며 기기용 VPN 확장과 실시간 통화용 WebRTC는 포함하지 않습니다.

```sh
xcodegen generate
xcodebuild build -scheme MobileDesk -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
open MobileDesk.xcodeproj
```

iOS 시스템 음성이 한국어를 얼마나 잘 읽는지 확인하려면 별도 앱 `SpeechQuality`를 쓰세요. [한국어 음성 품질 안내](Docs/SpeechQuality.md)

### Mac 에이전트 연결하기

Mac에서 `mobile-call-bridge`를 실행하려면 Rust 안정판, AgentDesk 또는 호환되는 로컬 브리지, AgentDesk 형식의 에이전트 YAML 파일이 필요합니다. Mac 통화에는 기본으로 Claude CLI를 씁니다. 통화 상대는 최근 대화를 알고 짧게 답하며, 오래 걸리는 일은 에이전트의 원래 대화로 넘깁니다. 그래서 Codex나 Antigravity 에이전트에게 맡긴 일은 그 에이전트가 직접 합니다. 사용할 서비스에 먼저 로그인하세요. `ADK_CONFIG`에는 YAML 파일 경로를, `BRIDGE_HOST`에는 HTTPS를 켠 Tailscale 네트워크에서 쓰는 Mac의 전체 DNS 이름을 지정합니다.

```sh
cd Bridge
cargo build --release
export PATH="$PWD/target/release:$PATH"
mobile-call-bridge --adk-config "${ADK_CONFIG:?}" --adk-url http://127.0.0.1:8791 \
  --device-bind 127.0.0.1:8447 --owner-bind 127.0.0.1:18447 \
  --public-origin "https://${BRIDGE_HOST:?}:8446"
```

서버를 켜 둔 채 새 터미널을 열고 저장소 최상위 폴더에서 기기용 포트에만 TLS를 설정합니다. 아래 예시는 Tailscale Serve를 씁니다. 소유자용 포트 18447은 Mac 안에서만 접속할 수 있게 두세요. AgentDesk가 토큰을 요구하면 서버를 시작할 때 환경 변수 `MOBILE_CALL_BRIDGE_ADK_TOKEN`으로 전달합니다. 소유자 권한이 필요한 작업은 로그인 명령을 실행한 뒤 AgentDesk 안내에 따라 승인하세요. 로그인하지 않았거나 로그인이 만료되면 AgentDesk가 DM으로만 보낸 결정은 앱에 나오지 않고, 숨겨져 있다는 안내가 나옵니다. 알림과 홈 화면 위젯에는 이런 결정의 제목만 표시합니다.

```sh
tailscale serve --bg --https=8446 http://127.0.0.1:8447
cd Bridge
./target/release/mobile-call-bridge owner-session login
```

앱에 `--public-origin`과 같은 HTTPS 주소를 입력하고 페어링을 시작합니다. Mac에서 `./target/release/mobile-call-bridge approve <code>`의 `<code>` 자리에 기기에 표시된 코드를 넣어 실행합니다. `--agents alpha,beta`를 붙이면 지정한 에이전트만 기기에 표시합니다. Mac의 파일과 명령에 대한 권한은 줄지 않습니다. 생략하면 모든 에이전트를 허용합니다. [모바일 API 안내](Docs/MobileAccess.md)

### Mac에서 기기 권한 회수하기

브리지가 켜져 있을 때 Mac에서 아래 명령을 실행합니다. 첫 번째 요청은 연결된 기기 목록을 보여 줍니다. `<grant_version>` 자리에 끊을 기기의 값을 넣으세요. 권한을 회수하면 그 기기의 통화도 끝납니다. 에이전트가 이미 끝낸 작업은 되돌리지 않습니다.

```sh
owner_api() {
  printf 'X-Owner-Token: %s\n' "$(cat "$HOME/.local/state/mobile-call-bridge/owner-token")" |
    curl -fsS -H @- "$@"
}
owner_api http://127.0.0.1:18447/api/mobile-owner/v1/grants
owner_api -X DELETE "http://127.0.0.1:18447/api/mobile-owner/v1/grants/<grant_version>"
```

브리지를 켤 때 `--state-dir`이나 `--owner-bind`를 바꿨다면 경로와 주소도 맞춰 바꾸세요.

### 기기용 빌드 만들기

본인의 Apple Developer 계정에 기기를 등록하고 앱, 패킷 터널, 위젯, 공유 확장의 서명 프로파일을 준비합니다. 앱, 위젯, 공유 확장이 함께 쓸 App Group을 등록하고, 공유 창에서 바로 보내려면 앱과 공유 확장에 키체인 공유도 켭니다. [go.mod](Route/Engine/go.mod)에 맞는 Go를 설치하고 `rustup target add aarch64-apple-ios`를 실행합니다. ChatGPT와 실시간으로 통화하려면 iOS arm64용 WebRTC가 필요합니다. [기기용 빌드 안내](Docs/DeviceBuild.md)에 따라 의존성과 서명 변수를 준비하고 `xcodegen --spec Tools/device_project.yml --project Tools`로 별도 프로젝트를 만든 뒤 설치하세요. 기기 조작은 같은 안내의 옵션으로 조작 엔진을 빌드해야 켜집니다.

### 화면을 만든 방법

화면은 이 프로젝트의 자체 명세를 바탕으로 SwiftUI로 만들었습니다. [화면 참고 자료](Docs/UIReference.md)를 보세요. 에이전트 아이콘은 MIT 라이선스인 BotAvatarsKit을 씁니다.

Mobile Desk는 독립 프로젝트입니다. OpenAI, Anthropic, Google, Apple, Tailscale과 제휴 관계가 없으며 이들 회사의 보증이나 후원을 받지 않습니다.

[MIT License](LICENSE) · [Third-party notices / 외부 소프트웨어 고지](THIRD_PARTY_NOTICES.md)
