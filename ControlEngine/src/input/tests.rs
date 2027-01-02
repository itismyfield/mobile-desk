use super::*;
use serde_json::{Value, json};

fn panel(rotation: u16) -> Panel {
    Panel {
        width: 600,
        height: 800,
        rotation,
    }
}
fn bytes(step: Value) -> Vec<u8> {
    serde_json::to_vec(&json!({"step":step,"resolved_bundle_id":null,"panel":panel(0)})).unwrap()
}
fn run(mut step: Value) -> Run {
    let id = Uuid::new_v4();
    step["id"] = json!(id);
    Run::parse(&bytes(step), id).unwrap()
}

#[test]
fn d18_inverse_rotation() {
    for (angle, point, origin, corner) in [
        (0, (13107, 45875), (0, 0), (65535, 65535)),
        (90, (45875, 52428), (0, 65535), (65535, 0)),
        (180, (52428, 19661), (65535, 65535), (0, 0)),
        (270, (19661, 13107), (65535, 0), (0, 65535)),
    ] {
        let p = panel(angle);
        assert_eq!(p.point(0.2, 0.7), Ok(point));
        assert_eq!(p.point(0., 0.), Ok(origin));
        assert_eq!(p.point(1., 1.), Ok(corner));
        assert_eq!(p.point(0.5, 0.5), Ok((32768, 32768)));
        assert_eq!(
            p.displayed_size().unwrap(),
            if angle % 180 == 0 {
                (600, 800)
            } else {
                (800, 600)
            }
        );
    }
    for bad in [-0.1, 1.1, f64::NAN, f64::INFINITY] {
        assert_eq!(panel(0).point(bad, 0.), Err(Invalid))
    }
    assert_eq!(panel(45).point(0., 0.), Err(Invalid));
}
#[test]
fn invalid_values() {
    let id = Uuid::new_v4();
    for mut step in [
        json!({"type":"tap","x":1.1,"y":0}),
        json!({"type":"tap","x":"0","y":0}),
        json!({"type":"tap","x":0,"y":0,"grant_id":id}),
        json!({"type":"drag","from_x":0,"from_y":0,"to_x":0,"to_y":0,"duration_ms":20}),
        json!({"type":"swipe","from_x":0,"from_y":0,"to_x":1,"to_y":0,"duration_ms":0}),
        json!({"type":"home","code":1}),
        json!({"type":"type_text","field":"field","length":2}),
        json!({"type":"delete","field":"field","count":0}),
        json!({"type":"delete","field":"field","count":-1}),
        json!({"type":"wait","milliseconds":100}),
        json!({"type":"enter","field":" "}),
    ] {
        step["id"] = json!(id);
        assert!(Run::parse(&bytes(step), id).is_err())
    }
    for s in [
        "",
        "a\0b",
        "a\u{7f}",
        "a\u{0007}",
        "a\u{0085}",
        &"x".repeat(4097),
    ] {
        assert!(
            Run::parse(
                &bytes(json!({"id":id,"type":"type_text","field":"field","text":s})),
                id
            )
            .is_err()
        )
    }
    for ok in ["Hello한", "안녕하세요\n반갑습니다\t!", "a🦀", "Z\u{301}"] {
        let _ = run(json!({"type":"type_text","field":"field","text":ok}));
    }
    let _ = run(json!({"type":"type_text","field":"field","text":"📝".repeat(1024)}));
    let duplicate = format!(
        r#"{{"step":{{"id":"{id}","type":"tap","x":0,"x":0.5,"y":0}},"resolved_bundle_id":null,"panel":{{"width":1,"height":2,"rotation":0}}}}"#
    );
    assert!(Run::parse(duplicate.as_bytes(), id).is_err());
}

#[test]
fn plans_are_validated_as_a_whole() {
    let id = Uuid::new_v4();
    let mut v = json!({"type":"control.steps","version":2,"request_id":"q","target_app":"메모","screen_revision":1,
        "steps":[{"type":"type_text","id":id,"field":"f","text":"a".repeat(1024)},{"type":"type_text","id":Uuid::new_v4(),"field":"f","text":"a".repeat(1024)}]});
    let valid = |v: &Value| Plan::parse(&serde_json::to_vec(v).unwrap()).is_ok();
    assert!(valid(&v));
    v["steps"][1]["text"] = json!("b".repeat(4096));
    assert!(valid(&v));
    v["steps"][1]["text"] = json!("b".repeat(4097));
    assert!(!valid(&v));
    v["steps"][1] = json!({"type":"home","id":id});
    assert!(!valid(&v));
    v["steps"][1]["id"] = json!(Uuid::new_v4());
    assert!(valid(&v));
    v["steps"].as_array_mut().unwrap().reverse();
    assert!(valid(&v));
    for bad in [
        "https://",
        "https:///example.org",
        "https://a@host/",
        "https://@host",
        "https://a b/",
        "http://host",
        "file:///path",
        "/path",
        "https://a\\b",
    ] {
        assert!(!https(bad))
    }
    assert!(https("https://example.org/a?q=1#b"));
}

