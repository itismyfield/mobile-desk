use crate::bridge::adk::AdkClient;
use crate::bridge::automations::{
    AutomationOriginCache, CreateAutomationRequest, build_create_routine_payload,
    extract_routine_from_response, map_upstream_error, normalize_routine_id, project_routine,
    project_routines, verify_routine_access,
};
use crate::bridge::catchup::{
    RoutineAnswers, project_agent_messages, project_catchup, project_latest_messages,
};
use crate::bridge::config::{AgentCatalog, BridgeConfig};
use crate::bridge::notifier::spawn_notifier;
use crate::bridge::proof::{self, ReplayCache};
use crate::bridge::reply::{Failure, not_found, respond};
use crate::bridge::revocation::{CHECK_TIMEOUT, PARTIAL_REVOKE, RevocationState};
use crate::bridge::runner::{
    CallActions, CallManager, CallSession, CallStartOptions, CompletedTaskContext,
};
use crate::bridge::state::{StateStore, constant_time_eq};
use crate::bridge::task_events::{TaskEventHub, TurnWatchTarget};
use crate::control::call_device::CallDevice;
use axum::body::{Body, Bytes};
use axum::extract::DefaultBodyLimit;
use axum::extract::rejection::{BytesRejection, JsonRejection, PathRejection};
use axum::extract::{OriginalUri, Path, Query, Request, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::middleware::{Next, from_fn_with_state};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Extension, Json, Router};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use futures::stream;
use http_body_util::BodyExt as _;
use ring::digest::{Context, SHA256, digest};
use serde::Deserialize;
use serde_json::{Value, json};
use std::convert::Infallible;
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::net::SocketAddr;
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncWriteExt as _;
use uuid::Uuid;

const MAX_MESSAGE_BODY_BYTES: usize = 72 * 1024 * 1024;
const MAX_FILENAME_BYTES: usize = 120;
const MAX_PRESERVED_EXT_BYTES: usize = 24;

pub type Clock = Arc<dyn Fn() -> i64 + Send + Sync>;

pub fn system_clock() -> Clock {
    Arc::new(|| {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_secs() as i64)
    })
}

#[derive(Clone)]
pub struct BridgeApp {
    pub config: Arc<BridgeConfig>,
    pub catalog: Arc<AgentCatalog>,
    pub store: Arc<Mutex<StateStore>>,
    pub replay: Arc<Mutex<ReplayCache>>,
    pub automation_origins: Arc<Mutex<AutomationOriginCache>>,
    pub calls: Arc<CallManager>,
    pub(crate) task_events: Arc<TaskEventHub>,
    pub(crate) routine_answers: Arc<RoutineAnswers>,
    pub(crate) revocations: Arc<RevocationState>,
    pub owner_token: Arc<str>,
    pub clock: Clock,
}

impl BridgeApp {
    pub fn new(
        mut config: BridgeConfig,
        catalog: AgentCatalog,
        store: StateStore,
        owner_token: String,
        clock: Clock,
    ) -> Self {
        if config
            .owner_discord_user_id
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
            && let Some(owner_id) = catalog.owner_discord_user_id()
        {
            config.owner_discord_user_id = Some(owner_id.to_owned());
        }
        let revocations = RevocationState::new(config.device_status_base_url.is_some());
        Self {
            config: Arc::new(config),
            catalog: Arc::new(catalog),
            store: Arc::new(Mutex::new(store)),
            replay: Arc::new(Mutex::new(ReplayCache::default())),
            automation_origins: Arc::new(Mutex::new(AutomationOriginCache::default())),
            calls: Arc::new(CallManager::default()),
            task_events: Arc::new(TaskEventHub::default()),
            routine_answers: Arc::new(RoutineAnswers::default()),
            revocations: Arc::new(revocations),
            owner_token: owner_token.into(),
            clock,
        }
    }

    pub fn now(&self) -> i64 {
        (self.clock)()
    }

    async fn revoke_grant(&self, version: Uuid) -> Result<Response, Failure> {
        let (key, saved) = self
            .store
            .lock()
            .map_err(|_| Failure::INTERNAL)?
            .revoke_grant_detached(version, self.now())?;
        self.revocations.list.send_modify(|list| list.block(&key));
        self.calls.kill_grant_calls(version).await;
        let remote = self.revoke_server_key(&key).await;
        saved?;
        if remote.is_err() {
            return Ok(respond(
                StatusCode::BAD_GATEWAY,
                json!({
                    "error": PARTIAL_REVOKE,
                    "context": {"reason": "partial_revoke"}
                }),
            ));
        }
        Ok(respond(StatusCode::OK, json!({ "revoked": true })))
    }

    pub async fn cleanup_expired_grants(&self) -> usize {
        let now = self.now();
        let expired = match self.store.lock() {
            Ok(mut store) => store.drain_expired_grants(now),
            Err(_) => return 0,
        };
        let mut killed = 0;
        for version in expired {
            killed += self.calls.kill_grant_calls(version).await;
        }
        killed
    }

    pub fn device_router(&self) -> Router {
        let routes = Router::new()
            .route("/pairings/{id}", get(pairing_status).delete(cancel_pairing))
            .route("/pairings/{id}/redeem", post(redeem_pairing))
            .route("/agents", get(list_agents))
            .route(
                "/agents/{id}/attachments",
                post(upload_agent_attachment).layer(DefaultBodyLimit::disable()),
            )
            .route(
                "/agents/{id}/messages",
                get(get_agent_messages)
                    .post(post_agent_message)
                    .layer(DefaultBodyLimit::max(MAX_MESSAGE_BODY_BYTES)),
            )
            .route("/agents/{id}/stop", post(stop_agent_reply))
            .route(
                "/agents/{id}/new-conversation",
                post(start_new_conversation),
            )
            .route(
                "/agents/{id}/conversation-settings",
                get(get_conversation_settings),
            )
            .route("/agents/{id}/model", post(set_conversation_model))
            .route("/latest-messages", get(get_latest_messages))
            .route("/catchup", get(get_catchup))
            .route("/catchup/{id}/selection", post(post_catchup_selection))
            .route("/catchup/{id}/opinion", post(post_catchup_opinion))
            .route(
                "/automations",
                get(list_automations).post(create_automation),
            )
            .route("/automations/{id}", delete(delete_automation))
            .route("/automations/{id}/pause", post(pause_automation))
            .route("/automations/{id}/resume", post(resume_automation))
            .route("/grant", delete(revoke_own_grant))
            .route("/calls", post(start_call))
            .route("/calls/{call_id}", delete(delete_call))
            .route("/calls/{call_id}/turns", post(submit_turn))
            .route("/calls/{call_id}/context", post(append_call_context))
            .route(
                "/calls/{call_id}/actions/{action_id}",
                post(finish_call_action),
            )
            .route("/calls/{call_id}/events", get(call_events))
            .route("/calls/{call_id}/stop", post(stop_call))
            .route("/events", get(task_events_stream))
            .route("/events/ack", post(ack_task_event))
            .route("/pairings", post(start_pairing))
            .fallback(not_found)
            .method_not_allowed_fallback(not_found)
            .layer(from_fn_with_state(self.clone(), authenticate_device))
            .with_state(self.clone());
        Router::new()
            .nest("/api/mobile/v1", routes)
            .fallback(not_found)
    }

    pub fn owner_router(&self) -> Router {
        let routes = Router::new()
            .route("/pairings", get(owner_list_pairings))
            .route("/pairings/{id}/approve", post(owner_approve_pairing))
            .route("/pairings/{id}/deny", post(owner_deny_pairing))
            .route("/grants", get(owner_list_grants))
            .route("/grants/{version}", delete(owner_revoke_grant))
            .route("/agents", get(owner_list_agents))
            .fallback(not_found)
            .method_not_allowed_fallback(not_found)
            .layer(from_fn_with_state(self.clone(), authenticate_owner))
            .with_state(self.clone());
        Router::new()
            .nest("/api/mobile-owner/v1", routes)
            .fallback(not_found)
    }
}

#[derive(Clone)]
struct DeviceKey(String);

async fn authenticate_device(
    State(app): State<BridgeApp>,
    OriginalUri(uri): OriginalUri,
    mut request: Request,
    next: Next,
) -> Result<Response, Failure> {
    let now = app.now();
    let origin = app.config.public_origin.trim_end_matches('/');
    let url = format!("{origin}{}", uri.path());
    let proof = proof::verify(request.headers(), request.method().as_str(), &url, now)
        .ok_or(Failure::UNAUTHORIZED)?;
    app.check_device_status(&proof.key_thumbprint).await?;
    let accepted = app.replay.lock().map_err(|_| Failure::INTERNAL)?.record(
        &proof.key_thumbprint,
        proof.jti,
        proof.issued_at,
        now,
    );
    if !accepted {
        return Err(Failure::UNAUTHORIZED);
    }
    app.cleanup_expired_grants().await;
    request
        .extensions_mut()
        .insert(DeviceKey(proof.key_thumbprint));
    Ok(next.run(request).await)
}

