use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fmt;
use std::net::SocketAddr;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::process::Command;

pub const KEYCHAIN_SERVICE: &str = "org.example.mobiledesk.proxy";
const CLAIM_IO_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_CLAIM_RESPONSE_BYTES: usize = 16 * 1024;
const NOTIFY_IO_TIMEOUT: Duration = Duration::from_secs(10);
pub const MAX_NOTIFY_BODY_BYTES: usize = 8192;
const MAX_NOTIFY_RESPONSE_BYTES: usize = 16 * 1024;

#[derive(Clone, PartialEq, Eq)]
pub struct ClaimResponse {
    pub token: String,
    pub inner_connected: bool,
    pub listen_port: u16,
}

impl fmt::Debug for ClaimResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ClaimResponse")
            .field("token", &"<redacted>")
            .field("inner_connected", &self.inner_connected)
            .field("listen_port", &self.listen_port)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClaimError {
    InvalidAddress(String),
    ClaimNotOpen,
    Transport(String),
    Protocol(String),
}

impl fmt::Display for ClaimError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidAddress(msg) => write!(f, "invalid proxy address: {msg}"),
            Self::ClaimNotOpen => write!(
                f,
                "claim_not_open: tap this Mac in iPhone Tailscale Settings to open a 10-minute claim window"
            ),
            Self::Transport(msg) => write!(f, "proxy claim transport error: {msg}"),
            Self::Protocol(msg) => write!(f, "proxy claim protocol error: {msg}"),
        }
    }
}

impl std::error::Error for ClaimError {}

#[derive(Deserialize)]
struct RawClaimBody {
    token: String,
    #[serde(default)]
    inner_connected: bool,
    #[serde(default)]
    listen_port: u16,
}

#[derive(Deserialize)]
struct RawClaimErrorBody {
    error: String,
}

fn is_safe_keychain_field(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 1024
        && value
            .bytes()
            .all(|b| b.is_ascii_graphic() && b != b'"' && b != b'\\' && b != b'\'')
}

pub fn proxy_account_from_addr(proxy_addr: &str) -> Result<String, String> {
    if proxy_addr.bytes().any(|b| b.is_ascii_control()) {
        return Err("proxy address must not contain control characters".to_owned());
    }
    let trimmed = proxy_addr.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return Err("proxy address must not be empty or contain whitespace".to_owned());
    }
    let account = if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        sock.ip().to_string()
    } else if let Some(rest) = trimmed.strip_prefix('[') {
        let Some((host, _)) = rest.split_once("]:") else {
            return Err("invalid bracketed proxy address".to_owned());
        };
        host.to_owned()
    } else if let Some((host, port)) = trimmed.rsplit_once(':') {
        if !host.contains(':') && port.parse::<u16>().is_ok() {
            host.to_owned()
        } else {
            trimmed.to_owned()
        }
    } else {
        trimmed.to_owned()
    };
    if !is_safe_keychain_field(&account) {
        return Err("proxy account contains unsupported characters".to_owned());
    }
    Ok(account)
}

pub fn validate_token_for_keychain(token: &str) -> Result<(), String> {
    if !is_safe_keychain_field(token) {
        return Err("proxy token contains unsupported characters".to_owned());
    }
    Ok(())
}

pub fn security_store_argv() -> &'static [&'static str] {
    &["-i"]
}

pub fn format_security_store_stdin(account: &str, token: &str) -> Result<String, String> {
    if !is_safe_keychain_field(account) {
        return Err("invalid keychain account".to_owned());
    }
    validate_token_for_keychain(token)?;
    Ok(format!(
        "add-generic-password -U -s \"{KEYCHAIN_SERVICE}\" -a \"{account}\" -w \"{token}\"\n"
    ))
}

