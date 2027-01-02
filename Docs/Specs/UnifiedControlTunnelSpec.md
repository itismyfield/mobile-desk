# 통합 조작 터널 명세

> 상태: 엔진, 앱, 확장 배선(§8)과 실기기 교차 검증(§7)을 마쳐 기본값이 켜짐이다. `-unifiedControlTunnel NO`로 끌 수 있다.

## 1. 목적

iOS 기기의 원격 조작 세션(`CDTunnel`)을 확장(`MobileDeskRoute.appex`) 하나만 소유한다. 앱 안 통화의 화면 조작과 Mac의 조작은 둘 다 이 터널에 붙는다. 앱이 통화마다 두 번째 `RemotePairing`과 `CDTunnel`을 열지 않게 하는 것이 목적이다. 셀룰러 통화의 사전 연결 실패는 이 직접 연결 경로에서 나온다.

```
앱 (LiveControlDriver → ControlEngine)            Mac (Bridge → ControlEngine)
      │ TCP 10.7.0.2 → 10.7.0.1:49202                    │ TCP Tailscale:49202
      │ utun → RouteEnginePushLocalPacket                │
      ▼                                                  ▼
 LocalDialer 리스너 (ServeLocal)                 tsnet 리스너 (Serve)
      └──────────────► proxy.Relay ◄─────────────────────┘
                     소유자 1명 · 내부 CDTunnel 1개
                              │
                              ▼
                     iOS RemotePairing / RSD
```

## 2. 로컬 연결과 토큰

- 리스너는 확장 안 gVisor 스택의 `10.7.0.1:49202`에만 열린다. Mac용 리스너와 처리 함수가 다르며 `{"op":"attach","token":"…"}`만 받는다. HTTP, 권한 요청, 상태 조회는 모두 `{"error":"unauthorized"}`로 닫는다.
- 토큰은 256비트 난수의 16진 문자열이다. `RouteEngineIssueLocalAttach`가 발급하고, `NEPacketTunnelProvider`의 앱 메시지 응답으로만 앱에 전달한다.
- 토큰은 한 번 쓰면 폐기된다. 새로 발급하면 이전 토큰은 무효가 되고, `Clear`와 `Close`도 토큰을 지운다. 신뢰 정보가 없으면 발급하지 않는다.
- `10.7.0.1`에는 기기의 다른 앱도 연결할 수 있으므로 출발지 주소는 인증 근거로 쓰지 않는다.
- 토큰은 로그, 상태 응답, 저장소에 남기지 않는다.

IPC 형식은 다음과 같다.

| 방향 | JSON |
|---|---|
| 앱 → 확장 | `{"issueLocalAttach":{}}` |
| 확장 → 앱 | `{"localAttachIssued":{"_0":{"port":49202,"token":"…"}}}` 또는 `{"rejected":{"_0":"unavailable"}}` |

## 3. 소유권

폰은 한 번에 한 차례만 내준다. 차례는 부르는 쪽이 만든 번호, 이름, 할 일, 종류(`app` 또는 `mac`), 원격 IP, 시작 시각으로 이루어진다. 번호 없이 붙으면 종류와 원격 IP가 같은 연결끼리 한 차례로 본다.

| 현재 차례 | 새 연결 | 결과 |
|---|---|---|
| 없음 | 누구나 | 연결 |
| 같은 차례 | 같은 차례 | 이전 연결을 닫고 이어 쓴다 |
| 최근에 신호가 있던 다른 차례 | 앱 또는 Mac | `{"error":"busy","owner":"app"}` 또는 `"owner":"mac"`. 번호를 보낸 쪽은 `holder`(이름, 할 일, 시작 시각)와 `ahead`(앞에서 기다리는 수)도 받는다 |
| 조용한 다른 차례 | 앱 또는 Mac | 이전 연결을 닫고 교체 |