async fn authenticate_owner(
    State(app): State<BridgeApp>,
    request: Request,
    next: Next,
) -> Response {
    let token = proof::only_header(request.headers(), "x-owner-token").or_else(|| {
        proof::only_header(request.headers(), header::AUTHORIZATION.as_str())
            .and_then(|value| value.strip_prefix("Bearer "))
    });
    match token {
        Some(supplied) if constant_time_eq(supplied, &app.owner_token) => {
            app.cleanup_expired_grants().await;
            next.run(request).await
        }
        _ => Failure::OWNER_DENIED.into_response(),
    }
}

fn require_empty(body: Result<Bytes, BytesRejection>) -> Result<(), Failure> {
    if body?.is_empty() {
        Ok(())
    } else {
        Err(Failure::INVALID)
    }
}

fn valid_text(text: &str, max_bytes: usize) -> bool {
    !text.trim().is_empty() && text.len() <= max_bytes && !text.contains('\0')
}

async fn start_pairing(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    body: Result<Bytes, BytesRejection>,
) -> Result<Response, Failure> {
    require_empty(body)?;
    let now = app.now();
    let (pairing_id, display_code, expires_in) = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .start_pairing(&key, now)?;
    Ok(respond(
        StatusCode::CREATED,
        json!({
            "pairing_id": pairing_id.simple().to_string(),
            "display_code": display_code,
            "expires_in": expires_in,
        }),
    ))
}

async fn pairing_status(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<Uuid>, PathRejection>,
) -> Result<Response, Failure> {
    let Path(id) = id?;
    let now = app.now();
    let (approved, expires_in) = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .pairing_status(id, &key, now)?;
    let (status, state) = if approved {
        (StatusCode::OK, "approved")
    } else {
        (StatusCode::ACCEPTED, "pending")
    };
    Ok(respond(
        status,
        json!({
            "pairing_id": id.simple().to_string(),
            "state": state,
            "expires_in": expires_in,
        }),
    ))
}

async fn cancel_pairing(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<Uuid>, PathRejection>,
) -> Result<Response, Failure> {
    let Path(id) = id?;
    let now = app.now();
    app.store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .cancel_pairing(id, &key, now)?;
    Ok(respond(StatusCode::OK, json!({ "cancelled": true })))
}

async fn redeem_pairing(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<Uuid>, PathRejection>,
    body: Result<Bytes, BytesRejection>,
) -> Result<Response, Failure> {
    let Path(id) = id?;
    require_empty(body)?;
    let now = app.now();
    let (grant, replaced) = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .redeem_pairing(id, &key, now)?;
    if let Some(old_version) = replaced {
        app.calls.kill_grant_calls(old_version).await;
    }
    Ok(respond(
        StatusCode::OK,
        grant_response_body(
            &app.catalog,
            &grant.agents,
            grant.grant_version,
            grant.expires_at - now,
        ),
    ))
}

fn grant_response_body(
    catalog: &AgentCatalog,
    agents: &[String],
    grant_version: Uuid,
    expires_in: i64,
) -> Value {
    let details: Vec<Value> = agents
        .iter()
        .map(|id| match catalog.get(id) {
            Some(info) => json!({
                "id": info.id,
                "name": info.name,
                "name_ko": info.name_ko,
                "display_name": info.display_name(),
                "avatar_emoji": info.avatar_emoji,
                "channels": info.channels,
            }),
            None => json!({
                "id": id,
                "name": id,
                "name_ko": Value::Null,
                "display_name": id,
                "avatar_emoji": Value::Null,
                "channels": [],
            }),
        })
        .collect();
    json!({
        "agents": agents,
        "agent_details": details,
        "grant_version": grant_version.simple().to_string(),
        "expires_in": expires_in.max(0),
    })
}

async fn list_agents(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
) -> Result<Response, Failure> {
    let now = app.now();
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .active_grant(&key, now)?;
    Ok(respond(
        StatusCode::OK,
        grant_response_body(
            &app.catalog,
            &grant.agents,
            grant.grant_version,
            grant.expires_at - now,
        ),
    ))
}

async fn revoke_own_grant(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    app.revoke_grant(grant.grant_version).await
}

async fn verify_decision_access(
    adk: &AdkClient,
    request_id: &str,
    allowed_agents: &[String],
) -> Result<String, Failure> {
    let cookie = adk.read_owner_session_cookie().await;
    let (_, body) = match adk
        .fetch_decision_detail(request_id, cookie.as_deref())
        .await
    {
        Err(Failure::NOT_FOUND) if adk.owner_session().await?.is_none() => {
            return Err(Failure::OWNER_SESSION);
        }
        detail => detail?,
    };
    let agent_id = body
        .get("decision")
        .and_then(|d| d.get("agent_id"))
        .and_then(Value::as_str)
        .or_else(|| body.get("agent_id").and_then(Value::as_str));
    match agent_id {
        Some(aid) if allowed_agents.iter().any(|allowed| allowed == aid) => {
            cookie.ok_or(Failure::OWNER_SESSION)
        }
        _ => Err(Failure::NOT_FOUND),
    }
}

fn normalize_decision_id(raw: &str) -> Result<&str, Failure> {
    let trimmed = raw.strip_prefix("decision:").unwrap_or(raw).trim();
    if trimmed.is_empty()
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.len() > 128
    {
        return Err(Failure::INVALID);
    }
    Ok(trimmed)
}

async fn get_catchup(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let adk = AdkClient::from_config(&app.config);
    let projected = project_catchup(&adk, &app.routine_answers, &grant.agents, now).await?;
    let body = serde_json::to_value(projected).map_err(|_| Failure::INTERNAL)?;
    Ok(respond(StatusCode::OK, body))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CatchUpSelectionRequest {
    #[serde(default)]
    option_ordinal: Option<u32>,
    #[serde(default)]
    option_ordinals: Option<Vec<u32>>,
}

async fn post_catchup_selection(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<CatchUpSelectionRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(raw_id) = id?;
    let request_id = normalize_decision_id(&raw_id)?;
    let Json(req) = body?;
    let payload = match (req.option_ordinal, req.option_ordinals) {
        (Some(ord), None) if ord >= 1 => json!({ "option_ordinal": ord }),
        (None, Some(ords)) => json!({ "option_ordinals": ords }),
        _ => return Err(Failure::INVALID),
    };
    let adk = AdkClient::from_config(&app.config);
    let cookie = verify_decision_access(&adk, request_id, &grant.agents).await?;
    let (status, resp_body) = adk
        .submit_decision_selection(request_id, payload, &cookie)
        .await?;
    Ok(respond(status, resp_body))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CatchUpOpinionRequest {
    #[serde(alias = "idempotency_key")]
    origin_id: String,
    text: String,
}

async fn post_catchup_opinion(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<CatchUpOpinionRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(raw_id) = id?;
    let request_id = normalize_decision_id(&raw_id)?;
    let Json(req) = body?;
    if !valid_text(&req.origin_id, 128)
        || req.text.trim().is_empty()
        || req.text.contains('\0')
        || req.text.encode_utf16().count() > 1800
    {
        return Err(Failure::INVALID);
    }
    let adk = AdkClient::from_config(&app.config);
    let cookie = verify_decision_access(&adk, request_id, &grant.agents).await?;
    let payload = json!({
        "idempotency_key": req.origin_id,
        "text": req.text,
    });
    let (status, resp_body) = adk
        .submit_decision_opinion(request_id, payload, &cookie)
        .await?;
    Ok(respond(status, resp_body))
}

#[derive(Deserialize)]
struct AgentMessagesQuery {
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    before: Option<String>,
    #[serde(default)]
    channel_id: Option<String>,
}

fn valid_optional_channel_id(raw: Option<&str>) -> Result<Option<&str>, Failure> {
    let Some(ch) = raw else {
        return Ok(None);
    };
    let trimmed = ch.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() > 128
        || trimmed.contains('\0')
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
    {
        return Err(Failure::INVALID);
    }
    Ok(Some(trimmed))
}

fn is_hangul_jamo_continuation(ch: char) -> bool {
    matches!(ch, '\u{1160}'..='\u{11FF}' | '\u{D7B0}'..='\u{D7FF}')
}

fn truncate_utf8_stem(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    let mut adjusted = end;
    while adjusted > 0
        && let Some(next_ch) = s[adjusted..].chars().next()
        && is_hangul_jamo_continuation(next_ch)
    {
        let mut prev = adjusted - 1;
        while prev > 0 && !s.is_char_boundary(prev) {
            prev -= 1;
        }
        adjusted = prev;
    }
    if adjusted > 0 {
        &s[..adjusted]
    } else {
        &s[..end]
    }
}

fn sanitize_attachment_filename(raw: &str) -> Result<String, Failure> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.contains('\0')
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.chars().any(char::is_control)
    {
        return Err(Failure::INVALID);
    }
    let mut cleaned = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_') || ch.is_alphanumeric() {
            cleaned.push(ch);
        } else {
            cleaned.push('_');
        }
    }
    let normalized = cleaned.trim_start_matches('.').trim_matches('_');
    if normalized.is_empty() || normalized == "." || normalized == ".." {
        return Err(Failure::INVALID);
    }
    let bounded = if normalized.len() <= MAX_FILENAME_BYTES {
        normalized.to_owned()
    } else if let Some((raw_stem, raw_ext)) = normalized.rsplit_once('.')
        && !raw_stem.is_empty()
        && !raw_ext.is_empty()
        && raw_ext.len() < MAX_PRESERVED_EXT_BYTES
    {
        let ext_with_dot = format!(".{raw_ext}");
        let max_stem_bytes = MAX_FILENAME_BYTES - ext_with_dot.len();
        let cut = truncate_utf8_stem(raw_stem, max_stem_bytes);
        let stem_clean = cut.trim_end_matches(['.', '_']);
        let stem = if stem_clean.is_empty() {
            cut
        } else {
            stem_clean
        };
        if stem.is_empty() {
            return Err(Failure::INVALID);
        }
        format!("{stem}{ext_with_dot}")
    } else {
        let cut = truncate_utf8_stem(normalized, MAX_FILENAME_BYTES);
        let clean = cut.trim_end_matches(['.', '_']);
        let final_str = if clean.is_empty() { cut } else { clean };
        if final_str.is_empty() {
            return Err(Failure::INVALID);
        }
        final_str.to_owned()
    };
    if bounded.is_empty() || bounded == "." || bounded == ".." {
        return Err(Failure::INVALID);
    }
    Ok(bounded)
}

