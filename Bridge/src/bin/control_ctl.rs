use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use clap::{Parser, Subcommand, ValueEnum};
use mobile_call_bridge::control::apns::{ApnsClient, ApnsConfig, ApnsError};
use mobile_call_bridge::control::batch::{BatchAction, BatchInput};
use mobile_call_bridge::control::call_device::{
    CALL_DEVICE_ENV, CALL_DEVICE_UNKNOWN, CallDevice, CallTarget,
};
use mobile_call_bridge::control::device::LiveDeviceSession;
use mobile_call_bridge::control::goal::{
    GoalError, ProxyGoalPayload, fetch_proxy_health, send_proxy_goal, validate_goal,
};
use mobile_call_bridge::control::goal_daemon::{
    GoalDaemon, GoalDaemonRequest, GoalTimings, format_daemon_reply_json, run_on_daemon,
    send_goal_daemon_request,
};
use mobile_call_bridge::control::hold_client::HoldSession;
use mobile_call_bridge::control::keychain::{
    ClaimError, NotifyError, NotifyKind, ProxyNotifyPayload, claim_proxy_token, load_proxy_token,
    sanitized_claim_output, send_proxy_notification, store_proxy_token,
};
use mobile_call_bridge::control::session::{
    CommandResult, Device, DeviceCommand, DeviceHandle, DeviceRequest, IDLE_CLOSE, ProxyLine,
    ScreenshotCommand, failure, run_command, stopped,
};
use mobile_call_bridge::control::turn::{
    TurnError, named_claim, release_turn, take_turn, turn_status, unnamed_claim,
};
use mobile_desk_control::proxy::TurnClaim;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;
use uuid::Uuid;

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
    #[arg(long, global = true, env = "MOBILE_DESK_GOAL_SOCK")]
    goal_sock: Option<PathBuf>,
    #[arg(
        long,
        global = true,
        env = "MOBILE_DESK_APNS_CONFIG",
        hide_env_values = true
    )]
    apns_config: Option<PathBuf>,
    #[arg(long, global = true, env = "CONTROL_CTL_IN_CALL", hide = true)]
    in_call: bool,
    #[arg(long, global = true, env = CALL_DEVICE_ENV, hide = true)]
    call_device: Option<String>,
    #[arg(
        long,
        global = true,
        env = "CONTROL_CTL_TURN",
        help = "Use the turn that `turn take` returned"
    )]
    turn: Option<String>,
    #[arg(
        long,
        global = true,
        env = "CONTROL_CTL_AGENT",
        help = "Name that the phone shows, for `turn take` or with --turn"
    )]
    agent: Option<String>,
    #[arg(
        long,
        global = true,
        env = "CONTROL_CTL_TASK",
        help = "What the turn is for, shown next to the name"
    )]
    task: Option<String>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum TurnCommand {
    #[command(about = "Take the phone, or hear who is using it")]
    Take {
        #[arg(
            long,
            default_value_t = 0,
            help = "Seconds to wait while another agent uses the phone"
        )]
        wait: u64,
    },
    #[command(about = "Give the phone to the next agent")]
    Release,
    #[command(about = "Show who is using the phone")]
    Status,
}

fn build_apns_client(cli: &Cli, warn_on_error: bool) -> Option<ApnsClient> {
    let path = cli.apns_config.as_deref()?;
    let config = match ApnsConfig::from_json_file(path) {
        Ok(cfg) => cfg,
        Err(err) => {
            if warn_on_error {
                eprintln!(
                    "mobile-desk goal-daemon: APNs config unavailable ({}); falling back to proxy notifications",
                    match err {
                        ApnsError::InvalidConfig(_) => "invalid_config",
                        ApnsError::KeyLoad(_) => "key_load_failed",
                        _ => "config_error",
                    }
                );
            }
            return None;
        }
    };
    match ApnsClient::new(config) {
        Ok(client) => Some(client),
        Err(_) => {
            if warn_on_error {
                eprintln!(
                    "mobile-desk goal-daemon: APNs client initialization failed; falling back to proxy notifications"
                );
            }
            None
        }
    }
}

