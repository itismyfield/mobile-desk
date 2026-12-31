# 통화 서브시스템 행동 명세

## 0. 적용 기준과 검증 분담

- 구현 환경(Linux/WSL)에서는 `CryptoKit`·`Security`·`WebRTC`·`os` 프레임워크를 사용할 수 없다.
  - PKCE S256 챌린지는 Apple 플랫폼에서는 `CryptoKit`을 쓰고, 그 외 플랫폼에서는 외부 패키지 없이 표준 FIPS 180-4 SHA-256을 직접 구현해 동일한 다이제스트를 생성한다.
  - `CallRuntimeCheck`, 실제 iOS Keychain, 실제 `WebRTC` 프레임워크 빌드 및 시뮬레이터/실기기 검증은 macOS/iOS 환경에서 별도 검증한다.

## 1. 휘발성 통화 기록

### 공개 Swift 계약

| 타입 | 외부에서 사용할 수 있는 선언 |
| --- | --- |
| `struct SkydiveHistory: Sendable, Equatable` | `init()`, `static let turnLimit: Int = 32` |
| 입력 | `@discardableResult mutating func ingest(_ event: Data) -> SkydiveHistoryIngestResult` |
| 조회 | `mutating func snapshot() -> SkydiveHistorySnapshot` |
| 폐기 | `mutating func reset()`, `mutating func clearOnScopeChange()` |
| `enum SkydiveHistoryIngestResult: Sendable, Equatable` | `applied(revision: Int)`, `duplicate(revision: Int)`, `buffered`, `rejected` |
| `struct SkydiveHistorySnapshot: Sendable, Equatable` | `static let empty: SkydiveHistorySnapshot`, 외부 읽기 전용 `var revision: Int`, `var recentTurns: [Turn]`, `var memory: [String: Any]` (조회 시 오류 가능) |
| `struct SkydiveHistorySnapshot.Turn: Sendable, Equatable` | `let id: String`, `let data: Data` |

### 입력과 상태 변화

- 최초 리비전은 0이다. 입력은 UTF-8 JSON 객체다. 단일 갱신은 `type`이 `memory.update`이고 `update`에 갱신 객체를 담는다. 조각 입력은 `memory.update.chunk`이고 `chunk`에 조각 객체를 담는다. 채널에서 받는 `memory.chunk`도 같은 조각 계약을 따른다.
- 조각에는 비어 있지 않은 문자열 `update_id`, 1~1,024의 정수 `count`, 0부터 총 조각 수보다 하나 작은 값까지의 정수 `index`, Base64 문자열 `data`가 필요하다. 서로 다른 ID의 미완성 갱신은 최대 8건이다. 아홉 번째 새 ID는 거부하되 먼저 받은 8건은 계속 완성할 수 있다.
- 도착 순서는 무관하다. 같은 위치의 같은 바이트는 한 번만 집계한다. 미완성이면 `buffered`다. 총수가 달라지거나 이미 받은 위치의 바이트가 다르면 해당 입력을 거부하고 먼저 받은 조각을 유지한다.
- 갱신 한 건의 모든 고유 조각을 디코딩한 총크기는 1 MiB(1,048,576바이트) 이하다. 모든 위치가 채워졌을 때 인덱스 순으로 읽은 바이트가 단일 갱신 메시지 또는 갱신 객체 하나를 나타내야 한다. 바깥과 안쪽의 `update_id`가 같아야 한다. 완성된 건은 성공 여부와 관계없이 조립 한도를 더 점유하지 않는다.
- 갱신 객체에는 비어 있지 않은 문자열 `update_id`가 필수다. 마지막으로 확정한 ID의 재전송은 기준 리비전이 오래됐어도 `duplicate`로 현재 리비전을 돌려준다. 다른 ID의 `base_revision`은 생략할 수 있으며, 있으면 현재 리비전과 같은 정수여야 한다. 더 오래된 ID에는 마지막 ID의 예외를 적용하지 않는다.
- 새 갱신은 전체를 한 번에 반영하고 리비전을 1 올려 `applied`로 돌려준다. 레코드 변경이 없어도 유효한 새 ID라면 동일하다. 알 수 없는 이벤트, 잘못된 형식·범위·크기·ID, 기준 불일치는 `rejected`다. 거부·중복·미완성 입력은 확정 상태를 바꾸지 않는다.