#[test]
fn open_setting_matches_the_shared_fixture() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../Bridge/tests/fixtures/settings_screens.json"
    ))
    .unwrap();
    assert_eq!(fixture["receiver_bundle_id"], SETTINGS_BUNDLE);
    let expected: Vec<_> = fixture["screens"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| (s["name"].as_str().unwrap(), s["url"].as_str().unwrap()))
        .collect();
    assert_eq!(expected, SETTINGS_SCREENS);
    let id = Uuid::new_v4();
    let request = |step: Value, bundle: Option<&str>| {
        serde_json::to_vec(&json!({"step":step,"resolved_bundle_id":bundle,"panel":panel(0)}))
            .unwrap()
    };
    let setting = |name: &str| json!({"type":"open_setting","id":id,"name":name});
    for (name, url) in expected {
        for bundle in [None, Some(SETTINGS_BUNDLE)] {
            let run = Run::parse(&request(setting(name), bundle), id).unwrap();
            assert_eq!(run.step.launch(), Some((SETTINGS_BUNDLE, Some(url))));
        }
        assert!(Run::parse(&request(setting(name), Some("com.example.Other")), id).is_err());
    }
    for name in fixture["rejected_names"].as_array().unwrap() {
        let step = setting(name.as_str().unwrap());
        assert!(Run::parse(&request(step, None), id).is_err(), "{name}");
    }
    for url in fixture["rejected_urls"].as_array().unwrap() {
        let step = json!({"type":"open_url","id":id,"receiver_name":"Settings","url":url});
        assert!(
            Run::parse(&request(step, Some(SETTINGS_BUNDLE)), id).is_err(),
            "{url}"
        );
    }
}

#[derive(Default)]
struct Mock {
    events: Vec<Event>,
    written: Arc<AtomicBool>,
    stall_after: Option<usize>,
    launch_reply: Option<Result<Delivery>>,
    cancel_on_press: Option<std::sync::Arc<Cancel>>,
    cancel_during_send: Option<std::sync::Arc<Cancel>>,
    pasteboard_writes: Vec<String>,
    pasteboard_fail: Option<crate::Status>,
    touch_panel_override: Option<Panel>,
}
impl Driver for Mock {
    fn touch_panel(&self) -> Result<Panel> {
        Ok(self.touch_panel_override.unwrap_or_else(|| panel(0)))
    }

    fn ready(&self) -> Result<()> {
        Ok(())
    }
    fn write_flag(&self) -> Option<Arc<AtomicBool>> {
        Some(self.written.clone())
    }
    async fn set_pasteboard(&mut self, text: &str) -> Result<()> {
        if let Some(err) = self.pasteboard_fail {
            return Err(err);
        }
        self.pasteboard_writes.push(text.to_string());
        Ok(())
    }
    async fn send(&mut self, event: Event) -> Result<Delivery> {
        if self.stall_after == Some(self.events.len()) {
            std::future::pending::<()>().await;
        }
        self.written.store(true, Ordering::Relaxed);
        if let Some(stop) = self.cancel_during_send.take() {
            stop.cancel();
            tokio::task::yield_now().await;
        }
        self.events.push(event);
        if event == Event::Key(COMMAND, true)
            && let Some(stop) = self.cancel_on_press.take()
        {
            tokio::spawn(async move {
                tokio::task::yield_now().await;
                stop.cancel()
            });
        }
        if event == Event::Launch {
            self.launch_reply.unwrap_or(Ok(Delivery::Accepted))
        } else {
            Ok(Delivery::Submitted)
        }
    }
}
fn executor<'a>(stop: &'a Cancel, d: &'a mut Delivery) -> Execution<'a, Mock> {
    Execution {
        driver: Mock::default(),
        stop,
        deadline: Deadline::after(3_000_000_000),
        delivery: d,
    }
}
#[tokio::test]
async fn tap_limits_hid_to_two_seconds_and_preserves_an_earlier_deadline() {
    let stop = Cancel::default();
    for remaining in [3_000_000_000, 500_000_000] {
        let mut delivery = Delivery::NotSent;
        let mut exec = executor(&stop, &mut delivery);
        let original = Deadline::after(remaining);
        exec.deadline = original;
        let earliest = original.cap(2000);
        exec.run(&run(json!({"type":"tap","x":0,"y":0})))
            .await
            .unwrap();
        assert!((earliest..=original.cap(2000)).contains(&exec.deadline));
        assert_eq!(exec.driver.events.len(), 2);
    }
}

