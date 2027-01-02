use super::super::hid_peer::Seen;
use super::*;
use crate::screen_text::tests::{BUTTON, KEY, Shown, phone_showing};
use std::sync::Mutex;

const PORTRAIT: (i32, i32) = (300, 400);
type Taps = Arc<Mutex<Vec<(u16, u16)>>>;

fn press_step(names: &[&str]) -> serde_json::Value {
    json!({"type":"press_named","names":names})
}

fn setup(
    size: (i32, i32),
    mute: bool,
    items: impl Fn() -> Vec<Shown> + Send + 'static,
) -> (Session, HidPeer, Taps) {
    let taps = Arc::new(Mutex::new(Vec::new()));
    let seen_taps = taps.clone();
    let peer = HidPeer::watched_by(move |seen| {
        if let Seen::Touch { x, y, down: true } = seen {
            seen_taps.lock().unwrap().push((x, y));
        }
    });
    let session = session_with(&peer);
    let (wire, mut phone) = phone_showing(size, items);
    phone.mute = mute;
    tokio::spawn(phone.serve());
    session
        .test
        .as_ref()
        .unwrap()
        .state
        .lock()
        .unwrap()
        .screen_text
        .push_back(wire);
    (session, peer, taps)
}

async fn run_press(
    session: &mut Session,
    names: &[&str],
    stop: &Cancel,
) -> (Result<()>, Delivery, Option<String>) {
    let mut step = press_step(names);
    step["id"] = json!(Uuid::new_v4());
    let run = Run {
        step: serde_json::from_value(step).unwrap(),
        resolved_bundle_id: None,
        panel: PANEL,
    };
    let (mut delivery, mut detail) = (Delivery::NotSent, None);
    let result = session
        .run(
            &run,
            stop,
            Deadline::after(60_000_000_000),
            &mut delivery,
            &mut detail,
        )
        .await;
    (result, delivery, detail)
}

