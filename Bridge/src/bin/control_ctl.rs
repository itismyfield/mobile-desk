use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use clap::{Parser, Subcommand, ValueEnum};
use mobile_call_bridge::control::batch::{BatchInput, execute_batch_with_options};
use mobile_call_bridge::control::coords::DisplayMetrics;
use mobile_call_bridge::control::device::{INNER_UNAVAILABLE_GUIDANCE, LiveDeviceSession};
use mobile_call_bridge::control::hold_client::HoldSession;
use mobile_call_bridge::control::keychain::{
    ClaimError, NotifyError, NotifyKind, ProxyNotifyPayload, claim_proxy_token, load_proxy_token,
    sanitized_claim_output, send_proxy_notification, store_proxy_token,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

#[derive(Parser)]
#[command(
    name = "control-ctl",
    about = "Shared CoreDevice HID and app control CLI"
)]
struct Cli {
    #[arg(long, global = true, env = "CONTROL_CTL_PROXY_ADDR")]
    proxy_addr: Option<String>,
    #[arg(
        long,
        global = true,
        env = "CONTROL_CTL_PROXY_TOKEN",
        hide_env_values = true
    )]
    proxy_token: Option<String>,
    #[arg(long, global = true, env = "CONTROL_CTL_HOLD_SOCK")]
    hold_sock: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

enum CliError {
    Message(String),
    Json(Value),
}

impl From<String> for CliError {
    fn from(value: String) -> Self {
        Self::Message(value)
    }
}

#[derive(Clone, Copy, ValueEnum)]
enum CliNotifyKind {
    Decision,
    Completed,
    Failed,
}

impl From<CliNotifyKind> for NotifyKind {
    fn from(value: CliNotifyKind) -> Self {
        match value {
            CliNotifyKind::Decision => Self::Decision,
            CliNotifyKind::Completed => Self::Completed,
            CliNotifyKind::Failed => Self::Failed,
        }
    }
}

#[derive(Subcommand)]
enum Command {
    Claim,
    Notify {
        #[arg(long)]
        id: String,
        #[arg(long, value_enum)]
        kind: CliNotifyKind,
        #[arg(long, default_value = "")]
        agent_id: String,
        #[arg(long, default_value = "")]
        channel_id: String,
        #[arg(long)]
        title: String,
        #[arg(long)]
        body: String,
    },
    Display {
        udid: Option<String>,
    },
    Screenshot {
        udid: Option<String>,
        #[arg(long)]
        out: Option<PathBuf>,
    },
    Batch {
        first: String,
        second: Option<String>,
        #[arg(long, env = "MOBILE_CALL_BRIDGE_ELEMENTS_CMD")]
        elements_cmd: Option<String>,
        #[arg(long, env = "MOBILE_CALL_BRIDGE_SCREENSHOT_CMD")]
        screenshot_cmd: Option<String>,
        #[arg(long, default_value_t = false)]
        no_return_screen: bool,
        #[arg(long, default_value_t = false)]
        include_screenshot: bool,
    },
    LaunchNoActivate {
        udid: String,
        bundle_id: String,
        env_json: String,
        #[arg(long, default_value_t = false)]
        terminate_existing: bool,
    },
}

#[tokio::main]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    match run(cli).await {
        Ok(output) => {
            println!("{output}");
            ExitCode::SUCCESS
        }
        Err(CliError::Message(err)) => {
            eprintln!("{}", json!({ "error": err }));
            ExitCode::FAILURE
        }
        Err(CliError::Json(payload)) => {
            eprintln!("{payload}");
            ExitCode::FAILURE
        }
    }
}

async fn connect_session(
    proxy_addr: Option<&str>,
    proxy_token: Option<&str>,
    udid: Option<&str>,
) -> Result<LiveDeviceSession, CliError> {
    if let Some(addr) = proxy_addr {
        let token = match proxy_token.filter(|t| !t.is_empty()) {
            Some(explicit) => explicit.to_owned(),
            None => load_proxy_token(addr).await.map_err(CliError::Message)?,
        };
        return LiveDeviceSession::connect_proxy(addr, &token)
            .await
            .map_err(|err| {
                let text = err.to_string();
                if text.contains("inner_unavailable") {
                    CliError::Json(json!({
                        "ok": false,
                        "code": "inner_unavailable",
                        "error": INNER_UNAVAILABLE_GUIDANCE,
                    }))
                } else {
                    CliError::Message(text)
                }
            });
    }
    let udid = udid.filter(|u| !u.is_empty()).ok_or_else(|| {
        CliError::Message("udid is required when --proxy-addr is not set".to_owned())
    })?;
    LiveDeviceSession::connect(udid)
        .await
        .map_err(|e| CliError::Message(e.to_string()))
}

