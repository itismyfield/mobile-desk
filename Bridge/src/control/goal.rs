use serde::{Deserialize, Serialize};
use std::fmt;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const GOAL_IO_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_GOAL_BODY_BYTES: usize = 4096;
const MAX_GOAL_RESPONSE_BYTES: usize = 16 * 1024;
pub const MAX_GOAL_CHARS: usize = 120;
pub const MAX_GOAL_UTF8_BYTES: usize = 240;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ProxyGoalPayload {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub goal: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub clear: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ProxyGoalResponse {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub shown: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub updated: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub cleared: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suppressed: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default)]
    pub footprint: u64,
    #[serde(default)]
    pub peak_footprint: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoalError {
    Empty,
    Sensitive,
    ContainsTypedText,
    InvalidAddress(String),
    InvalidToken(String),
    Unauthorized,
    PeerNotAllowed,
    Transport(String),
    Protocol(String),
}

impl fmt::Display for GoalError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Empty => write!(f, "goal must not be empty"),
            Self::Sensitive => write!(
                f,
                "goal rejected: passwords, verification codes, tokens, and IDs are not allowed"
            ),
            Self::ContainsTypedText => {
                write!(
                    f,
                    "goal rejected: typed or pasted text must not appear in goal"
                )
            }
            Self::InvalidAddress(msg) => write!(f, "invalid proxy address: {msg}"),
            Self::InvalidToken(msg) => write!(f, "invalid proxy token: {msg}"),
            Self::Unauthorized => write!(f, "unauthorized"),
            Self::PeerNotAllowed => write!(f, "peer_not_allowed"),
            Self::Transport(msg) => write!(f, "proxy goal transport error: {msg}"),
            Self::Protocol(msg) => write!(f, "proxy goal protocol error: {msg}"),
        }
    }
}

impl std::error::Error for GoalError {}

fn is_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