#[test]
fn presses_unique_button_and_calculator_key_without_leaking_names() {
    with_paused_clock(|| async {
        let (mut session, peer, taps) = setup(PORTRAIT, false, || {
            vec![
                Shown {
                    kind: BUTTON,
                    label: "비밀 버튼".into(),
                    enabled: false,
                    y: 40,
                    ..Shown::default()
                },
                Shown {
                    kind: BUTTON,
                    label: "비밀 버튼".into(),
                    enabled: true,
                    y: 180,
                    ..Shown::default()
                },
                Shown {
                    kind: KEY,
                    label: "7".into(),
                    enabled: true,
                    foreign: false,
                    y: 300,
                    ..Shown::default()
                },
                Shown {
                    kind: KEY,
                    label: "ㅂ".into(),
                    enabled: true,
                    foreign: true,
                    y: 340,
                    ..Shown::default()
                },
            ]
        });

        let stop = Cancel::default();
        assert_eq!(
            run_press(&mut session, &["비밀 버튼"], &stop).await,
            (Ok(()), Delivery::Submitted, None)
        );
        assert_eq!(
            run_press(&mut session, &["7"], &stop).await,
            (Ok(()), Delivery::Submitted, None)
        );
        assert_eq!(
            run_press(&mut session, &["ㅂ"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        peer.take().await;
        let recorded = taps.lock().unwrap().clone();
        assert_eq!(recorded.len(), 2);
        assert_eq!(recorded[0], PANEL.point(0.5, 200.0 / 400.0).unwrap());
        assert_eq!(recorded[1], PANEL.point(0.5, 320.0 / 400.0).unwrap());
    });
}

#[test]
fn falls_back_without_tapping_on_ambiguous_missing_overflow_partial_or_slow_screen() {
    with_paused_clock(|| async {
        let stop = Cancel::default();

        let (mut dup, peer, taps) = setup(PORTRAIT, false, || {
            vec![
                Shown {
                    kind: BUTTON,
                    label: "확인".into(),
                    y: 40,
                    ..Shown::default()
                },
                Shown {
                    kind: BUTTON,
                    label: "확인".into(),
                    y: 140,
                    ..Shown::default()
                },
            ]
        });
        assert_eq!(
            run_press(&mut dup, &["확인"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        assert_eq!(
            run_press(&mut dup, &["없는이름"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        peer.take().await;
        assert!(taps.lock().unwrap().is_empty());

        let (mut partial, peer, taps) = setup((150, 400), false, || {
            vec![Shown {
                kind: BUTTON,
                label: "확인".into(),
                y: 40,
                ..Shown::default()
            }]
        });
        assert_eq!(
            run_press(&mut partial, &["확인"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        peer.take().await;
        assert!(taps.lock().unwrap().is_empty());

        let (mut crowded, peer, taps) = setup(PORTRAIT, false, || {
            (0..600)
                .map(|i| Shown {
                    kind: BUTTON,
                    label: format!("항목{i}"),
                    y: 40,
                    ..Shown::default()
                })
                .collect()
        });
        assert_eq!(
            run_press(&mut crowded, &["항목0"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        peer.take().await;
        assert!(taps.lock().unwrap().is_empty());

        let (mut slow, peer, taps) = setup(PORTRAIT, true, Vec::new);
        let started = Instant::now();
        assert_eq!(
            run_press(&mut slow, &["확인"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        assert!(started.elapsed() >= PRESS_READ_LIMIT);
        assert!(started.elapsed() < Duration::from_secs(2));
        peer.take().await;
        assert!(taps.lock().unwrap().is_empty());
    });
}

#[test]
fn cancelling_during_screen_read_sends_nothing() {
    with_paused_clock(|| async {
        let (mut session, peer, taps) = setup(PORTRAIT, true, Vec::new);
        let stop = Cancel::default();
        let (result, ()) = tokio::join!(run_press(&mut session, &["확인"], &stop), async {
            sleep(Duration::from_millis(100)).await;
            stop.cancel();
        });
        assert_eq!(result, (Err(Cancelled), Delivery::NotSent, None));
        peer.take().await;
        assert!(taps.lock().unwrap().is_empty());
    });
}

#[test]
fn does_not_tap_when_symbols_or_signs_differ() {
    with_paused_clock(|| async {
        let stop = Cancel::default();
        for (label, spoken) in [
            ("+1", "1"),
            ("1.5×", "15"),
            ("$1.00", "100"),
            ("C++", "C"),
            ("-1", "1"),
            ("50%", "50"),
        ] {
            let owned = label.to_owned();
            let (mut session, peer, taps) = setup(PORTRAIT, false, move || {
                vec![Shown {
                    kind: BUTTON,
                    label: owned.clone(),
                    y: 120,
                    ..Shown::default()
                }]
            });
            assert_eq!(
                run_press(&mut session, &[spoken], &stop).await,
                (Err(NameNotUnique), Delivery::NotSent, None),
                "{spoken} vs {label}"
            );
            peer.take().await;
            assert!(taps.lock().unwrap().is_empty(), "{spoken} vs {label}");
        }
    });
}

#[test]
fn timeout_and_revocation_preserve_subsequent_behavior() {
    with_paused_clock(|| async {
        let stop = Cancel::default();
        let (mut session, peer, taps) = setup(PORTRAIT, true, Vec::new);
        let (fresh_wire, fresh_phone) = phone_showing(PORTRAIT, || {
            vec![Shown {
                kind: BUTTON,
                label: "확인".into(),
                y: 180,
                ..Shown::default()
            }]
        });
        tokio::spawn(fresh_phone.serve());
        session
            .test
            .as_ref()
            .unwrap()
            .state
            .lock()
            .unwrap()
            .screen_text
            .push_back(fresh_wire);

        assert_eq!(
            run_press(&mut session, &["확인"], &stop).await,
            (Err(NameNotUnique), Delivery::NotSent, None)
        );
        let tap_run = Run {
            step: Step::Tap {
                id: Uuid::new_v4().to_string(),
                x: 0.25,
                y: 0.75,
            },
            resolved_bundle_id: None,
            panel: PANEL,
        };
        let (mut delivery, mut detail) = (Delivery::NotSent, None);
        assert_eq!(
            session
                .run(
                    &tap_run,
                    &stop,
                    Deadline::after(60_000_000_000),
                    &mut delivery,
                    &mut detail,
                )
                .await,
            Ok(())
        );
        assert_eq!(delivery, Delivery::Submitted);
        assert_eq!(
            run_press(&mut session, &["확인"], &stop).await,
            (Ok(()), Delivery::Submitted, None)
        );
        session.revoked.cancel();
        assert_eq!(
            run_press(&mut session, &["확인"], &stop).await,
            (Err(Cancelled), Delivery::NotSent, None)
        );
        peer.take().await;
        let recorded = taps.lock().unwrap().clone();
        assert_eq!(recorded.len(), 2);
        assert_eq!(recorded[0], PANEL.point(0.25, 0.75).unwrap());
        assert_eq!(recorded[1], PANEL.point(0.5, 200.0 / 400.0).unwrap());
    });
}
