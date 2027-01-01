use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fmt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::sync::Mutex;

const APNS_SANDBOX_BASE: &str = "https://api.sandbox.push.apple.com";
const APNS_PRODUCTION_BASE: &str = "https://api.push.apple.com";
const APNS_REQUEST_TIMEOUT_SECS: u64 = 10;
pub const APNS_STALE_AFTER_SECS: u64 = 180;
const APNS_SHOW_WITHIN_SECS: u64 = 120;
pub const APNS_MIN_UPDATE_INTERVAL_MS: u64 = 1500;
pub const APNS_START_COOLDOWN_MS: u64 = 5000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApnsEnvironment {
    Sandbox,
    Production,
}

impl ApnsEnvironment {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "sandbox" | "development" | "dev" => Some(Self::Sandbox),
            "production" | "prod" => Some(Self::Production),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Sandbox => "sandbox",
            Self::Production => "production",
        }
    }

    pub fn base_url(self) -> &'static str {
        match self {
            Self::Sandbox => APNS_SANDBOX_BASE,
            Self::Production => APNS_PRODUCTION_BASE,
        }
    }
}

#[derive(Clone)]
pub enum ApnsKeySource {
    File(PathBuf),
    PemMemory(String),
}

#[derive(Clone)]
pub struct ApnsConfig {
    pub key_source: ApnsKeySource,
    pub key_id: String,
    pub team_id: String,
    pub bundle_id: Option<String>,
    pub environment: ApnsEnvironment,
    pub base_url: Option<String>,
}

#[derive(Deserialize)]
struct ApnsConfigFile {
    #[serde(default)]
    key_path: Option<String>,
    #[serde(default)]
    key_command: Option<Vec<String>>,
    #[serde(default)]
    config_command: Option<Vec<String>>,
    #[serde(default)]
    field_command: Option<Vec<String>>,
    #[serde(default)]
    key_ref: Option<String>,
    #[serde(default)]
    key_id: Option<String>,
    #[serde(default)]
    team_id: Option<String>,
    #[serde(default)]
    environment: Option<String>,
    #[serde(default)]
    bundle_id: Option<String>,
}

#[derive(Deserialize)]
struct ApnsCommandJsonOutput {
    credential: String,
    key_id: String,
    team_id: String,
    environment: String,
    #[serde(default)]
    bundle_id: Option<String>,
}

fn run_secret_command(argv: &[String]) -> Result<String, ApnsError> {
    let Some((prog, args)) = argv.split_first() else {
        return Err(ApnsError::InvalidConfig("empty secret command".to_owned()));
    };
    let output = std::process::Command::new(prog)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .map_err(|_| ApnsError::KeyLoad("secret command failed to start".to_owned()))?;
    if !output.status.success() {
        return Err(ApnsError::KeyLoad(
            "secret command exited with error".to_owned(),
        ));
    }
    String::from_utf8(output.stdout)
        .map_err(|_| ApnsError::KeyLoad("secret command output was not UTF-8".to_owned()))
}

fn resolve_field_command(from_file: Option<Vec<String>>) -> Option<Vec<String>> {
    if let Some(cmd) = from_file
        && !cmd.is_empty()
    {
        return Some(cmd);
    }
    let raw = std::env::var("MOBILE_DESK_APNS_FIELD_CMD").ok()?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with('[')
        && let Ok(parsed) = serde_json::from_str::<Vec<String>>(trimmed)
        && !parsed.is_empty()
    {
        return Some(parsed);
    }
    let parts: Vec<String> = trimmed.split_whitespace().map(str::to_owned).collect();
    if parts.is_empty() { None } else { Some(parts) }
}

fn read_ref_field(field_cmd: &[String], key_ref: &str, field: &str) -> Result<String, ApnsError> {
    let base = key_ref.trim().trim_end_matches('/');
    let target = format!("{base}/{field}");
    let mut argv = Vec::with_capacity(field_cmd.len() + 1);
    let mut replaced = false;
    for part in field_cmd {
        if part.contains("{ref}") {
            argv.push(part.replace("{ref}", &target));
            replaced = true;
        } else {
            argv.push(part.clone());
        }
    }
    if !replaced {
        argv.push(target);
    }
    Ok(run_secret_command(&argv)?.trim().to_owned())
}