| 레코드 | 추가·교체할 객체 배열 | 삭제할 ID 배열 | 식별 및 보존 규칙 |
| --- | --- | --- | --- |
| 작업 | `upsert_tasks` | `delete_task_ids` | 양의 정수 `id`. 다음 작업 번호는 1에서 시작하며 기존 값, 입력 `next_task_id`, 반영한 작업 번호의 후속 번호 중 가장 큰 값을 유지한다. |
| 파일 | `upsert_files` | `delete_file_ids` | 비어 있지 않은 문자열 `id`. 같은 ID의 최신 객체를 보존한다. |
| 대화 턴 | `upsert_items` | `delete_item_ids` | 비어 있지 않은 문자열 `id`. 교체한 턴은 최신 위치로 옮긴다. 가장 최근 32개를 오래된 순서로 제공한다. |

배열 생략은 해당 변경이 없다는 뜻이다. 한 ID가 여러 번 나오면 마지막 객체가 유효하며 같은 갱신에 삭제도 있으면 삭제가 우선한다. 배열 원소 하나라도 잘못되면 전체 갱신을 거부한다. 레코드 내부의 알려지지 않은 키와 중첩 값도 보존한다. 턴의 `data`는 해당 객체 전체를 나타내는 JSON 바이트다.

### 스냅샷과 응답

- 확정 이력이 없으면 `empty`이고 `memory`는 빈 사전이다. 확정 이후에는 아래 두 키만 세션에 제공한다. 직렬화 실패는 조회 오류로 전달한다. 이미 발급된 스냅샷은 후속 갱신·삭제에 영향을 받지 않는다. 같은 스냅샷으로 재시도할 때 내용과 식별자가 유지된다.
- `history`에는 매번 새로 발급하는 `id`, 1부터 증가하는 발급 순번 `number`, 거짓인 `resume`, 보존한 턴 수 `remaining_items`, 정수 `retention_days: 30`을 담는다. 발급 순번과 갱신 리비전은 별개다. 30일은 전송 메타데이터다. 기록은 디스크에 저장하지 않는다.
- `state_snapshot`은 `version` 1, `revision`, `last_update_id`, `next_task_id`, ID 오름차순의 `tasks`와 `files`를 담는다. 삭제 후에도 빈 배열을 유지한다. 턴 본문은 `recentTurns`로 조회한다.
- 이벤트의 임의 필드를 세션 최상위로 올리지 않는다. 레코드 안의 `context`나 `instructions`는 데이터로 유지한다. 최초 요청·재접속·인증 재시도 모두 호출자가 제공한 `session.context`의 UTF-8 바이트를 그대로 보존한다.
- 채널 응답 이벤트 형식은 별도 코덱 계약에 속하므로 이 모듈은 `SkydiveHistoryIngestResult` 반환값만 확정하며 채널 송신 포맷을 직접 변경하지 않는다.
- 통화 종료 시 `reset()`, 로그아웃·계정·프로필 등 범위 변경 시 `clearOnScopeChange()`의 결과는 새 저장소와 같다. 레코드, 조립 중인 바이트, ID 판정 이력, 리비전, 발급 상태를 모두 폐기한다. 호출 측도 이전 스냅샷을 재사용하지 않는다.

### 합격 시험

1. 8개 ID의 뒷조각을 먼저 넣는다. 아홉 번째는 거부되고 한 건을 완성하면 새 ID가 수용된다. 중복 조각과 충돌 조각을 섞어도 먼저 받은 정상 8건을 순서대로 완성할 수 있다.
2. 총수 0과 1,025, 인덱스 −1과 총수 자체, 잘못된 Base64, 내외부 ID 불일치를 거부한다. 유효한 JSON을 여러 조각으로 보내 총 1 MiB에서는 반영되고 1바이트 초과하면 거부된다.
3. 기준 0의 첫 갱신은 `applied(revision: 1)`, 동일 ID 재전송은 `duplicate(revision: 1)`을 반환한다. 다음 갱신으로 리비전 2가 된 뒤 첫 입력을 다시 보내거나 한 배열에 잘못된 원소를 넣으면 `rejected`이며 상태 변화가 없다.
4. 서로 다른 33턴 중 첫 턴만 제외된다. 작업 3과 파일을 추가한 뒤 삭제해도 이전 스냅샷에는 중첩 값과 다음 작업 번호 4가 남는다. 새 스냅샷의 배열과 턴 수, 보존 일수, 세션 문맥을 각각 대조한다.
5. 두 폐기 연산을 각각 시험한다. 남은 조각만 보내도 이전 갱신이 완성되지 않으며 새 범위에서는 이전 ID와 기준 0의 갱신을 새로 반영할 수 있다.

## 2. 브라우저 인가와 토큰 교환

### 공개 Swift 계약