fn contains_api_token_or_key(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    if lower.contains("-----begin ") && lower.contains("private key-----") {
        return true;
    }
    for (prefix, min_len) in [
        ("sk-", 19usize),
        (concat!("ghp", "_"), 24),
        (concat!("gho", "_"), 24),
        (concat!("github_pat", "_"), 31),
        ("akia", 20),
        ("xox", 15),
    ] {
        let mut search = lower.as_str();
        while let Some(pos) = search.find(prefix) {
            let before_ok = pos == 0 || !is_token_char(search.as_bytes()[pos - 1]);
            let rest = &search[pos..];
            let token_len = rest.bytes().take_while(|&b| is_token_char(b)).count();
            if before_ok && token_len >= min_len {
                return true;
            }
            search = &search[pos + prefix.len()..];
        }
    }
    if let Some(pos) = lower.find("bearer ") {
        let before_ok = pos == 0 || !lower.as_bytes()[pos - 1].is_ascii_alphanumeric();
        if before_ok {
            let rest = lower[pos + 7..].trim_start();
            let tok_len = rest
                .bytes()
                .take_while(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
                .count();
            if tok_len >= 16 {
                return true;
            }
        }
    }
    if let Some(pos) = text.find("eyJ") {
        let before_ok = pos == 0 || !is_token_char(text.as_bytes()[pos - 1]);
        if before_ok {
            let candidate: String = text[pos..]
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
                .collect();
            let parts: Vec<&str> = candidate.split('.').collect();
            if parts.len() == 3 && parts.iter().all(|p| p.len() >= 10) {
                return true;
            }
        }
    }
    false
}

fn contains_sensitive_keyword_value(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let en_keywords = [
        "password",
        "passwd",
        "passcode",
        "otp",
        "cvv",
        "cvc",
        "pin",
        "verification code",
        "security code",
        "secret code",
        "one-time code",
        "one time code",
        "passcode",
    ];
    for kw in en_keywords {
        let mut search = lower.as_str();
        while let Some(pos) = search.find(kw) {
            let before_ok = pos == 0 || !search.as_bytes()[pos - 1].is_ascii_alphanumeric();
            let after_idx = pos + kw.len();
            let after_ok =
                after_idx == search.len() || !search.as_bytes()[after_idx].is_ascii_alphanumeric();
            if before_ok && after_ok {
                let tail = search[after_idx..].trim_start_matches(|c: char| {
                    c.is_whitespace() || matches!(c, ':' | '=' | '-' | '\'' | '"')
                });
                let tail = tail
                    .strip_prefix("is")
                    .or_else(|| tail.strip_prefix("was"))
                    .or_else(|| tail.strip_prefix("code"))
                    .or_else(|| tail.strip_prefix("number"))
                    .unwrap_or(tail)
                    .trim_start_matches(|c: char| {
                        c.is_whitespace() || matches!(c, ':' | '=' | '-' | '\'' | '"')
                    });
                let val: String = tail
                    .chars()
                    .take_while(|c| !c.is_whitespace() && !matches!(c, '\'' | '"'))
                    .collect();
                if val.len() >= 3
                    && (val.chars().any(|c| c.is_ascii_digit())
                        || matches!(kw, "password" | "passwd" | "passcode"))
                {
                    return true;
                }
            }
            search = &search[after_idx..];
        }
    }

    let ko_keywords = [
        "비밀번호",
        "비밀 번호",
        "패스워드",
        "비번",
        "암호",
        "인증번호",
        "인증 번호",
        "인증코드",
        "인증 코드",
        "보안코드",
        "보안 코드",
        "보안번호",
        "보안 번호",
        "핀번호",
        "핀 번호",
    ];
    for kw in ko_keywords {
        if let Some(pos) = text.find(kw) {
            let tail = text[pos + kw.len()..].trim_start();
            let tail = tail
                .strip_prefix('은')
                .or_else(|| tail.strip_prefix('는'))
                .or_else(|| tail.strip_prefix('이'))
                .or_else(|| tail.strip_prefix('가'))
                .or_else(|| tail.strip_prefix('을'))
                .or_else(|| tail.strip_prefix('를'))
                .unwrap_or(tail)
                .trim_start_matches(|c: char| {
                    c.is_whitespace() || matches!(c, ':' | '=' | '-' | '\'' | '"')
                });
            let val: String = tail
                .chars()
                .take_while(|c| c.is_ascii_graphic() && !matches!(c, '\'' | '"'))
                .collect();
            if val.len() >= 3 {
                return true;
            }
            let head = text[..pos].trim_end();
            let head = head
                .strip_suffix('이')
                .or_else(|| head.strip_suffix('가'))
                .unwrap_or(head)
                .trim_end();
            let rev_digits: String = head
                .chars()
                .rev()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if (4..=8).contains(&rev_digits.len()) {
                return true;
            }
        }
    }
    false
}

fn has_valid_korean_rrn(text: &str) -> bool {
    let bytes = text.as_bytes();
    for i in 0..bytes.len() {
        if i > 0 && bytes[i - 1].is_ascii_digit() {
            continue;
        }
        if i + 6 > bytes.len() || !bytes[i..i + 6].iter().all(u8::is_ascii_digit) {
            continue;
        }
        let mut j = i + 6;
        if j < bytes.len() && (bytes[j] == b'-' || bytes[j] == b' ') {
            j += 1;
        }
        if j + 7 > bytes.len() || !bytes[j..j + 7].iter().all(u8::is_ascii_digit) {
            continue;
        }
        if j + 7 < bytes.len() && bytes[j + 7].is_ascii_digit() {
            continue;
        }
        let gender = bytes[j] - b'0';
        if !(1..=8).contains(&gender) {
            continue;
        }
        let yy = (bytes[i] - b'0') as u32 * 10 + (bytes[i + 1] - b'0') as u32;
        let mm = (bytes[i + 2] - b'0') as u32 * 10 + (bytes[i + 3] - b'0') as u32;
        let dd = (bytes[i + 4] - b'0') as u32 * 10 + (bytes[i + 5] - b'0') as u32;
        if !(1..=12).contains(&mm) || dd == 0 {
            continue;
        }
        let year = if matches!(gender, 3 | 4 | 7 | 8) {
            2000 + yy
        } else {
            1900 + yy
        };
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
        let max_day = match mm {
            2 => {
                if leap {
                    29
                } else {
                    28
                }
            }
            4 | 6 | 9 | 11 => 30,
            _ => 31,
        };
        if dd <= max_day {
            return true;
        }
    }
    false
}

fn passes_luhn(digits: &[u8]) -> bool {
    if !(13..=19).contains(&digits.len()) {
        return false;
    }
    let first = digits[0];
    let prefix_ok = matches!(first, 3 | 4 | 5 | 6 | 9)
        || (first == 2 && digits.len() >= 4 && {
            let p4 = digits[0] as u32 * 1000
                + digits[1] as u32 * 100
                + digits[2] as u32 * 10
                + digits[3] as u32;
            (2221..=2720).contains(&p4)
        });
    if !prefix_ok {
        return false;
    }
    let mut sum = 0u32;
    for (idx, &d) in digits.iter().rev().enumerate() {
        let mut v = d as u32;
        if idx % 2 == 1 {
            v *= 2;
            if v > 9 {
                v -= 9;
            }
        }
        sum += v;
    }
    sum.is_multiple_of(10)
}

fn has_luhn_card(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if !bytes[i].is_ascii_digit() || (i > 0 && bytes[i - 1].is_ascii_digit()) {
            i += 1;
            continue;
        }
        let mut j = i;
        let mut digits = Vec::new();
        let mut has_dash = false;
        let mut has_space = false;
        while j < bytes.len() {
            let b = bytes[j];
            if b.is_ascii_digit() {
                digits.push(b - b'0');
                j += 1;
            } else if (b == b'-' || b == b' ')
                && j + 1 < bytes.len()
                && bytes[j + 1].is_ascii_digit()
            {
                if b == b'-' {
                    has_dash = true;
                } else {
                    has_space = true;
                }
                j += 1;
            } else {
                break;
            }
        }
        if !(has_dash && has_space) && passes_luhn(&digits) {
            return true;
        }
        i = j.max(i + 1);
    }
    false
}

