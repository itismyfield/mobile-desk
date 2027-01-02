use super::hid_peer::{HidPeer, Input, Received, with_paused_clock};
use super::*;
use crate::control::batch::BatchInput;
use crate::control::session::{DeviceCommand, run_command};
use mobile_desk_control::input::{HID_READY_WAIT, Panel};
use serde_json::json;
use tokio::time::Instant;

pub(super) fn session(peer: &HidPeer) -> LiveDeviceSession {
    LiveDeviceSession {
        transport: None,
        display: DisplayMetrics {
            display_id: Some(1),
            unique_id: Some("internal".into()),
            panel: Panel {
                width: 1000,
                height: 1000,
                rotation: 0,
            },
            native_orientation: 0,
            current_orientation: 0,
            scale_factor: 1.0,
        },
        reconnect_target: None,
        touch_hid: None,
        keyboard: None,
        pasteboard: None,
        app_service: None,
        screenshot_command: None,
        screen_text: Arc::default(),
        hid_peer: Some(peer.clone()),
        reader_peer: None,
    }
}

async fn run(session: &mut LiveDeviceSession, action: serde_json::Value, return_screen: bool) {
    let input = json!({ "actions": [action], "return_screen": return_screen });
    let command = DeviceCommand::Batch {
        spec: BatchInput::parse_json(&input.to_string())
            .unwrap()
            .into_spec(),
        full: false,
        screenshot: None,
    };
    let body = run_command(session, &command, None).await.unwrap();
    assert_eq!(body["executed"], 1);
}

fn tap() -> serde_json::Value {
    json!({ "op": "tap", "x": 100, "y": 200 })
}

fn key() -> serde_json::Value {
    json!({ "op": "key", "key": "a" })
}

fn assert_lasts(time: Duration, expected_ms: u128) {
    let ms = time.as_millis();
    assert!(
        (expected_ms..expected_ms + 5).contains(&ms),
        "{ms} ms instead of {expected_ms} ms"
    );
}

fn held(received: &[Received]) -> Duration {
    let (first, last) = (received.first().unwrap(), received.last().unwrap());
    assert!(matches!(first.input, Input::Touch(true) | Input::Keys(1)));
    assert!(matches!(last.input, Input::Touch(false) | Input::Keys(0)));
    last.at - first.at
}

#[test]
fn first_input_after_connecting_waits_and_is_held_for_the_whole_time() {
    with_paused_clock(|| async {
        for return_screen in [false, true] {
            for (action, held_ms) in [
                (tap(), 150),
                (json!({ "op": "tap", "x": 1, "y": 2, "hold_ms": 400 }), 400),
                (
                    json!({ "op": "swipe", "from_x": 1, "from_y": 2, "to_x": 3, "to_y": 900, "duration_ms": 320 }),
                    320,
                ),
                (
                    json!({ "op": "long_press", "x": 1, "y": 2, "duration_ms": 900 }),
                    900,
                ),
                (key(), 12),
                (json!({ "op": "home" }), 36),
            ] {
                let peer = HidPeer::default();
                let mut session = session(&peer);
                run(&mut session, action, return_screen).await;
                session.close().await;
                let received = peer.take().await;
                assert_lasts(received[0].after_open, HID_READY_WAIT.as_millis());
                assert_lasts(held(&received), held_ms);
            }
        }
    });
}

#[test]
fn later_commands_use_the_same_connection_without_waiting() {
    with_paused_clock(|| async {
        for (action, held_ms) in [(tap(), 150), (key(), 12)] {
            let peer = HidPeer::default();
            let mut session = session(&peer);
            run(&mut session, action.clone(), false).await;
            session.end_command().await;
            peer.take().await;
            for _ in 0..2 {
                let started = Instant::now();
                run(&mut session, action.clone(), false).await;
                session.end_command().await;
                let received = peer.take().await;
                assert_lasts(received[0].at - started, 0);
                assert_lasts(held(&received), held_ms);
            }
            assert_eq!(peer.opened(), 1);
        }
    });
}

#[test]
fn a_connection_lost_between_commands_is_opened_again_and_waits_again() {
    with_paused_clock(|| async {
        for action in [tap(), key()] {
            let peer = HidPeer::default();
            let mut session = session(&peer);
            run(&mut session, action.clone(), false).await;
            session.end_command().await;
            peer.take().await;
            peer.hang_up().await;
            tokio::time::sleep(Duration::from_secs(5)).await;
            run(&mut session, action, false).await;
            let received = peer.take().await;
            assert_eq!(peer.opened(), 2);
            assert_eq!(received.len(), 2);
            assert!(received.iter().all(|input| input.connection == 2));
            assert_lasts(received[0].after_open, HID_READY_WAIT.as_millis());
        }
    });
}

#[test]
fn the_keyboard_is_released_after_a_command_and_removed_on_close() {
    with_paused_clock(|| async {
        let peer = HidPeer::default();
        let mut session = session(&peer);
        run(&mut session, key(), false).await;
        session.end_command().await;
        peer.take().await;
        assert_eq!((peer.resets(), peer.removals()), (1, 0));
        session.close().await;
        assert_eq!(peer.removals(), 1);
    });
}
