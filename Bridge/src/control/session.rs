use crate::control::batch::{
    BatchError, BatchSpec, ControlDriver, ScreenSnapshot, execute_batch_with_options,
    is_retriable_presend_error, read_settled_screen,
};
use crate::control::changes::ScreenLog;
use crate::control::coords::DisplayMetrics;
use crate::control::device::{INNER_UNAVAILABLE_GUIDANCE, LiveDeviceSession};
use crate::control::goal::fetch_proxy_activity_tokens;
use crate::control::turn::{refusal_body, unnamed_claim};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use mobile_desk_control::proxy::TurnClaim;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::{Instant, sleep, timeout};

pub const IDLE_CLOSE: Duration = Duration::from_secs(30);
const RELEASE_CHECK_INTERVAL: Duration = Duration::from_secs(1);
const ALIVE_TIMEOUT: Duration = Duration::from_secs(2);
const SAVED_RESULTS: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScreenshotCommand {
    pub command: String,
    pub udid: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum DeviceCommand {
    Display,
    Screenshot,
    Elements,
    Batch {
        spec: BatchSpec,
        full: bool,
        screenshot: Option<ScreenshotCommand>,
    },
    LaunchNoActivate {
        bundle_id: String,
        env: BTreeMap<String, String>,
        terminate_existing: bool,
    },
}

impl DeviceCommand {
    fn acts(&self) -> bool {
        matches!(self, Self::Batch { .. } | Self::LaunchNoActivate { .. })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DeviceRequest {
    pub id: String,
    pub proxy_addr: String,
    pub in_call: bool,
    pub goal: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<TurnClaim>,
    pub command: DeviceCommand,
}

pub type CommandResult = Result<Value, Value>;

pub trait Device: ControlDriver + Send + 'static {
    fn set_screenshot_command(&mut self, _command: Option<ScreenshotCommand>) {}
    fn take_screenshot(&mut self) -> impl Future<Output = Result<Vec<u8>, BatchError>> + Send;
    fn launch_no_activate(
        &mut self,
        bundle_id: &str,
        env: &BTreeMap<String, String>,
        terminate_existing: bool,
    ) -> impl Future<Output = Result<u32, BatchError>> + Send;
    fn end_command(&mut self) -> impl Future<Output = ()> + Send;
    fn close(&mut self) -> impl Future<Output = ()> + Send;
}

pub fn failure(err: &BatchError) -> Value {
    if let BatchError::Refused(refusal) = err {
        return refusal_body(refusal);
    }
    let error = err.to_string();
    if error.contains("inner_unavailable") {
        return json!({
            "ok": false,
            "code": "inner_unavailable",
            "error": INNER_UNAVAILABLE_GUIDANCE,
        });
    }
    if let BatchError::DeveloperImage(err) = err {
        return json!({ "ok": false, "code": err.detail(), "error": error });
    }
    json!({ "ok": false, "error": error })
}

pub fn stopped() -> Value {
    json!({ "ok": false, "error": "stopped", "delivery_uncertain": true })
}

fn display_body(metrics: &DisplayMetrics) -> Result<Value, BatchError> {
    let pixels = metrics.displayed_pixels()?;
    let points = metrics.displayed_points()?;
    Ok(json!({
        "display_id": metrics.display_id,
        "unique_id": metrics.unique_id,
        "panel": metrics.panel,
        "native_orientation": metrics.native_orientation,
        "current_orientation": metrics.current_orientation,
        "scale_factor": metrics.scale_factor,
        "displayed_pixels": [pixels.0, pixels.1],
        "displayed_points": [points.0, points.1],
    }))
}

pub async fn run_command<D: Device>(
    device: &mut D,
    command: &DeviceCommand,
    mut log: Option<&mut ScreenLog>,
) -> CommandResult {
    let mut present = |screen: &ScreenSnapshot, orientation: u16, full: bool| match &mut log {
        Some(log) => log.present(screen, orientation, full),
        None => json!(screen),
    };
    match command {
        DeviceCommand::Display => display_body(device.display()).map_err(|err| failure(&err)),
        DeviceCommand::Screenshot => {
            let png = device
                .take_screenshot()
                .await
                .map_err(|err| failure(&err))?;
            Ok(json!({ "ok": true, "bytes": png.len(), "png_base64": BASE64.encode(&png) }))
        }
        DeviceCommand::Elements => {
            let screen = device
                .read_screen(false)
                .await
                .map_err(|err| failure(&err))?;
            let mut body = present(&screen, device.display().current_orientation, true);
            body["ok"] = json!(true);
            Ok(body)
        }
        DeviceCommand::Batch {
            spec,
            full,
            screenshot,
        } => {
            device.set_screenshot_command(screenshot.clone());
            match execute_batch_with_options(device, spec).await {
                Ok(done) => {
                    let mut body = json!({ "ok": true, "executed": done.executed });
                    if let Some(screen) = &done.screen {
                        let orientation = device.display().current_orientation;
                        body["screen"] = present(screen, orientation, *full);
                    }
                    if !done.settled {
                        body["screen_settled"] = json!(false);
                    }
                    if let Some(error) = done.screen_error {
                        body["screen_error"] = json!(error);
                    }
                    Ok(body)
                }
                Err(err) => {
                    let mut body = err.failure_payload();
                    let screen = match err.screen() {
                        Some(screen) => Some(screen.clone()),
                        None if err.delivery_uncertain() => read_settled_screen(device).await.ok(),
                        None => None,
                    };
                    if let Some(screen) = screen.filter(|screen| !screen.elements.is_empty()) {
                        let orientation = device.display().current_orientation;
                        body["screen"] = present(&screen, orientation, *full);
                    }
                    Err(body)
                }
            }
        }
        DeviceCommand::LaunchNoActivate {
            bundle_id,
            env,
            terminate_existing,
        } => {
            let pid = device
                .launch_no_activate(bundle_id, env, *terminate_existing)
                .await
                .map_err(|err| failure(&err))?;
            Ok(json!({
                "ok": true,
                "bundle_id": bundle_id,
                "pid": pid,
                "terminate_existing": terminate_existing,
            }))
        }
    }
}

pub trait DeviceLine: Send + Sync + 'static {
    type Device: Device;
    fn connect(
        &self,
        claim: &TurnClaim,
    ) -> impl Future<Output = Result<Self::Device, BatchError>> + Send;
    fn should_let_go(&self, in_call: bool) -> impl Future<Output = bool> + Send;
}

pub struct ProxyLine {
    pub addr: String,
    pub token: String,
}

impl DeviceLine for ProxyLine {
    type Device = LiveDeviceSession;

    async fn connect(&self, claim: &TurnClaim) -> Result<LiveDeviceSession, BatchError> {
        LiveDeviceSession::connect_proxy(&self.addr, &self.token, claim).await
    }

    async fn should_let_go(&self, in_call: bool) -> bool {
        match fetch_proxy_activity_tokens(&self.addr, &self.token, "").await {
            Ok(reply) => match reply.error.as_deref() {
                Some(error) => matches!(error, "not_owner" | "busy" | "control_paused"),
                None => reply.call_active && !in_call,
            },
            Err(_) => false,
        }
    }
}

type OnReady = Box<dyn FnOnce() + Send>;

struct Job {
    request: DeviceRequest,
    on_ready: OnReady,
    reply: oneshot::Sender<CommandResult>,
}

enum Ask {
    Run(Box<Job>),
    Release {
        turn: String,
        reply: oneshot::Sender<bool>,
    },
}

#[derive(Clone)]
pub struct DeviceHandle {
    jobs: mpsc::Sender<Ask>,
    stop: Arc<watch::Sender<bool>>,
}

impl DeviceHandle {
    pub fn spawn<L: DeviceLine>(line: L, idle_close: Duration) -> Self {
        let (jobs, queue) = mpsc::channel(16);
        let (stop, stopping) = watch::channel(false);
        let keeper = Keeper {
            line,
            idle_close,
            device: None,
            log: ScreenLog::default(),
            unnamed: unnamed_claim(false),
            claim: TurnClaim::default(),
            saved: VecDeque::new(),
        };
        tokio::spawn(keeper.run(queue, stopping));
        Self {
            jobs,
            stop: Arc::new(stop),
        }
    }

    pub async fn run(
        &self,
        request: DeviceRequest,
        on_ready: impl FnOnce() + Send + 'static,
    ) -> CommandResult {
        let (reply, result) = oneshot::channel();
        let job = Job {
            request,
            on_ready: Box::new(on_ready),
            reply,
        };
        if self.jobs.send(Ask::Run(Box::new(job))).await.is_err() {
            return Err(stopped());
        }
        result.await.unwrap_or_else(|_| Err(stopped()))
    }

    pub async fn release(&self, turn: String) -> bool {
        let (reply, result) = oneshot::channel();
        self.jobs.send(Ask::Release { turn, reply }).await.is_ok() && result.await.unwrap_or(false)
    }

    pub async fn close(&self) {
        let _ = self.stop.send(true);
        self.jobs.closed().await;
    }
}

struct Keeper<L: DeviceLine> {
    line: L,
    idle_close: Duration,
    device: Option<L::Device>,
    log: ScreenLog,
    unnamed: TurnClaim,
    claim: TurnClaim,
    saved: VecDeque<(String, CommandResult)>,
}

async fn unused<L: DeviceLine>(line: &L, in_call: bool, idle_close: Duration) {
    let until = Instant::now() + idle_close;
    while Instant::now() < until && !line.should_let_go(in_call).await {
        sleep(RELEASE_CHECK_INTERVAL.min(until.saturating_duration_since(Instant::now()))).await;
    }
}

impl<L: DeviceLine> Keeper<L> {
    async fn run(mut self, mut queue: mpsc::Receiver<Ask>, mut stopping: watch::Receiver<bool>) {
        loop {
            let ask = tokio::select! {
                _ = stopping.changed() => break,
                ask = queue.recv() => ask,
                _ = unused(&self.line, self.claim.call, self.idle_close), if self.device.is_some() => {
                    self.release().await;
                    continue;
                }
            };
            match ask {
                Some(Ask::Run(job)) => self.serve(*job, &mut stopping).await,
                Some(Ask::Release { turn, reply }) => {
                    let last = self.claim.turn == turn;
                    if last {
                        self.release().await;
                        self.claim = TurnClaim::default();
                    }
                    let _ = reply.send(last);
                }
                None => break,
            }
            if *stopping.borrow() {
                break;
            }
        }
        self.release().await;
    }

    async fn release(&mut self) {
        self.log.forget();
        if let Some(mut device) = self.device.take() {
            device.close().await;
        }
    }

    async fn serve(&mut self, job: Job, stopping: &mut watch::Receiver<bool>) {
        let Job {
            request,
            on_ready,
            mut reply,
        } = job;
        let mut started = false;
        let result = tokio::select! {
            result = self.answer(&request, on_ready, &mut started) => Some(result),
            _ = reply.closed() => None,
            _ = stopping.changed() => None,
        };
        let interrupted = result.is_none();
        let result = result.unwrap_or_else(|| Err(stopped()));
        if started && request.command.acts() {
            if self.saved.len() == SAVED_RESULTS {
                self.saved.pop_front();
            }
            self.saved.push_back((request.id, result.clone()));
        }
        if interrupted {
            self.release().await;
        }
        if reply.send(result).is_err() {
            self.log.forget();
        }
    }

    async fn answer(
        &mut self,
        request: &DeviceRequest,
        on_ready: OnReady,
        started: &mut bool,
    ) -> CommandResult {
        let claim = request.turn.clone().unwrap_or_else(|| TurnClaim {
            call: request.in_call,
            ..self.unnamed.clone()
        });
        let saved = self.saved.iter().find(|(id, _)| *id == request.id);
        let saved = saved.map(|(_, result)| result.clone());
        if let Some(Ok(mut body)) = saved {
            body["repeated_id"] = json!(true);
            return Ok(body);
        }
        if let Some(Err(mut body)) = saved {
            body["repeated_id"] = json!(true);
            if body["delivery_uncertain"] == json!(true)
                && body.get("screen").is_none()
                && let Ok(device) = self.ready(&claim).await
                && let Ok(screen) = read_settled_screen(device).await
            {
                let orientation = device.display().current_orientation;
                body["screen"] = self.log.present(&screen, orientation, true);
            }
            return Err(body);
        }

        if let Err(err) = self.ready(&claim).await {
            return Err(failure(&err));
        }
        let Some(device) = self.device.as_mut() else {
            return Err(stopped());
        };
        on_ready();
        *started = true;
        let result = run_command(device, &request.command, Some(&mut self.log)).await;
        device.end_command().await;
        result
    }

    async fn ready(&mut self, claim: &TurnClaim) -> Result<&mut L::Device, BatchError> {
        if self.device.is_some() && self.claim.turn != claim.turn {
            if claim.call {
                self.release().await;
            } else {
                let next = self.line.connect(claim).await?;
                self.release().await;
                self.device = Some(next);
            }
        }
        let lost = match self.device.as_mut() {
            Some(device) => match timeout(ALIVE_TIMEOUT, device.refresh_display()).await {
                Ok(alive) => alive.err(),
                Err(_) => {
                    self.device = None;
                    None
                }
            },
            None => None,
        };
        if let Some(err) = lost {
            if let Some(mut device) = self.device.take() {
                device.close().await;
            }
            if !is_retriable_presend_error(&err) {
                return Err(err);
            }
        }
        if self.device.is_none() {
            self.device = Some(self.line.connect(claim).await?);
        }
        self.claim = claim.clone();
        self.device
            .as_mut()
            .ok_or_else(|| BatchError::Driver("device session disconnected".into()))
    }
}