async fn connect_hold(
    hold_sock: Option<&Path>,
    proxy_addr: Option<&str>,
    udid: Option<&str>,
) -> Result<Option<HoldSession>, CliError> {
    let Some(sock) = hold_sock else {
        return Ok(None);
    };
    let udid = udid.filter(|u| !u.is_empty());
    let session = HoldSession::connect(sock)
        .await
        .map_err(|e| CliError::Message(e.to_string()))?;
    match session {
        Some(session) => {
            if let Some(wanted) = udid
                && wanted != session.udid()
            {
                return Err(CliError::Message(format!(
                    "ios-hold socket {} serves {}, not {wanted}",
                    sock.display(),
                    session.udid()
                )));
            }
            Ok(Some(session))
        }
        None if proxy_addr.is_some() || udid.is_some() => Ok(None),
        None => Err(CliError::Message(format!(
            "ios-hold is not listening on {}; start it or pass --proxy-addr or a udid",
            sock.display()
        ))),
    }
}

fn display_output(metrics: &DisplayMetrics) -> Result<String, CliError> {
    let displayed_pixels = metrics.displayed_pixels().map_err(|e| e.to_string())?;
    let displayed_points = metrics.displayed_points().map_err(|e| e.to_string())?;
    Ok(json!({
        "display_id": metrics.display_id,
        "unique_id": metrics.unique_id,
        "panel": metrics.panel,
        "native_orientation": metrics.native_orientation,
        "current_orientation": metrics.current_orientation,
        "scale_factor": metrics.scale_factor,
        "displayed_pixels": [displayed_pixels.0, displayed_pixels.1],
        "displayed_points": [displayed_points.0, displayed_points.1],
    })
    .to_string())
}

