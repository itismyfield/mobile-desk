use clap::{Parser, Subcommand, ValueEnum};
use mobile_call_bridge::bridge::config::{AgentCatalog, BridgeConfig, SteeringMode};
use mobile_call_bridge::bridge::owner;
use mobile_call_bridge::bridge::server::{BridgeApp, serve, system_clock};
use mobile_call_bridge::bridge::state::{StateStore, load_or_create_owner_token};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

#[derive(Parser)]
#[command(
    name = "mobile-call-bridge",
    about = "Independent Mac call bridge sidecar"
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_DEVICE_BIND",
        default_value = "127.0.0.1:8447"
    )]
    device_bind: SocketAddr,

    #[arg(
        long,
        global = true,
        env = "MOBILE_CALL_BRIDGE_OWNER_BIND",
        default_value = "127.0.0.1:18447"
    )]
    owner_bind: SocketAddr,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_PUBLIC_ORIGIN",
        default_value = "https://localhost:8446"
    )]
    public_origin: String,

    #[arg(long, global = true, env = "MOBILE_CALL_BRIDGE_STATE_DIR")]
    state_dir: Option<PathBuf>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_ADK_CONFIG")]
    adk_config: Option<PathBuf>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_CONTROL_CTL",
        default_value = "control-ctl"
    )]
    control_ctl: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_ELEMENTS_CMD")]
    elements_cmd: Option<String>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_SCREENSHOT_CMD")]
    screenshot_cmd: Option<String>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_STEERING_MODE",
        value_enum,
        default_value_t = CliSteeringMode::StreamJson
    )]
    steering_mode: CliSteeringMode,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_CLAUDE_BIN", default_value = "claude")]
    claude_bin: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_MCP_CONFIG")]
    mcp_config: Option<PathBuf>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_AGENTDESK_BIN",
        default_value = "agentdesk"
    )]
    agentdesk_bin: String,

    #[arg(
        long,
        global = true,
        visible_alias = "adk-base-url",
        env = "MOBILE_CALL_BRIDGE_ADK_URL",
        default_value = "http://127.0.0.1:8791"
    )]
    adk_url: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_DEVICE_STATUS_BASE_URL")]
    device_status_base_url: Option<String>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_ADK_TOKEN", hide_env_values = true)]
    adk_token: Option<String>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_OWNER_DISCORD_USER_ID")]
    owner_discord_user_id: Option<String>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_OWNER_SESSION_FILE")]
    owner_session_file: Option<PathBuf>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_MIRROR_DISCORD",
        default_value_t = false
    )]
    mirror_discord: bool,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_MIRROR_SENDER_LABEL",
        default_value = "폰"
    )]
    mirror_sender_label: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_FILE_WATCH_SCRIPT_REF")]
    file_watch_script_ref: Option<String>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_DEFAULT_MODEL",
        default_value = "claude-sonnet-5-6"
    )]
    default_model: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_DEFAULT_EFFORT", default_value = "low")]
    default_effort: String,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_ESCALATE_MODEL",
        default_value = "claude-opus-5-6"
    )]
    escalate_model: String,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_ESCALATE_EFFORT",
        default_value = "high"
    )]
    escalate_effort: String,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_INTERIM_MS", default_value_t = 2500)]
    interim_ms: u64,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_CALL_IDLE_TIMEOUT_SECS",
        default_value_t = 300
    )]
    call_idle_timeout_secs: u64,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_GRANT_TTL_SECS",
        default_value_t = 2_592_000
    )]
    grant_ttl_secs: i64,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_PAIRING_TTL_SECS",
        default_value_t = 300
    )]
    pairing_ttl_secs: i64,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_NOTIFY_PHONE_THUMBPRINT")]
    notify_phone_thumbprint: Option<String>,

    #[arg(long, env = "MOBILE_CALL_BRIDGE_NOTIFY_PHONE_ADDR")]
    notify_phone_addr: Option<String>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_NOTIFY_PHONE_TOKEN",
        hide_env_values = true
    )]
    notify_phone_token: Option<String>,

    #[arg(
        long,
        env = "MOBILE_CALL_BRIDGE_NOTIFY_POLL_SECS",
        default_value_t = 30
    )]
    notify_poll_secs: u64,
}

#[derive(Subcommand)]
enum Command {
    #[command(subcommand)]
    OwnerSession(SessionCommand),
    Approve {
        display_code: String,
        #[arg(
            long,
            value_delimiter = ',',
            help = "Comma-separated agent IDs (default: all agents)"
        )]
        agents: Vec<String>,
    },
}

