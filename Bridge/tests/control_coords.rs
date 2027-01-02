use mobile_call_bridge::control::batch::{
    ADAPTIVE_POLL_INTERVALS_MS, APP_SWITCHER_END_HOLD_MS, ActionChannel, BatchAction, BatchError,
    BatchInput, BatchSpec, COMMAND_USAGE, MAX_HOLD_MS, MAX_WAIT_MS, ScreenElement, ScreenSnapshot,
    TapTextCandidate, adaptive_poll_interval_ms, execute_batch, execute_batch_with_options,
    is_retriable_presend_error, normalize_open_url, parse_screen_output, parse_screenshot_output,
    resolve_tap_text,
};
use mobile_call_bridge::control::coords::{DisplayMetrics, parse_display_info};
use mobile_call_bridge::control::device::{
    INNER_UNAVAILABLE_GUIDANCE, LiveDeviceSession, build_launch_no_activate_options,
    build_launch_url_input, run_screen_command, select_touch_surface, snapshot_of,
    split_command_line,
};
use mobile_call_bridge::control::hold_client::HoldSession;
use mobile_desk_control::input::Panel;
use mobile_desk_control::screen_text::{Element, Screen};
use plist::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[path = "support/phone.rs"]
mod phone;
use phone::{FakePhone, Op, Read, V, button, element, screen};

fn display_plist(
    native_size: [u16; 2],
    native_orientation: &str,
    current_orientation: &str,
    scale_factor: f64,
) -> Value {
    plist::to_value(&json!({
        "displays": [{
            "primary": true,
            "active": true,
            "external": false,
            "displayId": 1,
            "uniqueId": "internal",
            "nativeSize": native_size,
            "nativeOrientation": native_orientation,
            "currentOrientation": current_orientation,
            "scaleFactor": scale_factor,
        }]
    }))
    .unwrap()
}

#[test]
fn ipad_pro_13_all_four_orientations_map_accurately() {
    let cases = [
        ("rot0", 270u16, (2752u16, 2064u16), (1376.0, 1032.0)),
        ("rot90", 0u16, (2064u16, 2752u16), (1032.0, 1376.0)),
        ("rot180", 90u16, (2752u16, 2064u16), (1376.0, 1032.0)),
        ("rot270", 180u16, (2064u16, 2752u16), (1032.0, 1376.0)),
    ];
    for (current, expected_rot, expected_px, expected_pts) in cases {
        let metrics =
            parse_display_info(&display_plist([2752, 2064], "rot270", current, 2.0)).unwrap();
        assert_eq!(
            metrics.panel,
            Panel {
                width: 2752,
                height: 2064,
                rotation: expected_rot,
            }
        );
        assert_eq!(metrics.displayed_pixels().unwrap(), expected_px);
        assert_eq!(metrics.displayed_points().unwrap(), expected_pts);

        let (w, h) = expected_pts;
        let sample_x = w * 0.25;
        let sample_y = h * 0.75;
        let mapped = metrics.map_display_point(sample_x, sample_y).unwrap();
        let expected = metrics.panel.point(0.25, 0.75).unwrap();
        assert_eq!(mapped, expected);
        assert_eq!(
            metrics.map_display_point(w / 2.0, h / 2.0).unwrap(),
            (32768, 32768)
        );
    }
}

#[test]
fn portrait_native_ipad_all_four_orientations_map_accurately() {
    let cases = [
        ("rot0", 0u16, (1032.0, 1376.0), (16384u16, 49151u16)),
        ("rot90", 90u16, (1376.0, 1032.0), (49151u16, 49151u16)),
        ("rot180", 180u16, (1032.0, 1376.0), (49151u16, 16384u16)),
        ("rot270", 270u16, (1376.0, 1032.0), (16384u16, 16384u16)),
    ];
    for (current, expected_rot, expected_pts, expected_hid) in cases {
        let metrics =
            parse_display_info(&display_plist([2064, 2752], "rot0", current, 2.0)).unwrap();
        assert_eq!(metrics.panel.rotation, expected_rot);
        assert_eq!(metrics.displayed_points().unwrap(), expected_pts);
        let (w, h) = expected_pts;
        assert_eq!(
            metrics.map_display_point(w * 0.25, h * 0.75).unwrap(),
            expected_hid
        );
        assert_eq!(
            metrics.map_display_point(w * 0.25, h * 0.75).unwrap(),
            metrics.panel.point(0.25, 0.75).unwrap()
        );
    }
}

#[test]
fn iphone_portrait_and_landscape_all_four_orientations_map_accurately() {
    let cases = [
        ("rot0", 0u16, (402.0, 874.0)),
        ("rot90", 90u16, (874.0, 402.0)),
        ("rot180", 180u16, (402.0, 874.0)),
        ("rot270", 270u16, (874.0, 402.0)),
    ];
    for (current, expected_rot, expected_pts) in cases {
        let metrics =
            parse_display_info(&display_plist([1206, 2622], "rot0", current, 3.0)).unwrap();
        assert_eq!(metrics.panel.rotation, expected_rot);
        assert_eq!(metrics.displayed_points().unwrap(), expected_pts);
        let (w, h) = expected_pts;
        for (fx, fy) in [(0.0, 0.0), (1.0, 1.0), (0.2, 0.7), (0.8, 0.3)] {
            assert_eq!(
                metrics.map_display_point(w * fx, h * fy).unwrap(),
                metrics.panel.point(fx, fy).unwrap()
            );
        }
    }
}

#[test]
fn rejects_missing_scale_factor_and_out_of_bounds_points() {
    let missing_scale = plist::to_value(&json!({
        "displays": [{
            "primary": true,
            "nativeSize": [1206, 2622],
            "nativeOrientation": "rot0",
            "currentOrientation": "rot0"
        }]
    }))
    .unwrap();
    assert!(parse_display_info(&missing_scale).is_err());

    let metrics = parse_display_info(&display_plist([2752, 2064], "rot270", "rot0", 2.0)).unwrap();
    assert!(metrics.map_display_point(-1.0, 100.0).is_err());
    assert!(metrics.map_display_point(1377.0, 100.0).is_err());
    assert!(metrics.map_display_point(100.0, 1033.0).is_err());
    assert!(metrics.map_display_point(f64::NAN, 100.0).is_err());
    assert!(metrics.map_normalized(1.1, 0.5).is_err());
}

#[test]
fn open_url_upgrades_http_and_rejects_other_schemes() {
    assert_eq!(
        normalize_open_url("https://example.org/a").unwrap(),
        "https://example.org/a"
    );
    assert_eq!(
        normalize_open_url("http://example.org/path?q=1").unwrap(),
        "https://example.org/path?q=1"
    );
    for url in ["app-settings:", "App-Prefs:root=WIFI"] {
        assert_eq!(normalize_open_url(url).unwrap(), url);
        let input = build_launch_url_input("com.apple.Preferences", url).unwrap();
        let input = serde_json::to_value(Value::Dictionary(input)).unwrap();
        assert_eq!(input["options"]["payloadURL"]["relative"], url);
    }
    assert!(normalize_open_url("file:///etc/passwd").is_err());
    assert!(normalize_open_url("javascript:alert(1)").is_err());
}

#[tokio::test]
async fn open_setting_matches_the_shared_fixture() {
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/settings_screens.json")).unwrap();
    let receiver = fixture["receiver_bundle_id"].as_str().unwrap();
    let screens = fixture["screens"].as_array().unwrap();
    assert_eq!(screens.len(), 20);
    let display = parse_display_info(&display_plist([1000, 2000], "rot0", "rot0", 2.0)).unwrap();
    let batch = |action: serde_json::Value| {
        serde_json::from_value::<BatchInput>(json!([action]))
            .unwrap()
            .into_actions()
    };
    for screen in screens {
        let url = screen["url"].as_str().unwrap();
        let mut driver = FakePhone::unreadable(display.clone());
        let actions = batch(json!({"op": "open_setting", "name": screen["name"]}));
        assert_eq!(execute_batch(&mut driver, &actions).await.unwrap(), 1);
        assert_eq!(
            driver.state().ops,
            [
                Op::Open(receiver.to_owned(), Some(url.to_owned())),
                Op::RefreshDisplay,
            ]
        );
        let input = build_launch_url_input(receiver, url).unwrap();
        let input = serde_json::to_value(Value::Dictionary(input)).unwrap();
        assert_eq!(input["options"]["payloadURL"]["relative"], url);
        assert!(build_launch_url_input("com.example.Other", url).is_err());
    }
    for name in fixture["rejected_names"].as_array().unwrap() {
        let mut driver = FakePhone::unreadable(display.clone());
        let actions = batch(json!({"op": "open_setting", "name": name}));
        let message = execute_batch(&mut driver, &actions)
            .await
            .unwrap_err()
            .to_string();
        for screen in screens {
            assert!(
                message.contains(screen["name"].as_str().unwrap()),
                "{message}"
            );
        }
        assert!(driver.state().ops.is_empty());
    }
    for url in fixture["rejected_urls"].as_array().unwrap() {
        let mut driver = FakePhone::unreadable(display.clone());
        let actions = batch(json!({"op": "open", "bundle_id": receiver, "url": url}));
        assert!(execute_batch(&mut driver, &actions).await.is_err());
        assert!(driver.state().ops.is_empty());
    }
    assert!(
        serde_json::from_value::<BatchInput>(
            json!([{"op": "open_setting", "name": "wifi", "url": "prefs:root=WIFI"}])
        )
        .is_err()
    );
}

#[tokio::test]
async fn single_session_batch_executes_all_actions_and_refreshes_orientation_after_open() {
    let portrait = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let landscape = parse_display_info(&display_plist([1206, 2622], "rot0", "rot90", 3.0)).unwrap();
    let mut driver = FakePhone::unreadable(portrait);
    driver.state().next_display = Some(landscape.clone());

    let batch_json = json!({
        "actions": [
            { "op": "open", "bundle_id": "com.apple.mobilesafari", "url": "http://example.org" },
            { "op": "tap", "x": 874.0, "y": 201.0, "hold_ms": 9999 },
            { "op": "swipe", "from_x": 0.5, "from_y": 0.8, "to_x": 0.5, "to_y": 0.2, "duration_ms": 64, "normalized": true },
            { "op": "type", "text": "Hi 안녕" },
            { "op": "paste", "text": "테스트" },
            { "op": "key", "name": "enter" },
            { "op": "wait", "ms": 20000 }
        ]
    });
    let input: BatchInput = serde_json::from_value(batch_json).unwrap();
    let actions = input.into_actions();
    let executed = execute_batch(&mut driver, &actions).await.unwrap();
    assert_eq!(executed, 7);

    assert_eq!(
        driver.state().ops[0],
        Op::Open(
            "com.apple.mobilesafari".into(),
            Some("https://example.org".into())
        )
    );
    assert_eq!(driver.state().ops[1], Op::RefreshDisplay);
    let expected_tap = landscape.map_display_point(874.0, 201.0).unwrap();
    assert_eq!(driver.state().ops[2], Op::Touch(expected_tap, true));
    assert_eq!(driver.state().ops[3], Op::Sleep(MAX_HOLD_MS));
    assert_eq!(driver.state().ops[4], Op::Touch(expected_tap, false));
    assert!(
        driver
            .state()
            .ops
            .contains(&Op::Pasteboard("Hi 안녕".into()))
    );
    assert!(
        driver
            .state()
            .ops
            .contains(&Op::Pasteboard("테스트".into()))
    );
    assert!(driver.state().ops.contains(&Op::Key(COMMAND_USAGE, true)));
    assert!(driver.state().ops.contains(&Op::Key(0x19, true)));
    assert!(driver.state().ops.contains(&Op::Key(0x28, true)));
    assert_eq!(driver.state().ops.last(), Some(&Op::Sleep(MAX_WAIT_MS)));
}

