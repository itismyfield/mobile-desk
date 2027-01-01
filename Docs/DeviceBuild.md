# Mobile Desk 사설 기기 빌드

승인된 iPhone·iPad에서만 쓰는 사설 기기 빌드다. 시뮬레이터 CI는 기존 `project.yml`과 `MobileDesk.xcodeproj`를 그대로 사용한다. 기기 프로젝트는 통합 VPN 확장(`MobileDeskRoute.appex`)을 포함한다. 앱에서 `Tailscale 로그인`·`VPN 시작`을 누르거나 이미 저장된 VPN 구성이 있는 상태에서 화면 공유 통화의 기기 제어를 시작하면, 다른 VPN이 켜져 있어도 막지 않고 시작하며 iOS가 Mobile Desk VPN으로 전환한다. 통화가 끝나도 Mobile Desk VPN은 켜진 채 남고, 앱에서 `VPN 중지`를 눌러도 원래 `요청 시 연결` VPN이 저절로 돌아오지 않는다(설정 › VPN 또는 원래 VPN 앱에서 직접 복귀). 자세한 동작과 확인 범위는 [네트워크 설계](Network.md)를 따른다.

## 1. 소스와 의존성 확인

저장소 루트에서 실행한다. Mac에 Xcode와 iPhoneOS SDK, XcodeGen, Python 3, Rust와 `aarch64-apple-ios` 대상, `Route/Engine/go.mod`에 맞는 Go와 모듈 캐시를 준비한다.

```sh
python3 -B Tools/test_device_packaging.py
python3 -B Tools/prepare_device_deps.py --dry-run
python3 -B Tools/prepare_device_deps.py --route-only
```

기본값은 `GOPROXY=off`다. 캐시가 별도 위치에 있으면 `--gomodcache "$GOMODCACHE"`를 추가한다. 캐시가 부족하면 중단하고 로컬 캐시를 보충한다. `--allow-network`는 Go 다운로드 설정을 상속하므로 오프라인 작업에서는 사용하지 않는다.

실제 WebRTC 통화가 필요하면 마지막 명령 대신 다음을 실행한다. 승인된 로컬 `WebRTC.xcframework`의 경로를 `WEBRTC_PATH`에 지정한다.

```sh
python3 -B Tools/prepare_device_deps.py --webrtc-path "$WEBRTC_PATH"
```

기기 조작과 등록은 기본으로 꺼져 있다. 본인이 관리하는 iOS 27 이상 기기에서 쓰려면 위 명령에 `--control-features verified-device`를 더한다. 이 옵션 없이 빌드한 앱은 화면을 공유해도 조작과 등록을 거절한다.

```sh
python3 -B Tools/prepare_device_deps.py --webrtc-path "$WEBRTC_PATH" --control-features verified-device
```

도구는 `build/DeviceDeps`에 확장용 `RouteLab.a`와 브리징 헤더 `RouteLab.h`를 놓는다. WebRTC는 Info.plist의 iOS 기기용 arm64 선언과 슬라이스 파일을 확인한 뒤 복사한다. 앱 전용 `Linkage.yml`이 링크와 동적 프레임워크 임베드를 설정한다. 경로를 생략하면 이전 복사본이 있어도 스텁으로 전환된다. 모드 변경 후에는 프로젝트를 다시 생성한다. `--output-dir`을 바꿔 별도로 검증했다면 프로젝트 생성 전 기본 위치에 다시 준비한다.

## 2. 사설 서명과 프로젝트 생성

같은 팀의 앱 ID 네 개(앱, `.route` 패킷 터널 확장, `.widgets` 위젯 확장, `.share` 공유 확장)와 해당 인증서·프로비저닝 프로파일을 Mac에 준비한다. App Group `group.<앱 ID>`를 등록하고 앱, 패킷 터널, 위젯, 공유 확장에 연결한다. 그룹이 없으면 공유하기와 현황 위젯이 동작하지 않는다. 앱과 패킷 터널 확장은 Network Extensions의 Packet Tunnel 권한이 필요하다. 저장소 밖의 비공개 셸에서 `MOBILE_DESK_SIGNING_TEAM`과 `MOBILE_DESK_APP_ID`를 설정한다. 아래 명령은 확장 ID에 `.route`와 `.widgets`를 붙이고 네 타깃에 빌드 설정을 전달한다. 공유 확장의 `.share`는 프로젝트가 붙인다. 명세의 예시 ID는 그대로 둔다.

