use crate::screen_text::{self, takes_text};

const FOCUS_POLLS_MS: [u64; 4] = [200, 300, 400, 600];
const CONFIRM_POLLS_MS: [u64; 5] = [150, 250, 400, 600, 800];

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
    Unconfirmed(S),
}

type Outcome<T, D> = Result<T, Stopped<<D as Typist>::Screen, <D as Typist>::Error>>;

fn focused<E: Element>(screen: &impl AsRef<[E]>) -> Option<&E> {
    screen.as_ref().iter().find(|element| element.focused())
}

fn shows_a_field<E: Element>(screen: &impl AsRef<[E]>) -> bool {
    screen
        .as_ref()
        .iter()
        .any(|element| element.focused() || takes_text(element.kind()))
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

async fn restore_focus<D: Typist>(device: &mut D, before: D::Screen) -> Outcome<D::Screen, D> {
    let Some(field) = focused(&before).cloned() else {
        return Ok(before);
    };
    let mut now = device.read_screen().await.map_err(Stopped::BeforeSending)?;
    for wait in FOCUS_POLLS_MS {
        if focused(&now).is_some() {
            return Ok(now);
        }
        now = read_after(device, wait).await?;
    }
    if focused(&now).is_some() {
        return Ok(now);
    }
    let center = same_field(&now, &field).ok_or(Stopped::FocusLost)?;
    device
        .tap(&now, center)
        .await
        .map_err(Stopped::BeforeSending)?;
    for wait in FOCUS_POLLS_MS {
        now = read_after(device, wait).await?;
        if focused(&now).is_some() {
            return Ok(now);
        }
    }
    Err(Stopped::FocusLost)
}

async fn read_after<D: Typist>(device: &mut D, ms: u64) -> Outcome<D::Screen, D> {
    device.wait_ms(ms).await.map_err(Stopped::BeforeSending)?;
    device.read_screen().await.map_err(Stopped::BeforeSending)
}

pub async fn type_text<D: Typist>(device: &mut D, text: &str) -> Outcome<(), D> {
    let mut before = device.read_screen().await.ok();
    let newly_connected = device
        .connect_keyboard()
        .await
        .map_err(Stopped::BeforeSending)?;
    if newly_connected && let Some(screen) = before.take() {
        before = Some(restore_focus(device, screen).await?);
    }
    device.paste().await.map_err(Stopped::AfterSending)?;
    let text = words(text);
    let Some(before) = before.filter(|_| !text.is_empty()) else {
        return Ok(());
    };
    let mut field_seen = shows_a_field(&before);
    let mut latest = None;
    for wait in CONFIRM_POLLS_MS {
        device.wait_ms(wait).await.map_err(Stopped::AfterSending)?;
        if let Ok(after) = device.read_screen().await {
            if went_in(&before, &after, &text) {
                return Ok(());
            }
            field_seen |= shows_a_field(&after);
            latest = Some(after);
        }
    }
    if field_seen {
        Err(Stopped::Unconfirmed(latest.unwrap_or(before)))
    } else {
        Ok(())
    }
}
