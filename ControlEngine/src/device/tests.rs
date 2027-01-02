use super::hid_peer::{HidPeer, Input, Received, with_paused_clock};
use super::*;
use idevice::RemoteXpcClient;

mod typing;

pub(crate) const PANEL: Panel = Panel {
    width: 600,
    height: 800,
    rotation: 0,
};

#[test]
fn protected_tunnel_rejects_bad_parameters() {
    for (ip, mtu, port, ok) in [
        ("fd00::2", 1280, 500, true),
        ("fd00::1", 1280, 500, false),
        ("127.0.0.1", 1280, 500, false),
        ("::", 1280, 500, false),
        ("fd00::2", 0, 500, false),
        ("fd00::2", 1280, 0, false),
        ("fd00::2", 1280, 65536, false),
    ] {
        let data=serde_json::to_vec(&json!({"clientParameters":{"address":"fd00::1","mtu":mtu},"serverAddress":ip,"serverRSDPort":port})).unwrap();
        let mut frame = b"CDTunnel".to_vec();
        frame.extend((data.len() as u16).to_be_bytes());
        frame.extend(data);
        assert_eq!(tunnel_info(&frame).is_ok(), ok);
        frame.pop();
        assert!(tunnel_info(&frame).is_err())
    }
}

fn screens(items: serde_json::Value) -> Value {
    plist::to_value(&json!({"displays":items})).unwrap()
}

#[test]
fn display_prefers_active_then_primary_then_first_internal() {
    let screen = |id, active, primary, external| {
        json!({
            "uniqueId":id, "active":active, "primary":primary, "external":external,
            "nativeSize":{"width":599.5,"height":800.4}, "currentMode":{"size":[10,20]},
            "nativeOrientation":"rot270","currentOrientation":90
        })
    };
    let outside = screen("external", true, true, true);
    let first = screen("first", false, false, false);
    let primary = screen("primary", false, true, false);
    let active = screen("active", true, false, false);
    for (items, expected) in [
        (json!([outside, first, primary, active, active]), "active"),
        (json!([outside, first, primary]), "primary"),
        (json!([outside, first]), "first"),
    ] {
        assert_eq!(
            display(&screens(items)),
            Ok(DisplayInfo {
                display_id: None,
                unique_id: Some(expected.into()),
                panel: PANEL
            })
        );
    }
}

pub(crate) fn ipad_pro_13(current: &str) -> Value {
    screens(json!([{
        "primary": true, "displayId": 1, "nativeSize": [2752, 2064],
        "nativeOrientation": "rot270", "currentOrientation": current
    }]))
}

pub(crate) fn iphone_pro_1206x2622(current: &str, unique_id: Option<&str>) -> Value {
    let mut entry = serde_json::Map::new();
    entry.insert("primary".into(), json!(true));
    entry.insert("displayId".into(), json!(1));
    entry.insert("nativeSize".into(), json!([1206, 2622]));
    entry.insert("nativeOrientation".into(), json!("rot0"));
    entry.insert("currentOrientation".into(), json!(current));
    if let Some(id) = unique_id {
        entry.insert("uniqueId".into(), json!(id));
    }
    screens(serde_json::Value::Array(vec![serde_json::Value::Object(
        entry,
    )]))
}

