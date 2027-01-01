use crate::control::batch::{
    ActionChannel, BatchError, ControlDriver, PreparedAction, ScreenElement, ScreenSnapshot,
    TAP_HOLD_MS, dispatch_prepared, prepare_action_channel, resolve_point,
};

const FOCUS_POLLS_MS: [u64; 4] = [200, 300, 400, 600];
const CONFIRM_POLLS_MS: [u64; 5] = [150, 250, 400, 600, 800];

fn focused(screen: &ScreenSnapshot) -> Option<&ScreenElement> {
    screen.elements.iter().find(|element| element.focused)
}

fn words(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn content(element: &ScreenElement) -> impl Iterator<Item = &str> {
    [
        Some(element.label.as_str()),
        element.text.as_deref(),
        element.value.as_deref(),
    ]
    .into_iter()
    .flatten()
}

fn times_shown(screen: &ScreenSnapshot, text: &str) -> usize {
    screen
        .elements
        .iter()
        .flat_map(content)
        .map(|shown| words(shown).matches(text).count())
        .sum()
}

fn went_in(before: &ScreenSnapshot, after: &ScreenSnapshot, text: &str) -> bool {
    if times_shown(after, text) > times_shown(before, text) {
        return true;
    }
    match (focused(before), focused(after)) {
        (Some(old), Some(new)) => old.kind == new.kind && !content(old).eq(content(new)),
        _ => false,
    }
}

fn same_field(screen: &ScreenSnapshot, field: &ScreenElement) -> Option<(f64, f64)> {
    let mut matches = screen
        .elements
        .iter()
        .filter(|element| element.kind == field.kind && content(element).eq(content(field)));
    let only = matches.next().filter(|_| matches.next().is_none())?;
    Some((only.x?, only.y?))
}

async fn restore_focus<D: ControlDriver>(
    driver: &mut D,
    before: ScreenSnapshot,
) -> Result<ScreenSnapshot, BatchError> {
    let Some(field) = focused(&before).cloned() else {
        return Ok(before);
    };
    let mut now = driver.read_screen(false).await?;
    for wait in FOCUS_POLLS_MS {
        if focused(&now).is_some() {
            return Ok(now);
        }
        driver.sleep_ms(wait).await?;
        now = driver.read_screen(false).await?;
    }
    if focused(&now).is_some() {
        return Ok(now);
    }
    let lost = || {
        BatchError::NotSent(
            "the text field lost its focus when the keyboard connected; tap the field and type again"
                .into(),
        )
    };
    let (x, y) = same_field(&now, &field).ok_or_else(lost)?;
    prepare_action_channel(driver, ActionChannel::Touch).await?;
    let point = resolve_point(driver.display(), x, y, false)?;
    let tap = PreparedAction::Tap {
        point,
        hold_ms: TAP_HOLD_MS,
    };
    dispatch_prepared(driver, tap).await?;
    for wait in FOCUS_POLLS_MS {
        driver.sleep_ms(wait).await?;
        now = driver.read_screen(false).await?;
        if focused(&now).is_some() {
            return Ok(now);
        }
    }
    Err(lost())
}

pub(crate) async fn type_text<D: ControlDriver>(
    driver: &mut D,
    text: &str,
    keyboard_connected: bool,
    executed: usize,
) -> Result<(), BatchError> {
    let before_send = |err: BatchError| err.at_action(executed, false);
    let after_send = |err: BatchError| err.at_action(executed, true);
    let mut before = if driver.has_screen_reader() {
        driver.read_screen(false).await.ok()
    } else {
        None
    };
    prepare_action_channel(driver, ActionChannel::Paste)
        .await
        .map_err(before_send)?;
    if !keyboard_connected && let Some(screen) = before.take() {
        before = Some(restore_focus(driver, screen).await.map_err(before_send)?);
    }
    dispatch_prepared(driver, PreparedAction::Paste { text })
        .await
        .map_err(after_send)?;
    let text = words(text);
    let Some(before) = before.filter(|_| !text.is_empty()) else {
        return Ok(());
    };
    let mut latest = None;
    for wait in CONFIRM_POLLS_MS {
        driver.sleep_ms(wait).await.map_err(after_send)?;
        if let Ok(after) = driver.read_screen(false).await {
            if went_in(&before, &after, &text) {
                return Ok(());
            }
            latest = Some(after);
        }
    }
    Err(BatchError::TextUnconfirmed {
        screen: latest.unwrap_or(before),
        executed,
    })
}
