use super::super::hid_peer::Seen;
use super::*;
use crate::screen_text::tests::{IMAGE, KEY, Shown, TEXT_FIELD, phone_showing};
use crate::typing::{KEYBOARD_COMEBACK_POLL_MS, KeyboardWaitOutcome};
use std::sync::{Mutex, MutexGuard};

const COMMAND: u8 = 0xe3;
const V: u8 = 0x19;
const PORTRAIT: (i32, i32) = (300, 400);

struct Page {
    fields: Vec<(&'static str, String)>,
    focus: Option<usize>,
    pasteboard: String,
    held: Vec<u8>,
    keyboard_takes_focus: bool,
    taps_give_focus: bool,
    drops_paste: bool,
    draws_its_own_text: bool,
    on_screen_keyboard: bool,
    keyboard_comeback_delay: Option<Duration>,
    keyboard_returns_at: Option<Instant>,
    keyboards: usize,
    taps: usize,
    pastes: usize,
}

impl Page {
    fn top(index: usize) -> i32 {
        40 + index as i32 * 250
    }

    fn saw(&mut self, seen: Seen) {
        match seen {
            Seen::KeyboardConnected => {
                self.keyboards += 1;
                if self.on_screen_keyboard {
                    self.on_screen_keyboard = false;
                }
                if self.keyboard_takes_focus {
                    self.focus = None;
                }
            }
            Seen::Touch { y, down: true, .. } => {
                self.taps += 1;
                let y = f64::from(y) / 65535. * f64::from(PORTRAIT.1);
                let hit = |index: &usize| {
                    let top = f64::from(Self::top(*index));
                    (top..top + 40.).contains(&y)
                };
                if self.taps_give_focus {
                    self.focus = (0..self.fields.len()).find(hit);
                }
            }
            Seen::Touch { .. } => {}
            Seen::Keys(held) => {
                if held == [V, COMMAND] && !self.held.contains(&V) {
                    self.pastes += 1;
                    if let Some(delay) = self.keyboard_comeback_delay {
                        self.keyboard_returns_at = Some(Instant::now() + delay);
                    }
                    if let Some(index) = self.focus.filter(|_| !self.drops_paste) {
                        self.fields[index].1.push_str(&self.pasteboard);
                    }
                }
                self.held = held;
            }
            Seen::Pasteboard(text) => self.pasteboard = text,
        }
    }

