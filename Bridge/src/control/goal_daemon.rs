use crate::control::apns::{
    APNS_MIN_UPDATE_INTERVAL_MS, APNS_STALE_AFTER_SECS, APNS_START_COOLDOWN_MS, ApnsClient,
    ApnsError, LiveActivityEventKind, token_hash_hex,
};
use crate::control::goal::{
    ProxyActivityTokensResponse, ProxyGoalPayload, fetch_proxy_activity_tokens, send_proxy_goal,
    validate_goal,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{Mutex, Notify};

const DAEMON_CLIENT_TIMEOUT: Duration = Duration::from_secs(2);
const DAEMON_FIRE_AND_FORGET_TIMEOUT: Duration = Duration::from_millis(150);
const DAEMON_WAIT_TIMEOUT: Duration = Duration::from_secs(15);
const TOKEN_POLL_INTERVAL: Duration = Duration::from_millis(500);
const TOKEN_POLL_ATTEMPTS: usize = 6;
const DEFAULT_HEALTH_POLL_INTERVAL: Duration = Duration::from_secs(5);
const DEFAULT_DISCONNECT_GRACE: Duration = Duration::from_secs(15);
const DEFAULT_TOKEN_FALLBACK_TIMEOUT: Duration = Duration::from_secs(10);
const TOKEN_WAIT_POLL_INTERVAL: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum GoalDaemonRequest {
    Set {
        goal: String,
        #[serde(default)]
        wait: bool,
    },
    Clear {
        #[serde(default)]
        wait: bool,
    },
    Status,
    Stop,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GoalDaemonReply {
    pub ok: bool,
    #[serde(default)]
    pub queued: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepted: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub apns_unique_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cleared: Option<bool>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ActiveTransport {
    Apns,
    Proxy,
}

#[derive(Default)]
struct GoalWorkerState {
    desired: Option<(DesiredAction, u64)>,
    last_sent_goal: Option<String>,
    last_sent_at: Option<Instant>,
    last_start_at: Option<Instant>,
    active_transport: Option<ActiveTransport>,
    active_bundle_id: String,
    cached_start_token: String,
    cached_activity_token: String,
    cached_environment: String,
    ended_token_hash: String,
    pending_end: bool,
    fallback_proxy_shown: bool,
    pending_goal_for_late_token: Option<String>,
    disconnected_since: Option<Instant>,
    in_flight_set: bool,
    last_outcome: Option<GoalDaemonReply>,
    generation: u64,
    completed_generation: u64,
    shutting_down: bool,
}

#[derive(Clone, PartialEq, Eq)]
enum DesiredAction {
    Set(String),
    Clear,
}

pub struct GoalDaemon {
    proxy_addr: String,
    proxy_token: String,
    apns: Option<Arc<ApnsClient>>,
    min_update_interval: Duration,
    health_poll_interval: Duration,
    disconnect_grace: Duration,
    token_fallback_timeout: Duration,
    state: Arc<Mutex<GoalWorkerState>>,
    wake: Arc<Notify>,
    done: Arc<Notify>,
}

impl GoalDaemon {
    pub fn new(
        proxy_addr: String,
        proxy_token: String,
        apns: Option<ApnsClient>,
        min_update_interval: Duration,
    ) -> Arc<Self> {
        Self::with_monitoring(
            proxy_addr,
            proxy_token,
            apns,
            min_update_interval,
            DEFAULT_HEALTH_POLL_INTERVAL,
            DEFAULT_DISCONNECT_GRACE,
        )
    }

    pub fn with_monitoring(
        proxy_addr: String,
        proxy_token: String,
        apns: Option<ApnsClient>,
        min_update_interval: Duration,
        health_poll_interval: Duration,
        disconnect_grace: Duration,
    ) -> Arc<Self> {
        Self::with_timeouts(
            proxy_addr,
            proxy_token,
            apns,
            min_update_interval,
            health_poll_interval,
            disconnect_grace,
            DEFAULT_TOKEN_FALLBACK_TIMEOUT,
        )
    }

    pub fn with_timeouts(
        proxy_addr: String,
        proxy_token: String,
        apns: Option<ApnsClient>,
        min_update_interval: Duration,
        health_poll_interval: Duration,
        disconnect_grace: Duration,
        token_fallback_timeout: Duration,
    ) -> Arc<Self> {
        Arc::new(Self {
            proxy_addr,
            proxy_token,
            apns: apns.map(Arc::new),
            min_update_interval,
            health_poll_interval,
            disconnect_grace,
            token_fallback_timeout,
            state: Arc::new(Mutex::new(GoalWorkerState::default())),
            wake: Arc::new(Notify::new()),
            done: Arc::new(Notify::new()),
        })
    }

    pub fn spawn_worker(self: &Arc<Self>) -> tokio::task::JoinHandle<()> {
        let daemon = self.clone();
        tokio::spawn(async move {
            daemon.worker_loop().await;
        })
    }

    async fn enqueue_and_maybe_wait(&self, action: DesiredAction, wait: bool) -> GoalDaemonReply {
        let target_gen = {
            let mut st = self.state.lock().await;
            if st.shutting_down && matches!(action, DesiredAction::Set(_)) {
                return GoalDaemonReply {
                    ok: false,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: None,
                    event: None,
                    warning: None,
                    error: Some("shutting_down".to_owned()),
                    cleared: None,
                };
            }
            st.generation += 1;
            let g = st.generation;
            st.desired = Some((action, g));
            g
        };
        self.wake.notify_one();
        if !wait {
            return GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: true,
                transport: None,
                event: None,
                warning: None,
                error: None,
                cleared: None,
            };
        }
        let deadline = Instant::now() + DAEMON_WAIT_TIMEOUT;
        loop {
            let notified = self.done.notified();
            {
                let st = self.state.lock().await;
                if st.completed_generation >= target_gen {
                    return st.last_outcome.clone().unwrap_or(GoalDaemonReply {
                        ok: true,
                        accepted: None,
                        apns_unique_id: None,
                        queued: false,
                        transport: None,
                        event: None,
                        warning: None,
                        error: None,
                        cleared: None,
                    });
                }
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return GoalDaemonReply {
                    ok: true,
                    accepted: None,
                    apns_unique_id: None,
                    queued: true,
                    transport: None,
                    event: None,
                    warning: Some("goal_delivery_timed_out".to_owned()),
                    error: None,
                    cleared: None,
                };
            }
            let _ = tokio::time::timeout(remaining, notified).await;
        }
    }

    pub async fn shutdown(&self) {
        let target_gen = {
            let mut st = self.state.lock().await;
            st.shutting_down = true;
            let needs_clear = st.in_flight_set
                || st.last_sent_goal.is_some()
                || st.last_start_at.is_some()
                || st.pending_end
                || !st.cached_activity_token.is_empty()
                || matches!(st.desired, Some((DesiredAction::Set(_), _)));
            if needs_clear {
                st.generation += 1;
                let g = st.generation;
                st.desired = Some((DesiredAction::Clear, g));
                Some(g)
            } else {
                None
            }
        };
        self.wake.notify_one();
        let Some(target_gen) = target_gen else {
            return;
        };
        let deadline = Instant::now() + DAEMON_WAIT_TIMEOUT;
        loop {
            let notified = self.done.notified();
            {
                let st = self.state.lock().await;
                if st.completed_generation >= target_gen {
                    return;
                }
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return;
            }
            let _ = tokio::time::timeout(remaining, notified).await;
        }
    }

    async fn worker_loop(self: Arc<Self>) {
        loop {
            let (next_item, shutting_down, monitor_active, waiting_for_token) = {
                let mut st = self.state.lock().await;
                let item = st.desired.take();
                if matches!(item, Some((DesiredAction::Set(_), _))) {
                    st.in_flight_set = true;
                }
                let active = st.pending_end
                    || st.last_start_at.is_some()
                    || !st.cached_activity_token.is_empty()
                    || st.last_sent_goal.is_some();
                let waiting_tok = (st.last_start_at.is_some()
                    && st.cached_activity_token.is_empty()
                    && !st.pending_end)
                    || (!st.cached_activity_token.is_empty()
                        && (st.pending_goal_for_late_token.is_some() || st.fallback_proxy_shown));
                (item, st.shutting_down, active, waiting_tok)
            };
            let Some((action, mut generation)) = next_item else {
                if shutting_down {
                    return;
                }
                if monitor_active {
                    let poll_interval = if waiting_for_token {
                        self.health_poll_interval.min(TOKEN_WAIT_POLL_INTERVAL)
                    } else {
                        self.health_poll_interval
                    };
                    let notified = self.wake.notified();
                    tokio::select! {
                        _ = notified => {}
                        _ = tokio::time::sleep(poll_interval) => {
                            self.poll_background_health().await;
                        }
                    }
                } else {
                    self.wake.notified().await;
                }
                continue;
            };
            let reply = match action {
                DesiredAction::Set(goal) => self.process_set(goal, &mut generation).await,
                DesiredAction::Clear => self.process_clear().await,
            };
            let should_exit = {
                let mut st = self.state.lock().await;
                st.in_flight_set = false;
                st.last_outcome = Some(reply);
                st.completed_generation = st.completed_generation.max(generation);
                st.shutting_down && st.desired.is_none()
            };
            self.done.notify_waiters();
            if should_exit {
                return;
            }
        }
    }

    async fn poll_background_health(&self) {
        let (pending_end, has_apns_activity, has_goal) = {
            let st = self.state.lock().await;
            if st.desired.is_some() || st.shutting_down {
                return;
            }
            (
                st.pending_end,
                st.last_start_at.is_some() || !st.cached_activity_token.is_empty(),
                st.last_sent_goal.is_some(),
            )
        };
        if pending_end {
            if !has_goal {
                let _ = self.process_clear().await;
                return;
            }
            if let Some(apns) = self.apns.as_deref()
                && let Some(resp) = self.refresh_tokens().await
                && resp.error.is_none()
                && !resp.activity_push_token.is_empty()
            {
                let (env, bundle_id, already_ended) = {
                    let st = self.state.lock().await;
                    (
                        st.cached_environment.clone(),
                        st.active_bundle_id.clone(),
                        !st.ended_token_hash.is_empty()
                            && st.ended_token_hash == token_hash_hex(&resp.activity_push_token),
                    )
                };
                if !already_ended
                    && apns.verify_device_environment(&env).is_ok()
                    && matches!(
                        apns.send_live_activity(
                            &resp.activity_push_token,
                            &bundle_id,
                            LiveActivityEventKind::End,
                            "완료",
                            "집 에이전트",
                        )
                        .await,
                        Ok(_) | Err(ApnsError::Rejected { status: 410, .. })
                    )
                {
                    let mut st = self.state.lock().await;
                    st.ended_token_hash = token_hash_hex(&resp.activity_push_token);
                    st.cached_activity_token.clear();
                    st.pending_end = false;
                    st.last_start_at = None;
                }
            }
            return;
        }
        if !has_apns_activity && !has_goal {
            return;
        }
        match fetch_proxy_activity_tokens(&self.proxy_addr, &self.proxy_token).await {
            Ok(resp) => {
                if resp.call_active || resp.error.as_deref() == Some("control_paused") {
                    let mut st = self.state.lock().await;
                    st.disconnected_since = None;
                    st.last_sent_goal = None;
                    drop(st);
                    if has_apns_activity {
                        let _ = self.process_clear().await;
                    }
                    return;
                }
                let disconnected = resp.error.is_some();
                if disconnected {
                    let expired = {
                        let mut st = self.state.lock().await;
                        let since = *st.disconnected_since.get_or_insert_with(Instant::now);
                        since.elapsed() >= self.disconnect_grace
                    };
                    if expired {
                        let mut st = self.state.lock().await;
                        st.disconnected_since = None;
                        st.last_sent_goal = None;
                        drop(st);
                        if has_apns_activity {
                            let _ = self.process_clear().await;
                        }
                    }
                } else {
                    let (late_clear_only, late_update, fallback_goal) = {
                        let mut st = self.state.lock().await;
                        st.disconnected_since = None;
                        if !resp.activity_push_token.is_empty()
                            && (st.ended_token_hash.is_empty()
                                || st.ended_token_hash != token_hash_hex(&resp.activity_push_token))
                        {
                            st.cached_activity_token = resp.activity_push_token;
                        }
                        if !resp.bundle_id.is_empty() {
                            st.active_bundle_id = resp.bundle_id;
                        }
                        if !resp.environment.is_empty() {
                            st.cached_environment = resp.environment;
                        }
                        let has_token = !st.cached_activity_token.is_empty();
                        let update_target = if has_token {
                            st.pending_goal_for_late_token.clone().map(|goal| {
                                (
                                    st.cached_activity_token.clone(),
                                    st.active_bundle_id.clone(),
                                    st.cached_environment.clone(),
                                    goal,
                                )
                            })
                        } else {
                            None
                        };
                        let clear_only =
                            has_token && update_target.is_none() && st.fallback_proxy_shown;
                        let needs_fallback = !has_token
                            && !st.fallback_proxy_shown
                            && st
                                .last_start_at
                                .is_some_and(|t| t.elapsed() >= self.token_fallback_timeout);
                        let fb = if needs_fallback {
                            st.last_sent_goal.clone()
                        } else {
                            None
                        };
                        (clear_only, update_target, fb)
                    };
                    if let (Some(apns), Some((act_tok, bundle_id, env, goal))) =
                        (self.apns.as_deref(), late_update)
                    {
                        if apns.verify_device_environment(&env).is_ok()
                            && apns
                                .send_live_activity(
                                    &act_tok,
                                    &bundle_id,
                                    LiveActivityEventKind::Update,
                                    &goal,
                                    "집 에이전트",
                                )
                                .await
                                .is_ok()
                        {
                            let should_clear_proxy = {
                                let mut st = self.state.lock().await;
                                st.last_sent_goal = Some(goal.clone());
                                st.last_sent_at = Some(Instant::now());
                                st.active_transport = Some(ActiveTransport::Apns);
                                if st.pending_goal_for_late_token.as_deref() == Some(goal.as_str())
                                {
                                    st.pending_goal_for_late_token = None;
                                }
                                let had_fb = st.fallback_proxy_shown;
                                st.fallback_proxy_shown = false;
                                had_fb
                            };
                            if should_clear_proxy {
                                let _ = send_proxy_goal(
                                    &self.proxy_addr,
                                    &self.proxy_token,
                                    &ProxyGoalPayload {
                                        goal: String::new(),
                                        clear: true,
                                    },
                                )
                                .await;
                            }
                        }
                    } else if late_clear_only
                        && send_proxy_goal(
                            &self.proxy_addr,
                            &self.proxy_token,
                            &ProxyGoalPayload {
                                goal: String::new(),
                                clear: true,
                            },
                        )
                        .await
                        .is_ok()
                    {
                        let mut st = self.state.lock().await;
                        st.fallback_proxy_shown = false;
                    }
                    if let Some(goal) = fallback_goal
                        && let Ok(proxy_resp) = send_proxy_goal(
                            &self.proxy_addr,
                            &self.proxy_token,
                            &ProxyGoalPayload { goal, clear: false },
                        )
                        .await
                        && proxy_resp.ok
                        && proxy_resp.suppressed.is_none()
                    {
                        let mut st = self.state.lock().await;
                        st.fallback_proxy_shown = true;
                    }
                }
            }
            Err(_) => {
                let expired = {
                    let mut st = self.state.lock().await;
                    let since = *st.disconnected_since.get_or_insert_with(Instant::now);
                    since.elapsed() >= self.disconnect_grace
                };
                if expired {
                    let mut st = self.state.lock().await;
                    st.disconnected_since = None;
                    st.last_sent_goal = None;
                    drop(st);
                    if has_apns_activity {
                        let _ = self.process_clear().await;
                    }
                }
            }
        }
    }

    async fn refresh_tokens(&self) -> Option<ProxyActivityTokensResponse> {
        let resp = fetch_proxy_activity_tokens(&self.proxy_addr, &self.proxy_token)
            .await
            .ok()?;
        if resp.error.is_none() {
            let mut st = self.state.lock().await;
            st.disconnected_since = None;
            if !resp.environment.is_empty() {
                st.cached_environment = resp.environment.clone();
            }
            if !resp.bundle_id.is_empty() {
                st.active_bundle_id = resp.bundle_id.clone();
            }
            if !resp.push_to_start_token.is_empty() {
                st.cached_start_token = resp.push_to_start_token.clone();
            }
            if !resp.activity_push_token.is_empty()
                && (st.ended_token_hash.is_empty()
                    || st.ended_token_hash != token_hash_hex(&resp.activity_push_token))
            {
                st.cached_activity_token = resp.activity_push_token.clone();
            }
        }
        Some(resp)
    }

    async fn poll_activity_token(&self, attempts: usize) -> Option<(String, String)> {
        for _ in 0..attempts {
            tokio::time::sleep(TOKEN_POLL_INTERVAL).await;
            let _ = self.refresh_tokens().await;
            let st = self.state.lock().await;
            if !st.cached_activity_token.is_empty()
                && (st.ended_token_hash.is_empty()
                    || st.ended_token_hash != token_hash_hex(&st.cached_activity_token))
            {
                return Some((
                    st.active_bundle_id.clone(),
                    st.cached_activity_token.clone(),
                ));
            }
        }
        None
    }

    async fn wait_for_coalesce_window(&self, wait_for: Duration) {
        let deadline = Instant::now() + wait_for;
        loop {
            {
                let st = self.state.lock().await;
                if st.shutting_down || matches!(st.desired, Some((DesiredAction::Clear, _))) {
                    return;
                }
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return;
            }
            let notified = self.wake.notified();
            tokio::select! {
                _ = notified => {}
                _ = tokio::time::sleep(remaining) => return,
            }
        }
    }

    async fn process_set(&self, mut goal: String, generation: &mut u64) -> GoalDaemonReply {
        let (can_coalesce_now, wait_for) = {
            let st = self.state.lock().await;
            let apns_active = st.active_transport == Some(ActiveTransport::Apns)
                && (st.last_start_at.is_some() || !st.cached_activity_token.is_empty())
                && !st.pending_end
                && st.pending_goal_for_late_token.is_none();
            let same_goal = apns_active && st.last_sent_goal.as_deref() == Some(goal.as_str());
            let delay = if st.last_start_at.is_some() || !st.cached_activity_token.is_empty() {
                st.last_sent_at
                    .map(|t| self.min_update_interval.saturating_sub(t.elapsed()))
                    .unwrap_or(Duration::ZERO)
            } else {
                Duration::ZERO
            };
            (same_goal, delay)
        };
        if can_coalesce_now {
            return GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: Some("apns".to_owned()),
                event: Some("coalesced".to_owned()),
                warning: None,
                error: None,
                cleared: None,
            };
        }
        if !wait_for.is_zero() {
            self.wait_for_coalesce_window(wait_for).await;
            let next_after_wait = {
                let mut st = self.state.lock().await;
                st.desired.take()
            };
            if let Some((next_action, next_gen)) = next_after_wait {
                *generation = (*generation).max(next_gen);
                match next_action {
                    DesiredAction::Clear => {
                        return self.process_clear().await;
                    }
                    DesiredAction::Set(newer) => {
                        goal = newer;
                    }
                }
            }
            let same_after_wait = {
                let st = self.state.lock().await;
                st.active_transport == Some(ActiveTransport::Apns)
                    && (st.last_start_at.is_some() || !st.cached_activity_token.is_empty())
                    && !st.pending_end
                    && st.pending_goal_for_late_token.is_none()
                    && st.last_sent_goal.as_deref() == Some(goal.as_str())
            };
            if same_after_wait {
                return GoalDaemonReply {
                    ok: true,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: Some("apns".to_owned()),
                    event: Some("coalesced".to_owned()),
                    warning: None,
                    error: None,
                    cleared: None,
                };
            }
        }

        if let Some(apns) = self.apns.as_deref() {
            let refreshed = self.refresh_tokens().await;
            if let Some(ref tok_resp) = refreshed {
                if let Some(ref err) = tok_resp.error {
                    let mut st = self.state.lock().await;
                    st.last_sent_goal = None;
                    return GoalDaemonReply {
                        ok: false,
                        accepted: None,
                        apns_unique_id: None,
                        queued: false,
                        transport: Some("apns".to_owned()),
                        event: None,
                        warning: None,
                        error: Some(err.clone()),
                        cleared: None,
                    };
                }
                if tok_resp.call_active {
                    let mut st = self.state.lock().await;
                    st.last_sent_goal = None;
                    return GoalDaemonReply {
                        ok: true,
                        accepted: None,
                        apns_unique_id: None,
                        queued: false,
                        transport: Some("apns".to_owned()),
                        event: Some("suppressed:call_active".to_owned()),
                        warning: None,
                        error: None,
                        cleared: None,
                    };
                }
            }

            let (
                env,
                bundle_id,
                start_tok,
                mut act_tok,
                pending_end,
                mut recent_start,
                mut active_start,
            ) = {
                let st = self.state.lock().await;
                let act = if !st.cached_activity_token.is_empty()
                    && (st.ended_token_hash.is_empty()
                        || st.ended_token_hash != token_hash_hex(&st.cached_activity_token))
                {
                    st.cached_activity_token.clone()
                } else {
                    String::new()
                };
                let recent = st
                    .last_start_at
                    .is_some_and(|t| t.elapsed() < Duration::from_millis(APNS_START_COOLDOWN_MS));
                let active_unended = st
                    .last_start_at
                    .is_some_and(|t| t.elapsed() < Duration::from_secs(APNS_STALE_AFTER_SECS));
                (
                    st.cached_environment.clone(),
                    st.active_bundle_id.clone(),
                    st.cached_start_token.clone(),
                    act,
                    st.pending_end,
                    recent,
                    active_unended,
                )
            };

            if apns.verify_device_environment(&env).is_ok() {
                if pending_end
                    && !act_tok.is_empty()
                    && matches!(
                        apns.send_live_activity(
                            &act_tok,
                            &bundle_id,
                            LiveActivityEventKind::End,
                            "완료",
                            "집 에이전트",
                        )
                        .await,
                        Ok(_) | Err(ApnsError::Rejected { status: 410, .. })
                    )
                {
                    let mut st = self.state.lock().await;
                    st.ended_token_hash = token_hash_hex(&act_tok);
                    st.cached_activity_token.clear();
                    st.pending_end = false;
                    st.last_start_at = None;
                    act_tok.clear();
                    recent_start = false;
                    active_start = false;
                }
                if act_tok.is_empty()
                    && recent_start
                    && let Some((_, fresh)) = self.poll_activity_token(4).await
                {
                    act_tok = fresh;
                }
                if !act_tok.is_empty() {
                    match apns
                        .send_live_activity(
                            &act_tok,
                            &bundle_id,
                            LiveActivityEventKind::Update,
                            &goal,
                            "집 에이전트",
                        )
                        .await
                    {
                        Ok(outcome) => {
                            let mut st = self.state.lock().await;
                            st.last_sent_goal = Some(goal);
                            st.last_sent_at = Some(Instant::now());
                            st.active_transport = Some(ActiveTransport::Apns);
                            st.ended_token_hash.clear();
                            st.pending_end = false;
                            st.fallback_proxy_shown = false;
                            st.pending_goal_for_late_token = None;
                            drop(st);
                            let _ = send_proxy_goal(
                                &self.proxy_addr,
                                &self.proxy_token,
                                &ProxyGoalPayload {
                                    goal: String::new(),
                                    clear: true,
                                },
                            )
                            .await;
                            return GoalDaemonReply {
                                ok: true,
                                queued: false,
                                accepted: Some(true),
                                apns_unique_id: outcome.apns_unique_id,
                                transport: Some("apns".to_owned()),
                                event: Some(outcome.event),
                                warning: None,
                                error: None,
                                cleared: None,
                            };
                        }
                        Err(ApnsError::Rejected { status: 410, .. }) if !start_tok.is_empty() => {
                            let mut st = self.state.lock().await;
                            st.ended_token_hash = token_hash_hex(&act_tok);
                            st.cached_activity_token.clear();
                            drop(st);
                            if let Ok(outcome) = apns
                                .send_live_activity(
                                    &start_tok,
                                    &bundle_id,
                                    LiveActivityEventKind::Start,
                                    &goal,
                                    "집 에이전트",
                                )
                                .await
                            {
                                let mut st = self.state.lock().await;
                                st.last_sent_goal = Some(goal);
                                st.last_sent_at = Some(Instant::now());
                                st.last_start_at = Some(Instant::now());
                                st.active_transport = Some(ActiveTransport::Apns);
                                st.pending_end = false;
                                st.fallback_proxy_shown = false;
                                st.pending_goal_for_late_token = None;
                                drop(st);
                                let _ = send_proxy_goal(
                                    &self.proxy_addr,
                                    &self.proxy_token,
                                    &ProxyGoalPayload {
                                        goal: String::new(),
                                        clear: true,
                                    },
                                )
                                .await;
                                return GoalDaemonReply {
                                    ok: true,
                                    queued: false,
                                    accepted: Some(true),
                                    apns_unique_id: outcome.apns_unique_id,
                                    transport: Some("apns".to_owned()),
                                    event: Some(outcome.event),
                                    warning: None,
                                    error: None,
                                    cleared: None,
                                };
                            }
                        }
                        Err(_) => {}
                    }
                } else if active_start {
                    let should_fallback_now = {
                        let mut st = self.state.lock().await;
                        st.last_sent_goal = Some(goal.clone());
                        st.last_sent_at = Some(Instant::now());
                        if !st.pending_end {
                            st.pending_goal_for_late_token = Some(goal.clone());
                        }
                        st.pending_end
                            || st.fallback_proxy_shown
                            || st
                                .last_start_at
                                .is_some_and(|t| t.elapsed() >= self.token_fallback_timeout)
                    };
                    if should_fallback_now
                        && let Ok(resp) = send_proxy_goal(
                            &self.proxy_addr,
                            &self.proxy_token,
                            &ProxyGoalPayload {
                                goal: goal.clone(),
                                clear: false,
                            },
                        )
                        .await
                        && resp.ok
                    {
                        let mut st = self.state.lock().await;
                        st.fallback_proxy_shown = resp.suppressed.is_none();
                        return GoalDaemonReply {
                            ok: true,
                            accepted: None,
                            apns_unique_id: None,
                            queued: false,
                            transport: Some("proxy".to_owned()),
                            event: Some("fallback".to_owned()),
                            warning: Some("activity_token_timeout_fallback".to_owned()),
                            error: None,
                            cleared: None,
                        };
                    }
                    return GoalDaemonReply {
                        ok: true,
                        accepted: None,
                        apns_unique_id: None,
                        queued: false,
                        transport: Some("apns".to_owned()),
                        event: Some("waiting_activity_token".to_owned()),
                        warning: Some("activity_token_not_ready".to_owned()),
                        error: None,
                        cleared: None,
                    };
                } else if !start_tok.is_empty()
                    && !recent_start
                    && let Ok(outcome) = apns
                        .send_live_activity(
                            &start_tok,
                            &bundle_id,
                            LiveActivityEventKind::Start,
                            &goal,
                            "집 에이전트",
                        )
                        .await
                {
                    let mut st = self.state.lock().await;
                    st.last_sent_goal = Some(goal);
                    st.last_sent_at = Some(Instant::now());
                    st.last_start_at = Some(Instant::now());
                    st.active_transport = Some(ActiveTransport::Apns);
                    st.pending_end = false;
                    st.fallback_proxy_shown = false;
                    st.pending_goal_for_late_token = None;
                    drop(st);
                    let _ = send_proxy_goal(
                        &self.proxy_addr,
                        &self.proxy_token,
                        &ProxyGoalPayload {
                            goal: String::new(),
                            clear: true,
                        },
                    )
                    .await;
                    return GoalDaemonReply {
                        ok: true,
                        queued: false,
                        accepted: Some(true),
                        apns_unique_id: outcome.apns_unique_id,
                        transport: Some("apns".to_owned()),
                        event: Some(outcome.event),
                        warning: None,
                        error: None,
                        cleared: None,
                    };
                }
            }
        }

        match send_proxy_goal(
            &self.proxy_addr,
            &self.proxy_token,
            &ProxyGoalPayload {
                goal: goal.clone(),
                clear: false,
            },
        )
        .await
        {
            Ok(resp) if resp.ok => {
                let mut st = self.state.lock().await;
                if resp.suppressed.is_some() {
                    st.last_sent_goal = None;
                    st.active_transport = None;
                    st.fallback_proxy_shown = false;
                    st.pending_goal_for_late_token = None;
                } else {
                    let has_apns_activity =
                        !st.cached_activity_token.is_empty() || st.last_start_at.is_some();
                    st.last_sent_goal = Some(goal.clone());
                    st.last_sent_at = Some(Instant::now());
                    st.active_transport = Some(ActiveTransport::Proxy);
                    if has_apns_activity {
                        st.fallback_proxy_shown = true;
                        st.pending_goal_for_late_token = Some(goal);
                    } else {
                        st.fallback_proxy_shown = false;
                        st.pending_goal_for_late_token = None;
                    }
                }
                GoalDaemonReply {
                    ok: true,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: Some("proxy".to_owned()),
                    event: Some(if resp.suppressed.is_some() {
                        format!("suppressed:{}", resp.suppressed.as_deref().unwrap_or(""))
                    } else if resp.updated {
                        "update".to_owned()
                    } else {
                        "set".to_owned()
                    }),
                    warning: resp.suppressed,
                    error: None,
                    cleared: None,
                }
            }
            Ok(resp) => {
                let mut st = self.state.lock().await;
                st.last_sent_goal = None;
                GoalDaemonReply {
                    ok: false,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: Some("proxy".to_owned()),
                    event: None,
                    warning: None,
                    error: resp.error,
                    cleared: None,
                }
            }
            Err(err) => {
                let mut st = self.state.lock().await;
                st.last_sent_goal = None;
                GoalDaemonReply {
                    ok: false,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: Some("proxy".to_owned()),
                    event: None,
                    warning: None,
                    error: Some(err.to_string()),
                    cleared: None,
                }
            }
        }
    }

    async fn process_clear(&self) -> GoalDaemonReply {
        let proxy_res = send_proxy_goal(
            &self.proxy_addr,
            &self.proxy_token,
            &ProxyGoalPayload {
                goal: String::new(),
                clear: true,
            },
        )
        .await;

        if let Some(apns) = self.apns.as_deref() {
            let _ = self.refresh_tokens().await;
            let (env, mut bundle_id, mut act_tok, has_started) = {
                let st = self.state.lock().await;
                let act = if !st.cached_activity_token.is_empty()
                    && (st.ended_token_hash.is_empty()
                        || st.ended_token_hash != token_hash_hex(&st.cached_activity_token))
                {
                    st.cached_activity_token.clone()
                } else {
                    String::new()
                };
                (
                    st.cached_environment.clone(),
                    st.active_bundle_id.clone(),
                    act,
                    st.last_start_at.is_some() || st.pending_end,
                )
            };
            let env_ok = apns.verify_device_environment(&env).is_ok();
            if env_ok
                && act_tok.is_empty()
                && has_started
                && let Some((b, t)) = self.poll_activity_token(TOKEN_POLL_ATTEMPTS).await
            {
                bundle_id = b;
                act_tok = t;
            }
            if env_ok && !act_tok.is_empty() {
                match apns
                    .send_live_activity(
                        &act_tok,
                        &bundle_id,
                        LiveActivityEventKind::End,
                        "완료",
                        "집 에이전트",
                    )
                    .await
                {
                    Ok(outcome) => {
                        let mut st = self.state.lock().await;
                        st.ended_token_hash = token_hash_hex(&act_tok);
                        st.cached_activity_token.clear();
                        st.last_sent_goal = None;
                        st.last_start_at = None;
                        st.active_transport = None;
                        st.pending_end = false;
                        return GoalDaemonReply {
                            ok: true,
                            queued: false,
                            accepted: Some(true),
                            apns_unique_id: outcome.apns_unique_id,
                            transport: Some("apns".to_owned()),
                            event: Some(outcome.event),
                            warning: None,
                            error: None,
                            cleared: Some(true),
                        };
                    }
                    Err(ApnsError::Rejected { status: 410, .. }) => {
                        let mut st = self.state.lock().await;
                        st.ended_token_hash = token_hash_hex(&act_tok);
                        st.cached_activity_token.clear();
                        st.last_sent_goal = None;
                        st.last_start_at = None;
                        st.active_transport = None;
                        st.pending_end = false;
                        return GoalDaemonReply {
                            ok: true,
                            accepted: None,
                            apns_unique_id: None,
                            queued: false,
                            transport: Some("apns".to_owned()),
                            event: Some("already_ended".to_owned()),
                            warning: None,
                            error: None,
                            cleared: Some(true),
                        };
                    }
                    Err(err) => {
                        let mut st = self.state.lock().await;
                        st.pending_end = true;
                        st.last_sent_goal = None;
                        return GoalDaemonReply {
                            ok: true,
                            accepted: None,
                            apns_unique_id: None,
                            queued: false,
                            transport: Some("apns".to_owned()),
                            event: None,
                            warning: Some(err.to_string()),
                            error: None,
                            cleared: Some(false),
                        };
                    }
                }
            }
            if has_started {
                let mut st = self.state.lock().await;
                st.pending_end = true;
                st.last_sent_goal = None;
                return GoalDaemonReply {
                    ok: true,
                    accepted: None,
                    apns_unique_id: None,
                    queued: false,
                    transport: Some("apns".to_owned()),
                    event: None,
                    warning: Some("activity_end_deferred".to_owned()),
                    error: None,
                    cleared: Some(false),
                };
            }
        }

        let mut st = self.state.lock().await;
        st.last_sent_goal = None;
        st.last_start_at = None;
        st.active_transport = None;
        st.pending_end = false;
        st.fallback_proxy_shown = false;
        st.pending_goal_for_late_token = None;
        drop(st);
        match proxy_res {
            Ok(resp) if resp.ok => GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: Some("proxy".to_owned()),
                event: Some("clear".to_owned()),
                warning: None,
                error: None,
                cleared: Some(true),
            },
            Ok(resp) => GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: Some("proxy".to_owned()),
                event: None,
                warning: resp.error,
                error: None,
                cleared: Some(false),
            },
            Err(err) => GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: Some("proxy".to_owned()),
                event: None,
                warning: Some(err.to_string()),
                error: None,
                cleared: Some(false),
            },
        }
    }

    pub async fn serve(self: Arc<Self>, sock_path: &Path) -> Result<(), String> {
        prepare_socket_path(sock_path).await?;
        let listener = UnixListener::bind(sock_path)
            .map_err(|e| format!("failed binding goal socket: {e}"))?;
        #[cfg(unix)]
        let bound_inode = {
            use std::os::unix::fs::{MetadataExt, PermissionsExt};
            let _ = std::fs::set_permissions(sock_path, std::fs::Permissions::from_mode(0o600));
            std::fs::symlink_metadata(sock_path)
                .ok()
                .map(|m| (m.dev(), m.ino()))
        };

        let worker = self.spawn_worker();
        let stop_notify = Arc::new(Notify::new());
        #[cfg(unix)]
        let mut sigterm =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();

        loop {
            #[cfg(unix)]
            let term_wait = async {
                match sigterm.as_mut() {
                    Some(sig) => {
                        sig.recv().await;
                    }
                    None => std::future::pending::<()>().await,
                }
            };
            #[cfg(not(unix))]
            let term_wait = std::future::pending::<()>();

            tokio::select! {
                _ = tokio::signal::ctrl_c() => {
                    break;
                }
                _ = term_wait => {
                    break;
                }
                _ = stop_notify.notified() => {
                    break;
                }
                accepted = listener.accept() => {
                    match accepted {
                        Ok((stream, _)) => {
                            let daemon = self.clone();
                            let stop = stop_notify.clone();
                            tokio::spawn(async move {
                                let _ = handle_client(stream, daemon, stop).await;
                            });
                        }
                        Err(_) => {
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                    }
                }
            }
        }

        self.shutdown().await;
        let _ = tokio::time::timeout(DAEMON_WAIT_TIMEOUT + Duration::from_secs(2), worker).await;
        #[cfg(unix)]
        if let Some(expected) = bound_inode {
            use std::os::unix::fs::MetadataExt;
            if let Ok(meta) = std::fs::symlink_metadata(sock_path)
                && (meta.dev(), meta.ino()) == expected
            {
                let _ = std::fs::remove_file(sock_path);
            }
        }
        #[cfg(not(unix))]
        let _ = std::fs::remove_file(sock_path);
        Ok(())
    }
}