async fn deliver_proxy_goal(
    addr: &str,
    token: &str,
    goal: Option<&str>,
) -> Result<Value, CliError> {
    let payload = match goal {
        Some(clean_goal) => ProxyGoalPayload {
            goal: clean_goal.to_owned(),
            clear: false,
        },
        None => ProxyGoalPayload {
            goal: String::new(),
            clear: true,
        },
    };
    let resp = send_proxy_goal(addr, token, &payload)
        .await
        .map_err(|err| match err {
            GoalError::Unauthorized => CliError::Json(json!({
                "ok": false,
                "error": "unauthorized",
            })),
            GoalError::PeerNotAllowed => CliError::Json(json!({
                "ok": false,
                "error": "peer_not_allowed",
            })),
            other => CliError::Message(other.to_string()),
        })?;
    let serialized = serde_json::to_value(&resp)
        .map_err(|e| CliError::Message(format!("failed serializing goal response: {e}")))?;
    if resp.ok {
        Ok(serialized)
    } else {
        Err(CliError::Json(serialized))
    }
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
    LinkStatus,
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
    Goal {
        #[arg(long, conflicts_with_all = ["clear", "stdin"])]
        set: Option<String>,
        #[arg(long, default_value_t = false, conflicts_with_all = ["set", "stdin"])]
        clear: bool,
        #[arg(long, default_value_t = false, conflicts_with_all = ["set", "clear"])]
        stdin: bool,
    },
    GoalDaemon,
    #[command(about = "Share the phone with other agents")]
    Turn {
        #[command(subcommand)]
        command: TurnCommand,
    },
    Display {
        udid: Option<String>,
    },
    Screenshot {
        udid: Option<String>,
        #[arg(long)]
        out: Option<PathBuf>,
    },
    Elements {
        udid: Option<String>,
    },
    Batch {
        first: String,
        second: Option<String>,
        #[arg(long, env = "MOBILE_CALL_BRIDGE_SCREENSHOT_CMD")]
        screenshot_cmd: Option<String>,
        #[arg(long, default_value_t = false)]
        no_return_screen: bool,
        #[arg(long, default_value_t = false)]
        include_screenshot: bool,
        #[arg(long, default_value_t = false)]
        full: bool,
        #[arg(long)]
        goal: Option<String>,
        #[arg(long)]
        id: Option<String>,
    },
    LaunchNoActivate {
        udid: String,
        bundle_id: String,
        env_json: String,
        #[arg(long, default_value_t = false)]
        terminate_existing: bool,
        #[arg(long)]
        id: Option<String>,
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

async fn run_once<D: Device>(device: &mut D, command: &DeviceCommand) -> CommandResult {
    let mut terminate =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
    let terminated = async {
        match terminate.as_mut() {
            Some(signal) => signal.recv().await,
            None => std::future::pending().await,
        }
    };
    let result = tokio::select! {
        result = run_command(device, command, None) => result,
        _ = tokio::signal::ctrl_c() => Err(stopped()),
        _ = terminated => Err(stopped()),
    };
    device.close().await;
    result
}

struct Target<'a> {
    proxy_addr: Option<&'a str>,
    proxy_token: Option<&'a str>,
    hold_sock: Option<&'a Path>,
    goal_sock: Option<&'a Path>,
    in_call: bool,
    claim: Option<TurnClaim>,
}

impl Target<'_> {
    async fn run(
        &self,
        udid: Option<&str>,
        command: DeviceCommand,
        id: Option<String>,
        goal: Option<String>,
    ) -> Result<Value, CliError> {
        if let Some(mut hold) = connect_hold(self.hold_sock, self.proxy_addr, udid).await? {
            let warning = self.show_goal(goal).await;
            return finish(run_once(&mut hold, &command).await, warning);
        }
        if let (Some(sock), Some(proxy_addr)) = (self.goal_sock, self.proxy_addr) {
            let request = DeviceRequest {
                id: id.unwrap_or_else(|| Uuid::new_v4().to_string()),
                proxy_addr: proxy_addr.to_owned(),
                in_call: self.in_call,
                goal: goal.clone(),
                turn: self.claim.clone(),
                command: command.clone(),
            };
            if let Some(result) = run_on_daemon(sock, request).await {
                return finish(result, None);
            }
        }
        let claim = self.claim.clone();
        let claim = claim.unwrap_or_else(|| unnamed_claim(self.in_call));
        let mut session = connect_session(self.proxy_addr, self.proxy_token, udid, &claim).await?;
        let warning = self.show_goal(goal).await;
        finish(run_once(&mut session, &command).await, warning)
    }

    async fn show_goal(&self, goal: Option<String>) -> Option<String> {
        let request = GoalDaemonRequest::Set {
            goal: goal?,
            wait: false,
        };
        send_goal_daemon_request(self.goal_sock?, &request)
            .await
            .err()
    }
}