#[tokio::test]
async fn upfront_validation_prevents_partial_execution_and_mid_swipe_error_releases_touch() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut driver = FakePhone::unreadable(display.clone());
    let bad_batch = vec![
        BatchAction::Tap {
            x: 100.0,
            y: 100.0,
            normalized: false,
            hold_ms: None,
        },
        BatchAction::Key {
            name: "nonexistent_key".into(),
        },
    ];
    assert!(execute_batch(&mut driver, &bad_batch).await.is_err());
    assert!(driver.state().ops.is_empty());

    let mut failing_driver = FakePhone::unreadable(display);
    failing_driver.state().fail_touch_at = Some(2);
    let swipe = vec![
        BatchAction::Home {},
        BatchAction::Swipe {
            from_x: 0.5,
            from_y: 0.8,
            to_x: 0.5,
            to_y: 0.2,
            duration_ms: 64,
            normalized: true,
        },
    ];
    let error = execute_batch(&mut failing_driver, &swipe)
        .await
        .unwrap_err();
    assert_eq!(
        error.failure_payload(),
        json!({
            "ok": false, "executed": 1, "failed_index": 1, "delivery_uncertain": true,
            "error": "device driver error: device socket io failed"
        })
    );
    assert!(matches!(
        failing_driver.state().ops.last(),
        Some(Op::Touch(_, false))
    ));
}

#[test]
fn launch_no_activate_sets_activate_suspended_and_env() {
    let mut env = BTreeMap::new();
    env.insert("GOAL_TEXT".into(), "일정 확인 중".into());
    env.insert("ACTIVE".into(), "1".into());
    let (env_dict, platform_options) = build_launch_no_activate_options(&env);
    assert_eq!(
        env_dict.get("GOAL_TEXT").and_then(Value::as_string),
        Some("일정 확인 중")
    );
    assert_eq!(env_dict.get("ACTIVE").and_then(Value::as_string), Some("1"));
    assert_eq!(
        platform_options
            .get("__ActivateSuspended")
            .and_then(Value::as_boolean),
        Some(true)
    );
}

#[test]
fn touch_surface_selection_matches_unique_id_or_falls_back_to_main() {
    use idevice::core_device::hid::{DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, HidSurface};
    let surfaces = vec![HidSurface {
        service_id: 905,
        product: Some("CoreDevice touchscreen(internal)".into()),
        primary_usage_page: Some(13),
        primary_usage: Some(4),
    }];
    assert_eq!(select_touch_surface(&surfaces, Some("internal")), 905);
    assert_eq!(
        select_touch_surface(&surfaces, Some("other")),
        DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
    );
    assert_eq!(
        select_touch_surface(&surfaces, None),
        DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
    );
}

#[tokio::test]
async fn batch_handles_special_keys_including_app_switcher_end_hold() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut driver = FakePhone::unreadable(display);
    let actions = vec![
        BatchAction::Key {
            name: "home".into(),
        },
        BatchAction::Key {
            name: "cmd+a".into(),
        },
        BatchAction::Key {
            name: "app_switcher".into(),
        },
    ];
    assert_eq!(execute_batch(&mut driver, &actions).await.unwrap(), 3);
    assert!(driver.state().ops.contains(&Op::Key(COMMAND_USAGE, true)));
    assert!(driver.state().ops.contains(&Op::Key(0x0b, true)));
    assert!(driver.state().ops.contains(&Op::Key(0x04, true)));
    let len = driver.state().ops.len();
    assert_eq!(
        driver.state().ops[len - 2],
        Op::Sleep(APP_SWITCHER_END_HOLD_MS)
    );
    assert!(matches!(driver.state().ops[len - 1], Op::Touch(_, false)));

    assert!(execute_batch(&mut driver, &[]).await.is_err());
    assert!(
        execute_batch(
            &mut driver,
            &[BatchAction::Open {
                bundle_id: "com.apple.mobilesafari".into(),
                url: Some("file:///bad".into()),
            }]
        )
        .await
        .is_err()
    );
    assert!(
        execute_batch(&mut driver, &[BatchAction::Wait { ms: 0 }])
            .await
            .is_err()
    );
}

#[test]
fn parse_ios27_point_scale_and_preferred_ui_scale() {
    let mut mode = plist::Dictionary::new();
    mode.insert("preferredUIScale".into(), plist::Value::Integer(2.into()));
    mode.insert(
        "size".into(),
        plist::Value::Array(vec![plist::Value::Real(2752.0), plist::Value::Real(2064.0)]),
    );
    let mut screen = plist::Dictionary::new();
    screen.insert("external".into(), plist::Value::Boolean(false));
    screen.insert("primary".into(), plist::Value::Boolean(true));
    screen.insert(
        "nativeSize".into(),
        plist::Value::Array(vec![plist::Value::Real(2752.0), plist::Value::Real(2064.0)]),
    );
    screen.insert(
        "nativeOrientation".into(),
        plist::Value::String("rot270".into()),
    );
    screen.insert(
        "currentOrientation".into(),
        plist::Value::String("rot0".into()),
    );
    screen.insert("pointScale".into(), plist::Value::Integer(2.into()));
    screen.insert("currentMode".into(), plist::Value::Dictionary(mode.clone()));
    let mut root = plist::Dictionary::new();
    root.insert(
        "displays".into(),
        plist::Value::Array(vec![plist::Value::Dictionary(screen.clone())]),
    );
    let parsed = parse_display_info(&plist::Value::Dictionary(root)).unwrap();
    assert_eq!(parsed.scale_factor, 2.0);
    assert_eq!(parsed.displayed_points().unwrap(), (1376.0, 1032.0));

    screen.remove("pointScale");
    let mut root2 = plist::Dictionary::new();
    root2.insert(
        "displays".into(),
        plist::Value::Array(vec![plist::Value::Dictionary(screen)]),
    );
    let parsed2 = parse_display_info(&plist::Value::Dictionary(root2)).unwrap();
    assert_eq!(parsed2.scale_factor, 2.0);
    assert_eq!(parsed2.displayed_points().unwrap(), (1376.0, 1032.0));
}

#[tokio::test]
async fn long_press_honors_duration_above_five_seconds() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut driver = FakePhone::unreadable(display.clone());
    let actions = vec![BatchAction::LongPress {
        x: 150.0,
        y: 250.0,
        normalized: false,
        duration_ms: 10_000,
    }];
    let executed = execute_batch(&mut driver, &actions).await.unwrap();
    assert_eq!(executed, 1);
    let expected_pt = display.map_display_point(150.0, 250.0).unwrap();
    assert_eq!(
        driver.state().ops,
        vec![
            Op::Touch(expected_pt, true),
            Op::Sleep(10_000),
            Op::Touch(expected_pt, false),
        ]
    );
}

#[test]
fn control_ctl_help_never_prints_proxy_token_env_value() {
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .arg("--help")
        .env("CONTROL_CTL_PROXY_TOKEN", "secret_sentinel")
        .output()
        .unwrap();
    assert!(output.status.success());
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!stdout.contains("secret_sentinel"));
    assert!(!stderr.contains("secret_sentinel"));
}

#[tokio::test]
async fn control_ctl_fails_fast_with_actionable_guidance_on_inner_unavailable() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut reader = BufReader::new(&mut socket);
        let mut line = String::new();
        let _ = reader.read_line(&mut line).await;
        let _ = socket
            .write_all(b"{\"error\":\"inner_unavailable\"}\n")
            .await;
        let _ = socket.flush().await;
    });

    let started = std::time::Instant::now();
    let output = tokio::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .args([
            "--proxy-addr",
            &addr.to_string(),
            "--proxy-token",
            "tok",
            "display",
        ])
        .output()
        .await
        .unwrap();
    server.await.unwrap();
    assert!(!output.status.success());
    assert!(started.elapsed() < std::time::Duration::from_secs(2));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains(INNER_UNAVAILABLE_GUIDANCE));
    let parsed: serde_json::Value = serde_json::from_str(stderr.trim()).unwrap();
    assert_eq!(parsed["code"], "inner_unavailable");
    assert_eq!(parsed["error"], INNER_UNAVAILABLE_GUIDANCE);
}

fn screen_with_labels(labels: &[&str], screenshot_path: Option<&str>) -> ScreenSnapshot {
    ScreenSnapshot {
        elements: labels
            .iter()
            .enumerate()
            .map(|(idx, label)| ScreenElement {
                kind: "Button".to_owned(),
                label: (*label).to_owned(),
                text: None,
                value: None,
                x: Some((idx as f64 + 1.0) * 50.0),
                y: Some(120.0),
                enabled: Some(true),
                focused: false,
            })
            .collect(),
        screenshot_path: screenshot_path.map(str::to_owned),
        ..Default::default()
    }
}

#[tokio::test]
async fn wait_for_text_uses_adaptive_backoff_and_succeeds_immediately_when_found() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    assert_eq!(ADAPTIVE_POLL_INTERVALS_MS, &[150, 250, 400, 650, 1_000]);
    assert_eq!(adaptive_poll_interval_ms(0), 150);
    assert_eq!(adaptive_poll_interval_ms(4), 1_000);
    assert_eq!(adaptive_poll_interval_ms(9), 1_000);

    let mut immediate_driver = FakePhone::showing(
        display.clone(),
        vec![screen_with_labels(&["홈", "Search Results"], None)],
    );
    let immediate_spec: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "wait_for_text", "text": "search results", "timeout_ms": 5000 }
        ]
    }))
    .unwrap();
    let immediate_out =
        execute_batch_with_options(&mut immediate_driver, &immediate_spec.into_spec())
            .await
            .unwrap();
    assert_eq!(immediate_out.executed, 1);
    assert!(immediate_driver.state().sleeps().is_empty());
    assert_eq!(immediate_driver.state().screen_reads, 1);
    assert!(
        immediate_out
            .screen
            .as_ref()
            .unwrap()
            .contains_text("search", false)
    );

    let mut backoff_driver = FakePhone::showing(
        display,
        vec![
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["완료", "확인"], None),
        ],
    );
    let spec = BatchSpec {
        actions: vec![BatchAction::WaitForText {
            text: "완료".into(),
            timeout_ms: 10_000,
            exact: false,
        }],
        return_screen: true,
        include_screenshot: false,
    };
    let out = execute_batch_with_options(&mut backoff_driver, &spec)
        .await
        .unwrap();
    assert_eq!(
        backoff_driver.state().sleeps(),
        vec![150, 250, 400, 650, 1_000, 1_000]
    );
    assert_eq!(backoff_driver.state().screen_reads, 7);
    assert!(out.screen.unwrap().contains_text("완료", true));
}