pub fn contains_sensitive_goal_data(text: &str) -> bool {
    let trimmed = text.trim();
    if (4..=8).contains(&trimmed.len()) && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return true;
    }
    contains_api_token_or_key(trimmed)
        || contains_sensitive_keyword_value(trimmed)
        || has_valid_korean_rrn(trimmed)
        || has_luhn_card(trimmed)
}

pub fn validate_goal(raw: &str, typed_texts: &[&str]) -> Result<String, GoalError> {
    if contains_sensitive_goal_data(raw) {
        return Err(GoalError::Sensitive);
    }
    let flattened = raw
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>();
    let clean = flattened.trim();
    if clean.is_empty() {
        return Err(GoalError::Empty);
    }
    if contains_sensitive_goal_data(clean) {
        return Err(GoalError::Sensitive);
    }
    let clean_lower = clean.to_lowercase();
    for typed in typed_texts {
        let needle = typed.split_whitespace().collect::<Vec<_>>().join(" ");
        let trimmed_needle = needle.trim();
        let needle_chars = trimmed_needle.chars().count();
        if needle_chars >= 2 && clean_lower.contains(&trimmed_needle.to_lowercase()) {
            return Err(GoalError::ContainsTypedText);
        }
    }
    let mut out = String::new();
    for (chars, ch) in clean.chars().enumerate() {
        let sz = ch.len_utf8();
        if chars + 1 > MAX_GOAL_CHARS || out.len() + sz > MAX_GOAL_UTF8_BYTES {
            break;
        }
        out.push(ch);
    }
    let bounded = out.trim().to_owned();
    if bounded.is_empty() {
        return Err(GoalError::Empty);
    }
    Ok(bounded)
}