| 역할 | 선언 |
| --- | --- |
| 인가 시도 | `struct SkydivePKCE: Sendable, CustomStringConvertible`, `init() throws` |
| 값 | `static let redirect: String`, `let verifier: String`, `let challenge: String`, `let state: String`, `var description: String` |
| 검증값 변환 | `static func challenge(for verifier: String) throws -> String` |
| 인가 URL 생성 | `var authorizationURL: URL` |
| 콜백 해석 | `func authorizationCode(from callback: URL) throws -> String` |
| 교환 주체 | `struct SkydiveOAuthClient: Sendable, CustomStringConvertible`, `var description: String` |
| 전송 계약 | `typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)` |
| 생성 | `init(transport: @escaping Transport)`의 인수는 생략 가능하며 `init()`으로 기본 전송을 사용한다. |
| 코드 교환 | `func exchange(callback: URL, pkce: SkydivePKCE) async throws -> SkydiveAuthSession` |
| 갱신 | `func refresh(session: SkydiveAuthSession) async throws -> SkydiveAuthSession` |
| `enum SkydiveOAuthError: Error, Sendable, Equatable` | `digestUnavailable`, `invalidCallback`, `stateMismatch`, `accessDenied`, `missingRefreshToken`, `transportFailed`, `requestRejected`, `invalidResponse` |

### 인가와 콜백

