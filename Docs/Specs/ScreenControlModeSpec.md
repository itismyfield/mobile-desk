# ChatGPT 화면 보고 조작 통화 모드

통화할 AI에서 ChatGPT를 고르면 실시간 음성(Skydive)과 화면 보고 조작 중 하나를 저장할 수 있다. 처음 쓰거나 기존 설정에 통화 방식이 없으면 Skydive로 시작한다. 화면 보고 조작은 화면 공유를 시작한 뒤 통화한다.

## iPhone과 iPad에서 로그인할 수 있는가

실제 iPad에서 `App/SkydiveBrowserAuth.swift`의 `CallLogin`이 127.0.0.1에서 HTTP 콜백을 받는 것을 확인했다. 화면 보고 조작도 이 수신기와 시스템 인증 화면을 사용한다. 앱이 전경에서 루프백 포트를 확보하면 인증 화면을 열고, 유효한 GET 콜백에 응답한 뒤 수신기와 인증 화면을 닫는다. 취소해도 수신기를 닫는다. 인증 코드를 원격 중계 서버로 보내지 않는다.

두 방식의 PKCE와 state, 토큰 저장소는 분리한다. 실제 iPad에서 확인한 범위는 루프백 로그인이다. 이번 자동 검사는 모의 인증과 추론 응답만 사용하며 실제 계정의 구독 동의나 사용 권한은 확인하지 않는다.