```sh
: "${MOBILE_DESK_SIGNING_TEAM:?}" "${MOBILE_DESK_APP_ID:?}"
xcodegen --spec Tools/device_project.yml --project Tools
build_device() {
  xcodebuild -project Tools/MobileDeskDevice.xcodeproj -scheme MobileDesk \
    -destination 'generic/platform=iOS' \
    MOBILE_DESK_SIGNING_TEAM="$MOBILE_DESK_SIGNING_TEAM" \
    MOBILE_DESK_APP_ID="$MOBILE_DESK_APP_ID" \
    MOBILE_DESK_ROUTE_ID="$MOBILE_DESK_APP_ID.route" \
    MOBILE_DESK_WIDGETS_ID="$MOBILE_DESK_APP_ID.widgets" "$@"
}
build_device -configuration Debug -derivedDataPath build/DeviceDerived build
```

### 통화 없이 목표 표시(선택)

통화하지 않을 때 Mac이 기기를 조작하는 동안 잠금 화면과 다이나믹 아일랜드에 목표를 띄운다. 푸시 키가 없으면 소리 없는 알림으로 보여 준다.

1. Apple Developer에서 앱 ID에 Push Notifications를 켜고 프로비저닝 프로파일을 다시 받는다. 빌드 설정 `MOBILE_DESK_APS_ENVIRONMENT`의 기본값은 `development`다.
2. APNs 키(`.p8`)를 만들고 저장소 밖에 설정 파일을 둔다. 개발용으로 서명한 앱은 `sandbox`, 배포용은 `production`을 쓴다. 키 파일을 디스크에 두지 않으려면 `key_path` 대신 키를 출력하는 명령을 `key_command`에 배열로 적는다.

```json
{
  "key_path": "AuthKey.p8",
  "key_id": "KEY1234567",
  "team_id": "TEAM123456",
  "environment": "sandbox"
}
```

3. 목표를 맡는 프로세스를 켜 두고 목표를 보낸다. 키는 시작할 때 한 번만 읽어 메모리에 둔다.

```sh
control-ctl --proxy-addr "$PROXY_ADDR" --goal-sock "$GOAL_SOCK" --apns-config "$APNS_CONFIG" goal-daemon
control-ctl --goal-sock "$GOAL_SOCK" goal --set "내일 날씨 확인"
control-ctl --goal-sock "$GOAL_SOCK" goal --clear
```

여러 동작을 한 번에 보낼 때는 `batch --goal`을 쓴다. 목표를 보내지 못해도 조작은 기다리지 않고 진행한다. 자세한 동작은 [네트워크 안내](Network.md)에 있다.

## 3. 설치와 회귀 확인

개발자 모드를 켠 등록 기기를 연결하고 로컬 `DEVICE` 변수로 선택한다. 설치 전 앱에 확장이 들어 있는지 확인한다.

```sh
APP=build/DeviceDerived/Build/Products/Debug-iphoneos/MobileDesk.app
test -d "$APP/PlugIns/MobileDeskRoute.appex" &&
  test -d "$APP/PlugIns/MobileDeskWidgets.appex" &&
  test -d "$APP/PlugIns/MobileDeskShare.appex" &&
  xcrun devicectl device install app --device "$DEVICE" "$APP"
```

앱을 열고 마이크와 음성 인식 권한을 확인한다. 일반 받아쓰기에서 기존 초안에 말을 추가한 뒤 중지하고 마지막 단어와 교정 결과가 유지되는지 확인한다. 다시 시작했을 때 이전 결과가 끼어들거나 자동 전송되지 않아야 한다.

## 4. 승인된 사설 OTA

같은 셸에서 배포용 프로파일과 저장소 밖의 `EXPORT_OPTIONS` plist를 사용한다. 업데이트 시 네 타깃의 `CURRENT_PROJECT_VERSION`을 함께 올린다.

```sh
build_device -configuration Release -archivePath build/MobileDesk.xcarchive \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER:?}" archive
xcodebuild -exportArchive -archivePath build/MobileDesk.xcarchive \
  -exportOptionsPlist "${EXPORT_OPTIONS:?}" -exportPath build/DeviceExport
```

허가된 기기에만 사설 MDM 또는 접근이 제한된 HTTPS 설치 매니페스트로 IPA를 배포한다. 매니페스트의 앱 ID와 버전이 아카이브와 일치하는지, 기존 설치 위에 업데이트되는지 확인한다. 이 도구는 업로드하지 않는다.

**공개 저장소에 푸시 금지** — 실제 서명·번들·기기 식별자, 개인 연락처와 호스트, 키·토큰·인증서·프로파일, 사설 설정 및 로그, 생성한 프로젝트와 `build/` 전체, Go 캐시, WebRTC 바이너리, 아카이브·IPA·OTA 매니페스트.
