use crate::bridge::config::BridgeConfig;
use crate::bridge::reply::Failure;
use axum::http::{HeaderMap, Method, Request, StatusCode, header};
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper_util::rt::TokioIo;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::Duration;
use tokio::net::TcpStream;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_DECISION_INBOX_PAGES: usize = 200;

#[derive(Clone)]
pub struct AdkClient {
    base_url: String,
    token: Option<String>,
    owner_discord_user_id: Option<String>,
    owner_session_file: PathBuf,
    mirror_sender_label: String,
}

struct ParsedOrigin {
    host: String,
    port: u16,
    host_header: String,
    origin: String,
}

fn parse_http_origin(raw: &str) -> Result<ParsedOrigin, String> {
    let trimmed = raw.trim().trim_end_matches('/');
    let rest = trimmed
        .strip_prefix("http://")
        .ok_or_else(|| format!("unsupported adk_base_url scheme: {trimmed}"))?;
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return Err(format!("invalid adk_base_url authority: {trimmed}"));
    }
    let (host, port) = if let Some(bracketed) = authority.strip_prefix('[') {
        let (addr, tail) = bracketed
            .split_once(']')
            .ok_or_else(|| format!("invalid ipv6 host in {trimmed}"))?;
        let port = match tail.strip_prefix(':') {
            Some(p) => p
                .parse::<u16>()
                .map_err(|_| format!("invalid port in {trimmed}"))?,
            None if tail.is_empty() => 80,
            None => return Err(format!("invalid authority tail in {trimmed}")),
        };
        (format!("[{addr}]"), port)
    } else if let Some((h, p)) = authority.rsplit_once(':') {
        let port = p
            .parse::<u16>()
            .map_err(|_| format!("invalid port in {trimmed}"))?;
        (h.to_owned(), port)
    } else {
        (authority.to_owned(), 80)
    };
    let host_header = authority.to_owned();
    let origin = format!("http://{host_header}");
    Ok(ParsedOrigin {
        host,
        port,
        host_header,
        origin,
    })
}

fn encode_query_value(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char);
            }
            _ => {
                out.push_str(&format!("%{byte:02X}"));
            }
        }
    }
    out
}

fn upstream_response(
    status: StatusCode,
    body: Value,
    lost_response: Failure,
) -> Result<(StatusCode, Value), Failure> {
    if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) {
        let owner_required = [&body["context"]["reason"], &body["error"], &body["code"]]
            .iter()
            .any(|code| {
                matches!(
                    code.as_str(),
                    Some(
                        "owner_session_required"
                            | "user_session_required"
                            | "owner_required"
                            | "session_expired"
                            | "session_revoked"
                    )
                )
            });
        return Err(if owner_required {
            Failure::OWNER_SESSION
        } else {
            Failure::UPSTREAM_DENIED
        });
    }
    if body["delivery"] == "unconfirmed"
        || matches!(
            body["error"].as_str(),
            Some("admission_pending" | "admission_unknown")
        )
    {
        return Err(Failure::DELIVERY_UNKNOWN);
    }
    if body["error"] == "send_failed"
        || body["delivery"] == "failed"
        || body["status"] == "thread_parent_unverified"
    {
        return Err(Failure::SEND_FAILED);
    }
    if status.is_server_error() || (status.is_success() && body["ok"] == false) {
        return Err(lost_response);
    }
    if status.is_success() {
        return Ok((status, body));
    }
    Err(match status {
        StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY => Failure::INVALID,
        StatusCode::NOT_FOUND => Failure::NOT_FOUND,
        StatusCode::CONFLICT if body["error"] == "origin_conflict" => Failure::ORIGIN_CONFLICT,
        StatusCode::CONFLICT => Failure(StatusCode::CONFLICT, "conflict"),
        StatusCode::TOO_MANY_REQUESTS => Failure::RATE_LIMITED,
        _ => Failure::UPSTREAM,
    })
}

impl AdkClient {
    pub fn from_config(config: &BridgeConfig) -> Self {
        let owner_session_file = config
            .owner_session_file
            .clone()
            .unwrap_or_else(|| config.state_dir.join("owner-session-cookie"));
        Self {
            base_url: config.adk_base_url.clone(),
            token: config.adk_token.clone(),
            owner_discord_user_id: config.owner_discord_user_id.clone(),
            owner_session_file,
            mirror_sender_label: config.mirror_sender_label.clone(),
        }
    }

    pub async fn read_owner_session_cookie(&self) -> Option<String> {
        read_cookie(&self.owner_session_file).await
    }