#[derive(Subcommand)]
enum SessionCommand {
    Login {
        #[arg(long, default_value_t = 600, value_parser = clap::value_parser!(u64).range(1..))]
        timeout_secs: u64,
    },
    Status,
}

#[derive(Clone, Copy, ValueEnum)]
enum CliSteeringMode {
    #[value(name = "stream-json")]
    StreamJson,
    #[value(name = "cancel-restart")]
    CancelAndRestart,
}

impl From<CliSteeringMode> for SteeringMode {
    fn from(value: CliSteeringMode) -> Self {
        match value {
            CliSteeringMode::StreamJson => Self::StreamJson,
            CliSteeringMode::CancelAndRestart => Self::CancelAndRestart,
        }
    }
}

#[tokio::main]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    if let Err(err) = run(cli).await {
        eprintln!("mobile-call-bridge error: {err}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

async fn run(cli: Cli) -> Result<(), String> {
    if !cli.owner_bind.ip().is_loopback() {
        return Err("owner-bind must be a loopback address".to_owned());
    }
    let state_dir = cli
        .state_dir
        .unwrap_or_else(BridgeConfig::default_state_dir);
    let cookie_path = state_dir.join("owner-session-cookie");
    match cli.command {
        Some(Command::OwnerSession(SessionCommand::Login { timeout_secs })) => {
            return owner::login(&cli.adk_url, &cookie_path, timeout_secs).await;
        }
        Some(Command::OwnerSession(SessionCommand::Status)) => {
            return owner::status(&cli.adk_url, &cookie_path).await;
        }
        Some(Command::Approve {
            display_code,
            agents,
        }) => return owner::approve(cli.owner_bind, &state_dir, &display_code, agents).await,
        None => {}
    }
    let cookie_path = cli.owner_session_file.unwrap_or(cookie_path);
    let adk_config_path = cli
        .adk_config
        .unwrap_or_else(BridgeConfig::default_adk_config);
    let catalog = AgentCatalog::load_yaml(&adk_config_path)?;
    let owner_token = load_or_create_owner_token(&state_dir)?;
    let store = StateStore::open(&state_dir, cli.pairing_ttl_secs, cli.grant_ttl_secs, 5, 60)?;
    let owner_discord_user_id = cli
        .owner_discord_user_id
        .filter(|s| !s.trim().is_empty())
        .or_else(|| catalog.owner_discord_user_id().map(ToOwned::to_owned));
    let config = BridgeConfig {
        device_bind: cli.device_bind,
        owner_bind: cli.owner_bind,
        public_origin: cli.public_origin,
        state_dir,
        control_ctl: cli.control_ctl,
        elements_cmd: cli.elements_cmd,
        screenshot_cmd: cli.screenshot_cmd,
        claude_bin: cli.claude_bin,
        mcp_config: cli.mcp_config,
        agentdesk_bin: cli.agentdesk_bin,
        adk_base_url: cli.adk_url,
        device_status_base_url: cli.device_status_base_url,
        adk_token: cli.adk_token,
        owner_discord_user_id,
        owner_session_file: Some(cookie_path.clone()),
        mirror_discord: cli.mirror_discord,
        mirror_sender_label: cli.mirror_sender_label,
        file_watch_script_ref: cli
            .file_watch_script_ref
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty()),
        default_model: cli.default_model,
        default_effort: cli.default_effort,
        escalate_model: cli.escalate_model,
        escalate_effort: cli.escalate_effort,
        steering_mode: cli.steering_mode.into(),
        interim_delay_ms: cli.interim_ms,
        call_idle_timeout_ms: cli.call_idle_timeout_secs.saturating_mul(1000),
        grant_ttl_secs: cli.grant_ttl_secs,
        pairing_ttl_secs: cli.pairing_ttl_secs,
        pairing_rate_limit_per_key: 5,
        pairing_rate_limit_global: 60,
        notify_phone_thumbprint: cli.notify_phone_thumbprint,
        notify_phone_addr: cli
            .notify_phone_addr
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty()),
        notify_phone_token: cli.notify_phone_token.filter(|s| !s.is_empty()),
        notify_poll_secs: cli.notify_poll_secs,
    };
    tokio::spawn(owner::keepalive(
        config.adk_base_url.clone(),
        cookie_path,
        config.state_dir.clone(),
    ));
    let app = BridgeApp::new(config, catalog, store, owner_token, system_clock());
    serve(app).await
}