pub fn format_security_load_args(account: &str) -> Result<Vec<String>, String> {
    if !is_safe_keychain_field(account) {
        return Err("invalid keychain account".to_owned());
    }
    Ok(vec![
        "find-generic-password".to_owned(),
        "-s".to_owned(),
        KEYCHAIN_SERVICE.to_owned(),
        "-a".to_owned(),
        account.to_owned(),
        "-w".to_owned(),
    ])
}

pub async fn store_proxy_token(proxy_addr: &str, token: &str) -> Result<(), String> {
    let account = proxy_account_from_addr(proxy_addr)?;
    let script = format_security_store_stdin(&account, token)?;
    let mut child = Command::new("/usr/bin/security")
        .args(security_store_argv())
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("failed spawning macOS security CLI: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(script.as_bytes())
            .await
            .map_err(|e| format!("failed writing keychain command: {e}"))?;
        stdin
            .shutdown()
            .await
            .map_err(|e| format!("failed closing keychain stdin: {e}"))?;
    }
    let status = child
        .wait()
        .await
        .map_err(|e| format!("failed waiting for macOS security CLI: {e}"))?;
    if !status.success() {
        return Err(format!(
            "macOS Keychain store failed (exit code {:?})",
            status.code()
        ));
    }
    Ok(())
}

pub async fn load_proxy_token(proxy_addr: &str) -> Result<String, String> {
    let account = proxy_account_from_addr(proxy_addr)?;
    let args = format_security_load_args(&account)?;
    let output = Command::new("/usr/bin/security")
        .args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .await
        .map_err(|e| {
            format!(
                "no proxy token available for {proxy_addr}: failed running macOS security CLI: {e}"
            )
        })?;
    if !output.status.success() {
        return Err(format!(
            "no proxy token in macOS Keychain for {account}; tap this Mac in iPhone Tailscale Settings and run: control-ctl claim --proxy-addr {proxy_addr}"
        ));
    }
    let raw = String::from_utf8(output.stdout)
        .map_err(|_| "macOS Keychain token was not valid UTF-8".to_owned())?;
    let trimmed = raw.trim_end_matches(['\r', '\n']);
    validate_token_for_keychain(trimmed)?;
    Ok(trimmed.to_owned())
}

pub async fn claim_proxy_token(proxy_addr: &str) -> Result<ClaimResponse, ClaimError> {
    if proxy_addr.bytes().any(|b| b.is_ascii_control()) {
        return Err(ClaimError::InvalidAddress(
            "address must not contain control characters".to_owned(),
        ));
    }
    let trimmed = proxy_addr.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return Err(ClaimError::InvalidAddress(
            "address must not be empty or contain whitespace".to_owned(),
        ));
    }
    let mut stream = tokio::time::timeout(CLAIM_IO_TIMEOUT, TcpStream::connect(trimmed))
        .await
        .map_err(|_| ClaimError::Transport("connection timed out".to_owned()))?
        .map_err(|e| ClaimError::Transport(e.to_string()))?;

    let request = format!(
        "POST /proxy/claim HTTP/1.1\r\nHost: {trimmed}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    );
    tokio::time::timeout(CLAIM_IO_TIMEOUT, stream.write_all(request.as_bytes()))
        .await
        .map_err(|_| ClaimError::Transport("write timed out".to_owned()))?
        .map_err(|e| ClaimError::Transport(e.to_string()))?;

    let mut raw = Vec::new();
    let mut limited = stream.take((MAX_CLAIM_RESPONSE_BYTES + 1) as u64);
    tokio::time::timeout(CLAIM_IO_TIMEOUT, limited.read_to_end(&mut raw))
        .await
        .map_err(|_| ClaimError::Transport("read timed out".to_owned()))?
        .map_err(|e| ClaimError::Transport(e.to_string()))?;
    if raw.len() > MAX_CLAIM_RESPONSE_BYTES {
        return Err(ClaimError::Protocol(
            "claim response exceeded size limit".to_owned(),
        ));
    }
    parse_claim_http_response(&raw)
}