    pub async fn owner_session(&self) -> Result<Option<String>, Failure> {
        let Some(cookie) = self.read_owner_session_cookie().await else {
            return Ok(None);
        };
        let headers = owner_headers(Some(&cookie));
        match self
            .send_json(Method::GET, "/api/user-session", None, &headers, true)
            .await
        {
            Ok((_, body)) => Ok(
                (body["authenticated"] == true && body["user"]["role"] == "owner")
                    .then_some(cookie),
            ),
            Err(Failure::OWNER_SESSION) => Ok(None),
            Err(failure) => Err(failure),
        }
    }

    async fn send_json(
        &self,
        method: Method,
        path_and_query: &str,
        body: Option<Value>,
        extra_headers: &[(&str, String)],
        include_bearer: bool,
    ) -> Result<(StatusCode, Value), Failure> {
        let lost_response = lost_response_for(&method);
        let bearer = include_bearer.then_some(self.token.as_deref()).flatten();
        let (status, _, body) = request_json(
            &self.base_url,
            method,
            path_and_query,
            body,
            extra_headers,
            bearer,
        )
        .await?;
        upstream_response(status, body, lost_response)
    }
}

pub(crate) async fn read_cookie(path: &std::path::Path) -> Option<String> {
    let raw = tokio::fs::read_to_string(path).await.ok()?;
    let value = raw.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

fn owner_headers(cookie: Option<&str>) -> Vec<(&'static str, String)> {
    cookie
        .map(|value| ("cookie", format!("adk_user_session={value}")))
        .into_iter()
        .collect()
}

fn lost_response_for(method: &Method) -> Failure {
    if method == Method::POST {
        Failure::DELIVERY_UNKNOWN
    } else {
        Failure::UPSTREAM
    }
}

pub(crate) async fn request_json(
    base_url: &str,
    method: Method,
    path_and_query: &str,
    body: Option<Value>,
    extra_headers: &[(&str, String)],
    bearer: Option<&str>,
) -> Result<(StatusCode, HeaderMap, Value), Failure> {
    let origin = parse_http_origin(base_url).map_err(|_| Failure::UPSTREAM)?;
    let connect_host = origin.host.trim_matches(|c| c == '[' || c == ']');
    let stream = tokio::time::timeout(
        REQUEST_TIMEOUT,
        TcpStream::connect((connect_host, origin.port)),
    )
    .await
    .map_err(|_| Failure::UPSTREAM)?
    .map_err(|_| Failure::UPSTREAM)?;

    let io = TokioIo::new(stream);
    let (mut sender, conn) = hyper::client::conn::http1::handshake(io)
        .await
        .map_err(|_| Failure::UPSTREAM)?;
    let conn_task = tokio::spawn(async move {
        let _ = conn.await;
    });

    let payload_bytes = match body {
        Some(v) => serde_json::to_vec(&v).map_err(|_| Failure::UPSTREAM)?,
        None => Vec::new(),
    };
    let lost_response = lost_response_for(&method);
    let mut builder = Request::builder()
        .method(method)
        .uri(path_and_query)
        .header(header::HOST, &origin.host_header)
        .header(header::ACCEPT, "application/json");
    if let Some(token) = bearer
        && !token.trim().is_empty()
    {
        builder = builder.header(header::AUTHORIZATION, format!("Bearer {}", token.trim()));
    }
    if !payload_bytes.is_empty() {
        builder = builder.header(header::CONTENT_TYPE, "application/json");
    }
    for (name, val) in extra_headers {
        builder = builder.header(*name, val.as_str());
    }
    let req = builder
        .body(Full::new(Bytes::from(payload_bytes)))
        .map_err(|_| Failure::UPSTREAM)?;

    let resp = tokio::time::timeout(REQUEST_TIMEOUT, sender.send_request(req))
        .await
        .map_err(|_| lost_response)?
        .map_err(|_| lost_response)?;
    let (parts, body) = resp.into_parts();
    let collected = tokio::time::timeout(REQUEST_TIMEOUT, body.collect()).await;
    conn_task.abort();
    let parsed = collected
        .ok()
        .and_then(Result::ok)
        .and_then(|data| serde_json::from_slice(&data.to_bytes()).ok());
    if parts.status.is_success() && parsed.is_none() {
        return Err(lost_response);
    }
    Ok((parts.status, parts.headers, parsed.unwrap_or(Value::Null)))
}

impl AdkClient {
    pub async fn fetch_decision_inbox_page(
        &self,
        status: &str,
        limit: usize,
        cursor: Option<&str>,
        owner: Option<&str>,
    ) -> Result<(StatusCode, Value), Failure> {
        let mut path = format!(
            "/api/decision-inbox?status={}&limit={}",
            encode_query_value(status),
            limit.clamp(1, 200)
        );
        if let Some(cur) = cursor.map(str::trim).filter(|s| !s.is_empty()) {
            path.push_str("&cursor=");
            path.push_str(&encode_query_value(cur));
        }
        self.send_json(Method::GET, &path, None, &owner_headers(owner), true)
            .await
    }

    pub async fn fetch_decision_inbox_all_for_status(
        &self,
        status: &str,
        owner: Option<&str>,
    ) -> Result<Vec<Value>, Failure> {
        let mut collected = Vec::new();
        let mut cursor: Option<String> = None;
        let mut seen_cursors = HashSet::new();
        for _ in 0..MAX_DECISION_INBOX_PAGES {
            let (_, body) = self
                .fetch_decision_inbox_page(status, 50, cursor.as_deref(), owner)
                .await?;
            if let Some(rows) = body.get("decisions").and_then(Value::as_array) {
                collected.extend(rows.iter().cloned());
            }
            let next = body
                .get("next_cursor")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            match next {
                Some(next_cur) if seen_cursors.insert(next_cur.clone()) => {
                    cursor = Some(next_cur);
                }
                _ => break,
            }
        }
        Ok(collected)
    }

    pub async fn fetch_decision_detail(
        &self,
        request_id: &str,
        owner: Option<&str>,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/decision-inbox/{}", encode_query_value(request_id));
        self.send_json(Method::GET, &path, None, &owner_headers(owner), true)
            .await
    }

    pub async fn fetch_routine_archive(
        &self,
        from_date: &str,
        to_date: &str,
        date: &str,
        limit: usize,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!(
            "/api/routines/runs/archive?from={}&to={}&date={}&limit={}",
            encode_query_value(from_date),
            encode_query_value(to_date),
            encode_query_value(date),
            limit.clamp(1, 2000),
        );
        self.send_json(Method::GET, &path, None, &[], true).await
    }

    pub async fn fetch_last_talks(&self) -> Result<(StatusCode, Value), Failure> {
        self.send_json(Method::GET, "/api/agents?last_talk=1", None, &[], true)
            .await
    }

    pub async fn fetch_agent_turn(&self, agent_id: &str) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/agents/{}/turn", encode_query_value(agent_id));
        self.send_json(Method::GET, &path, None, &[], true).await
    }

    pub async fn fetch_input_result(
        &self,
        agent_id: &str,
        origin_id: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!(
            "/api/agents/{}/input-result?origin_id={}",
            encode_query_value(agent_id),
            encode_query_value(origin_id)
        );
        self.send_json(Method::GET, &path, None, &[], true).await
    }

    pub async fn fetch_agent_transcripts(
        &self,
        agent_id: &str,
        limit: usize,
        before: Option<&str>,
        channel_id: Option<&str>,
    ) -> Result<(StatusCode, Value), Failure> {
        let mut path = format!(
            "/api/agents/{}/transcripts?events=summary&limit={}",
            encode_query_value(agent_id),
            limit.clamp(1, 50)
        );
        if let Some(cursor) = before
            && !cursor.trim().is_empty()
        {
            path.push_str("&before=");
            path.push_str(&encode_query_value(cursor));
        }
        if let Some(ch) = channel_id
            && !ch.trim().is_empty()
        {
            path.push_str("&channel_id=");
            path.push_str(&encode_query_value(ch));
        }
        self.send_json(Method::GET, &path, None, &[], true).await
    }

    pub async fn submit_decision_selection(
        &self,
        request_id: &str,
        payload: Value,
        cookie: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let origin = parse_http_origin(&self.base_url)
            .map_err(|_| Failure::UPSTREAM)?
            .origin;
        let path = format!(
            "/api/decision-inbox/{}/selection",
            encode_query_value(request_id)
        );
        let mut headers = owner_headers(Some(cookie));
        headers.push(("origin", origin));
        self.send_json(Method::POST, &path, Some(payload), &headers, false)
            .await
    }

    pub async fn submit_decision_opinion(
        &self,
        request_id: &str,
        payload: Value,
        cookie: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let origin = parse_http_origin(&self.base_url)
            .map_err(|_| Failure::UPSTREAM)?
            .origin;
        let path = format!(
            "/api/decision-inbox/{}/opinions",
            encode_query_value(request_id)
        );
        let mut headers = owner_headers(Some(cookie));
        headers.push(("origin", origin));
        self.send_json(Method::POST, &path, Some(payload), &headers, false)
            .await
    }

    pub async fn deliver_agent_turn(
        &self,
        agent_id: &str,
        text: &str,
        origin_id: &str,
        channel_id: Option<&str>,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/agents/{}/turn/deliver", encode_query_value(agent_id));
        let mut payload = json!({
            "text": text,
            "origin_id": origin_id,
            "source": "mobile-desk",
        });
        if let Some(author) = &self.owner_discord_user_id
            && !author.trim().is_empty()
        {
            payload["author_discord_user_id"] = Value::String(author.trim().to_owned());
        }
        if let Some(ch) = channel_id
            && !ch.trim().is_empty()
        {
            payload["channel_id"] = Value::String(ch.trim().to_owned());
        }
        self.send_json(Method::POST, &path, Some(payload), &[], true)
            .await
            .map_err(|failure| match failure {
                Failure::UPSTREAM_DENIED
                | Failure::OWNER_SESSION
                | Failure::DELIVERY_UNKNOWN
                | Failure::ORIGIN_CONFLICT
                | Failure::RATE_LIMITED => failure,
                _ => Failure::SEND_FAILED,
            })
    }

    pub async fn mirror_discord_message(
        &self,
        agent_id: &str,
        channel_id: Option<&str>,
        text: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let target = match channel_id.map(str::trim).filter(|s| !s.is_empty()) {
            Some(ch) => format!("channel:{ch}"),
            None => format!("agent:{agent_id}"),
        };
        let label = self.mirror_sender_label.trim();
        let prefix = if label.is_empty() { "폰" } else { label };
        let payload = json!({
            "target": target,
            "content": format!("{prefix}: {text}"),
            "source": "operator",
            "bot": "notify",
        });
        let headers = [("x-agentdesk-source", "cli".to_owned())];
        self.send_json(
            Method::POST,
            "/api/discord/send",
            Some(payload),
            &headers,
            true,
        )
        .await
    }

    async fn routine_request(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<(StatusCode, Value), Failure> {
        let (status, _, body) = request_json(
            &self.base_url,
            method,
            path,
            body,
            &[],
            self.token.as_deref(),
        )
        .await?;
        Ok((status, body))
    }

    pub async fn fetch_routines(&self) -> Result<(StatusCode, Value), Failure> {
        self.routine_request(Method::GET, "/api/routines", None)
            .await
    }

    pub async fn create_routine(&self, payload: Value) -> Result<(StatusCode, Value), Failure> {
        self.routine_request(Method::POST, "/api/routines", Some(payload))
            .await
    }

    pub async fn pause_routine(&self, routine_id: &str) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/routines/{}/pause", encode_query_value(routine_id));
        self.routine_request(Method::POST, &path, None).await
    }

    pub async fn resume_routine(&self, routine_id: &str) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/routines/{}/resume", encode_query_value(routine_id));
        self.routine_request(Method::POST, &path, Some(json!({})))
            .await
    }

    pub async fn detach_routine(&self, routine_id: &str) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/routines/{}/detach", encode_query_value(routine_id));
        self.routine_request(Method::POST, &path, None).await
    }

    pub async fn fetch_sessions(&self) -> Result<(StatusCode, Value), Failure> {
        self.send_json(Method::GET, "/api/sessions", None, &[], true)
            .await
    }

    pub async fn cancel_channel_turn(
        &self,
        channel_id: &str,
        expected_message_id: Option<&str>,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!(
            "/api/turns/{}/cancel?force=false",
            encode_query_value(channel_id)
        );
        let body = expected_message_id.map(|id| json!({ "expected_message_id": id }));
        self.send_json(Method::POST, &path, body, &[], true).await
    }

    pub async fn cancel_queued_input(
        &self,
        channel_id: &str,
        message_id: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!(
            "/api/channels/{}/queued-inputs/cancel",
            encode_query_value(channel_id)
        );
        let body = json!({ "message_id": message_id });
        self.send_json(Method::POST, &path, Some(body), &[], true)
            .await
    }

    pub async fn stop_agent_turn(&self, agent_id: &str) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/agents/{}/turn/stop", encode_query_value(agent_id));
        self.send_json(Method::POST, &path, None, &[], true).await
    }

    pub async fn clear_channel_session(
        &self,
        channel_id: &str,
        reason: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/channels/{}/clear", encode_query_value(channel_id));
        self.send_json(
            Method::POST,
            &path,
            Some(json!({ "reason": reason })),
            &[],
            true,
        )
        .await
    }

    pub async fn set_channel_model(
        &self,
        channel_id: &str,
        model: &str,
    ) -> Result<(StatusCode, Value), Failure> {
        let path = format!("/api/channels/{}/settings", encode_query_value(channel_id));
        self.send_json(
            Method::POST,
            &path,
            Some(json!({ "model": model })),
            &[],
            true,
        )
        .await
    }
}