async fn run(cli: Cli) -> Result<String, CliError> {
    let proxy_addr = cli.proxy_addr.as_deref();
    let proxy_token = cli.proxy_token.as_deref();
    let hold_sock = cli
        .hold_sock
        .as_deref()
        .filter(|path| !path.as_os_str().is_empty());
    match cli.command {
        Command::Claim => {
            let addr = proxy_addr.filter(|a| !a.trim().is_empty()).ok_or_else(|| {
                CliError::Message("--proxy-addr is required for claim".to_owned())
            })?;
            let claimed = claim_proxy_token(addr).await.map_err(|err| match err {
                ClaimError::ClaimNotOpen => CliError::Json(json!({
                    "ok": false,
                    "code": "claim_not_open",
                    "error": err.to_string(),
                })),
                other => CliError::Message(other.to_string()),
            })?;
            store_proxy_token(addr, &claimed.token)
                .await
                .map_err(CliError::Message)?;
            Ok(sanitized_claim_output(addr, &claimed).to_string())
        }
        Command::Notify {
            id,
            kind,
            agent_id,
            channel_id,
            title,
            body,
        } => {
            let addr = proxy_addr.filter(|a| !a.trim().is_empty()).ok_or_else(|| {
                CliError::Message("--proxy-addr is required for notify".to_owned())
            })?;
            let token = match proxy_token.filter(|t| !t.is_empty()) {
                Some(explicit) => explicit.to_owned(),
                None => load_proxy_token(addr).await.map_err(CliError::Message)?,
            };
            let payload = ProxyNotifyPayload {
                id,
                kind: kind.into(),
                agent_id,
                channel_id,
                title,
                body,
            };
            let resp = send_proxy_notification(addr, &token, &payload)
                .await
                .map_err(|err| match err {
                    NotifyError::Unauthorized => CliError::Json(json!({
                        "ok": false,
                        "error": "unauthorized",
                    })),
                    NotifyError::PeerNotAllowed => CliError::Json(json!({
                        "ok": false,
                        "error": "peer_not_allowed",
                    })),
                    other => CliError::Message(other.to_string()),
                })?;
            let serialized = serde_json::to_value(&resp).map_err(|e| {
                CliError::Message(format!("failed serializing notify response: {e}"))
            })?;
            if resp.ok {
                Ok(serialized.to_string())
            } else {
                Err(CliError::Json(serialized))
            }
        }
        Command::Display { udid } => {
            if let Some(hold) = connect_hold(hold_sock, proxy_addr, udid.as_deref()).await? {
                return display_output(hold.display_metrics());
            }
            let session = connect_session(proxy_addr, proxy_token, udid.as_deref()).await?;
            display_output(session.display_metrics())
        }
        Command::Screenshot { udid, out } => {
            let shot = match connect_hold(hold_sock, proxy_addr, udid.as_deref()).await? {
                Some(hold) => hold.take_screenshot().await,
                None => {
                    connect_session(proxy_addr, proxy_token, udid.as_deref())
                        .await?
                        .take_screenshot()
                        .await
                }
            };
            let bytes = shot.map_err(|e| e.to_string())?;
            if let Some(path) = out {
                std::fs::write(&path, &bytes)
                    .map_err(|e| format!("failed writing screenshot: {e}"))?;
                Ok(json!({
                    "ok": true,
                    "bytes": bytes.len(),
                    "path": path.to_string_lossy(),
                })
                .to_string())
            } else {
                Ok(json!({
                    "ok": true,
                    "bytes": bytes.len(),
                    "png_base64": BASE64.encode(&bytes),
                })
                .to_string())
            }
        }
        Command::Batch {
            first,
            second,
            elements_cmd,
            screenshot_cmd,
            no_return_screen,
            include_screenshot,
        } => {
            let (udid, batch_json) = if proxy_addr.is_some() || hold_sock.is_some() {
                match second {
                    Some(raw) => (Some(first), raw),
                    None => (None, first),
                }
            } else {
                let raw = second.ok_or_else(|| {
                    "batch_json is required: control-ctl batch <udid> <batch_json>".to_owned()
                })?;
                (Some(first), raw)
            };
            let raw = if batch_json == "-" {
                let mut buf = String::new();
                std::io::stdin()
                    .read_to_string(&mut buf)
                    .map_err(|e| format!("failed reading stdin: {e}"))?;
                buf
            } else {
                batch_json
            };
            let input =
                BatchInput::parse_json(&raw).map_err(|e| format!("invalid batch JSON: {e}"))?;
            let mut spec = input.into_spec();
            if no_return_screen {
                spec.return_screen = false;
            }
            if include_screenshot {
                spec.include_screenshot = true;
            }
            let hold = connect_hold(hold_sock, proxy_addr, udid.as_deref()).await?;
            let outcome = if let Some(mut hold) = hold {
                let outcome = execute_batch_with_options(&mut hold, &spec).await;
                hold.cleanup().await;
                outcome
            } else {
                let mut session = connect_session(proxy_addr, proxy_token, udid.as_deref()).await?;
                session.set_screen_commands(udid.unwrap_or_default(), elements_cmd, screenshot_cmd);
                let outcome = execute_batch_with_options(&mut session, &spec).await;
                session.cleanup().await;
                outcome
            };
            match outcome {
                Ok(done) => {
                    let mut body = json!({
                        "ok": true,
                        "executed": done.executed,
                    });
                    if let Some(screen) = done.screen {
                        body["screen"] = serde_json::to_value(screen)
                            .map_err(|e| format!("failed serializing screen: {e}"))?;
                    }
                    if let Some(screen_error) = done.screen_error {
                        body["screen_error"] = Value::String(screen_error);
                    }
                    Ok(body.to_string())
                }
                Err(err) => Err(CliError::Json(err.failure_payload())),
            }
        }
        Command::LaunchNoActivate {
            udid,
            bundle_id,
            env_json,
            terminate_existing,
        } => {
            let env: BTreeMap<String, String> =
                serde_json::from_str(&env_json).map_err(|e| format!("invalid env JSON: {e}"))?;
            if connect_hold(hold_sock, proxy_addr, Some(&udid))
                .await?
                .is_some()
            {
                return Err(CliError::Message(
                    "launch-no-activate is not available while ios-hold is running: a second attach would disconnect it; stop ios-hold first".to_owned(),
                ));
            }
            let mut session = connect_session(proxy_addr, proxy_token, Some(&udid)).await?;
            let pid = session
                .launch_no_activate(&bundle_id, &env, terminate_existing)
                .await
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "ok": true,
                "bundle_id": bundle_id,
                "pid": pid,
                "terminate_existing": terminate_existing,
            })
            .to_string())
        }
    }
}