#[test]
fn iphone_pro_1206x2622_portrait_display_with_and_without_unique_id() {
    let no_id = display(&iphone_pro_1206x2622("rot0", None)).unwrap();
    assert_eq!(no_id.display_id, Some(1));
    assert_eq!(no_id.unique_id, None);
    assert_eq!(
        no_id.panel,
        Panel {
            width: 1206,
            height: 2622,
            rotation: 0
        }
    );
    let surfaces = [surface(905)];
    assert_eq!(
        touch_surface(&surfaces, no_id.unique_id.as_deref())
            .unwrap()
            .id,
        257
    );

    let with_id = display(&iphone_pro_1206x2622("rot0", Some("internal"))).unwrap();
    assert_eq!(with_id.display_id, Some(1));
    assert_eq!(with_id.unique_id.as_deref(), Some("internal"));
    assert_eq!(with_id.panel, no_id.panel);
    assert_eq!(
        touch_surface(&surfaces, with_id.unique_id.as_deref())
            .unwrap()
            .id,
        905
    );
    assert_eq!(
        touch_surface(&[], with_id.unique_id.as_deref()).unwrap().id,
        257
    );
    assert_eq!(
        check_panel_sides(
            with_id.panel,
            Panel {
                width: 2622,
                height: 1206,
                rotation: 90
            }
        ),
        Ok(())
    );
    assert_eq!(
        check_panel_sides(
            with_id.panel,
            Panel {
                width: 1205,
                height: 2622,
                rotation: 0
            }
        ),
        Err(Blocked)
    );
}

#[test]
fn ipad_pro_13_display_without_unique_id_uses_default_touchscreen() {
    let info = display(&ipad_pro_13("rot0")).unwrap();
    assert_eq!(info.display_id, Some(1));
    assert_eq!(info.unique_id, None);
    assert_eq!(
        info.panel,
        Panel {
            width: 2752,
            height: 2064,
            rotation: 270
        }
    );
    let surfaces = [surface(901), surface(902)];
    assert_eq!(
        touch_surface(&surfaces, info.unique_id.as_deref())
            .unwrap()
            .id,
        257
    );
}

#[tokio::test]
async fn display_service_does_not_require_an_advertised_feature() {
    let (tx, _) = std::sync::mpsc::channel();
    let mut session = Session::for_test(
        (Uuid::new_v4(), Uuid::new_v4()),
        Deadline::after(1_000_000_000),
        Arc::default(),
        tx,
    );
    assert_eq!(session.port(INFO), Err(Unsupported));
    session.unprepared();
    session.rsd.services.get_mut(INFO).unwrap().features = Some(vec!["other".into()]);
    assert_eq!(session.port(INFO), Ok(51112));
    assert_eq!(
        session.capabilities().unwrap().as_slice(),
        br#"["display"]"#
    );
}

#[test]
fn display_accepts_mixed_dimensions_and_orientation_formats() {
    for (native, current, rotation) in [
        (0, "rot0", 0),
        (90, "rot0", 90),
        (270, "rot270", 180),
        (90, "rot180", 270),
    ] {
        let info = display(&screens(json!([{
            "external":false, "uniqueId":"panel", "displayId":12,
            "currentMode":{"size":[600,799.75]},
            "nativeOrientation":native,"currentOrientation":current
        }])))
        .unwrap();
        assert_eq!(info.panel, Panel { rotation, ..PANEL });
        assert_eq!(info.display_id, Some(12));
    }
    let info = display(&screens(json!([{
        "uniqueId":"panel","nativeSize":[600.0,800],"currentOrientation":0
    }])))
    .unwrap();
    assert_eq!(info.panel, PANEL);
}

#[test]
fn d17_display_rejects_invalid_data_without_guessing() {
    let valid =
        json!({"uniqueId":"panel","currentMode":{"size":[600,800]},"currentOrientation":"rot0"});
    for invalid in [
        json!({"external":true}),
        json!({"uniqueId":""}),
        json!({"uniqueId":"   "}),
        json!({"uniqueId":"panel\nname"}),
        json!({"uniqueId":12}),
        json!({"nativeOrientation":"rot45"}),
        json!({"currentOrientation":91}),
        json!({"nativeSize":[-1,800]}),
        json!({"nativeSize":[0.4,800]}),
        json!({"nativeSize":[65535.5,800]}),
        json!({"nativeSize":[10]}),
        json!({"currentMode":{"size":[0,800]}}),
    ] {
        let mut item = valid.clone();
        item.as_object_mut()
            .unwrap()
            .extend(invalid.as_object().unwrap().clone());
        assert_eq!(display(&screens(json!([item]))), Err(Unsupported));
    }
    for items in [
        json!([]),
        json!([{}]),
        json!([{"uniqueId":"panel","nativeSize":[600,800]}]),
    ] {
        assert_eq!(display(&screens(items)), Err(Unsupported));
    }
    for n in [f64::INFINITY, f64::NEG_INFINITY, f64::NAN] {
        assert_eq!(dimension(&Value::Real(n)), Err(Unsupported));
    }
}