- 이름 있는 차례는 2분, 이름 없는 차례는 30초 조용하면 비운다. 이름 없는 차례는 연결이 닫히는 즉시 끝난다.
- Mac은 연결 없이도 `POST /proxy/turn`의 `take`와 `release`로 차례를 얻고 놓는다.
- 이름을 밝힌 쪽과 통화는 `busy`를 받으면 줄에 선다. 온 순서대로 차례가 오고, 10초 안에 다시 묻지 않으면 줄에서 빠진다.
- 앱의 통화와 Mac 에이전트 통화는 줄 맨 앞에 선다. 열린 연결은 끊지 않는다. 통화에 밀린 차례는 통화가 끝나면 되돌려 준다.
- 멈추기는 화면에 보이던 차례 하나만 끝내고 그 번호를 `turn_stopped`로 거절한다. 설정, 실시간 현황, 알림은 표시할 때 받은 `key`(번호에서 만든 값)를 함께 보낸다. 요청이 도착할 때 그 차례가 끝났거나 통화에 밀려 기다리고 있으면 아무도 멈추지 않는다.
- 앱은 멈추기를 보내기 전에 Mac 에이전트의 실시간 현황 ID를 기억한다. VPN이 해당 차례를 멈췄다고 응답하면 Mac의 푸시를 기다리지 않고 그 ID의 실시간 현황만 즉시 닫는다. 요청이 실패하거나 이미 끝난 차례이면 표시를 그대로 둔다.
- 통화 화면에서 보낸 멈추기(빈 문자열)는 통화의 차례만 끝낸다. 통화에 밀려 기다리던 차례와 전체 멈춤은 그대로다.
- 이름 없는 프로그램은 스스로 다시 붙으므로, 그 표시에서 보낸 멈추기(`unnamed`)는 이름 없는 프로그램이 조작 중일 때만 전체 멈춤을 켠다.
- 전체 멈춤은 확장의 저장소에 남아 VPN이 다시 켜져도 유지된다. 통화의 조작은 막지 않는다.
- 이름과 할 일은 폰과 그 Mac 사이에서만 오가고 로그에는 남기지 않는다.
- 판정과 소유권 이전은 한 잠금 안에서 끝내고, 그 뒤에 응답 헤더를 보낸다. 동시에 붙어도 한쪽만 성공한다.
- 앱이 통화를 끝내면 세션을 닫고, 소켓이 닫히는 즉시 소유권이 풀린다.
- 전체 멈춤과 Mac 권한 해제는 Mac 연결만 끊는다.
- `Status.attached_owner`가 현재 소유자를, `Status.turn`과 `Status.waiting`이 지금 차례와 기다리는 수를 알려 준다.
- 같은 Mac에서 실행한 두 프로세스도 번호가 다르면 서로 끊지 않는다. 번호를 보내지 않는 이전 `control-ctl`끼리는 전처럼 서로 교체한다.

## 4. 프레임과 하트비트

- 프레임은 4바이트 빅엔디언 길이와 IPv6 패킷 하나다. 길이는 40~65,575바이트이고 IPv6 헤더의 길이와 같아야 한다.
- 길이가 0인 프레임은 하트비트다. 앱과 Mac이 함께 쓰는 ControlEngine이 10초마다 보내며, 릴레이는 소유자의 마지막 활동 시각만 갱신하고 기기로 넘기지 않는다.
- 하트비트는 프레임 사이에서만 보낸다. 보낼 데이터가 밀려 있으면 그 데이터를 먼저 내보내고, 다 나간 뒤에 하트비트를 보낸다.

## 5. ControlEngine

- `proxy::attach_proxy_stream`이 연결 요청과 응답을 처리하고 `ProxyPacketStream`을 돌려준다. 앱은 이후 RSD, DDI, 입력 단계에서 직접 연결과 같은 `Session::open`을 쓴다.
- Mac(`Bridge`)도 `proxy::attach_proxy_stream`으로 붙고, RSD 다음에 앱과 같은 `ddi::ensure_image`로 개발자 이미지를 확인한다. 이미지가 이미 올라와 있으면 아무것도 보내지 않는다. 올리는 동안에는 Mac이 연결을 소유하므로 앱은 `attach_busy:mac`을 받는다.
- 같은 내부 터널을 쓰는 앱(`ControlEngine`)과 Mac(`Bridge`)은 `shared_tunnel_host_uuid(client_address, server_address)`로 계산한 같은 `host_uuid`를 RSD 핸드셰이크에 보내, 다른 UUID로 인한 `remoted` 연결 재설정을 막는다.
- C ABI 버전은 1 그대로이고 종류 `MD_CONTROL_ATTACH = 7`만 더했다.

| 필드 | 값 |
|---|---|
| `socket_fd` | `10.7.0.1:49202`에 연결된 소켓 |
| `trust_record` | 토큰 바이트 |
| `input` | `{"purpose":"control"}`, 선택 항목 `ddi_path` |
| 후속 소켓 | 없음 |

| 상황 | 상태 | 상세 |
|---|---|---|
| 다른 소유자가 사용 중 | `Blocked` | `attach_busy:app`, `attach_busy:mac` |
| 내부 터널 없음 | `Transport` | `attach_inner_unavailable` |
| 토큰 거절 | `Transport` | `attach_unauthorized` |
| 응답 형식 오류 | `Protocol` | `attach_header` |

