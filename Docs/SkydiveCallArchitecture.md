# 통화와 기기 제어 구조

## 통화 경로

앱에서 ChatGPT 또는 Mac 에이전트를 고른다. ChatGPT 통화는 WebRTC를 사용한다. Mac 에이전트 통화는 `BridgeCallSession`이 [모바일 API](MobileAccess.md)로 발화를 보내고 서버가 보내는 이벤트(SSE)를 받는다. Mac에 연결하지 못하면 사용자가 통화 상대를 다시 고를 수 있다.

`CallRuntime`이 통화 수명을 관리한다. 화면 공유, 기억, 피드백, Mac 연결은 각각 `CallScreenShareCoordinator`, `CallMemoryCoordinator`, `CallFeedbackCoordinator`, `CallBridgeCoordinator`가 맡는다. 채팅, Catch-Up, 자동 작업에도 기기에 발급한 권한으로 `BridgeClient`를 사용한다.

## 화면 공유와 제어

음성 통화를 시작해도 화면은 공유되지 않는다. 화면을 공유할 때는 [조작 명세](Specs/SkydiveControlIntegrationSpec.md)에 따라 영상 좌표를 기기 좌표로 바꾼다. 기기 조작을 중지하면 통화를 유지한 채 입력을 차단한다.

앱 안에서 쓰는 로컬 반사 경로와 등록한 Mac이 쓰는 확장 중계 경로(`:49202`)는 용도가 다르다. [셀룰러 제어](CellularControl.md)와 [VPN 동작](Network.md)을 참고한다. 통화를 끝내도 VPN은 켜져 있다.

## 통화 처리와 검증

- **4계층 분리**: (A) `CallInstructionAssembler` → `CallStartRequest` → `CallSessionReducer` (순수 Foundation 값 타입, 단일 `session.context` UTF-8 바이트 불변, 12,288B 초과 시에도 절단 없는 JSON 인코딩), (B) 오디오·턴·반향/끼어들기(`Voice`, `EchoBargeInFilter`, `DictationEndpoint`, `SystemCallAudio`), (C) 조작 허락·중지(`CallCoordinator.canControl`, `ControlConsentGuard`, `ControlExecutor`), (D) 전송·경로 어댑터(`CallTransport`, `ControlRouteAdapter`).
- **통화가 부를 수 있는 동작**: `App/CallAction.swift`의 목록 하나에 이름, 값, 설명, 실행 함수를 적는다. 통화 방식마다 자기 형식을 이 목록으로 옮기기만 한다. ChatGPT 실시간 통화는 `SkydiveCommandAdapter`가 `computer.text`의 표식을, 화면 조작은 `ScreenControlCommand`가 JSON을, Mac 에이전트 통화는 브리지가 보내는 `action` 이벤트를 옮긴다. AI에게 주는 사용법도 목록에서 만든다. 기억 저장과 조회, 에이전트 다루기(에이전트 목록, 결정 듣기와 답하기, 말 보내기, 마지막 답 듣기, 멈추기)가 이 목록을 쓴다. 에이전트 동작은 `App/AgentActions.swift`가 채팅과 Catch-Up 화면의 저장소로 실행하므로 열린 화면도 함께 바뀐다. Mac이 필요한 동작(`needsMac`)은 Mac과 연결된 기기에서 시작한 통화에만 알려 준다. 통화가 끝난 뒤에 실패한 보내기, 답하기, 멈추기는 알림으로 보여 준다.
- **휘발성 통화 이력 vs 영구 기억**: 통화 중 `memory.*`는 `SkydiveHistory` 메모리 내 유지, 통화 밖 영구 기억은 Memento(`mobile-desk-call` 워크스페이스, 비동기 프리페치 후 3,800B 청크 주입), 절차 스킬은 `SKILL.md`(`SkillDocument`).
- **네트워크 수명**: [Network.md](Network.md) 준수 — 통합 VPN(`MobileDeskRoute.appex`)은 통화 종료 후에도 유지되고 Tailscale 로그인 상태에서 Connect On Demand로 자동 재연결한다. `release`는 로컬 반사 허가만 닫는다.
- **오프라인 검증**: 저장소 루트에서 `python3 -B Tools/test.py`(빠른 검사: `python3 -B Tools/test.py --quick`)로 Swift/Python 검증을 수행한다. 네트워크·마이크·실기기 없이 합성 데이터와 주입 시각만 사용한다.
