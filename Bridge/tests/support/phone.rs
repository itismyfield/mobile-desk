#![allow(dead_code)]

use mobile_call_bridge::control::batch::{
    ActionChannel, BatchError, ControlDriver, ScreenElement, ScreenSnapshot,
};
use mobile_call_bridge::control::coords::DisplayMetrics;
use mobile_call_bridge::control::session::{Device, DeviceLine};
use mobile_desk_control::input::{Panel, Point};
use mobile_desk_control::proxy::TurnClaim;
use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

pub const COMMAND: u8 = 0xe3;
pub const V: u8 = 0x19;
pub const RETURN: u8 = 0x28;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    Open(String, Option<String>),
    RefreshDisplay,
    Touch(Point, bool),
    Key(u8, bool),
    Pasteboard(String),
    Sleep(u64),
}

pub enum Read {
    Screen(ScreenSnapshot),
    Fail(&'static str),
    Hang(Duration),
}

pub struct Field {
    pub label: &'static str,
    pub text: String,
    pub y: f64,
}

pub struct PhoneState {
    pub display: DisplayMetrics,
    pub next_display: Option<DisplayMetrics>,
    pub readable: bool,
    pub reads: VecDeque<Read>,
    pub last_read: Option<ScreenSnapshot>,
    pub read_error: Option<&'static str>,
    pub read_time: Duration,
    pub screenshot_path: Option<String>,

    pub fields: Vec<Field>,
    pub focus: Option<usize>,
    pub pasteboard: String,
    pub command: bool,
    pub keyboard: bool,
    pub keyboard_takes_focus: bool,
    pub taps_give_focus: bool,
    pub drops_paste: bool,
    pub formats: bool,
    pub reports_focus: bool,

    pub lost: bool,
    pub silent: bool,
    pub wanted_by_app: bool,
    pub connect_errors: VecDeque<BatchError>,
    pub prepare_errors: VecDeque<Option<BatchError>>,
    pub reconnect_errors: VecDeque<BatchError>,
    pub fail_touch_at: Option<usize>,
    pub fail_open: bool,

    pub ops: Vec<Op>,
    pub prepared: Vec<ActionChannel>,
    pub screen_reads: usize,
    pub screenshot_reads: usize,
    pub claims: Vec<TurnClaim>,
    pub connections: usize,
    pub reconnects: usize,
    pub goodbyes: usize,
}

impl PhoneState {
    pub fn new(display: DisplayMetrics) -> Self {
        Self {
            display,
            next_display: None,
            readable: false,
            reads: VecDeque::new(),
            last_read: None,
            read_error: None,
            read_time: Duration::ZERO,
            screenshot_path: None,
            fields: Vec::new(),
            focus: None,
            pasteboard: String::new(),
            command: false,
            keyboard: false,
            keyboard_takes_focus: false,
            taps_give_focus: true,
            drops_paste: false,
            formats: false,
            reports_focus: true,
            lost: false,
            silent: false,
            wanted_by_app: false,
            connect_errors: VecDeque::new(),
            prepare_errors: VecDeque::new(),
            reconnect_errors: VecDeque::new(),
            fail_touch_at: None,
            fail_open: false,
            ops: Vec::new(),
            prepared: Vec::new(),
            screen_reads: 0,
            screenshot_reads: 0,
            claims: Vec::new(),
            connections: 0,
            reconnects: 0,
            goodbyes: 0,
        }
    }

    pub fn tapped(&self) -> Vec<Point> {
        let mut held = false;
        let mut points = Vec::new();
        for op in &self.ops {
            if let Op::Touch(point, down) = op {
                if *down && !held {
                    points.push(*point);
                }
                held = *down;
            }
        }
        points
    }

    pub fn taps(&self) -> usize {
        self.tapped().len()
    }

    pub fn sleeps(&self) -> Vec<u64> {
        self.ops
            .iter()
            .filter_map(|op| match op {
                Op::Sleep(ms) => Some(*ms),
                _ => None,
            })
            .collect()
    }

    pub fn presses(&self, usage: u8) -> usize {
        let press = Op::Key(usage, true);
        self.ops.iter().filter(|op| **op == press).count()
    }

    pub fn opens(&self) -> usize {
        self.ops
            .iter()
            .filter(|op| matches!(op, Op::Open(..)))
            .count()
    }

    fn touched(&mut self, point: Point) {
        let y = f64::from(point.1) / 65535.0 * 1000.0;
        if self.taps_give_focus {
            self.focus = self.fields.iter().position(|f| (f.y - y).abs() < 20.0);
        }
    }

