# Taildrop 파일 받기

## 지금 되는 것과 남은 것

- VPN이 켜져 있으면 확장(`MobileDeskRoute`)이 Taildrop 파일을 공유 App Group 컨테이너(`Taildrop/`)에 받아 저장하고 알림을 띄운다. 기본값은 켜짐이다.
- VPN이 켜져 있는 상태에서 설정의 Tailscale 화면을 열면 공유 컨테이너의 받은 파일이 앱의 `Documents/Taildrop/`로 옮겨진다. 이미 옮겨진 파일은 VPN이 꺼져 있어도 앱 안에서 바로 열어 보거나(QuickLook) 공유·파일에 저장·삭제할 수 있고, 파일 앱의 **Mobile Desk › Taildrop**에서도 열 수 있다.
- 실제 iPad에서 300MB 파일 하나를 끝까지 받았고, 그동안 확장 메모리는 최고 약 20MB였다. 1GB 실기 전송과 iPhone에서는 아직 시험하지 않았다. Mac에서 가짜 제어 서버에 붙인 두 노드가 WireGuard로 파일을 주고받는 시험(`TestTaildropBetweenNodes`)까지 통과했다.

## 구조

| 위치 | 하는 일 |
| --- | --- |
| `tailscale.com/feature/taildrop` | PeerAPI `/v0/put/`, 보낸 기기 권한 확인, 블록 해시로 이어받기. 원본 그대로 쓴다. |
| `Route/Engine/taildrop` | 위 모듈의 `FileOps` 구현. 이름 검사, `.part` 저장, 번호 붙이기, 목록, 켜기·끄기. |
| `Route/Engine/cmd/archive` | 설정 저장(`taildrop.enabled.v1`, 키체인), 보낸 기기 이름 찾기, Swift 콜백. |
| `Route/Extension/TaildropStaging.swift` | 저장 위치를 고른다. App Group이 있으면 공유 컨테이너, 없으면 확장 샌드박스. |
| `TaildropInbox` (`App/TunnelIPC.swift`) | 공유 컨테이너의 파일을 앱의 `Documents/Taildrop/`로 옮긴다. |

보낼 수 있는 기기는 원본 규칙을 따른다. 같은 계정의 태그 없는 기기, 또는 tailnet 정책에서 `file-send` 권한을 받은 기기다. tailnet 관리자가 파일 공유를 꺼 두면 앱 설정과 관계없이 거절된다.

### iOS의 PeerAPI 포트

`ts_macext` 없이 빌드한 엔진은 PeerAPI 리스너를 Tailscale 주소에 바로 묶는다. iOS는 터널 주소를 나중에 붙이므로 첫 시도가 실패할 수 있고, 네트워크 설정이 바뀌지 않으면 다시 시도하지 않는다. `peerapi_darwin.go`는 원본의 `initListenConfig` 훅을 `go:linkname`으로 채워 포트를 `lo0`에만 예약한다. 실제 연결은 netstack이 터널 안에서 받으며 Wi-Fi나 셀룰러 쪽에는 포트가 열리지 않는다. Tailscale 버전을 올릴 때 이 훅이 남아 있는지 확인한다.

## 저장과 중단된 전송

```text
Taildrop/
  partial/<파일 이름>.<보낸 노드 ID>.part
  files/<파일 이름>
  index.json
```

