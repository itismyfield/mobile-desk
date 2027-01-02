use crate::control::clock::only_time_passed;
use crate::control::coords::{CoordsError, DisplayMetrics};
use mobile_desk_control::ddi::DdiError;
use mobile_desk_control::input::{Point, SETTINGS_BUNDLE, SETTINGS_SCREENS, settings_url};
use mobile_desk_control::typing::{
    self, KeyboardWaitOutcome, Stopped, Typed, TypingTimings, Typist,
};
use serde::{Deserialize, Serialize};
use std::fmt;
use std::future::Future;
use std::time::{Duration, Instant};

pub const COMMAND_USAGE: u8 = 0xe3;
pub const SHIFT_USAGE: u8 = 0xe1;
pub const TAP_HOLD_MS: u64 = 150;
pub const MULTI_TAP_HOLD_MS: u64 = 45;
pub const DOUBLE_TAP_GAP_MS: u64 = 80;
pub const DEFAULT_LONG_PRESS_MS: u64 = 800;
pub const KEY_HOLD_MS: u64 = 12;
pub const MAX_HOLD_MS: u64 = 5_000;
pub const MAX_WAIT_MS: u64 = 5_000;
pub const DEFAULT_WAIT_TIMEOUT_MS: u64 = 5_000;
pub const DEFAULT_STABLE_POLLS: u32 = 2;
pub const ADAPTIVE_POLL_INTERVALS_MS: &[u64] = &[150, 250, 400, 650, 1_000];
pub const MAX_SWIPE_MS: u64 = 5_000;
pub const SETTLE_POLL_MS: u64 = 150;
pub const SETTLE_LIMIT_MS: u64 = 4_000;
pub const NO_CHANGE_LIMIT_MS: u64 = 1_500;
pub const NO_APP_SWITCH_LIMIT_MS: u64 = 2_500;
const TICK_SHIFT_PT: f64 = 4.0;
pub const APP_SWITCHER_SWIPE_MS: u64 = 800;
pub const APP_SWITCHER_END_HOLD_MS: u64 = 200;