#[tokio::test]
async fn d39_no_replay_after_hid_submission() {
    let a = run(json!({"type":"tap","x":0.5,"y":0.0}));
    let b = run(json!({"type":"home"}));
    let mut delivery = Delivery::NotSent;
    let stop = Cancel::default();
    let mut exec = executor(&stop, &mut delivery);
    exec.run(&a).await.unwrap();
    assert_eq!(*exec.delivery, Delivery::Submitted);
    exec.run(&b).await.unwrap();
    assert_eq!(*exec.delivery, Delivery::Submitted);
    assert_eq!(exec.run(&a).await, Err(Blocked));
    assert_eq!(*exec.delivery, Delivery::NotSent);
    assert_eq!(
        exec.driver.events,
        [
            Event::Contact((32768, 0), true),
            Event::Contact((32768, 0), false),
            Event::Key(0xe3, true),
            Event::Key(0x0b, true),
            Event::Key(0x0b, false),
            Event::Key(0xe3, false)
        ]
    );
}

#[tokio::test]
async fn d39_concurrent_same_step() {
    let a = run(json!({"type":"tap","x":0,"y":0}));
    let attempt = || async {
        executor(&Cancel::default(), &mut Delivery::NotSent)
            .run(&a)
            .await
    };
    let (one, two) = tokio::join!(attempt(), attempt());
    assert!(matches!(
        (one, two),
        (Ok(()), Err(Blocked)) | (Err(Blocked), Ok(()))
    ));
}

#[tokio::test]
async fn cancelled_or_expired_write_preserves_prior_progress() {
    for (sent, expected) in [
        (0, Delivery::NotSent),
        (1, Delivery::Uncertain),
        (2, Delivery::Uncertain),
    ] {
        for error in [Cancelled, Expired] {
            let stop = Cancel::default();
            let mut delivery = Delivery::NotSent;
            let mut exec = executor(&stop, &mut delivery);
            exec.driver.stall_after = Some(sent);
            let step = run(json!({"type":"type_text","field":"f","text":"안녕"}));
            if error == Expired {
                exec.deadline = Deadline::after(250_000_000);
            }
            let cancel = async {
                if error == Cancelled {
                    tokio::task::yield_now().await;
                    stop.cancel();
                }
            };
            let (result, ()) = tokio::join!(biased; exec.run(&step), cancel);
            assert_eq!(result, Err(error));
            assert_eq!(exec.driver.events.len(), sent);
            assert_eq!(exec.driver.pasteboard_writes, ["안녕"]);
            assert_eq!(delivery, expected);
        }
    }
}

#[tokio::test]
async fn launch_requires_an_intact_reply() {
    for (reply, expected, status) in [
        (Err(Transport), Delivery::Uncertain, Transport),
        (Err(Protocol), Delivery::Uncertain, Protocol),
        (Ok(Delivery::Failed), Delivery::Failed, Protocol),
    ] {
        let stop = Cancel::default();
        let mut delivery = Delivery::NotSent;
        let mut exec = executor(&stop, &mut delivery);
        exec.driver.launch_reply = Some(reply);
        let step = run(json!({"type":"open_app","app_name":"Example"}));
        assert_eq!(exec.run(&step).await, Err(status));
        assert_eq!(exec.driver.events, [Event::Launch]);
        assert_eq!(delivery, expected);
    }
}

#[tokio::test]
async fn d59_cancel_home_release_only() {
    let mut delivery = Delivery::NotSent;
    let stop = std::sync::Arc::new(Cancel::default());
    let mut exec = executor(&stop, &mut delivery);
    exec.driver.cancel_on_press = Some(stop.clone());
    assert_eq!(exec.run(&run(json!({"type":"home"}))).await, Err(Cancelled));
    assert_eq!(
        exec.driver.events,
        [Event::Key(0xe3, true), Event::Key(0xe3, false)]
    );
    assert_eq!(delivery, Delivery::Uncertain);
}