#[tokio::test]
async fn wait_for_text_gone_and_wait_for_stable_poll_adaptively() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut gone_driver = FakePhone::showing(
        display.clone(),
        vec![
            screen_with_labels(&["로딩 중", "취소"], None),
            screen_with_labels(&["로딩 중", "취소"], None),
            screen_with_labels(&["결과 목록", "닫기"], None),
        ],
    );
    let gone_spec = BatchSpec {
        actions: vec![BatchAction::WaitForTextGone {
            text: "로딩 중".into(),
            timeout_ms: 5_000,
            exact: false,
        }],
        return_screen: true,
        include_screenshot: false,
    };
    let gone_out = execute_batch_with_options(&mut gone_driver, &gone_spec)
        .await
        .unwrap();
    assert_eq!(gone_driver.state().sleeps(), vec![150, 250]);
    assert!(gone_out.screen.unwrap().contains_text("결과 목록", false));

    let mut stable_driver = FakePhone::showing(
        display,
        vec![
            screen_with_labels(&["스플래시"], None),
            screen_with_labels(&["애니메이션 1"], None),
            screen_with_labels(&["메인 화면", "확인"], None),
            screen_with_labels(&["메인 화면", "확인"], None),
        ],
    );
    let stable_spec: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "wait_for_stable", "timeout_ms": 5000 }
        ]
    }))
    .unwrap();
    let stable_out = execute_batch_with_options(&mut stable_driver, &stable_spec.into_spec())
        .await
        .unwrap();
    assert_eq!(stable_driver.state().sleeps(), vec![150, 250, 400]);
    assert_eq!(stable_driver.state().screen_reads, 4);
    assert!(stable_out.screen.unwrap().contains_text("메인 화면", true));
}