fn parse_claim_http_response(raw: &[u8]) -> Result<ClaimResponse, ClaimError> {
    let text = std::str::from_utf8(raw)
        .map_err(|_| ClaimError::Protocol("non-UTF-8 claim response".to_owned()))?;
    let (head, body) = text
        .split_once("\r\n\r\n")
        .or_else(|| text.split_once("\n\n"))
        .ok_or_else(|| ClaimError::Protocol("malformed HTTP response".to_owned()))?;
    let status_line = head
        .lines()
        .next()
        .ok_or_else(|| ClaimError::Protocol("missing HTTP status line".to_owned()))?;
    let status_code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| ClaimError::Protocol("invalid HTTP status code".to_owned()))?;
    let trimmed_body = body.trim();
    if status_code == 403 {
        if let Ok(err_env) = serde_json::from_str::<RawClaimErrorBody>(trimmed_body)
            && err_env.error == "claim_not_open"
        {
            return Err(ClaimError::ClaimNotOpen);
        }
        return Err(ClaimError::ClaimNotOpen);
    }
    if status_code != 200 {
        return Err(ClaimError::Protocol(format!(
            "unexpected HTTP status {status_code}"
        )));
    }
    let parsed: RawClaimBody = serde_json::from_str(trimmed_body)
        .map_err(|_| ClaimError::Protocol("invalid claim JSON body".to_owned()))?;
    validate_token_for_keychain(&parsed.token)
        .map_err(|_| ClaimError::Protocol("invalid token in claim response".to_owned()))?;
    Ok(ClaimResponse {
        token: parsed.token,
        inner_connected: parsed.inner_connected,
        listen_port: parsed.listen_port,
    })
}

