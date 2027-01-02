use crate::{Cancel, Deadline, Delivery, Result, Status::*, control::now};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use uuid::Uuid;
use zeroize::Zeroize;

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Panel {
    pub width: u16,
    pub height: u16,
    pub rotation: u16,
}
pub type Point = (u16, u16);

pub const HID_READY_WAIT: Duration = Duration::from_millis(700);

impl Panel {
    pub(crate) fn sides(self) -> (u16, u16) {
        (self.width.min(self.height), self.width.max(self.height))
    }

    pub fn point(self, x: f64, y: f64) -> Result<Point> {
        if self.width == 0
            || self.height == 0
            || !(0.0..=1.0).contains(&x)
            || !(0.0..=1.0).contains(&y)
        {
            return Err(Invalid);
        }
        let (u, v) = match self.rotation {
            0 => (x, y),
            90 => (y, 1. - x),
            180 => (1. - x, 1. - y),
            270 => (1. - y, x),
            _ => return Err(Invalid),
        };
        let axis = |a: f64| (a * 65535.).round() as u16;
        Ok((axis(u), axis(v)))
    }
    pub fn displayed_size(self) -> Result<Point> {
        self.point(0., 0.)?;
        Ok(if matches!(self.rotation, 90 | 270) {
            (self.height, self.width)
        } else {
            (self.width, self.height)
        })
    }
}

fn label(s: &str) -> bool {
    !s.trim().is_empty() && !s.chars().any(char::is_control)
}
pub fn https(s: &str) -> bool {
    let Some(rest) = s.strip_prefix(concat!("https:", "/", "/")) else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    if authority.is_empty()
        || authority.contains('@')
        || s.contains('\\')
        || s.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return false;
    }
    url::Url::parse(s)
        .is_ok_and(|u| u.has_host() && u.username().is_empty() && u.password().is_none())
}

pub const SETTINGS_BUNDLE: &str = "com.apple.Preferences";
pub const SETTINGS_SCREENS: [(&str, &str); 20] = [
    ("bluetooth", "prefs:root=Bluetooth"),
    ("wifi", "prefs:root=WIFI"),
    ("cellular", "prefs:root=MOBILE_DATA_SETTINGS_ID"),
    ("hotspot", "prefs:root=INTERNET_TETHERING"),
    ("battery", "prefs:root=BATTERY_USAGE"),
    ("display", "prefs:root=DISPLAY"),
    ("sounds", "prefs:root=Sounds"),
    ("notifications", "prefs:root=NOTIFICATIONS_ID"),
    ("focus", "prefs:root=DO_NOT_DISTURB"),
    ("general", "prefs:root=General"),
    ("storage", "prefs:root=General&path=STORAGE_MGMT"),
    (
        "software_update",
        "prefs:root=General&path=SOFTWARE_UPDATE_LINK",
    ),
    ("about", "prefs:root=General&path=About"),
    ("accessibility", "prefs:root=ACCESSIBILITY"),
    ("location", "prefs:root=Privacy&path=LOCATION"),
    ("wallpaper", "prefs:root=Wallpaper"),
    ("control_center", "prefs:root=ControlCenter"),
    ("siri", "prefs:root=SIRI"),
    ("root", "prefs:root=ROOT"),
    (
        "appearance",
        "settings-navigation://com.apple.Settings.Appearance",
    ),
];

pub fn settings_url(name: &str) -> Option<&'static str> {
    SETTINGS_SCREENS
        .iter()
        .find(|(screen, _)| *screen == name)
        .map(|(_, url)| *url)
}

pub fn launch_url_allowed(bundle: &str, url: &str) -> bool {
    https(url)
        || (bundle == SETTINGS_BUNDLE && SETTINGS_SCREENS.iter().any(|(_, known)| *known == url))
}

#[derive(Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Step {
    Tap {
        id: String,
        x: f64,
        y: f64,
    },
    LongPress {
        id: String,
        x: f64,
        y: f64,
        duration_ms: u64,
    },
    Key {
        id: String,
        name: String,
    },
    Swipe {
        id: String,
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
        duration_ms: u64,
    },
    Drag {
        id: String,
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
        duration_ms: u64,
    },
    Home {
        id: String,
    },
    TypeText {
        id: String,
        text: String,
        field: String,
    },
    Enter {
        id: String,
        field: String,
    },
    Delete {
        id: String,
        count: u64,
        field: String,
    },
    OpenApp {
        id: String,
        app_name: String,
    },
    OpenUrl {
        id: String,
        url: String,
        receiver_name: String,
    },
    OpenSetting {
        id: String,
        name: String,
    },
    Wait {
        id: String,
        milliseconds: u64,
    },
    PressNamed {
        id: String,
        names: Vec<String>,
    },
}