pub(crate) fn surface(id: u64) -> HidSurface {
    HidSurface {
        service_id: id,
        product: Some("CoreDevice touchscreen(internal)".into()),
        primary_usage_page: Some(13),
        primary_usage: Some(4),
    }
}

#[test]
fn touch_surface_requires_usage_and_exact_product_suffix() {
    let mut surfaces = vec![
        HidSurface {
            primary_usage: Some(5),
            ..surface(11)
        },
        HidSurface {
            primary_usage_page: Some(1),
            ..surface(12)
        },
        HidSurface {
            product: Some("touchscreen(internal) extra".into()),
            ..surface(13)
        },
        HidSurface {
            product: None,
            ..surface(14)
        },
    ];
    assert_eq!(touch_surface(&surfaces, Some("internal")).unwrap().id, 257);
    assert_eq!(touch_surface(&[], Some("internal")).unwrap().id, 257);
    surfaces.push(surface(900));
    assert_eq!(touch_surface(&surfaces, Some("internal")).unwrap().id, 900);
    assert_eq!(touch_surface(&surfaces, Some("other")).unwrap().id, 257);
    surfaces.push(surface(901));
    assert_eq!(touch_surface(&surfaces, Some("internal")), Err(Unsupported));
}

#[tokio::test]
async fn disconnect_before_any_bytes_differs_from_partial_report() {
    use tokio::io::AsyncReadExt;
    for partial in [false, true] {
        let (socket, mut peer) = tokio::io::duplex(24);
        let (wire, written) = TrackedWire::wrap(Box::new(socket));
        let client = UniversalHidServiceClient::new(RemoteXpcClient::new(wire).await.unwrap());
        let mut hid = UniversalHid::Device {
            client: Box::new(client),
            written,
        };
        peer.read_exact(&mut [0; 24]).await.unwrap();
        if partial {
            let disconnect = async move {
                peer.read_exact(&mut [0; 1]).await.unwrap();
                drop(peer);
            };
            let (result, ()) = tokio::join!(hid.report(900, 1, 2, true), disconnect);
            assert_eq!(result, Err(Transport));
        } else {
            drop(peer);
            assert_eq!(hid.report(900, 1, 2, true).await, Ok(Delivery::NotSent));
        }
    }
}

#[test]
fn launch_exact_url_and_explicit_response() {
    let url = "https://example.org/Case?a=B%2F";
    let input = launch_url_input("com.example.Local", url).unwrap();
    let req = serde_json::to_value(Value::Dictionary(input)).unwrap();
    let options = &req["options"];
    assert_eq!(options["payloadURL"]["relative"], url);
    assert_eq!(options["standardIOUsesPseudoterminals"], true);
    assert_eq!(options["user"]["active"], true);
    assert_eq!(options["terminateExisting"], false);
    assert_eq!(options["startStopped"], false);
    assert_eq!(options["arguments"], json!([]));
    assert!(launch_output_ok(
        &plist::to_value(&json!({"processToken":{"processIdentifier":90}})).unwrap()
    ));
    assert!(!launch_output_ok(&plist::to_value(&json!({})).unwrap()));
    assert_eq!(
        launch_url_input("com.example.Local", "http://bad"),
        Err(Invalid)
    );
    let settings = launch_url_input(input::SETTINGS_BUNDLE, "prefs:root=WIFI").unwrap();
    let req = serde_json::to_value(Value::Dictionary(settings)).unwrap();
    assert_eq!(req["options"]["payloadURL"]["relative"], "prefs:root=WIFI");
    for (bundle, url) in [
        ("com.example.Local", "prefs:root=WIFI"),
        (input::SETTINGS_BUNDLE, "prefs:root=PASSCODE"),
    ] {
        assert_eq!(launch_url_input(bundle, url), Err(Invalid));
    }
}