pub async fn send_proxy_goal(
    proxy_addr: &str,
    token: &str,
    payload: &ProxyGoalPayload,
) -> Result<ProxyGoalResponse, GoalError> {
    if proxy_addr.bytes().any(|b| b.is_ascii_control()) {
        return Err(GoalError::InvalidAddress(
            "address must not contain control characters".to_owned(),
        ));
    }
    let trimmed = proxy_addr.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return Err(GoalError::InvalidAddress(
            "address must not be empty or contain whitespace".to_owned(),
        ));
    }
    if token.is_empty()
        || token.len() > 1024
        || token.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
    {
        return Err(GoalError::InvalidToken(
            "token must be non-empty single-line ASCII".to_owned(),
        ));
    }
    let body_bytes = serde_json::to_vec(payload)
        .map_err(|e| GoalError::Protocol(format!("failed serializing goal payload: {e}")))?;
    if body_bytes.len() > MAX_GOAL_BODY_BYTES {
        return Err(GoalError::Protocol("goal payload too large".to_owned()));
    }

    let mut stream = tokio::time::timeout(GOAL_IO_TIMEOUT, TcpStream::connect(trimmed))
        .await
        .map_err(|_| GoalError::Transport("connection timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;

    let head = format!(
        "POST /proxy/goal HTTP/1.1\r\nHost: {trimmed}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body_bytes.len()
    );
    let mut wire = Vec::with_capacity(head.len() + body_bytes.len());
    wire.extend_from_slice(head.as_bytes());
    wire.extend_from_slice(&body_bytes);

    tokio::time::timeout(GOAL_IO_TIMEOUT, stream.write_all(&wire))
        .await
        .map_err(|_| GoalError::Transport("write timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;

    let mut raw = Vec::new();
    let mut limited = stream.take((MAX_GOAL_RESPONSE_BYTES + 1) as u64);
    tokio::time::timeout(GOAL_IO_TIMEOUT, limited.read_to_end(&mut raw))
        .await
        .map_err(|_| GoalError::Transport("read timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;
    if raw.len() > MAX_GOAL_RESPONSE_BYTES {
        return Err(GoalError::Protocol(
            "goal response exceeded size limit".to_owned(),
        ));
    }
    parse_goal_http_response(&raw)
}

fn parse_goal_http_response(raw: &[u8]) -> Result<ProxyGoalResponse, GoalError> {
    if raw.is_empty() {
        return Err(GoalError::Transport("proxy closed connection".to_owned()));
    }
    let text = std::str::from_utf8(raw)
        .map_err(|_| GoalError::Protocol("non-UTF-8 goal response".to_owned()))?;
    let (head, body) = text
        .split_once("\r\n\r\n")
        .or_else(|| text.split_once("\n\n"))
        .ok_or_else(|| GoalError::Protocol("malformed HTTP response".to_owned()))?;
    let status_line = head
        .lines()
        .next()
        .ok_or_else(|| GoalError::Protocol("missing HTTP status line".to_owned()))?;
    let status_code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| GoalError::Protocol("invalid HTTP status code".to_owned()))?;
    let trimmed_body = body.trim();
    match status_code {
        401 => Err(GoalError::Unauthorized),
        403 => Err(GoalError::PeerNotAllowed),
        200 | 400 | 409 | 500 | 503 => serde_json::from_str::<ProxyGoalResponse>(trimmed_body)
            .map_err(|e| GoalError::Protocol(format!("invalid goal JSON: {e}"))),
        other => Err(GoalError::Protocol(format!(
            "unexpected HTTP status {other}"
        ))),
    }
}

#[derive(Clone, Deserialize, PartialEq, Eq)]
pub struct ProxyActivityTokensResponse {
    #[serde(default)]
    pub environment: String,
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub push_to_start_token: String,
    #[serde(default)]
    pub activity_push_token: String,
    #[serde(default)]
    pub activity_id: String,
    #[serde(default)]
    pub call_active: bool,
    #[serde(default)]
    pub control_paused: bool,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub owner: Option<String>,
}

impl fmt::Debug for ProxyActivityTokensResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProxyActivityTokensResponse")
            .field("environment", &self.environment)
            .field("bundle_id", &self.bundle_id)
            .field("has_push_to_start", &!self.push_to_start_token.is_empty())
            .field("has_activity_token", &!self.activity_push_token.is_empty())
            .field("call_active", &self.call_active)
            .field("control_paused", &self.control_paused)
            .field("error", &self.error)
            .finish()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ProxyLinkEndRecord {
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default)]
    pub opened_at: i64,
    #[serde(default)]
    pub ended_at: i64,
    #[serde(default)]
    pub lifetime_secs: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub approximate: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct ProxyHealthResponse {
    #[serde(default)]
    pub inner_connected: bool,
    #[serde(default)]
    pub inner_uptime_secs: u64,
    #[serde(default)]
    pub reconnect_count: u64,
    #[serde(default)]
    pub client_attached: bool,
    #[serde(default)]
    pub control_paused: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attached_owner: Option<String>,
    #[serde(default)]
    pub configured: bool,
    #[serde(default)]
    pub listen_port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_error: Option<String>,
    #[serde(default)]
    pub footprint: u64,
    #[serde(default)]
    pub peak_footprint: u64,
    #[serde(default)]
    pub link_ends: Vec<ProxyLinkEndRecord>,
}

async fn fetch_proxy_get(
    proxy_addr: &str,
    token: &str,
    path: &str,
    extra_headers: &str,
) -> Result<(u16, String), GoalError> {
    let trimmed = proxy_addr.trim();
    if trimmed.is_empty()
        || trimmed
            .bytes()
            .any(|b| b.is_ascii_control() || b.is_ascii_whitespace())
    {
        return Err(GoalError::InvalidAddress(
            "invalid proxy address".to_owned(),
        ));
    }
    if token.is_empty()
        || token.len() > 1024
        || token.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
    {
        return Err(GoalError::InvalidToken(
            "token must be non-empty single-line ASCII".to_owned(),
        ));
    }
    let mut stream = tokio::time::timeout(GOAL_IO_TIMEOUT, TcpStream::connect(trimmed))
        .await
        .map_err(|_| GoalError::Transport("connection timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;
    let wire = format!(
        "GET {path} HTTP/1.1\r\nHost: {trimmed}\r\nAuthorization: Bearer {token}\r\n{extra_headers}Connection: close\r\n\r\n"
    );
    tokio::time::timeout(GOAL_IO_TIMEOUT, stream.write_all(wire.as_bytes()))
        .await
        .map_err(|_| GoalError::Transport("write timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;
    let mut raw = Vec::new();
    let mut limited = stream.take((MAX_GOAL_RESPONSE_BYTES + 1) as u64);
    tokio::time::timeout(GOAL_IO_TIMEOUT, limited.read_to_end(&mut raw))
        .await
        .map_err(|_| GoalError::Transport("read timed out".to_owned()))?
        .map_err(|e| GoalError::Transport(e.to_string()))?;
    if raw.len() > MAX_GOAL_RESPONSE_BYTES {
        return Err(GoalError::Protocol(
            "proxy response exceeded size limit".to_owned(),
        ));
    }
    if raw.is_empty() {
        return Err(GoalError::Transport("proxy closed connection".to_owned()));
    }
    let text = std::str::from_utf8(&raw)
        .map_err(|_| GoalError::Protocol("non-UTF-8 proxy response".to_owned()))?;
    let (head, body) = text
        .split_once("\r\n\r\n")
        .or_else(|| text.split_once("\n\n"))
        .ok_or_else(|| GoalError::Protocol("malformed HTTP response".to_owned()))?;
    let status_code: u16 = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|c| c.parse::<u16>().ok())
        .ok_or_else(|| GoalError::Protocol("invalid HTTP status code".to_owned()))?;
    match status_code {
        401 => Err(GoalError::Unauthorized),
        403 => Err(GoalError::PeerNotAllowed),
        code => Ok((code, body.trim().to_owned())),
    }
}

pub(crate) async fn fetch_proxy_activity_tokens(
    proxy_addr: &str,
    token: &str,
    ended_hash: &str,
) -> Result<ProxyActivityTokensResponse, GoalError> {
    let extra_headers = if ended_hash.is_empty() {
        String::new()
    } else {
        format!("X-Ended-Activity: {ended_hash}\r\n")
    };
    let (status_code, body) =
        fetch_proxy_get(proxy_addr, token, "/proxy/activity-tokens", &extra_headers).await?;
    match status_code {
        200 | 409 => serde_json::from_str::<ProxyActivityTokensResponse>(&body)
            .map_err(|e| GoalError::Protocol(format!("invalid activity tokens JSON: {e}"))),
        other => Err(GoalError::Protocol(format!(
            "unexpected HTTP status {other}"
        ))),
    }
}

pub async fn fetch_proxy_health(
    proxy_addr: &str,
    token: &str,
) -> Result<ProxyHealthResponse, GoalError> {
    let (status_code, body) = fetch_proxy_get(proxy_addr, token, "/proxy/health", "").await?;
    match status_code {
        200 => serde_json::from_str::<ProxyHealthResponse>(&body)
            .map_err(|e| GoalError::Protocol(format!("invalid health JSON: {e}"))),
        other => Err(GoalError::Protocol(format!(
            "unexpected HTTP status {other}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[test]
    fn validate_goal_rejects_sensitive_and_typed_text() {
        let synthetic_key = format!("{}{}", "sk-proj-", "1234567890abcdef123456");
        for bad in [
            "482910",
            "1234",
            "비밀번호는 abcd1234",
            "인증번호 654321",
            "password is hunter2!",
            "OTP 992811",
            synthetic_key.as_str(),
            "900101-1234567",
            "4532 0151 1283 0366",
        ] {
            assert_eq!(
                validate_goal(bad, &[]),
                Err(GoalError::Sensitive),
                "expected sensitive rejection for {bad:?}"
            );
        }
        assert_eq!(
            validate_goal("Search Seoul weather", &["Seoul weather"]),
            Err(GoalError::ContainsTypedText)
        );
        assert_eq!(
            validate_goal("1시 알람 설정", &["1"]),
            Ok("1시 알람 설정".to_owned())
        );
        assert_eq!(
            validate_goal("  Open   Weather\napp  ", &["Busan"]),
            Ok("Open Weather app".to_owned())
        );
    }

    #[tokio::test]
    async fn send_proxy_goal_handles_ok_busy_and_sensitive_responses() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let server = tokio::spawn(async move {
            let replies = [
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"shown\":true,\"footprint\":10,\"peak_footprint\":20}\n",
                "HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":false,\"error\":\"busy\",\"owner\":\"app\",\"footprint\":10,\"peak_footprint\":20}\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"cleared\":true,\"footprint\":10,\"peak_footprint\":20}\n",
            ];
            for reply in replies {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 2048];
                let n = sock.read(&mut buf).await.unwrap();
                let req = std::str::from_utf8(&buf[..n]).unwrap();
                assert!(req.starts_with("POST /proxy/goal HTTP/1.1\r\n"));
                assert!(req.contains(&format!("Authorization: Bearer {secret}\r\n")));
                sock.write_all(reply.as_bytes()).await.unwrap();
            }
        });

        let ok = send_proxy_goal(
            &addr,
            secret,
            &ProxyGoalPayload {
                goal: "Check weather".into(),
                clear: false,
            },
        )
        .await
        .unwrap();
        assert!(ok.ok && ok.shown);

        let busy = send_proxy_goal(
            &addr,
            secret,
            &ProxyGoalPayload {
                goal: "Check weather".into(),
                clear: false,
            },
        )
        .await
        .unwrap();
        assert!(
            !busy.ok
                && busy.error.as_deref() == Some("busy")
                && busy.owner.as_deref() == Some("app")
        );

        let cleared = send_proxy_goal(
            &addr,
            secret,
            &ProxyGoalPayload {
                goal: String::new(),
                clear: true,
            },
        )
        .await
        .unwrap();
        assert!(cleared.ok && cleared.cleared);

        server.await.unwrap();
    }

    #[tokio::test]
    async fn fetch_proxy_health_handles_link_ends_legacy_and_auth_errors() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let secret = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";
        let server = tokio::spawn(async move {
            let replies = [
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"inner_connected\":true,\"inner_uptime_secs\":3600,\"reconnect_count\":2,\"client_attached\":false,\"configured\":true,\"listen_port\":49202,\"footprint\":100,\"peak_footprint\":200,\"link_ends\":[{\"reason\":\"vpn_stopped\",\"detail\":\"user\",\"opened_at\":1800000000,\"ended_at\":1800000120,\"lifetime_secs\":120}]}\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"inner_connected\":false,\"inner_uptime_secs\":0,\"reconnect_count\":0,\"client_attached\":false,\"configured\":true,\"listen_port\":49202,\"footprint\":10,\"peak_footprint\":20}\n",
                "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}\n",
                "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"peer_not_allowed\"}\n",
            ];
            for reply in replies {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 2048];
                let n = sock.read(&mut buf).await.unwrap();
                let req = std::str::from_utf8(&buf[..n]).unwrap();
                assert!(req.starts_with("GET /proxy/health HTTP/1.1\r\n"));
                assert!(req.contains(&format!("Authorization: Bearer {secret}\r\n")));
                sock.write_all(reply.as_bytes()).await.unwrap();
            }
        });

        let health = fetch_proxy_health(&addr, secret).await.unwrap();
        assert!(health.inner_connected);
        assert_eq!(health.inner_uptime_secs, 3600);
        assert_eq!(health.link_ends.len(), 1);
        assert_eq!(health.link_ends[0].reason, "vpn_stopped");
        assert_eq!(health.link_ends[0].detail.as_deref(), Some("user"));
        assert_eq!(health.link_ends[0].lifetime_secs, 120);
        let serialized = serde_json::to_string(&health).unwrap();
        assert!(!serialized.contains(secret));

        let legacy = fetch_proxy_health(&addr, secret).await.unwrap();
        assert!(!legacy.inner_connected);
        assert!(legacy.link_ends.is_empty());

        assert_eq!(
            fetch_proxy_health(&addr, secret).await,
            Err(GoalError::Unauthorized)
        );
        assert_eq!(
            fetch_proxy_health(&addr, secret).await,
            Err(GoalError::PeerNotAllowed)
        );

        server.await.unwrap();
    }
}