impl ApnsConfig {
    pub fn from_json_file(path: &Path) -> Result<Self, ApnsError> {
        let raw = std::fs::read_to_string(path)
            .map_err(|_| ApnsError::InvalidConfig("could not read APNs config file".to_owned()))?;
        let parsed: ApnsConfigFile = serde_json::from_str(&raw)
            .map_err(|_| ApnsError::InvalidConfig("invalid APNs config JSON".to_owned()))?;

        if let Some(cmd) = parsed.config_command {
            let out = run_secret_command(&cmd)?;
            let loaded: ApnsCommandJsonOutput = serde_json::from_str(out.trim())
                .map_err(|_| ApnsError::InvalidConfig("invalid APNs command JSON".to_owned()))?;
            let environment = ApnsEnvironment::parse(&loaded.environment).ok_or_else(|| {
                ApnsError::InvalidConfig("environment must be sandbox or production".to_owned())
            })?;
            return Ok(Self {
                key_source: ApnsKeySource::PemMemory(loaded.credential),
                key_id: loaded.key_id,
                team_id: loaded.team_id,
                bundle_id: loaded
                    .bundle_id
                    .or(parsed.bundle_id)
                    .filter(|b| !b.trim().is_empty()),
                environment,
                base_url: None,
            });
        }

        let field_cmd = resolve_field_command(parsed.field_command);
        let key_ref = parsed
            .key_ref
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let key_source = if let Some(cmd) = parsed.key_command {
            let pem = run_secret_command(&cmd)?;
            ApnsKeySource::PemMemory(pem)
        } else if let Some(raw_path) = parsed
            .key_path
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let key_path_raw = PathBuf::from(raw_path);
            let key_path = if key_path_raw.is_absolute() {
                key_path_raw
            } else if let Some(parent) = path.parent() {
                parent.join(key_path_raw)
            } else {
                key_path_raw
            };
            ApnsKeySource::File(key_path)
        } else if let (Some(ref_base), Some(cmd)) = (key_ref, field_cmd.as_deref()) {
            let pem = read_ref_field(cmd, ref_base, "credential")?;
            ApnsKeySource::PemMemory(pem)
        } else {
            return Err(ApnsError::InvalidConfig(
                "missing key_path, key_command, config_command, or key_ref with field_command"
                    .to_owned(),
            ));
        };

        let key_id = match parsed.key_id.filter(|v| !v.trim().is_empty()) {
            Some(v) => v,
            None => match (key_ref, field_cmd.as_deref()) {
                (Some(ref_base), Some(cmd)) => read_ref_field(cmd, ref_base, "key_id")?,
                _ => return Err(ApnsError::InvalidConfig("missing key_id".to_owned())),
            },
        };
        let team_id = match parsed.team_id.filter(|v| !v.trim().is_empty()) {
            Some(v) => v,
            None => match (key_ref, field_cmd.as_deref()) {
                (Some(ref_base), Some(cmd)) => read_ref_field(cmd, ref_base, "team_id")?,
                _ => return Err(ApnsError::InvalidConfig("missing team_id".to_owned())),
            },
        };
        let env_raw = match parsed.environment.filter(|v| !v.trim().is_empty()) {
            Some(v) => v,
            None => match (key_ref, field_cmd.as_deref()) {
                (Some(ref_base), Some(cmd)) => read_ref_field(cmd, ref_base, "environment")?,
                _ => return Err(ApnsError::InvalidConfig("missing environment".to_owned())),
            },
        };
        let environment = ApnsEnvironment::parse(&env_raw).ok_or_else(|| {
            ApnsError::InvalidConfig("environment must be sandbox or production".to_owned())
        })?;
        Ok(Self {
            key_source,
            key_id,
            team_id,
            bundle_id: parsed.bundle_id.filter(|b| !b.trim().is_empty()),
            environment,
            base_url: None,
        })
    }
}

impl fmt::Debug for ApnsConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ApnsConfig")
            .field("key_source", &"<redacted>")
            .field("key_id", &"<redacted>")
            .field("team_id", &"<redacted>")
            .field("bundle_id", &self.bundle_id)
            .field("environment", &self.environment)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApnsError {
    InvalidConfig(String),
    InvalidToken,
    EnvironmentMismatch { device: String, configured: String },
    KeyLoad(String),
    Sign(String),
    Transport(String),
    Rejected { status: u16, reason: String },
}

