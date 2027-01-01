use crate::control::batch::{
    ActionChannel, BatchError, ControlDriver, MAX_HOLD_MS, MAX_SWIPE_MS, MULTI_TAP_HOLD_MS,
    PreparedAction, ScreenSnapshot, parse_screen_output,
};
use crate::control::coords::DisplayMetrics;
use crate::control::device::resolve_launch_url;
use crate::control::session::Device;
use mobile_desk_control::input::{Panel, Point};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use uuid::Uuid;

const REPLY_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Deserialize)]
struct HoldReply {
    out: String,
    err: String,
}

#[derive(Deserialize)]
struct HoldDisplay {
    udid: String,
    #[serde(default)]
    display_id: Option<u64>,
    #[serde(default)]
    unique_id: Option<String>,
    width: u16,
    height: u16,
    scale: f64,
    orientation: u16,
    native_orientation: u16,
}

impl HoldDisplay {
    fn into_metrics(self) -> Result<DisplayMetrics, BatchError> {
        let metrics = DisplayMetrics {
            display_id: self.display_id,
            unique_id: self.unique_id,
            panel: Panel {
                width: self.width,
                height: self.height,
                rotation: self.native_orientation.saturating_add(self.orientation) % 360,
            },
            native_orientation: self.native_orientation,
            current_orientation: self.orientation,
            scale_factor: self.scale,
        };
        metrics.displayed_points()?;
        Ok(metrics)
    }
}

pub struct HoldSession {
    sock: PathBuf,
    udid: String,
    display: DisplayMetrics,
    keyboard_used: bool,
}

fn driver_error(what: &str, err: impl std::fmt::Display) -> BatchError {
    BatchError::Driver(format!("ios-hold {what}: {err}"))
}

fn connect_error(err: io::Error) -> String {
    format!("ios-hold socket connect failed: {err}")
}

async fn exchange(
    mut stream: UnixStream,
    args: &[&str],
    timeout: Duration,
) -> Result<String, BatchError> {
    let command = args[0];
    let request = serde_json::to_vec(args).map_err(|err| driver_error("request", err))?;
    let mut raw = Vec::new();
    tokio::time::timeout(timeout, async {
        stream.write_all(&request).await?;
        stream.read_to_end(&mut raw).await
    })
    .await
    .map_err(|_| driver_error(command, "timed out"))?
    .map_err(|err| driver_error(command, err))?;
    if raw.is_empty() {
        return Err(driver_error(command, "socket closed without a reply"));
    }
    let reply: HoldReply =
        serde_json::from_slice(&raw).map_err(|err| driver_error("invalid reply", err))?;
    if reply.err.is_empty() {
        Ok(reply.out)
    } else {
        Err(driver_error(command, reply.err))
    }
}

async fn request_display(stream: UnixStream) -> Result<HoldDisplay, BatchError> {
    let raw = exchange(stream, &["display"], REPLY_TIMEOUT).await?;
    serde_json::from_str(&raw).map_err(|err| driver_error("invalid display", err))
}

impl HoldSession {
    pub async fn connect(sock: &Path) -> Result<Option<Self>, BatchError> {
        let stream = match UnixStream::connect(sock).await {
            Ok(stream) => stream,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(err) => return Err(BatchError::Driver(connect_error(err))),
        };
        let display = request_display(stream).await?;
        Ok(Some(Self {
            sock: sock.to_owned(),
            udid: display.udid.clone(),
            display: display.into_metrics()?,
            keyboard_used: false,
        }))
    }

    pub fn udid(&self) -> &str {
        &self.udid
    }

    async fn request_within(&self, args: &[&str], timeout: Duration) -> Result<String, BatchError> {
        let stream = UnixStream::connect(&self.sock)
            .await
            .map_err(|err| BatchError::NotSent(connect_error(err)))?;
        exchange(stream, args, timeout).await
    }

    async fn request(&self, args: &[&str]) -> Result<String, BatchError> {
        self.request_within(args, REPLY_TIMEOUT).await
    }

    async fn screenshot_file(&self) -> Result<String, BatchError> {
        let path = std::env::temp_dir().join(format!("control-ctl-{}.png", Uuid::new_v4()));
        let path = path
            .into_os_string()
            .into_string()
            .map_err(|_| driver_error("screenshot", "temporary path is not UTF-8"))?;
        self.request(&["screenshot", "-out", &path]).await?;
        Ok(path)
    }

    async fn tap(&self, point: Point, hold_ms: u64, count: u8) -> Result<(), BatchError> {
        let [x, y] = [point.0, point.1].map(|v| v.to_string());
        self.request_within(
            &[
                "panel_tap",
                &x,
                &y,
                &hold_ms.to_string(),
                &count.to_string(),
            ],
            REPLY_TIMEOUT.saturating_add(Duration::from_millis(hold_ms)),
        )
        .await?;
        Ok(())
    }
}