    fn pressed(&mut self, usage: u8, down: bool) {
        match (usage, down) {
            (COMMAND, _) => self.command = down,
            (V, true) if self.command && !self.drops_paste => {
                let text = if self.formats {
                    self.pasteboard.replace('-', " ")
                } else {
                    self.pasteboard.clone()
                };
                if let Some(field) = self.focus.and_then(|index| self.fields.get_mut(index)) {
                    field.text.push_str(&text);
                }
            }
            _ => {}
        }
    }

    fn shown_fields(&self) -> ScreenSnapshot {
        let elements = self
            .fields
            .iter()
            .enumerate()
            .map(|(index, field)| ScreenElement {
                kind: "TextField".into(),
                label: field.label.into(),
                value: (!field.text.is_empty()).then(|| field.text.clone()),
                x: Some(500.0),
                y: Some(field.y),
                focused: self.reports_focus && self.focus == Some(index),
                ..Default::default()
            })
            .collect();
        ScreenSnapshot {
            elements,
            app: Some(1),
            ..Default::default()
        }
    }
}

fn gone() -> BatchError {
    BatchError::Driver("device socket io failed".into())
}

pub struct FakePhone {
    display: DisplayMetrics,
    state: Arc<Mutex<PhoneState>>,
}

impl FakePhone {
    pub fn on(state: &Arc<Mutex<PhoneState>>) -> Self {
        Self {
            display: state.lock().unwrap().display.clone(),
            state: state.clone(),
        }
    }

    pub fn unreadable(display: DisplayMetrics) -> Self {
        Self::on(&Arc::new(Mutex::new(PhoneState::new(display))))
    }

    pub fn reading(display: DisplayMetrics, reads: Vec<Read>) -> Self {
        let phone = Self::unreadable(display);
        phone.state().readable = true;
        phone.state().last_read = Some(ScreenSnapshot::default());
        phone.state().reads = reads.into();
        phone
    }

    pub fn showing(display: DisplayMetrics, screens: Vec<ScreenSnapshot>) -> Self {
        Self::reading(display, screens.into_iter().map(Read::Screen).collect())
    }

    pub fn with_fields(labels: [&'static str; 2]) -> Self {
        let phone = Self::unreadable(DisplayMetrics {
            display_id: Some(1),
            unique_id: None,
            panel: Panel {
                width: 1000,
                height: 1000,
                rotation: 0,
            },
            native_orientation: 0,
            current_orientation: 0,
            scale_factor: 1.0,
        });
        {
            let mut state = phone.state();
            state.readable = true;
            state.focus = Some(1);
            state.fields = labels
                .into_iter()
                .zip([100.0, 700.0])
                .map(|(label, y)| Field {
                    label,
                    text: String::new(),
                    y,
                })
                .collect();
        }
        phone
    }

    pub fn state(&self) -> MutexGuard<'_, PhoneState> {
        self.state.lock().unwrap()
    }

    pub fn shared(&self) -> Arc<Mutex<PhoneState>> {
        self.state.clone()
    }
}

impl ControlDriver for FakePhone {
    fn display(&self) -> &DisplayMetrics {
        &self.display
    }

    async fn prepare_channel(&mut self, channel: ActionChannel) -> Result<(), BatchError> {
        let mut state = self.state();
        state.prepared.push(channel);
        if let Some(err) = state.prepare_errors.pop_front().flatten() {
            return Err(err);
        }
        if state.lost {
            return Err(gone());
        }
        if matches!(channel, ActionChannel::Keyboard | ActionChannel::Paste) && !state.keyboard {
            state.keyboard = true;
            if state.keyboard_takes_focus {
                state.focus = None;
            }
        }
        Ok(())
    }

    fn can_reconnect(&self) -> bool {
        true
    }

    async fn reconnect(&mut self) -> Result<(), BatchError> {
        let mut state = self.state.lock().unwrap();
        state.reconnects += 1;
        if let Some(err) = state.reconnect_errors.pop_front() {
            return Err(err);
        }
        state.connections += 1;
        state.lost = false;
        if let Some(next) = state.next_display.take() {
            state.display = next;
        }
        self.display = state.display.clone();
        Ok(())
    }

    async fn refresh_display(&mut self) -> Result<(), BatchError> {
        if self.state().silent {
            std::future::pending::<()>().await;
        }
        let mut state = self.state.lock().unwrap();
        if state.lost {
            return Err(gone());
        }
        state.ops.push(Op::RefreshDisplay);
        if let Some(next) = state.next_display.take() {
            state.display = next;
        }
        self.display = state.display.clone();
        Ok(())
    }

    async fn open_app(&mut self, bundle_id: &str, url: Option<&str>) -> Result<(), BatchError> {
        let mut state = self.state();
        let open = Op::Open(bundle_id.to_owned(), url.map(str::to_owned));
        state.ops.push(open);
        if state.fail_open { Err(gone()) } else { Ok(()) }
    }

