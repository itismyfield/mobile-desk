use crate::bridge::adk::request_json;
use crate::bridge::config::BridgeConfig;
use crate::bridge::reply::Failure;
use crate::bridge::server::BridgeApp;
use axum::http::{Method, StatusCode};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::sync::{Mutex, watch};

const BRIDGE: &str = "/api/mobile/v2/bridge";
const HTTP_TIMEOUT: Duration = Duration::from_secs(2);
const POLL_SECONDS: i64 = 30;
const STALE_SECONDS: i64 = 45;
const CALL_TIMEOUT_SECONDS: i64 = 600;
const UNAVAILABLE: Failure = Failure(StatusCode::SERVICE_UNAVAILABLE, "revocation_unavailable");
pub const CHECK_TIMEOUT: &str = "revocation_check_timeout";
pub const PARTIAL_REVOKE: &str = "이 컴퓨터의 연결만 끊었다. 대시보드에서도 해제해야 한다";

#[derive(Deserialize)]
struct KeyStatus {
    allow: bool,
}

#[derive(Deserialize)]
struct RevokeReply {
    revoked: bool,
    device_id: serde_json::Value,
}

#[derive(Default, Deserialize)]
pub(crate) struct Revocations {
    link_required: bool,
    linked: HashSet<String>,
    ended: HashSet<String>,
    #[serde(skip)]
    pub(crate) fetched_at: Option<i64>,
    #[serde(skip)]
    unsaved: bool,
    #[serde(skip)]
    unchecked: bool,
}

fn valid_thumbprint(key: &str) -> bool {
    key.len() == 43 && URL_SAFE_NO_PAD.decode(key).is_ok_and(|raw| raw.len() == 32)
}

impl Revocations {
    pub(crate) fn block(&mut self, key: &str) {
        self.ended.insert(key.to_owned());
    }

    fn denies(&self, key: &str) -> bool {
        self.ended.contains(key) || (self.link_required && !self.linked.contains(key))
    }

    fn age(&self, now: i64) -> i64 {
        self.fetched_at
            .map_or(i64::MAX, |at| now.saturating_sub(at))
    }

    pub(crate) fn fresh(&self, now: i64) -> bool {
        self.unchecked || (!self.unsaved && self.age(now) <= STALE_SECONDS)
    }

    pub(crate) fn allows_device(&self, key: &str) -> bool {
        self.unchecked || !self.denies(key)
    }

    pub(crate) fn allows_notification(&self, key: Option<&str>) -> bool {
        match key {
            Some(key) => valid_thumbprint(key) && !self.denies(key),
            None => !self.link_required,
        }
    }
}

pub(crate) struct RevocationState {
    pub list: watch::Sender<Revocations>,
    refresh: Mutex<()>,
    retry: AtomicBool,
}

impl RevocationState {
    pub fn new(checked: bool) -> Self {
        Self {
            list: watch::Sender::new(Revocations {
                unchecked: !checked,
                ..Default::default()
            }),
            refresh: Mutex::new(()),
            retry: AtomicBool::new(false),
        }
    }
}

async fn request<T: DeserializeOwned>(
    config: &BridgeConfig,
    method: Method,
    path: &str,
) -> Result<T, Failure> {
    let base = config
        .device_status_base_url
        .as_deref()
        .ok_or(UNAVAILABLE)?;
    let headers = [("cache-control", "no-store".to_owned())];
    let (status, _, body) = tokio::time::timeout(
        HTTP_TIMEOUT,
        request_json(
            base,
            method,
            path,
            None,
            &headers,
            config.adk_token.as_deref(),
        ),
    )
    .await
    .map_err(|_| UNAVAILABLE)?
    .map_err(|_| UNAVAILABLE)?;
    if status != StatusCode::OK {
        return Err(UNAVAILABLE);
    }
    serde_json::from_value(body).map_err(|_| UNAVAILABLE)
}

impl BridgeApp {
    async fn purge_keys(&self, denied: impl Fn(&str) -> bool) -> Result<(), Failure> {
        let (removed, saved) = self
            .store
            .lock()
            .map_err(|_| UNAVAILABLE)?
            .purge_keys(denied);
        for version in removed {
            self.calls.kill_grant_calls(version).await;
        }
        if saved.is_err() {
            self.revocations
                .list
                .send_modify(|list| list.unsaved = true);
            self.revocations.retry.store(true, Ordering::Release);
            return Err(UNAVAILABLE);
        }
        Ok(())
    }

    pub async fn enforce_call_timeout(&self) {
        let timed_out = {
            let list = self.revocations.list.borrow();
            list.fetched_at.is_some() && list.age(self.now()) >= CALL_TIMEOUT_SECONDS
        };
        if timed_out {
            self.calls.end_all(CHECK_TIMEOUT).await;
        }
    }

    fn checks_devices(&self) -> bool {
        self.config.device_status_base_url.is_some()
    }

    pub async fn refresh_revocations(&self) -> Result<(), Failure> {
        if !self.checks_devices() {
            return Ok(());
        }
        let state = &self.revocations;
        let _guard = state.refresh.lock().await;
        self.enforce_call_timeout().await;
        if !state.retry.swap(false, Ordering::AcqRel)
            && state.list.borrow().age(self.now()) < POLL_SECONDS
        {
            return Ok(());
        }
        let result = self.reconcile_revocations().await;
        if result.is_err() {
            state.retry.store(true, Ordering::Release);
        }
        result
    }

    async fn reconcile_revocations(&self) -> Result<(), Failure> {
        let mut list: Revocations =
            request(&self.config, Method::GET, &format!("{BRIDGE}/revocations")).await?;
        if !list
            .linked
            .iter()
            .chain(&list.ended)
            .all(|key| valid_thumbprint(key))
        {
            return Err(UNAVAILABLE);
        }
        self.purge_keys(|key| list.denies(key)).await?;
        self.enforce_call_timeout().await;
        list.fetched_at = Some(self.now());
        self.revocations.list.send_replace(list);
        Ok(())
    }

    pub(crate) async fn check_device_status(&self, key: &str) -> Result<(), Failure> {
        if !self.checks_devices() {
            return Ok(());
        }
        let status: KeyStatus = request(&self.config, Method::GET, &format!("{BRIDGE}/keys/{key}"))
            .await
            .inspect_err(|_| self.revocations.retry.store(true, Ordering::Release))?;
        if !status.allow {
            let _guard = self.revocations.refresh.lock().await;
            self.revocations.list.send_modify(|list| {
                list.block(key);
            });
            self.purge_keys(|candidate| candidate == key).await?;
            return Err(Failure::UNAUTHORIZED);
        }
        if self.revocations.retry.load(Ordering::Acquire)
            || !self.revocations.list.borrow().fresh(self.now())
        {
            let _ = self.refresh_revocations().await;
        }
        if !self.revocations.list.borrow().fresh(self.now()) {
            return Err(UNAVAILABLE);
        }
        Ok(())
    }

    pub(crate) async fn revoke_server_key(&self, key: &str) -> Result<(), Failure> {
        if !self.checks_devices() {
            return Ok(());
        }
        if !valid_thumbprint(key) {
            return Err(UNAVAILABLE);
        }
        let reply: RevokeReply = request(
            &self.config,
            Method::POST,
            &format!("{BRIDGE}/keys/{key}/revoke"),
        )
        .await?;
        if !matches!(
            (reply.revoked, reply.device_id),
            (false, serde_json::Value::Null) | (true, serde_json::Value::String(_))
        ) {
            return Err(UNAVAILABLE);
        }
        Ok(())
    }
}