pub fn adaptive_poll_interval_ms(poll_index: usize) -> u64 {
    ADAPTIVE_POLL_INTERVALS_MS
        .get(poll_index)
        .copied()
        .unwrap_or(1_000)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ScreenElement {
    #[serde(default, rename = "type", alias = "role")]
    pub kind: String,
    #[serde(default)]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub x: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub y: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub focused: bool,
}

impl ScreenElement {
    fn matches_text(&self, needle_lower: &str, exact: bool) -> bool {
        for candidate in typing::Element::content(self) {
            if candidate.is_empty() {
                continue;
            }
            let lower = candidate.to_lowercase();
            if exact {
                if lower == needle_lower {
                    return true;
                }
            } else if lower.contains(needle_lower) {
                return true;
            }
        }
        false
    }

    fn only_ticked_to(&self, now: &Self, apart_ms: u64) -> bool {
        let ticked = |old: &Option<String>, new: &Option<String>| match (old, new) {
            (Some(old), Some(new)) => only_time_passed(old, new, apart_ms),
            _ => old == new,
        };
        let shows_other_text =
            (&self.label, &self.text, &self.value) != (&now.label, &now.text, &now.value);
        let in_place = match (self.x, now.x) {
            (Some(old), Some(new)) => (old - new).abs() <= TICK_SHIFT_PT,
            (old, new) => old == new,
        };
        shows_other_text
            && in_place
            && self.kind != "PickerWheel"
            && (&self.kind, self.y, self.enabled, self.focused)
                == (&now.kind, now.y, now.enabled, now.focused)
            && only_time_passed(&self.label, &now.label, apart_ms)
            && ticked(&self.text, &now.text)
            && ticked(&self.value, &now.value)
    }
}

impl typing::Element for ScreenElement {
    fn kind(&self) -> &str {
        &self.kind
    }

    fn focused(&self) -> bool {
        self.focused
    }

    fn center(&self) -> Option<(f64, f64)> {
        Some((self.x?, self.y?))
    }

    fn content(&self) -> impl Iterator<Item = &str> {
        [
            Some(self.label.as_str()),
            self.text.as_deref(),
            self.value.as_deref(),
        ]
        .into_iter()
        .flatten()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct ScreenSnapshot {
    pub elements: Vec<ScreenElement>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screenshot_path: Option<String>,
    #[serde(skip)]
    pub app: Option<i64>,
}

impl AsRef<[ScreenElement]> for ScreenSnapshot {
    fn as_ref(&self) -> &[ScreenElement] {
        &self.elements
    }
}

impl ScreenSnapshot {
    pub fn contains_text(&self, needle: &str, exact: bool) -> bool {
        let needle_lower = needle.to_lowercase();
        self.elements
            .iter()
            .any(|el| el.matches_text(&needle_lower, exact))
    }

    fn only_ticked_to(&self, now: &Self, apart_ms: u64) -> bool {
        self.app == now.app
            && self.elements.len() == now.elements.len()
            && self
                .elements
                .iter()
                .zip(&now.elements)
                .all(|(old, new)| old == new || old.only_ticked_to(new, apart_ms))
    }
}

pub fn parse_screen_output(raw: &str) -> Result<ScreenSnapshot, BatchError> {
    let invalid = |err| BatchError::Driver(format!("invalid screen elements: {err}"));
    let value: serde_json::Value = serde_json::from_str(raw).map_err(invalid)?;
    if value.is_array() {
        return Ok(ScreenSnapshot {
            elements: serde_json::from_value(value).map_err(invalid)?,
            ..Default::default()
        });
    }
    serde_json::from_value(value).map_err(invalid)
}

pub fn parse_screenshot_output(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(trimmed) {
        if let Some(s) = value.as_str() {
            let path = s.trim();
            return (!path.is_empty()).then(|| path.to_owned());
        }
        if let Some(obj) = value.as_object() {
            return obj
                .get("screenshot_path")
                .or_else(|| obj.get("path"))
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
        }
    }
    trimmed
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(str::to_owned)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WaitTimeoutInfo {
    pub op: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub missing_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub still_present_text: Option<String>,
    pub message: String,
    pub elapsed_ms: u64,
    pub polls: u32,
    pub executed: usize,
    pub screen: ScreenSnapshot,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screen_error: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct TypingTimingEntry {
    pub index: usize,
    #[serde(flatten)]
    pub timings: TypingTimings,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct BatchOutcome {
    pub executed: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenSnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screen_error: Option<String>,
    pub settled: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub typing_timings: Vec<TypingTimingEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TapTextCandidate {
    pub role: String,
    pub label: String,
    pub x: f64,
    pub y: f64,
}

fn is_interactive_role(kind: &str) -> bool {
    matches!(
        kind.trim().to_ascii_lowercase().as_str(),
        "button"
            | "tab"
            | "switch"
            | "input"
            | "link"
            | "textfield"
            | "text_field"
            | "securetextfield"
            | "secure_text_field"
            | "searchfield"
            | "search_field"
            | "toggle"
            | "checkbox"
            | "menuitem"
            | "menu_item"
            | "key"
            | "keyboard_key"
            | "cell"
            | "icon"
            | "textview"
            | "slider"
            | "pickerwheel"
    )
}

fn narrow_candidates(matches: Vec<(TapTextCandidate, bool, bool)>) -> Vec<TapTextCandidate> {
    let interactive = if matches.iter().any(|(_, interactive, _)| *interactive) {
        matches
            .into_iter()
            .filter(|(_, interactive, _)| *interactive)
            .collect()
    } else {
        matches
    };
    let enabled = if interactive.iter().any(|(_, _, enabled)| *enabled) {
        interactive
            .into_iter()
            .filter(|(_, _, enabled)| *enabled)
            .collect()
    } else {
        interactive
    };
    enabled
        .into_iter()
        .map(|(candidate, _, _)| candidate)
        .collect()
}

pub fn resolve_tap_text(
    snapshot: &ScreenSnapshot,
    display: &DisplayMetrics,
    text: &str,
    exact: Option<bool>,
) -> Result<TapTextCandidate, BatchError> {
    let needle = text.trim().to_lowercase();
    if needle.is_empty() || text.contains('\0') {
        return Err(BatchError::InvalidAction("invalid tap_text label".into()));
    }
    let (w_pt, h_pt) = display.displayed_points()?;

    let mut exact_matches: Vec<(TapTextCandidate, bool, bool)> = Vec::new();
    let mut sub_matches: Vec<(TapTextCandidate, bool, bool)> = Vec::new();
    let allow_substring = exact != Some(true);

    for el in &snapshot.elements {
        let (Some(x_pt), Some(y_pt)) = (el.x, el.y) else {
            continue;
        };
        if !x_pt.is_finite() || !y_pt.is_finite() {
            continue;
        }
        if x_pt < 0.0 || y_pt < 0.0 || x_pt > w_pt || y_pt > h_pt {
            continue;
        }
        let labels = [Some(el.label.trim()), el.text.as_deref().map(str::trim)];
        let mut matched_exact = false;
        let mut matched_sub = false;
        for cand_str in labels.into_iter().flatten() {
            if cand_str.is_empty() {
                continue;
            }
            let lower = cand_str.to_lowercase();
            if lower == needle {
                matched_exact = true;
                break;
            }
            if allow_substring && lower.contains(&needle) {
                matched_sub = true;
            }
        }
        if !matched_exact && !matched_sub {
            continue;
        }
        let display_label = if !el.label.trim().is_empty() {
            el.label.trim().to_owned()
        } else {
            el.text.as_deref().unwrap_or("").trim().to_owned()
        };
        let candidate = TapTextCandidate {
            role: el.kind.clone(),
            label: display_label,
            x: x_pt,
            y: y_pt,
        };
        let interactive = is_interactive_role(&el.kind);
        let enabled = el.enabled != Some(false);
        if matched_exact {
            exact_matches.push((candidate, interactive, enabled));
        } else {
            sub_matches.push((candidate, interactive, enabled));
        }
    }

    let selected = if !exact_matches.is_empty() {
        narrow_candidates(exact_matches)
    } else if allow_substring {
        narrow_candidates(sub_matches)
    } else {
        Vec::new()
    };

    match selected.len() {
        0 => Err(BatchError::TapTextNotFound {
            text: text.to_owned(),
            screen: snapshot.clone(),
            executed: 0,
        }),
        1 => Ok(selected.into_iter().next().unwrap()),
        _ => Err(BatchError::AmbiguousTapText {
            text: text.to_owned(),
            candidates: selected,
            executed: 0,
        }),
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum BatchError {
    Coords(CoordsError),
    InvalidAction(String),
    Driver(String),
    NotSent(String),
    DeveloperImage(DdiError),
    ActionFailed {
        executed: usize,
        delivery_uncertain: bool,
        error: String,
    },
    WaitTimeout(Box<WaitTimeoutInfo>),
    AmbiguousTapText {
        text: String,
        candidates: Vec<TapTextCandidate>,
        executed: usize,
    },
    TapTextNotFound {
        text: String,
        screen: ScreenSnapshot,
        executed: usize,
    },
    TextUnconfirmed {
        screen: ScreenSnapshot,
        executed: usize,
        timings: TypingTimings,
    },
}

impl fmt::Display for BatchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Coords(err) => write!(f, "{err}"),
            Self::InvalidAction(msg) => write!(f, "invalid batch action: {msg}"),
            Self::Driver(msg) | Self::NotSent(msg) => write!(f, "device driver error: {msg}"),
            Self::DeveloperImage(DdiError::NotConfigured) => write!(
                f,
                "이 Mac에 Xcode 개발자 이미지가 없습니다. Xcode를 설치하거나 폰에서 Mobile Desk를 열어 주세요 (ddi_not_mounted)"
            ),
            Self::DeveloperImage(err) => write!(
                f,
                "폰에 개발자 이미지를 올리지 못했습니다. 다시 시도하거나 폰에서 Mobile Desk를 열어 주세요 ({})",
                err.detail()
            ),
            Self::ActionFailed {
                executed, error, ..
            } => write!(f, "action {executed} failed: {error}"),
            Self::WaitTimeout(info) => write!(f, "{}", info.message),
            Self::AmbiguousTapText {
                text, candidates, ..
            } => write!(
                f,
                "ambiguous tap_text \"{text}\": {} matching candidates",
                candidates.len()
            ),
            Self::TapTextNotFound { text, .. } => {
                write!(f, "tap_text \"{text}\" not found on screen")
            }
            Self::TextUnconfirmed { .. } => write!(
                f,
                "the text may not have gone in; look at the field before typing again, and check for an Allow Paste prompt"
            ),
        }
    }
}

impl std::error::Error for BatchError {}

impl BatchError {
    pub(crate) fn at_action(self, executed: usize, delivery_uncertain: bool) -> Self {
        match self {
            Self::WaitTimeout(_) | Self::TextUnconfirmed { .. } => self,
            Self::AmbiguousTapText {
                text, candidates, ..
            } => Self::AmbiguousTapText {
                text,
                candidates,
                executed,
            },
            Self::TapTextNotFound { text, screen, .. } => Self::TapTextNotFound {
                text,
                screen,
                executed,
            },
            other => Self::ActionFailed {
                executed,
                delivery_uncertain: delivery_uncertain && !matches!(other, Self::NotSent(_)),
                error: other.to_string(),
            },
        }
    }

    pub fn screen(&self) -> Option<&ScreenSnapshot> {
        match self {
            Self::WaitTimeout(info) => Some(&info.screen),
            Self::TapTextNotFound { screen, .. } | Self::TextUnconfirmed { screen, .. } => {
                Some(screen)
            }
            _ => None,
        }
    }

    pub fn delivery_uncertain(&self) -> bool {
        matches!(
            self,
            Self::TextUnconfirmed { .. }
                | Self::ActionFailed {
                    delivery_uncertain: true,
                    ..
                }
        )
    }

    pub fn failure_payload(&self) -> serde_json::Value {
        use serde_json::json;
        let (executed, uncertain, mut body) = match self {
            Self::ActionFailed {
                executed,
                delivery_uncertain,
                error,
            } => (*executed, *delivery_uncertain, json!({ "error": error })),
            Self::WaitTimeout(info) => {
                let mut body = json!(info);
                body["error"] = json!("wait_timeout");
                (info.executed, false, body)
            }
            Self::AmbiguousTapText {
                text,
                candidates,
                executed,
            } => (
                *executed,
                false,
                json!({ "error": "ambiguous_tap_text", "text": text, "candidates": candidates }),
            ),
            Self::TapTextNotFound {
                text,
                screen,
                executed,
            } => (
                *executed,
                false,
                json!({ "error": "tap_text_not_found", "text": text, "screen": screen }),
            ),
            Self::TextUnconfirmed {
                screen,
                executed,
                timings,
            } => (
                *executed,
                true,
                json!({
                    "error": "text_unconfirmed",
                    "message": self.to_string(),
                    "screen": screen,
                    "timings": {
                        "typing": [TypingTimingEntry {
                            index: *executed,
                            timings: *timings,
                        }],
                    },
                }),
            ),
            _ => (0, false, json!({ "error": self.to_string() })),
        };
        body["ok"] = json!(false);
        body["executed"] = json!(executed);
        body["failed_index"] = json!(executed);
        body["delivery_uncertain"] = json!(uncertain);
        body
    }
}

impl From<CoordsError> for BatchError {
    fn from(value: CoordsError) -> Self {
        Self::Coords(value)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum BatchAction {
    Open {
        #[serde(alias = "app")]
        bundle_id: String,
        #[serde(default)]
        url: Option<String>,
    },
    OpenSetting {
        name: String,
    },
    Tap {
        x: f64,
        y: f64,
        #[serde(default)]
        normalized: bool,
        #[serde(default)]
        hold_ms: Option<u64>,
    },
    TapText {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        exact: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        same_screen: Option<bool>,
    },
    DoubleTap {
        x: f64,
        y: f64,
        #[serde(default)]
        normalized: bool,
    },
    LongPress {
        x: f64,
        y: f64,
        #[serde(default)]
        normalized: bool,
        #[serde(default = "default_long_press_ms")]
        duration_ms: u64,
    },
    Swipe {
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
        #[serde(default = "default_swipe_ms")]
        duration_ms: u64,
        #[serde(default)]
        normalized: bool,
    },
    Type {
        text: String,
    },
    Paste {
        text: String,
    },
    Key {
        #[serde(alias = "key")]
        name: String,
    },
    Home {},
    Wait {
        #[serde(alias = "milliseconds")]
        ms: u64,
    },
    WaitForText {
        text: String,
        #[serde(default = "default_wait_timeout_ms")]
        timeout_ms: u64,
        #[serde(default)]
        exact: bool,
    },
    WaitForTextGone {
        text: String,
        #[serde(default = "default_wait_timeout_ms")]
        timeout_ms: u64,
        #[serde(default)]
        exact: bool,
    },
    WaitForStable {
        #[serde(default = "default_wait_timeout_ms")]
        timeout_ms: u64,
        #[serde(default = "default_stable_polls")]
        stable_polls: u32,
    },
}

fn default_swipe_ms() -> u64 {
    300
}

fn default_long_press_ms() -> u64 {
    DEFAULT_LONG_PRESS_MS
}

fn default_wait_timeout_ms() -> u64 {
    DEFAULT_WAIT_TIMEOUT_MS
}

fn default_stable_polls() -> u32 {
    DEFAULT_STABLE_POLLS
}

fn default_return_screen() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct BatchSpec {
    pub actions: Vec<BatchAction>,
    pub return_screen: bool,
    pub include_screenshot: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(untagged)]
pub enum BatchInput {
    List(Vec<BatchAction>),
    Wrapped {
        actions: Vec<BatchAction>,
        #[serde(default = "default_return_screen")]
        return_screen: bool,
        #[serde(default)]
        include_screenshot: bool,
    },
}

#[derive(Debug, Clone, Deserialize)]
struct WrappedBatchInput {
    actions: Vec<BatchAction>,
    #[serde(default = "default_return_screen")]
    return_screen: bool,
    #[serde(default)]
    include_screenshot: bool,
}

impl BatchInput {
    pub fn parse_json(raw: &str) -> Result<Self, serde_json::Error> {
        if raw.trim_start().starts_with('[') {
            let actions: Vec<BatchAction> = serde_json::from_str(raw)?;
            Ok(Self::List(actions))
        } else {
            let wrapped: WrappedBatchInput = serde_json::from_str(raw)?;
            Ok(Self::Wrapped {
                actions: wrapped.actions,
                return_screen: wrapped.return_screen,
                include_screenshot: wrapped.include_screenshot,
            })
        }
    }

    pub fn into_actions(self) -> Vec<BatchAction> {
        match self {
            Self::List(actions) | Self::Wrapped { actions, .. } => actions,
        }
    }

    pub fn into_spec(self) -> BatchSpec {
        match self {
            Self::List(actions) => BatchSpec {
                actions,
                return_screen: true,
                include_screenshot: false,
            },
            Self::Wrapped {
                actions,
                return_screen,
                include_screenshot,
            } => BatchSpec {
                actions,
                return_screen,
                include_screenshot,
            },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HidKeySpec {
    pub code: u8,
    pub shift: bool,
    pub command: bool,
}

pub fn lookup_hid_key(name: &str) -> Option<HidKeySpec> {
    let prefix = ["command+", "cmd+", "meta+"]
        .into_iter()
        .find_map(|p| name.strip_prefix(p));
    let key = prefix.unwrap_or(name);
    let command = prefix.is_some() || matches!(key, "spotlight" | "home");
    let mut shift = false;
    let code = match key {
        "escape" | "esc" => 0x29,
        "right" => 0x4f,
        "left" => 0x50,
        "down" => 0x51,
        "up" => 0x52,
        "tab" => 0x2b,
        "space" | " " | "spotlight" => 0x2c,
        "enter" | "return" => 0x28,
        "delete" | "backspace" => 0x2a,
        "home" => 0x0b,
        _ if key.len() == 1 => {
            let byte = key.as_bytes()[0];
            if byte.is_ascii_alphabetic() {
                shift = byte.is_ascii_uppercase();
                4 + (byte.to_ascii_lowercase() - b'a')
            } else {
                let plain = b"1234567890-=[]\\;'`,./";
                let shifted = b"!@#$%^&*()_+{}|:\"~<>?";
                let index = plain.iter().position(|c| *c == byte).or_else(|| {
                    shift = true;
                    shifted.iter().position(|c| *c == byte)
                })?;
                [
                    0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2d, 0x2e, 0x2f,
                    0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38,
                ][index]
            }
        }
        _ => return None,
    };
    Some(HidKeySpec {
        code,
        shift,
        command,
    })
}

pub fn normalize_open_url(raw: &str) -> Result<String, BatchError> {
    if raw.is_empty()
        || raw.len() > 2048
        || raw.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(BatchError::InvalidAction("invalid open url".into()));
    }
    if mobile_desk_control::input::https(raw) {
        return Ok(raw.to_owned());
    }
    if let Some(rest) = raw.strip_prefix(concat!("http:", "/", "/")) {
        let upgraded = format!("{}{rest}", concat!("https:", "/", "/"));
        if mobile_desk_control::input::https(&upgraded) {
            return Ok(upgraded);
        }
        return Err(BatchError::InvalidAction("invalid http url".into()));
    }
    let lower = raw.to_ascii_lowercase();
    if lower == "app-settings:" || lower.starts_with("app-prefs:") {
        return Ok(raw.to_owned());
    }
    Err(BatchError::InvalidAction(
        "url must be https, http, or iOS Settings URL; use open_setting for named Settings screens"
            .into(),
    ))
}

pub fn supported_setting_names() -> String {
    SETTINGS_SCREENS.map(|(name, _)| name).join(", ")
}

fn resolve_setting(name: &str) -> Result<&'static str, BatchError> {
    settings_url(name).ok_or_else(|| {
        BatchError::InvalidAction(format!(
            "unknown setting {name:?}; supported names: {}",
            supported_setting_names()
        ))
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActionChannel {
    Touch,
    Keyboard,
    Paste,
    App { with_url: bool },
}

pub fn is_retriable_presend_error(err: &BatchError) -> bool {
    let BatchError::Driver(msg) = err else {
        return false;
    };
    !(msg.contains("inner_unavailable")
        || msg.starts_with("proxy error:")
        || msg == "proxy address required"
        || msg == "invalid proxy token"
        || msg.starts_with("invalid proxy header")
        || msg.starts_with("usbmuxd address error:")
        || msg == "session reconnect unsupported"
        || msg == "session reconnect target unavailable")
}

pub trait ControlDriver: Send {
    fn display(&self) -> &DisplayMetrics;
    fn prepare_channel(
        &mut self,
        _channel: ActionChannel,
    ) -> impl Future<Output = Result<(), BatchError>> + Send {
        async { Ok(()) }
    }
    fn can_reconnect(&self) -> bool {
        false
    }
    fn reconnect(&mut self) -> impl Future<Output = Result<(), BatchError>> + Send {
        async { Err(BatchError::Driver("session reconnect unsupported".into())) }
    }
    fn refresh_display(&mut self) -> impl Future<Output = Result<(), BatchError>> + Send {
        async { Ok(()) }
    }
    fn run_prepared(
        &mut self,
        _action: &PreparedAction<'_>,
    ) -> impl Future<Output = Result<bool, BatchError>> + Send {
        async { Ok(false) }
    }
    fn open_app(
        &mut self,
        bundle_id: &str,
        url: Option<&str>,
    ) -> impl Future<Output = Result<(), BatchError>> + Send;
    fn touch_contact(
        &mut self,
        point: Point,
        down: bool,
    ) -> impl Future<Output = Result<(), BatchError>> + Send;
    fn key_event(
        &mut self,
        usage: u8,
        down: bool,
    ) -> impl Future<Output = Result<(), BatchError>> + Send;
    fn set_pasteboard(&mut self, text: &str)
    -> impl Future<Output = Result<(), BatchError>> + Send;
    fn sleep_ms(&mut self, ms: u64) -> impl Future<Output = Result<(), BatchError>> + Send;
    fn has_screen_reader(&self) -> bool {
        false
    }
    fn read_front_app(
        &mut self,
    ) -> impl Future<Output = Result<Option<ScreenSnapshot>, BatchError>> + Send {
        async { Ok(self.read_screen(false).await.ok()) }
    }
    fn read_screen(
        &mut self,
        _include_screenshot: bool,
    ) -> impl Future<Output = Result<ScreenSnapshot, BatchError>> + Send {
        async {
            Err(BatchError::InvalidAction(
                "screen reader unavailable for wait_for_* or trailing screen".into(),
            ))
        }
    }
}

fn resolve_point(
    display: &DisplayMetrics,
    x: f64,
    y: f64,
    normalized: bool,
) -> Result<Point, BatchError> {
    if normalized {
        Ok(display.map_normalized(x, y)?)
    } else {
        Ok(display.map_display_point(x, y)?)
    }
}

pub fn validate_batch(display: &DisplayMetrics, actions: &[BatchAction]) -> Result<(), BatchError> {
    if actions.is_empty() {
        return Err(BatchError::InvalidAction("empty action batch".into()));
    }
    let mut saw_open = false;
    for action in actions {
        match action {
            BatchAction::Open { bundle_id, url, .. } => {
                if bundle_id.trim().is_empty() || bundle_id.chars().any(char::is_control) {
                    return Err(BatchError::InvalidAction("invalid bundle_id".into()));
                }
                if let Some(target_url) = url {
                    normalize_open_url(target_url)?;
                }
                saw_open = true;
            }
            BatchAction::OpenSetting { name } => {
                resolve_setting(name)?;
                saw_open = true;
            }
            BatchAction::Tap {
                x,
                y,
                normalized,
                hold_ms,
                ..
            } => {
                if !x.is_finite() || !y.is_finite() || *x < 0.0 || *y < 0.0 {
                    return Err(BatchError::InvalidAction("invalid tap coordinates".into()));
                }
                if *normalized || !saw_open {
                    resolve_point(display, *x, *y, *normalized)?;
                }
                if hold_ms == &Some(0) {
                    return Err(BatchError::InvalidAction("tap hold_ms must be > 0".into()));
                }
            }
            BatchAction::TapText { text, .. } => {
                if text.trim().is_empty() || text.contains('\0') {
                    return Err(BatchError::InvalidAction("invalid tap_text label".into()));
                }
            }
            BatchAction::DoubleTap {
                x, y, normalized, ..
            } => {
                if !x.is_finite() || !y.is_finite() || *x < 0.0 || *y < 0.0 {
                    return Err(BatchError::InvalidAction(
                        "invalid double_tap coordinates".into(),
                    ));
                }
                if *normalized || !saw_open {
                    resolve_point(display, *x, *y, *normalized)?;
                }
            }
            BatchAction::LongPress {
                x,
                y,
                normalized,
                duration_ms,
                ..
            } => {
                if !x.is_finite() || !y.is_finite() || *x < 0.0 || *y < 0.0 {
                    return Err(BatchError::InvalidAction(
                        "invalid long_press coordinates".into(),
                    ));
                }
                if *duration_ms == 0 {
                    return Err(BatchError::InvalidAction(
                        "long_press duration_ms must be > 0".into(),
                    ));
                }
                if *normalized || !saw_open {
                    resolve_point(display, *x, *y, *normalized)?;
                }
            }
            BatchAction::Swipe {
                from_x,
                from_y,
                to_x,
                to_y,
                duration_ms,
                normalized,
                ..
            } => {
                if ![from_x, from_y, to_x, to_y]
                    .into_iter()
                    .all(|v| v.is_finite() && *v >= 0.0)
                {
                    return Err(BatchError::InvalidAction(
                        "invalid swipe coordinates".into(),
                    ));
                }
                if *duration_ms == 0 {
                    return Err(BatchError::InvalidAction(
                        "swipe duration_ms must be > 0".into(),
                    ));
                }
                if from_x == to_x && from_y == to_y {
                    return Err(BatchError::InvalidAction(
                        "swipe start and end must differ".into(),
                    ));
                }
                if *normalized || !saw_open {
                    let start = resolve_point(display, *from_x, *from_y, *normalized)?;
                    let end = resolve_point(display, *to_x, *to_y, *normalized)?;
                    if start == end {
                        return Err(BatchError::InvalidAction(
                            "swipe endpoints collapse to same point".into(),
                        ));
                    }
                }
            }
            BatchAction::Type { text, .. } | BatchAction::Paste { text, .. } => {
                if text.is_empty() || text.len() > 4096 || text.contains('\0') {
                    return Err(BatchError::InvalidAction("invalid text payload".into()));
                }
            }
            BatchAction::Key { name, .. } => {
                if name != "app_switcher" && lookup_hid_key(name).is_none() {
                    return Err(BatchError::InvalidAction(format!("unknown key: {name}")));
                }
            }
            BatchAction::Home { .. } => {}
            BatchAction::Wait { ms, .. } => {
                if *ms == 0 {
                    return Err(BatchError::InvalidAction("wait ms must be > 0".into()));
                }
            }
            BatchAction::WaitForText {
                text, timeout_ms, ..
            }
            | BatchAction::WaitForTextGone {
                text, timeout_ms, ..
            } => {
                if text.trim().is_empty() || text.contains('\0') {
                    return Err(BatchError::InvalidAction("invalid wait text".into()));
                }
                if *timeout_ms == 0 {
                    return Err(BatchError::InvalidAction(
                        "wait timeout_ms must be > 0".into(),
                    ));
                }
            }
            BatchAction::WaitForStable {
                timeout_ms,
                stable_polls,
            } => {
                if *timeout_ms == 0 {
                    return Err(BatchError::InvalidAction(
                        "wait timeout_ms must be > 0".into(),
                    ));
                }
                if *stable_polls < 2 {
                    return Err(BatchError::InvalidAction(
                        "wait_for_stable stable_polls must be >= 2".into(),
                    ));
                }
            }
        }
    }
    Ok(())
}

async fn send_key_spec<D: ControlDriver>(
    driver: &mut D,
    spec: HidKeySpec,
) -> Result<(), BatchError> {
    if spec.command {
        driver.key_event(COMMAND_USAGE, true).await?;
        driver.sleep_ms(KEY_HOLD_MS).await?;
    }
    if spec.shift {
        driver.key_event(SHIFT_USAGE, true).await?;
        driver.sleep_ms(KEY_HOLD_MS).await?;
    }
    driver.key_event(spec.code, true).await?;
    driver.sleep_ms(KEY_HOLD_MS).await?;
    driver.key_event(spec.code, false).await?;
    if spec.shift {
        driver.sleep_ms(KEY_HOLD_MS).await?;
        driver.key_event(SHIFT_USAGE, false).await?;
    }
    if spec.command {
        driver.sleep_ms(KEY_HOLD_MS).await?;
        driver.key_event(COMMAND_USAGE, false).await?;
    }
    Ok(())
}

async fn paste_text<D: ControlDriver>(driver: &mut D, text: &str) -> Result<(), BatchError> {
    if text.is_empty() || text.len() > 4096 || text.contains('\0') {
        return Err(BatchError::InvalidAction("invalid paste text".into()));
    }
    driver.set_pasteboard(text).await?;
    send_key_spec(
        driver,
        HidKeySpec {
            code: 0x19,
            shift: false,
            command: true,
        },
    )
    .await
}

async fn run_tap<D: ControlDriver>(
    driver: &mut D,
    point: Point,
    hold_ms: u64,
) -> Result<(), BatchError> {
    driver.touch_contact(point, true).await?;
    let hold_res = driver.sleep_ms(hold_ms).await;
    let release_res = driver.touch_contact(point, false).await;
    hold_res?;
    release_res
}

async fn run_swipe<D: ControlDriver>(
    driver: &mut D,
    start: Point,
    end: Point,
    duration_ms: u64,
    end_hold_ms: u64,
) -> Result<(), BatchError> {
    let clamped_duration = duration_ms.clamp(1, MAX_SWIPE_MS);
    if start == end {
        return Err(BatchError::InvalidAction("invalid swipe parameters".into()));
    }
    let steps = clamped_duration.div_ceil(16).max(1);
    let step_delay = (clamped_duration / steps).max(1);
    driver.touch_contact(start, true).await?;
    let mut current = start;
    let mut motion_err: Option<BatchError> = None;
    for index in 1..=steps {
        if let Err(err) = driver.sleep_ms(step_delay).await {
            motion_err = Some(err);
            break;
        }
        let t = index as f64 / steps as f64;
        let interp =
            |a: u16, b: u16| (f64::from(a) + (f64::from(b) - f64::from(a)) * t).round() as u16;
        current = (interp(start.0, end.0), interp(start.1, end.1));
        if let Err(err) = driver.touch_contact(current, true).await {
            motion_err = Some(err);
            break;
        }
    }
    if motion_err.is_none() && end_hold_ms > 0 {
        let clamped_end_hold = end_hold_ms.min(MAX_HOLD_MS);
        if let Err(err) = driver.sleep_ms(clamped_end_hold).await {
            motion_err = Some(err);
        }
    }
    let release_res = driver.touch_contact(current, false).await;
    if let Some(err) = motion_err {
        return Err(err);
    }
    release_res
}

pub enum PreparedAction<'a> {
    Open {
        bundle_id: &'a str,
        url: Option<String>,
    },
    Tap {
        point: Point,
        hold_ms: u64,
    },
    DoubleTap {
        point: Point,
    },
    Swipe {
        start: Point,
        end: Point,
        duration_ms: u64,
        end_hold_ms: u64,
    },
    Paste {
        text: &'a str,
    },
    Key {
        spec: HidKeySpec,
    },
    Wait {
        ms: u64,
    },
}

fn prepare_action<'a>(
    display: &DisplayMetrics,
    action: &'a BatchAction,
) -> Result<Option<PreparedAction<'a>>, BatchError> {
    match action {
        BatchAction::Open { bundle_id, url, .. } => {
            let normalized_url = url.as_deref().map(normalize_open_url).transpose()?;
            Ok(Some(PreparedAction::Open {
                bundle_id,
                url: normalized_url,
            }))
        }
        BatchAction::OpenSetting { name } => Ok(Some(PreparedAction::Open {
            bundle_id: SETTINGS_BUNDLE,
            url: Some(resolve_setting(name)?.to_owned()),
        })),
        BatchAction::Tap {
            x,
            y,
            normalized,
            hold_ms,
            ..
        } => {
            let point = resolve_point(display, *x, *y, *normalized)?;
            let hold_ms = hold_ms.unwrap_or(TAP_HOLD_MS).clamp(1, MAX_HOLD_MS);
            Ok(Some(PreparedAction::Tap { point, hold_ms }))
        }
        BatchAction::DoubleTap {
            x, y, normalized, ..
        } => {
            let point = resolve_point(display, *x, *y, *normalized)?;
            Ok(Some(PreparedAction::DoubleTap { point }))
        }
        BatchAction::LongPress {
            x,
            y,
            normalized,
            duration_ms,
            ..
        } => {
            let point = resolve_point(display, *x, *y, *normalized)?;
            let hold_ms = (*duration_ms).max(1);
            Ok(Some(PreparedAction::Tap { point, hold_ms }))
        }
        BatchAction::Swipe {
            from_x,
            from_y,
            to_x,
            to_y,
            duration_ms,
            normalized,
            ..
        } => {
            let start = resolve_point(display, *from_x, *from_y, *normalized)?;
            let end = resolve_point(display, *to_x, *to_y, *normalized)?;
            Ok(Some(PreparedAction::Swipe {
                start,
                end,
                duration_ms: *duration_ms,
                end_hold_ms: 0,
            }))
        }
        BatchAction::Type { text, .. } | BatchAction::Paste { text, .. } => {
            Ok(Some(PreparedAction::Paste { text }))
        }
        BatchAction::Key { name, .. } => {
            if name == "app_switcher" {
                let start = display.map_normalized(0.5, 0.999)?;
                let end = display.map_normalized(0.5, 0.60)?;
                Ok(Some(PreparedAction::Swipe {
                    start,
                    end,
                    duration_ms: APP_SWITCHER_SWIPE_MS,
                    end_hold_ms: APP_SWITCHER_END_HOLD_MS,
                }))
            } else {
                let spec = lookup_hid_key(name)
                    .ok_or_else(|| BatchError::InvalidAction(format!("unknown key: {name}")))?;
                Ok(Some(PreparedAction::Key { spec }))
            }
        }
        BatchAction::Home { .. } => {
            let spec = lookup_hid_key("home")
                .ok_or_else(|| BatchError::InvalidAction("unknown key: home".into()))?;
            Ok(Some(PreparedAction::Key { spec }))
        }
        BatchAction::Wait { ms, .. } => Ok(Some(PreparedAction::Wait {
            ms: (*ms).clamp(1, MAX_WAIT_MS),
        })),
        BatchAction::TapText { .. }
        | BatchAction::WaitForText { .. }
        | BatchAction::WaitForTextGone { .. }
        | BatchAction::WaitForStable { .. } => Ok(None),
    }
}

async fn dispatch_prepared<D: ControlDriver>(
    driver: &mut D,
    prepared: PreparedAction<'_>,
) -> Result<(), BatchError> {
    if driver.run_prepared(&prepared).await? {
        return Ok(());
    }
    match prepared {
        PreparedAction::Open { bundle_id, url } => {
            driver.open_app(bundle_id, url.as_deref()).await?;
            driver.refresh_display().await
        }
        PreparedAction::Tap { point, hold_ms } => run_tap(driver, point, hold_ms).await,
        PreparedAction::DoubleTap { point } => {
            run_tap(driver, point, MULTI_TAP_HOLD_MS).await?;
            driver.sleep_ms(DOUBLE_TAP_GAP_MS).await?;
            run_tap(driver, point, MULTI_TAP_HOLD_MS).await
        }
        PreparedAction::Swipe {
            start,
            end,
            duration_ms,
            end_hold_ms,
        } => run_swipe(driver, start, end, duration_ms, end_hold_ms).await,
        PreparedAction::Paste { text } => paste_text(driver, text).await,
        PreparedAction::Key { spec } => send_key_spec(driver, spec).await,
        PreparedAction::Wait { ms } => driver.sleep_ms(ms).await,
    }
}

async fn read_screen_with_timeout<D: ControlDriver>(
    driver: &mut D,
    include_screenshot: bool,
    budget_ms: u64,
) -> (Result<ScreenSnapshot, String>, u64, bool) {
    let start = Instant::now();
    let res = tokio::time::timeout(
        Duration::from_millis(budget_ms.max(1)),
        driver.read_screen(include_screenshot),
    )
    .await;
    let real_ms = start.elapsed().as_millis() as u64;
    match res {
        Ok(Ok(snapshot)) => (Ok(snapshot), real_ms, false),
        Ok(Err(err)) => (Err(err.to_string()), real_ms, false),
        Err(_) => (
            Err(format!(
                "screen read timed out after {}ms",
                budget_ms.max(1)
            )),
            real_ms,
            true,
        ),
    }
}

async fn finalize_timeout_screen<D: ControlDriver>(
    driver: &mut D,
    last_snapshot: Option<ScreenSnapshot>,
    include_screenshot: bool,
    limit_ms: u64,
    had_read_error: bool,
) -> ScreenSnapshot {
    let Some(snap) = last_snapshot else {
        return ScreenSnapshot::default();
    };
    if include_screenshot && snap.screenshot_path.is_none() && !had_read_error {
        let shot_budget = limit_ms.clamp(1, 2_000);
        if let (Ok(with_shot), _, _) = read_screen_with_timeout(driver, true, shot_budget).await {
            return with_shot;
        }
    }
    snap
}

async fn run_wait_for_text<D: ControlDriver>(
    driver: &mut D,
    text: &str,
    timeout_ms: u64,
    exact: bool,
    expect_present: bool,
    executed: usize,
    include_screenshot: bool,
) -> Result<ScreenSnapshot, BatchError> {
    if !driver.has_screen_reader() {
        return Err(BatchError::InvalidAction(
            "screen reader required for wait_for_text".into(),
        ));
    }
    let limit_ms = timeout_ms.max(1);
    let mut elapsed_ms: u64 = 0;
    let mut poll_index: usize = 0;
    let mut polls: u32 = 0;
    let mut last_snapshot: Option<ScreenSnapshot> = None;
    let mut last_read_ms: u64 = 0;

    loop {
        let remaining_before = limit_ms.saturating_sub(elapsed_ms);
        let (read_res, poll_real_ms, timed_out) = read_screen_with_timeout(
            driver,
            false,
            remaining_before.max(last_read_ms.saturating_mul(2)),
        )
        .await;
        polls += 1;

        let last_error;
        match read_res {
            Ok(snapshot) => {
                elapsed_ms = elapsed_ms.saturating_add(poll_real_ms);
                last_read_ms = poll_real_ms;
                last_error = None;
                let matched = snapshot.contains_text(text, exact);
                if matched == expect_present {
                    return Ok(snapshot);
                }
                last_snapshot = Some(snapshot);
            }
            Err(err) => {
                if timed_out {
                    elapsed_ms = limit_ms.max(elapsed_ms.saturating_add(poll_real_ms));
                } else {
                    elapsed_ms = elapsed_ms.saturating_add(poll_real_ms);
                }
                last_error = Some(err);
            }
        }

        if elapsed_ms >= limit_ms {
            let final_screen = finalize_timeout_screen(
                driver,
                last_snapshot,
                include_screenshot,
                limit_ms,
                last_error.is_some(),
            )
            .await;
            let error_suffix = last_error
                .as_deref()
                .map(|e| format!(" (last screen read error: {e})"))
                .unwrap_or_default();
            let (op, missing_text, still_present_text, message) = if expect_present {
                (
                    "wait_for_text".to_owned(),
                    Some(text.to_owned()),
                    None,
                    format!(
                        "wait_for_text timed out after {elapsed_ms}ms: text \"{text}\" not found on screen{error_suffix}"
                    ),
                )
            } else {
                (
                    "wait_for_text_gone".to_owned(),
                    None,
                    Some(text.to_owned()),
                    format!(
                        "wait_for_text_gone timed out after {elapsed_ms}ms: text \"{text}\" still present on screen{error_suffix}"
                    ),
                )
            };
            return Err(BatchError::WaitTimeout(Box::new(WaitTimeoutInfo {
                op,
                missing_text,
                still_present_text,
                message,
                elapsed_ms,
                polls,
                executed,
                screen: final_screen,
                screen_error: last_error,
            })));
        }

        let remaining = limit_ms.saturating_sub(elapsed_ms);
        let delay = adaptive_poll_interval_ms(poll_index).min(remaining).max(1);
        poll_index += 1;
        let sleep_start = Instant::now();
        driver.sleep_ms(delay).await?;
        let sleep_real_ms = sleep_start.elapsed().as_millis() as u64;
        elapsed_ms = elapsed_ms.saturating_add(delay.max(sleep_real_ms));
    }
}

struct LastInput {
    before: Option<ScreenSnapshot>,
    unreadable: Option<BatchError>,
    started: Instant,
    switches_app: bool,
    waited_ms: u64,
}

impl LastInput {
    fn took_effect(&self, now: &ScreenSnapshot, elapsed_ms: u64) -> bool {
        let Some(before) = &self.before else {
            return true;
        };
        let waited_ms = self.waited_ms.saturating_add(elapsed_ms);
        let apart_ms = waited_ms.max(self.started.elapsed().as_millis() as u64);
        let changed = || !before.only_ticked_to(now, apart_ms);
        let (changed, limit_ms) = match (self.switches_app, before.app, now.app) {
            (true, Some(old), Some(new)) => (old != new, NO_APP_SWITCH_LIMIT_MS),
            (true, _, _) => (changed(), NO_APP_SWITCH_LIMIT_MS),
            (false, _, _) => (changed(), NO_CHANGE_LIMIT_MS),
        };
        changed || waited_ms >= limit_ms
    }
}

async fn settle<D: ControlDriver>(
    driver: &mut D,
    input: &LastInput,
) -> Result<(ScreenSnapshot, bool), BatchError> {
    let mut elapsed_ms: u64 = 0;
    let mut last: Option<(ScreenSnapshot, u64)> = None;
    loop {
        let read_at_ms = elapsed_ms;
        let started = Instant::now();
        let screen = driver.read_screen(false).await?;
        let read_ms = started.elapsed().as_millis() as u64;
        elapsed_ms += read_ms;
        let still = last
            .as_ref()
            .is_some_and(|(last, at_ms)| last.only_ticked_to(&screen, elapsed_ms - at_ms));
        if still && input.took_effect(&screen, elapsed_ms) {
            return Ok((screen, true));
        }
        if elapsed_ms >= SETTLE_LIMIT_MS {
            return Ok((screen, false));
        }
        last = Some((screen, read_at_ms));
        let rest_ms = SETTLE_POLL_MS.saturating_sub(read_ms);
        if rest_ms > 0 {
            let started = Instant::now();
            driver.sleep_ms(rest_ms).await?;
            elapsed_ms += rest_ms.max(started.elapsed().as_millis() as u64);
        }
    }
}

pub async fn read_settled_screen<D: ControlDriver>(
    driver: &mut D,
) -> Result<ScreenSnapshot, BatchError> {
    let input = LastInput {
        before: None,
        unreadable: None,
        started: Instant::now(),
        switches_app: false,
        waited_ms: 0,
    };
    settle(driver, &input).await.map(|(screen, _)| screen)
}

fn result_is_read(actions: &[BatchAction], index: usize, return_screen: bool) -> bool {
    let rest = &actions[index + 1..];
    let reuses_screen = matches!(
        (&actions[index], rest.first()),
        (
            BatchAction::TapText { .. },
            Some(BatchAction::TapText {
                same_screen: Some(true),
                ..
            })
        )
    );
    let next = rest
        .iter()
        .find(|action| !matches!(action, BatchAction::Wait { .. }));
    match next {
        None => return_screen,
        Some(BatchAction::TapText { .. } | BatchAction::WaitForStable { .. }) => !reuses_screen,
        Some(_) => false,
    }
}

fn switches_app(action: &BatchAction) -> bool {
    match action {
        BatchAction::Open { .. } | BatchAction::OpenSetting { .. } | BatchAction::Home {} => true,
        BatchAction::Key { name } => name == "home",
        _ => false,
    }
}

async fn run_wait_for_stable<D: ControlDriver>(
    driver: &mut D,
    input: Option<&LastInput>,
    timeout_ms: u64,
    stable_polls: u32,
    executed: usize,
    include_screenshot: bool,
) -> Result<ScreenSnapshot, BatchError> {
    if !driver.has_screen_reader() {
        return Err(BatchError::InvalidAction(
            "screen reader required for wait_for_stable".into(),
        ));
    }
    let limit_ms = timeout_ms.max(1);
    let required = stable_polls.max(2);
    let mut elapsed_ms: u64 = 0;
    let mut poll_index: usize = 0;
    let mut polls: u32 = 0;
    let mut consecutive: u32 = 0;
    let mut last_snapshot: Option<ScreenSnapshot> = None;
    let mut last_read_ms: u64 = 0;
    let mut last_read_at_ms: u64 = 0;

    loop {
        let read_at_ms = elapsed_ms;
        let remaining_before = limit_ms.saturating_sub(elapsed_ms);
        let (read_res, poll_real_ms, timed_out) = read_screen_with_timeout(
            driver,
            false,
            remaining_before.max(last_read_ms.saturating_mul(2)),
        )
        .await;
        polls += 1;

        let last_error;
        match read_res {
            Ok(snapshot) => {
                elapsed_ms = elapsed_ms.saturating_add(poll_real_ms);
                last_read_ms = poll_real_ms;
                last_error = None;
                if consecutive > 0
                    && last_snapshot.as_ref().is_some_and(|last| {
                        last.only_ticked_to(&snapshot, elapsed_ms - last_read_at_ms)
                    })
                {
                    consecutive += 1;
                } else {
                    consecutive = 1;
                }
                let took_effect =
                    input.is_none_or(|input| input.took_effect(&snapshot, elapsed_ms));
                if consecutive >= required && (took_effect || elapsed_ms >= limit_ms) {
                    return Ok(snapshot);
                }
                last_snapshot = Some(snapshot);
                last_read_at_ms = read_at_ms;
            }
            Err(err) => {
                if timed_out {
                    elapsed_ms = limit_ms.max(elapsed_ms.saturating_add(poll_real_ms));
                } else {
                    elapsed_ms = elapsed_ms.saturating_add(poll_real_ms);
                }
                consecutive = 0;
                last_error = Some(err);
            }
        }

        if elapsed_ms >= limit_ms {
            let final_screen = finalize_timeout_screen(
                driver,
                last_snapshot,
                include_screenshot,
                limit_ms,
                last_error.is_some(),
            )
            .await;
            let error_suffix = last_error
                .as_deref()
                .map(|e| format!(" (last screen read error: {e})"))
                .unwrap_or_default();
            return Err(BatchError::WaitTimeout(Box::new(WaitTimeoutInfo {
                op: "wait_for_stable".to_owned(),
                missing_text: None,
                still_present_text: None,
                message: format!(
                    "wait_for_stable timed out after {elapsed_ms}ms: screen did not stabilize ({consecutive}/{required} consecutive matching polls){error_suffix}"
                ),
                elapsed_ms,
                polls,
                executed,
                screen: final_screen,
                screen_error: last_error,
            })));
        }

        let remaining = limit_ms.saturating_sub(elapsed_ms);
        let delay = adaptive_poll_interval_ms(poll_index).min(remaining).max(1);
        poll_index += 1;
        let sleep_start = Instant::now();
        driver.sleep_ms(delay).await?;
        let sleep_real_ms = sleep_start.elapsed().as_millis() as u64;
        elapsed_ms = elapsed_ms.saturating_add(delay.max(sleep_real_ms));
    }
}

fn action_channel(action: &BatchAction) -> Option<ActionChannel> {
    match action {
        BatchAction::Open { url, .. } => Some(ActionChannel::App {
            with_url: url.is_some(),
        }),
        BatchAction::OpenSetting { .. } => Some(ActionChannel::App { with_url: true }),
        BatchAction::Tap { .. }
        | BatchAction::TapText { .. }
        | BatchAction::DoubleTap { .. }
        | BatchAction::LongPress { .. }
        | BatchAction::Swipe { .. } => Some(ActionChannel::Touch),
        BatchAction::Key { name, .. } if name == "app_switcher" => Some(ActionChannel::Touch),
        BatchAction::Key { .. } | BatchAction::Home { .. } => Some(ActionChannel::Keyboard),
        BatchAction::Type { .. } | BatchAction::Paste { .. } => Some(ActionChannel::Paste),
        BatchAction::Wait { .. }
        | BatchAction::WaitForText { .. }
        | BatchAction::WaitForTextGone { .. }
        | BatchAction::WaitForStable { .. } => None,
    }
}

async fn prepare_action_channel<D: ControlDriver>(
    driver: &mut D,
    channel: ActionChannel,
) -> Result<(), BatchError> {
    match driver.prepare_channel(channel).await {
        Ok(()) => Ok(()),
        Err(err) if driver.can_reconnect() && is_retriable_presend_error(&err) => {
            driver.reconnect().await?;
            driver.prepare_channel(channel).await
        }
        Err(err) => Err(err),
    }
}

struct DriverTypist<'a, D> {
    driver: &'a mut D,
    text: &'a str,
    keyboard_connected: bool,
}

impl<D: ControlDriver> Typist for DriverTypist<'_, D> {
    type Element = ScreenElement;
    type Screen = ScreenSnapshot;
    type Error = BatchError;

    async fn read_screen(&mut self) -> Result<ScreenSnapshot, BatchError> {
        if !self.driver.has_screen_reader() {
            return Err(BatchError::InvalidAction(
                "screen reader unavailable".into(),
            ));
        }
        self.driver.read_screen(false).await
    }

    async fn connect_keyboard(&mut self) -> Result<bool, BatchError> {
        prepare_action_channel(self.driver, ActionChannel::Paste).await?;
        Ok(!self.keyboard_connected)
    }

    async fn tap(&mut self, _: &ScreenSnapshot, (x, y): (f64, f64)) -> Result<(), BatchError> {
        prepare_action_channel(self.driver, ActionChannel::Touch).await?;
        let tap = PreparedAction::Tap {
            point: resolve_point(self.driver.display(), x, y, false)?,
            hold_ms: TAP_HOLD_MS,
        };
        dispatch_prepared(self.driver, tap).await
    }

    async fn paste(&mut self) -> Result<(), BatchError> {
        dispatch_prepared(self.driver, PreparedAction::Paste { text: self.text }).await
    }

    async fn wait_ms(&mut self, ms: u64) -> Result<(), BatchError> {
        self.driver.sleep_ms(ms).await
    }
}

async fn type_text<D: ControlDriver>(
    driver: &mut D,
    text: &str,
    keyboard_connected: bool,
    expect_keyboard_from_tap: bool,
    executed: usize,
) -> Result<Typed<ScreenSnapshot>, BatchError> {
    let mut typist = DriverTypist {
        driver,
        text,
        keyboard_connected,
    };
    typing::type_text(&mut typist, text, expect_keyboard_from_tap)
        .await
        .map_err(|stopped| match stopped {
            Stopped::BeforeSending(err) => err.at_action(executed, false),
            Stopped::FocusLost => BatchError::NotSent(
                "the text field lost its focus when the keyboard connected; tap the field and type again"
                    .into(),
            )
            .at_action(executed, false),
            Stopped::AfterSending(err) => err.at_action(executed, true),
            Stopped::Unconfirmed { screen, timings } => BatchError::TextUnconfirmed {
                screen,
                executed,
                timings,
            },
        })
}

pub async fn execute_batch_with_options<D: ControlDriver>(
    driver: &mut D,
    spec: &BatchSpec,
) -> Result<BatchOutcome, BatchError> {
    validate_batch(driver.display(), &spec.actions)?;
    if !driver.has_screen_reader()
        && spec.actions.iter().any(|action| {
            matches!(
                action,
                BatchAction::TapText { .. }
                    | BatchAction::WaitForText { .. }
                    | BatchAction::WaitForTextGone { .. }
                    | BatchAction::WaitForStable { .. }
            )
        })
    {
        return Err(BatchError::InvalidAction(
            "screen reader required for tap_text and wait_for_* actions".into(),
        ));
    }
    let mut executed: usize = 0;
    let mut waited_screen: Option<ScreenSnapshot> = None;
    let mut tap_text_cache: Option<ScreenSnapshot> = None;
    let mut last_input: Option<LastInput> = None;
    let mut keyboard_connected = false;
    let mut after_tap = false;
    let mut unsettled_after_type = false;
    let mut screen_needs_fresh_read = false;
    let mut typing_timings: Vec<TypingTimingEntry> = Vec::new();

    for (index, action) in spec.actions.iter().enumerate() {
        let started = Instant::now();
        let before_send = |err: BatchError| err.at_action(executed, false);
        let after_send = |err: BatchError| err.at_action(executed, true);
        let needs_before =
            driver.has_screen_reader() && result_is_read(&spec.actions, index, spec.return_screen);
        if let BatchAction::TapText {
            text,
            exact,
            same_screen,
            ..
        } = action
        {
            let cached = tap_text_cache
                .as_ref()
                .filter(|_| *same_screen == Some(true) && !screen_needs_fresh_read)
                .map(|cached| resolve_tap_text(cached, driver.display(), text, *exact));
            let mut before = None;
            let tapped_screen: Option<ScreenSnapshot>;
            let candidate = match cached {
                Some(Ok(candidate)) => {
                    tapped_screen = tap_text_cache.clone();
                    candidate
                }
                Some(Err(err)) if !matches!(err, BatchError::TapTextNotFound { .. }) => {
                    return Err(before_send(err));
                }
                _ => {
                    let from_waited = waited_screen
                        .take()
                        .filter(|_| !screen_needs_fresh_read)
                        .map(|screen| {
                            let resolved =
                                resolve_tap_text(&screen, driver.display(), text, *exact);
                            (screen, resolved)
                        });
                    match from_waited {
                        Some((screen, Ok(candidate))) => {
                            before = Some(screen.clone());
                            tap_text_cache = Some(screen.clone());
                            tapped_screen = Some(screen);
                            candidate
                        }
                        Some((_, Err(err)))
                            if !matches!(err, BatchError::TapTextNotFound { .. }) =>
                        {
                            return Err(before_send(err));
                        }
                        _ => {
                            let fresh = match last_input.take() {
                                Some(input) => {
                                    settle(driver, &input).await.map(|(screen, _)| screen)
                                }
                                None => driver.read_screen(false).await,
                            }
                            .map_err(before_send)?;
                            screen_needs_fresh_read = false;
                            let candidate =
                                resolve_tap_text(&fresh, driver.display(), text, *exact)
                                    .map_err(before_send)?;
                            before = Some(fresh.clone());
                            tap_text_cache = Some(fresh.clone());
                            tapped_screen = Some(fresh);
                            candidate
                        }
                    }
                }
            };

            prepare_action_channel(driver, ActionChannel::Touch)
                .await
                .map_err(before_send)?;
            let point = resolve_point(driver.display(), candidate.x, candidate.y, false)
                .map_err(before_send)?;
            if needs_before && before.is_none() {
                before = driver.read_screen(false).await.ok();
            }

            let tap = PreparedAction::Tap {
                point,
                hold_ms: TAP_HOLD_MS,
            };
            dispatch_prepared(driver, tap).await.map_err(after_send)?;
            let hardware_keyboard_active = !keyboard_connected
                && tapped_screen.as_ref().is_some_and(|screen| {
                    typing::focused(screen).is_some() && !typing::has_on_screen_keyboard(screen)
                });
            after_tap = !hardware_keyboard_active;
            unsettled_after_type = false;
            last_input = Some(LastInput {
                before,
                unreadable: None,
                started,
                switches_app: false,
                waited_ms: 0,
            });
            waited_screen = None;
            executed += 1;
            continue;
        }

        if let BatchAction::Type { text } | BatchAction::Paste { text } = action {
            let typed = type_text(driver, text, keyboard_connected, after_tap, executed).await?;
            keyboard_connected = true;
            after_tap = false;
            unsettled_after_type = typed.timings.keyboard_wait == KeyboardWaitOutcome::TimedOut;
            screen_needs_fresh_read = typed.needs_fresh_read;
            typing_timings.push(TypingTimingEntry {
                index: executed,
                timings: typed.timings,
            });
            tap_text_cache = None;
            last_input = None;
            waited_screen = (!typed.needs_fresh_read).then_some(typed.screen).flatten();
            executed += 1;
            continue;
        }

        let channel = action_channel(action);
        keyboard_connected |= channel == Some(ActionChannel::Keyboard);
        if let Some(channel) = channel {
            prepare_action_channel(driver, channel)
                .await
                .map_err(before_send)?;
        }

        if let Some(prepared) = prepare_action(driver.display(), action).map_err(before_send)? {
            if let PreparedAction::Wait { ms } = prepared {
                driver.sleep_ms(ms).await.map_err(before_send)?;
                if let Some(input) = last_input.as_mut() {
                    input.waited_ms += ms;
                }
            } else {
                let is_tap = matches!(
                    action,
                    BatchAction::Tap { .. }
                        | BatchAction::DoubleTap { .. }
                        | BatchAction::LongPress { .. }
                );
                let switches_app = switches_app(action);
                let force_fresh_read =
                    driver.has_screen_reader() && screen_needs_fresh_read && is_tap;
                let (before, unreadable) = match waited_screen.take() {
                    _ if force_fresh_read => {
                        screen_needs_fresh_read = false;
                        (driver.read_screen(false).await.ok(), None)
                    }
                    _ if !needs_before => (None, None),
                    Some(screen) => (Some(screen), None),
                    None if switches_app => match driver.read_front_app().await {
                        Ok(before) => (before, None),
                        Err(err) => (None, Some(err)),
                    },
                    None => {
                        screen_needs_fresh_read = false;
                        (driver.read_screen(false).await.ok(), None)
                    }
                };
                dispatch_prepared(driver, prepared)
                    .await
                    .map_err(after_send)?;
                after_tap = is_tap;
                last_input = Some(LastInput {
                    before,
                    unreadable,
                    started,
                    switches_app,
                    waited_ms: 0,
                });
            }
            unsettled_after_type = false;
            waited_screen = None;
            tap_text_cache = None;
            executed += 1;
        } else {
            let snap = match action {
                BatchAction::WaitForText {
                    text,
                    timeout_ms,
                    exact,
                } => run_wait_for_text(
                    driver,
                    text,
                    *timeout_ms,
                    *exact,
                    true,
                    executed,
                    spec.include_screenshot,
                )
                .await
                .map_err(before_send)?,
                BatchAction::WaitForTextGone {
                    text,
                    timeout_ms,
                    exact,
                } => run_wait_for_text(
                    driver,
                    text,
                    *timeout_ms,
                    *exact,
                    false,
                    executed,
                    spec.include_screenshot,
                )
                .await
                .map_err(before_send)?,
                BatchAction::WaitForStable {
                    timeout_ms,
                    stable_polls,
                } => run_wait_for_stable(
                    driver,
                    last_input.as_ref(),
                    *timeout_ms,
                    *stable_polls,
                    executed,
                    spec.include_screenshot,
                )
                .await
                .map_err(before_send)?,
                _ => unreachable!("non-wait action returned None from prepare_action"),
            };
            after_tap = false;
            unsettled_after_type = false;
            screen_needs_fresh_read = false;
            tap_text_cache = None;
            last_input = None;
            waited_screen = Some(snap);
            executed += 1;
        }
    }

    let mut outcome = BatchOutcome {
        executed,
        screen: None,
        screen_error: None,
        settled: true,
        typing_timings,
    };
    if !spec.return_screen || !driver.has_screen_reader() {
        return Ok(outcome);
    }
    let read = match (waited_screen, last_input) {
        (Some(screen), _) => Ok((screen, true)),
        (
            None,
            Some(LastInput {
                unreadable: Some(err),
                ..
            }),
        ) => Err(err),
        (None, Some(input)) => settle(driver, &input).await,
        (None, None) => driver.read_screen(false).await.map(|screen| {
            let settled = !unsettled_after_type
                || typing::has_on_screen_keyboard(&screen)
                || !typing::shows_a_field(&screen);
            (screen, settled)
        }),
    };
    match read {
        Ok((screen, settled)) => {
            outcome.screen = Some(screen);
            outcome.settled = settled;
        }
        Err(err) => outcome.screen_error = Some(err.to_string()),
    }
    if spec.include_screenshot
        && outcome
            .screen
            .as_ref()
            .is_some_and(|screen| screen.screenshot_path.is_none())
    {
        match driver.read_screen(true).await {
            Ok(screen) => outcome.screen = Some(screen),
            Err(err) => outcome.screen_error = Some(err.to_string()),
        }
    }
    Ok(outcome)
}

pub async fn execute_batch<D: ControlDriver>(
    driver: &mut D,
    actions: &[BatchAction],
) -> Result<usize, BatchError> {
    let spec = BatchSpec {
        actions: actions.to_vec(),
        return_screen: false,
        include_screenshot: false,
    };
    execute_batch_with_options(driver, &spec)
        .await
        .map(|outcome| outcome.executed)
}