pub fn sanitized_claim_output(proxy_addr: &str, response: &ClaimResponse) -> Value {
    json!({
        "ok": true,
        "saved_to_keychain": true,
        "addr": proxy_addr,
        "inner_connected": response.inner_connected,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NotifyKind {
    Decision,
    Completed,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotifyOption {
    pub ordinal: u32,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProxyNotifyPayload {
    pub id: String,
    pub kind: NotifyKind,
    #[serde(default)]
    pub agent_id: String,
    #[serde(default)]
    pub channel_id: String,
    pub title: String,
    pub body: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<NotifyOption>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProxyNotifyResponse {
    pub ok: bool,
    #[serde(default)]
    pub delivered: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub footprint: u64,
    #[serde(default)]
    pub peak_footprint: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotifyError {
    InvalidAddress(String),
    InvalidToken(String),
    PayloadTooLarge(usize),
    Unauthorized,
    PeerNotAllowed,
    Transport(String),
    Protocol(String),
}

impl fmt::Display for NotifyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidAddress(msg) => write!(f, "invalid proxy address: {msg}"),
            Self::InvalidToken(msg) => write!(f, "invalid proxy token: {msg}"),
            Self::PayloadTooLarge(bytes) => {
                write!(
                    f,
                    "notification payload too large ({bytes} bytes > {MAX_NOTIFY_BODY_BYTES})"
                )
            }
            Self::Unauthorized => write!(f, "unauthorized"),
            Self::PeerNotAllowed => write!(f, "peer_not_allowed"),
            Self::Transport(msg) => write!(f, "proxy notify transport error: {msg}"),
            Self::Protocol(msg) => write!(f, "proxy notify protocol error: {msg}"),
        }
    }
}

impl std::error::Error for NotifyError {}

pub async fn send_proxy_notification(
    proxy_addr: &str,
    token: &str,
    payload: &ProxyNotifyPayload,
) -> Result<ProxyNotifyResponse, NotifyError> {
    if proxy_addr.bytes().any(|b| b.is_ascii_control()) {
        return Err(NotifyError::InvalidAddress(
            "address must not contain control characters".to_owned(),
        ));
    }
    let trimmed = proxy_addr.trim();
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return Err(NotifyError::InvalidAddress(
            "address must not be empty or contain whitespace".to_owned(),
        ));
    }
    if token.is_empty()
        || token.len() > 1024
        || token.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
    {
        return Err(NotifyError::InvalidToken(
            "token must be non-empty single-line ASCII".to_owned(),
        ));
    }
    let body_bytes = serde_json::to_vec(payload)
        .map_err(|e| NotifyError::Protocol(format!("failed serializing notify payload: {e}")))?;
    if body_bytes.len() > MAX_NOTIFY_BODY_BYTES {
        return Err(NotifyError::PayloadTooLarge(body_bytes.len()));
    }

    let mut stream = tokio::time::timeout(NOTIFY_IO_TIMEOUT, TcpStream::connect(trimmed))
        .await
        .map_err(|_| NotifyError::Transport("connection timed out".to_owned()))?
        .map_err(|e| NotifyError::Transport(e.to_string()))?;

    let head = format!(
        "POST /proxy/notify HTTP/1.1\r\nHost: {trimmed}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body_bytes.len()
    );
    let mut wire = Vec::with_capacity(head.len() + body_bytes.len());
    wire.extend_from_slice(head.as_bytes());
    wire.extend_from_slice(&body_bytes);

    tokio::time::timeout(NOTIFY_IO_TIMEOUT, stream.write_all(&wire))
        .await
        .map_err(|_| NotifyError::Transport("write timed out".to_owned()))?
        .map_err(|e| NotifyError::Transport(e.to_string()))?;

    let mut raw = Vec::new();
    let mut limited = stream.take((MAX_NOTIFY_RESPONSE_BYTES + 1) as u64);
    tokio::time::timeout(NOTIFY_IO_TIMEOUT, limited.read_to_end(&mut raw))
        .await
        .map_err(|_| NotifyError::Transport("read timed out".to_owned()))?
        .map_err(|e| NotifyError::Transport(e.to_string()))?;
    if raw.len() > MAX_NOTIFY_RESPONSE_BYTES {
        return Err(NotifyError::Protocol(
            "notify response exceeded size limit".to_owned(),
        ));
    }
    parse_notify_http_response(&raw, body_bytes.len())
}

fn parse_notify_http_response(
    raw: &[u8],
    sent_len: usize,
) -> Result<ProxyNotifyResponse, NotifyError> {
    if raw.is_empty() {
        return Err(NotifyError::Transport("proxy closed connection".to_owned()));
    }
    let text = std::str::from_utf8(raw)
        .map_err(|_| NotifyError::Protocol("non-UTF-8 notify response".to_owned()))?;
    let (head, body) = text
        .split_once("\r\n\r\n")
        .or_else(|| text.split_once("\n\n"))
        .ok_or_else(|| NotifyError::Protocol("malformed HTTP response".to_owned()))?;
    let status_line = head
        .lines()
        .next()
        .ok_or_else(|| NotifyError::Protocol("missing HTTP status line".to_owned()))?;
    let status_code: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .ok_or_else(|| NotifyError::Protocol("invalid HTTP status code".to_owned()))?;
    let trimmed_body = body.trim();
    match status_code {
        401 => Err(NotifyError::Unauthorized),
        403 => Err(NotifyError::PeerNotAllowed),
        413 => Err(NotifyError::PayloadTooLarge(sent_len)),
        200 | 400 => serde_json::from_str::<ProxyNotifyResponse>(trimmed_body)
            .map_err(|_| NotifyError::Protocol("invalid notify JSON body".to_owned())),
        500 | 503 => serde_json::from_str::<ProxyNotifyResponse>(trimmed_body)
            .map_err(|_| NotifyError::Transport(format!("HTTP {status_code}"))),
        408 | 429 | 502 | 504 => Err(NotifyError::Transport(format!("HTTP {status_code}"))),
        _ => Err(NotifyError::Protocol(format!(
            "unexpected HTTP status {status_code}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::net::TcpListener;

    #[test]
    fn account_extraction_and_validation() {
        assert_eq!(
            proxy_account_from_addr("100.64.0.10:49202").unwrap(),
            "100.64.0.10"
        );
        assert_eq!(
            proxy_account_from_addr("[fd7a:115c:a1e0::10]:49202").unwrap(),
            "fd7a:115c:a1e0::10"
        );
        assert_eq!(
            proxy_account_from_addr("iphone.tail.ts.net:49202").unwrap(),
            "iphone.tail.ts.net"
        );
        assert!(proxy_account_from_addr("").is_err());
        assert!(proxy_account_from_addr("100.64.0.10:49202\n").is_err());
        assert!(proxy_account_from_addr("100.64.0.10 \"bad\":49202").is_err());
    }

    #[test]
    fn keychain_command_formatting_has_zero_token_in_argv() {
        let token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let argv = security_store_argv();
        assert_eq!(argv, &["-i"]);
        assert!(!argv.iter().any(|arg| arg.contains(token)));

        let stdin = format_security_store_stdin("100.64.0.10", token).unwrap();
        assert_eq!(
            stdin,
            format!(
                "add-generic-password -U -s \"{KEYCHAIN_SERVICE}\" -a \"100.64.0.10\" -w \"{token}\"\n"
            )
        );
        assert!(format_security_store_stdin("100.64.0.10", "bad\"quote").is_err());
        assert!(format_security_store_stdin("100.64.0.10", "bad\nline").is_err());
        assert!(format_security_store_stdin("bad\"acct", token).is_err());

        let load_args = format_security_load_args("100.64.0.10").unwrap();
        assert_eq!(
            load_args,
            vec![
                "find-generic-password",
                "-s",
                KEYCHAIN_SERVICE,
                "-a",
                "100.64.0.10",
                "-w"
            ]
        );
    }

    #[test]
    fn claim_response_debug_and_sanitized_output_never_leak_token() {
        let secret = "deadbeefcafebabe0123456789abcdef0123456789abcdef0123456789abcdef";
        let resp = ClaimResponse {
            token: secret.to_owned(),
            inner_connected: true,
            listen_port: 49202,
        };
        let debug_str = format!("{resp:?}");
        assert!(!debug_str.contains(secret));
        assert!(debug_str.contains("<redacted>"));

        let out = sanitized_claim_output("100.64.0.10:49202", &resp);
        let rendered = out.to_string();
        assert!(!rendered.contains(secret));
        assert_eq!(out["ok"], true);
        assert_eq!(out["saved_to_keychain"], true);
        assert_eq!(out["addr"], "100.64.0.10:49202");
        assert_eq!(out["inner_connected"], true);
    }

    #[tokio::test]
    async fn claim_http_client_handles_200_403_and_errors() {
        let secret = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let server = tokio::spawn(async move {
            for response in [
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{{\"token\":\"{secret}\",\"inner_connected\":true,\"listen_port\":49202}}\n"
                ),
                "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{\"error\":\"claim_not_open\"}\n".to_owned(),
                "HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n{}".to_owned(),
                "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{\"token\":\"\",\"inner_connected\":false,\"listen_port\":49202}\n".to_owned(),
            ] {
                let (stream, _) = listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                assert!(req_line.starts_with("POST /proxy/claim HTTP/1.1"));
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                }
                write_half.write_all(response.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
        });

        let ok = claim_proxy_token(&addr).await.unwrap();
        assert_eq!(ok.token, secret);
        assert!(ok.inner_connected);
        assert_eq!(ok.listen_port, 49202);

        let err_403 = claim_proxy_token(&addr).await.unwrap_err();
        assert_eq!(err_403, ClaimError::ClaimNotOpen);
        assert!(!err_403.to_string().contains(secret));

        let err_500 = claim_proxy_token(&addr).await.unwrap_err();
        assert!(matches!(err_500, ClaimError::Protocol(_)));

        let err_empty = claim_proxy_token(&addr).await.unwrap_err();
        assert!(matches!(err_empty, ClaimError::Protocol(_)));

        server.await.unwrap();
    }

    #[tokio::test]
    async fn notify_http_client_handles_success_dedup_auth_and_delivery_error() {
        for raw in [b"".as_slice(), b"HTTP/1.1 503 Service Unavailable\r\n\r\n"] {
            assert!(matches!(
                parse_notify_http_response(raw, 0),
                Err(NotifyError::Transport(_))
            ));
        }
        let secret = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let server = tokio::spawn(async move {
            let responses = [
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":12345,\"peak_footprint\":23456}\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":false,\"footprint\":12345,\"peak_footprint\":23456}\n",
                "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}\n",
                "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"peer_not_allowed\"}\n",
                "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":false,\"error\":\"notifications_denied\",\"footprint\":12345,\"peak_footprint\":23456}\n",
            ];
            for response in responses {
                let (stream, _) = listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                assert!(req_line.starts_with("POST /proxy/notify HTTP/1.1"));
                let mut content_len: usize = 0;
                let mut saw_auth = false;
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                    if let Some(v) = hdr.strip_prefix("Content-Length:") {
                        content_len = v.trim().parse().unwrap();
                    }
                    if let Some(v) = hdr.strip_prefix("Authorization:") {
                        assert_eq!(v.trim(), format!("Bearer {secret}"));
                        saw_auth = true;
                    }
                }
                assert!(saw_auth);
                let mut body = vec![0u8; content_len];
                br.read_exact(&mut body).await.unwrap();
                let parsed: ProxyNotifyPayload = serde_json::from_slice(&body).unwrap();
                assert_eq!(parsed.id, "n-1");
                assert_eq!(parsed.kind, NotifyKind::Decision);
                write_half.write_all(response.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
        });

        let payload = ProxyNotifyPayload {
            id: "n-1".to_owned(),
            kind: NotifyKind::Decision,
            agent_id: "alpha".to_owned(),
            channel_id: "111222333444555666".to_owned(),
            title: "Decision".to_owned(),
            body: "Approve rollout?".to_owned(),
            options: Vec::new(),
        };

        let delivered = send_proxy_notification(&addr, secret, &payload)
            .await
            .unwrap();
        assert!(delivered.ok);
        assert!(delivered.delivered);
        assert_eq!(delivered.footprint, 12345);
        assert_eq!(delivered.peak_footprint, 23456);

        let deduped = send_proxy_notification(&addr, secret, &payload)
            .await
            .unwrap();
        assert!(deduped.ok);
        assert!(!deduped.delivered);

        let err_401 = send_proxy_notification(&addr, secret, &payload)
            .await
            .unwrap_err();
        assert_eq!(err_401, NotifyError::Unauthorized);
        assert!(!err_401.to_string().contains(secret));

        let err_403 = send_proxy_notification(&addr, secret, &payload)
            .await
            .unwrap_err();
        assert_eq!(err_403, NotifyError::PeerNotAllowed);

        let failed = send_proxy_notification(&addr, secret, &payload)
            .await
            .unwrap();
        assert!(!failed.ok);
        assert_eq!(failed.error.as_deref(), Some("notifications_denied"));
        assert_eq!(failed.footprint, 12345);

        let oversized = ProxyNotifyPayload {
            id: "big".to_owned(),
            kind: NotifyKind::Completed,
            agent_id: String::new(),
            channel_id: String::new(),
            title: "Big".to_owned(),
            body: "x".repeat(MAX_NOTIFY_BODY_BYTES + 10),
            options: Vec::new(),
        };
        let err_big = send_proxy_notification(&addr, secret, &oversized)
            .await
            .unwrap_err();
        assert!(matches!(err_big, NotifyError::PayloadTooLarge(_)));

        server.await.unwrap();
    }
}