#[test]
fn landscape_ipad_sides_and_bundle_lookup_match_localized_apps() {
    let device_panel = Panel {
        width: 2752,
        height: 2064,
        rotation: 270,
    };
    let app_panel = Panel {
        width: 2064,
        height: 2752,
        rotation: 0,
    };
    assert_eq!(check_panel_sides(device_panel, app_panel), Ok(()));
    assert_eq!(
        check_panel_sides(
            device_panel,
            Panel {
                width: 2000,
                height: 2752,
                rotation: 0
            }
        ),
        Err(Blocked)
    );
    let calc = AppListEntry {
        is_removable: false,
        name: "Calculator".into(),
        is_first_party: true,
        path: "/Applications/Calculator.app".into(),
        bundle_identifier: "com.apple.calculator".into(),
        is_developer_app: false,
        bundle_version: Some("1".into()),
        is_internal: false,
        is_hidden: false,
        is_app_clip: false,
        version: Some("1".into()),
    };
    let found = find_launch_app(std::slice::from_ref(&calc), "com.apple.calculator").unwrap();
    assert_eq!(found.name, "Calculator");
    assert_eq!(
        find_launch_app(&[calc.clone(), calc], "com.apple.calculator").unwrap_err(),
        Blocked
    );
}

impl Session {
    pub(crate) fn for_test(
        binding: (Uuid, Uuid),
        deadline: Deadline,
        revoked: Arc<Cancel>,
        events: std::sync::mpsc::Sender<Event>,
    ) -> Self {
        let (stream, _) = tokio::io::duplex(64);
        let test = TestDevice {
            events,
            state: Arc::default(),
        };
        Self {
            purpose: Purpose::Control,
            binding,
            deadline,
            revoked,
            adapter: Adapter::new(
                Box::new(stream),
                "fd00::1".parse().unwrap(),
                "fd00::2".parse().unwrap(),
            )
            .to_async_handle(),
            rsd: RsdHandshake {
                services: Default::default(),
                protocol_version: 1,
                properties: Default::default(),
                uuid: Uuid::new_v4().to_string(),
            },
            rsd_port: 58783,
            host_uuid: Uuid::new_v4(),
            touch: Some(PreparedTouch {
                display: test.display().unwrap(),
                surface: touch_surface(&[], Some("internal")).unwrap(),
                hid: UniversalHid::Test(test.clone()),
                ready_at: Instant::now(),
                reopened: false,
            }),
            keyboard: None,
            screen_text: None,
            screen_failures: 0,
            after_tap: false,
            last_typing_timings: None,
            test: Some(test),
        }
    }
}

#[derive(Default)]
pub(crate) struct DeviceState {
    pub display: Option<Value>,
    pub opens: usize,
    pub fail_open: bool,
    pub hid_peer: Option<HidPeer>,
    pub surfaces: Vec<HidSurface>,
    pub list_errors: std::collections::VecDeque<crate::Status>,
    pub before_list: Option<Box<dyn FnOnce() + Send>>,
    pub pending: bool,
    pub writes: std::collections::VecDeque<Result<Delivery>>,
    pub reports: Vec<u64>,
    pub screen_text: std::collections::VecDeque<tokio::io::DuplexStream>,
}

#[derive(Clone)]
pub(super) struct TestDevice {
    pub events: std::sync::mpsc::Sender<Event>,
    state: Arc<std::sync::Mutex<DeviceState>>,
}