#[tokio::test]
async fn wait_timeouts_report_missing_or_present_text_and_current_screen() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut missing_driver = FakePhone::showing(
        display.clone(),
        vec![screen_with_labels(&["홈", "계산기"], None)],
    );
    missing_driver.state().screenshot_path = Some("/tmp/timeout-shot.png".into());
    let spec: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "tap", "x": 100.0, "y": 100.0 },
            { "op": "wait_for_text", "text": "설정", "timeout_ms": 850 }
        ],
        "include_screenshot": true
    }))
    .unwrap();
    let err = execute_batch_with_options(&mut missing_driver, &spec.into_spec())
        .await
        .unwrap_err();
    let BatchError::WaitTimeout(info) = err else {
        panic!("expected WaitTimeout, got {err:?}");
    };
    assert_eq!(info.op, "wait_for_text");
    assert_eq!(info.missing_text.as_deref(), Some("설정"));
    assert_eq!(info.still_present_text, None);
    assert!(info.message.contains("설정"));
    assert_eq!(info.executed, 1);
    assert!(info.screen.contains_text("계산기", true));
    assert_eq!(
        info.screen.screenshot_path.as_deref(),
        Some("/tmp/timeout-shot.png")
    );
    assert_eq!(
        missing_driver.state().sleeps(),
        vec![150, 150, 250, 400, 50]
    );
    assert_eq!(missing_driver.state().screenshot_reads, 1);

    let mut still_driver = FakePhone::showing(
        display.clone(),
        vec![screen_with_labels(&["로딩 중"], None)],
    );
    let gone_err = execute_batch_with_options(
        &mut still_driver,
        &BatchSpec {
            actions: vec![BatchAction::WaitForTextGone {
                text: "로딩 중".into(),
                timeout_ms: 400,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    let BatchError::WaitTimeout(gone_info) = gone_err else {
        panic!("expected WaitTimeout, got {gone_err:?}");
    };
    assert_eq!(gone_info.op, "wait_for_text_gone");
    assert_eq!(gone_info.still_present_text.as_deref(), Some("로딩 중"));
    assert!(gone_info.screen.contains_text("로딩 중", true));

    let mut unstable_driver = FakePhone::showing(
        display,
        vec![
            screen_with_labels(&["frame-1"], None),
            screen_with_labels(&["frame-2"], None),
            screen_with_labels(&["frame-3"], None),
            screen_with_labels(&["frame-4"], None),
        ],
    );
    let unstable_err = execute_batch_with_options(
        &mut unstable_driver,
        &BatchSpec {
            actions: vec![BatchAction::WaitForStable {
                timeout_ms: 400,
                stable_polls: 2,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    let BatchError::WaitTimeout(unstable_info) = unstable_err else {
        panic!("expected WaitTimeout, got {unstable_err:?}");
    };
    assert_eq!(unstable_info.op, "wait_for_stable");
    assert!(unstable_info.screen.contains_text("frame-3", true));
}

#[tokio::test]
async fn waits_notice_a_change_during_the_last_rest_before_the_timeout() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    for (action, frames) in [
        (
            json!({ "op": "wait_for_text", "text": "완료", "timeout_ms": 1000 }),
            ["로딩 중", "로딩 중", "로딩 중", "완료"],
        ),
        (
            json!({ "op": "wait_for_text_gone", "text": "로딩 중", "timeout_ms": 1000 }),
            ["로딩 중", "로딩 중", "로딩 중", "완료"],
        ),
        (
            json!({ "op": "wait_for_stable", "timeout_ms": 1000 }),
            ["10%", "50%", "완료", "완료"],
        ),
    ] {
        let mut phone = FakePhone::showing(
            display.clone(),
            frames
                .iter()
                .map(|label| screen_with_labels(&[label], None))
                .collect(),
        );
        phone.state().read_time = Duration::from_millis(100);
        let spec: BatchInput = serde_json::from_value(json!({ "actions": [action] })).unwrap();
        let out = execute_batch_with_options(&mut phone, &spec.into_spec())
            .await
            .unwrap_or_else(|err| panic!("{action}: {err:?}"));
        assert!(out.screen.unwrap().contains_text("완료", true), "{action}");
        assert_eq!(phone.state().screen_reads, 4, "{action}");
    }
}

#[tokio::test]
async fn batch_attaches_trailing_screen_by_default_and_respects_opt_out() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut driver = FakePhone::showing(
        display.clone(),
        vec![
            screen_with_labels(&["검색"], None),
            screen_with_labels(&["부산 날씨", "18도"], None),
        ],
    );
    driver.state().screenshot_path = Some("/tmp/final-shot.png".into());
    let input: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "wait_for_text", "text": "검색" },
            { "op": "tap", "x": 100.0, "y": 100.0 }
        ],
        "include_screenshot": true
    }))
    .unwrap();
    let outcome = execute_batch_with_options(&mut driver, &input.into_spec())
        .await
        .unwrap();
    assert_eq!(outcome.executed, 2);
    assert_eq!(driver.state().screen_reads, 4);
    let final_screen = outcome.screen.expect("trailing screen should be attached");
    assert!(final_screen.contains_text("부산 날씨", false));
    assert_eq!(
        final_screen.screenshot_path.as_deref(),
        Some("/tmp/final-shot.png")
    );

    let mut opt_out_driver = FakePhone::showing(
        display.clone(),
        vec![screen_with_labels(&["should-not-read"], None)],
    );
    let opt_out_input: BatchInput = serde_json::from_value(json!({
        "actions": [{ "op": "tap", "x": 100.0, "y": 100.0 }],
        "return_screen": false
    }))
    .unwrap();
    let opt_out = execute_batch_with_options(&mut opt_out_driver, &opt_out_input.into_spec())
        .await
        .unwrap();
    assert_eq!(opt_out.executed, 1);
    assert_eq!(opt_out.screen, None);
    assert_eq!(opt_out_driver.state().screen_reads, 0);

    let mut no_reader = FakePhone::unreadable(display);
    let err = execute_batch_with_options(
        &mut no_reader,
        &BatchSpec {
            actions: vec![BatchAction::WaitForText {
                text: "확인".into(),
                timeout_ms: 1000,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    assert!(matches!(err, BatchError::InvalidAction(_)));
}

#[test]
fn screen_output_and_command_line_parsing_handle_json_and_text() {
    let arr_snap =
        parse_screen_output(r#"[{"type":"Button","label":"확인","x":120,"y":300,"enabled":true}]"#)
            .unwrap();
    assert_eq!(arr_snap.elements.len(), 1);
    assert!(arr_snap.contains_text("확인", true));

    let obj_snap = parse_screen_output(
        r#"{"elements":[{"type":"StaticText","label":"1833"}],"screenshot_path":"/tmp/s.png"}"#,
    )
    .unwrap();
    assert!(obj_snap.contains_text("1833", true));
    assert_eq!(obj_snap.screenshot_path.as_deref(), Some("/tmp/s.png"));

    assert!(parse_screen_output("서울 날씨\n").is_err());

    assert_eq!(
        parse_screenshot_output(r#"{"screenshot_path":"/tmp/a.png"}"#).as_deref(),
        Some("/tmp/a.png")
    );
    assert_eq!(
        parse_screenshot_output("captured\n/tmp/b.png\n").as_deref(),
        Some("/tmp/b.png")
    );

    assert_eq!(
        split_command_line("ios-ctl elements --json").unwrap(),
        vec!["ios-ctl", "elements", "--json"]
    );
    assert_eq!(
        split_command_line("'/path/with space/cmd' --flag \"a b\"").unwrap(),
        vec!["/path/with space/cmd", "--flag", "a b"]
    );
    assert!(split_command_line("unterminated 'quote").is_err());
}

#[tokio::test]
async fn trailing_screen_failure_keeps_batch_ok_and_attaches_screen_error() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut driver = FakePhone::reading(display, Vec::new());
    driver.state().read_error = Some("elements tool crashed");
    let spec = BatchSpec {
        actions: vec![BatchAction::Tap {
            x: 100.0,
            y: 120.0,
            normalized: false,
            hold_ms: None,
        }],
        return_screen: true,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut driver, &spec)
        .await
        .expect("trailing screen failure must not fail a succeeded batch");
    assert_eq!(outcome.executed, 1);
    assert_eq!(driver.state().taps(), 1);
    assert_eq!(outcome.screen, None);
    assert!(
        outcome
            .screen_error
            .as_deref()
            .is_some_and(|e| e.contains("elements tool crashed"))
    );
}

#[tokio::test]
async fn wait_for_text_honors_long_timeout_verbatim_and_allows_long_wait_text() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut slow_driver = FakePhone::showing(
        display.clone(),
        vec![screen_with_labels(&["로딩 중"], None)],
    );
    let err = execute_batch_with_options(
        &mut slow_driver,
        &BatchSpec {
            actions: vec![BatchAction::WaitForText {
                text: "완료".into(),
                timeout_ms: 120_000,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    let BatchError::WaitTimeout(info) = err else {
        panic!("expected WaitTimeout, got {err:?}");
    };
    assert!(
        info.elapsed_ms >= 120_000,
        "timeout_ms 120000 should not be capped at 30s, got {}",
        info.elapsed_ms
    );

    let long_text = "가".repeat(600);
    assert!(long_text.len() > 1024);
    let mut long_driver = FakePhone::showing(
        display,
        vec![screen_with_labels(&[long_text.as_str()], None)],
    );
    let ok = execute_batch_with_options(
        &mut long_driver,
        &BatchSpec {
            actions: vec![BatchAction::WaitForText {
                text: long_text,
                timeout_ms: 5_000,
                exact: true,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .expect("wait text > 1024 bytes must be allowed");
    assert_eq!(ok.executed, 1);
}

#[tokio::test]
async fn wait_for_preflight_rejects_before_step_zero_when_screen_reader_missing() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let cases = [
        BatchAction::WaitForText {
            text: "확인".into(),
            timeout_ms: 1_000,
            exact: false,
        },
        BatchAction::WaitForTextGone {
            text: "로딩".into(),
            timeout_ms: 1_000,
            exact: false,
        },
        BatchAction::WaitForStable {
            timeout_ms: 1_000,
            stable_polls: 2,
        },
    ];
    for wait_action in cases {
        let mut driver = FakePhone::unreadable(display.clone());
        let err = execute_batch_with_options(
            &mut driver,
            &BatchSpec {
                actions: vec![
                    BatchAction::Tap {
                        x: 100.0,
                        y: 100.0,
                        normalized: false,
                        hold_ms: None,
                    },
                    wait_action,
                ],
                return_screen: true,
                include_screenshot: false,
            },
        )
        .await
        .unwrap_err();
        assert!(matches!(err, BatchError::InvalidAction(_)));
        assert!(
            driver.state().ops.is_empty(),
            "step 0 tap must not run when wait_for_* lacks screen reader"
        );
    }
}

#[tokio::test]
async fn wait_retries_transient_screen_errors_and_enforces_timeout_on_hung_reader() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut recovering = FakePhone::reading(
        display.clone(),
        vec![
            Read::Fail("transient 1"),
            Read::Fail("transient 2"),
            Read::Screen(screen_with_labels(&["성공 화면"], None)),
        ],
    );
    let ok = execute_batch_with_options(
        &mut recovering,
        &BatchSpec {
            actions: vec![BatchAction::WaitForText {
                text: "성공 화면".into(),
                timeout_ms: 5_000,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .expect("transient read errors before deadline should be retried");
    assert_eq!(ok.executed, 1);
    assert_eq!(ok.screen_error, None);
    assert_eq!(recovering.state().sleeps(), vec![150, 250]);

    let mut persistent_err = FakePhone::reading(
        display.clone(),
        vec![Read::Screen(screen_with_labels(&["이전 화면"], None))],
    );
    persistent_err.state().read_error = Some("usb glitch");
    let err = execute_batch_with_options(
        &mut persistent_err,
        &BatchSpec {
            actions: vec![BatchAction::WaitForText {
                text: "목표".into(),
                timeout_ms: 400,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    let BatchError::WaitTimeout(info) = err else {
        panic!("expected WaitTimeout, got {err:?}");
    };
    assert_eq!(info.missing_text.as_deref(), Some("목표"));
    assert!(info.screen.contains_text("이전 화면", true));
    assert!(
        info.screen_error
            .as_deref()
            .is_some_and(|e| e.contains("usb glitch"))
    );
    assert!(info.message.contains("usb glitch"));

    let mut hanging = FakePhone::reading(
        display,
        vec![
            Read::Screen(screen_with_labels(&["로딩 중"], None)),
            Read::Hang(Duration::from_secs(10)),
        ],
    );
    let started = Instant::now();
    let hang_err = execute_batch_with_options(
        &mut hanging,
        &BatchSpec {
            actions: vec![BatchAction::WaitForTextGone {
                text: "로딩 중".into(),
                timeout_ms: 200,
                exact: false,
            }],
            return_screen: true,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    assert!(
        started.elapsed() < Duration::from_secs(1),
        "hanging read_screen must be bounded by timeout_ms"
    );
    let BatchError::WaitTimeout(hang_info) = hang_err else {
        panic!("expected WaitTimeout, got {hang_err:?}");
    };
    assert_eq!(hang_info.still_present_text.as_deref(), Some("로딩 중"));
    assert!(hang_info.screen.contains_text("로딩 중", true));
    assert!(
        hang_info
            .screen_error
            .as_deref()
            .is_some_and(|e| e.contains("timed out"))
    );

    let dir = TempDir::new().unwrap();
    let pid_file = dir.path().join("hang.pid");
    let script = dir.path().join("hang_cmd.sh");
    fs::write(
        &script,
        format!("#!/bin/sh\necho $$ > {}\nsleep 30\n", pid_file.display()),
    )
    .unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
    let cmd_str = script.to_string_lossy().into_owned();
    let res = tokio::time::timeout(
        Duration::from_millis(250),
        run_screen_command(&cmd_str, "TEST-UDID"),
    )
    .await;
    assert!(res.is_err(), "hanging screen command should time out");
    tokio::time::sleep(Duration::from_millis(100)).await;
    if let Ok(raw) = fs::read_to_string(&pid_file)
        && let Ok(pid) = raw.trim().parse::<i32>()
    {
        let alive = std::process::Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "stat="])
            .output()
            .map(|o| {
                let s = String::from_utf8_lossy(&o.stdout);
                let t = s.trim();
                !t.is_empty() && !t.starts_with('Z')
            })
            .unwrap_or(false);
        assert!(
            !alive,
            "dropped screen command child {pid} should be killed"
        );
    }
}

#[tokio::test]
async fn tap_and_wait_for_text_coexist_with_trailing_screen() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut driver = FakePhone::showing(
        display,
        vec![
            screen_with_labels(&["로딩 중"], None),
            screen_with_labels(&["전송 완료"], None),
            screen_with_labels(&["전송 완료"], None),
        ],
    );
    let input: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "tap", "x": 120.0, "y": 240.0 },
            { "op": "wait_for_text", "text": "전송 완료", "timeout_ms": 2000 }
        ],
        "return_screen": true
    }))
    .unwrap();
    let spec = input.into_spec();

    let first = execute_batch_with_options(&mut driver, &spec)
        .await
        .unwrap();
    assert_eq!(first.executed, 2);
    assert_eq!(driver.state().taps(), 1);
    assert!(
        first
            .screen
            .as_ref()
            .unwrap()
            .contains_text("전송 완료", true)
    );
}

#[tokio::test]
async fn presend_ensure_touch_failure_reconnects_once_and_executes_single_tap() {
    let portrait = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let landscape = parse_display_info(&display_plist([1206, 2622], "rot0", "rot90", 3.0)).unwrap();

    let mut driver = FakePhone::unreadable(portrait);
    driver.state().next_display = Some(landscape.clone());
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "HID surface list failed: device socket io failed".into(),
        )));
    driver.state().prepare_errors.push_back(None);

    let spec = BatchSpec {
        actions: vec![BatchAction::Tap {
            x: 0.25,
            y: 0.75,
            normalized: true,
            hold_ms: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };

    let outcome = execute_batch_with_options(&mut driver, &spec)
        .await
        .expect("pre-send HID setup failure should reconnect once and succeed");
    assert_eq!(outcome.executed, 1);
    assert_eq!(driver.state().reconnects, 1);
    assert_eq!(
        driver.state().prepared,
        vec![ActionChannel::Touch, ActionChannel::Touch]
    );
    assert_eq!(driver.state().taps(), 1);
    assert!(matches!(
        driver.state().ops.last(),
        Some(Op::Touch(_, false))
    ));
    assert_eq!(
        driver.state().tapped(),
        vec![landscape.map_normalized(0.25, 0.75).unwrap()]
    );
}

#[tokio::test]
async fn presend_double_failure_retries_at_most_once_without_false_delivery_uncertain() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut driver = FakePhone::unreadable(display);
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "HID surface list failed: device socket io failed".into(),
        )));
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "HID surface list failed: broken pipe".into(),
        )));

    let spec = BatchSpec {
        actions: vec![
            BatchAction::Wait { ms: 1 },
            BatchAction::Tap {
                x: 120.0,
                y: 240.0,
                normalized: false,
                hold_ms: None,
            },
        ],
        return_screen: false,
        include_screenshot: false,
    };

    let err = execute_batch_with_options(&mut driver, &spec)
        .await
        .unwrap_err();
    assert_eq!(
        err.failure_payload(),
        json!({
            "ok": false, "executed": 1, "failed_index": 1, "delivery_uncertain": false,
            "error": "device driver error: HID surface list failed: broken pipe"
        })
    );
    assert_eq!(driver.state().reconnects, 1);
    assert_eq!(driver.state().prepared.len(), 2);
    assert_eq!(driver.state().taps(), 0);

    let recovered = execute_batch(&mut driver, &spec.actions[1..])
        .await
        .expect("retry after pre-send failure");
    assert_eq!(recovered, 1);
    assert_eq!(driver.state().taps(), 1);
}

#[tokio::test]
async fn postsend_tap_failure_never_retries_and_marks_delivery_uncertain() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut driver_down = FakePhone::unreadable(display.clone());
    driver_down.state().fail_touch_at = Some(0);
    let down_spec = BatchSpec {
        actions: vec![BatchAction::Tap {
            x: 150.0,
            y: 300.0,
            normalized: false,
            hold_ms: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };

    let err_down = execute_batch_with_options(&mut driver_down, &down_spec)
        .await
        .unwrap_err();
    assert!(matches!(
        err_down,
        BatchError::ActionFailed {
            executed: 0,
            delivery_uncertain: true,
            ..
        }
    ));
    assert_eq!(driver_down.state().reconnects, 0);
    assert_eq!(driver_down.state().prepared, vec![ActionChannel::Touch]);
    assert_eq!(driver_down.state().taps(), 1);
    assert!(matches!(driver_down.state().ops[..], [Op::Touch(_, true)]));

    let mut driver_up = FakePhone::unreadable(display);
    driver_up.state().fail_touch_at = Some(1);
    let up_spec = BatchSpec {
        actions: vec![BatchAction::Tap {
            x: 150.0,
            y: 300.0,
            normalized: false,
            hold_ms: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };
    let err_up = execute_batch_with_options(&mut driver_up, &up_spec)
        .await
        .unwrap_err();
    assert!(matches!(
        err_up,
        BatchError::ActionFailed {
            executed: 0,
            delivery_uncertain: true,
            ..
        }
    ));
    assert_eq!(driver_up.state().reconnects, 0);
    assert_eq!(driver_up.state().taps(), 1);
    assert!(matches!(
        driver_up.state().ops.last(),
        Some(Op::Touch(_, false))
    ));
}

#[tokio::test]
async fn presend_and_postsend_rules_apply_to_app_keyboard_paste_and_nonretriable_errors() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let mut driver = FakePhone::unreadable(display.clone());
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "appservice init failed: socket closed".into(),
        )));
    driver.state().prepare_errors.push_back(None);
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "create_main_keyboard failed: socket closed".into(),
        )));
    driver.state().prepare_errors.push_back(None);
    driver
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "pasteboard init failed: socket closed".into(),
        )));
    driver.state().prepare_errors.push_back(None);

    let spec = BatchSpec {
        actions: vec![
            BatchAction::Open {
                bundle_id: "com.apple.Preferences".into(),
                url: None,
            },
            BatchAction::Home {},
            BatchAction::Type {
                text: "안녕".into(),
            },
        ],
        return_screen: false,
        include_screenshot: false,
    };
    let ok = execute_batch_with_options(&mut driver, &spec)
        .await
        .expect("all three pre-send setup failures should reconnect once each and succeed");
    assert_eq!(ok.executed, 3);
    assert_eq!(driver.state().reconnects, 3);
    assert_eq!(driver.state().opens(), 1);
    assert_eq!(driver.state().presses(V), 1);
    assert_eq!(
        driver.state().prepared,
        vec![
            ActionChannel::App { with_url: false },
            ActionChannel::App { with_url: false },
            ActionChannel::Keyboard,
            ActionChannel::Keyboard,
            ActionChannel::Paste,
            ActionChannel::Paste,
        ]
    );

    let mut non_retriable = FakePhone::unreadable(display.clone());
    non_retriable
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(INNER_UNAVAILABLE_GUIDANCE.into())));
    let nr_spec = BatchSpec {
        actions: vec![BatchAction::Tap {
            x: 100.0,
            y: 100.0,
            normalized: false,
            hold_ms: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };
    let nr_err = execute_batch_with_options(&mut non_retriable, &nr_spec)
        .await
        .unwrap_err();
    assert!(
        matches!(nr_err, BatchError::ActionFailed { executed: 0, delivery_uncertain: false, error: ref msg } if msg.contains("inner_unavailable"))
    );
    assert_eq!(non_retriable.state().reconnects, 0);
    assert!(!is_retriable_presend_error(&nr_err));
    assert!(is_retriable_presend_error(&BatchError::Driver(
        "HID surface list failed: device socket io failed".into()
    )));

    let mut open_fail = FakePhone::unreadable(display);
    open_fail.state().fail_open = true;
    let open_fail_spec = BatchSpec {
        actions: vec![BatchAction::Open {
            bundle_id: "com.apple.Preferences".into(),
            url: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };
    let open_err = execute_batch_with_options(&mut open_fail, &open_fail_spec)
        .await
        .unwrap_err();
    assert!(matches!(
        open_err,
        BatchError::ActionFailed {
            executed: 0,
            delivery_uncertain: true,
            ..
        }
    ));
    assert_eq!(open_fail.state().reconnects, 0);
    assert_eq!(open_fail.state().opens(), 1);
}

#[tokio::test]
async fn connect_proxy_retries_once_on_presend_transport_eof_and_stops_on_nonretriable() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let accepts_srv = Arc::clone(&accepts);
    let server = tokio::spawn(async move {
        for attempt in 0..2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            accepts_srv.fetch_add(1, Ordering::SeqCst);
            let mut reader = BufReader::new(&mut socket);
            let mut line = String::new();
            let _ = reader.read_line(&mut line).await;
            if attempt == 1 {
                let _ = socket
                    .write_all(b"{\"error\":\"inner_unavailable\"}\n")
                    .await;
                let _ = socket.flush().await;
            }
        }
    });

    let err = LiveDeviceSession::connect_proxy(&addr.to_string(), "tok")
        .await
        .err()
        .expect("second connection returns inner_unavailable");
    server.await.unwrap();
    assert_eq!(accepts.load(Ordering::SeqCst), 2);
    assert!(err.to_string().contains(INNER_UNAVAILABLE_GUIDANCE));

    let listener2 = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr2 = listener2.local_addr().unwrap();
    let accepts2 = Arc::new(AtomicUsize::new(0));
    let accepts2_srv = Arc::clone(&accepts2);
    let server2 = tokio::spawn(async move {
        for _ in 0..2 {
            let (mut socket, _) = listener2.accept().await.unwrap();
            accepts2_srv.fetch_add(1, Ordering::SeqCst);
            let mut reader = BufReader::new(&mut socket);
            let mut line = String::new();
            let _ = reader.read_line(&mut line).await;
        }
    });

    let err2 = LiveDeviceSession::connect_proxy(&addr2.to_string(), "tok")
        .await
        .err()
        .expect("two consecutive EOFs should fail after single retry");
    server2.await.unwrap();
    assert_eq!(accepts2.load(Ordering::SeqCst), 2);
    assert!(err2.to_string().contains("proxy closed before header"));
}

#[test]
fn a_label_off_the_screen_is_not_a_tap_target() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let snap = screen(vec![
        element("button", "7", 166.0, 880.0),
        element("button", "7", 166.0, 580.0),
    ]);
    let hit = resolve_tap_text(&snap, &display, "7", None).unwrap();
    assert_eq!((hit.x, hit.y), (166.0, 580.0));
}

