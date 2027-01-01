# ControlEngine

Linux에서 오프라인 검증할 수 있는 Rust 정적 라이브러리다. 라이브러리 이름은 `mobile_desk_control`이며 C ABI 1의 정본은 [헤더](include/mobile_desk_control.h)다. 빌드 입력은 [Cargo.lock](Cargo.lock)에 고정했다. 직접·전이 의존성의 고지는 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)에 있다.

## Linux 검증

크레이트 디렉터리에서 실행한다. 새 환경에서는 먼저 `cargo fetch --locked`로 공식 배포본을 받는다.

```sh
cargo test --locked --offline
cargo test --locked --offline --all-features
cargo clippy --locked --offline --all-targets -- -D warnings
cargo fmt --check
cc -std=c11 -fsyntax-only include/mobile_desk_control.h
cargo build --locked --offline
cc -std=c11 -Wall -Wextra -Werror -Iinclude tests/abi.c target/debug/libmobile_desk_control.a -ldl -lpthread -lm -o target/abi-check
target/abi-check
```

기본 빌드는 등록과 재연결을 비활성화한다. `private-proof`는 사설 서명 시험의 소유자 승인 단계를 거쳐 등록하고 `identity_proof`로 기존 기록을 확인하는 용도다. 성공해도 M4 이후 후속 포트를 요청하지 않는다. `verified-device`는 명세 §2.1.3에서 실증한 기기 모델·OS 빌드·앱 빌드·잠금 파일 조합의 제어 연결에만 사용한다. `private-target`은 `verified-device`를 활성화한다. 빌드 피처 자체는 실증 결과나 소유자 승인을 제공하지 않는다. 모든 피처를 켠 시험은 호스트 회귀 검사용이다.

## 앱과의 경계

- Swift가 소유자의 직접 승인, 조합별 실증 상태, Keychain, Bonjour, VPN 확장 IPC를 관리한다. 기기용 빌드에서만 필요에 따라 `Tools/prepare_device_deps.py --control-features verified-device`로 피처를 지정한다. 생략하면 기본 빌드다.
- `md_control_prepare_enrollment`에 작업 UUID, NUL로 끝나는 UTF-8 이름과 모델, 남은 시간(ns)을 준다. 성공하면 끝에 NUL이 없는 UTF-8 인스턴스명과 길이 바이트가 붙은 DNS-SD TXT 항목들을 복사한다. 두 버퍼를 각각 원래 포인터와 길이로 `md_control_free_bytes`에 한 번씩 돌려준다. 첫 적격 연결에서 광고와 추가 수신을 중지한다. 버퍼 해제 후에도 같은 UUID·이름·모델의 `ENROLL`이 일회성 신원을 한 번 소비할 수 있다. 대기 중 취소했다면 새 작업 UUID로 다시 준비하면 이전 미소비 신원이 즉시 폐기된다. 교환이 진행 중이면 새 준비 요청은 거절된다.
- 동일 기기 등록은 설정 앱에서 기기 암호를 확인하며 `SETUP_CODE` 이벤트를 보내지 않는다. `ENROLL`의 이벤트 콜백은 생략할 수 있다. 양 끝 주소가 이 기기에 속하는지 검사하고, M5의 Ed25519 서명과 상대 계정 식별자를 확인한 뒤에만 신뢰 기록을 반환한다. 성공한 결과만 기기 전용 Keychain에 보관한다. 교환에 실패하면 새 신원으로 다시 시작한다.
- 관측용 `CONNECT`에는 `{"purpose":"observe"}`를 전달한다. M2 상대 신원 검증과 RSD 터널 연결을 거치며 화면 스트림과 HID를 준비하지 않는다. `OBSERVE`만 사용할 수 있다. `RUN_STEP`은 `Unsupported`로 거절하며 관측 세션은 유지한다.
- 제어용 `CONNECT`에는 `{"purpose":"control"}`을 전달한다. 승인 기한과 연결 시작 후 10초 중 이른 시점까지 `getdisplayinfo`로 내장 화면을 확인하고 `UniversalHidService`에 직접 연결한다. 화면·오디오 스트림을 시작하지 않는다. 연결 후 터치 표면 목록을 조회한다. 화면에 `uniqueId`가 있으면 사용 페이지 13과 사용 코드 4에 해당하고 제품명이 `touchscreen(<uniqueId>)`로 끝나는 항목을 선택한다. `uniqueId`가 없거나 일치하는 항목이 없으면 ID 257을 사용하고, 여러 개가 일치하면 거절한다. 화면 조회·파싱 실패는 `SERVICE_DISCOVERY`, HID 연결·목록 조회 실패는 `SERVICE`, 표면 선택 실패는 `INPUT` 단계로 반환한다.
- 화면을 누르는 `RUN_STEP`(탭, 길게 누르기, 밀기, 끌기, 앱 전환기)은 준비한 HID 채널 하나를 함께 쓴다. 채널을 열거나 다시 연 뒤 `HID_READY_WAIT`(700ms)가 지나야 첫 보고를 보내며, 기다리는 중에 취소하면 아무것도 보내지 않는다. 키보드 채널도 처음 열 때 같은 시간을 기다린다.
- 화면을 누르는 `RUN_STEP`은 앱과 기기 패널의 긴 변과 짧은 변이 각각 같은지 확인한다. 준비한 기기 화면이나 방향이 바뀌면 차단한다. 터치 표면을 재확인하고 기기가 보고한 패널 기준으로 좌표를 변환한다. 첫 보고를 한 바이트도 쓰지 않은 상태에서 HID 연결이 끊긴 경우에만 채널을 한 번 다시 열고 화면과 표면을 대조한다. 일부라도 쓴 뒤에는 재전송하지 않는다. 탭 전송에만 2초 상한을 적용하며 호출자가 지정한 작업 마감과 승인 기한을 연장하지 않는다.
- `route::open`, `check_path`, `discover`는 바인딩이 끝난 포트 쌍을 허가 함수에 전달한다. 함수는 확장의 허가 응답을 대조하고 쌍을 회수할 때 해제되는 객체를 반환한다. `PortWindow`는 포트 수와 주 서비스 응답 조건을 관리한다. 패킷 재주입과 원격망 격리는 VPN 확장 책임이다. Swift가 직접 연결해 넘긴 FD는 이미 연결되기 전의 바인딩 시점을 Rust가 소급 검증할 수 없다. 송신 전 실제 양 끝 주소와 포트를 다시 검사한다.
- `md_control_start`와 `md_control_supply_socket`이 성공하면 해당 FD의 소유권은 Rust로 넘어간다. 실패 시 호출자가 닫는다. 입력 버퍼는 동기 복사한다. 등록 기록과 단일 FFI JSON 버퍼의 상한은 각각 65,535바이트다. 텍스트 한 요청은 합계 2,048바이트까지 허용한다.
- 콜백은 작업 스레드에서 호출한다. 작업 핸들을 먼저 게시한 뒤 한 차례 타이머 대기를 거친다. C 호출자의 실제 반환을 통지하는 신호가 ABI에 없으므로 임의의 스케줄링 대기 시간까지 포함하는 반환 순서의 엄밀한 보장은 없다. Swift는 콜백에서 값을 복사한 뒤 원래 실행자로 비동기 전달한다. 모든 콜백과 진행 중인 API 호출이 끝나면 핸들만 한 번 해제한다. 결과 버퍼는 Rust가 콜백 직후 지우고 해제한다.
- 동시 입력을 직렬화하며 시도한 단계 UUID는 프로세스 수명 동안 재사용을 차단한다.