[참여 조건](https://developers.openai.com/siwc/token-sharing-open-source)에 맞는 공개 프로젝트, 로컬 개인 프로젝트 또는 승인된 비공개 앱인지 배포 전에 확인한다. 로그인만으로 대화 기록이나 구독 추론 권한이 생기지 않는다.

## 인증 및 저장 계약

1. 설치별 UUID를 한 번 저장하고 계정 전환 뒤에도 같은 `urn:uuid:<UUID>`를 사용한다. 빈 포트를 먼저 확보하고 `http://127.0.0.1:<port>/auth/callback`을 만든다. 이후 시도에서 포트만 바꿀 수 있다. localhost는 사용하지 않는다.
2. 매번 ScreenControlAuth를 새로 만든다. 독립적인 32바이트 난수 세 개를 패딩 없는 base64url로 바꿔 state, nonce, code_verifier로 쓴다. code_challenge는 verifier의 UTF-8 바이트를 SHA-256으로 해시해 같은 방식으로 인코딩한다.
3. `https://auth.openai.com/api/accounts/authorize`에 response_type=code, code_challenge_method=S256, code_challenge, state, nonce, redirect_uri, ext_agent_host_id, resource=`https://api.openai.com/v1`, scope=`openid profile email offline_access resource.invoke chatgpt.tokens.use.direct`를 전달한다. 첫 등록은 client_id=dynamic_agent_client와 agent_name_hint=Mobile Desk를 보낸다. 재인증은 저장한 발급 ID를 쓰고 이름 힌트를 뺀다.
4. 정확한 리디렉션 주소와 state를 대조한다. 동의 거부(error=access_denied)는 accessDenied로, 나머지 오류는 invalidCallback으로 구분한다. 중복 필드, 빈 코드, 신규 등록의 발급 ID 누락, 기존 ID 변경을 거부한다. Exchange.clientID를 교환 전에 등록 정보로 보존한다. `https://auth.openai.com/api/accounts/oauth/token`에 폼 POST로 grant_type=authorization_code, 발급 client_id, code, code_verifier, 앞서 쓴 redirect_uri와 resource를 전달한다. 클라이언트 비밀값은 없다.
5. HTTP 200 본문만 Exchange.accept에 넘긴다. 주입하는 verifyIDToken은 [OIDC 메타데이터](https://auth.openai.com/.well-known/openid-configuration)의 JWKS로 서명과 발급자, 발급 ID에 대한 audience, 만료를 검사한 뒤 검증된 sub와 nonce를 반환해야 한다. 재인증 때는 선택 계정의 sub도 대조한다. 모듈은 nonce와 실제 허용된 chatgpt.tokens.use.direct 범위를 확인한다. JWT 본문만 디코딩해 신뢰하지 않는다.
6. ScreenControlKeychain은 한 계정과 발급 ID에 고정한다. ScreenControlCredentials는 앱 전용 Keychain generic password 항목에 ScreenControlTokens 전체를 하나로 저장한다. 동기화를 끄고 kSecAttrAccessibleWhenUnlockedThisDeviceOnly를 쓴다. 교체는 SecItemUpdate 한 번으로 한다. 인증 URL, 코드, 자격 증명, 화면과 본문을 로그·분석·진단에 남기지 않는다. 토큰과 PKCE 값을 담은 타입은 문자열로 출력해도 내용을 가린다. 계정 전환 전에 루프와 갱신 작업을 정리한다.
7. [토큰 수명](https://developers.openai.com/siwc/token-sharing-open-source/token-reference)은 접근 1시간, 갱신 30일이다. expires_in 기준 만료 60초 전부터 또는 첫 401에 같은 토큰 주소로 grant_type=refresh_token, 발급 client_id, refresh_token, resource를 폼 전송한다. scope는 생략한다. 계정당 클라이언트 하나가 갱신 작업을 공유하고 교체 토큰을 저장한 뒤 401 요청을 한 번만 재시도한다. 반복 401은 인증 오류로 전달한다. 무효 갱신 코드가 확인되면 자격 증명을 지우고 기존 등록으로 로그인한다. 일시적 장애에는 보존한다. 로그아웃은 발견 문서의 revocation_endpoint에 refresh token과 token_type_hint=refresh_token, client_id를 전송하고 로컬 자격 증명을 지운다. 설치 ID와 등록은 유지한다.

브라우저, 리스너, 서명 검증기, 실제 Keychain, 네트워크 전송은 통합 측 책임이다. ScreenControlTransport는 요청의 취소를 전파하고, 리디렉션으로 인증 정보를 전달하지 않으며 HTTP 상태, Retry-After를 초로 환산한 값 또는 nil, 본문을 반환한다. 추론 요청(Accept: text/event-stream)이 HTTP 200이면 SSE 바이트를 body 스트림으로 받는 대로 넘기고, 나머지 응답은 본문을 다 모아 data에 담는다.

## 화면과 사용 한도

[추론 규격](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference)과 [미리 보기 제약](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations)에 따라 같은 OAuth Bearer로 GET /v1/models를 호출한다. 계정이 바뀌면 다시 조회하고 visibility가 list인 항목의 slug를 사용한다. 문서 예시는 gpt-6.2-sol이다. [GPT-5.4 mini](https://developers.openai.com/api/docs/models/gpt-5.4-mini)는 빠른 이미지 처리 후보이며 해당 계정 목록에 있을 때만 선택한다. 고정된 구독 모델 목록은 없다. 작은 분류기도 목록과 기능을 확인한 후 선택한다.

이미지 지원 모델은 [Responses 이미지 입력](https://developers.openai.com/api/docs/guides/images-vision)으로 JPEG 또는 PNG의 base64 데이터 URL을 받는다. POST https://api.openai.com/v1/responses에 model, instructions, store=false, stream=true를 넣는다. input 배열의 user 메시지에 input_text와 input_image를 넣고 image_url에 `data:image/jpeg;base64,…` 또는 `data:image/png;base64,…`를 담는다. 모든 요청에 [추론 강도](https://developers.openai.com/api/docs/guides/reasoning) `reasoning: {"effort": "low"}`를 넣어 단계마다 걸리는 시간을 줄인다. 모델이 이 설정을 받지 않으면(HTTP 400이고 error.param이 reasoning 또는 reasoning.으로 시작) 설정을 빼고 같은 요청을 한 번 다시 보낸다. 그 뒤 통화가 끝날 때까지, 재연결한 뒤에도 설정을 뺀다. 새 통화에서는 다시 넣는다. 다른 오류는 이 방식으로 다시 보내지 않는다. 동영상, 오디오, 파일 업로드, 내장 computer use, previous_response_id를 쓰지 않는다. 다시 보내는 일은 모두 본문을 읽기 전에 끝나므로 조작이 겹치지 않는다. HTTP 200만으로 실행하지 않는다. response.output_text.delta를 이어 붙이고, JSON 객체가 닫혀 완성된 명령만 온 순서대로 넘긴다. 아직 닫히지 않은 명령은 넘기지 않으며, 응답이 끊기면 버린다. response.completed를 받으면 상태와 하나뿐인 output_text를 확인하고, 그 글에서 아직 넘기지 않은 명령을 마저 넘긴다. 델타가 오지 않은 응답도 이렇게 처리한다. response.completed 없이 끝난 스트림은 invalidResponse다. 거절은 조작으로 이어지지 않는다.

[사용량 안내](https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions)에 따르면 Plus의 5시간 한도는 연결 앱들이 공유하며 Pro에는 이 한도가 적용되지 않는다. 앱별 한도도 있다. [오류 복구 지침](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery)에 따라 429에서 현재 턴을 끝낸다. subscription_sharing_usage_limit_exceeded면 구독 요청을 보류하고 [사용량 설정](https://chatgpt.com/settings/usage)을 안내한다. HTTP 200 스트림의 response.failed나 error에 같은 코드가 오면 똑같이 처리한다. 503의 subscription_sharing_usage_unavailable은 사용량을 확인하지 못한 상태이므로 usageUnavailable로 구분하고, 자격 증명을 보존한 채 나중에 다시 시도하도록 안내한다. 일반 429도 자동 재실행하지 않는다. 재시도 시각은 서버가 제공한 경우만 표시한다. 429만 보고 5시간이 남았다고 계산하거나 유료 키로 전환하지 않는다.

## 통화 루프와 경계

1. CallProfile, 개인 지침, 활성 스킬과 CallMemory의 승인된 메모를 CallInstructionAssembler.assemble에 넣고 실제 화면 크기를 전달한다. 결과의 instructions를 루프에 준다. 화면 보고 조작의 출력 규칙이 기존 computer.* 표기와 픽셀 단위를 JSON과 정규화 좌표로 대체한다. 정책과 확인 조건은 유지한다.
2. DictationBackend는 지원 언어와 자산을 확인해 SpeechTranscriber를 선택하고 가능하지 않으면 기존 음성 인식을 쓴다. EchoBargeInFilter로 CallVoiceSpeaker의 반향을 제거한 뒤 DictationEvent를 전달한다. 이벤트 소비자는 이전 receive의 모델 완료를 기다리지 않고 다음 발화를 전달할 수 있어야 한다.
3. 부분·최종 발화를 BridgeCallStopDetector.isStopUtterance로 판정한다. ‘멈춰 줘’, ‘그만해’ 같은 중지 요청이면 모델을 부르지 않고 로컬에서 작업을 취소하고 hardStop으로 재생과 대기 중인 제어를 즉시 중지한다. 이미 전달된 기기 동작은 되돌릴 수 없다. 응답을 받는 중이면 읽기와 요청을 끊고, 남은 명령을 실행하지 않으며 마지막 답으로 잡아 둔 말도 하지 않는다. 중지가 아닌 부분 발화는 [말이 끝나기 전에 앱 열기](#말이-끝나기-전에-앱-열기) 규칙에 맞을 때만 되돌릴 수 있는 앱 열기 한 번을 먼저 실행하고, 그 밖의 부분 발화는 무시한다. 새 최종 발화가 이전 작업을 대체한다. 음성 인식 실패는 dictationFailed로 알리기만 하고 진행 중인 기기 작업은 유지한다.
4. 기본은 직접 비전 턴이다. 향후 선택적 소형 분류기는 중지 판정 뒤에 둔다. 화면이 필요 없는 대화만 별도 응답하고 불확실하면 비전 턴으로 보낸다. 동의된 최신 화면 한 장과 발화, 이번 요청에서 성공한 단계 요약을 보낸다. 입력한 텍스트와 URL 본문은 단계 요약에서 뺀다.
5. 응답이 끝나기를 기다리지 않고, 완성된 명령이 도착하는 대로 모델이 준 순서로 실행한다. 조작하는 동안에도 나머지 응답을 계속 받는다. 미완성 명령은 실행하지 않는다. answer는 뒤에 조작, ask, fail이 오면 순서대로 말하고, 응답이 끝날 때까지 오지 않으면 마지막 답으로 처리한다. fail도 응답이 끝날 때까지 기다린 뒤 처리한다. dispatch는 [기기 제어 계약](DeviceControlSpec.md)에 따라 실제 수신 앱 확인, 화면 판본 대조, 동의 확인, 새 단계 ID 부여, 실행 결과 확인을 맡는다. 모델이 제시한 앱 이름으로 권한을 부여하지 않는다. 실패·불확실·거절 시 false 또는 오류를 반환한다. 오류 설명은 다음 모델 요청에 들어가므로 입력한 텍스트나 URL을 담지 않는다. 동작이 실패하거나 명령 JSON이 잘못되면 그 묶음의 남은 명령만 버리고, 실패 내용과 새 화면을 다음 턴에 보내 계속한다. [글이 들어간 것을 확인하지 못하면](DeviceControlSpec.md#글-입력-확인) 글을 보냈는지, 칸을 다시 눌러야 하는지를 함께 알린다. 동작이 실패했을 때는 반복을 판정할 수 있게 응답을 끝까지 받는다. 앱·설정·URL을 연 뒤에는 읽기를 끝내고 화면을 다시 캡처한다. 다음 화면은 [화면이 멈춘 때](#화면이-멈춘-때)의 기준으로 고른다. 화면 캡처, 인증, 한도, 네트워크 오류와 끊긴 응답은 요청을 끝내며 자동으로 다시 보내지 않는다. 그 요청에서 이미 실행한 조작이 있으면 원래 부탁과 함께 보관해 다음 발화 때 “Actions already dispatched”로 알린다. 실행 도중 끊긴 조작은 일부만 실행됐을 수 있다고 알린다. 실행한 조작이 없으면 그 전에 보관하던 맥락만 남긴다. 재연결하면 이 맥락을 새 루프에 넘기고, 새 통화를 시작하면 지운다.
6. 턴 수에는 제한이 없다. 캡처한 화면의 SHA-256 값이 그대로이고 정규화한 조작 명령이 세 번 연속 같으면 세 번째 조작을 실행하기 전에 멈춘다. 이때만 도착한 명령을 바로 실행하지 않는다. 화면이 같고 앞의 두 번이 같았으면, 도착한 명령이 지난 명령의 앞부분과 같은 동안 잡아 두고, 달라지는 순간 잡아 둔 것부터 차례로 실행한다. 끝까지 같으면 하나도 실행하지 않는다. 목표 문구만 바뀌어도 같은 조작으로 본다. 화면이나 조작이 바뀌면 새로 센다. “더 진행되지 않아요. 어떻게 할까요?” 또는 “I'm not making progress. How should I proceed?”라고 묻고 통화를 유지한다. ask처럼 앞선 요청과 질문, 실행한 단계를 보관한다. 사용자가 계속하라고 하거나 방향을 바꾸면 새 화면에서 다시 시작한다.
7. goal은 순서와 길이에 제한을 두지 않는다. 민감 정보 검사 뒤 Live Activity에 반영하고, 표시 길이는 기존 normalizeGoal이 맞춘다. ask는 결제 직전에 한 번, 그리고 부탁하지 않은 영구 삭제·외부 전송·개인정보 공유가 필요할 때만 쓴다. 앞선 명령을 실행한 뒤 질문을 말하고 다음 발화를 기다린다. 이전 요청, 질문, 성공한 단계는 루프가 보관했다가 다음 최종 발화와 함께 보낸다. 최종 발화가 중지 요청이면 이 맥락을 지운다. answer는 답변을 읽고 발화 처리를 끝낸다. 통화는 유지한다. close는 한 번만 중지하고 teardown으로 음성 인식, 캡처와 활동을 정리하며, 재연결에 넘길 맥락을 돌려준다.
8. 진단 빌드는 단계마다 `T1 cap=120ms still front=pid first=900ms full=2100ms disp=1500ms goal,tap,tap`처럼 기록한다. cap은 화면이 멈추기를 기다린 시간을 포함해 화면 캡처에 걸린 시간이다. 멈춘 화면이면 still, 한도까지 움직이던 화면이면 moving을 적는다. front는 앞에 있는 앱을 프로세스 번호로 알았으면 pid, Mobile Desk가 앞인지만 알았으면 app이다. first는 요청을 보낸 때부터 첫 조작을 시작할 때까지, full은 응답을 다 받을 때까지의 시간이다. disp는 명령을 처리한 시간의 합이다. 조작이 없으면 first를, 읽기를 먼저 끝냈거나 응답이 끊기면 full을 `-`로 적는다. 오류로 끝난 단계도 기록한다.

### 말이 끝나기 전에 앱 열기

화면 보고 조작 통화에서는 말이 완전히 끝나기 전에 `App/EarlyAppOpen.swift`의 `EarlyAppOpenRule`과 `EarlyAppOpenSession`으로 부분 전사를 검사해, 되돌릴 수 있는 앱 열기(`.openApp`) 한 번만 먼저 실행할 수 있다. 설치된 앱 목록은 듣기 주기가 시작되고 진행 중인 요청이 없을 때 `LiveControlDriver.loadInstalledApps()`로 미리 읽어 둔다. 읽기는 진행 중인 화면 조작이나 앞 앱 조회와 겹치지 않게 직렬화하며, 실패해도 연결을 초기화하지 않고 미리 열기만 건너뛴다.

- **유일한 표시 앱만 대상:** 숨김·내부·앱 클립·미설치·이름 중복 앱은 미리 열지 않는다. `InstalledAppResolver.matches`로 표시 앱 하나에 유일하게 대응할 때만 후보가 된다.
- **뒤에 올 말이 뜻을 뒤집을 수 있으면 기다리거나 열지 않는다:**

| 들은 부분 전사 | 처리 |
| --- | --- |
| `열어서`·`열고서`·`켜서`·`켜고서`·`실행해서`·`띄워서`·`들어가서` 같은 `-서` 연결형 | 바로 연다 |
| `열고`·`켜고`·`실행하고`·`띄우고`·`들어가고` 같은 `-고`로 끝남 | 700ms 동안 전사가 바뀌지 않으면 연다 |
| `-고` 뒤에 새 낱말이 옴 | 보조 용언(`싶`, `있`, `계시`, `계신`, `계셔`, `계셨`, `말`, `나니`, `났`으로 시작)이면 열지 않고, 아니면 바로 연다 |
| `열어 줘`·`켜 주세요` 같은 요청형으로 끝남 | 700ms 동안 전사가 바뀌지 않으면 연다 |
| 영어 열기 동사 뒤 앱 이름으로 끝남(`Open Safari`, `Open YouTube`) | 700ms 동안 전사가 바뀌지 않으면 연다 |
| 영어 앱 이름 뒤 낱말이 `and`, `then`, `to`, `for`, `so`, `please`, `now`, `instead`이거나 쉼표로 절이 끝남(`app`은 이름의 일부로 보고 다음 낱말로 판정) | 바로 연다(`and` 뒤에 다른 앱 이름이 오면 열지 않는다) |
| 영어 앱 이름 뒤에 그 밖의 낱말(`settings`, `tab`, `history`, `or` 등) | 열지 않는다 |

- **한 번만 실행:** 한 요청이 받아들여져 결과를 가져가기 전까지 최대 한 번만 연다. 최종 전사가 비었거나 음성 인식이 실패해도 두 번째 앱을 미리 열지 않는다. 이미 AI 요청이 진행 중이거나 조작 권한·화면 공유가 꺼져 있으면 실행하지 않는다.
- **민감한 동작 금지:** 결정 타입은 `.openApp` 하나만 표현하며, 입력(typing)·전송(sending)·결제(paying)·삭제(deleting)는 말이 끝나기 전에 절대 시작하지 않는다. 민감한 동작 낱말이 이미 들어 있는 부분 전사도 무시한다.
- **최종 문장 연결과 불일치 복구:** 최종 문장이 도착하면 진행 중인 미리 열기를 취소하지 않고 `ScreenControlCallLoop.receive(.final(text), early:)`로 넘긴다. 루프는 첫 화면을 찍기 전에 미리 열기 결과를 기다린다. 성공하면 `completed`에 `.openApp`을 넣고 직전 화면 기준의 `LastAction`으로 화면이 멈춘 뒤 새 화면을 캡처한다. 그 요청의 모든 단계에 아래 문장을 넣어 어떤 앱을 미리 열었는지 AI에게 항상 알린다.
  > `While the user was still speaking, <App> was opened early after hearing "<partial>". The full request above is what counts. Continue from the current screen, and open another app if the request needs it.`
  최종 문장이 다른 앱이나 다른 일을 요구하면 AI가 실제 화면에서 이어서 처리한다. 미리 열기가 실패했으면 이 문장 대신 실패 이유를 `failure`로 알리고 원래 요청을 그대로 진행한다. 기다리는 동안 새 발화가 끼어들면 기존처럼 `may have partly run` 맥락을 남긴다.
- **언제든 즉시 중지:** `canInterceptStop`은 미리 열기 대기 중이거나 실행 중일 때도 참이다. 앱 열기 구절 뒤가 중지 구문이면 앞선 부분 전사가 없었더라도(`사파리 열어서 멈춰`가 한 번에 들어온 경우 포함) 앱을 열지 않고 즉시 중지하며 같은 발화의 최종 전사도 소비한다. 미리 열기가 이미 시작된 듣기 주기에서도 앱 열기 구절 끝 이후의 말만 떼어 `BridgeCallStopDetector.isStopUtterance`로 판정한다(`사파리 열어서 멈춰`는 즉시 중지, `유튜브 켜서 음악 멈춰 줘`처럼 목적어가 있는 요청은 유지). 음성 중지나 화면·실시간 현황의 중지 단추가 눌리면 대기 작업과 진행 중인 앱 열기를 즉시 취소하고 모델을 부르지 않는다. 이미 기기에 전달된 앱 열기는 되돌릴 수 없다.

### 화면이 멈춘 때

조작이 끝났다는 응답은 화면이 바뀌었다는 뜻이 아니다. 앱 전환과 애니메이션은 그 뒤에 일어난다. 그래서 조작 뒤에는 0.2초 간격으로 앞에 있는 앱과 화면을 확인하고, 아래 두 조건을 모두 만족하는 첫 화면을 모델에 보낸다. 기준값은 `App/ScreenShareCapture.swift`의 `ScreenSettle`에 있다.

- **멈췄다:** 이어서 본 두 화면에서 앞에 있는 앱이 같고, 달라진 칸이 4칸 이하다. 화면을 32×32픽셀 칸으로 나누고, 평균 밝기가 255 기준으로 8 넘게 다른 칸을 달라진 칸으로 센다. 깜빡이는 커서나 상태 막대의 시계는 이 기준에 걸리지 않는다.
- **조작이 반영됐다:** 조작 직전 화면과 비교해 아래 표만큼 바뀌었다.

| 조작 | 반영됐다고 보는 때 | 한도 |
| --- | --- | --- |
| 앱·링크·설정·홈 열기 | 칸의 10% 이상이 다르다. 조작 전에 Mobile Desk가 앞에 있었으면 앞에 있는 앱도 바뀌어야 한다 | 2.5초 |
| 그 밖의 조작 | 5칸 이상이 다르다. 앞에 있는 앱이 바뀌었으면 윗줄의 10%와 2.5초를 쓴다 | 1초 |
| 앱이 바뀌어 보내지 않은 조작 | 그 조작을 고른 화면과 비교해 첫 줄과 같이 판단한다 | 2.5초 |
| `wait`만 실행 | 따지지 않고 멈췄는지만 본다. 앞선 조작이 있으면 그 조작의 기준을 쓴다 | 1초 |

앱이 바뀐 뒤에는 늘 10%를 요구한다. 앞에 있는 앱의 번호가 화면보다 먼저 바뀔 수 있어, 멈춰 있는 옛 화면을 새 앱의 화면으로 보내지 않기 위해서다.

화면이 바뀌지 않으면 조작이 끝난 때부터 한도만큼 기다린 뒤 이어 간다. 확인 간격 때문에 실제로는 한도보다 0.2초쯤 더 걸릴 수 있다. 동영상처럼 계속 움직이는 화면은 확인을 시작한 뒤 한도가 지난 첫 확인에서 멈추고, 그 화면을 보내면서 모델에 `The screen was still moving when this was captured.`를 함께 알린다. 통화의 첫 화면은 기다리지 않는다.

**앱이 바뀐 뒤의 탭:** 화면마다 그때 앞에 있던 앱을 함께 적어 둔다. `tap`, `long_press`, `swipe`, `drag`는 보내기 직전에 앞에 있는 앱을 다시 확인하고, 그 좌표를 고른 화면의 앱과 다르면 그 조작과 뒤의 명령을 보내지 않는다. 사용자에게 묻거나 통화를 멈추지 않고, 이유를 모델에 알리며 새 화면으로 바로 이어 간다.

앞에 있는 앱은 기기 조작 연결로 프로세스 번호를 물어 안다([기기 제어 계약](DeviceControlSpec.md)). 답이 없거나 아직 연결되지 않았으면 Mobile Desk가 앞에 있는지만 비교한다. 이때는 다른 앱끼리 바뀐 것을 알아내지 못하며 조작은 그대로 보낸다.

### 명령과 제공자 교체

예를 들어 첫 응답이 아래와 같으면 설정을 연 뒤 다음 화면을 관찰한다.

```json
{"commands":[{"type":"goal","text":"Wi-Fi 확인"},{"type":"open_setting","name":"wifi"}]}
```

| type | 필드와 의미 |
| --- | --- |
| tap | x, y는 왼쪽 위 기준 0~1 |
| long_press | x, y, duration_ms |
| swipe 또는 drag | from_x, from_y, to_x, to_y, duration_ms |
| wait | milliseconds |
| type 또는 type_text | text, field를 ControlStep.typeText로 변환 |
| key | name. 대소문자를 구분하지 않으며 SkydiveCommandAdapter.keyStep으로 변환한다. home은 ControlStep.home, return은 enter가 된다 |
| open_app | app_name |
| open_setting | name은 ControlSettingsScreen의 값 |
| open_url | url은 HTTPS, receiver_name은 수신 앱 |
| goal | text는 민감 정보를 뺀 짧은 목표 |
| ask | text로 질문하고 묶음을 끝냄 |
| answer | text로 마지막 답변을 하고 묶음을 끝냄 |
| remember, remember_auto | 선택 topic과 content를 저장한다 |
| recall | query로 저장한 기억을 찾는다 |

마지막 두 줄의 명령은 `App/CallAction.swift`의 동작 목록에서 나온다. 목록에 동작을 더하면 이 모드에서도 같은 이름과 값으로 쓸 수 있다. remember와 recall은 결과를 기다리므로 묶음을 끝낸다. 결과는 다음 요청의 `Action results`에 상태(succeeded, failed, running)와 함께 들어간다. 그 앞이나 뒤에 온 answer와 fail은 말하지 않고, 결과를 본 모델이 다시 답한다. remember_auto는 goal처럼 처리하며 요청을 늘리지 않는다. 동작을 실행하는 중에 새 발화가 오면 동작은 끝까지 하고, 결과를 다음 요청에 알린다. 글 필드에 `[[mobiledesk:` 표식이 들어 있으면 말하거나 입력하지 않고 malformed로 처리한다.

외부 제공자가 직접 명령을 실행하지 않는다. 모든 구현은 같은 Swift 계약을 따른다.

```swift
enum ScreenControlEvent: Sendable, Equatable {
    case command(ScreenControlCommand)
    case completed(ContinuousClock.Instant)
}

protocol ScreenControlModelClient: Sendable {
    func turn(_ input: ScreenControlTurn) async throws -> AsyncThrowingStream<ScreenControlEvent, any Error>
}
```

Claude 어댑터는 instructions를 system에, 발화와 단계 요약 및 이미지 바이트를 Messages의 텍스트와 base64 이미지 블록에 넣는다. Gemini 어댑터는 systemInstruction과 contents의 text, inlineData로 변환한다. 온디바이스 어댑터는 동일한 화면 바이트와 텍스트를 로컬 비전 모델에 전달한다. 각 구현은 인증과 전송을 분리하고 받은 글 조각을 ScreenControlCommand.Arrivals의 append에 넣어 완성된 명령을 command로 넘긴다. 응답이 정상으로 끝나면 전체 글을 finish에 넣어 남은 명령을 넘긴 뒤 completed로 마친다. 조각을 주지 않는 제공자는 finish만 쓴다. 잘못된 명령은 그 앞까지의 명령 뒤에 malformed 하나로 넘긴다. 본문 전에 아는 오류는 turn이 던지고, 읽는 중의 오류는 스트림이 던진다. 소비자가 읽기를 그만두면 요청을 취소한다. 취소를 전파하고 인증·한도·잘못된 응답 오류를 ScreenControlError로 통일한다. 루프, 화면 콜백, 동의 절차, 발화와 활동 처리는 그대로 사용한다. 제공자 변경은 사용자가 선택할 때만 한다.