#[tokio::test]
async fn release_once_on_inflight_cancel() {
    for (step, down, up) in [
        (
            json!({"type":"home"}),
            Event::Key(0xe3, true),
            Event::Key(0xe3, false),
        ),
        (
            json!({"type":"tap","x":0.5,"y":0}),
            Event::Contact((32768, 0), true),
            Event::Contact((32768, 0), false),
        ),
        (
            json!({"type":"enter","field":"f"}),
            Event::Key(0x28, true),
            Event::Key(0x28, false),
        ),
    ] {
        let stop = std::sync::Arc::new(Cancel::default());
        let mut delivery = Delivery::NotSent;
        let mut exec = executor(&stop, &mut delivery);
        exec.driver.cancel_during_send = Some(stop.clone());
        assert_eq!(exec.run(&run(step)).await, Err(Cancelled));
        assert_eq!(exec.driver.events, [down, up]);
        assert_eq!(delivery, Delivery::Uncertain);
    }
}

#[tokio::test]
async fn pasteboard_failure_before_command_v_stays_not_sent() {
    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    exec.driver.pasteboard_fail = Some(Unsupported);
    let step = run(json!({"type":"type_text","field":"f","text":"한글 테스트"}));
    assert_eq!(exec.run(&step).await, Err(Unsupported));
    assert!(exec.driver.events.is_empty());
    assert_eq!(delivery, Delivery::NotSent);
}

#[tokio::test]
async fn swipe_and_paste_work_with_landscape_device_and_portrait_app_panel() {
    let device_panel = Panel {
        width: 2752,
        height: 2064,
        rotation: 270,
    };
    let portrait_app_step = |step: Value, bundle: Option<&str>| {
        let id = Uuid::new_v4();
        let mut s = step;
        s["id"] = json!(id);
        let payload = serde_json::to_vec(&json!({
            "step": s,
            "resolved_bundle_id": bundle,
            "panel": {"width": 2064, "height": 2752, "rotation": 0}
        }))
        .unwrap();
        Run::parse(&payload, id).unwrap()
    };

    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    exec.driver.touch_panel_override = Some(device_panel);
    let swipe = portrait_app_step(
        json!({"type":"swipe","from_x":0.25,"from_y":0.25,"to_x":0.75,"to_y":0.75,"duration_ms":32}),
        None,
    );
    exec.run(&swipe).await.unwrap();
    assert_eq!(*exec.delivery, Delivery::Submitted);
    let expected_start = device_panel.point(0.25, 0.25).unwrap();
    let expected_end = device_panel.point(0.75, 0.75).unwrap();
    assert_eq!(
        exec.driver.events.first(),
        Some(&Event::Contact(expected_start, true))
    );
    assert_eq!(
        exec.driver.events.last(),
        Some(&Event::Contact(expected_end, false))
    );

    let paste = portrait_app_step(
        json!({"type":"type_text","field":"f","text":"서울 날씨"}),
        None,
    );
    exec.run(&paste).await.unwrap();
    assert_eq!(*exec.delivery, Delivery::Submitted);
    assert_eq!(exec.driver.pasteboard_writes, ["서울 날씨"]);

    let open = portrait_app_step(
        json!({"type":"open_app","app_name":"계산기"}),
        Some("com.apple.calculator"),
    );
    exec.run(&open).await.unwrap();
    assert_eq!(*exec.delivery, Delivery::Accepted);
}