impl fmt::Display for ApnsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig(msg) => write!(f, "invalid APNs configuration: {msg}"),
            Self::InvalidToken => write!(f, "invalid APNs device token"),
            Self::EnvironmentMismatch { device, configured } => write!(
                f,
                "APNs environment mismatch: device={device}, configured={configured}"
            ),
            Self::KeyLoad(msg) => write!(f, "failed loading APNs key: {msg}"),
            Self::Sign(msg) => write!(f, "failed signing APNs token: {msg}"),
            Self::Transport(msg) => write!(f, "APNs transport error: {msg}"),
            Self::Rejected { status, reason } => {
                write!(f, "APNs rejected push ({status}): {reason}")
            }
        }
    }
}

impl std::error::Error for ApnsError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LiveActivityEventKind {
    Start,
    Update,
    End,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ApnsSendOutcome {
    pub ok: bool,
    pub status: u16,
    pub event: String,
    pub environment: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub apns_unique_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

fn valid_apns_id(raw: &str) -> bool {
    let trimmed = raw.trim();
    !trimmed.is_empty() && trimmed.len() <= 32 && trimmed.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn valid_hex_token(raw: &str) -> bool {
    let trimmed = raw.trim();
    (32..=512).contains(&trimmed.len())
        && trimmed.len().is_multiple_of(2)
        && trimmed.bytes().all(|b| b.is_ascii_hexdigit())
}

fn valid_bundle_id(raw: &str) -> bool {
    let trimmed = raw.trim();
    !trimmed.is_empty()
        && trimmed.len() <= 255
        && !trimmed
            .bytes()
            .any(|b| b.is_ascii_control() || b.is_ascii_whitespace() || b == b'"' || b == b'\\')
}

fn decode_pem_pkcs8(pem: &str) -> Result<Vec<u8>, ApnsError> {
    let mut b64 = String::new();
    let mut inside = false;
    for line in pem.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("-----BEGIN ") && trimmed.ends_with("-----") {
            inside = true;
            continue;
        }
        if trimmed.starts_with("-----END ") && trimmed.ends_with("-----") {
            break;
        }
        if inside && !trimmed.is_empty() {
            b64.push_str(trimmed);
        }
    }
    if b64.is_empty() {
        return Err(ApnsError::KeyLoad("missing PEM body".to_owned()));
    }
    base64::engine::general_purpose::STANDARD
        .decode(b64.as_bytes())
        .map_err(|e| ApnsError::KeyLoad(format!("invalid PEM base64: {e}")))
}

fn load_key_pair(source: &ApnsKeySource) -> Result<EcdsaKeyPair, ApnsError> {
    let pem = match source {
        ApnsKeySource::File(path) => std::fs::read_to_string(path)
            .map_err(|e| ApnsError::KeyLoad(format!("could not read key file: {e}")))?,
        ApnsKeySource::PemMemory(raw) => raw.clone(),
    };
    let der = decode_pem_pkcs8(&pem)?;
    let rng = SystemRandom::new();
    EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &rng)
        .map_err(|_| ApnsError::KeyLoad("invalid PKCS#8 P-256 key".to_owned()))
}

pub fn sign_apns_jwt(
    key_pair: &EcdsaKeyPair,
    key_id: &str,
    team_id: &str,
    issued_at: u64,
) -> Result<String, ApnsError> {
    if !valid_apns_id(key_id) || !valid_apns_id(team_id) {
        return Err(ApnsError::InvalidConfig(
            "key_id and team_id must be alphanumeric".to_owned(),
        ));
    }
    let header = json!({ "alg": "ES256", "kid": key_id.trim() });
    let claims = json!({ "iss": team_id.trim(), "iat": issued_at });
    let encoded_header = URL_SAFE_NO_PAD
        .encode(serde_json::to_vec(&header).map_err(|e| ApnsError::Sign(e.to_string()))?);
    let encoded_claims = URL_SAFE_NO_PAD
        .encode(serde_json::to_vec(&claims).map_err(|e| ApnsError::Sign(e.to_string()))?);
    let signing_input = format!("{encoded_header}.{encoded_claims}");
    let rng = SystemRandom::new();
    let sig = key_pair
        .sign(&rng, signing_input.as_bytes())
        .map_err(|_| ApnsError::Sign("ECDSA signing failed".to_owned()))?;
    let encoded_sig = URL_SAFE_NO_PAD.encode(sig.as_ref());
    Ok(format!("{signing_input}.{encoded_sig}"))
}

pub const APNS_AGENT_TITLE_LOC_KEY: &str = "goalAgentTitle";

pub fn build_live_activity_payload(
    event: LiveActivityEventKind,
    goal: &str,
    title: &str,
    timestamp: u64,
) -> Value {
    match event {
        LiveActivityEventKind::Start => {
            let alert = if title == APNS_AGENT_TITLE_LOC_KEY {
                json!({
                    "title": {"loc-key": title},
                    "body": goal,
                })
            } else {
                json!({
                    "title": title,
                    "body": goal,
                })
            };
            json!({
                "aps": {
                    "timestamp": timestamp,
                    "event": "start",
                    "input-push-token": 1,
                    "stale-date": timestamp.saturating_add(APNS_STALE_AFTER_SECS),
                    "attributes-type": "ControlActivityAttributes",
                    "attributes": {
                        "title": title,
                        "showBefore": timestamp.saturating_add(APNS_SHOW_WITHIN_SECS),
                    },
                    "content-state": {
                        "active": true,
                        "goalText": goal,
                        "compactGoal": goal,
                        "source": "homeAgent",
                    },
                    "alert": alert
                }
            })
        }
        LiveActivityEventKind::Update => json!({
            "aps": {
                "timestamp": timestamp,
                "event": "update",
                "stale-date": timestamp.saturating_add(APNS_STALE_AFTER_SECS),
                "content-state": {
                    "active": true,
                    "goalText": goal,
                    "compactGoal": goal,
                    "source": "homeAgent",
                }
            }
        }),
        LiveActivityEventKind::End => json!({
            "aps": {
                "timestamp": timestamp,
                "event": "end",
                "dismissal-date": timestamp,
                "content-state": {
                    "active": false,
                    "goalText": goal,
                    "compactGoal": goal,
                    "source": "homeAgent",
                }
            }
        }),
    }
}

fn curl_escape_quoted(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            other => out.push(other),
        }
    }
    out
}