토큰 거절을 신뢰 거절로 돌려주지 않는다. 신뢰 거절은 앱이 페어링을 잃은 것으로 처리하는 신호이기 때문이다.

## 6. 앱 배선과 폴백

`UserDefaults`의 `unifiedControlTunnel`이 꺼져 있지 않으면 새 경로를 쓴다. 기본값은 켜짐이다. 개발 빌드에서는 실행 인자 `-unifiedControlTunnel NO`로 끌 수 있다.

1. `LiveControlDriver`가 연결을 시도할 때마다 새 토큰을 요청한다. 제한 시간은 2초다.
2. 토큰을 받으면 `prepareAttached`로 붙는다. 반사 창과 후속 포트 허가는 쓰지 않는다.
3. 결과에 따라 다음과 같이 처리한다.

| 결과 | 처리 |
|---|---|
| 성공 | 그대로 사용 |
| 토큰 발급 실패, 소켓 연결 실패, `attach_transport`, `attach_header`, `attach_unauthorized`, `attach_inner_unavailable`, 서비스 탐색·화면 정보 조회 실패(`rsd_*`, `disp_*`, stage 6) | 기존 직접 연결로 폴백 |
| `attach_busy` | 폴백하지 않고 1초마다 새 토큰으로 다시 붙는다. 30초 안에 차례가 오지 않으면 조작하지 않고, 누가 쓰고 있는지 통화 화면에 알린다 |
| `attach_control_paused`, `attach_peer_not_allowed` | 폴백하지 않고 조작 불가로 끝냄 |
| `ddi_*` | 기존 DDI 재시도 흐름에서 다시 붙음 |
| 취소, 시간 초과, 신뢰 거절, 내부 오류, 입력 준비 실패(stage 7+) | 폴백하지 않고 끝냄 |

사용 중일 때 폴백하면 두 번째 `CDTunnel`이 열려 상대의 조작과 경합한다. 그래서 폴백하지 않는다. 반면 서비스 탐색·화면 정보 조회 실패는 명령을 보내기 전 단계이므로 같은 통화에서 직접 연결로 안전하게 넘어가며, 공유 터널을 정상적으로 함께 쓰려면 앱과 Mac 도구(`control-ctl` 등)를 함께 업데이트해야 한다.

## 7. 실제 기기 확인

실기기에서 플래그를 끈 통화와 켠 통화를 같은 조건으로 번갈아 측정한다.

| 항목 | 확인할 것 |
|---|---|
| 사전 연결 | 셀룰러와 Wi-Fi에서 성공률, 걸린 시간, 폴백 횟수 |
| `LocalPacketReflector` | 붙어 있는 동안 `10.7.0.1:49202` 패킷이 로컬 스택으로 가는지, 직접 연결용 반사 창과 함께 있을 때 서로 간섭하지 않는지 |
| `AVAudioSession` | 연결, 해제, 폴백 순간에 경로 변경이나 인터럽션이 생기는지 |
| WebRTC | 조작 중 RTT, 손실, 음성 끊김이 플래그를 껐을 때와 같은지 |
| 메모리 | 확장의 현재·최대 사용량이 한도 안인지 |
| 소유권 | 통화 중 Mac 연결이 `busy`를 받는지, 통화를 끝낸 직후 Mac이 붙는지 |
| 생존 | 앱이 30초 넘게 멈췄다가 돌아왔을 때 다시 붙는지 |

플래그 기본값은 이 실험을 통과한 뒤 바꾼다.

## 8. 확장 배선

확장 배선이 적용되어 기본으로 켜져 있다. 앱이 확장에서 토큰을 받아 로컬 리스너에 붙는다.

| 위치 | 역할 |
|---|---|
| `App/TunnelProtocol.swift` | 앱과 확장이 함께 쓰는 `LocalAttachCredential`, `TunnelCommand.issueLocalAttach`, `TunnelReply.localAttachIssued` |
| `App/TunnelIPC.swift` | `issueLocalAttach()`가 2초 안에 응답을 받고 포트와 토큰 형식을 확인 |
| `Route/Extension/PacketTunnelProvider.swift` | 경로 오류가 있으면 그 사유로 거절하고, 발급에 실패하면 `unavailable`로 거절 |
| `Route/Extension/FlowBridge.swift` | `RouteEngineIssueLocalAttach`를 부르고 받은 버퍼를 해제 |
| `Route/Engine/cmd/archive/bridge.go` | `RouteEngineIssueLocalAttach`가 `{"port":…,"token":"…"}`를 돌려줌 |

이 배선이 없는 이전 확장은 토큰 요청을 `invalidGrant`로 거절하고, 앱은 기존 직접 연결로 폴백한다.
