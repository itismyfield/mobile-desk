use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AgentChannelInfo {
    pub id: String,
    pub name: String,
    pub provider: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AgentInfo {
    pub id: String,
    pub name: String,
    pub name_ko: Option<String>,
    pub avatar_emoji: Option<String>,
    pub peer_keywords: Vec<String>,
    #[serde(default)]
    pub channels: Vec<AgentChannelInfo>,
    #[serde(skip)]
    pub prompt_file: Option<PathBuf>,
}

impl AgentInfo {
    pub fn display_name(&self) -> &str {
        self.name_ko
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&self.name)
    }

    pub fn base_channel_provider(&self, channel_id: &str) -> Option<&str> {
        let trimmed = channel_id.trim();
        self.channels
            .iter()
            .find(|ch| ch.id == trimmed)
            .map(|ch| ch.provider.as_str())
    }
}

#[derive(Debug, Clone, Default)]
pub struct AgentCatalog {
    agents: BTreeMap<String, AgentInfo>,
    owner_discord_user_id: Option<String>,
}

#[derive(Deserialize)]
struct RawAdkConfig {
    #[serde(default)]
    agents: Vec<RawAgent>,
    #[serde(default)]
    discord: Option<RawDiscordConfig>,
}

#[derive(Deserialize)]
struct RawDiscordConfig {
    #[serde(default)]
    owner_id: Option<StringOrU64>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum StringOrU64 {
    U64(u64),
    String(String),
}

impl StringOrU64 {
    fn into_nonempty_string(self) -> Option<String> {
        match self {
            Self::U64(0) => None,
            Self::U64(n) => Some(n.to_string()),
            Self::String(s) => {
                let trimmed = s.trim();
                if trimmed.is_empty() {
                    None
                } else {
                    Some(trimmed.to_owned())
                }
            }
        }
    }
}

#[derive(Deserialize)]
struct RawAgent {
    id: String,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    name_ko: Option<String>,
    #[serde(default)]
    avatar_emoji: Option<String>,
    #[serde(default)]
    peer_keywords: Vec<String>,
    #[serde(default)]
    prompt_file: Option<String>,
    #[serde(default)]
    channels: Option<BTreeMap<String, RawChannelEntry>>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RawChannelEntry {
    Map(RawChannelConfig),
    String(String),
    Other(#[allow(dead_code)] serde_yaml::Value),
}

#[derive(Deserialize)]
struct RawChannelConfig {
    #[serde(default)]
    id: Option<StringOrU64>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    prompt_file: Option<String>,
}

fn provider_sort_rank(provider: &str) -> u8 {
    match provider {
        "claude" => 0,
        "codex" => 1,
        "antigravity" => 2,
        _ => 3,
    }
}

fn parse_agent_channels(raw: Option<&BTreeMap<String, RawChannelEntry>>) -> Vec<AgentChannelInfo> {
    let Some(map) = raw else {
        return Vec::new();
    };
    let mut channels = Vec::new();
    for (key, entry) in map {
        let provider_key = key.trim();
        if provider_key.is_empty() {
            continue;
        }
        match entry {
            RawChannelEntry::Map(cfg) => {
                let id = match &cfg.id {
                    Some(StringOrU64::U64(0)) | None => continue,
                    Some(StringOrU64::U64(n)) => n.to_string(),
                    Some(StringOrU64::String(s)) => {
                        let trimmed = s.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        trimmed.to_owned()
                    }
                };
                let provider = cfg
                    .provider
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(provider_key)
                    .to_owned();
                let name = cfg
                    .name
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&id)
                    .to_owned();
                channels.push(AgentChannelInfo { id, name, provider });
            }
            RawChannelEntry::String(s) => {
                let trimmed = s.trim();
                if trimmed.is_empty() {
                    continue;
                }
                channels.push(AgentChannelInfo {
                    id: trimmed.to_owned(),
                    name: trimmed.to_owned(),
                    provider: provider_key.to_owned(),
                });
            }
            RawChannelEntry::Other(_) => {}
        }
    }
    channels.sort_by(|a, b| {
        provider_sort_rank(&a.provider)
            .cmp(&provider_sort_rank(&b.provider))
            .then_with(|| a.provider.cmp(&b.provider))
            .then_with(|| a.id.cmp(&b.id))
    });
    channels
}

pub fn expand_tilde(raw: &str, base_dir: Option<&Path>) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/")
        && let Ok(home) = std::env::var("HOME")
    {
        return PathBuf::from(home).join(rest);
    }
    let path = PathBuf::from(raw);
    if path.is_relative()
        && let Some(base) = base_dir
    {
        return base.join(path);
    }
    path
}

impl AgentCatalog {
    pub fn from_agents(list: Vec<AgentInfo>) -> Self {
        let mut agents = BTreeMap::new();
        for item in list {
            agents.insert(item.id.clone(), item);
        }
        Self {
            agents,
            owner_discord_user_id: None,
        }
    }