- 받는 동안 `partial/`에 쓰고, 끝나면 `files/`로 이름을 한 번에 바꾼다. 받다 만 파일은 목록과 알림에 나오지 않는다.
- 끊긴 전송은 보낸 기기가 다시 보낼 때 64KiB 블록 해시를 비교해 맞는 곳부터 잇는다.
- 다시 보내지 않은 `.part`는 1시간 뒤 지운다. 확장이 시작할 때도 1시간이 지난 것을 지운다. 받는 중인 파일은 지우지 않는다.
- 같은 이름이 있으면 `photo (1).jpg`처럼 번호를 붙인다. 앱의 `Documents/Taildrop/`로 옮길 때도 같다.
- 경로 구분자(`/`, `\`), `..`, NUL과 제어 문자가 든 이름은 거절한다. 원본 모듈은 `: * " < > |`가 든 이름과 `.partial`, `.deleted`로 끝나는 이름도 거절한다. 파일 크기와 종류는 제한하지 않는다. 남은 저장 공간이 한계다.
- 받기를 끄면 새 전송은 403으로 거절하고 진행 중인 전송은 멈춘다. 이미 받은 파일은 남는다.

## 메모리

확장의 한도는 50MB다. 파일 내용은 `io.Copy`의 32KiB 버퍼를 거쳐 바로 디스크로 간다. 이어받기 해시는 64KiB씩 읽는다. 256MiB 전송 시험은 복사 버퍼가 32KiB를 넘거나 Go 힙이 8MiB 넘게 늘면 실패한다. 엔진의 기존 제한(`SetMemoryLimit` 35MiB, `SetGCPercent` 25)도 그대로 적용된다.

실제 iPad에서 300MB 파일을 받을 때 확장 최고 메모리는 약 20MB였고, 1GB 전송은 실기기에서 추가로 확인한다.

## 앱을 열지 않고 파일 앱에 보이게 하려면

| 방법 | 앱을 열지 않아도 보이나 | 판단 |
| --- | --- | --- |
| 앱의 `Documents/Taildrop/` + 파일 공유 키 | 아니요. 앱의 Tailscale 화면을 열 때 옮긴다. | 이번 구현. |
| App Group 컨테이너만 사용 | 아니요. 파일 앱은 App Group 컨테이너를 보여 주지 않는다. | 앱과 확장이 파일을 넘기는 통로로만 쓴다. |
| 사용자가 고른 폴더의 북마크 | 될 수도 있다. 앱에서 만든 북마크를 패킷 터널 확장이 풀어 쓸 수 있다는 iOS 공식 근거를 찾지 못했다. | 기기 시험 전에는 채택하지 않는다. |
| File Provider 확장 | 예. 확장이 App Group의 파일 목록을 파일 앱에 별도 위치로 내준다. | 앱을 열지 않는 방식이 필요하면 이 길을 쓴다. App ID와 타깃이 하나씩 늘어난다. |

북마크에 대한 Apple 답변은 엇갈린다. [앱 범위 북마크는 만든 앱에서만 유효하다는 답변](https://developer.apple.com/forums/thread/66259)과 [iOS에서는 일반 북마크를 쓰라는 답변](https://developer.apple.com/forums/thread/797469)이 있다. 파일 앱에 `Documents`를 보이는 조건은 [File Provider 문서](https://developer.apple.com/documentation/fileprovider)를 따른다.

## Apple Developer 등록 목록

그룹 ID는 코드가 `group.<앱 번들 ID>`로 만든다. 다른 이름으로 등록하면 찾지 못한다. 앱, 위젯, 공유 확장은 이 그룹을 이미 쓴다. 받은 파일을 앱으로 옮기려면 패킷 터널 확장(`.route`)도 같은 그룹에 넣는다.

| 빌드 | App Group | App Groups를 켤 App ID |
| --- | --- | --- |
| 배포 | `group.org.example.MobileDesk` | `org.example.MobileDesk`, `org.example.MobileDesk.route` |
| 시험 | `group.org.example.MobileDesk.probe` | `org.example.MobileDesk.probe`, `org.example.MobileDesk.probe.route` |

1. Identifiers › App Groups에서 그룹 두 개를 등록한다.
2. App ID 네 개에서 App Groups를 켜고 같은 줄의 그룹만 연결한다. 기존 Network Extensions 권한은 그대로 둔다.
3. 네 App ID의 프로비저닝 프로파일을 다시 만들어 내려받는다.
4. `Tools/device_project.yml`의 `MobileDesk`와 `MobileDeskRoute` 권한에 `com.apple.security.application-groups: ["$(MOBILE_DESK_APP_GROUP)"]`가 들어 있고, `MobileDesk`의 `info.properties`에 `UIFileSharingEnabled: true`와 `LSSupportsOpeningDocumentsInPlace: true`가 켜져 있다.
5. 기기에서 확인한다. 다른 기기에서 파일을 보내고, 알림을 받고, Tailscale 화면에서 바로 열거나 공유하고, 파일 앱의 Mobile Desk › Taildrop에서도 연다.

App Group을 등록하기 전 빌드로 받은 파일은 확장이 다음에 시작할 때 공유 컨테이너로 옮겨진다. `UIFileSharingEnabled`와 `LSSupportsOpeningDocumentsInPlace`는 앱의 `Documents` 전체를 파일 앱에 보인다. 지금 앱은 `Documents`를 다른 용도로 쓰지 않는다.