fn valid_mime_type(raw: &str) -> Result<String, Failure> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > 128
        || trimmed.contains('\0')
        || trimmed.chars().any(char::is_control)
        || !trimmed.contains('/')
    {
        return Err(Failure::INVALID);
    }
    Ok(trimmed.to_owned())
}

struct SavedAttachment {
    filename: String,
    mime_type: String,
    path: PathBuf,
    size_bytes: u64,
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn decode_hex_32(raw: &str) -> Result<[u8; 32], Failure> {
    let trimmed = raw.trim();
    if trimmed.len() != 64 {
        return Err(Failure::INVALID);
    }
    let mut out = [0u8; 32];
    let bytes = trimmed.as_bytes();
    for i in 0..32 {
        let hi = (bytes[i * 2] as char)
            .to_digit(16)
            .ok_or(Failure::INVALID)?;
        let lo = (bytes[i * 2 + 1] as char)
            .to_digit(16)
            .ok_or(Failure::INVALID)?;
        out[i] = ((hi << 4) | lo) as u8;
    }
    Ok(out)
}

fn decode_percent_utf8(raw: &str) -> Result<String, Failure> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(Failure::INVALID);
            }
            let hi = (bytes[i + 1] as char)
                .to_digit(16)
                .ok_or(Failure::INVALID)?;
            let lo = (bytes[i + 2] as char)
                .to_digit(16)
                .ok_or(Failure::INVALID)?;
            out.push(((hi << 4) | lo) as u8);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| Failure::INVALID)
}

fn sha256_file(path: &std::path::Path) -> std::io::Result<([u8; 32], u64)> {
    let mut file = fs::File::open(path)?;
    let mut ctx = Context::new(&SHA256);
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let read = file.read(&mut buf)?;
        if read == 0 {
            break;
        }
        ctx.update(&buf[..read]);
        total += read as u64;
    }
    let finished = ctx.finish();
    let mut out = [0u8; 32];
    out.copy_from_slice(finished.as_ref());
    Ok((out, total))
}

fn deterministic_uploaded_prefix(
    device_key: &str,
    agent_id: &str,
    origin_id: &str,
    index: usize,
    content_digest: &[u8],
) -> String {
    let mut ctx = Context::new(&SHA256);
    ctx.update(device_key.as_bytes());
    ctx.update(&[0u8]);
    ctx.update(agent_id.as_bytes());
    ctx.update(&[0u8]);
    ctx.update(origin_id.as_bytes());
    ctx.update(&[0u8]);
    ctx.update(&(index as u64).to_be_bytes());
    ctx.update(&[0u8]);
    ctx.update(content_digest);
    let final_digest = ctx.finish();
    hex_encode(&final_digest.as_ref()[..16])
}

fn cleanup_stale_staging(staging_dir: &std::path::Path) {
    let Ok(entries) = fs::read_dir(staging_dir) else {
        return;
    };
    let cutoff = SystemTime::now().checked_sub(Duration::from_secs(24 * 3600));
    for entry in entries.flatten() {
        let Ok(meta) = entry.metadata() else { continue };
        if !meta.is_file() {
            continue;
        }
        if let (Some(cutoff), Ok(modified)) = (cutoff, meta.modified())
            && modified < cutoff
        {
            let _ = fs::remove_file(entry.path());
        }
    }
}

fn deterministic_attachment_prefix_from_digest(
    origin_id: &str,
    index: usize,
    content_digest: &[u8],
) -> String {
    let mut ctx = Context::new(&SHA256);
    ctx.update(origin_id.as_bytes());
    ctx.update(&[0u8]);
    ctx.update(&(index as u64).to_be_bytes());
    ctx.update(&[0u8]);
    ctx.update(content_digest);
    let final_digest = ctx.finish();
    hex_encode(&final_digest.as_ref()[..16])
}

fn deterministic_attachment_prefix(origin_id: &str, index: usize, bytes: &[u8]) -> String {
    let content_digest = digest(&SHA256, bytes);
    deterministic_attachment_prefix_from_digest(origin_id, index, content_digest.as_ref())
}

fn persist_attachments(
    state_dir: &std::path::Path,
    origin_id: &str,
    attachments: &[AttachmentUpload],
) -> Result<Vec<SavedAttachment>, Failure> {
    if attachments.is_empty() {
        return Ok(Vec::new());
    }
    let mut decoded_entries = Vec::with_capacity(attachments.len());
    for item in attachments {
        let filename = sanitize_attachment_filename(&item.filename)?;
        let mime_type = valid_mime_type(&item.mime_type)?;
        let bytes = BASE64_STANDARD
            .decode(item.data_base64.trim())
            .map_err(|_| Failure::INVALID)?;
        if bytes.is_empty() {
            return Err(Failure::INVALID);
        }
        decoded_entries.push((filename, mime_type, bytes));
    }
    let dir = state_dir.join("attachments");
    fs::create_dir_all(&dir).map_err(|_| Failure::INTERNAL)?;
    #[cfg(unix)]
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).map_err(|_| Failure::INTERNAL)?;

    let mut saved = Vec::with_capacity(decoded_entries.len());
    for (index, (filename, mime_type, bytes)) in decoded_entries.into_iter().enumerate() {
        let prefix = deterministic_attachment_prefix(origin_id, index, &bytes);
        let stored_name = format!("{prefix}-{filename}");
        let full_path = dir.join(&stored_name);
        if full_path.parent() != Some(dir.as_path()) {
            return Err(Failure::INVALID);
        }
        let tmp_path = dir.join(format!(".tmp-{}", Uuid::new_v4().simple()));
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let write_result = (|| -> std::io::Result<()> {
            let mut file = opts.open(&tmp_path)?;
            file.write_all(&bytes)?;
            file.flush()?;
            Ok(())
        })();
        if write_result.is_err() {
            let _ = fs::remove_file(&tmp_path);
            return Err(Failure::INTERNAL);
        }
        let link_res = fs::hard_link(&tmp_path, &full_path);
        let _ = fs::remove_file(&tmp_path);
        match link_res {
            Ok(()) => {}
            Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                let meta = fs::symlink_metadata(&full_path).map_err(|_| Failure::INTERNAL)?;
                if !meta.file_type().is_file() {
                    return Err(Failure::INTERNAL);
                }
                let expected = digest(&SHA256, &bytes);
                let (existing_sha, existing_len) =
                    sha256_file(&full_path).map_err(|_| Failure::INTERNAL)?;
                if existing_len != bytes.len() as u64
                    || existing_sha.as_slice() != expected.as_ref()
                {
                    return Err(Failure::INTERNAL);
                }
            }
            Err(_) => return Err(Failure::INTERNAL),
        }
        saved.push(SavedAttachment {
            filename,
            mime_type,
            path: full_path,
            size_bytes: bytes.len() as u64,
        });
    }
    Ok(saved)
}

fn resolve_uploaded_attachments(
    state_dir: &std::path::Path,
    device_key: &str,
    agent_id: &str,
    origin_id: &str,
    uploaded: &[UploadedAttachmentRef],
) -> Result<Vec<SavedAttachment>, Failure> {
    if uploaded.is_empty() {
        return Ok(Vec::new());
    }
    let dir = state_dir.join("attachments");
    let staging_dir = dir.join(".staging");
    let mut resolved = Vec::with_capacity(uploaded.len());
    for (index, item) in uploaded.iter().enumerate() {
        let filename = sanitize_attachment_filename(&item.filename)?;
        let mime_type = valid_mime_type(&item.mime_type)?;
        let digest_bytes = decode_hex_32(&item.sha256)?;
        let prefix =
            deterministic_uploaded_prefix(device_key, agent_id, origin_id, index, &digest_bytes);
        let expected_id = format!("{prefix}-{filename}");
        if item.attachment_id != expected_id {
            return Err(Failure::INVALID);
        }
        let committed_path = dir.join(&expected_id);
        let staged_path = staging_dir.join(&expected_id);
        if committed_path.parent() != Some(dir.as_path())
            || staged_path.parent() != Some(staging_dir.as_path())
        {
            return Err(Failure::INVALID);
        }
        let size_bytes = if let Ok(meta) = fs::symlink_metadata(&committed_path) {
            if !meta.file_type().is_file() || meta.len() == 0 {
                return Err(Failure::INVALID);
            }
            let _ = fs::remove_file(&staged_path);
            meta.len()
        } else {
            let meta = fs::symlink_metadata(&staged_path).map_err(|_| Failure::INVALID)?;
            if !meta.file_type().is_file() || meta.len() == 0 {
                return Err(Failure::INVALID);
            }
            match fs::hard_link(&staged_path, &committed_path) {
                Ok(()) => {
                    let _ = fs::remove_file(&staged_path);
                }
                Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                    let _ = fs::remove_file(&staged_path);
                }
                Err(_) => return Err(Failure::INTERNAL),
            }
            meta.len()
        };
        resolved.push(SavedAttachment {
            filename,
            mime_type,
            path: committed_path,
            size_bytes,
        });
    }
    Ok(resolved)
}