async fn prepare_socket_path(sock_path: &Path) -> Result<(), String> {
    let meta = match std::fs::symlink_metadata(sock_path) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(format!("failed inspecting goal socket path: {err}")),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        if !meta.file_type().is_socket() {
            return Err("refusing to overwrite non-socket file at --goal-sock".to_owned());
        }
    }
    match tokio::time::timeout(
        DAEMON_FIRE_AND_FORGET_TIMEOUT,
        UnixStream::connect(sock_path),
    )
    .await
    {
        Ok(Ok(_)) => Err("another goal-daemon is already listening on --goal-sock".to_owned()),
        Ok(Err(err)) if err.kind() == std::io::ErrorKind::ConnectionRefused => {
            std::fs::remove_file(sock_path)
                .map_err(|e| format!("failed removing stale goal socket: {e}"))?;
            Ok(())
        }
        Ok(Err(err)) => Err(format!("existing goal socket could not be verified: {err}")),
        Err(_) => Err("existing goal socket timed out during check; refusing to remove".to_owned()),
    }
}

async fn handle_client(
    stream: UnixStream,
    daemon: Arc<GoalDaemon>,
    stop: Arc<Notify>,
) -> Result<(), std::io::Error> {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    let n = reader.read_line(&mut line).await?;
    if n == 0 {
        return Ok(());
    }
    let reply = match serde_json::from_str::<GoalDaemonRequest>(line.trim()) {
        Ok(GoalDaemonRequest::Set { goal, wait }) => match validate_goal(&goal, &[]) {
            Ok(clean) => {
                daemon
                    .enqueue_and_maybe_wait(DesiredAction::Set(clean), wait)
                    .await
            }
            Err(err) => GoalDaemonReply {
                ok: false,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: None,
                event: None,
                warning: None,
                error: Some(err.to_string()),
                cleared: None,
            },
        },
        Ok(GoalDaemonRequest::Clear { wait }) => {
            daemon
                .enqueue_and_maybe_wait(DesiredAction::Clear, wait)
                .await
        }
        Ok(GoalDaemonRequest::Status) => {
            let st = daemon.state.lock().await;
            GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: Some(
                    if daemon.apns.is_some() {
                        "apns"
                    } else {
                        "proxy"
                    }
                    .to_owned(),
                ),
                event: st.last_sent_goal.as_ref().map(|_| "active".to_owned()),
                warning: None,
                error: None,
                cleared: None,
            }
        }
        Ok(GoalDaemonRequest::Stop) => {
            stop.notify_one();
            GoalDaemonReply {
                ok: true,
                accepted: None,
                apns_unique_id: None,
                queued: false,
                transport: None,
                event: Some("stopping".to_owned()),
                warning: None,
                error: None,
                cleared: None,
            }
        }
        Err(_) => GoalDaemonReply {
            ok: false,
            accepted: None,
            apns_unique_id: None,
            queued: false,
            transport: None,
            event: None,
            warning: None,
            error: Some("invalid_request".to_owned()),
            cleared: None,
        },
    };
    let mut encoded = serde_json::to_vec(&reply).unwrap_or_else(|_| b"{\"ok\":false}".to_vec());
    encoded.push(b'\n');
    let _ = write_half.write_all(&encoded).await;
    let _ = write_half.flush().await;
    Ok(())
}