#[tokio::test]
async fn keys_launch_and_motion() {
    let mut d = Delivery::NotSent;
    let stop = Cancel::default();
    let mut exec = executor(&stop, &mut d);
    for s in [
        json!({"type":"type_text","field":"f","text":"안녕 A!"}),
        json!({"type":"enter","field":"f"}),
        json!({"type":"delete","field":"f","count":2}),
    ] {
        exec.run(&run(s)).await.unwrap();
    }
    assert_eq!(exec.driver.pasteboard_writes, ["안녕 A!"]);
    assert_eq!(
        exec.driver.events[..4],
        [
            Event::Key(0xe3, true),
            Event::Key(0x19, true),
            Event::Key(0x19, false),
            Event::Key(0xe3, false),
        ]
    );
    for (code, count) in [(0xe3, 1), (0x19, 1), (42, 2), (40, 1)] {
        assert_eq!(
            exec.driver
                .events
                .iter()
                .filter(|&&e| e == Event::Key(code, true))
                .count(),
            count
        );
    }
    for kind in ["swipe", "drag"] {
        exec.driver.events.clear();
        exec.run(&run(
            json!({"type":kind,"from_x":0.0,"from_y":1.0,"to_x":1.0,"to_y":0.0,"duration_ms":32}),
        ))
        .await
        .unwrap();
        assert_eq!(
            exec.driver.events,
            [
                Event::Contact((0, 65535), true),
                Event::Contact((32768, 32768), true),
                Event::Contact((65535, 0), true),
                Event::Contact((65535, 0), false)
            ]
        );
    }
    for step in [
        json!({"type":"open_app","app_name":"test!"}),
        json!({"type":"open_url","receiver_name":"receiver","url":"https://example.org/"}),
        json!({"type":"open_setting","name":"wifi"}),
    ] {
        let mut launch = run(step);
        launch.resolved_bundle_id = Some("com.example.test".into());
        exec.run(&launch).await.unwrap();
        assert_eq!(*exec.delivery, Delivery::Accepted)
    }
}

#[tokio::test]
async fn insufficient_time_for_drag_blocks_first_contact() {
    let drag = run(
        json!({"type":"drag","from_x":0.0,"from_y":1.0,"to_x":1.0,"to_y":0.0,"duration_ms":900}),
    );
    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    exec.deadline = Deadline::after(500_000_000);
    assert_eq!(exec.run(&drag).await, Err(Expired));
    assert!(exec.driver.events.is_empty());
    assert_eq!(delivery, Delivery::NotSent);
}

#[tokio::test]
async fn key_and_shortcut_reports() {
    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    for (name, code, modifier) in [
        ("escape", 0x29, None),
        ("left", 0x50, None),
        ("right", 0x4f, None),
        ("up", 0x52, None),
        ("down", 0x51, None),
        ("spotlight", 0x2c, Some(0xe3)),
        ("cmd+tab", 0x2b, Some(0xe3)),
        ("cmd+a", 0x04, Some(0xe3)),
        ("meta+1", 0x1e, Some(0xe3)),
        ("a", 0x04, None),
        ("1", 0x1e, None),
        ("!", 0x1e, Some(0xe1)),
    ] {
        exec.driver.events.clear();
        exec.run(&run(json!({"type":"key","name":name})))
            .await
            .unwrap();
        let mut keys = vec![Event::Key(code, true), Event::Key(code, false)];
        if let Some(key) = modifier {
            keys.insert(0, Event::Key(key, true));
            keys.push(Event::Key(key, false));
        }
        assert_eq!(exec.driver.events, keys);
    }
}

#[tokio::test]
async fn app_switcher_uses_bottom_edge_swipe_up_and_hold() {
    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    let started = std::time::Instant::now();
    exec.run(&run(json!({"type":"key","name":"app_switcher"})))
        .await
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(900));
    assert_eq!(*exec.delivery, Delivery::Submitted);
    assert_eq!(exec.driver.events.len(), 52);
    assert_eq!(
        exec.driver.events.first(),
        Some(&Event::Contact(panel(0).point(0.5, 0.999).unwrap(), true))
    );
    assert_eq!(
        exec.driver.events.last(),
        Some(&Event::Contact(panel(0).point(0.5, 0.60).unwrap(), false))
    );
}

#[tokio::test]
async fn app_switcher_cancel_during_end_hold_releases_endpoint() {
    let stop = Arc::new(Cancel::default());
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    let step = run(json!({"type":"key","name":"app_switcher"}));
    let (status, _) = tokio::join!(exec.run(&step), async {
        tokio::time::sleep(Duration::from_millis(860)).await;
        stop.cancel();
    });
    assert_eq!(status, Err(Cancelled));
    assert_eq!(*exec.delivery, Delivery::Uncertain);
    assert_eq!(
        exec.driver.events.last(),
        Some(&Event::Contact(panel(0).point(0.5, 0.60).unwrap(), false))
    );
}

#[tokio::test]
async fn cancel_long_press_releases_contact() {
    let stop = Arc::new(Cancel::default());
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    let step = run(json!({"type":"long_press","x":0.5,"y":0.25,"duration_ms":1000}));
    let (status, _) = tokio::join!(exec.run(&step), async {
        tokio::time::sleep(Duration::from_millis(20)).await;
        stop.cancel();
    });
    assert_eq!(status, Err(Cancelled));
    assert_eq!(
        exec.driver.events,
        [
            Event::Contact((32768, 16384), true),
            Event::Contact((32768, 16384), false)
        ]
    );
}