impl TestDevice {
    pub(super) fn socket(&self, name: &str) -> Option<Wire> {
        let mut state = self.state.lock().unwrap();
        let wire = match name {
            HID | PASTEBOARD => state.hid_peer.as_ref()?.dial(),
            screen_text::SERVICE => state.screen_text.pop_front()?,
            _ => return None,
        };
        Some(Box::new(wire))
    }

    pub(super) fn fake_channel(&self) -> Option<std::sync::mpsc::Sender<Event>> {
        let real_hid = self.state.lock().unwrap().hid_peer.is_some();
        (!real_hid).then(|| self.events.clone())
    }

    pub(super) fn display(&self) -> Result<DisplayInfo> {
        if let Some(value) = &self.state.lock().unwrap().display {
            return display(value);
        }
        Ok(DisplayInfo {
            display_id: Some(1),
            unique_id: Some("internal".into()),
            panel: PANEL,
        })
    }

    pub(super) fn open(&self) -> Option<Result<UniversalHid>> {
        let mut state = self.state.lock().unwrap();
        state.opens += 1;
        if state.fail_open {
            return Some(Err(Unsupported));
        }
        let real_hid = state.hid_peer.is_some();
        (!real_hid).then(|| Ok(UniversalHid::Test(self.clone())))
    }

    pub(super) async fn list(&self) -> Result<Vec<HidSurface>> {
        let action = self.state.lock().unwrap().before_list.take();
        if let Some(action) = action {
            action();
        }
        if self.state.lock().unwrap().pending {
            std::future::pending::<()>().await;
        }
        let mut state = self.state.lock().unwrap();
        if let Some(error) = state.list_errors.pop_front() {
            return Err(error);
        }
        Ok(state.surfaces.clone())
    }

    pub(super) fn report(&self, id: u64, event: Event) -> Result<Delivery> {
        let mut state = self.state.lock().unwrap();
        let outcome = state.writes.pop_front().unwrap_or(Ok(Delivery::Submitted));
        if outcome != Ok(Delivery::NotSent) {
            state.reports.push(id);
            self.events.send(event).map_err(|_| Transport)?;
        }
        outcome
    }
}

impl Session {
    pub(crate) fn unprepared(&mut self) -> Arc<std::sync::Mutex<DeviceState>> {
        self.rsd.services.insert(
            INFO.into(),
            idevice::rsd::RsdService {
                entitlement: "test".into(),
                port: 51112,
                uses_remote_xpc: true,
                features: Some(vec![GET_DISPLAY.into()]),
                service_version: None,
            },
        );
        self.touch = None;
        self.test.as_ref().unwrap().state.clone()
    }
}

fn session_with(peer: &HidPeer) -> Session {
    let (events, _) = std::sync::mpsc::channel();
    let mut session = Session::for_test(
        (Uuid::new_v4(), Uuid::new_v4()),
        Deadline::after(60_000_000_000),
        Arc::default(),
        events,
    );
    session.unprepared().lock().unwrap().hid_peer = Some(peer.clone());
    session
}

async fn act(
    session: &mut Session,
    mut step: serde_json::Value,
    stop: &Cancel,
) -> (Result<()>, Delivery) {
    step["id"] = json!(Uuid::new_v4());
    let run = Run {
        step: serde_json::from_value(step).unwrap(),
        resolved_bundle_id: None,
        panel: PANEL,
    };
    let mut delivery = Delivery::NotSent;
    let limit = Deadline::after(60_000_000_000);
    let mut error_detail = None;
    let result = session
        .run(&run, stop, limit, &mut delivery, &mut error_detail)
        .await;
    (result, delivery)
}

async fn inputs(
    session: &mut Session,
    peer: &HidPeer,
    step: serde_json::Value,
) -> (Duration, Vec<Received>) {
    let started = Instant::now();
    assert_eq!(
        act(session, step, &Cancel::default()).await,
        (Ok(()), Delivery::Submitted)
    );
    let received = peer.take().await;
    (received[0].at - started, received)
}