- 시도마다 검증 문자열과 상태값은 각각 독립적인 암호학적 난수 32바이트에서 얻은 패딩 없는 Base64url 43자다. [RFC 7636 §4](https://www.rfc-editor.org/rfc/rfc7636#section-4)에 따라 검증 문자열의 ASCII 바이트에 대한 SHA-256 다이제스트를 패딩 없는 Base64url로 표시한 값이 챌린지다. S256을 사용할 수 없으면 `digestUnavailable`로 실패한다. 평문 방식으로 재시도하지 않는다.
- 인가 주소는 `https://auth.openai.com/oauth/authorize`다. 공개된 OpenAI Codex OAuth 클라이언트 값(`openai/codex`, Apache-2.0)을 파일 내부 상수로 둔다: `client_id`는 `app_EMoamEEZ73f0CkXaXp7hrann`, `SkydivePKCE.redirect`는 `http://127.0.0.1:1455/auth/callback`이다. `SkydiveOAuthClient()`는 인수 없이 이 내부 상수를 사용한다.
- 인가 쿼리에는 `client_id`, `redirect_uri`, `response_type=code`, `scope=openid profile email offline_access`, 해당 시도의 `state`와 `code_challenge`, `code_challenge_method=S256`과 함께 `id_token_add_organizations=true`, `codex_cli_simplified_flow=true`, `originator=mobiledesk`가 한 번씩 들어간다. 검증 문자열과 토큰은 포함하지 않는다.
- 콜백의 스킴·호스트·포트·경로는 등록된 `redirect`와 일치해야 하며 사용자 정보와 프래그먼트는 허용하지 않는다. 주소 위반은 `invalidCallback`이다. 쿼리 이름과 값은 한 번만 퍼센트 디코딩한다. [OAuth 2.0 인가 응답](https://www.rfc-editor.org/rfc/rfc6749#section-4.1.2)의 파라미터 중복은 값이 같아도 허용하지 않는다.
- `state`가 없거나 비었거나 중복되거나 시도의 원래 값과 다르면 `stateMismatch`다. 정상 상태에서 `error`가 있으면 코드가 함께 와도 `accessDenied`다. `code`가 없거나 비었거나 중복되면 `invalidCallback`이다. 그 밖의 중복도 `invalidCallback`이다. 성공 시 유일한 코드를 손실 없이 반환한다. 콜백 검증 실패 시 토큰 요청은 0건이다.

### 교환·갱신과 실패 규칙

- 두 요청 모두 `https://auth.openai.com/oauth/token`에만 POST한다. 쿠키를 읽거나 저장하지 않는다. 로컬 캐시를 무시하고 `Cache-Control`에 `no-store`를 지정한다. 요청과 응답을 영속 캐시에 남기지 않는다. 같은 호스트를 포함한 모든 HTTP 리디렉션을 차단한다.
- 교환 본문은 `application/x-www-form-urlencoded`다. `grant_type`은 `authorization_code`이며 인가 때와 같은 `client_id`와 `redirect_uri`, 검증된 `code`, 같은 시도의 `code_verifier`를 보낸다. 값에 들어 있는 더하기·앰퍼샌드·등호를 구분자로 해석하지 않도록 인코딩한다.
- 갱신 본문은 `application/json`이다. `grant_type`은 `refresh_token`이며 `client_id`와 기존 `refresh_token`을 보낸다. 인가 코드와 검증 문자열은 제외한다. 갱신 토큰이 없거나 비면 전송 전에 `missingRefreshToken`으로 실패한다.
- 성공 조건은 요청 대상과 동일한 최종 URL, HTTP 200, 비어 있지 않은 문자열 `access_token`을 담은 JSON 객체다. `expires_in`은 수신 시점부터의 초 단위 유효 기간이다. 초기 응답에 만료·갱신·계정 정보가 없으면 각 값은 미지정이다.
- `id_token`의 `https://api.openai.com/auth` 영역에 있는 `chatgpt_account_id`는 계정 구분에만 사용한다. 갱신 응답에 계정 ID나 갱신 토큰이 생략되면 각 기존 값을 유지한다. 새 토큰은 교체하고 명시적으로 달라진 계정은 저장소가 판별할 수 있어야 한다.
- 전송 예외는 `transportFailed`, 200 이외의 HTTP 상태는 `requestRejected`, 비HTTP 응답·최종 주소 변경·손상된 성공 본문은 `invalidResponse`다. 오류, 지역화된 설명, 일반·디버그 출력과 로그에는 코드, 검증 문자열, 상태값, 토큰, 원본 URL 쿼리, 본문, 하위 오류 내용을 노출하지 않는다.

### 합격 시험

1. [RFC 7636 부록 B](https://www.rfc-editor.org/rfc/rfc7636#appendix-B)의 검증 문자열에서 표준 챌린지가 나온다. 독립된 두 시도의 상태값과 검증 문자열은 서로 다르며 각 URL의 디코딩된 필드가 해당 시도와 일치한다.
2. 경로·포트 변조, 프래그먼트, 다른 시도의 상태, 동일한 상태 두 개, 코드 두 개, 빈 코드, 오류와 코드의 동시 입력을 각각 거부한다. 예약 문자가 포함된 정상 코드는 콜백과 폼을 거쳐 같은 값으로 복원된다.
3. 주입한 전송에서 교환·갱신의 목적지, 헤더, 캐시 정책, 본문 필드를 비교한다. 갱신 토큰 생략과 교체를 각각 확인한다. 302·307에서는 두 번째 요청이 없어야 하고 다른 주소의 200 응답도 거부한다.
4. 비밀 표식을 넣은 전송 오류, HTTP 거절 본문, 손상된 JSON, 빈 액세스 토큰을 각각 주입한다. 지정한 오류 이외의 정보와 표식이 어떤 설명에도 나타나지 않는다.

## 3. 출발지 고정 로컬 TCP 연결

### 공개 Swift 계약

| 타입·역할 | 선언 |
| --- | --- |
| `struct ControlRouteEndpoint: Sendable, Equatable` | `let sourceIP: String`, `let destinationIP: String`, `let port: UInt16` |
| 주소 검증 | `init(sourceIP: String = "10.7.0.2", destinationIP: String = "10.7.0.1", port: UInt16) throws`, `static func isServicePort(_ port: UInt16) -> Bool` |
| `enum LocalControlSocketError: Error, Equatable` | `invalidAddress`, `bindFailed`, `sourceMismatch`, `connectFailed`, `timeout`, `closed` |
| `final class LocalControlSocket: @unchecked Sendable` | `let localPort: UInt16`, 읽기 전용 `var boundSourceIP: String` (조회 시 오류 가능) |
| 연결 | `static func dial(destination: String = "10.7.0.1", port: UInt16, source: String = "10.7.0.2", timeout: TimeInterval = 3.0) throws -> LocalControlSocket` |
| 후보 확인 | `static func knock(destination: String = "10.7.0.1", ports: [UInt16], source: String = "10.7.0.2", timeout: TimeInterval = 1.0) throws -> UInt16` |
| 사용과 종료 | `func withFileDescriptor<T>(_ body: (Int32) throws -> T) throws -> T`, `func close()` |
| `enum LoopbackRouteProbe` | `static func verify(source: String = "10.7.0.2", destination: String = "10.7.0.1", timeout: TimeInterval = 1.0) throws -> Bool` |

### 연결과 경로 검증

- 주소는 전체 문자열이 하나의 명시적인 IPv4 주소여야 한다. 호스트 이름, IPv6, 널 문자나 여분의 문자가 섞인 주소, 미지정 주소는 `invalidAddress`다. 허용되는 목적지는 운영용 `10.7.0.1`과 로컬 오프라인 시험용 `127.0.0.1`뿐이며, 그 외 목적지는 `invalidAddress`다. 서비스 포트는 `49152...65535` 중 `62078`을 제외한 값이다. 허용되지 않은 단일 목적지 포트 역시 `invalidAddress`이며 연결을 시도하지 않는다.
- 목적지가 `10.7.0.1`이면 출발지는 반드시 `10.7.0.2`다(다른 출발지는 `invalidAddress` 또는 `sourceMismatch`로 우회 연결을 금지한다). 오프라인 시험 목적지 `127.0.0.1`에서는 유효한 비영(non-zero) IPv4 출발지를 허용해 OS에 없는 주소에 대한 `bindFailed` 경로를 검증할 수 있다.
- TCP `connect`보다 먼저 지정한 출발지에 명시적으로 바인딩해야 한다. 실패는 `bindFailed`이며 자동 경로 선택으로 재시도하지 않는다. 연결 직전과 직후의 `getsockname` 모두 지정한 출발지와 일치해야 한다. 할당된 로컬 포트는 0이 아니며 연결 전후 동일하고 목적지 포트와 달라야 한다.
- 출발지를 입증하지 못하거나 값이 바뀌면 `sourceMismatch`다. 로컬 포트와 목적지 포트가 같은 연결은 성공으로 인정하지 않으며 해당 소켓으로 제어 데이터를 보내지 않는다. `boundSourceIP`는 사용 시점의 실제 바인딩 주소를 제공한다.
- 연결과 반환된 소켓은 비차단 모드다. 시간 제한은 초 단위의 유한한 양수다. 유효하지 않거나 기한이 소진되면 `timeout`이다. 진행 중인 연결은 남은 시간 내의 `poll` 완료와 `SO_ERROR`의 오류 없음이 모두 확인돼야 성공한다. 대기 중단이나 재개로 기한이 늘어나지 않는다. 연결 거절과 소켓 오류는 `connectFailed`다.
- `knock`은 제공된 순서대로 허용 포트만 확인하고 최초 성공 포트를 반환한다. 거절과 시간 초과는 해당 후보에만 적용한다. 각 후보에 전달받은 시간 전부를 독립적으로 허용한다. 출발지 바인딩 실패와 불일치는 즉시 전달한다. 성공 후보가 없으면 실패하며 임의의 포트를 반환하지 않는다.
- `verify`는 지정한 양 끝의 주소와 실제 상대 주소가 맞고, 이번 시험에만 유효한 토큰 전체가 같은 연결을 통해 기한 안에 그대로 왕복했을 때만 참이다. 다른 응답, 부분 응답, 이전 토큰, 연결 성립만으로는 통과할 수 없다. 바인딩 실패와 기한 초과는 각각 해당 오류를 전달한다.

### 수명과 보안

`withFileDescriptor`의 인수로 받은 FD는 호출 중에만 유효하며 소유권을 이전하지 않는다. 호출 결과나 던진 오류를 그대로 전달한다. 동시 종료가 대여 중인 FD를 다른 연결의 FD로 바꾸지 않아야 한다. `close()`는 반복해도 안전하며 종료 후 주소 조회와 FD 사용은 `closed`다. 반환한 연결의 종료·해제, 실패한 연결, 후보 확인, 왕복 시험의 모든 종료 경로에서 해당 작업 소유의 FD가 남지 않는다.

### 합격 시험

1. 양 끝 포트 49152와 65535는 허용하고 0, 49151, 62078은 거부한다. 잘못된 주소와 허용되지 않은 포트에서 서버가 받은 연결은 0건이다.
2. 격리된 시험 경로에서 바인딩과 연결 전후의 실제 주소·포트, 서버가 본 상대 주소·포트, 비차단 플래그를 대조한다. 지정 출발지 부재, 연결 전후 불일치, 동일 포트 조건에서는 사용 가능한 연결이 반환되지 않는다.
3. 제외 포트, 무응답 포트, 거절 포트, 정상 포트를 순서대로 제공한다. 마지막 포트에 독립된 시간 예산이 보장되고 해당 포트가 반환된다. 쓰기 가능 통지와 함께 소켓 오류가 온 후보는 성공하지 않는다.
4. 정상 왕복, 일부만 도착한 토큰, 다른 토큰, 무응답을 구별한다. 정상 왕복만 참이다. 두 번 종료한 뒤 주소와 FD에 접근하면 각각 `closed`다.
5. 성공·거절·시간 초과·바인딩 실패·대여 중 예외·왕복 불일치를 반복한 뒤 소유 중인 FD 수를 시험 전과 비교한다. 누수는 0건이다.

## 4. 오디오 전용 WebRTC 피어

### 공개 Swift 계약

| 타입·역할 | 선언 |
| --- | --- |
| `struct WebRTCPeerConfig: Sendable, Equatable` | `init()`, `init(dataChannelLabel: String = "oai-events", iceServers: [String] = []) throws` |
| 읽기 전용 설정 | `let audioOnly: Bool`, `let allowVideoTrack: Bool`, `let allowScreenTrack: Bool`, `let useManualAudio: Bool`, `let dataChannelLabel: String`, `let iceServers: [String]` |
| `enum WebRTCPeerError: Error, Sendable, Equatable` | `invalidICEServer`, `invalidChannelLabel`, `frameworkUnavailable`, `invalidState`, `setupFailed`, `negotiationFailed`, `sendFailed` |
| `actor WebRTCPeerAdapter: SkydivePeerConnection` | `let config: WebRTCPeerConfig` |
| 생성 | `init(config: WebRTCPeerConfig = WebRTCPeerConfig(), onMessage: @escaping @Sendable (Data) async -> Void, onDisconnected: @escaping @Sendable () async -> Void)` |
| 협상 | `func createAudioOnlyOffer() async throws -> String`, `func applyRemoteAnswer(_ sdp: String) async throws` |
| 프로토콜을 통한 전송·종료 | `func sendDataChannelMessage(_ data: Data) async throws`, `func close() async` |
| 프레임워크가 있는 빌드의 액터 격리 선언 | `func sendDataChannelMessage(_ data: Data) throws`, `func close()` |

### 설정과 미디어

- 기본값과 사용자 설정 모두 `audioOnly`와 `useManualAudio`는 참, `allowVideoTrack`과 `allowScreenTrack`은 거짓이다. 기본 채널 이름은 `oai-events`, 기본 ICE 서버 목록은 빈 배열이다. 빈 채널 이름은 `invalidChannelLabel`이다.
- ICE 서버는 `stun`, `stuns`, `turn`, `turns` 스킴에 유효한 호스트명, IPv4 또는 대괄호로 묶은 IPv6를 사용한다. 선택적인 포트는 1~65535의 십진수다. TURN에만 `transport`를 허용하며 일반 TURN은 UDP 또는 TCP, 보안 TURN은 TCP만 허용한다.
- 공백, 이중 슬래시 형식, 사용자 정보, 경로, 프래그먼트, 잘못된 호스트·포트·쿼리가 하나라도 있으면 설정 전체가 `invalidICEServer`로 실패한다. 정상 목록의 순서와 값은 보존한다.
- 협상 대상은 양방향 오디오와 데이터 채널이다. 데이터 채널은 **사전 협상(negotiated), ID 0, 순서 보장(ordered)** 으로 생성해 세션 요청 본문의 `dcid: 0` 계약과 일치시키며, JSON 문자열은 UTF-8 **텍스트 메시지**(`isBinary == false`)로 송신한다. 비디오와 화면 공유 트랙, 카메라·화면 캡처 시작은 각각 0건이어야 한다. 원격 응답으로도 해당 미디어를 활성화할 수 없다.
- 오디오 장치는 수동으로 관리한다(`useManualAudio = true`). 통화 오디오 정책의 명시적 활성화 전에는 피어 생성·오퍼 생성 중 오디오 입출력을 자동 시작하지 않으며, WebRTC가 앱의 `AVAudioSession` 카테고리·옵션·모드(Hex A2DP 공존 설정 포함)를 덮어쓰지 않도록 보존한다. 원격 응답(`applyRemoteAnswer`)을 성공적으로 적용한 시점에 수동 오디오(`isAudioEnabled = true`)를 활성화하고, `close()` 호출 시 즉시 비활성화(`isAudioEnabled = false`)한다.

### 협상·이벤트와 실패 규칙

- 오퍼 생성은 해당 피어의 로컬 오디오와 지정한 이름의 데이터 채널을 포함한 SDP를 반환한다. 피어 또는 필수 미디어·채널을 준비하지 못하면 `setupFailed`다. 유효한 로컬 오퍼가 있어야 상대 SDP를 적용할 수 있다.
- ICE 수집이 이미 완료됐다면 즉시 최신 로컬 SDP를 반환한다. 진행 중이면 완료 콜백 또는 유한한 제한 시간에 의해 비동기 대기가 끝난다. 고정 간격으로 상태를 반복 조회하지 않는다. 완료 시 수집된 후보가 결과에 반영돼야 한다. 기한 안에 완료하지 못하면 `negotiationFailed`로 대기를 끝낸다.
- 잘못된 호출 순서나 종료된 피어 사용은 `invalidState`, SDP 생성·설정·상대 응답 적용 실패는 `negotiationFailed`다. 완료·기한 만료·종료가 겹쳐도 호출 하나의 결과는 하나뿐이다. 종료하면 대기 중인 호출도 끝나야 한다.
- 열린 채널의 송신 한 건은 입력 바이트와 메시지 경계를 보존한다. 채널이 전송을 거절하면 `sendFailed`다. 수신 한 건마다 `onMessage`에 원래 바이트를 도착 순으로 한 번 전달한다. ICE 단절·실패는 `onDisconnected`로 알리고 같은 단절에 대한 중복 통지는 합친다.
- `close()`는 반복 가능하며 채널과 피어 자원을 해제한다. 로컬 종료를 원격 단절로 보고하지 않는다. 종료된 피어의 늦은 이벤트는 전달하지 않는다.
- `#if canImport(WebRTC)` 조건이 성립하는 빌드와 `#else` 빌드에서 동일한 비동기 프로토콜을 사용할 수 있어야 한다. 프레임워크가 없어도 설정과 초기화는 가능하다. 오퍼·응답·송신은 `frameworkUnavailable`로 실패하고 종료는 안전하다. 두 빌드 모두 경고가 없어야 한다.

### 합격 시험

1. 기본 설정과 사용자 설정의 네 가지 미디어 속성을 대조한다. 정상 IPv4·IPv6·호스트 이름은 유지되고 잘못된 서버가 하나 섞인 목록과 빈 채널 이름은 해당 오류를 낸다.
2. 실제 프레임워크가 있는 환경에서 오퍼와 활성 트랙을 검사한다. 오디오와 데이터 채널은 있고 비디오·화면 트랙은 없다. 명시적 오디오 활성화 전에 Hex A2DP 경로와 장치 활성 상태가 그대로다.
3. 수집이 이미 끝난 경우, 늦게 온 콜백, 콜백 누락, 완료와 종료의 동시 발생을 시험한다. 각 호출은 한 번만 끝난다. 대기 중 주기적인 조회가 없어야 하며 누락 시 유한 시간 안에 실패한다.
4. 채널에서 서로 다른 두 메시지의 순서·바이트·건수를 대조한다. 송신 거절과 ICE 단절을 주입하고 종료 후 메시지와 단절을 다시 전달해도 추가 콜백이 없다.
5. 두 빌드에서 경고를 오류로 취급해 컴파일한다. 프레임워크 없는 환경에서 세 연산의 오류를 각각 확인한 뒤 종료를 두 번 호출해도 오류가 없다.

## 5. Keychain 토큰 보관소

### 공개 Swift 계약

| 타입·역할 | 선언 |
| --- | --- |
| `protocol SkydiveKeychainBox: Sendable` | `func read(account: String) throws -> Data?`, `func save(_ data: Data, account: String) throws`, `func delete(account: String) throws` |
| `struct SkydiveKeychain: SkydiveKeychainBox` | `init()`과 위 세 연산 |
| `struct SkydiveAuthSession: Codable, Sendable, CustomStringConvertible` | `init(accessToken: String, refreshToken: String? = nil, accountID: String? = nil, expiresAt: Date? = nil)` |
| 세션 값 | `let accessToken: String`, `var refreshToken: String?`, `let accountID: String?`, `let expiresAt: Date?`, `var description: String` |
| `enum SkydiveAuthError: Error, Sendable, Equatable` | `unauthorized`, `accountChanged`, `storage`, `refreshFailed` |
| `actor SkydiveAuthStore: SkydiveTokenProvider` | `typealias Refresh = @Sendable (SkydiveAuthSession) async throws -> SkydiveAuthSession` |
| 생성 | `init(keychain: any SkydiveKeychainBox, refresh: @escaping Refresh)` |
| 로그인·로그아웃 | `func signIn(session: SkydiveAuthSession) throws`, `func signOut() throws` |
| 현재 자격 조회 | `func accessToken() async throws -> SkydiveAccessToken`, `func currentToken() async throws -> SkydiveAccessToken` |
| 강제 갱신 | `func refreshToken() async throws -> SkydiveAccessToken` |

### 저장·조회·삭제

- iOS에서는 앱 전용 Keychain에 세션을 저장한다. 주입된 보관소에 전달하는 논리 계정명은 `session`이다. 실제 Keychain 서비스 이름은 앱 고유 식별자와 용도에 귀속시키고, 계정 키는 서비스 안에서 세션 용도를 구분하는 독자적인 이름으로 정한다. 두 값은 앱 재실행 후에도 안정적이어야 한다. 토큰·사용자 계정 ID를 이름에 넣지 않는다. 다른 서비스나 계정의 항목은 읽거나 변경하지 않는다.
- 신규 저장과 교체 모두 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`를 요구한다. 재시동 후 처음으로 잠금이 풀리기 전에는 읽을 수 없고 이후에는 다시 잠겨도 같은 기기에서 사용할 수 있어야 한다. [Apple의 Keychain 보호 등급](https://support.apple.com/guide/security/keychain-data-protection-secb0694df1a/web)에 따라 다른 기기로 복원할 수 없어야 한다. 동기화를 끄고 세션 사본을 앱 파일·설정·캐시·앱 백업에서 제외한다.
- 같은 계정에 저장하면 직전 값을 교체한다. 읽기는 마지막으로 저장에 성공한 바이트를 돌려주며 항목 부재만 `nil`이다. 삭제 성공 후에는 조회되지 않는다. 이미 없는 항목의 삭제는 성공이다. 접근 제한과 읽기·저장·삭제 오류는 호출자에게 전달한다.
- `signIn`은 비어 있지 않은 액세스 토큰을 요구한다. 세션의 네 필드는 기본 `JSONEncoder`/`JSONDecoder`와 호환되는 JSON으로 직렬화해 저장하고, 저장이 성공한 뒤에만 로그인 성공을 알린다. 저장소는 로그인·조회·갱신된 최신 세션을 메모리 캐시에도 유지해야 하며(매번 Keychain 재조회로 실패하지 않음), 같은 보관소에 새로 생성한 저장소도 Keychain에서 같은 세션을 복원할 수 있어야 한다. 빈 액세스 토큰이나 유효한 세션 부재는 `unauthorized`, 저장 데이터 손상이나 Keychain 작업 실패는 `storage`다.

### 갱신과 보안 불변식

- `accessToken()`과 `currentToken()`은 유효한 세션의 액세스 토큰과 계정 ID를 함께 반환한다. 만료 시각이 없거나 미래이면 갱신하지 않는다. 만료 시각에 도달했으면 갱신한다. `refreshToken()`은 만료 전에도 갱신하고 새 액세스 자격을 반환한다. 필요한 갱신 토큰이 없거나 비었으면 `unauthorized`다.
- 같은 로그인 세션의 동시 갱신은 한 번의 요청과 한 번의 결과를 공유한다. 자동 갱신과 강제 갱신이 겹쳐도 같다. 성공한 응답에서 갱신 토큰이 생략되면 기존 값을 유지한다. 교체 토큰이 있으면 새 값을 보존한다. 저장에 실패한 결과를 성공으로 반환하지 않는다.
- 갱신 함수가 돌려준 세션의 계정 ID가 기존 값과 다르면 기존 세션을 폐기하고 `accountChanged`로 실패한다. 한쪽에만 ID가 있는 경우도 포함한다. 새 계정 토큰으로 이전 요청을 재시도하지 않는다. 일반 갱신 오류는 `refreshFailed`로 전달하며 기존 세션을 다른 값으로 바꾸지 않는다.
- 로그아웃과 새 로그인은 이전 갱신의 효력을 없앤다. 늦게 끝난 갱신은 `unauthorized`로 끝나며 삭제한 세션을 복원하거나 새 로그인을 덮어쓰거나 삭제할 수 없다.
- 로그아웃 또는 계정 변경 중 삭제가 실패하면 `storage`를 우선 전달한다. 폐기가 완료됐다고 보고하지 않으며 해당 저장소에서 이전 자격을 다시 발급하지 않는다. 삭제는 재시도할 수 있어야 한다.
- 세션·토큰·오류의 일반 설명, 디버그 출력, 지역화된 설명과 로그에 액세스 토큰, 갱신 토큰, 계정 ID, 쿠키, 저장 바이트, 하위 오류의 원문을 포함하지 않는다.

### 합격 시험

1. 서로 다른 두 계정 키로 저장·교체·조회·삭제한다. 한 키를 두 번 삭제해도 다른 키의 데이터는 그대로다. 세션을 저장하고 저장소를 다시 생성해 네 필드를 대조한다. 손상된 데이터와 부재의 오류는 달라야 한다.
2. iOS 기기에서 신규·교체 항목의 접근 등급과 동기화 여부를 확인한다. 재시동 직후와 처음으로 잠금이 풀린 뒤의 접근 결과를 대조한다. 앱 백업에는 세션 사본이 없고 다른 기기로 복원해도 사용할 수 없다.
3. 유효한 세션 조회 시 갱신 0건, 만료된 세션 조회와 강제 갱신을 포함한 동시 요청 8건에는 갱신 1건이어야 한다. 결과와 실패를 각각 공유하는지, 토큰 생략과 교체가 저장 결과에 반영되는지 확인한다.
4. 갱신 중 로그아웃과 다른 계정 로그인을 각각 완료한 다음 이전 응답을 전달한다. 로그아웃 상태 또는 새 세션이 그대로 남고 이전 요청은 실패한다. 별도로 계정 ID가 바뀐 갱신을 완료하면 삭제 뒤 조회가 `unauthorized`여야 한다.
5. 읽기·저장·삭제에 각각 실패를 주입한다. 로그아웃과 계정 변경 중의 삭제 실패가 모두 `storage`로 드러나고 재시도에 성공하면 항목이 없어야 한다. 갱신 오류와 저장 데이터에 넣은 비밀 표식은 어떤 설명과 로그에도 나타나지 않는다.