    pub fn load_yaml(path: &Path) -> Result<Self, String> {
        let raw = fs::read_to_string(path)
            .map_err(|err| format!("failed to read adk config {}: {err}", path.display()))?;
        let parsed: RawAdkConfig = serde_yaml::from_str(&raw)
            .map_err(|err| format!("failed to parse adk config {}: {err}", path.display()))?;
        let owner_discord_user_id = parsed
            .discord
            .and_then(|d| d.owner_id)
            .and_then(StringOrU64::into_nonempty_string);
        let base_dir = path.parent();
        let mut agents = BTreeMap::new();
        for entry in parsed.agents {
            let channels = parse_agent_channels(entry.channels.as_ref());
            let channel_prompt = entry
                .channels
                .as_ref()
                .and_then(|c| c.get("claude"))
                .and_then(|ch| match ch {
                    RawChannelEntry::Map(cfg) => cfg.prompt_file.clone(),
                    RawChannelEntry::String(_) | RawChannelEntry::Other(_) => None,
                });
            let prompt_path = channel_prompt
                .or(entry.prompt_file)
                .map(|p| expand_tilde(&p, base_dir))
                .or_else(|| {
                    base_dir
                        .map(|dir| dir.join("agents").join(format!("{}.prompt.md", entry.id)))
                        .filter(|p| p.is_file())
                });
            let name = entry.name.unwrap_or_else(|| entry.id.clone());
            agents.insert(
                entry.id.clone(),
                AgentInfo {
                    id: entry.id,
                    name,
                    name_ko: entry.name_ko,
                    avatar_emoji: entry.avatar_emoji,
                    peer_keywords: entry.peer_keywords,
                    channels,
                    prompt_file: prompt_path,
                },
            );
        }
        Ok(Self {
            agents,
            owner_discord_user_id,
        })
    }

    pub fn owner_discord_user_id(&self) -> Option<&str> {
        self.owner_discord_user_id.as_deref()
    }

    pub fn known_ids(&self) -> Vec<String> {
        self.agents.keys().cloned().collect()
    }

    pub fn get(&self, id: &str) -> Option<&AgentInfo> {
        self.agents.get(id)
    }

    pub fn all(&self) -> Vec<&AgentInfo> {
        self.agents.values().collect()
    }

    pub fn read_prompt(&self, agent_id: &str) -> String {
        let Some(info) = self.agents.get(agent_id) else {
            return String::new();
        };
        let Some(path) = &info.prompt_file else {
            return String::new();
        };
        fs::read_to_string(path).unwrap_or_default()
    }

    pub fn peer_directory_for(&self, self_id: &str) -> String {
        let mut lines = Vec::new();
        for peer in self.agents.values() {
            if peer.id == self_id {
                continue;
            }
            let title = match &peer.name_ko {
                Some(ko) if !ko.trim().is_empty() && ko != &peer.name => {
                    format!("{} ({})", peer.name, ko)
                }
                _ => peer.name.clone(),
            };
            if peer.peer_keywords.is_empty() {
                lines.push(format!("- {}: {}", peer.id, title));
            } else {
                lines.push(format!(
                    "- {}: {} [{}]",
                    peer.id,
                    title,
                    peer.peer_keywords.join(", ")
                ));
            }
        }
        lines.join("\n")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SteeringMode {
    #[default]
    StreamJson,
    CancelAndRestart,
}

impl SteeringMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::StreamJson => "stream_json",
            Self::CancelAndRestart => "cancel_restart",
        }
    }
}