impl Drop for Step {
    fn drop(&mut self) {
        match self {
            Self::Key { name, .. } | Self::OpenSetting { name, .. } => name.zeroize(),
            Self::TypeText { text, field, .. } => {
                text.zeroize();
                field.zeroize()
            }
            Self::Enter { field, .. } | Self::Delete { field, .. } => field.zeroize(),
            Self::OpenApp { app_name, .. } => app_name.zeroize(),
            Self::OpenUrl {
                url, receiver_name, ..
            } => {
                url.zeroize();
                receiver_name.zeroize()
            }
            Self::PressNamed { names, .. } => {
                for name in names {
                    name.zeroize();
                }
            }
            _ => {}
        }
    }
}

impl Step {
    pub fn id(&self) -> Result<Uuid> {
        let id = match self {
            Self::Tap { id, .. }
            | Self::LongPress { id, .. }
            | Self::Key { id, .. }
            | Self::Swipe { id, .. }
            | Self::Drag { id, .. }
            | Self::Home { id }
            | Self::TypeText { id, .. }
            | Self::Enter { id, .. }
            | Self::Delete { id, .. }
            | Self::OpenApp { id, .. }
            | Self::OpenUrl { id, .. }
            | Self::OpenSetting { id, .. }
            | Self::Wait { id, .. }
            | Self::PressNamed { id, .. } => id,
        };
        let uuid = Uuid::parse_str(id).map_err(|_| Invalid)?;
        if uuid.is_nil() || id.len() != 36 {
            return Err(Invalid);
        }
        Ok(uuid)
    }

    pub(crate) fn launch(&self) -> Option<(&str, Option<&str>)> {
        match self {
            Self::OpenApp { app_name, .. } => Some((app_name, None)),
            Self::OpenUrl {
                receiver_name, url, ..
            } => Some((receiver_name, Some(url))),
            Self::OpenSetting { name, .. } => {
                settings_url(name).map(|url| (SETTINGS_BUNDLE, Some(url)))
            }
            _ => None,
        }
    }
    pub(crate) fn touch(&self) -> bool {
        match self {
            Self::Key { name, .. } => name == "app_switcher",
            Self::Tap { .. } | Self::LongPress { .. } | Self::Swipe { .. } | Self::Drag { .. } => {
                true
            }
            _ => false,
        }
    }

    fn validate(&self) -> Result<()> {
        self.id()?;
        let unit = |x: &f64| (0.0..=1.0).contains(x);
        let valid = match self {
            Self::Tap { x, y, .. } => unit(x) && unit(y),
            Self::LongPress {
                x, y, duration_ms, ..
            } => unit(x) && unit(y) && *duration_ms > 0,
            Self::Key { name, .. } => hid_key(name).is_some(),
            Self::Swipe {
                from_x,
                from_y,
                to_x,
                to_y,
                duration_ms,
                ..
            }
            | Self::Drag {
                from_x,
                from_y,
                to_x,
                to_y,
                duration_ms,
                ..
            } => {
                [from_x, from_y, to_x, to_y].into_iter().all(unit)
                    && (from_x != to_x || from_y != to_y)
                    && *duration_ms > 0
                    && duration_ms.checked_mul(1_000_000).is_some()
            }
            Self::TypeText { text, field, .. } => {
                label(field)
                    && (1..=4096).contains(&text.len())
                    && !text
                        .chars()
                        .any(|c| c.is_control() && c != '\n' && c != '\t')
            }
            Self::Home { .. } => true,
            Self::Enter { field, .. } => label(field),
            Self::Delete { field, count, .. } => {
                label(field) && *count > 0 && *count <= i64::MAX as u64
            }
            Self::OpenApp { app_name, .. } => label(app_name),
            Self::OpenUrl {
                url, receiver_name, ..
            } => https(url) && label(receiver_name),
            Self::OpenSetting { name, .. } => settings_url(name).is_some(),
            Self::Wait { milliseconds, .. } => {
                *milliseconds > 0 && milliseconds.checked_mul(1_000_000).is_some()
            }
            Self::PressNamed { names, .. } => {
                !names.is_empty() && names.iter().all(|name| label(name))
            }
        };
        if valid { Ok(()) } else { Err(Invalid) }
    }
}

#[derive(Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    #[serde(rename = "type")]
    kind: String,
    version: u32,
    pub request_id: String,
    pub target_app: String,
    #[serde(default, deserialize_with = "revision")]
    pub screen_revision: Option<u64>,
    pub steps: Vec<Step>,
}
fn revision<'de, D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Option<u64>, D::Error> {
    u64::deserialize(d).map(Some)
}