#[tokio::test]
async fn tap_text_caches_only_when_same_screen_true_and_rereads_by_default() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let calc_snap = screen(vec![
        element("text", "7", 200.0, 180.0),
        element("button", "4", 60.0, 520.0),
        element("button", "7", 166.0, 580.0),
        element("button", "곱하기", 342.0, 468.0),
        element("button", "2", 166.0, 640.0),
        element("button", "9", 272.0, 580.0),
        element("button", "=", 342.0, 760.0),
    ]);
    let mut driver = FakePhone::showing(display.clone(), vec![calc_snap]);

    let input: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "tap_text", "text": "4" },
            { "op": "tap_text", "text": "7", "same_screen": true },
            { "op": "tap_text", "text": "곱하기", "exact": true, "same_screen": true },
            { "op": "tap_text", "text": "2", "same_screen": true },
            { "op": "tap_text", "text": "9", "same_screen": true },
            { "op": "tap_text", "text": "=", "same_screen": true }
        ],
        "return_screen": false
    }))
    .unwrap();

    let outcome = execute_batch_with_options(&mut driver, &input.into_spec())
        .await
        .unwrap();
    assert_eq!(outcome.executed, 6);
    assert_eq!(driver.state().screen_reads, 1);
    assert_eq!(driver.state().taps(), 6);

    let expected_points = vec![
        display.map_display_point(60.0, 520.0).unwrap(),
        display.map_display_point(166.0, 580.0).unwrap(),
        display.map_display_point(342.0, 468.0).unwrap(),
        display.map_display_point(166.0, 640.0).unwrap(),
        display.map_display_point(272.0, 580.0).unwrap(),
        display.map_display_point(342.0, 760.0).unwrap(),
    ];
    assert_eq!(driver.state().tapped(), expected_points);
    assert_ne!(
        driver.state().tapped()[1],
        display.map_display_point(200.0, 180.0).unwrap(),
        "must choose button \"7\" over display text \"7\""
    );

    let list_screen = button("삭제", 340.0, 220.0);
    let confirm_dialog = button("삭제", 200.0, 520.0);
    let mut delete_driver = FakePhone::showing(display.clone(), vec![list_screen, confirm_dialog]);
    let delete_input: BatchInput = serde_json::from_value(json!({
        "actions": [
            { "op": "tap_text", "text": "삭제" },
            { "op": "tap_text", "text": "삭제" }
        ],
        "return_screen": false
    }))
    .unwrap();
    let del_outcome = execute_batch_with_options(&mut delete_driver, &delete_input.into_spec())
        .await
        .unwrap();
    assert_eq!(del_outcome.executed, 2);
    assert_eq!(delete_driver.state().screen_reads, 3);
    assert_eq!(
        delete_driver.state().tapped(),
        vec![
            display.map_display_point(340.0, 220.0).unwrap(),
            display.map_display_point(200.0, 520.0).unwrap(),
        ]
    );
}

#[tokio::test]
async fn tap_text_invalidates_cache_after_any_non_tap_text_action() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let page1 = button("다음", 200.0, 700.0);
    let page2 = screen(vec![
        element("button", "확인", 200.0, 600.0),
        element("button", "완료", 300.0, 600.0),
    ]);
    let page3 = button("확인", 120.0, 420.0);
    let page4 = button("홈버튼", 100.0, 100.0);

    let mut driver = FakePhone::showing(
        display.clone(),
        [(page1, 1), (page2, 3), (page3, 3), (page4, 2)]
            .into_iter()
            .flat_map(|(page, reads)| vec![page; reads])
            .collect(),
    );
    let spec = BatchSpec {
        actions: vec![
            BatchAction::TapText {
                text: "다음".into(),
                exact: None,
                same_screen: None,
            },
            BatchAction::TapText {
                text: "확인".into(),
                exact: None,
                same_screen: None,
            },
            BatchAction::TapText {
                text: "완료".into(),
                exact: None,
                same_screen: Some(true),
            },
            BatchAction::Wait { ms: 50 },
            BatchAction::TapText {
                text: "확인".into(),
                exact: None,
                same_screen: Some(true),
            },
            BatchAction::Key {
                name: "home".into(),
            },
            BatchAction::TapText {
                text: "홈버튼".into(),
                exact: None,
                same_screen: Some(true),
            },
        ],
        return_screen: false,
        include_screenshot: false,
    };

    let outcome = execute_batch_with_options(&mut driver, &spec)
        .await
        .unwrap();
    assert_eq!(outcome.executed, 7);
    assert_eq!(driver.state().screen_reads, 9);
    assert_eq!(
        driver.state().tapped()[0],
        display.map_display_point(200.0, 700.0).unwrap()
    );
    assert_eq!(
        driver.state().tapped()[1],
        display.map_display_point(200.0, 600.0).unwrap()
    );
    assert_eq!(
        driver.state().tapped()[2],
        display.map_display_point(300.0, 600.0).unwrap()
    );
    assert_eq!(
        driver.state().tapped()[3],
        display.map_display_point(120.0, 420.0).unwrap()
    );
    assert_eq!(
        driver.state().tapped()[4],
        display.map_display_point(100.0, 100.0).unwrap()
    );
}

#[tokio::test]
async fn tap_text_prefers_enabled_elements_and_allows_tapping_disabled_only_match() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let off = |kind, label, x, y| ScreenElement {
        enabled: Some(false),
        ..element(kind, label, x, y)
    };
    let mixed_snap = screen(vec![
        off("button", "저장", 100.0, 400.0),
        element("button", "저장", 260.0, 400.0),
    ]);
    let preferred = resolve_tap_text(&mixed_snap, &display, "저장", Some(true)).unwrap();
    assert_eq!(preferred.x, 260.0);
    assert_eq!(preferred.y, 400.0);

    let only_disabled_kr = screen(vec![off("button", "다음", 200.0, 720.0)]);
    let mut kr_driver = FakePhone::showing(display.clone(), vec![only_disabled_kr]);
    let kr_out = execute_batch_with_options(
        &mut kr_driver,
        &BatchSpec {
            actions: vec![BatchAction::TapText {
                text: "다음".into(),
                exact: Some(true),
                same_screen: None,
            }],
            return_screen: false,
            include_screenshot: false,
        },
    )
    .await
    .unwrap();
    assert_eq!(kr_out.executed, 1);
    assert_eq!(
        kr_driver.state().tapped(),
        vec![display.map_display_point(200.0, 720.0).unwrap()]
    );
}

