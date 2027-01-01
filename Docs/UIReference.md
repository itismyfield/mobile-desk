# 화면 설계 기준

## 원칙

- 공개된 화면 동작과 이 저장소의 명세만 보고 새로 구현한다. 다른 제품의 소스 코드, 문구, 로고, 사진, 영상은 가져오지 않는다.
- 시트, 메뉴, 스위치, Liquid Glass 버튼처럼 iOS가 제공하는 컨트롤은 다시 만들지 않고 SwiftUI 기본 컨트롤을 쓴다.
- [Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/)를 따른다. 움직임은 `App/AppMotion.swift`, 진동은 `App/AppHaptics.swift`를 쓴다.
- 사람이 누른 동작의 결과는 `AppHaptics`의 `finished`나 `reporting`으로 한 번만 알린다. 받아들여지면 성공, 실패하면 오류 진동이다. 누른 사람이 취소했거나 자동 재시도, 다시 연결, 뒤에서 온 소식이면 진동하지 않는다.
- 화면 문구는 한국어와 영어를 함께 넣는다.
- iPhone과 iPad, 라이트와 다크, 큰 글자(Dynamic Type), 동작 줄이기(Reduce Motion)에서 확인한다.
- 되돌리기가 있는 동안에는 되돌릴 수 없는 동작을 실행하지 않는다.

## 움직임 기준 (`AppMotion`)

모든 화면 전환과 상태 변화는 인라인 `.spring`·`.easeOut`·`.timingCurve` 대신 `App/AppMotion.swift`의 이름 붙은 의도 토큰만 쓴다.

- `AppMotion.appear`: 빠르게 들어와 거의 튀지 않고 안착한다.
- `AppMotion.dismiss`: 느리게 출발해 화면 밖으로 가속하며(`ease-in`), `appear`보다 짧다.
- `AppMotion.morph`: 자리·크기·상태 변화에 쓰는 무반동 임계 감쇠(`dampingFraction: 1.0`)다.
- `AppMotion.press`: 누름 반응용 짧은 스프링(`response ~0.18`)이다.
- `AppMotion.celebrate`: 완료·확정 핵심 순간에만 쓰는 약한 반동(`dampingFraction ~0.72`)이다.
- `AppMotion.release(initialVelocity:)`: 손을 뗀 뒤 속도를 이어받아 어색하게 멈추지 않게 한다.
- **등속(`.linear`) 예외는 3가지만 허용한다**: (1) 되돌리기 링 카운트다운·전송량 같은 실제 시간·비율 진행(`AppMotion.linearProgress`), (2) 스피너·빛결 같은 무한 반복(`AppMotion.infiniteLoop`), (3) 손가락 추적 드래그(애니메이션 없이 손가락 거리→카드 거리 수식 매핑만 사용).
- **동작 줄이기(`accessibilityReduceMotion`)**: 이동·확대 대신 짧은 페이드(`AppMotion.reducedFade`)로 바꾼다.

## 일반 UX 원칙

1. 누르면 바로 반응한다 (0.1초 안 눌림 표시, 오래 걸리면 결과 전 짧은 확인 답).
2. 보고 있는 화면은 저절로 움직이지 않는다 (막대·소식·키보드에 밀리지 않음, 위를 읽는 중이면 아래로 끌어내리지 않음).
3. 묻지 말고 되돌리게 한다 (확인 창 대신 되돌리기).
4. 같은 손짓은 같은 뜻이다 (제스처 의미 전환 시 묶음 분리 + 비차단 힌트 강조·가벼운 햅틱).
5. 쓴 것은 잃지 않는다 (작성·받아쓰기·미전송 초안은 앱 전환 후에도 유지).
6. 한 화면에 가장 중요한 행동은 하나다 (나머지는 옅게).
7. 비어 있음·불러오는 중·실패·오래된 내용을 구분한다 (실패 시 이유와 다음 행동 표시).
8. 한 손으로 흘끗 봐도 된다 (자주 쓰는 동작은 아래쪽, 터치 영역 44pt 이상, 색만으로 뜻 전달 금지).