pub async fn send_goal_daemon_request(
    sock_path: &Path,
    request: &GoalDaemonRequest,
) -> Result<GoalDaemonReply, String> {
    let fire_and_forget = matches!(
        request,
        GoalDaemonRequest::Set { wait: false, .. } | GoalDaemonRequest::Clear { wait: false }
    );
    let io_timeout = if fire_and_forget {
        DAEMON_FIRE_AND_FORGET_TIMEOUT
    } else {
        DAEMON_CLIENT_TIMEOUT
    };
    let mut stream = tokio::time::timeout(io_timeout, UnixStream::connect(sock_path))
        .await
        .map_err(|_| "goal daemon connect timed out".to_owned())?
        .map_err(|e| format!("goal daemon connect failed: {e}"))?;
    let mut wire = serde_json::to_vec(request)
        .map_err(|e| format!("failed encoding goal daemon request: {e}"))?;
    wire.push(b'\n');
    tokio::time::timeout(io_timeout, stream.write_all(&wire))
        .await
        .map_err(|_| "goal daemon write timed out".to_owned())?
        .map_err(|e| format!("goal daemon write failed: {e}"))?;
    if fire_and_forget {
        let _ = stream.shutdown().await;
        return Ok(GoalDaemonReply {
            ok: true,
            accepted: None,
            apns_unique_id: None,
            queued: true,
            transport: None,
            event: None,
            warning: None,
            error: None,
            cleared: None,
        });
    }
    let reply_timeout = match request {
        GoalDaemonRequest::Set { wait: true, .. } | GoalDaemonRequest::Clear { wait: true } => {
            DAEMON_WAIT_TIMEOUT + Duration::from_secs(2)
        }
        _ => DAEMON_CLIENT_TIMEOUT,
    };
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    tokio::time::timeout(reply_timeout, reader.read_line(&mut line))
        .await
        .map_err(|_| "goal daemon reply timed out".to_owned())?
        .map_err(|e| format!("goal daemon read failed: {e}"))?;
    serde_json::from_str::<GoalDaemonReply>(line.trim())
        .map_err(|e| format!("invalid goal daemon reply: {e}"))
}