#[tokio::test]
async fn tap_text_refuses_ambiguous_matches_without_tapping_and_returns_candidates_and_executed() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let first_snap = button("열기", 150.0, 300.0);
    let snap = screen(vec![
        element("button", "확인", 100.0, 200.0),
        element("button", "확인", 300.0, 600.0),
        element("text", "확인", 200.0, 100.0),
    ]);
    let mut driver = FakePhone::showing(display, vec![first_snap, snap]);

    let spec = BatchSpec {
        actions: vec![
            BatchAction::TapText {
                text: "열기".into(),
                exact: None,
                same_screen: None,
            },
            BatchAction::TapText {
                text: "확인".into(),
                exact: None,
                same_screen: None,
            },
        ],
        return_screen: false,
        include_screenshot: false,
    };

    let err = execute_batch_with_options(&mut driver, &spec)
        .await
        .unwrap_err();
    assert_eq!(driver.state().taps(), 1);
    let BatchError::AmbiguousTapText {
        text,
        candidates,
        executed,
    } = err
    else {
        panic!("expected AmbiguousTapText, got {err:?}");
    };
    assert_eq!(text, "확인");
    assert_eq!(executed, 1);
    assert_eq!(
        candidates,
        vec![
            TapTextCandidate {
                role: "button".into(),
                label: "확인".into(),
                x: 100.0,
                y: 200.0,
            },
            TapTextCandidate {
                role: "button".into(),
                label: "확인".into(),
                x: 300.0,
                y: 600.0,
            },
        ]
    );
}