pub struct ApnsClient {
    config: ApnsConfig,
    key_pair: EcdsaKeyPair,
    jwt_cache: Mutex<Option<(u64, String)>>,
}

impl ApnsClient {
    pub fn new(config: ApnsConfig) -> Result<Self, ApnsError> {
        if !valid_apns_id(&config.key_id) || !valid_apns_id(&config.team_id) {
            return Err(ApnsError::InvalidConfig(
                "APNs key ID and team ID must be alphanumeric".to_owned(),
            ));
        }
        if let Some(ref bundle) = config.bundle_id
            && !valid_bundle_id(bundle)
        {
            return Err(ApnsError::InvalidConfig("invalid bundle_id".to_owned()));
        }
        let key_pair = load_key_pair(&config.key_source)?;
        Ok(Self {
            config,
            key_pair,
            jwt_cache: Mutex::new(None),
        })
    }

    async fn bearer_jwt(&self, now: u64) -> Result<String, ApnsError> {
        let mut cache = self.jwt_cache.lock().await;
        if let Some((iat, ref token)) = *cache
            && now.saturating_sub(iat) < 2400
        {
            return Ok(token.clone());
        }
        let fresh = sign_apns_jwt(
            &self.key_pair,
            &self.config.key_id,
            &self.config.team_id,
            now,
        )?;
        *cache = Some((now, fresh.clone()));
        Ok(fresh)
    }

    pub fn environment(&self) -> ApnsEnvironment {
        self.config.environment
    }

    pub fn verify_device_environment(&self, device_env: &str) -> Result<(), ApnsError> {
        let parsed =
            ApnsEnvironment::parse(device_env).ok_or_else(|| ApnsError::EnvironmentMismatch {
                device: device_env.to_owned(),
                configured: self.config.environment.as_str().to_owned(),
            })?;
        if parsed != self.config.environment {
            return Err(ApnsError::EnvironmentMismatch {
                device: parsed.as_str().to_owned(),
                configured: self.config.environment.as_str().to_owned(),
            });
        }
        Ok(())
    }

