use crate::screen_text::{self, takes_text};
use serde::{Deserialize, Serialize};
use tokio::time::Instant;

const FOCUS_POLLS_MS: [u64; 4] = [200, 300, 400, 600];
const CONFIRM_POLLS_MS: [u64; 5] = [150, 250, 400, 600, 800];
pub const KEYBOARD_COMEBACK_POLL_MS: u64 = 250;
pub const KEYBOARD_COMEBACK_LIMIT_MS: u64 = 3_000;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KeyboardWaitOutcome {
    #[default]
    Skipped,
    AlreadyVisible,
    Returned,
    FocusLeft,
    TimedOut,
    Unreadable,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TypingTimings {
    pub attach_ms: u64,
    pub type_ms: u64,
    pub confirm_ms: u64,
    pub keyboard_wait_ms: u64,
    pub keyboard_wait: KeyboardWaitOutcome,
    pub needs_fresh_read: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Typed<S> {
    pub screen: Option<S>,
    pub needs_fresh_read: bool,
    pub timings: TypingTimings,
}

pub trait Element {
    fn kind(&self) -> &str;
    fn focused(&self) -> bool;
    fn center(&self) -> Option<(f64, f64)>;
    fn content(&self) -> impl Iterator<Item = &str>;
}

impl Element for screen_text::Element {
    fn kind(&self) -> &str {
        self.kind
    }

    fn focused(&self) -> bool {
        self.focused
    }

    fn center(&self) -> Option<(f64, f64)> {
        self.center
    }

    fn content(&self) -> impl Iterator<Item = &str> {
        [Some(self.label.as_str()), self.value.as_deref()]
            .into_iter()
            .flatten()
    }
}

impl AsRef<[screen_text::Element]> for screen_text::Screen {
    fn as_ref(&self) -> &[screen_text::Element] {
        &self.elements
    }
}

pub trait Typist {
    type Element: Element + Clone;
    type Screen: AsRef<[Self::Element]>;
    type Error;

    fn read_screen(&mut self) -> impl Future<Output = Result<Self::Screen, Self::Error>>;
    fn connect_keyboard(&mut self) -> impl Future<Output = Result<bool, Self::Error>>;
    fn tap(
        &mut self,
        screen: &Self::Screen,
        center: (f64, f64),
    ) -> impl Future<Output = Result<(), Self::Error>>;
    fn paste(&mut self) -> impl Future<Output = Result<(), Self::Error>>;
    fn wait_ms(&mut self, ms: u64) -> impl Future<Output = Result<(), Self::Error>>;
}

#[derive(Debug)]
pub enum Stopped<S, E> {
    BeforeSending(E),
    FocusLost,
    AfterSending(E),
    Unconfirmed { screen: S, timings: TypingTimings },
}

type Outcome<T, D> = Result<T, Stopped<<D as Typist>::Screen, <D as Typist>::Error>>;

fn is_keyboard_key(kind: &str) -> bool {
    matches!(
        kind.trim().to_ascii_lowercase().as_str(),
        "key" | "keyboard_key" | "keyboardkey" | "keyboard"
    )
}

pub fn has_on_screen_keyboard<E: Element>(screen: &impl AsRef<[E]>) -> bool {
    screen.as_ref().iter().any(|el| is_keyboard_key(el.kind()))
}

fn is_text_field(kind: &str) -> bool {
    takes_text(kind)
        || matches!(
            kind.trim().to_ascii_lowercase().as_str(),
            "textfield"
                | "text_field"
                | "securetextfield"
                | "secure_text_field"
                | "searchfield"
                | "search_field"
                | "textview"
                | "text_view"
                | "input"
        )
}

pub fn focused<E: Element>(screen: &impl AsRef<[E]>) -> Option<&E> {
    screen.as_ref().iter().find(|element| element.focused())
}

pub fn shows_a_field<E: Element>(screen: &impl AsRef<[E]>) -> bool {
    screen
        .as_ref()
        .iter()
        .any(|element| element.focused() || is_text_field(element.kind()))
}

fn focus_left_field<E: Element>(saw_focus: bool, screen: &impl AsRef<[E]>) -> bool {
    !shows_a_field(screen) || (saw_focus && focused(screen).is_none())
}

fn elapsed_ms(since: Instant) -> u64 {
    since.elapsed().as_millis().min(u128::from(u64::MAX)) as u64
}

fn words(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn times_shown<E: Element>(screen: &impl AsRef<[E]>, text: &str) -> usize {
    screen
        .as_ref()
        .iter()
        .flat_map(E::content)
        .map(|shown| words(shown).matches(text).count())
        .sum()
}

fn went_in<E: Element>(before: &impl AsRef<[E]>, after: &impl AsRef<[E]>, text: &str) -> bool {
    if times_shown(after, text) > times_shown(before, text) {
        return true;
    }
    match (focused(before), focused(after)) {
        (Some(old), Some(new)) => old.kind() == new.kind() && !old.content().eq(new.content()),
        _ => false,
    }
}

fn same_field<E: Element>(screen: &impl AsRef<[E]>, field: &E) -> Option<(f64, f64)> {
    let mut matches = screen
        .as_ref()
        .iter()
        .filter(|element| element.kind() == field.kind() && element.content().eq(field.content()));
    matches
        .next()
        .filter(|_| matches.next().is_none())?
        .center()
}

async fn wait_measured<D: Typist>(
    device: &mut D,
    ms: u64,
    total_ms: &mut u64,
) -> Result<(), D::Error> {
    let started = Instant::now();
    device.wait_ms(ms).await?;
    *total_ms = total_ms.saturating_add(ms.max(elapsed_ms(started)));
    Ok(())
}

async fn restore_focus<D: Typist>(
    device: &mut D,
    before: D::Screen,
    attach_ms: &mut u64,
) -> Outcome<D::Screen, D> {
    let Some(field) = focused(&before).cloned() else {
        return Ok(before);
    };
    let read_start = Instant::now();
    let mut now = device.read_screen().await.map_err(Stopped::BeforeSending)?;
    *attach_ms = attach_ms.saturating_add(elapsed_ms(read_start));
    for wait in FOCUS_POLLS_MS {
        if focused(&now).is_some() {
            return Ok(now);
        }
        now = read_after(device, wait, attach_ms).await?;
    }
    if focused(&now).is_some() {
        return Ok(now);
    }
    let center = same_field(&now, &field).ok_or(Stopped::FocusLost)?;
    let tap_start = Instant::now();
    device
        .tap(&now, center)
        .await
        .map_err(Stopped::BeforeSending)?;
    *attach_ms = attach_ms.saturating_add(elapsed_ms(tap_start));
    for wait in FOCUS_POLLS_MS {
        now = read_after(device, wait, attach_ms).await?;
        if focused(&now).is_some() {
            return Ok(now);
        }
    }
    Err(Stopped::FocusLost)
}

async fn read_after<D: Typist>(
    device: &mut D,
    ms: u64,
    total_ms: &mut u64,
) -> Outcome<D::Screen, D> {
    wait_measured(device, ms, total_ms)
        .await
        .map_err(Stopped::BeforeSending)?;
    let read_start = Instant::now();
    let screen = device.read_screen().await.map_err(Stopped::BeforeSending)?;
    *total_ms = total_ms.saturating_add(elapsed_ms(read_start));
    Ok(screen)
}

async fn wait_for_keyboard_comeback<D: Typist>(
    device: &mut D,
    mut saw_focus: bool,
    mut timings: TypingTimings,
) -> Outcome<Typed<D::Screen>, D> {
    while timings.keyboard_wait_ms < KEYBOARD_COMEBACK_LIMIT_MS {
        let remaining = KEYBOARD_COMEBACK_LIMIT_MS - timings.keyboard_wait_ms;
        let step = KEYBOARD_COMEBACK_POLL_MS.min(remaining);
        wait_measured(device, step, &mut timings.keyboard_wait_ms)
            .await
            .map_err(Stopped::AfterSending)?;
        let read_start = Instant::now();
        let read = device.read_screen().await;
        timings.keyboard_wait_ms = timings
            .keyboard_wait_ms
            .saturating_add(elapsed_ms(read_start));
        match read {
            Ok(screen) => {
                if has_on_screen_keyboard(&screen) {
                    timings.keyboard_wait = KeyboardWaitOutcome::Returned;
                    timings.needs_fresh_read = false;
                    return Ok(Typed {
                        screen: Some(screen),
                        needs_fresh_read: false,
                        timings,
                    });
                }
                if focus_left_field(saw_focus, &screen) {
                    timings.keyboard_wait = KeyboardWaitOutcome::FocusLeft;
                    timings.needs_fresh_read = false;
                    return Ok(Typed {
                        screen: Some(screen),
                        needs_fresh_read: false,
                        timings,
                    });
                }
                saw_focus |= focused(&screen).is_some();
            }
            Err(_) => {
                timings.keyboard_wait = KeyboardWaitOutcome::Unreadable;
                timings.needs_fresh_read = true;
                return Ok(Typed {
                    screen: None,
                    needs_fresh_read: true,
                    timings,
                });
            }
        }
    }
    timings.keyboard_wait = KeyboardWaitOutcome::TimedOut;
    timings.needs_fresh_read = true;
    Ok(Typed {
        screen: None,
        needs_fresh_read: true,
        timings,
    })
}

pub async fn type_text<D: Typist>(
    device: &mut D,
    text: &str,
    expect_keyboard_from_tap: bool,
) -> Outcome<Typed<D::Screen>, D> {
    let mut timings = TypingTimings::default();
    let mut before = device.read_screen().await.ok();
    let keyboard_was_visible = before.as_ref().is_some_and(has_on_screen_keyboard);
    let expect_keyboard = keyboard_was_visible || expect_keyboard_from_tap;
    let mut saw_focus = before
        .as_ref()
        .is_some_and(|screen| focused(screen).is_some());

    let attach_start = Instant::now();
    let newly_connected = device
        .connect_keyboard()
        .await
        .map_err(Stopped::BeforeSending)?;
    timings.attach_ms = elapsed_ms(attach_start);
    if newly_connected && let Some(screen) = before.take() {
        before = Some(restore_focus(device, screen, &mut timings.attach_ms).await?);
        saw_focus |= before
            .as_ref()
            .is_some_and(|screen| focused(screen).is_some());
    }

    let type_start = Instant::now();
    device.paste().await.map_err(Stopped::AfterSending)?;
    timings.type_ms = elapsed_ms(type_start);

    let Some(before) = before else {
        timings.keyboard_wait = KeyboardWaitOutcome::Unreadable;
        timings.needs_fresh_read = true;
        return Ok(Typed {
            screen: None,
            needs_fresh_read: true,
            timings,
        });
    };
    let text = words(text);
    if text.is_empty() {
        if !expect_keyboard {
            timings.keyboard_wait = KeyboardWaitOutcome::Skipped;
            timings.needs_fresh_read = true;
            return Ok(Typed {
                screen: None,
                needs_fresh_read: true,
                timings,
            });
        }
        return wait_for_keyboard_comeback(device, saw_focus, timings).await;
    }

    let mut field_seen = shows_a_field(&before);
    let mut latest = None;
    let mut confirmed = None;
    for wait in CONFIRM_POLLS_MS {
        wait_measured(device, wait, &mut timings.confirm_ms)
            .await
            .map_err(Stopped::AfterSending)?;
        let read_start = Instant::now();
        let read = device.read_screen().await;
        timings.confirm_ms = timings.confirm_ms.saturating_add(elapsed_ms(read_start));
        if let Ok(after) = read {
            if went_in(&before, &after, &text) {
                confirmed = Some(after);
                break;
            }
            field_seen |= shows_a_field(&after);
            latest = Some(after);
        }
    }
    let after = match confirmed {
        Some(after) => after,
        None if field_seen => {
            timings.needs_fresh_read = true;
            return Err(Stopped::Unconfirmed {
                screen: latest.unwrap_or(before),
                timings,
            });
        }
        None => {
            let needs_fresh_read = latest.is_none()
                || (expect_keyboard && !latest.as_ref().is_some_and(has_on_screen_keyboard));
            timings.keyboard_wait = if latest.is_none() {
                KeyboardWaitOutcome::Unreadable
            } else {
                KeyboardWaitOutcome::Skipped
            };
            timings.needs_fresh_read = needs_fresh_read;
            return Ok(Typed {
                screen: (!needs_fresh_read).then_some(latest).flatten(),
                needs_fresh_read,
                timings,
            });
        }
    };

    if !expect_keyboard {
        timings.keyboard_wait = KeyboardWaitOutcome::Skipped;
        timings.needs_fresh_read = false;
        return Ok(Typed {
            screen: Some(after),
            needs_fresh_read: false,
            timings,
        });
    }
    if has_on_screen_keyboard(&after) {
        timings.keyboard_wait = KeyboardWaitOutcome::AlreadyVisible;
        timings.needs_fresh_read = false;
        return Ok(Typed {
            screen: Some(after),
            needs_fresh_read: false,
            timings,
        });
    }
    if focus_left_field(saw_focus, &after) {
        timings.keyboard_wait = KeyboardWaitOutcome::FocusLeft;
        timings.needs_fresh_read = false;
        return Ok(Typed {
            screen: Some(after),
            needs_fresh_read: false,
            timings,
        });
    }
    saw_focus |= focused(&after).is_some();
    wait_for_keyboard_comeback(device, saw_focus, timings).await
}