#[tokio::test]
async fn tap_text_not_found_returns_screen_executed_and_preflight_rejects_missing_screen_reader() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let snap = button("설정 열기", 200.0, 400.0);

    let mut exact_driver = FakePhone::showing(
        display.clone(),
        vec![button("이전 화면", 50.0, 50.0), snap.clone()],
    );
    let exact_err = execute_batch_with_options(
        &mut exact_driver,
        &BatchSpec {
            actions: vec![
                BatchAction::Tap {
                    x: 100.0,
                    y: 100.0,
                    normalized: false,
                    hold_ms: None,
                },
                BatchAction::TapText {
                    text: "설정".into(),
                    exact: Some(true),
                    same_screen: None,
                },
            ],
            return_screen: false,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    assert_eq!(exact_driver.state().taps(), 1);
    assert_eq!(exact_driver.state().screen_reads, 3);
    let BatchError::TapTextNotFound {
        text,
        screen,
        executed,
    } = exact_err
    else {
        panic!("expected TapTextNotFound, got {exact_err:?}");
    };
    assert_eq!(text, "설정");
    assert_eq!(executed, 1);
    assert!(screen.contains_text("설정 열기", true));

    let mut sub_driver = FakePhone::showing(display.clone(), vec![snap]);
    let sub_ok = execute_batch_with_options(
        &mut sub_driver,
        &BatchSpec {
            actions: vec![BatchAction::TapText {
                text: "설정".into(),
                exact: None,
                same_screen: None,
            }],
            return_screen: false,
            include_screenshot: false,
        },
    )
    .await
    .unwrap();
    assert_eq!(sub_ok.executed, 1);
    assert_eq!(sub_driver.state().taps(), 1);

    let mut no_reader = FakePhone::unreadable(display);
    let preflight_err = execute_batch_with_options(
        &mut no_reader,
        &BatchSpec {
            actions: vec![
                BatchAction::Tap {
                    x: 100.0,
                    y: 100.0,
                    normalized: false,
                    hold_ms: None,
                },
                BatchAction::TapText {
                    text: "7".into(),
                    exact: None,
                    same_screen: None,
                },
            ],
            return_screen: false,
            include_screenshot: false,
        },
    )
    .await
    .unwrap_err();
    assert!(matches!(preflight_err, BatchError::InvalidAction(_)));
    assert!(
        no_reader.state().ops.is_empty(),
        "preflight must reject tap_text before step 0 runs"
    );
}

#[tokio::test]
async fn tap_text_presend_vs_postsend_rules() {
    let display = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();

    let snap = button("전송", 320.0, 780.0);
    let mut driver = FakePhone::showing(display, vec![snap]);
    let spec = BatchSpec {
        actions: vec![BatchAction::TapText {
            text: "전송".into(),
            exact: Some(true),
            same_screen: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };

    let first = execute_batch_with_options(&mut driver, &spec)
        .await
        .unwrap();
    assert_eq!(first.executed, 1);
    assert_eq!(driver.state().taps(), 1);
    assert_eq!(driver.state().screen_reads, 1);

    let display2 = parse_display_info(&display_plist([1206, 2622], "rot0", "rot0", 3.0)).unwrap();
    let mut recon = FakePhone::showing(display2.clone(), vec![button("보내기", 300.0, 700.0)]);
    recon
        .state()
        .prepare_errors
        .push_back(Some(BatchError::Driver(
            "HID surface list failed: broken pipe".into(),
        )));
    recon.state().prepare_errors.push_back(None);
    let presend_spec = BatchSpec {
        actions: vec![BatchAction::TapText {
            text: "보내기".into(),
            exact: Some(true),
            same_screen: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };
    let ok = execute_batch_with_options(&mut recon, &presend_spec)
        .await
        .unwrap();
    assert_eq!(ok.executed, 1);
    assert_eq!(recon.state().reconnects, 1);
    assert_eq!(recon.state().screen_reads, 1);
    assert_eq!(recon.state().taps(), 1);

    let mut postsend = FakePhone::showing(display2, vec![button("보내기", 300.0, 700.0)]);
    postsend.state().fail_touch_at = Some(0);
    let postsend_spec = BatchSpec {
        actions: vec![BatchAction::TapText {
            text: "보내기".into(),
            exact: Some(true),
            same_screen: None,
        }],
        return_screen: false,
        include_screenshot: false,
    };
    let post_err = execute_batch_with_options(&mut postsend, &postsend_spec)
        .await
        .unwrap_err();
    assert!(matches!(
        post_err,
        BatchError::ActionFailed {
            executed: 0,
            delivery_uncertain: true,
            ..
        }
    ));
    assert_eq!(postsend.state().reconnects, 0);
}

#[tokio::test]
async fn control_ctl_notify_subcommand_delivers_and_reports_errors() {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let server = tokio::spawn(async move {
        let responses = [
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":11111,\"peak_footprint\":22222}\n",
            "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":false,\"error\":\"notifications_denied\",\"footprint\":11111,\"peak_footprint\":22222}\n",
        ];
        for response in responses {
            let (stream, _) = listener.accept().await.unwrap();
            let (read_half, mut write_half) = stream.into_split();
            let mut br = BufReader::new(read_half);
            let mut req_line = String::new();
            br.read_line(&mut req_line).await.unwrap();
            assert!(req_line.starts_with("POST /proxy/notify HTTP/1.1"));
            let mut content_len = 0usize;
            loop {
                let mut hdr = String::new();
                let n = br.read_line(&mut hdr).await.unwrap();
                if n == 0 || hdr == "\r\n" || hdr == "\n" {
                    break;
                }
                if let Some(v) = hdr.strip_prefix("Content-Length:") {
                    content_len = v.trim().parse().unwrap();
                }
            }
            let mut body = vec![0u8; content_len];
            br.read_exact(&mut body).await.unwrap();
            let parsed: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(parsed["id"], "cli-test-1");
            assert_eq!(parsed["kind"], "decision");
            assert_eq!(parsed["agent_id"], "alpha");
            write_half.write_all(response.as_bytes()).await.unwrap();
            let _ = write_half.shutdown().await;
        }
    });

    let bin = env!("CARGO_BIN_EXE_control-ctl");
    let ok_out = tokio::process::Command::new(bin)
        .args([
            "notify",
            "--proxy-addr",
            &addr,
            "--proxy-token",
            "unit-test-token",
            "--id",
            "cli-test-1",
            "--kind",
            "decision",
            "--agent-id",
            "alpha",
            "--title",
            "Staging Check",
            "--body",
            "Delivered from appex",
        ])
        .output()
        .await
        .unwrap();
    assert!(
        ok_out.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&ok_out.stderr)
    );
    let ok_json: serde_json::Value = serde_json::from_slice(&ok_out.stdout).unwrap();
    assert_eq!(ok_json["ok"], true);
    assert_eq!(ok_json["delivered"], true);
    assert_eq!(ok_json["footprint"], 11111);
    assert_eq!(ok_json["peak_footprint"], 22222);

    let err_out = tokio::process::Command::new(bin)
        .args([
            "notify",
            "--proxy-addr",
            &addr,
            "--proxy-token",
            "unit-test-token",
            "--id",
            "cli-test-1",
            "--kind",
            "decision",
            "--agent-id",
            "alpha",
            "--title",
            "Staging Check",
            "--body",
            "Delivered from appex",
        ])
        .output()
        .await
        .unwrap();
    assert!(!err_out.status.success());
    let err_json: serde_json::Value = serde_json::from_slice(&err_out.stderr).unwrap();
    assert_eq!(err_json["ok"], false);
    assert_eq!(err_json["error"], "notifications_denied");

    server.await.unwrap();
}

#[test]
fn key_action_accepts_key_alias_and_parse_json_reports_field_errors() {
    let aliased = BatchInput::parse_json(r#"[{"op":"key","key":"return"}]"#).unwrap();
    assert_eq!(
        aliased.into_actions(),
        vec![BatchAction::Key {
            name: "return".into(),
        }]
    );

    let wrapped = BatchInput::parse_json(
        r#"{"actions":[{"op":"key","key":"command+t"}],"return_screen":false}"#,
    )
    .unwrap();
    let spec = wrapped.into_spec();
    assert!(!spec.return_screen);
    assert_eq!(
        spec.actions,
        vec![BatchAction::Key {
            name: "command+t".into(),
        }]
    );

    let err = BatchInput::parse_json(r#"[{"op":"key","bogus":"return"}]"#)
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("bogus") || err.contains("name"),
        "expected descriptive serde field error, got: {err}"
    );

    let extra_top =
        BatchInput::parse_json(r#"{"actions":[{"op":"home"}],"udid":"ignored"}"#).unwrap();
    assert_eq!(extra_top.into_actions(), vec![BatchAction::Home {}]);
}

enum HoldAnswer {
    Out(String),
    Fail(&'static str),
    HangUp,
}

struct FakeHold {
    dir: TempDir,
    commands: Arc<Mutex<Vec<String>>>,
    server: tokio::task::JoinHandle<()>,
}

impl FakeHold {
    fn start(
        mut answer: impl FnMut(&[String], usize) -> Option<HoldAnswer> + Send + 'static,
    ) -> Self {
        let dir = tempfile::Builder::new()
            .prefix("hold")
            .tempdir_in("/tmp")
            .unwrap();
        let listener = tokio::net::UnixListener::bind(dir.path().join("hold.sock")).unwrap();
        let commands = Arc::new(Mutex::new(Vec::new()));
        let log = commands.clone();
        let server = tokio::spawn(async move {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut raw = Vec::new();
                let args: Vec<String> = loop {
                    let mut chunk = [0u8; 4096];
                    let n = stream.read(&mut chunk).await.unwrap();
                    assert!(n > 0, "client closed before a whole command");
                    raw.extend_from_slice(&chunk[..n]);
                    if let Ok(args) = serde_json::from_slice(&raw) {
                        break args;
                    }
                };
                let line = args.join(" ");
                let seen = {
                    let mut log = log.lock().unwrap();
                    let seen = log.iter().filter(|old| **old == line).count();
                    log.push(line);
                    seen
                };
                let reply = answer(&args, seen).unwrap_or_else(|| {
                    HoldAnswer::Out(match args[0].as_str() {
                        "display" => hold_display(0),
                        "observe" => hold_elements(&["Go"]),
                        _ => String::new(),
                    })
                });
                let body = match reply {
                    HoldAnswer::Out(out) => json!({"out": out, "err": ""}),
                    HoldAnswer::Fail(err) => json!({"out": "", "err": err}),
                    HoldAnswer::HangUp => continue,
                };
                stream
                    .write_all(format!("{body}\n").as_bytes())
                    .await
                    .unwrap();
            }
        });
        Self {
            dir,
            commands,
            server,
        }
    }

    fn sock(&self) -> String {
        self.dir
            .path()
            .join("hold.sock")
            .to_str()
            .unwrap()
            .to_owned()
    }

    fn commands(&self) -> Vec<String> {
        self.commands.lock().unwrap().clone()
    }

    async fn run(&self, args: &[&str]) -> (bool, serde_json::Value) {
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy.local_addr().unwrap().to_string();
        let sock = self.sock();
        let mut all = vec!["--hold-sock", &sock, "--proxy-addr", &proxy_addr];
        all.extend_from_slice(args);
        let result = run_control_ctl(&all).await;
        assert!(
            tokio::time::timeout(Duration::from_millis(20), proxy.accept())
                .await
                .is_err(),
            "control-ctl opened a competing proxy connection"
        );
        result
    }
}

impl Drop for FakeHold {
    fn drop(&mut self) {
        self.server.abort();
    }
}

async fn run_control_ctl(args: &[&str]) -> (bool, serde_json::Value) {
    let output = tokio::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .args(args)
        .env_remove("CONTROL_CTL_HOLD_SOCK")
        .env_remove("CONTROL_CTL_PROXY_ADDR")
        .env("CONTROL_CTL_PROXY_TOKEN", "tok")
        .env("MOBILE_CALL_BRIDGE_SCREENSHOT_CMD", "/usr/bin/false")
        .output()
        .await
        .unwrap();
    let raw = if output.status.success() {
        &output.stdout
    } else {
        &output.stderr
    };
    let body = serde_json::from_slice(raw)
        .unwrap_or_else(|err| panic!("{err}: {}", String::from_utf8_lossy(raw)));
    (output.status.success(), body)
}

fn hold_display(orientation: u16) -> String {
    json!({
        "udid": "UDID-A", "unique_id": "main", "width": 1206, "height": 2622, "scale": 3,
        "orientation": orientation, "native_orientation": 0,
    })
    .to_string()
}

fn hold_elements(labels: &[&str]) -> String {
    let elements: Vec<_> = labels
        .iter()
        .map(|label| json!({"type": "button", "label": label, "x": 201.0, "y": 437.0, "enabled": true}))
        .collect();
    json!({ "elements": elements }).to_string()
}

#[tokio::test]
async fn hold_display_matches_direct_output_shape() {
    let hold = FakeHold::start(|args, _| {
        (args[0] == "display").then(|| HoldAnswer::Out(hold_display(90)))
    });
    let (ok, body) = hold.run(&["display"]).await;
    assert!(ok, "{body}");
    assert_eq!(
        body,
        json!({
            "display_id": null,
            "unique_id": "main",
            "panel": {"width": 1206, "height": 2622, "rotation": 90},
            "native_orientation": 0,
            "current_orientation": 90,
            "scale_factor": 3.0,
            "displayed_pixels": [2622, 1206],
            "displayed_points": [874.0, 402.0],
        })
    );
    assert_eq!(hold.commands(), ["display"]);
}

#[tokio::test]
async fn hold_screenshot_returns_bytes_and_removes_the_exchange_file() {
    let shot_path = Arc::new(Mutex::new(String::new()));
    let seen_path = shot_path.clone();
    let hold = FakeHold::start(move |args, _| {
        if args[0] == "screenshot" {
            assert_eq!(args[1], "-out");
            fs::write(&args[2], b"png-bytes").unwrap();
            *seen_path.lock().unwrap() = args[2].clone();
        }
        None
    });
    let (ok, body) = hold.run(&["screenshot"]).await;
    assert!(ok, "{body}");
    assert_eq!(
        body,
        json!({"ok": true, "bytes": 9, "png_base64": "cG5nLWJ5dGVz"})
    );
    assert!(!std::path::Path::new(shot_path.lock().unwrap().as_str()).exists());

    let out = hold.dir.path().join("out.png");
    let (ok, body) = hold
        .run(&["screenshot", "--out", out.to_str().unwrap()])
        .await;
    assert!(ok, "{body}");
    assert_eq!(fs::read(out).unwrap(), b"png-bytes");
}

#[tokio::test]
async fn hold_batch_sends_every_action_as_one_ordered_command() {
    let mut pasted = Vec::new();
    let hold = FakeHold::start(move |args, _| match args[0].as_str() {
        "paste" => {
            pasted.push(args[1].clone());
            None
        }
        "observe" => {
            let shown: Vec<&str> = pasted.iter().map(String::as_str).collect();
            Some(HoldAnswer::Out(hold_elements(&shown)))
        }
        _ => None,
    });
    let batch = json!({
        "return_screen": false,
        "actions": [
            {"op": "open", "bundle_id": "com.example.app"},
            {"op": "open", "bundle_id": "com.apple.mobilesafari", "url": "http://example.org"},
            {"op": "tap", "x": 201.0, "y": 437.0},
            {"op": "double_tap", "x": 0.0, "y": 0.0},
            {"op": "long_press", "x": 402.0, "y": 874.0, "duration_ms": 900},
            {"op": "swipe", "from_x": 0.0, "from_y": 1.0, "to_x": 1.0, "to_y": 0.0, "normalized": true, "duration_ms": 9000},
            {"op": "type", "text": "안녕 \"a\""},
            {"op": "paste", "text": "b"},
            {"op": "key", "name": "cmd+A"},
            {"op": "home"},
            {"op": "wait", "ms": 1},
        ]
    });
    let (ok, body) = hold.run(&["batch", &batch.to_string()]).await;
    assert!(ok, "{body}");
    assert_eq!(body["ok"], true);
    assert_eq!(body["executed"], 11);
    assert_eq!(body["timings"]["typing"].as_array().unwrap().len(), 2);
    assert!(!body["timings"].to_string().contains("안녕"));
    assert_eq!(
        hold.commands(),
        [
            "display",
            "ready",
            "open com.example.app",
            "display",
            "ready",
            "open com.apple.mobilesafari https://example.org",
            "display",
            "ready",
            "panel_tap 32768 32768 150 1",
            "ready",
            "panel_tap 0 0 45 2",
            "ready",
            "panel_tap 65535 65535 900 1",
            "ready",
            "panel_swipe 0 65535 65535 0 5000 0",
            "observe -json",
            "ready",
            "paste 안녕 \"a\"",
            "observe -json",
            "observe -json",
            "ready",
            "paste b",
            "observe -json",
            "ready",
            "hid_key 4 -shift -command",
            "ready",
            "hid_key 11 -command",
            "keyboard_off",
        ]
    );
}

#[tokio::test]
async fn hold_tap_text_waits_and_trailing_screen_share_the_socket() {
    let hold = FakeHold::start(|args, seen| {
        (args[0] == "observe").then(|| {
            HoldAnswer::Out(hold_elements(match seen {
                0 => &["시작"],
                1 => &["불러오는 중"],
                2 => &["완료", "불러오는 중"],
                3..=5 => &["완료"],
                _ => &["다음 화면"],
            }))
        })
    });
    let batch = json!([
        {"op": "tap_text", "text": "시작"},
        {"op": "wait_for_text", "text": "완료"},
        {"op": "wait_for_text_gone", "text": "불러오는 중"},
        {"op": "wait_for_stable"},
        {"op": "tap", "x": 201.0, "y": 437.0},
    ]);
    let (ok, body) = hold.run(&["batch", &batch.to_string()]).await;
    assert!(ok, "{body}");
    assert_eq!(body["executed"], 5);
    assert_eq!(body["screen"]["elements"][0]["label"], "다음 화면");
    assert_eq!(body["screen"]["elements"][0]["x"], 201.0);
    assert_eq!(
        hold.commands(),
        [
            "display",
            "observe -json",
            "ready",
            "panel_tap 32768 32768 150 1",
            "observe -json",
            "observe -json",
            "observe -json",
            "observe -json",
            "observe -json",
            "ready",
            "panel_tap 32768 32768 150 1",
            "observe -json",
            "observe -json",
        ]
    );
}

#[tokio::test]
async fn hold_trailing_screen_can_include_a_screenshot() {
    let hold = FakeHold::start(|args, _| {
        if args[0] == "screenshot" {
            fs::write(&args[2], b"png").unwrap();
        }
        None
    });
    let (ok, body) = hold
        .run(&["batch", "--include-screenshot", r#"[{"op":"wait","ms":1}]"#])
        .await;
    assert!(ok, "{body}");
    let path = body["screen"]["screenshot_path"].as_str().unwrap();
    assert_eq!(fs::read(path).unwrap(), b"png");
    fs::remove_file(path).unwrap();
}

#[tokio::test]
async fn hold_open_setting_opens_the_screen_and_uses_the_new_orientation() {
    let hold = FakeHold::start(|args, seen| {
        (args[0] == "display")
            .then(|| HoldAnswer::Out(hold_display(if seen == 0 { 0 } else { 90 })))
    });
    let batch = json!({
        "return_screen": false,
        "actions": [
            {"op": "open_setting", "name": "wifi"},
            {"op": "tap", "x": 874.0, "y": 0.0},
        ],
    });
    let (ok, body) = hold.run(&["batch", &batch.to_string()]).await;
    assert!(ok, "{body}");
    assert_eq!(
        hold.commands(),
        [
            "display",
            "ready",
            "open com.apple.Preferences prefs:root=WIFI",
            "display",
            "ready",
            "panel_tap 0 0 150 1",
        ]
    );
}

#[tokio::test]
async fn hold_mid_batch_failures_report_progress_and_delivery() {
    let batch = json!([
        {"op": "tap", "x": 0.0, "y": 0.0},
        {"op": "tap", "x": 201.0, "y": 437.0},
        {"op": "home"},
    ])
    .to_string();

    let rejected = FakeHold::start(|args, _| {
        (args.join(" ") == "panel_tap 32768 32768 150 1").then_some(HoldAnswer::Fail("dropped"))
    });
    let dropped = FakeHold::start(|args, _| {
        (args.join(" ") == "panel_tap 32768 32768 150 1").then_some(HoldAnswer::HangUp)
    });
    let unavailable = FakeHold::start(|args, seen| {
        (args[0] == "ready" && seen == 1).then_some(HoldAnswer::Fail("no hold"))
    });
    for (hold, uncertain, reason) in [
        (rejected, true, "dropped"),
        (dropped, true, "socket closed without a reply"),
        (unavailable, false, "no hold"),
    ] {
        let (ok, body) = hold.run(&["batch", &batch]).await;
        assert!(!ok);
        assert_eq!(body["ok"], false);
        assert_eq!(body["executed"], 1);
        assert_eq!(body["failed_index"], 1);
        assert_eq!(body["delivery_uncertain"], uncertain, "{body}");
        assert!(body["error"].as_str().unwrap().contains(reason), "{body}");
        assert!(!hold.commands().iter().any(|c| c.starts_with("hid_key")));
    }
}

#[tokio::test]
async fn hold_session_reports_a_socket_that_closes_between_actions() {
    let hold = FakeHold::start(|_, _| None);
    let sock = hold.dir.path().join("hold.sock");
    let mut session = HoldSession::connect(&sock).await.unwrap().unwrap();
    hold.server.abort();
    while tokio::net::UnixStream::connect(&sock).await.is_ok() {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    let actions = [BatchAction::Home {}];
    let err = execute_batch(&mut session, &actions).await.unwrap_err();
    let body = err.failure_payload();
    assert_eq!(body["executed"], 0);
    assert_eq!(body["delivery_uncertain"], false);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .contains("socket connect failed")
    );
    let err = HoldSession::connect(&sock).await.err().unwrap();
    assert!(err.to_string().contains("socket connect failed"), "{err}");
    let (ok, body) = hold.run(&["display", "UDID-A"]).await;
    assert!(!ok);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .contains("socket connect failed"),
        "{body}"
    );
    fs::remove_file(&sock).unwrap();
    assert!(HoldSession::connect(&sock).await.unwrap().is_none());
}

#[tokio::test]
async fn hold_socket_lost_after_ready_reports_whether_the_action_was_sent() {
    for (vanish_on, action, uncertain) in [
        ("ready", r#"{"op":"tap","x":201.0,"y":437.0}"#, false),
        (
            "ready",
            r#"{"op":"open","bundle_id":"com.example.app"}"#,
            false,
        ),
        (
            "open",
            r#"{"op":"open","bundle_id":"com.example.app"}"#,
            true,
        ),
    ] {
        let sock = Arc::new(Mutex::new(std::path::PathBuf::new()));
        let doomed = sock.clone();
        let hold = FakeHold::start(move |args, _| {
            if args[0] == vanish_on {
                fs::remove_file(doomed.lock().unwrap().as_path()).unwrap();
            }
            None
        });
        *sock.lock().unwrap() = hold.sock().into();
        let (ok, body) = hold.run(&["batch", &format!("[{action}]")]).await;
        assert!(!ok);
        assert_eq!(body["executed"], 0);
        assert_eq!(body["delivery_uncertain"], uncertain, "{body}");
        assert!(
            body["error"]
                .as_str()
                .unwrap()
                .contains("socket connect failed"),
            "{body}"
        );
        assert!(!hold.commands().iter().any(|c| c.starts_with("panel_tap")));
    }
}

#[tokio::test]
async fn launch_no_activate_never_attaches_beside_a_present_hold_socket() {
    let hold = FakeHold::start(|_, _| None);
    let launch = ["launch-no-activate", "UDID-A", "com.example.app", "{}"];
    let (ok, body) = hold.run(&launch).await;
    assert!(!ok);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .contains("while ios-hold is running"),
        "{body}"
    );
    assert_eq!(hold.commands(), ["display"]);

    hold.server.abort();
    while tokio::net::UnixStream::connect(hold.sock()).await.is_ok() {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    let (ok, body) = hold.run(&launch).await;
    assert!(!ok);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .contains("socket connect failed"),
        "{body}"
    );
}

#[tokio::test]
async fn hold_with_a_broken_display_never_falls_back_to_the_proxy() {
    for answer in ["", "fail"] {
        let hold = FakeHold::start(move |args, _| {
            (args[0] == "display").then_some(if answer.is_empty() {
                HoldAnswer::HangUp
            } else {
                HoldAnswer::Fail("no hold")
            })
        });
        let (ok, body) = hold.run(&["display"]).await;
        assert!(!ok);
        assert!(
            body["error"].as_str().unwrap().contains("ios-hold display"),
            "{body}"
        );
    }
}

#[tokio::test]
async fn hold_socket_for_another_device_is_refused() {
    let hold = FakeHold::start(|_, _| None);
    let sock = hold.sock();
    let (ok, body) = run_control_ctl(&["--hold-sock", &sock, "display", "UDID-B"]).await;
    assert!(!ok);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .contains("serves UDID-A, not UDID-B")
    );
    let (ok, _) = run_control_ctl(&["--hold-sock", &sock, "display", "UDID-A"]).await;
    assert!(ok);
    let batch = r#"[{"op":"home"}]"#;
    for args in [
        &["display", "UDID-B"][..],
        &["screenshot", "UDID-B"],
        &["batch", "UDID-B", batch],
        &["launch-no-activate", "UDID-B", "com.example.app", "{}"],
    ] {
        let (ok, body) = hold.run(args).await;
        assert!(!ok);
        assert!(
            body["error"]
                .as_str()
                .unwrap()
                .contains("serves UDID-A, not UDID-B"),
            "{body}"
        );
    }
    assert!(hold.commands().iter().all(|command| command == "display"));
    let (ok, _) = hold.run(&["display", "UDID-A"]).await;
    assert!(ok);
}

#[tokio::test]
async fn absent_hold_socket_falls_back_only_when_another_target_is_given() {
    let dir = TempDir::new().unwrap();
    let sock = dir.path().join("missing.sock");
    let sock = sock.to_str().unwrap();
    let batch = r#"[{"op":"home"}]"#;
    for args in [&["display"][..], &["screenshot"], &["batch", batch]] {
        let mut all = vec!["--hold-sock", sock];
        all.extend_from_slice(args);
        let (ok, body) = run_control_ctl(&all).await;
        assert!(!ok);
        assert!(
            body["error"].as_str().unwrap().contains("not listening"),
            "{body}"
        );
    }

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let proxy = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0u8; 256];
        let n = socket.read(&mut request).await.unwrap();
        assert!(String::from_utf8_lossy(&request[..n]).contains("attach"));
        socket
            .write_all(b"{\"error\":\"inner_unavailable\"}\n")
            .await
            .unwrap();
    });
    let (ok, body) =
        run_control_ctl(&["--hold-sock", sock, "--proxy-addr", &addr, "display"]).await;
    proxy.await.unwrap();
    assert!(!ok);
    assert_eq!(body["code"], "inner_unavailable");
}

#[test]
fn screen_text_is_tappable_only_when_it_matches_the_display() {
    let display = DisplayMetrics {
        display_id: Some(1),
        unique_id: None,
        panel: Panel {
            width: 1170,
            height: 2532,
            rotation: 0,
        },
        native_orientation: 0,
        current_orientation: 0,
        scale_factor: 3.0,
    };
    let element = |kind, label: &str, center, enabled| Element {
        kind,
        label: label.into(),
        value: None,
        center,
        enabled,
        focused: false,
    };
    let screen = |width, height| Screen {
        app: 1,
        width,
        height,
        elements: vec![
            element("Text", "확인", Some((50.0, 100.0)), true),
            element("Button", "확인", Some((60.0, 200.0)), true),
            element("Button", "취소", None, false),
        ],
    };

    let upright = snapshot_of(screen(390.0, 844.0), &display).unwrap();
    let hit = resolve_tap_text(&upright, &display, "확인", None).unwrap();
    assert_eq!((hit.role.as_str(), hit.x, hit.y), ("Button", 60.0, 200.0));
    assert_eq!(upright.elements[2].enabled, Some(false));
    assert!(upright.contains_text("취소", true));
    assert!(matches!(
        resolve_tap_text(&upright, &display, "취소", None),
        Err(BatchError::TapTextNotFound { .. })
    ));

    let turned = snapshot_of(screen(844.0, 390.0), &display).unwrap();
    assert!(turned.contains_text("확인", true));
    assert!(matches!(
        resolve_tap_text(&turned, &display, "확인", None),
        Err(BatchError::TapTextNotFound { .. })
    ));
}

#[tokio::test]
async fn a_call_from_another_device_never_uses_the_hold_or_screenshot_setup() {
    let hold = FakeHold::start(|_, _| None);
    let sock = hold.sock();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let tablet = tokio::spawn(async move {
        for _ in 0..3 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0u8; 256];
            let n = socket.read(&mut request).await.unwrap();
            assert!(String::from_utf8_lossy(&request[..n]).contains("attach"));
            socket
                .write_all(b"{\"error\":\"inner_unavailable\"}\n")
                .await
                .unwrap();
        }
    });
    let call = json!({ "addresses": [addr], "only": false }).to_string();
    let target = ["--hold-sock", &sock, "--call-device", &call];
    for args in [
        &["display", "UDID-A"][..],
        &["batch", "UDID-A", r#"[{"op":"home"}]"#],
        &["launch-no-activate", "UDID-A", "com.example.app", "{}"],
    ] {
        let (ok, body) = run_control_ctl(&[&target[..], args].concat()).await;
        assert!(!ok);
        assert_eq!(body["code"], "inner_unavailable", "{body}");
    }
    tablet.await.unwrap();

    let unknown = r#"{"addresses":[],"only":false}"#;
    let target = ["--hold-sock", &sock, "--call-device", unknown];
    let (ok, body) = run_control_ctl(&[&target[..], &["display"]].concat()).await;
    assert!(!ok);
    assert_eq!(body["code"], "call_device_unknown", "{body}");
    assert!(hold.commands().is_empty());

    let only = json!({ "addresses": [addr], "only": true }).to_string();
    let target = ["--hold-sock", &sock, "--call-device", &only];
    let (ok, body) = run_control_ctl(&[&target[..], &["display"]].concat()).await;
    assert!(ok, "{body}");
    assert_eq!(hold.commands(), ["display"]);
}