fn iphone_panel(rotation: u16) -> Panel {
    Panel {
        width: 1206,
        height: 2622,
        rotation,
    }
}

fn iphone_run(mut step: Value, rotation: u16) -> Run {
    let id = Uuid::new_v4();
    step["id"] = json!(id);
    let payload = serde_json::to_vec(&json!({
        "step": step,
        "resolved_bundle_id": null,
        "panel": iphone_panel(rotation)
    }))
    .unwrap();
    Run::parse(&payload, id).unwrap()
}

#[test]
fn iphone_pro_1206x2622_portrait_coordinates_across_rotations() {
    for (angle, origin, corner, off_center, size) in [
        (0, (0, 0), (65535, 65535), (16384, 49151), (1206, 2622)),
        (90, (0, 65535), (65535, 0), (49151, 49151), (2622, 1206)),
        (180, (65535, 65535), (0, 0), (49151, 16384), (1206, 2622)),
        (270, (65535, 0), (0, 65535), (16384, 16384), (2622, 1206)),
    ] {
        let p = iphone_panel(angle);
        assert_eq!(p.point(0.0, 0.0), Ok(origin));
        assert_eq!(p.point(1.0, 1.0), Ok(corner));
        assert_eq!(p.point(0.5, 0.5), Ok((32768, 32768)));
        assert_eq!(p.point(0.25, 0.75), Ok(off_center));
        assert_eq!(p.displayed_size(), Ok(size));
    }
}

#[tokio::test]
async fn iphone_pro_1206x2622_app_switcher_uses_device_panel_and_end_hold_cancel() {
    let device_rotated = iphone_panel(90);
    let expected_start = device_rotated.point(0.5, 0.999).unwrap();
    let expected_end = device_rotated.point(0.5, 0.60).unwrap();
    assert_eq!(expected_start, (65469, 32768));
    assert_eq!(expected_end, (39321, 32768));

    let stop = Cancel::default();
    let mut delivery = Delivery::NotSent;
    let mut exec = executor(&stop, &mut delivery);
    exec.driver.touch_panel_override = Some(device_rotated);
    let started = std::time::Instant::now();
    exec.run(&iphone_run(json!({"type":"key","name":"app_switcher"}), 0))
        .await
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(900));
    assert_eq!(*exec.delivery, Delivery::Submitted);
    assert_eq!(exec.driver.events.len(), 52);
    assert_eq!(
        exec.driver.events.first(),
        Some(&Event::Contact(expected_start, true))
    );
    assert_eq!(
        exec.driver.events.last(),
        Some(&Event::Contact(expected_end, false))
    );

    let cancel_stop = Arc::new(Cancel::default());
    let mut cancel_delivery = Delivery::NotSent;
    let mut cancel_exec = executor(&cancel_stop, &mut cancel_delivery);
    cancel_exec.driver.touch_panel_override = Some(device_rotated);
    let step = iphone_run(json!({"type":"key","name":"app_switcher"}), 0);
    let (status, _) = tokio::join!(cancel_exec.run(&step), async {
        tokio::time::sleep(Duration::from_millis(860)).await;
        cancel_stop.cancel();
    });
    assert_eq!(status, Err(Cancelled));
    assert_eq!(*cancel_exec.delivery, Delivery::Uncertain);
    assert_eq!(
        cancel_exec.driver.events.last(),
        Some(&Event::Contact(expected_end, false))
    );
}

#[test]
fn press_named_validates_names() {
    let id = Uuid::new_v4();
    let ok = run(json!({"type":"press_named","names":["확인 버튼","확인"]}));
    assert!(
        ok.step
            == Step::PressNamed {
                id: ok.step.id().unwrap().to_string(),
                names: vec!["확인 버튼".into(), "확인".into()],
            }
    );
    for names in [
        json!([]),
        json!([""]),
        json!(["   "]),
        json!(["확인", ""]),
        json!(["확인\n버튼"]),
        json!(["확인\0"]),
    ] {
        assert_eq!(
            Run::parse(
                &bytes(json!({"id":id,"type":"press_named","names":names})),
                id
            )
            .err(),
            Some(Invalid)
        );
    }
}