fn finish(result: CommandResult, goal_warning: Option<String>) -> Result<Value, CliError> {
    let warn = |mut body: Value| {
        if let Some(warning) = &goal_warning {
            body["goal_warning"] = json!(warning);
        }
        body
    };
    result.map(warn).map_err(|body| CliError::Json(warn(body)))
}

async fn connect_session(
    proxy_addr: Option<&str>,
    proxy_token: Option<&str>,
    udid: Option<&str>,
    claim: &TurnClaim,
) -> Result<LiveDeviceSession, CliError> {
    let session = if let Some(addr) = proxy_addr {
        let token = match proxy_token.filter(|t| !t.is_empty()) {
            Some(explicit) => explicit.to_owned(),
            None => load_proxy_token(addr).await.map_err(CliError::Message)?,
        };
        LiveDeviceSession::connect_proxy(addr, &token, claim).await
    } else {
        let udid = udid.filter(|u| !u.is_empty()).ok_or_else(|| {
            CliError::Message("udid is required when --proxy-addr is not set".to_owned())
        })?;
        LiveDeviceSession::connect(udid).await
    };
    session.map_err(|err| CliError::Json(failure(&err)))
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

async fn aim_at_call_device(cli: &mut Cli) -> Result<(), CliError> {
    let Some(raw) = cli.call_device.as_deref() else {
        return Ok(());
    };
    let device: CallDevice =
        serde_json::from_str(raw).map_err(|e| format!("invalid call device: {e}"))?;
    match device.target(cli.proxy_addr.as_deref()).await {
        CallTarget::Setup => return Ok(()),
        CallTarget::SetupProxy => {}
        CallTarget::OwnProxy => {
            if cli.proxy_addr.as_deref().is_some_and(|a| !a.is_empty()) {
                cli.proxy_token = None;
            }
            cli.goal_sock = None;
            cli.proxy_addr = device.addresses.first().map(ToString::to_string);
            for addr in &device.addresses {
                let addr = addr.to_string();
                if let Ok(token) = load_proxy_token(&addr).await {
                    cli.proxy_token = Some(token);
                    cli.proxy_addr = Some(addr);
                    break;
                }
            }
        }
        CallTarget::Unknown => {
            return Err(CliError::Json(json!({
                "ok": false,
                "code": "call_device_unknown",
                "error": CALL_DEVICE_UNKNOWN,
            })));
        }
    }
    cli.hold_sock = None;
    if let Command::Batch { screenshot_cmd, .. } = &mut cli.command {
        *screenshot_cmd = None;
    }
    Ok(())
}

async fn run_turn(
    command: TurnCommand,
    claim: Option<TurnClaim>,
    addr: &str,
    token: &str,
    goal_sock: Option<&Path>,
) -> Result<Value, CliError> {
    let refused = |error: TurnError| CliError::Json(error.body());
    match command {
        TurnCommand::Take { wait } => {
            let claim = claim
                .filter(|claim| !claim.agent.is_empty())
                .ok_or_else(|| "--agent is required for turn take".to_owned())?;
            take_turn(addr, token, &claim, Duration::from_secs(wait))
                .await
                .map_err(refused)
        }
        TurnCommand::Release => {
            let turn = claim
                .map(|claim| claim.turn)
                .ok_or_else(|| "--turn is required for turn release".to_owned())?;
            if let Some(sock) = goal_sock {
                let release = GoalDaemonRequest::Release { turn: turn.clone() };
                let _ = send_goal_daemon_request(sock, &release).await;
            }
            release_turn(addr, token, &turn).await.map_err(refused)
        }
        TurnCommand::Status => turn_status(addr, token).await.map_err(refused),
    }
}

async fn run(mut cli: Cli) -> Result<String, CliError> {
    aim_at_call_device(&mut cli).await?;
    let goal_sock = cli
        .goal_sock
        .as_deref()
        .filter(|path| !path.as_os_str().is_empty());
    let apns_client = match &cli.command {
        Command::GoalDaemon => build_apns_client(&cli, true),
        _ => None,
    };
    let proxy_addr = cli.proxy_addr.as_deref();
    let proxy_token = cli.proxy_token.as_deref();
    let hold_sock = cli
        .hold_sock
        .as_deref()
        .filter(|path| !path.as_os_str().is_empty());
    let takes_turn = matches!(
        cli.command,
        Command::Turn {
            command: TurnCommand::Take { .. }
        }
    );
    let claim = if cli.turn.is_some() || takes_turn {
        let (agent, task) = (cli.agent.as_deref(), cli.task.as_deref());
        Some(named_claim(cli.turn.clone(), agent, task, cli.in_call)?)
    } else {
        None
    };
    let target = Target {
        proxy_addr,
        proxy_token,
        hold_sock,
        goal_sock,
        in_call: cli.in_call,
        claim,
    };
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
        Command::LinkStatus => {
            let addr = proxy_addr.filter(|a| !a.trim().is_empty()).ok_or_else(|| {
                CliError::Message("--proxy-addr is required for link-status".to_owned())
            })?;
            let token = match proxy_token.filter(|t| !t.is_empty()) {
                Some(explicit) => explicit.to_owned(),
                None => load_proxy_token(addr).await.map_err(CliError::Message)?,
            };
            let health = fetch_proxy_health(addr, &token)
                .await
                .map_err(|err| match err {
                    GoalError::Unauthorized => CliError::Json(json!({
                        "ok": false,
                        "error": "unauthorized",
                    })),
                    GoalError::PeerNotAllowed => CliError::Json(json!({
                        "ok": false,
                        "error": "peer_not_allowed",
                    })),
                    other => CliError::Message(other.to_string()),
                })?;
            let serialized = serde_json::to_value(&health).map_err(|e| {
                CliError::Message(format!("failed serializing link-status response: {e}"))
            })?;
            Ok(serialized.to_string())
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
                options: Vec::new(),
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
        Command::GoalDaemon => {
            let addr = proxy_addr.filter(|a| !a.trim().is_empty()).ok_or_else(|| {
                CliError::Message("--proxy-addr is required for goal-daemon".to_owned())
            })?;
            let sock = goal_sock.ok_or_else(|| {
                CliError::Message("--goal-sock is required for goal-daemon".to_owned())
            })?;
            let token = match proxy_token.filter(|t| !t.is_empty()) {
                Some(explicit) => explicit.to_owned(),
                None => load_proxy_token(addr).await.map_err(CliError::Message)?,
            };
            let line = ProxyLine {
                addr: addr.to_owned(),
                token: token.clone(),
            };
            let device = DeviceHandle::spawn(line, IDLE_CLOSE);
            let daemon =
                GoalDaemon::new(addr.to_owned(), token, apns_client, GoalTimings::default());
            daemon
                .serve(sock, Some(device))
                .await
                .map_err(CliError::Message)?;
            Ok(json!({ "ok": true, "stopped": true }).to_string())
        }
        Command::Goal { set, clear, stdin } => {
            if let Some(sock) = goal_sock {
                if stdin {
                    let mut input = String::new();
                    std::io::stdin()
                        .read_to_string(&mut input)
                        .map_err(|e| CliError::Message(format!("failed reading stdin: {e}")))?;
                    let mut results = Vec::new();
                    for raw_line in input.lines() {
                        let line = raw_line.trim();
                        if line.is_empty() {
                            continue;
                        }
                        let item: Value = serde_json::from_str(line).map_err(|e| {
                            CliError::Message(format!("invalid goal JSON line: {e}"))
                        })?;
                        if let Some(wait_ms) = item.get("wait_ms").and_then(Value::as_u64) {
                            tokio::time::sleep(std::time::Duration::from_millis(
                                wait_ms.min(10_000),
                            ))
                            .await;
                            continue;
                        }
                        let is_clear = item.get("clear").and_then(Value::as_bool).unwrap_or(false);
                        let req = if is_clear {
                            GoalDaemonRequest::Clear { wait: true }
                        } else if let Some(raw_goal) = item.get("set").and_then(Value::as_str) {
                            let clean = validate_goal(raw_goal, &[]).map_err(|err| {
                                CliError::Json(json!({
                                    "ok": false,
                                    "error": match err {
                                        GoalError::Sensitive => "sensitive_goal",
                                        GoalError::ContainsTypedText => "typed_text_in_goal",
                                        _ => "invalid_goal",
                                    },
                                    "message": err.to_string(),
                                }))
                            })?;
                            GoalDaemonRequest::Set {
                                goal: clean,
                                wait: true,
                            }
                        } else {
                            return Err(CliError::Message(
                                "each stdin JSON line must have set, clear, or wait_ms".to_owned(),
                            ));
                        };
                        let reply = send_goal_daemon_request(sock, &req)
                            .await
                            .map_err(CliError::Message)?;
                        results.push(format_daemon_reply_json(&reply));
                    }
                    return Ok(json!({ "ok": true, "results": results }).to_string());
                }
                let req = if clear {
                    GoalDaemonRequest::Clear { wait: true }
                } else if let Some(raw_goal) = set {
                    let clean = validate_goal(&raw_goal, &[]).map_err(|err| {
                        CliError::Json(json!({
                            "ok": false,
                            "error": match err {
                                GoalError::Sensitive => "sensitive_goal",
                                GoalError::ContainsTypedText => "typed_text_in_goal",
                                _ => "invalid_goal",
                            },
                            "message": err.to_string(),
                        }))
                    })?;
                    GoalDaemonRequest::Set {
                        goal: clean,
                        wait: true,
                    }
                } else {
                    return Err(CliError::Message(
                        "specify --set <text>, --clear, or --stdin for goal".to_owned(),
                    ));
                };
                let reply = send_goal_daemon_request(sock, &req)
                    .await
                    .map_err(CliError::Message)?;
                let val = format_daemon_reply_json(&reply);
                return if reply.ok {
                    Ok(val.to_string())
                } else {
                    Err(CliError::Json(val))
                };
            }
            let addr = proxy_addr
                .ok_or_else(|| CliError::Message("--proxy-addr is required for goal".to_owned()))?;
            let token = match proxy_token {
                Some(explicit) => explicit.to_owned(),
                None => load_proxy_token(addr).await.map_err(CliError::Message)?,
            };
            if stdin {
                let mut input = String::new();
                std::io::stdin()
                    .read_to_string(&mut input)
                    .map_err(|e| CliError::Message(format!("failed reading stdin: {e}")))?;
                let mut results = Vec::new();
                for raw_line in input.lines() {
                    let line = raw_line.trim();
                    if line.is_empty() {
                        continue;
                    }
                    let item: Value = serde_json::from_str(line)
                        .map_err(|e| CliError::Message(format!("invalid goal JSON line: {e}")))?;
                    if let Some(wait_ms) = item.get("wait_ms").and_then(Value::as_u64) {
                        tokio::time::sleep(std::time::Duration::from_millis(wait_ms.min(10_000)))
                            .await;
                        continue;
                    }
                    let is_clear = item.get("clear").and_then(Value::as_bool).unwrap_or(false);
                    let clean_goal = if is_clear {
                        None
                    } else if let Some(raw_goal) = item.get("set").and_then(Value::as_str) {
                        Some(validate_goal(raw_goal, &[]).map_err(|err| {
                            CliError::Json(json!({
                                "ok": false,
                                "error": match err {
                                    GoalError::Sensitive => "sensitive_goal",
                                    GoalError::ContainsTypedText => "typed_text_in_goal",
                                    _ => "invalid_goal",
                                },
                                "message": err.to_string(),
                            }))
                        })?)
                    } else {
                        return Err(CliError::Message(
                            "each stdin JSON line must have set, clear, or wait_ms".to_owned(),
                        ));
                    };
                    let out = deliver_proxy_goal(addr, &token, clean_goal.as_deref()).await?;
                    results.push(out);
                }
                return Ok(json!({ "ok": true, "results": results }).to_string());
            }
            let clean_goal = if clear {
                None
            } else if let Some(raw_goal) = set {
                Some(validate_goal(&raw_goal, &[]).map_err(|err| {
                    CliError::Json(json!({
                        "ok": false,
                        "error": match err {
                            GoalError::Sensitive => "sensitive_goal",
                            GoalError::ContainsTypedText => "typed_text_in_goal",
                            _ => "invalid_goal",
                        },
                        "message": err.to_string(),
                    }))
                })?)
            } else {
                return Err(CliError::Message(
                    "specify --set <text>, --clear, or --stdin for goal".to_owned(),
                ));
            };
            let out = deliver_proxy_goal(addr, &token, clean_goal.as_deref()).await?;
            Ok(out.to_string())
        }
        Command::Turn { command } => {
            let addr = proxy_addr
                .filter(|a| !a.trim().is_empty())
                .ok_or_else(|| CliError::Message("--proxy-addr is required for turn".to_owned()))?;
            let token = match proxy_token.filter(|t| !t.is_empty()) {
                Some(explicit) => explicit.to_owned(),
                None => load_proxy_token(addr).await.map_err(CliError::Message)?,
            };
            let body = run_turn(command, target.claim, addr, &token, goal_sock).await?;
            Ok(body.to_string())
        }
        Command::Display { udid } => {
            let command = DeviceCommand::Display;
            let body = target.run(udid.as_deref(), command, None, None).await?;
            Ok(body.to_string())
        }
        Command::Screenshot { udid, out } => {
            let command = DeviceCommand::Screenshot;
            let mut body = target.run(udid.as_deref(), command, None, None).await?;
            if let Some(path) = out {
                let png = BASE64
                    .decode(body["png_base64"].as_str().unwrap_or_default())
                    .map_err(|e| format!("invalid screenshot data: {e}"))?;
                std::fs::write(&path, &png)
                    .map_err(|e| format!("failed writing screenshot: {e}"))?;
                body = json!({
                    "ok": true,
                    "bytes": png.len(),
                    "path": path.to_string_lossy(),
                });
            }
            Ok(body.to_string())
        }
        Command::Elements { udid } => {
            let command = DeviceCommand::Elements;
            let body = target.run(udid.as_deref(), command, None, None).await?;
            Ok(body.to_string())
        }
        Command::Batch {
            first,
            second,
            screenshot_cmd,
            no_return_screen,
            include_screenshot,
            full,
            goal,
            id,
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
            let (validated_goal, mut goal_warning) = prepare_batch_goal(goal, &spec.actions);
            if goal_sock.is_none() && validated_goal.is_some() {
                goal_warning = Some(
                    "--goal in batch requires --goal-sock; start control-ctl goal-daemon first (goal skipped)"
                        .to_owned(),
                );
            }
            let screenshot = screenshot_cmd
                .filter(|command| !command.trim().is_empty())
                .map(|command| ScreenshotCommand {
                    command,
                    udid: udid.clone().unwrap_or_default(),
                });
            let command = DeviceCommand::Batch {
                spec,
                full,
                screenshot,
            };
            let goal = validated_goal.filter(|_| goal_sock.is_some());
            let warn = |mut body: Value| {
                if let Some(warning) = &goal_warning {
                    body["goal_warning"] = json!(warning);
                }
                body
            };
            match target.run(udid.as_deref(), command, id, goal).await {
                Ok(body) => Ok(warn(body).to_string()),
                Err(CliError::Json(body)) => Err(CliError::Json(warn(body))),
                Err(CliError::Message(error)) => {
                    Err(CliError::Json(warn(json!({ "ok": false, "error": error }))))
                }
            }
        }
        Command::LaunchNoActivate {
            udid,
            bundle_id,
            env_json,
            terminate_existing,
            id,
        } => {
            let env: BTreeMap<String, String> =
                serde_json::from_str(&env_json).map_err(|e| format!("invalid env JSON: {e}"))?;
            let command = DeviceCommand::LaunchNoActivate {
                bundle_id,
                env,
                terminate_existing,
            };
            let body = target.run(Some(&udid), command, id, None).await?;
            Ok(body.to_string())
        }
    }
}

fn prepare_batch_goal(
    raw_goal: Option<String>,
    actions: &[BatchAction],
) -> (Option<String>, Option<String>) {
    let Some(raw_goal) = raw_goal else {
        return (None, None);
    };
    let typed: Vec<&str> = actions
        .iter()
        .filter_map(|action| match action {
            BatchAction::Type { text } | BatchAction::Paste { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    match validate_goal(&raw_goal, &typed) {
        Ok(clean) => (Some(clean), None),
        Err(err) => {
            let code = match err {
                GoalError::Sensitive => "sensitive_goal",
                GoalError::ContainsTypedText => "typed_text_in_goal",
                _ => "invalid_goal",
            };
            (None, Some(format!("goal skipped ({code}): {err}")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_goal_skips_sensitive_and_typed_text_without_blocking() {
        let actions = vec![BatchAction::Type {
            text: "secret999".to_owned(),
        }];
        let (goal, warn) = prepare_batch_goal(Some("비밀번호는 123456".to_owned()), &actions);
        assert!(goal.is_none());
        assert!(warn.as_deref().unwrap_or("").contains("sensitive_goal"));

        let (goal, warn) = prepare_batch_goal(Some("검색어 secret999 확인".to_owned()), &actions);
        assert!(goal.is_none());
        assert!(warn.as_deref().unwrap_or("").contains("typed_text_in_goal"));
    }

    #[test]
    fn batch_goal_allows_short_digit_type_with_alarm_goal() {
        let actions = vec![BatchAction::Type {
            text: "1".to_owned(),
        }];
        let (goal, warn) = prepare_batch_goal(Some("1시 알람 설정".to_owned()), &actions);
        assert_eq!(goal.as_deref(), Some("1시 알람 설정"));
        assert!(warn.is_none());
    }

    #[tokio::test]
    async fn link_status_cli_outputs_json_without_token_and_maps_auth_errors() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let secret = "deadbeef01234567deadbeef01234567deadbeef01234567deadbeef01234567";
        let server = tokio::spawn(async move {
            let replies = [
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"inner_connected\":true,\"inner_uptime_secs\":45,\"reconnect_count\":1,\"client_attached\":false,\"configured\":true,\"listen_port\":49202,\"footprint\":10,\"peak_footprint\":20,\"link_ends\":[{\"reason\":\"peer_closed\",\"opened_at\":1800000000,\"ended_at\":1800000060,\"lifetime_secs\":60}]}\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"inner_connected\":false,\"inner_uptime_secs\":0,\"reconnect_count\":0,\"client_attached\":false,\"configured\":true,\"listen_port\":49202,\"footprint\":0,\"peak_footprint\":0}\n",
                "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}\n",
                "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"peer_not_allowed\"}\n",
            ];
            for reply in replies {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 2048];
                let _ = sock.read(&mut buf).await.unwrap();
                sock.write_all(reply.as_bytes()).await.unwrap();
            }
        });

        let make_cli = || Cli {
            proxy_addr: Some(addr.clone()),
            proxy_token: Some(secret.to_owned()),
            hold_sock: None,
            goal_sock: None,
            apns_config: None,
            in_call: false,
            call_device: None,
            turn: None,
            agent: None,
            task: None,
            command: Command::LinkStatus,
        };

        let out1 = run(make_cli()).await.ok().unwrap();
        assert!(!out1.contains(secret));
        let v1: Value = serde_json::from_str(&out1).unwrap();
        assert_eq!(v1["inner_connected"], json!(true));
        assert_eq!(v1["inner_uptime_secs"], json!(45));
        assert_eq!(v1["link_ends"][0]["reason"], json!("peer_closed"));

        let out2 = run(make_cli()).await.ok().unwrap();
        let v2: Value = serde_json::from_str(&out2).unwrap();
        assert_eq!(v2["link_ends"], json!([]));

        match run(make_cli()).await {
            Err(CliError::Json(val)) => assert_eq!(val["error"], json!("unauthorized")),
            _ => panic!("expected unauthorized json error"),
        }

        match run(make_cli()).await {
            Err(CliError::Json(val)) => assert_eq!(val["error"], json!("peer_not_allowed")),
            _ => panic!("expected peer_not_allowed json error"),
        }

        server.await.unwrap();
    }
}