    pub async fn send_live_activity(
        &self,
        device_token: &str,
        bundle_id: &str,
        event: LiveActivityEventKind,
        goal: &str,
        title: &str,
    ) -> Result<ApnsSendOutcome, ApnsError> {
        let token = device_token.trim();
        if !valid_hex_token(token) {
            return Err(ApnsError::InvalidToken);
        }
        let effective_bundle = self
            .config
            .bundle_id
            .as_deref()
            .filter(|b| !b.trim().is_empty())
            .unwrap_or(bundle_id)
            .trim();
        if !valid_bundle_id(effective_bundle) {
            return Err(ApnsError::InvalidConfig("missing bundle_id".to_owned()));
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let jwt = self.bearer_jwt(now).await?;
        let payload = build_live_activity_payload(event, goal, title, now);
        let body = serde_json::to_string(&payload)
            .map_err(|e| ApnsError::Transport(format!("failed serializing payload: {e}")))?;

        let base = self
            .config
            .base_url
            .as_deref()
            .unwrap_or_else(|| self.config.environment.base_url())
            .trim_end_matches('/');
        let url = format!("{base}/3/device/{token}");
        let topic = format!("{effective_bundle}.push-type.liveactivity");
        let priority = match event {
            LiveActivityEventKind::Start
            | LiveActivityEventKind::Update
            | LiveActivityEventKind::End => "10",
        };
        let curl_cfg = format!(
            "url = \"{}\"\nrequest = \"POST\"\nheader = \"authorization: bearer {}\"\nheader = \"apns-push-type: liveactivity\"\nheader = \"apns-topic: {}\"\nheader = \"apns-priority: {}\"\nheader = \"content-type: application/json\"\ndata-raw = \"{}\"\n",
            curl_escape_quoted(&url),
            curl_escape_quoted(&jwt),
            curl_escape_quoted(&topic),
            priority,
            curl_escape_quoted(&body),
        );

        let mut cmd = Command::new("/usr/bin/curl");
        cmd.arg("-q");
        if base.starts_with("https://") {
            cmd.arg("--http2");
        }
        cmd.args([
            "--include",
            "--silent",
            "--show-error",
            "--max-time",
            &APNS_REQUEST_TIMEOUT_SECS.to_string(),
            "--write-out",
            "\n%{http_code}",
            "--config",
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

        let mut child = cmd
            .spawn()
            .map_err(|e| ApnsError::Transport(format!("failed spawning curl: {e}")))?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(curl_cfg.as_bytes())
                .await
                .map_err(|e| ApnsError::Transport(format!("failed writing curl config: {e}")))?;
            stdin
                .shutdown()
                .await
                .map_err(|e| ApnsError::Transport(format!("failed closing curl stdin: {e}")))?;
        }
        let output = child
            .wait_with_output()
            .await
            .map_err(|e| ApnsError::Transport(format!("curl failed: {e}")))?;
        if !output.status.success() {
            return Err(ApnsError::Transport("APNs HTTP request failed".to_owned()));
        }
        let stdout = String::from_utf8_lossy(&output.stdout);
        let (raw_http, code_str) = stdout
            .rsplit_once('\n')
            .ok_or_else(|| ApnsError::Transport("missing APNs status line".to_owned()))?;
        let status: u16 = code_str
            .trim()
            .parse()
            .map_err(|_| ApnsError::Transport("invalid APNs HTTP status".to_owned()))?;
        let (headers_part, resp_body) = if let Some((h, b)) = raw_http.rsplit_once("\r\n\r\n") {
            (h, b)
        } else if let Some((h, b)) = raw_http.rsplit_once("\n\n") {
            (h, b)
        } else {
            ("", raw_http)
        };
        let apns_unique_id = headers_part.lines().find_map(|line| {
            let (k, v) = line.split_once(':')?;
            if k.trim().eq_ignore_ascii_case("apns-unique-id") {
                let id = v.trim();
                (!id.is_empty()).then(|| id.to_owned())
            } else {
                None
            }
        });
        let event_name = match event {
            LiveActivityEventKind::Start => "start",
            LiveActivityEventKind::Update => "update",
            LiveActivityEventKind::End => "end",
        };
        if status == 200 {
            return Ok(ApnsSendOutcome {
                ok: true,
                status,
                event: event_name.to_owned(),
                environment: self.config.environment.as_str().to_owned(),
                apns_unique_id,
                reason: None,
            });
        }
        let reason = serde_json::from_str::<Value>(resp_body.trim())
            .ok()
            .and_then(|v| v.get("reason").and_then(Value::as_str).map(str::to_owned))
            .unwrap_or_else(|| format!("http_{status}"));
        Err(ApnsError::Rejected { status, reason })
    }
}

pub fn token_hash_hex(token: &str) -> String {
    let digest = ring::digest::digest(&ring::digest::SHA256, token.trim().as_bytes());
    let mut hex = String::with_capacity(64);
    for b in digest.as_ref() {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{ECDSA_P256_SHA256_FIXED, KeyPair, UnparsedPublicKey};
    use std::sync::Arc;
    use tempfile::NamedTempFile;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

    fn write_ephemeral_p8() -> (NamedTempFile, Vec<u8>) {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng)
            .unwrap();
        let pub_bytes = pair.public_key().as_ref().to_vec();
        let b64 = base64::engine::general_purpose::STANDARD.encode(pkcs8.as_ref());
        let pem = format!(
            "{}\n{}\n{}\n",
            concat!("-----BEGIN ", "PRIVATE KEY-----"),
            b64,
            concat!("-----END ", "PRIVATE KEY-----"),
        );
        let mut tmp = NamedTempFile::new().unwrap();
        std::io::Write::write_all(&mut tmp, pem.as_bytes()).unwrap();
        (tmp, pub_bytes)
    }

    #[tokio::test]
    async fn fake_apns_server_receives_signed_start_update_and_end() {
        let (key_file, pub_bytes) = write_ephemeral_p8();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let captured = Arc::new(Mutex::new(Vec::<(String, String, Value)>::new()));
        let captured_srv = captured.clone();
        let pub_srv = pub_bytes.clone();
        let server = tokio::spawn(async move {
            for _ in 0..3 {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let n = sock.read(&mut buf).await.unwrap();
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..n]);
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        let head = std::str::from_utf8(&raw[..pos]).unwrap();
                        let cl = head
                            .lines()
                            .find_map(|l| {
                                let (k, v) = l.split_once(':')?;
                                k.eq_ignore_ascii_case("content-length")
                                    .then(|| v.trim().parse::<usize>().ok())
                                    .flatten()
                            })
                            .unwrap_or(0);
                        if raw.len() >= pos + 4 + cl {
                            break;
                        }
                    }
                }
                let text = String::from_utf8(raw).unwrap();
                let (head, body) = text.split_once("\r\n\r\n").unwrap();
                let req_line = head.lines().next().unwrap().to_owned();
                let mut auth_hdr = String::new();
                let mut push_type = String::new();
                let mut topic = String::new();
                for line in head.lines().skip(1) {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.eq_ignore_ascii_case("authorization") {
                            auth_hdr = v.trim().to_owned();
                        } else if k.eq_ignore_ascii_case("apns-push-type") {
                            push_type = v.trim().to_owned();
                        } else if k.eq_ignore_ascii_case("apns-topic") {
                            topic = v.trim().to_owned();
                        }
                    }
                }
                assert_eq!(push_type, "liveactivity");
                assert_eq!(topic, "org.example.mobiledesk.push-type.liveactivity");
                let jwt = auth_hdr.strip_prefix("bearer ").unwrap();
                let parts: Vec<&str> = jwt.split('.').collect();
                assert_eq!(parts.len(), 3);
                let signing_input = format!("{}.{}", parts[0], parts[1]);
                let sig = URL_SAFE_NO_PAD.decode(parts[2]).unwrap();
                UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, &pub_srv)
                    .verify(signing_input.as_bytes(), &sig)
                    .expect("valid ES256 APNs JWT signature");
                let json_body: Value = serde_json::from_str(body.trim()).unwrap();
                captured_srv.lock().await.push((req_line, topic, json_body));
                sock.write_all(
                    b"HTTP/1.1 200 OK\r\napns-unique-id: test-unique-id-123\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .await
                .unwrap();
            }
        });

        let mut cfg_file = NamedTempFile::new().unwrap();
        let cfg_json = json!({
            "key_path": key_file.path().file_name().unwrap().to_string_lossy(),
            "key_id": "KEY1234567",
            "team_id": "TEAM123456",
            "environment": "sandbox",
        });
        std::io::Write::write_all(&mut cfg_file, cfg_json.to_string().as_bytes()).unwrap();
        let mut config = ApnsConfig::from_json_file(cfg_file.path()).unwrap();
        assert_eq!(config.environment, ApnsEnvironment::Sandbox);
        assert!(matches!(config.key_source, ApnsKeySource::File(ref p) if p == key_file.path()));
        config.base_url = Some(format!("http://{addr}"));
        assert!(!format!("{config:?}").contains("KEY1234567"));
        assert!(!format!("{config:?}").contains("TEAM123456"));

        let mut cmd_cfg_file = NamedTempFile::new().unwrap();
        let cmd_cfg_json = json!({
            "key_command": ["/bin/cat", key_file.path().to_string_lossy()],
            "key_id": "KEY1234567",
            "team_id": "TEAM123456",
            "environment": "sandbox",
        });
        std::io::Write::write_all(&mut cmd_cfg_file, cmd_cfg_json.to_string().as_bytes()).unwrap();
        let cmd_cfg = ApnsConfig::from_json_file(cmd_cfg_file.path()).unwrap();
        assert!(matches!(cmd_cfg.key_source, ApnsKeySource::PemMemory(_)));
        assert!(ApnsClient::new(cmd_cfg).is_ok());

        let client = ApnsClient::new(config).unwrap();
        assert!(client.verify_device_environment("sandbox").is_ok());
        assert!(matches!(
            client.verify_device_environment("production"),
            Err(ApnsError::EnvironmentMismatch { .. })
        ));

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let r1 = client
            .send_live_activity(
                &start_tok,
                "org.example.mobiledesk",
                LiveActivityEventKind::Start,
                "Check weather",
                "집 에이전트",
            )
            .await
            .unwrap();
        assert!(r1.ok && r1.event == "start" && r1.environment == "sandbox");
        assert_eq!(r1.apns_unique_id.as_deref(), Some("test-unique-id-123"));

        let r2 = client
            .send_live_activity(
                &act_tok,
                "org.example.mobiledesk",
                LiveActivityEventKind::Update,
                "Read forecast",
                "집 에이전트",
            )
            .await
            .unwrap();
        assert!(r2.ok && r2.event == "update");

        let r3 = client
            .send_live_activity(
                &act_tok,
                "org.example.mobiledesk",
                LiveActivityEventKind::End,
                "완료",
                "집 에이전트",
            )
            .await
            .unwrap();
        assert!(r3.ok && r3.event == "end");

        server.await.unwrap();
        let seen = captured.lock().await;
        assert_eq!(seen.len(), 3);
        assert!(seen[0].0.contains(&format!("/3/device/{start_tok}")));
        assert_eq!(seen[0].2["aps"]["event"], "start");
        assert_eq!(seen[0].2["aps"]["input-push-token"], 1);
        assert_eq!(
            seen[0].2["aps"]["attributes-type"],
            "ControlActivityAttributes"
        );
        let sent_at = seen[0].2["aps"]["timestamp"].as_u64().unwrap();
        assert_eq!(
            seen[0].2["aps"]["attributes"]["showBefore"].as_u64(),
            Some(sent_at + 120)
        );
        assert_eq!(seen[0].2["aps"]["content-state"]["source"], "homeAgent");
        assert_eq!(seen[0].2["aps"]["alert"]["title"], "집 에이전트");
        assert_eq!(seen[0].2["aps"]["alert"]["body"], "Check weather");
        assert!(
            seen[0].2["aps"]["stale-date"].as_u64().unwrap()
                > seen[0].2["aps"]["timestamp"].as_u64().unwrap()
        );
        assert!(seen[1].0.contains(&format!("/3/device/{act_tok}")));
        assert_eq!(seen[1].2["aps"]["event"], "update");
        assert_eq!(
            seen[1].2["aps"]["content-state"]["goalText"],
            "Read forecast"
        );
        assert!(
            seen[1].2["aps"]["stale-date"].as_u64().unwrap()
                > seen[1].2["aps"]["timestamp"].as_u64().unwrap()
        );
        assert_eq!(seen[2].2["aps"]["event"], "end");
        assert_eq!(seen[2].2["aps"]["content-state"]["active"], false);

        let localized_start = build_live_activity_payload(
            LiveActivityEventKind::Start,
            "Check weather",
            APNS_AGENT_TITLE_LOC_KEY,
            1_700_000_000,
        );
        assert_eq!(
            localized_start["aps"]["alert"],
            json!({"title": {"loc-key": APNS_AGENT_TITLE_LOC_KEY}, "body": "Check weather"})
        );
        let localized_end = build_live_activity_payload(
            LiveActivityEventKind::End,
            "",
            APNS_AGENT_TITLE_LOC_KEY,
            1_700_000_001,
        );
        assert_eq!(localized_end["aps"]["content-state"]["active"], false);
        assert_eq!(localized_end["aps"]["content-state"]["goalText"], "");
    }
}