    async fn touch_contact(&mut self, point: Point, down: bool) -> Result<(), BatchError> {
        let mut state = self.state();
        state.ops.push(Op::Touch(point, down));
        let touches = state.ops.iter().filter(|op| matches!(op, Op::Touch(..)));
        if state.fail_touch_at == Some(touches.count() - 1) {
            state.lost = true;
        }
        if state.lost {
            return Err(gone());
        }
        if down {
            state.touched(point);
        }
        Ok(())
    }

    async fn key_event(&mut self, usage: u8, down: bool) -> Result<(), BatchError> {
        let mut state = self.state();
        state.ops.push(Op::Key(usage, down));
        state.pressed(usage, down);
        Ok(())
    }

    async fn set_pasteboard(&mut self, text: &str) -> Result<(), BatchError> {
        let mut state = self.state();
        state.ops.push(Op::Pasteboard(text.to_owned()));
        state.pasteboard = text.to_owned();
        Ok(())
    }

    async fn sleep_ms(&mut self, ms: u64) -> Result<(), BatchError> {
        self.state().ops.push(Op::Sleep(ms));
        Ok(())
    }

    fn has_screen_reader(&self) -> bool {
        self.state().readable
    }

    async fn read_screen(&mut self, screenshot: bool) -> Result<ScreenSnapshot, BatchError> {
        if self.state().lost {
            self.reconnect().await?;
        }
        let (read, read_time) = {
            let mut state = self.state();
            state.screen_reads += 1;
            state.screenshot_reads += usize::from(screenshot);
            (state.reads.pop_front(), state.read_time)
        };
        if !read_time.is_zero() {
            tokio::time::sleep(read_time).await;
        }
        match read {
            Some(Read::Fail(error)) => return Err(BatchError::Driver(error.into())),
            Some(Read::Hang(time)) => tokio::time::sleep(time).await,
            Some(Read::Screen(screen)) => self.state().last_read = Some(screen),
            None => {
                if let Some(error) = self.state().read_error {
                    return Err(BatchError::Driver(error.into()));
                }
            }
        }
        let state = self.state();
        let mut screen = match &state.last_read {
            Some(screen) => screen.clone(),
            None => state.shown_fields(),
        };
        if screenshot && screen.screenshot_path.is_none() {
            screen.screenshot_path = state.screenshot_path.clone();
        }
        Ok(screen)
    }
}

impl Device for FakePhone {
    async fn take_screenshot(&mut self) -> Result<Vec<u8>, BatchError> {
        Ok(b"png-bytes".to_vec())
    }

    async fn launch_no_activate(
        &mut self,
        bundle_id: &str,
        _env: &BTreeMap<String, String>,
        _terminate_existing: bool,
    ) -> Result<u32, BatchError> {
        self.open_app(bundle_id, None).await.map(|()| 4242)
    }

    async fn end_command(&mut self) {}

    async fn close(&mut self) {
        if self.state().silent {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        let mut state = self.state();
        state.keyboard = false;
        state.goodbyes += usize::from(!state.lost);
    }
}

pub struct FakeLine(pub Arc<Mutex<PhoneState>>);

impl DeviceLine for FakeLine {
    type Device = FakePhone;

    async fn connect(&self, claim: &TurnClaim) -> Result<FakePhone, BatchError> {
        {
            let mut state = self.0.lock().unwrap();
            state.claims.push(claim.clone());
            if let Some(err) = state.connect_errors.pop_front() {
                return Err(err);
            }
            state.connections += 1;
            state.lost = false;
            state.silent = false;
        }
        Ok(FakePhone::on(&self.0))
    }

    async fn should_let_go(&self, in_call: bool) -> bool {
        self.0.lock().unwrap().wanted_by_app && !in_call
    }
}

pub fn element(kind: &str, label: &str, x: f64, y: f64) -> ScreenElement {
    ScreenElement {
        kind: kind.into(),
        label: label.into(),
        x: Some(x),
        y: Some(y),
        ..Default::default()
    }
}

pub fn screen(elements: Vec<ScreenElement>) -> ScreenSnapshot {
    ScreenSnapshot {
        elements,
        ..Default::default()
    }
}

pub fn button(label: &str, x: f64, y: f64) -> ScreenSnapshot {
    screen(vec![element("Button", label, x, y)])
}

pub fn screen_of_app(app: i64, labels: &[&str]) -> ScreenSnapshot {
    let elements = labels
        .iter()
        .enumerate()
        .map(|(index, label)| element("Button", label, (index as f64 + 1.0) * 50.0, 120.0))
        .collect();
    ScreenSnapshot {
        elements,
        app: Some(app),
        ..Default::default()
    }
}