impl Plan {
    pub fn parse(json: &[u8]) -> Result<Self> {
        let plan: Self = serde_json::from_slice(json).map_err(|_| Invalid)?;
        if plan.version != 2 {
            return Err(Unsupported);
        }
        if plan.kind != "control.steps"
            || !label(&plan.request_id)
            || !label(&plan.target_app)
            || plan.steps.is_empty()
        {
            return Err(Invalid);
        }
        let mut ids = HashSet::new();
        for step in &plan.steps {
            step.validate()?;
            if !ids.insert(step.id()?) {
                return Err(Invalid);
            }
        }
        Ok(plan)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Run {
    pub step: Step,
    #[serde(deserialize_with = "Option::deserialize")]
    pub resolved_bundle_id: Option<String>,
    pub panel: Panel,
}
impl Run {
    pub(crate) fn parse(bytes: &[u8], id: Uuid) -> Result<Self> {
        let run: Self = serde_json::from_slice(bytes).map_err(|_| Invalid)?;
        run.panel.displayed_size()?;
        run.step.validate()?;
        if run.step.id()? != id || matches!(run.step, Step::Wait { .. }) {
            return Err(Invalid);
        }
        if let Some(name) = &run.resolved_bundle_id
            && (run.step.launch().is_none()
                || matches!(run.step, Step::OpenSetting { .. }) && name != SETTINGS_BUNDLE
                || name.is_empty()
                || !name
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'-')))
        {
            return Err(Invalid);
        }
        Ok(run)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Event {
    Contact(Point, bool),
    Key(u8, bool),
    Launch,
}

pub(crate) trait Driver {
    fn touch_panel(&self) -> Result<Panel>;
    fn ready(&self) -> Result<()>;
    async fn reopen_touch(&mut self) -> Result<()> {
        Err(Transport)
    }
    fn write_flag(&self) -> Option<Arc<AtomicBool>> {
        None
    }
    async fn set_pasteboard(&mut self, _text: &str) -> Result<()> {
        Err(Unsupported)
    }
    fn send(&mut self, event: Event) -> impl Future<Output = Result<Delivery>> + Send;
}

const TAP_HOLD_MS: u64 = 150;
const COMMAND: u8 = 0xe3;

struct HidKey {
    code: u8,
    shift: bool,
    command: bool,
}

fn hid_key(name: &str) -> Option<HidKey> {
    let prefix = ["command+", "cmd+", "meta+"]
        .into_iter()
        .find_map(|p| name.strip_prefix(p));
    let key = prefix.unwrap_or(name);
    let command = prefix.is_some() || matches!(key, "spotlight" | "app_switcher");
    let mut shift = false;
    let code = match key {
        "escape" | "esc" => 0x29,
        "right" => 0x4f,
        "left" => 0x50,
        "down" => 0x51,
        "up" => 0x52,
        "tab" | "app_switcher" => 0x2b,
        "space" | " " | "spotlight" => 0x2c,
        "enter" | "return" => 0x28,
        "delete" | "backspace" => 0x2a,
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
    Some(HidKey {
        code,
        shift,
        command,
    })
}

static SEEN: LazyLock<Mutex<HashSet<Uuid>>> = LazyLock::new(Mutex::default);

async fn finish_frame(deadline: Deadline, frame: impl Future<Output = Result<Delivery>>) {
    tokio::select! {
        biased;
        _ = deadline.cap(20).elapsed() => {},
        _ = frame => {},
    }
}

struct InFlight<'a> {
    delivery: &'a mut Delivery,
    previous: Delivery,
    written: Option<Arc<AtomicBool>>,
}

impl InFlight<'_> {
    fn started(&self) -> bool {
        self.written
            .as_ref()
            .is_none_or(|flag| flag.load(Ordering::Relaxed))
    }
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        if !self.started() {
            *self.delivery = self.previous;
        }
    }
}

pub(crate) struct Execution<'a, D> {
    pub driver: D,
    pub stop: &'a Cancel,
    pub deadline: Deadline,
    pub delivery: &'a mut Delivery,
}