async fn upload_agent_attachment(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    mut body: Body,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let origin_id = proof::only_header(&headers, "mobile-origin-id")
        .ok_or(Failure::INVALID)?
        .to_owned();
    if !valid_text(&origin_id, 128) {
        return Err(Failure::INVALID);
    }
    let index: usize = proof::only_header(&headers, "mobile-attachment-index")
        .ok_or(Failure::INVALID)?
        .parse()
        .map_err(|_| Failure::INVALID)?;
    let raw_name =
        proof::only_header(&headers, "mobile-attachment-name").ok_or(Failure::INVALID)?;
    let decoded_name = decode_percent_utf8(raw_name)?;
    let filename = sanitize_attachment_filename(&decoded_name)?;
    let raw_mime =
        proof::only_header(&headers, header::CONTENT_TYPE.as_str()).ok_or(Failure::INVALID)?;
    let mime_type = valid_mime_type(raw_mime.split(';').next().unwrap_or(raw_mime))?;

    let dir = app.config.state_dir.join("attachments");
    let staging_dir = dir.join(".staging");
    fs::create_dir_all(&staging_dir).map_err(|_| Failure::INTERNAL)?;
    #[cfg(unix)]
    {
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
            .map_err(|_| Failure::INTERNAL)?;
        fs::set_permissions(&staging_dir, fs::Permissions::from_mode(0o700))
            .map_err(|_| Failure::INTERNAL)?;
    }
    cleanup_stale_staging(&staging_dir);

    let tmp_path = staging_dir.join(format!(".tmp-{}", Uuid::new_v4().simple()));
    let mut open_opts = tokio::fs::OpenOptions::new();
    open_opts.write(true).create_new(true);
    #[cfg(unix)]
    open_opts.mode(0o600);
    let mut file = open_opts
        .open(&tmp_path)
        .await
        .map_err(|_| Failure::INTERNAL)?;
    let guard = TempFileGuard(tmp_path.clone());

    let mut digest_ctx = Context::new(&SHA256);
    let mut total_bytes = 0u64;
    while let Some(frame_res) = body.frame().await {
        let frame = frame_res.map_err(|_| Failure::INVALID)?;
        if let Ok(chunk) = frame.into_data()
            && !chunk.is_empty()
        {
            digest_ctx.update(&chunk);
            total_bytes = total_bytes
                .checked_add(chunk.len() as u64)
                .ok_or(Failure::INVALID)?;
            file.write_all(&chunk)
                .await
                .map_err(|_| Failure::INTERNAL)?;
        }
    }
    if total_bytes == 0 {
        return Err(Failure::INVALID);
    }
    file.flush().await.map_err(|_| Failure::INTERNAL)?;
    drop(file);

    let finished = digest_ctx.finish();
    let mut sha256_bytes = [0u8; 32];
    sha256_bytes.copy_from_slice(finished.as_ref());
    let sha256_hex = hex_encode(&sha256_bytes);
    let prefix = deterministic_uploaded_prefix(&key, &agent_id, &origin_id, index, &sha256_bytes);
    let stored_name = format!("{prefix}-{filename}");
    let staged_path = staging_dir.join(&stored_name);
    let committed_path = dir.join(&stored_name);
    if staged_path.parent() != Some(staging_dir.as_path())
        || committed_path.parent() != Some(dir.as_path())
    {
        return Err(Failure::INVALID);
    }

    if committed_path.exists() {
        drop(guard);
        let verify_path = committed_path.clone();
        let (existing_sha, existing_len) =
            tokio::task::spawn_blocking(move || sha256_file(&verify_path))
                .await
                .map_err(|_| Failure::INTERNAL)?
                .map_err(|_| Failure::INTERNAL)?;
        if existing_len != total_bytes || existing_sha != sha256_bytes {
            return Err(Failure::INTERNAL);
        }
    } else {
        let link_res = fs::hard_link(&tmp_path, &staged_path);
        drop(guard);
        match link_res {
            Ok(()) => {}
            Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                let meta = fs::symlink_metadata(&staged_path).map_err(|_| Failure::INTERNAL)?;
                if !meta.file_type().is_file() {
                    return Err(Failure::INTERNAL);
                }
                let verify_path = staged_path.clone();
                let (existing_sha, existing_len) =
                    tokio::task::spawn_blocking(move || sha256_file(&verify_path))
                        .await
                        .map_err(|_| Failure::INTERNAL)?
                        .map_err(|_| Failure::INTERNAL)?;
                if existing_len != total_bytes || existing_sha != sha256_bytes {
                    return Err(Failure::INTERNAL);
                }
            }
            Err(_) => return Err(Failure::INTERNAL),
        }
    }

    Ok(respond(
        StatusCode::CREATED,
        json!({
            "attachment_id": stored_name,
            "filename": filename,
            "mime_type": mime_type,
            "size_bytes": total_bytes,
            "sha256": sha256_hex,
        }),
    ))
}

async fn get_latest_messages(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, app.now())?;
    let (_, raw) = AdkClient::from_config(&app.config)
        .fetch_last_talks()
        .await?;
    Ok(respond(
        StatusCode::OK,
        project_latest_messages(&raw, &grant.agents),
    ))
}