    fn shown(&self) -> Vec<Shown> {
        if self.draws_its_own_text {
            return vec![Shown {
                kind: IMAGE,
                label: "문서".into(),
                ..Shown::default()
            }];
        }
        let field = |(index, (label, text)): (usize, &(&str, String))| Shown {
            kind: TEXT_FIELD,
            label: (*label).into(),
            value: text.clone(),
            focused: self.focus == Some(index),
            y: Self::top(index),
        };
        let mut elements: Vec<Shown> = self.fields.iter().enumerate().map(field).collect();
        let show_keyboard = self.on_screen_keyboard
            || self
                .keyboard_returns_at
                .is_some_and(|at| Instant::now() >= at);
        if show_keyboard {
            elements.push(Shown {
                kind: KEY,
                label: "ㅂ".into(),
                value: String::new(),
                focused: false,
                y: 350,
            });
        }
        elements
    }
}

struct Typing {
    page: Arc<Mutex<Page>>,
    peer: HidPeer,
    session: Session,
}

impl Typing {
    fn into(labels: [&'static str; 2]) -> Self {
        Self::on_a_window(labels, PORTRAIT)
    }

    fn on_a_window(labels: [&'static str; 2], size: (i32, i32)) -> Self {
        let typing = Self::unreadable(labels);
        let page = typing.page.clone();
        let (wire, phone) = phone_showing(size, move || page.lock().unwrap().shown());
        tokio::spawn(phone.serve());
        let test = typing.session.test.as_ref().unwrap();
        test.state.lock().unwrap().screen_text.push_back(wire);
        typing
    }

    fn unreadable(labels: [&'static str; 2]) -> Self {
        let page = Arc::new(Mutex::new(Page {
            fields: labels.map(|label| (label, String::new())).into(),
            focus: Some(1),
            pasteboard: String::new(),
            held: Vec::new(),
            keyboard_takes_focus: false,
            taps_give_focus: true,
            drops_paste: false,
            draws_its_own_text: false,
            on_screen_keyboard: false,
            keyboard_comeback_delay: None,
            keyboard_returns_at: None,
            keyboards: 0,
            taps: 0,
            pastes: 0,
        }));
        let watched = page.clone();
        let peer = HidPeer::watched_by(move |seen| watched.lock().unwrap().saw(seen));
        let session = session_with(&peer);
        Self {
            page,
            peer,
            session,
        }
    }

    fn page(&self) -> MutexGuard<'_, Page> {
        self.page.lock().unwrap()
    }

    async fn types(&mut self, text: &str) -> (Result<()>, Delivery) {
        act(&mut self.session, type_text(text), &Cancel::default()).await
    }

    async fn did(&self) -> (usize, usize) {
        self.peer.take().await;
        let page = self.page();
        (page.taps, page.pastes)
    }
}

fn type_text(text: &str) -> serde_json::Value {
    json!({"type":"type_text","field":"f","text":text})
}

const WENT_IN: (Result<()>, Delivery) = (Ok(()), Delivery::Submitted);
const LOST: (Result<()>, Delivery) = (Err(TextUnconfirmed), Delivery::Failed);
const HELD_BACK: (Result<()>, Delivery) = (Err(TextUnconfirmed), Delivery::NotSent);

#[test]
fn focus_lost_to_the_keyboard_is_given_back_once() {
    with_paused_clock(|| async {
        let mut typing = Typing::into(["검색", "메모"]);
        typing.page().keyboard_takes_focus = true;
        let tap = json!({"type":"tap","x":0.5,"y":f64::from(Page::top(1) + 20) / 400.});
        assert_eq!(
            act(&mut typing.session, tap, &Cancel::default()).await,
            WENT_IN
        );
        assert_eq!(typing.types("안녕 하세요").await, WENT_IN);
        assert_eq!(typing.did().await, (2, 1));
        assert_eq!(typing.page().fields[1].1, "안녕 하세요");
        assert_eq!(typing.page().fields[0].1, "");
    });
}

#[test]
fn a_connected_keyboard_types_without_a_tap_or_a_wait() {
    with_paused_clock(|| async {
        let mut typing = Typing::into(["검색", "메모"]);
        typing.page().keyboard_takes_focus = true;
        for wait in [HID_READY_WAIT, Duration::ZERO] {
            let peer = typing.peer.clone();
            typing.page().focus = Some(1);
            let (waited, received) = inputs(&mut typing.session, &peer, type_text("안녕")).await;
            if wait.is_zero() {
                assert_waited(waited, wait);
                assert!(received.iter().all(|r| matches!(r.input, Input::Keys(_))));
            }
        }
        assert_eq!(typing.did().await, (1, 2));
        assert_eq!(typing.page().fields[1].1, "안녕안녕");
    });
}

#[test]
fn text_that_does_not_show_is_reported_and_the_keyboard_stays() {
    with_paused_clock(|| async {
        let mut typing = Typing::into(["검색", "메모"]);
        typing.page().drops_paste = true;
        let run = Run {
            step: serde_json::from_value(json!({
                "type":"type_text","field":"f","text":"비밀 글","id":Uuid::new_v4()
            }))
            .unwrap(),
            resolved_bundle_id: None,
            panel: PANEL,
        };
        let (stop, limit) = (Cancel::default(), Deadline::after(60_000_000_000));
        let (mut delivery, mut detail) = (Delivery::NotSent, None);
        let result = typing
            .session
            .run(&run, &stop, limit, &mut delivery, &mut detail)
            .await;
        assert_eq!((result, delivery), LOST);
        assert_eq!(detail, None);
        typing.page().drops_paste = false;
        assert_eq!(typing.types("안녕").await, WENT_IN);
        assert_eq!(typing.did().await, (0, 2));
        assert_eq!(typing.page().fields[1].1, "안녕");
        assert_eq!((typing.page().keyboards, typing.peer.removals()), (1, 0));
    });
}

#[test]
fn nothing_is_typed_when_the_focus_cannot_be_given_back() {
    with_paused_clock(|| async {
        for (labels, size, taps_give_focus, taps) in [
            (["검색", "메모"], PORTRAIT, false, 1),
            (["메모", "메모"], PORTRAIT, true, 0),
            (["검색", "메모"], (150, 400), true, 0),
        ] {
            let mut typing = Typing::on_a_window(labels, size);
            typing.page().keyboard_takes_focus = true;
            typing.page().taps_give_focus = taps_give_focus;
            assert_eq!(typing.types("안녕").await, HELD_BACK);
            assert_eq!(typing.did().await, (taps, 0));
            typing.page().focus = Some(1);
            assert_eq!(typing.types("안녕").await, WENT_IN);
            assert_eq!(typing.page().fields[1].1, "안녕");
            assert_eq!(typing.page().keyboards, 1);
        }
    });
}

#[test]
fn typing_goes_on_when_the_screen_shows_no_field_or_cannot_be_read() {
    with_paused_clock(|| async {
        let mut drawn = Typing::into(["검색", "메모"]);
        drawn.page().draws_its_own_text = true;
        let mut unreadable = Typing::unreadable(["검색", "메모"]);
        for typing in [&mut drawn, &mut unreadable] {
            assert_eq!(typing.types("안녕").await, WENT_IN);
            assert_eq!(typing.did().await, (0, 1));
            assert_eq!(typing.page().fields[1].1, "안녕");
        }
    });
}

#[test]
fn stopping_while_the_text_is_checked_sends_nothing_more() {
    with_paused_clock(|| async {
        let mut typing = Typing::into(["검색", "메모"]);
        typing.page().drops_paste = true;
        let stop = Cancel::default();
        let (result, ()) =
            tokio::join!(act(&mut typing.session, type_text("안녕"), &stop), async {
                sleep(HID_READY_WAIT + Duration::from_millis(300)).await;
                stop.cancel();
            });
        assert_eq!(result, (Err(Cancelled), Delivery::Submitted));
        let sent = typing.did().await;
        sleep(Duration::from_secs(3)).await;
        assert!(typing.peer.take().await.is_empty());
        assert_eq!(sent, (0, 1));
    });
}

#[test]
fn waits_for_the_on_screen_keyboard_to_return_and_records_timings() {
    with_paused_clock(|| async {
        let mut typing = Typing::into(["검색", "메모"]);
        {
            let mut page = typing.page();
            page.on_screen_keyboard = true;
            page.keyboard_comeback_delay = Some(Duration::from_millis(600));
        }
        assert_eq!(typing.types("안녕").await, WENT_IN);
        let timings = typing.session.last_typing_timings.unwrap();
        assert!(timings.attach_ms >= HID_READY_WAIT.as_millis() as u64);
        assert!(timings.type_ms >= 36);
        assert!(timings.confirm_ms >= 150);
        assert_eq!(timings.keyboard_wait_ms, 2 * KEYBOARD_COMEBACK_POLL_MS);
        assert_eq!(timings.keyboard_wait, KeyboardWaitOutcome::Returned);
        assert!(!timings.needs_fresh_read);
    });
}