### 입력 전달 결과

C ABI 1의 완료 콜백은 `status`, `delivery`, `accepted_count`를 따로 반환한다. Rust의 `Status::Success`는 C의 `MD_CONTROL_OK`와 같은 값이다.

| `delivery` | 조건 | `accepted_count` |
| --- | --- | --- |
| `MD_CONTROL_NOT_SENT = 0` | 첫 바이트를 쓰기 전에 차단·취소·만료되거나 연결에 실패했다. | 0 |
| `MD_CONTROL_ACCEPTED = 1` | `open_app`·`open_url`·`open_setting` 요청과 일치하는 성공 응답에서 호출 ID, 양의 PID, 실행 경로를 확인했다. | 1 |
| `MD_CONTROL_FAILED = 2` | 기기가 요청을 명시적으로 거절했다. | 0 |
| `MD_CONTROL_UNCERTAIN = 3` | 일부 전송 후 단절·취소·만료되었거나 요청을 보낸 뒤 응답이 유실·파손되었다. | 0 |
| `MD_CONTROL_SUBMITTED = 4` | 단방향 HID의 누름부터 마지막 뗌까지 모든 이동·키 보고를 오류나 중단 없이 전송했다. | 0 |

`tap`, `swipe`, `drag`, `type_text`, `enter`, `delete`, `home`의 정상 완료는 `OK / SUBMITTED / 0`이다. 앱·URL 실행의 명시적 성공은 `OK / ACCEPTED / 1`이다.

정상 제출 후 유효한 세션에서 다음 단계 UUID로 바로 입력할 수 있다. ABI의 `screen_revision` 값은 입력을 차단하지 않는다. 제출이 확정된 뒤 취소·만료되면 완료 결과는 유지하고 세션은 회수한다. `UNCERTAIN`이면 세션을 회수하고 승인을 즉시 철회하며 남은 단계와 재전송을 금지한다.

## 신원 검증

`idevice 0.1.69`의 공개 `validate_pairing`은 내부에서 M3를 만든 뒤 송신을 시도한다. 래퍼는 이 송신을 가로채 암호화된 봉투를 메모리에만 보관하고 해당 지점에서만 발생하는 내부 오류로 호출을 돌려받는다. 대기 중인 봉투와 그 오류가 모두 있어야 같은 클라이언트의 `encryption_key()`를 검증에 사용할 수 있다. M2 복호화, 저장한 ID 대조, Ed25519 엄격 검증 뒤에만 보류한 M3를 전송한다. M4와 후속 포트 RPC는 같은 소켓에서 직접 처리한다. 등록도 M5를 검증하기 전까지 M6를 보류한다.

자체 관리하는 교환 자료·유도 키·결과 버퍼는 `zeroize`로 지운다. 의존성 내부의 비공개 사본 전체를 직접 지울 수는 없다. `tracing`은 빌드 시 비활성화했으므로 같은 Cargo 빌드에서 이 피처가 적용되는 다른 라이브러리에도 영향을 줄 수 있다.

## Mac 확인

```sh
rustup target add aarch64-apple-ios
IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --locked --target aarch64-apple-ios
cargo tree --locked --target aarch64-apple-ios -e features -i idevice
```

Xcode에서 arm64 아카이브와 C 헤더를 Swift에 연결한다. 요청·이벤트·완료의 크기 128·56·64바이트와 필드 오프셋, iOS 17 최소 버전, 27 이상 등록 분기, 앱과 확장 서명·권한을 확인한다. 실기기에서는 개발자 모드와 해당 OS용 DDI, VPN 경로 및 취소, §2.1.3 신원 실증, §8의 자체 표적과 협력 앱을 따로 검증한다. 홈 누름 50 ms, 탭 유지 45 ms, 드래그 시작 대기 400 ms는 실기기 측정 전의 구현값이다.