async fn get_agent_messages(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    query: Result<Query<AgentMessagesQuery>, axum::extract::rejection::QueryRejection>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let Query(query) = query.map_err(|_| Failure::INVALID)?;
    let channel_id = valid_optional_channel_id(query.channel_id.as_deref())?;
    let adk = AdkClient::from_config(&app.config);
    let limit = query.limit.unwrap_or(20).clamp(1, 50);
    let (_, raw) = adk
        .fetch_agent_transcripts(&agent_id, limit, query.before.as_deref(), channel_id)
        .await?;
    Ok(respond(
        StatusCode::OK,
        project_agent_messages(&raw, &agent_id),
    ))
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct AgentChannelActionRequest {
    #[serde(default)]
    channel_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SetConversationModelRequest {
    #[serde(default)]
    channel_id: Option<String>,
    model: String,
}

#[derive(Deserialize, Default)]
struct ConversationSettingsQuery {
    channel_id: Option<String>,
}

fn valid_model_selector(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return None;
    }
    if trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
    {
        Some(trimmed.to_owned())
    } else {
        None
    }
}

fn resolve_agent_channel(
    catalog: &crate::bridge::config::AgentCatalog,
    agent_id: &str,
    requested_channel_id: Option<&str>,
) -> Result<(Option<String>, String), Failure> {
    let agent = catalog.get(agent_id).ok_or(Failure::NOT_FOUND)?;
    if let Some(ch) = requested_channel_id {
        if let Some(matched) = agent.channels.iter().find(|c| c.id == ch) {
            return Ok((Some(matched.id.clone()), matched.provider.clone()));
        }
        return Err(Failure::NOT_FOUND);
    }
    if let Some(primary) = agent.channels.first() {
        return Ok((Some(primary.id.clone()), primary.provider.clone()));
    }
    Ok((None, "claude".to_owned()))
}

fn available_models_for_provider(provider: &str, current: Option<&str>) -> Vec<String> {
    let base: &[&str] = match provider {
        "codex" => &["default", "gpt-6-luna", "gpt-6.3-astra"],
        "antigravity" => &["default", "gemini-4-neon-high", "gemini-4-neon-medium"],
        _ => &["default", "opus", "sonnet", "haiku"],
    };
    let mut models: Vec<String> = base.iter().map(|s| (*s).to_owned()).collect();
    if let Some(cur) = current.map(str::trim).filter(|s| !s.is_empty())
        && !models.iter().any(|m| m.eq_ignore_ascii_case(cur))
    {
        models.push(cur.to_owned());
    }
    models
}

async fn stop_agent_reply(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let req: AgentChannelActionRequest = if body.is_empty() {
        AgentChannelActionRequest::default()
    } else {
        serde_json::from_slice(&body).map_err(|_| Failure::INVALID)?
    };
    let requested = valid_optional_channel_id(req.channel_id.as_deref())?;
    let (channel_id, _) = resolve_agent_channel(&app.catalog, &agent_id, requested)?;
    let adk = AdkClient::from_config(&app.config);
    let outcome = match channel_id.as_deref() {
        Some(ch) => adk.cancel_channel_turn(ch, None).await,
        None => adk.stop_agent_turn(&agent_id).await,
    };
    match outcome {
        Ok((_, raw)) => Ok(respond(
            StatusCode::OK,
            json!({
                "ok": true,
                "stopped": true,
                "already_idle": false,
                "channel_id": channel_id,
                "turn_id": raw.get("turn_id").and_then(Value::as_str),
            }),
        )),
        Err(Failure::NOT_FOUND) => Ok(respond(
            StatusCode::OK,
            json!({
                "ok": true,
                "stopped": false,
                "already_idle": true,
                "channel_id": channel_id,
            }),
        )),
        Err(err) => Err(err),
    }
}

async fn start_new_conversation(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let req: AgentChannelActionRequest = if body.is_empty() {
        AgentChannelActionRequest::default()
    } else {
        serde_json::from_slice(&body).map_err(|_| Failure::INVALID)?
    };
    let requested = valid_optional_channel_id(req.channel_id.as_deref())?;
    let (channel_id, _) = resolve_agent_channel(&app.catalog, &agent_id, requested)?;
    let Some(ch) = channel_id else {
        return Err(Failure::NOT_FOUND);
    };
    let adk = AdkClient::from_config(&app.config);
    let (_, raw) = adk
        .clear_channel_session(&ch, "mobile-desk new conversation")
        .await?;
    let cleared = raw.get("cleared").and_then(Value::as_bool) == Some(true);
    if !cleared {
        return Err(Failure::UPSTREAM);
    }
    Ok(respond(
        StatusCode::OK,
        json!({
            "ok": true,
            "cleared": true,
            "channel_id": ch,
            "turn_stopped": raw.get("turn_stopped").and_then(Value::as_bool).unwrap_or(false),
            "notice": raw.get("notice").and_then(Value::as_str).unwrap_or(""),
        }),
    ))
}

async fn get_conversation_settings(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    Query(query): Query<ConversationSettingsQuery>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let requested = valid_optional_channel_id(query.channel_id.as_deref())?;
    let (channel_id, mut provider) = resolve_agent_channel(&app.catalog, &agent_id, requested)?;
    let adk = AdkClient::from_config(&app.config);
    let mut current_model: Option<String> = None;
    let mut active_turn = false;
    let (sessions_ok, turn_ok) =
        match tokio::join!(adk.fetch_sessions(), adk.fetch_agent_turn(&agent_id),) {
            (Err(err), Err(_)) => return Err(err),
            (s, t) => (s.ok(), t.ok()),
        };
    if let Some((_, raw)) = sessions_ok
        && let Some(sessions) = raw.get("sessions").and_then(Value::as_array)
    {
        let matched = sessions.iter().find(|s| {
            let same_agent = s.get("agent_id").and_then(Value::as_str) == Some(agent_id.as_str());
            if !same_agent {
                return false;
            }
            match channel_id.as_deref() {
                Some(ch) => s.get("channel_id").and_then(Value::as_str) == Some(ch),
                None => true,
            }
        });
        if let Some(session) = matched {
            if let Some(p) = session
                .get("provider")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                provider = p.to_owned();
            }
            current_model = session
                .get("model")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            active_turn = session
                .get("status")
                .and_then(Value::as_str)
                .is_some_and(crate::bridge::task_events::is_active_status);
        }
    }
    if let Some((_, turn_raw)) = turn_ok {
        let turn_matches = match channel_id.as_deref() {
            Some(ch) => {
                let target = resolve_turn_watch_target(app.catalog.get(&agent_id), Some(ch));
                crate::bridge::task_events::inspect_turn_status(&turn_raw, &target).0
            }
            None => {
                crate::bridge::task_events::inspect_turn_status(
                    &turn_raw,
                    &TurnWatchTarget::AnyBase,
                )
                .0
            }
        };
        if turn_matches {
            active_turn = true;
        }
    }
    let available_models = available_models_for_provider(&provider, current_model.as_deref());
    Ok(respond(
        StatusCode::OK,
        json!({
            "agent_id": agent_id,
            "channel_id": channel_id,
            "provider": provider,
            "model": current_model,
            "available_models": available_models,
            "active_turn": active_turn,
        }),
    ))
}