impl<D: Driver> Execution<'_, D> {
    fn check(&self) -> Result<()> {
        self.driver.ready()?;
        self.deadline.check(self.stop)
    }
    async fn submit(&mut self, event: Event) -> Result<()> {
        let first = *self.delivery == Delivery::NotSent;
        let mut result = self.send_once(event).await?;
        if result == Delivery::NotSent && first && matches!(event, Event::Contact(_, true)) {
            self.check()?;
            self.deadline
                .run(self.stop, self.driver.reopen_touch())
                .await?;
            self.check()?;
            self.require_time(TAP_HOLD_MS)?;
            result = self.send_once(event).await?;
        }
        match result {
            Delivery::NotSent => Err(Transport),
            Delivery::Submitted if event != Event::Launch => Ok(()),
            Delivery::Accepted if event == Event::Launch => Ok(()),
            _ => Err(Protocol),
        }
    }
    async fn send_once(&mut self, event: Event) -> Result<Delivery> {
        let release = matches!(event, Event::Contact(_, false) | Event::Key(_, false));
        if !release {
            self.deadline.check(self.stop)?;
        }
        let previous = *self.delivery;
        let written = self.driver.write_flag();
        if let Some(flag) = &written {
            flag.store(false, Ordering::Relaxed);
        }
        *self.delivery = Delivery::Uncertain;
        let attempt = InFlight {
            delivery: self.delivery,
            previous,
            written,
        };
        let mut frame = std::pin::pin!(self.driver.send(event));
        let result = tokio::select! {
            biased;
            _ = self.stop.wait() => {
                if event != Event::Launch && (attempt.started() || release) {
                    finish_frame(self.deadline, frame).await;
                }
                return Err(Cancelled);
            }
            _ = self.deadline.elapsed() => return Err(Expired),
            result = &mut frame => result,
        };
        drop(attempt);
        if result == Ok(Delivery::NotSent) {
            *self.delivery = previous;
        }
        self.deadline.check(self.stop)?;
        let delivery = result?;
        if event == Event::Launch && matches!(delivery, Delivery::Accepted | Delivery::Failed) {
            *self.delivery = delivery;
        }
        Ok(delivery)
    }
    fn require_time(&self, ms: u64) -> Result<()> {
        if self.deadline.0.saturating_sub(now()) <= ms.saturating_mul(1_000_000) {
            return Err(Expired);
        }
        Ok(())
    }
    async fn wait(&self, ms: u64) -> Result<()> {
        self.deadline
            .run(self.stop, async {
                tokio::time::sleep(Duration::from_millis(ms)).await;
                Ok(())
            })
            .await?;
        self.check()
    }
    async fn press(
        &mut self,
        down: Event,
        mut up: Event,
        hold: impl AsyncFnOnce(&mut Self, &mut Event) -> Result<()>,
    ) -> Result<()> {
        self.check()?;
        let result = async {
            self.submit(down).await?;
            hold(self, &mut up).await?;
            self.check()
        }
        .await;
        match result {
            Ok(()) => self.submit(up).await,
            Err(error) => {
                if error == Cancelled
                    && *self.delivery != Delivery::NotSent
                    && self.driver.ready().is_ok()
                    && now() < self.deadline.0
                {
                    finish_frame(self.deadline, self.driver.send(up)).await;
                }
                Err(error)
            }
        }
    }
    async fn keystroke(&mut self, code: u8) -> Result<()> {
        self.press(
            Event::Key(code, true),
            Event::Key(code, false),
            async |exec, _| exec.wait(12).await,
        )
        .await
    }
    async fn key(&mut self, code: u8, shift: bool) -> Result<()> {
        if shift {
            self.press(
                Event::Key(0xe1, true),
                Event::Key(0xe1, false),
                async |exec, _| {
                    exec.wait(12).await?;
                    exec.keystroke(code).await?;
                    exec.wait(12).await
                },
            )
            .await
        } else {
            self.keystroke(code).await
        }
    }
    async fn gesture(
        &mut self,
        start: Point,
        end: Point,
        duration: u64,
        hold: u64,
        end_hold: u64,
    ) -> Result<()> {
        self.press(
            Event::Contact(start, true),
            Event::Contact(start, false),
            async |exec, up| {
                if hold > 0 {
                    exec.wait(hold).await?
                }
                if duration > 0 {
                    let count = duration.div_ceil(16);
                    let started = now();
                    for index in 1..=count {
                        let t = index as f64 / count as f64;
                        let target = (duration as f64 * t * 1_000_000.) as u64;
                        let delay = target.saturating_sub(now().saturating_sub(started));
                        if delay > 0 {
                            exec.wait(delay.div_ceil(1_000_000)).await?
                        }
                        let axis =
                            |a: u16, b: u16| (a as f64 + (b as f64 - a as f64) * t).round() as u16;
                        let current = (axis(start.0, end.0), axis(start.1, end.1));
                        exec.check()?;
                        *up = Event::Contact(current, false);
                        exec.submit(Event::Contact(current, true)).await?;
                    }
                }
                if end_hold > 0 {
                    exec.wait(end_hold).await?;
                }
                Ok(())
            },
        )
        .await
    }
    pub async fn run(&mut self, run: &Run) -> Result<()> {
        *self.delivery = Delivery::NotSent;
        self.execute(run).await?;
        if run.step.launch().is_none() {
            *self.delivery = Delivery::Submitted;
        }
        Ok(())
    }
    async fn execute(&mut self, run: &Run) -> Result<()> {
        self.check()?;
        let step = &run.step;
        let mut motion = None;
        let ms = match step {
            Step::Tap { x, y, .. } => {
                let point = self.driver.touch_panel()?.point(*x, *y)?;
                self.deadline = self.deadline.cap(2000);
                motion = Some((point, point, 0, TAP_HOLD_MS, 0));
                TAP_HOLD_MS
            }
            Step::LongPress {
                x, y, duration_ms, ..
            } => {
                let point = self.driver.touch_panel()?.point(*x, *y)?;
                motion = Some((point, point, 0, *duration_ms, 0));
                *duration_ms
            }
            Step::Swipe {
                from_x,
                from_y,
                to_x,
                to_y,
                duration_ms,
                ..
            }
            | Step::Drag {
                from_x,
                from_y,
                to_x,
                to_y,
                duration_ms,
                ..
            } => {
                let panel = self.driver.touch_panel()?;
                let start = panel.point(*from_x, *from_y)?;
                let end = panel.point(*to_x, *to_y)?;
                if start == end {
                    return Err(Invalid);
                }
                let hold = if matches!(step, Step::Drag { .. }) {
                    400
                } else {
                    0
                };
                motion = Some((start, end, *duration_ms, hold, 0));
                duration_ms.saturating_add(hold)
            }
            Step::Key { name, .. } if name == "app_switcher" => {
                let panel = self.driver.touch_panel()?;
                let start = panel.point(0.5, 0.999)?;
                let end = panel.point(0.5, 0.60)?;
                motion = Some((start, end, 800, 0, 200));
                1000
            }
            Step::Home { .. } => 50,
            Step::Wait { .. } => return Err(Invalid),
            Step::Delete { count, .. } => *count,
            Step::TypeText { .. } => 50,
            _ => 0,
        };
        self.require_time(ms)?;
        let step_id = step.id()?;
        if !SEEN.lock().map_err(|_| Internal)?.insert(step_id) {
            return Err(Blocked);
        }
        let result = if let Some((a, b, duration, hold, end_hold)) = motion {
            self.gesture(a, b, duration, hold, end_hold).await
        } else {
            match step {
                Step::Home { .. } => {
                    self.press(
                        Event::Key(COMMAND, true),
                        Event::Key(COMMAND, false),
                        async |exec, _| {
                            exec.wait(12).await?;
                            exec.keystroke(0x0b).await?;
                            exec.wait(12).await
                        },
                    )
                    .await
                }
                Step::Key { name, .. } => match hid_key(name) {
                    Some(key) if key.command => {
                        self.press(
                            Event::Key(COMMAND, true),
                            Event::Key(COMMAND, false),
                            async |exec, _| exec.key(key.code, key.shift).await,
                        )
                        .await
                    }
                    Some(key) => self.key(key.code, key.shift).await,
                    None => Err(Invalid),
                },
                Step::TypeText { text, .. } => {
                    match self
                        .deadline
                        .run(self.stop, self.driver.set_pasteboard(text))
                        .await
                    {
                        Ok(()) => {
                            self.press(
                                Event::Key(COMMAND, true),
                                Event::Key(COMMAND, false),
                                async |exec, _| {
                                    exec.wait(12).await?;
                                    exec.keystroke(0x19).await?;
                                    exec.wait(12).await
                                },
                            )
                            .await
                        }
                        Err(error) => Err(error),
                    }
                }
                Step::Enter { .. } => self.key(0x28, false).await,
                Step::Delete { count, .. } => {
                    let mut outcome = Ok(());
                    for _ in 0..*count {
                        if let Err(error) = self.key(0x2a, false).await {
                            outcome = Err(error);
                            break;
                        }
                    }
                    outcome
                }
                Step::OpenApp { .. } | Step::OpenUrl { .. } | Step::OpenSetting { .. } => {
                    match self.check() {
                        Ok(()) => self.submit(Event::Launch).await,
                        Err(error) => Err(error),
                    }
                }
                _ => Err(Invalid),
            }
        };
        if result.is_err()
            && *self.delivery == Delivery::NotSent
            && let Ok(mut seen) = SEEN.lock()
        {
            seen.remove(&step_id);
        }
        result
    }
}

#[cfg(test)]
mod tests;