#[derive(Debug, Clone)]
pub struct BridgeConfig {
    pub device_bind: SocketAddr,
    pub owner_bind: SocketAddr,
    pub public_origin: String,
    pub state_dir: PathBuf,
    pub control_ctl: String,
    pub screenshot_cmd: Option<String>,
    pub claude_bin: String,
    pub mcp_config: Option<PathBuf>,
    pub agentdesk_bin: String,
    pub adk_base_url: String,
    pub device_status_base_url: Option<String>,
    pub adk_token: Option<String>,
    pub owner_discord_user_id: Option<String>,
    pub owner_session_file: Option<PathBuf>,
    pub mirror_discord: bool,
    pub mirror_sender_label: String,
    pub file_watch_script_ref: Option<String>,
    pub default_model: String,
    pub default_effort: String,
    pub escalate_model: String,
    pub escalate_effort: String,
    pub steering_mode: SteeringMode,
    pub interim_delay_ms: u64,
    pub call_idle_timeout_ms: u64,
    pub grant_ttl_secs: i64,
    pub pairing_ttl_secs: i64,
    pub pairing_rate_limit_per_key: usize,
    pub pairing_rate_limit_global: usize,
    pub notify_phone_thumbprint: Option<String>,
    pub notify_phone_addr: Option<String>,
    pub notify_phone_token: Option<String>,
    pub notify_poll_secs: u64,
}

impl BridgeConfig {
    pub fn default_state_dir() -> PathBuf {
        std::env::var("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(".local/state/mobile-call-bridge")
    }

    pub fn default_adk_config() -> PathBuf {
        std::env::var("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(".adk/release/config/agentdesk.yaml")
    }

    pub fn default_adk_base_url() -> String {
        "http://127.0.0.1:8791".to_owned()
    }

    pub fn default_mirror_sender_label() -> String {
        "폰".to_owned()
    }

    pub fn default_call_idle_timeout_ms() -> u64 {
        3_600_000
    }
}

#[cfg(test)]
pub(crate) mod fixtures {
    use super::*;

    pub(crate) fn test_config(
        tmp: &tempfile::TempDir,
        adk_url: String,
        phone_addr: String,
    ) -> BridgeConfig {
        BridgeConfig {
            device_bind: "127.0.0.1:0".parse().unwrap(),
            owner_bind: "127.0.0.1:0".parse().unwrap(),
            public_origin: "https://localhost:8446".to_owned(),
            state_dir: tmp.path().to_path_buf(),
            control_ctl: "control-ctl".to_owned(),
            screenshot_cmd: None,
            claude_bin: "claude".to_owned(),
            mcp_config: None,
            agentdesk_bin: "agentdesk".to_owned(),
            adk_base_url: adk_url,
            device_status_base_url: None,
            adk_token: None,
            file_watch_script_ref: None,
            owner_discord_user_id: None,
            owner_session_file: Some(tmp.path().join("cookie")),
            mirror_discord: false,
            mirror_sender_label: "폰".to_owned(),
            default_model: "claude-sonnet-5-6".to_owned(),
            default_effort: "low".to_owned(),
            escalate_model: "claude-opus-5-6".to_owned(),
            escalate_effort: "high".to_owned(),
            steering_mode: crate::bridge::config::SteeringMode::StreamJson,
            interim_delay_ms: 2500,
            call_idle_timeout_ms: BridgeConfig::default_call_idle_timeout_ms(),
            grant_ttl_secs: 3600,
            pairing_ttl_secs: 300,
            pairing_rate_limit_per_key: 5,
            pairing_rate_limit_global: 60,
            notify_phone_thumbprint: None,
            notify_phone_addr: Some(phone_addr),
            notify_phone_token: Some("test-token".to_owned()),
            notify_poll_secs: 30,
        }
    }

    pub(crate) fn test_catalog() -> AgentCatalog {
        AgentCatalog::from_agents(vec![AgentInfo {
            id: "alpha".to_owned(),
            name: "Alpha Assistant".to_owned(),
            name_ko: Some("알파 비서".to_owned()),
            avatar_emoji: None,
            peer_keywords: Vec::new(),
            channels: Vec::new(),
            prompt_file: None,
        }])
    }
}