async fn set_conversation_model(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<SetConversationModelRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let Json(req) = body?;
    let Some(model) = valid_model_selector(&req.model) else {
        return Err(Failure::INVALID);
    };
    let requested = valid_optional_channel_id(req.channel_id.as_deref())?;
    let (channel_id, provider) = resolve_agent_channel(&app.catalog, &agent_id, requested)?;
    let Some(ch) = channel_id else {
        return Err(Failure::NOT_FOUND);
    };
    let adk = AdkClient::from_config(&app.config);
    let (_, raw) = adk.set_channel_model(&ch, &model).await?;
    let effective_model = if model.eq_ignore_ascii_case("default") {
        None
    } else {
        Some(model)
    };
    Ok(respond(
        StatusCode::OK,
        json!({
            "ok": true,
            "agent_id": agent_id,
            "channel_id": ch,
            "provider": raw.get("provider").and_then(Value::as_str).unwrap_or(&provider),
            "model": effective_model,
            "outcome": raw.get("outcome").and_then(Value::as_str).unwrap_or("applied"),
            "notice": raw.get("notice").and_then(Value::as_str).unwrap_or(""),
        }),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AttachmentUpload {
    filename: String,
    mime_type: String,
    data_base64: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UploadedAttachmentRef {
    attachment_id: String,
    filename: String,
    mime_type: String,
    sha256: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SendAgentMessageRequest {
    #[serde(default)]
    text: String,
    origin_id: String,
    #[serde(default)]
    channel_id: Option<String>,
    #[serde(default)]
    attachments: Vec<AttachmentUpload>,
    #[serde(default)]
    uploaded_attachments: Vec<UploadedAttachmentRef>,
}

async fn post_agent_message(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<SendAgentMessageRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(agent_id) = id?;
    if !grant.agents.contains(&agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let Json(req) = body?;
    let origin_id = req.origin_id;
    let has_attachments = !req.attachments.is_empty() || !req.uploaded_attachments.is_empty();
    if !valid_text(&origin_id, 128)
        || req.text.contains('\0')
        || (!req.attachments.is_empty() && !req.uploaded_attachments.is_empty())
        || (req.text.trim().is_empty() && !has_attachments)
    {
        return Err(Failure::INVALID);
    }
    let channel_id = valid_optional_channel_id(req.channel_id.as_deref())?;
    let saved_attachments = if !req.uploaded_attachments.is_empty() {
        resolve_uploaded_attachments(
            &app.config.state_dir,
            &key,
            &agent_id,
            &origin_id,
            &req.uploaded_attachments,
        )?
    } else {
        persist_attachments(&app.config.state_dir, &origin_id, &req.attachments)?
    };
    let delivered_text = if saved_attachments.is_empty() {
        req.text.clone()
    } else {
        let mut lines = Vec::with_capacity(saved_attachments.len() + 1);
        lines.push("[첨부 파일]".to_owned());
        for item in &saved_attachments {
            lines.push(format!(
                "- {} ({}): {}",
                item.filename,
                item.mime_type,
                item.path.display()
            ));
        }
        let block = lines.join("\n");
        if req.text.trim().is_empty() {
            block
        } else {
            format!("{}\n\n{block}", req.text)
        }
    };
    let adk = AdkClient::from_config(&app.config);
    let (_, raw) = adk
        .deliver_agent_turn(&agent_id, &delivered_text, &origin_id, channel_id)
        .await?;
    if raw["ok"] != true {
        return Err(Failure::DELIVERY_UNKNOWN);
    }
    let response_turn_id = raw
        .get("turn_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let response_channel_id = raw
        .get("channel_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| channel_id.map(ToOwned::to_owned));
    let agent_info = app.catalog.get(&agent_id);
    let agent_name = agent_info
        .map(|info| info.display_name().to_owned())
        .unwrap_or_else(|| agent_id.clone());
    let watch_target = resolve_turn_watch_target(agent_info, response_channel_id.as_deref());
    app.task_events.watch_agent_turn(
        adk.clone(),
        agent_id.clone(),
        agent_name,
        response_channel_id,
        watch_target,
        response_turn_id,
    );
    let mirror_text = if saved_attachments.is_empty() {
        req.text.clone()
    } else {
        let names = saved_attachments
            .iter()
            .map(|a| a.filename.as_str())
            .collect::<Vec<_>>()
            .join(", ");
        if req.text.trim().is_empty() {
            format!("[첨부: {names}]")
        } else {
            format!("{} [첨부: {names}]", req.text)
        }
    };
    let mirrored = if app.config.mirror_discord {
        matches!(
            adk.mirror_discord_message(&agent_id, channel_id, &mirror_text)
                .await,
            Ok((st, _)) if st.is_success()
        )
    } else {
        false
    };
    let attachment_summary: Vec<Value> = saved_attachments
        .iter()
        .map(|a| {
            json!({
                "filename": a.filename,
                "mime_type": a.mime_type,
                "path": a.path.display().to_string(),
                "size_bytes": a.size_bytes,
            })
        })
        .collect();
    Ok(respond(
        StatusCode::ACCEPTED,
        json!({
            "ok": true,
            "agent_id": agent_id,
            "origin_id": origin_id,
            "turn_id": raw.get("turn_id").cloned().unwrap_or(Value::Null),
            "channel_id": raw.get("channel_id").cloned().unwrap_or(Value::Null),
            "delivery": raw.get("delivery").cloned().unwrap_or(Value::Null),
            "reason": raw.get("reason").cloned().unwrap_or(Value::Null),
            "mirrored": mirrored,
            "attachments": attachment_summary,
        }),
    ))
}

async fn list_automations(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let adk = AdkClient::from_config(&app.config);
    let (status, raw) = adk.fetch_routines().await.map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        return Err(Failure::UPSTREAM);
    }
    let projected = project_routines(
        &raw,
        &grant.agents,
        app.config.file_watch_script_ref.as_deref(),
    );
    let body = serde_json::to_value(projected).map_err(|_| Failure::INTERNAL)?;
    Ok(respond(StatusCode::OK, body))
}

async fn create_automation(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
    body: Result<Json<CreateAutomationRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Json(req) = body?;
    if !grant.agents.contains(&req.agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let payload =
        match build_create_routine_payload(&req, app.config.file_watch_script_ref.as_deref()) {
            Ok(p) => p,
            Err(err) => {
                let (st, body) = err.into_body();
                return Ok(respond(st, body));
            }
        };
    let origin_id = req
        .origin_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    if let Some(ref oid) = origin_id
        && let Some(cached) = app
            .automation_origins
            .lock()
            .map_err(|_| Failure::INTERNAL)?
            .get(&key, oid, now)
    {
        return Ok(respond(
            StatusCode::CREATED,
            json!({ "automation": cached }),
        ));
    }
    let adk = AdkClient::from_config(&app.config);
    let (status, raw) = adk
        .create_routine(payload)
        .await
        .map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        let (mapped_status, mapped_body) = map_upstream_error(status, raw);
        return Ok(respond(mapped_status, mapped_body));
    }
    let file_script_ref = app.config.file_watch_script_ref.as_deref();
    let item = extract_routine_from_response(&raw)
        .and_then(|v| project_routine(v, file_script_ref))
        .ok_or(Failure::UPSTREAM)?;
    if let Some(ref oid) = origin_id {
        app.automation_origins
            .lock()
            .map_err(|_| Failure::INTERNAL)?
            .insert(&key, oid, now, item.clone());
    }
    Ok(respond(StatusCode::CREATED, json!({ "automation": item })))
}

async fn pause_automation(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Bytes, BytesRejection>,
) -> Result<Response, Failure> {
    require_empty(body)?;
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(raw_id) = id?;
    let routine_id = normalize_routine_id(&raw_id)?;
    let adk = AdkClient::from_config(&app.config);
    let mut existing = verify_routine_access(&adk, routine_id, &grant.agents).await?;
    let (status, raw) = adk
        .pause_routine(routine_id)
        .await
        .map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        let (mapped_status, mapped_body) = map_upstream_error(status, raw);
        return Ok(respond(mapped_status, mapped_body));
    }
    let file_script_ref = app.config.file_watch_script_ref.as_deref();
    let projected = extract_routine_from_response(&raw)
        .and_then(|v| project_routine(v, file_script_ref))
        .or_else(|| {
            if let Some(obj) = existing.as_object_mut() {
                obj.insert("status".to_owned(), Value::String("paused".to_owned()));
                obj.insert("next_due_at".to_owned(), Value::Null);
            }
            project_routine(&existing, file_script_ref)
        })
        .ok_or(Failure::INTERNAL)?;
    Ok(respond(
        StatusCode::OK,
        json!({ "automation": projected, "paused": true }),
    ))
}

async fn resume_automation(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    body: Result<Bytes, BytesRejection>,
) -> Result<Response, Failure> {
    require_empty(body)?;
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(raw_id) = id?;
    let routine_id = normalize_routine_id(&raw_id)?;
    let adk = AdkClient::from_config(&app.config);
    let mut existing = verify_routine_access(&adk, routine_id, &grant.agents).await?;
    let (status, raw) = adk
        .resume_routine(routine_id)
        .await
        .map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        let (mapped_status, mapped_body) = map_upstream_error(status, raw);
        return Ok(respond(mapped_status, mapped_body));
    }
    let file_script_ref = app.config.file_watch_script_ref.as_deref();
    let projected = extract_routine_from_response(&raw)
        .and_then(|v| project_routine(v, file_script_ref))
        .or_else(|| {
            if let Some(obj) = existing.as_object_mut() {
                obj.insert("status".to_owned(), Value::String("enabled".to_owned()));
                obj.insert("pause_reason".to_owned(), Value::Null);
            }
            project_routine(&existing, file_script_ref)
        })
        .ok_or(Failure::INTERNAL)?;
    Ok(respond(
        StatusCode::OK,
        json!({ "automation": projected, "paused": false }),
    ))
}

async fn delete_automation(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    id: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(raw_id) = id?;
    let routine_id = normalize_routine_id(&raw_id)?;
    let adk = AdkClient::from_config(&app.config);
    verify_routine_access(&adk, routine_id, &grant.agents).await?;
    let (status, raw) = adk
        .detach_routine(routine_id)
        .await
        .map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        let (mapped_status, mapped_body) = map_upstream_error(status, raw);
        return Ok(respond(mapped_status, mapped_body));
    }
    Ok(respond(
        StatusCode::OK,
        json!({ "deleted": true, "id": routine_id }),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StartCallRequest {
    agent_id: String,
    #[serde(default)]
    channel_id: Option<String>,
    #[serde(default)]
    control_addresses: Vec<SocketAddr>,
    #[serde(default)]
    call_instruction_packet: Option<String>,
    #[serde(default)]
    actions: Option<CallActions>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
}

async fn start_call(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
    body: Result<Json<StartCallRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let (grant, only) = {
        let mut store = app.store.lock().map_err(|_| Failure::INTERNAL)?;
        let grant = store.versioned_grant(&key, version, now)?;
        (grant, store.list_grants(now).len() == 1)
    };
    let Json(req) = body?;
    if !grant.agents.contains(&req.agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    let requested = valid_optional_channel_id(req.channel_id.as_deref())?;
    let (channel_id, _) = resolve_agent_channel(&app.catalog, &req.agent_id, requested)?;
    let session = CallSession::start(
        grant.grant_version,
        req.agent_id.clone(),
        CallStartOptions {
            channel_id,
            device: CallDevice {
                addresses: req.control_addresses,
                only,
            },
            call_instruction_packet: req.call_instruction_packet,
            actions: req.actions,
            model: req.model,
            effort: req.effort,
        },
        Arc::clone(&app.config),
        Arc::clone(&app.catalog),
    )
    .await?;
    let call_id = session.call_id;
    app.calls.insert(Arc::clone(&session)).await;
    let grant_still_valid = {
        let mut store = app.store.lock().map_err(|_| Failure::INTERNAL)?;
        store
            .versioned_grant(&key, version, app.now())
            .is_ok_and(|current| {
                current.grant_version == grant.grant_version
                    && current.agents.contains(&req.agent_id)
            })
    };
    if !grant_still_valid {
        let _ = app
            .calls
            .remove_for_grant(call_id, grant.grant_version)
            .await;
        session.teardown("grant_revoked").await;
        return Err(Failure::UNAUTHORIZED);
    }
    Ok(respond(
        StatusCode::CREATED,
        json!({
            "call_id": call_id.simple().to_string(),
            "agent_id": req.agent_id,
            "status": "ready",
        }),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TurnRequest {
    origin_id: String,
    text: String,
}

async fn submit_turn(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    call_id: Result<Path<Uuid>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<TurnRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(call_id) = call_id?;
    let session = app
        .calls
        .get_for_grant(call_id, grant.grant_version)
        .await?;
    let Json(TurnRequest { origin_id, text }) = body?;
    if !valid_text(&origin_id, 128) || !valid_text(&text, 4096) {
        return Err(Failure::INVALID);
    }
    let receipt = session.submit_turn(origin_id, text).await?;
    let mut payload = json!({
        "turn_id": receipt.turn_id.simple().to_string(),
        "call_id": call_id.simple().to_string(),
        "origin_id": receipt.origin_id,
        "steered": receipt.steered,
        "stopped": receipt.stopped,
    });
    if let Some(ack_text) = receipt.ack_text {
        payload["ack_text"] = Value::String(ack_text);
    }
    Ok(respond(StatusCode::ACCEPTED, payload))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CallContextRequest {
    event_id: String,
    #[serde(default)]
    agent: String,
    #[serde(default)]
    kind: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    summary: String,
}

async fn append_call_context(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    call_id: Result<Path<Uuid>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<CallContextRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(call_id) = call_id?;
    let session = app
        .calls
        .get_for_grant(call_id, grant.grant_version)
        .await?;
    let Json(req) = body?;
    if !valid_text(&req.event_id, 256)
        || req.agent.contains('\0')
        || req.kind.contains('\0')
        || req.title.contains('\0')
        || req.summary.contains('\0')
    {
        return Err(Failure::INVALID);
    }
    let accepted = session
        .append_completed_task(CompletedTaskContext {
            event_id: req.event_id,
            agent: req.agent,
            kind: req.kind,
            title: req.title,
            summary: req.summary,
        })
        .await?;
    Ok(respond(
        StatusCode::OK,
        json!({
            "ok": true,
            "accepted": accepted,
        }),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ActionResultRequest {
    succeeded: bool,
    text: String,
}

async fn finish_call_action(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    path: Result<Path<(Uuid, String)>, PathRejection>,
    headers: HeaderMap,
    body: Result<Json<ActionResultRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path((call_id, action_id)) = path?;
    let session = app
        .calls
        .get_for_grant(call_id, grant.grant_version)
        .await?;
    let Json(req) = body?;
    let accepted = session
        .finish_action(&action_id, req.succeeded, &req.text)
        .await;
    Ok(respond(
        StatusCode::OK,
        json!({ "ok": true, "accepted": accepted }),
    ))
}

async fn call_events(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    call_id: Result<Path<Uuid>, PathRejection>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(call_id) = call_id?;
    let session = app
        .calls
        .get_for_grant(call_id, grant.grant_version)
        .await?;
    let after_seq =
        proof::only_header(&headers, "last-event-id").and_then(|v| v.parse::<u64>().ok());
    let (history, rx, close_rx, subscriber_guard) = session.subscribe(after_seq).await;
    let updates = app.revocations.list.subscribe();
    let clock = app.clock;
    let combined = stream::unfold(
        (history.into_iter(), rx, close_rx, updates, subscriber_guard),
        move |(mut history, mut rx, mut closed, mut updates, guard)| {
            let clock = clock.clone();
            async move {
                loop {
                    let ev = if let Some(ev) = history.next() {
                        ev
                    } else if *closed.borrow() {
                        match rx.try_recv() {
                            Ok(ev) => ev,
                            Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => continue,
                            Err(_) => return None,
                        }
                    } else {
                        tokio::select! {
                            result = closed.changed() => {
                                result.ok()?;
                                continue;
                            }
                            result = rx.recv() => match result {
                                Ok(ev) => ev,
                                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                                Err(_) => return None,
                            }
                        }
                    };
                    let terminal = ev.event == "stopped"
                        && matches!(
                            ev.data["reason"].as_str(),
                            Some(
                                CHECK_TIMEOUT
                                    | "grant_revoked"
                                    | "call_deleted"
                                    | "server_shutdown"
                                    | "idle_timeout"
                                    | "replaced_by_new_call"
                            )
                        );
                    while !terminal && !*closed.borrow() && !updates.borrow().fresh(clock()) {
                        tokio::select! {
                            result = updates.changed() => result.ok()?,
                            result = closed.changed() => result.ok()?,
                        }
                    }
                    if !terminal && *closed.borrow() {
                        continue;
                    }
                    let item = Ok::<Event, Infallible>(
                        Event::default()
                            .id(ev.seq.to_string())
                            .event(ev.event)
                            .data(ev.data.to_string()),
                    );
                    return Some((item, (history, rx, closed, updates, guard)));
                }
            }
        },
    );
    let sse = Sse::new(combined).keep_alive(KeepAlive::new().interval(Duration::from_secs(15)));
    let mut response = sse.into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    Ok(response)
}

#[derive(Deserialize, Default)]
struct TaskEventsQuery {
    in_call: Option<u8>,
    watch_agent: Option<String>,
    watch_channel: Option<String>,
    watch_turn: Option<String>,
}

#[derive(Deserialize)]
struct AckTaskEventRequest {
    id: String,
}

fn resolve_turn_watch_target(
    agent_info: Option<&crate::bridge::config::AgentInfo>,
    channel_id: Option<&str>,
) -> TurnWatchTarget {
    let Some(ch) = channel_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return TurnWatchTarget::AnyBase;
    };
    if let Some(provider) = agent_info.and_then(|info| info.base_channel_provider(ch)) {
        TurnWatchTarget::BaseChannel {
            provider: provider.to_owned(),
        }
    } else {
        TurnWatchTarget::Thread(ch.to_owned())
    }
}

async fn task_events_stream(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    Query(query): Query<TaskEventsQuery>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let after_seq =
        proof::only_header(&headers, "last-event-id").and_then(|v| v.parse::<u64>().ok());
    let in_call = query.in_call == Some(1);
    let (mut history, rx, guard) = app.task_events.subscribe(&key, after_seq, in_call);
    if let Some(agent_id) = query
        .watch_agent
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        && grant.agents.iter().any(|id| id == agent_id)
        && let Some(agent_info) = app.catalog.get(agent_id)
    {
        if let Some(existing) = app.task_events.recent_turn_event(
            agent_id,
            query.watch_channel.as_deref(),
            query.watch_turn.as_deref(),
        ) {
            if !history.iter().any(|ev| ev.event_id == existing.event_id) {
                history.push(existing);
            }
        } else {
            let adk = AdkClient::from_config(&app.config);
            let agent_name = agent_info.display_name().to_owned();
            let watch_target =
                resolve_turn_watch_target(Some(agent_info), query.watch_channel.as_deref());
            app.task_events.watch_agent_turn(
                adk,
                agent_id.to_owned(),
                agent_name,
                query.watch_channel.clone(),
                watch_target,
                query.watch_turn.clone(),
            );
        }
    }
    let updates = app.revocations.list.subscribe();
    let clock = app.clock;
    let store = Arc::clone(&app.store);
    let grant_version_str = grant.grant_version.simple().to_string();
    let device_key = key.clone();
    let emitted_seqs: std::collections::HashSet<u64> = std::collections::HashSet::new();
    let combined = stream::unfold(
        (
            history.into_iter(),
            rx,
            updates,
            guard,
            grant,
            store,
            device_key,
            grant_version_str,
            emitted_seqs,
        ),
        move |(
            mut history,
            mut rx,
            mut updates,
            guard,
            grant,
            store,
            device_key,
            grant_version_str,
            mut emitted_seqs,
        )| {
            let clock = clock.clone();
            async move {
                loop {
                    let remaining_secs = grant.expires_at.saturating_sub(clock());
                    if remaining_secs <= 0 {
                        return None;
                    }
                    let ev = if let Some(ev) = history.next() {
                        ev
                    } else {
                        tokio::select! {
                            _ = tokio::time::sleep(Duration::from_secs(remaining_secs as u64)) => {
                                return None;
                            }
                            changed = updates.changed() => {
                                changed.ok()?;
                                if !updates.borrow().allows_device(&device_key) {
                                    return None;
                                }
                                continue;
                            }
                            result = rx.recv() => match result {
                                Ok(ev) => ev,
                                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                                Err(_) => return None,
                            }
                        }
                    };
                    if !emitted_seqs.insert(ev.seq) {
                        continue;
                    }
                    if !ev.agent_id.is_empty() && !grant.agents.iter().any(|id| id == &ev.agent_id)
                    {
                        continue;
                    }
                    while !updates.borrow().fresh(clock()) {
                        let remaining_secs = grant.expires_at.saturating_sub(clock());
                        if remaining_secs <= 0 {
                            return None;
                        }
                        tokio::select! {
                            _ = tokio::time::sleep(Duration::from_secs(remaining_secs as u64)) => {
                                return None;
                            }
                            changed = updates.changed() => {
                                changed.ok()?;
                            }
                        }
                    }
                    if !updates.borrow().allows_device(&device_key) {
                        return None;
                    }
                    let grant_still_valid = store
                        .lock()
                        .ok()
                        .and_then(|mut s| {
                            s.versioned_grant(&device_key, Some(&grant_version_str), clock())
                                .ok()
                        })
                        .is_some();
                    if !grant_still_valid {
                        return None;
                    }
                    if let Ok(data) = serde_json::to_string(&ev) {
                        let item = Ok::<Event, Infallible>(
                            Event::default()
                                .id(ev.seq.to_string())
                                .event("task_finished")
                                .data(data),
                        );
                        return Some((
                            item,
                            (
                                history,
                                rx,
                                updates,
                                guard,
                                grant,
                                store,
                                device_key,
                                grant_version_str,
                                emitted_seqs,
                            ),
                        ));
                    }
                }
            }
        },
    );
    let sse = Sse::new(combined).keep_alive(KeepAlive::new().interval(Duration::from_secs(15)));
    let mut response = sse.into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, "no-store".parse().unwrap());
    Ok(response)
}

async fn ack_task_event(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    headers: HeaderMap,
    payload: Result<Json<AckTaskEventRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Json(req) = payload.map_err(|_| Failure::INVALID)?;
    let id = req.id.trim();
    if id.is_empty() || id.len() > 256 || id.chars().any(char::is_control) {
        return Err(Failure::INVALID);
    }
    let Some(agent_id) = app.task_events.event_agent_id(id) else {
        return Err(Failure::NOT_FOUND);
    };
    if !agent_id.is_empty() && !grant.agents.iter().any(|allowed| allowed == &agent_id) {
        return Err(Failure(StatusCode::FORBIDDEN, "forbidden"));
    }
    let _ = app.task_events.ack(&key, id);
    Ok(respond(StatusCode::OK, json!({ "ok": true })))
}

#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct StopCallRequest {
    #[serde(default)]
    text: Option<String>,
}

async fn stop_call(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    call_id: Result<Path<Uuid>, PathRejection>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(call_id) = call_id?;
    let session = app
        .calls
        .get_for_grant(call_id, grant.grant_version)
        .await?;
    let req: StopCallRequest = if body.is_empty() {
        StopCallRequest::default()
    } else {
        serde_json::from_slice(&body).map_err(|_| Failure::INVALID)?
    };
    session.stop_for_owner(req.text.as_deref()).await;
    Ok(respond(
        StatusCode::OK,
        json!({
            "stopped": true,
            "call_id": call_id.simple().to_string(),
        }),
    ))
}

async fn delete_call(
    State(app): State<BridgeApp>,
    Extension(DeviceKey(key)): Extension<DeviceKey>,
    call_id: Result<Path<Uuid>, PathRejection>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    let now = app.now();
    let version = proof::only_header(&headers, "mobile-grant-version");
    let grant = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .versioned_grant(&key, version, now)?;
    let Path(call_id) = call_id?;
    let session = app
        .calls
        .remove_for_grant(call_id, grant.grant_version)
        .await?;
    session.teardown("call_deleted").await;
    Ok(respond(
        StatusCode::OK,
        json!({
            "deleted": true,
            "call_id": call_id.simple().to_string(),
        }),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovalRequest {
    display_code: String,
    agents: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DenialRequest {
    display_code: String,
}

async fn owner_list_pairings(State(app): State<BridgeApp>) -> Result<Response, Failure> {
    let now = app.now();
    let rows = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .list_pairings(now);
    let pairings: Vec<Value> = rows
        .into_iter()
        .map(|(id, key_thumbprint, approved, expires_in)| {
            json!({
                "pairing_id": id.simple().to_string(),
                "key_thumbprint": key_thumbprint,
                "state": if approved { "approved" } else { "pending" },
                "expires_in": expires_in,
            })
        })
        .collect();
    Ok(respond(StatusCode::OK, json!({ "pairings": pairings })))
}

async fn owner_approve_pairing(
    State(app): State<BridgeApp>,
    id: Result<Path<Uuid>, PathRejection>,
    body: Result<Json<ApprovalRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let Path(id) = id?;
    let Json(ApprovalRequest {
        display_code,
        agents,
    }) = body?;
    let known = app.catalog.known_ids();
    let now = app.now();
    app.store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .approve_pairing(id, &display_code, agents, &known, now)?;
    Ok(respond(StatusCode::OK, json!({ "approved": true })))
}

async fn owner_deny_pairing(
    State(app): State<BridgeApp>,
    id: Result<Path<Uuid>, PathRejection>,
    body: Result<Json<DenialRequest>, JsonRejection>,
) -> Result<Response, Failure> {
    let Path(id) = id?;
    let Json(DenialRequest { display_code }) = body?;
    let now = app.now();
    app.store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .deny_pairing(id, &display_code, now)?;
    Ok(respond(StatusCode::OK, json!({ "denied": true })))
}

async fn owner_list_grants(State(app): State<BridgeApp>) -> Result<Response, Failure> {
    let now = app.now();
    let rows = app
        .store
        .lock()
        .map_err(|_| Failure::INTERNAL)?
        .list_grants(now);
    let grants: Vec<Value> = rows
        .into_iter()
        .map(|(version, key_thumbprint, agents, expires_in)| {
            json!({
                "grant_version": version.simple().to_string(),
                "key_thumbprint": key_thumbprint,
                "agents": agents,
                "expires_in": expires_in,
            })
        })
        .collect();
    Ok(respond(StatusCode::OK, json!({ "grants": grants })))
}

async fn owner_revoke_grant(
    State(app): State<BridgeApp>,
    version: Result<Path<Uuid>, PathRejection>,
) -> Result<Response, Failure> {
    let Path(version) = version?;
    app.revoke_grant(version).await
}

async fn owner_list_agents(State(app): State<BridgeApp>) -> Result<Response, Failure> {
    let agents: Vec<Value> = app
        .catalog
        .all()
        .into_iter()
        .map(|info| {
            json!({
                "id": info.id,
                "name": info.name,
                "name_ko": info.name_ko,
                "display_name": info.display_name(),
                "avatar_emoji": info.avatar_emoji,
                "channels": info.channels,
            })
        })
        .collect();
    Ok(respond(StatusCode::OK, json!({ "agents": agents })))
}

async fn wait_shutdown_signal() {
    let mut sigterm =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();
    match sigterm.as_mut() {
        Some(term) => {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = term.recv() => {}
            }
        }
        None => {
            let _ = tokio::signal::ctrl_c().await;
        }
    }
}

pub async fn serve(app: BridgeApp) -> Result<(), String> {
    if !app.config.owner_bind.ip().is_loopback() {
        return Err("owner_bind must be a loopback address".to_owned());
    }
    let _ = app.refresh_revocations().await;
    let device_listener = tokio::net::TcpListener::bind(app.config.device_bind)
        .await
        .map_err(|err| format!("failed binding device listener: {err}"))?;
    let owner_listener = tokio::net::TcpListener::bind(app.config.owner_bind)
        .await
        .map_err(|err| format!("failed binding owner listener: {err}"))?;

    let device_router = app.device_router();
    let owner_router = app.owner_router();
    let shutdown_calls = Arc::clone(&app.calls);
    let reaper_app = app.clone();

    let (stop_tx, _) = tokio::sync::broadcast::channel::<()>(1);
    let mut stop_dev = stop_tx.subscribe();
    let mut stop_own = stop_tx.subscribe();
    let mut stop_reaper = stop_tx.subscribe();
    let mut stop_refresh = stop_tx.subscribe();
    let refresh_app = app.clone();
    let refresh_task = tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                _ = stop_refresh.recv() => break,
                _ = tick.tick() => { let _ = refresh_app.refresh_revocations().await; }
            }
        }
    });

    let reaper_task = tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(1));
        loop {
            tokio::select! {
                biased;
                _ = stop_reaper.recv() => break,
                _ = interval.tick() => {
                    reaper_app.enforce_call_timeout().await;
                    reaper_app.cleanup_expired_grants().await;
                }
            }
        }
    });

    let notifier_task = spawn_notifier(
        Arc::clone(&app.config),
        Arc::clone(&app.catalog),
        Arc::clone(&app.clock),
        app.revocations.list.subscribe(),
        Arc::clone(&app.task_events),
        Arc::clone(&app.routine_answers),
        stop_tx.subscribe(),
    );

    let signal_task = tokio::spawn(async move {
        wait_shutdown_signal().await;
        shutdown_calls.shutdown_all().await;
        let _ = stop_tx.send(());
    });

    let device_srv =
        axum::serve(device_listener, device_router).with_graceful_shutdown(async move {
            let _ = stop_dev.recv().await;
        });
    let owner_srv = axum::serve(owner_listener, owner_router).with_graceful_shutdown(async move {
        let _ = stop_own.recv().await;
    });

    let res = tokio::try_join!(device_srv, owner_srv)
        .map(|_| ())
        .map_err(|err| format!("server error: {err}"));
    signal_task.abort();
    reaper_task.abort();
    refresh_task.abort();
    if let Some(task) = notifier_task {
        task.abort();
    }
    app.calls.shutdown_all().await;
    res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_filename_preserves_extension_for_long_korean_nfc_and_nfd() {
        let nfc_long = format!("{}.png", "가".repeat(60));
        let sanitized_nfc = sanitize_attachment_filename(&nfc_long).unwrap();
        assert!(sanitized_nfc.len() <= MAX_FILENAME_BYTES);
        assert!(sanitized_nfc.ends_with(".png"));
        assert!(sanitized_nfc.len() > 4);

        let nfd_syllable = "\u{1112}\u{1161}\u{11AB}";
        let nfd_long = format!("{}.pdf", nfd_syllable.repeat(30));
        let sanitized_nfd = sanitize_attachment_filename(&nfd_long).unwrap();
        assert!(sanitized_nfd.len() <= MAX_FILENAME_BYTES);
        assert!(sanitized_nfd.ends_with(".pdf"));
        let stem = sanitized_nfd.strip_suffix(".pdf").unwrap();
        assert!(!stem.is_empty());
        assert_eq!(stem.len() % nfd_syllable.len(), 0);
        assert!(stem.chars().next().is_some_and(|c| c == '\u{1112}'));

        let ascii_long = format!("{}.jpeg", "report_2026_".repeat(20));
        let sanitized_ascii = sanitize_attachment_filename(&ascii_long).unwrap();
        assert!(sanitized_ascii.len() <= MAX_FILENAME_BYTES);
        assert!(sanitized_ascii.ends_with(".jpeg"));
    }

    #[test]
    fn percent_decode_and_hex_validate_properly() {
        assert_eq!(
            decode_percent_utf8("hello%20world.pdf").unwrap(),
            "hello world.pdf"
        );
        assert_eq!(
            decode_percent_utf8("%EB%B3%B4%EA%B3%A0%EC%84%9C.png").unwrap(),
            "보고서.png"
        );
        assert!(decode_percent_utf8("bad%2").is_err());
        assert!(decode_hex_32(&"a".repeat(64)).is_ok());
        assert!(decode_hex_32("short").is_err());
    }
}