pub fn default_min_update_interval() -> Duration {
    Duration::from_millis(APNS_MIN_UPDATE_INTERVAL_MS)
}

pub fn format_daemon_reply_json(reply: &GoalDaemonReply) -> Value {
    serde_json::to_value(reply).unwrap_or_else(|_| json!({"ok": reply.ok}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::apns::{ApnsConfig, ApnsEnvironment, ApnsKeySource};
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use ring::rand::SystemRandom;
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tempfile::tempdir;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

    fn ephemeral_pem() -> String {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let b64 = STANDARD.encode(pkcs8.as_ref());
        format!(
            "{}\n{}\n{}\n",
            concat!("-----BEGIN ", "PRIVATE KEY-----"),
            b64,
            concat!("-----END ", "PRIVATE KEY-----"),
        )
    }

    async fn spawn_fake_apns(
        token_phase: Arc<AtomicBool>,
    ) -> (
        String,
        Arc<Mutex<Vec<(String, String)>>>,
        tokio::task::JoinHandle<()>,
    ) {
        let apns_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let apns_addr = apns_listener.local_addr().unwrap().to_string();
        let apns_events = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
        let apns_events_srv = apns_events.clone();
        let task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = apns_listener.accept().await else {
                    break;
                };
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let n = sock.read(&mut buf).await.unwrap_or(0);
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
                let text = String::from_utf8_lossy(&raw);
                if let Some((_, body)) = text.split_once("\r\n\r\n")
                    && let Ok(val) = serde_json::from_str::<Value>(body.trim())
                {
                    let ev = val["aps"]["event"].as_str().unwrap_or("").to_owned();
                    let goal = val["aps"]["content-state"]["goalText"]
                        .as_str()
                        .unwrap_or("")
                        .to_owned();
                    if ev == "start" {
                        token_phase.store(true, Ordering::SeqCst);
                    }
                    apns_events_srv.lock().await.push((ev, goal));
                }
                let _ = sock
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    .await;
            }
        });
        (apns_addr, apns_events, task)
    }

    #[tokio::test]
    async fn goal_daemon_loads_key_once_coalesces_nonblocking_and_clears_on_shutdown() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let token_phase_srv = token_phase.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    let act = if token_phase_srv.load(Ordering::SeqCst) {
                        act_tok.as_str()
                    } else {
                        ""
                    };
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": act,
                        "call_active": false,
                        "control_paused": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    let body = r#"{"ok":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal.sock");
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(60),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let t0 = Instant::now();
        let r1 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Open Weather".to_owned(),
                wait: false,
            },
        )
        .await
        .unwrap();
        assert!(r1.ok && r1.queued);
        assert!(t0.elapsed() < Duration::from_millis(150));

        tokio::time::sleep(Duration::from_millis(120)).await;
        let _ = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Step 2".to_owned(),
                wait: false,
            },
        )
        .await
        .unwrap();
        let r3 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Step 3".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert!(r3.ok && r3.transport.as_deref() == Some("apns"));

        let stop_reply = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop)
            .await
            .unwrap();
        assert!(stop_reply.ok);
        serve_task.await.unwrap();

        let seen = apns_events.lock().await;
        assert!(
            seen.iter()
                .any(|(ev, g)| ev == "start" && g == "Open Weather")
        );
        assert!(seen.iter().any(|(ev, g)| ev == "update" && g == "Step 3"));
        assert_eq!(seen.last().map(|(ev, _)| ev.as_str()), Some("end"));

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn clear_during_coalesce_sleep_wakes_immediately_and_ends_activity() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let token_phase_srv = token_phase.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    let act = if token_phase_srv.load(Ordering::SeqCst) {
                        act_tok.as_str()
                    } else {
                        ""
                    };
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": act,
                        "call_active": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    let body = r#"{"ok":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-clear.sock");
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_secs(5),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let r1 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "First Goal".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert!(r1.ok);

        let _ = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Second Goal".to_owned(),
                wait: false,
            },
        )
        .await
        .unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;

        let t_clear = Instant::now();
        let r_clear =
            send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Clear { wait: true })
                .await
                .unwrap();
        assert!(r_clear.ok && r_clear.cleared == Some(true));
        assert!(t_clear.elapsed() < Duration::from_secs(2));

        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();

        let seen = apns_events.lock().await;
        assert_eq!(seen.len(), 2);
        assert_eq!(seen[0].0, "start");
        assert_eq!(seen[1].0, "end");

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn suppressed_call_active_does_not_cache_goal_and_disconnect_clears_apns() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let call_active = Arc::new(AtomicBool::new(true));
        let disconnected = Arc::new(AtomicBool::new(false));
        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let token_phase_srv = token_phase.clone();
        let call_active_srv = call_active.clone();
        let disconnected_srv = disconnected.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    if disconnected_srv.load(Ordering::SeqCst) {
                        let body = r#"{"error":"not_owner"}"#;
                        let resp = format!(
                            "HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = sock.write_all(resp.as_bytes()).await;
                    } else {
                        let act = if token_phase_srv.load(Ordering::SeqCst) {
                            act_tok.as_str()
                        } else {
                            ""
                        };
                        let body = json!({
                            "environment": "sandbox",
                            "bundle_id": "org.example.mobiledesk",
                            "push_to_start_token": start_tok,
                            "activity_push_token": act,
                            "call_active": call_active_srv.load(Ordering::SeqCst),
                        })
                        .to_string();
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = sock.write_all(resp.as_bytes()).await;
                    }
                } else {
                    let body = r#"{"ok":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-disc.sock");
        let daemon = GoalDaemon::with_monitoring(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(50),
            Duration::from_millis(60),
            Duration::from_millis(100),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let r_sup = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Check Weather".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r_sup.event.as_deref(), Some("suppressed:call_active"));

        call_active.store(false, Ordering::SeqCst);
        let r_real = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Check Weather".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r_real.event.as_deref(), Some("start"));

        tokio::time::sleep(Duration::from_millis(120)).await;
        disconnected.store(true, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(400)).await;

        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();

        let seen = apns_events.lock().await;
        assert_eq!(seen.first().map(|(e, _)| e.as_str()), Some("start"));
        assert!(seen.iter().any(|(e, _)| e == "end"));

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn serve_refuses_non_socket_file_without_deleting_it() {
        let dir = tempdir().unwrap();
        let regular = dir.path().join("regular.txt");
        std::fs::write(&regular, "keep").unwrap();
        let daemon = GoalDaemon::new(
            "127.0.0.1:1".to_owned(),
            "0123456789abcdef0123456789abcdef".to_owned(),
            None,
            Duration::from_millis(50),
        );
        let err = daemon.serve(&regular).await.unwrap_err();
        assert!(err.contains("non-socket"));
        assert_eq!(std::fs::read_to_string(&regular).unwrap(), "keep");
    }

    #[tokio::test]
    async fn stop_during_first_in_flight_set_still_ends_activity() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let token_phase_srv = token_phase.clone();
        let first_req = Arc::new(AtomicBool::new(true));
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    if first_req.swap(false, Ordering::SeqCst) {
                        tokio::time::sleep(Duration::from_millis(200)).await;
                    }
                    let act = if token_phase_srv.load(Ordering::SeqCst) {
                        act_tok.as_str()
                    } else {
                        ""
                    };
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": act,
                        "call_active": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    let body = r#"{"ok":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-inflight.sock");
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(50),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let _ = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "First".to_owned(),
                wait: false,
            },
        )
        .await
        .unwrap();
        tokio::time::sleep(Duration::from_millis(60)).await;
        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();

        let seen = apns_events.lock().await;
        assert_eq!(seen.first().map(|(e, _)| e.as_str()), Some("start"));
        assert_eq!(seen.last().map(|(e, _)| e.as_str()), Some("end"));

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn second_set_without_activity_token_does_not_spam_duplicate_start() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let start_tok = "ab".repeat(32);
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": "",
                        "call_active": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    let body = r#"{"ok":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-nodup.sock");
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(30),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let r1 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "First".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r1.event.as_deref(), Some("start"));

        let r2 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Second".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r2.event.as_deref(), Some("waiting_activity_token"));

        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();

        let seen = apns_events.lock().await;
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0], ("start".to_owned(), "First".to_owned()));

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn falls_back_to_proxy_after_token_timeout_and_clears_when_late_token_arrives() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let token_phase = Arc::new(AtomicBool::new(false));
        let (apns_addr, apns_events, apns_task) = spawn_fake_apns(token_phase.clone()).await;

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let allow_act_token = Arc::new(AtomicBool::new(false));
        let allow_act_srv = allow_act_token.clone();
        let proxy_goal_log = Arc::new(Mutex::new(Vec::<(String, bool)>::new()));
        let proxy_goal_log_srv = proxy_goal_log.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    let act = if allow_act_srv.load(Ordering::SeqCst) {
                        act_tok.as_str()
                    } else {
                        ""
                    };
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": act,
                        "call_active": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    if let Some((_, body_str)) = req.split_once("\r\n\r\n")
                        && let Ok(val) = serde_json::from_str::<Value>(body_str.trim())
                    {
                        let g = val
                            .get("goal")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_owned();
                        let c = val.get("clear").and_then(Value::as_bool).unwrap_or(false);
                        proxy_goal_log_srv.lock().await.push((g, c));
                    }
                    let body = r#"{"ok":true,"shown":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-fb.sock");
        let daemon = GoalDaemon::with_timeouts(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(30),
            Duration::from_millis(50),
            Duration::from_secs(5),
            Duration::from_millis(120),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let r1 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Budget Exhausted Goal".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r1.event.as_deref(), Some("start"));

        tokio::time::sleep(Duration::from_millis(240)).await;
        {
            let plog = proxy_goal_log.lock().await;
            assert!(
                plog.iter().any(|(g, c)| g == "Budget Exhausted Goal" && !c),
                "expected fallback proxy notification after token timeout: {plog:?}"
            );
        }

        let r2 = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Updated While Fallback".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r2.transport.as_deref(), Some("proxy"));
        assert_eq!(r2.event.as_deref(), Some("fallback"));

        allow_act_token.store(true, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(200)).await;
        {
            let plog = proxy_goal_log.lock().await;
            assert_eq!(plog.last(), Some(&(String::new(), true)));
        }
        {
            let seen = apns_events.lock().await;
            assert!(
                seen.iter()
                    .any(|(ev, g)| ev == "update" && g == "Updated While Fallback"),
                "expected late token to flush pending update to APNs: {seen:?}"
            );
            assert_eq!(seen.iter().filter(|(ev, _)| ev == "start").count(), 1);
        }

        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();

        proxy_task.abort();
        apns_task.abort();
    }

    #[tokio::test]
    async fn pending_end_does_not_wipe_new_fallback_goal_and_late_update_retries_after_503() {
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap().to_string();
        let apns_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let apns_addr = apns_listener.local_addr().unwrap().to_string();

        let start_tok = "ab".repeat(32);
        let act_tok = "cd".repeat(32);
        let allow_act = Arc::new(AtomicBool::new(false));
        let allow_act_srv = allow_act.clone();
        let proxy_log = Arc::new(Mutex::new(Vec::<(String, bool)>::new()));
        let proxy_log_srv = proxy_log.clone();
        let proxy_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = proxy_listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                if req.starts_with("GET /proxy/activity-tokens") {
                    let act = if allow_act_srv.load(Ordering::SeqCst) {
                        act_tok.as_str()
                    } else {
                        ""
                    };
                    let body = json!({
                        "environment": "sandbox",
                        "bundle_id": "org.example.mobiledesk",
                        "push_to_start_token": start_tok,
                        "activity_push_token": act,
                        "call_active": false,
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                } else {
                    if let Some((_, body_str)) = req.split_once("\r\n\r\n")
                        && let Ok(val) = serde_json::from_str::<Value>(body_str.trim())
                    {
                        let g = val
                            .get("goal")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_owned();
                        let c = val.get("clear").and_then(Value::as_bool).unwrap_or(false);
                        proxy_log_srv.lock().await.push((g, c));
                    }
                    let body = r#"{"ok":true,"shown":true,"cleared":true,"footprint":1,"peak_footprint":2}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let fail_next_update = Arc::new(AtomicBool::new(true));
        let fail_next_srv = fail_next_update.clone();
        let apns_events = Arc::new(Mutex::new(Vec::<(String, String, u16)>::new()));
        let apns_events_srv = apns_events.clone();
        let apns_task = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = apns_listener.accept().await else {
                    break;
                };
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                loop {
                    let n = sock.read(&mut buf).await.unwrap_or(0);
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
                let text = String::from_utf8_lossy(&raw);
                let mut code = 200u16;
                if let Some((_, body)) = text.split_once("\r\n\r\n")
                    && let Ok(val) = serde_json::from_str::<Value>(body.trim())
                {
                    let ev = val["aps"]["event"].as_str().unwrap_or("").to_owned();
                    let goal = val["aps"]["content-state"]["goalText"]
                        .as_str()
                        .unwrap_or("")
                        .to_owned();
                    if ev == "update" && fail_next_srv.swap(false, Ordering::SeqCst) {
                        code = 503;
                    }
                    apns_events_srv.lock().await.push((ev, goal, code));
                }
                let resp = if code == 200 {
                    "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                };
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });

        let client = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(ephemeral_pem()),
            key_id: "KEY1234567".to_owned(),
            team_id: "TEAM123456".to_owned(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{apns_addr}")),
        })
        .unwrap();

        let dir = tempdir().unwrap();
        let sock_path = dir.path().join("goal-p1.sock");
        let daemon = GoalDaemon::with_timeouts(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            Duration::from_millis(20),
            Duration::from_millis(50),
            Duration::from_secs(5),
            Duration::from_millis(80),
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock).await;
        });
        for _ in 0..40 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        let _ = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Goal A".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        let r_b = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Goal B".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert!(matches!(
            r_b.event.as_deref(),
            Some("fallback" | "waiting_activity_token")
        ));
        tokio::time::sleep(Duration::from_millis(150)).await;

        allow_act.store(true, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(240)).await;
        {
            let evs = apns_events.lock().await;
            assert!(
                evs.iter()
                    .any(|(e, g, c)| e == "update" && g == "Goal B" && *c == 503)
            );
            assert!(
                evs.iter()
                    .any(|(e, g, c)| e == "update" && g == "Goal B" && *c == 200)
            );
        }

        allow_act.store(false, Ordering::SeqCst);
        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Clear { wait: true })
            .await
            .unwrap();
        let _ = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Goal C".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Clear { wait: true })
            .await
            .unwrap();
        let r_d = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Goal D".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(r_d.transport.as_deref(), Some("proxy"));
        tokio::time::sleep(Duration::from_millis(160)).await;
        {
            let plog = proxy_log.lock().await;
            assert_eq!(
                plog.last(),
                Some(&("Goal D".to_owned(), false)),
                "pending_end poll must not clear newly set fallback goal D: {plog:?}"
            );
        }

        let _ = send_goal_daemon_request(&sock_path, &GoalDaemonRequest::Stop).await;
        serve_task.await.unwrap();
        proxy_task.abort();
        apns_task.abort();
    }
}