fn assert_waited(time: Duration, expected: Duration) {
    let slack = Duration::from_millis(5);
    assert!(
        (expected..expected + slack).contains(&time),
        "{time:?} instead of {expected:?}"
    );
}

fn touches() -> [serde_json::Value; 5] {
    [
        json!({"type":"tap","x":0.5,"y":0.5}),
        json!({"type":"long_press","x":0.5,"y":0.5,"duration_ms":600}),
        json!({"type":"swipe","from_x":0,"from_y":1,"to_x":1,"to_y":0,"duration_ms":32}),
        json!({"type":"drag","from_x":0,"from_y":1,"to_x":1,"to_y":0,"duration_ms":32}),
        json!({"type":"key","name":"app_switcher"}),
    ]
}

#[test]
fn only_the_first_touch_waits_for_the_connection_to_be_ready() {
    with_paused_clock(|| async {
        for first in touches() {
            let peer = HidPeer::default();
            let mut session = session_with(&peer);
            session
                .prepare_touch(&mut Stage::None, &mut None)
                .await
                .unwrap();
            let (waited, _) = inputs(&mut session, &peer, first).await;
            assert_waited(waited, HID_READY_WAIT);
            for later in touches() {
                let (waited, _) = inputs(&mut session, &peer, later).await;
                assert_waited(waited, Duration::ZERO);
            }
            assert_eq!(peer.opened(), 1);
        }
    });
}

#[test]
fn time_spent_connected_counts_toward_the_wait() {
    with_paused_clock(|| async {
        let peer = HidPeer::default();
        let mut session = session_with(&peer);
        session
            .prepare_touch(&mut Stage::None, &mut None)
            .await
            .unwrap();
        sleep(HID_READY_WAIT + Duration::from_millis(300)).await;
        let [tap, ..] = touches();
        let (waited, received) = inputs(&mut session, &peer, tap).await;
        assert_waited(waited, Duration::ZERO);
        assert_eq!(received[0].input, Input::Touch(true));
        assert_eq!(received[1].input, Input::Touch(false));
        assert_waited(received[1].at - received[0].at, Duration::from_millis(150));
    });
}

#[test]
fn a_reopened_touch_connection_waits_again() {
    with_paused_clock(|| async {
        for step in touches() {
            let peer = HidPeer::default();
            let mut session = session_with(&peer);
            inputs(&mut session, &peer, step.clone()).await;
            peer.hang_up().await;
            let (waited, received) = inputs(&mut session, &peer, step).await;
            assert_waited(waited, HID_READY_WAIT);
            assert!(received.iter().all(|input| input.connection == 2));
            assert_eq!(peer.opened(), 2);
        }
    });
}

#[test]
fn stopping_during_the_wait_sends_nothing() {
    with_paused_clock(|| async {
        for step in touches()
            .into_iter()
            .chain([json!({"type":"home"}), json!({"type":"enter","field":"f"})])
        {
            let peer = HidPeer::default();
            let mut session = session_with(&peer);
            let stop = Cancel::default();
            let (result, ()) = tokio::join!(act(&mut session, step, &stop), async {
                sleep(HID_READY_WAIT / 2).await;
                stop.cancel();
            });
            assert_eq!(result, (Err(Cancelled), Delivery::NotSent));
            sleep(HID_READY_WAIT).await;
            assert!(peer.take().await.is_empty());
        }
    });
}

#[test]
fn only_the_first_key_waits_for_the_keyboard_to_be_ready() {
    with_paused_clock(|| async {
        let peer = HidPeer::default();
        let mut session = session_with(&peer);
        for wait in [HID_READY_WAIT, Duration::ZERO, Duration::ZERO] {
            let (waited, received) = inputs(&mut session, &peer, json!({"type":"home"})).await;
            assert_waited(waited, wait);
            assert_eq!(received[0].input, Input::Keys(1));
        }
        assert_eq!(peer.opened(), 1);
    });
}