impl Device for HoldSession {
    async fn take_screenshot(&mut self) -> Result<Vec<u8>, BatchError> {
        let path = self.screenshot_file().await?;
        let bytes = tokio::fs::read(&path).await;
        let _ = tokio::fs::remove_file(&path).await;
        bytes.map_err(|err| driver_error("screenshot read failed", err))
    }

    async fn launch_no_activate(
        &mut self,
        _bundle_id: &str,
        _env: &BTreeMap<String, String>,
        _terminate_existing: bool,
    ) -> Result<u32, BatchError> {
        Err(BatchError::Driver(
            "launch-no-activate is not available while ios-hold is running: a second attach would disconnect it; stop ios-hold first".into(),
        ))
    }

    async fn end_command(&mut self) {
        if std::mem::take(&mut self.keyboard_used) {
            let _ = self.request(&["keyboard_off"]).await;
        }
    }

    async fn close(&mut self) {
        self.end_command().await;
    }
}

fn whole_gestures_only() -> BatchError {
    BatchError::InvalidAction("ios-hold accepts whole gestures only".into())
}

impl ControlDriver for HoldSession {
    fn display(&self) -> &DisplayMetrics {
        &self.display
    }

    async fn prepare_channel(&mut self, _channel: ActionChannel) -> Result<(), BatchError> {
        self.request(&["ready"]).await.map(drop)
    }

    async fn run_prepared(&mut self, action: &PreparedAction<'_>) -> Result<bool, BatchError> {
        match action {
            PreparedAction::Open { .. } | PreparedAction::Wait { .. } => return Ok(false),
            PreparedAction::Tap { point, hold_ms } => {
                self.tap(*point, *hold_ms, 1).await?;
            }
            PreparedAction::DoubleTap { point } => {
                self.tap(*point, MULTI_TAP_HOLD_MS, 2).await?;
            }
            PreparedAction::Swipe {
                start,
                end,
                duration_ms,
                end_hold_ms,
            } => {
                if start == end {
                    return Err(BatchError::InvalidAction("invalid swipe parameters".into()));
                }
                let numbers = [
                    u64::from(start.0),
                    u64::from(start.1),
                    u64::from(end.0),
                    u64::from(end.1),
                    (*duration_ms).clamp(1, MAX_SWIPE_MS),
                    (*end_hold_ms).min(MAX_HOLD_MS),
                ]
                .map(|v| v.to_string());
                let mut args = vec!["panel_swipe"];
                args.extend(numbers.iter().map(String::as_str));
                self.request(&args).await?;
            }
            PreparedAction::Paste { text } => {
                self.keyboard_used = true;
                self.request(&["paste", text]).await?;
            }
            PreparedAction::Key { spec } => {
                self.keyboard_used = true;
                let code = spec.code.to_string();
                let mut args = vec!["hid_key", code.as_str()];
                if spec.shift {
                    args.push("-shift");
                }
                if spec.command {
                    args.push("-command");
                }
                self.request(&args).await?;
            }
        }
        Ok(true)
    }

    async fn refresh_display(&mut self) -> Result<(), BatchError> {
        let stream = UnixStream::connect(&self.sock)
            .await
            .map_err(|err| BatchError::Driver(connect_error(err)))?;
        self.display = request_display(stream).await?.into_metrics()?;
        Ok(())
    }

    async fn open_app(&mut self, bundle_id: &str, url: Option<&str>) -> Result<(), BatchError> {
        let url = url
            .map(|raw| resolve_launch_url(bundle_id, raw))
            .transpose()?;
        let mut args = vec!["open", bundle_id];
        args.extend(url.as_deref());
        self.request(&args).await.map(drop)
    }

    async fn touch_contact(&mut self, _point: Point, _down: bool) -> Result<(), BatchError> {
        Err(whole_gestures_only())
    }

    async fn key_event(&mut self, _usage: u8, _down: bool) -> Result<(), BatchError> {
        Err(whole_gestures_only())
    }

    async fn set_pasteboard(&mut self, _text: &str) -> Result<(), BatchError> {
        Err(whole_gestures_only())
    }

    async fn sleep_ms(&mut self, ms: u64) -> Result<(), BatchError> {
        tokio::time::sleep(Duration::from_millis(ms)).await;
        Ok(())
    }

    fn has_screen_reader(&self) -> bool {
        true
    }

    async fn read_screen(
        &mut self,
        include_screenshot: bool,
    ) -> Result<ScreenSnapshot, BatchError> {
        let raw = self.request(&["observe", "-json"]).await?;
        let mut snapshot = parse_screen_output(&raw)?;
        if include_screenshot {
            snapshot.screenshot_path = self.screenshot_file().await.ok();
        }
        Ok(snapshot)
    }
}
