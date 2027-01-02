use crate::control::apns::{
    APNS_AGENT_TITLE_LOC_KEY, APNS_MIN_UPDATE_INTERVAL_MS, APNS_STALE_AFTER_SECS,
    APNS_START_COOLDOWN_MS, ApnsClient, ApnsError, ApnsSendOutcome, LiveActivityEventKind,
    token_hash_hex,
};
use crate::control::goal::{
    ProxyActivityTokensResponse, ProxyGoalPayload, ProxyGoalResponse, fetch_proxy_activity_tokens,
    send_proxy_goal, validate_goal,
};
use crate::control::session::{CommandResult, DeviceHandle, DeviceRequest};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{Mutex, Notify};

const DAEMON_CLIENT_TIMEOUT: Duration = Duration::from_secs(2);
const DAEMON_FIRE_AND_FORGET_TIMEOUT: Duration = Duration::from_millis(150);
const DAEMON_WAIT_TIMEOUT: Duration = Duration::from_secs(15);
const TOKEN_POLL_ATTEMPTS: usize = 6;
const TOKEN_WAIT_POLL_INTERVAL: Duration = Duration::from_secs(2);
const APNS_AGENT_TITLE: &str = APNS_AGENT_TITLE_LOC_KEY;
const APNS_END_GOAL: &str = "";

#[derive(Debug, Clone, Copy)]
pub struct GoalTimings {
    pub min_update_interval: Duration,
    pub health_poll: Duration,
    pub disconnect_grace: Duration,
    pub token_fallback: Duration,
    pub token_retry: Duration,
    pub start_give_up: Duration,
    pub pause_hold: Duration,
    pub turn_hold: Duration,
}

impl Default for GoalTimings {
    fn default() -> Self {
        Self {
            min_update_interval: Duration::from_millis(APNS_MIN_UPDATE_INTERVAL_MS),
            health_poll: Duration::from_secs(5),
            disconnect_grace: Duration::from_secs(15),
            token_fallback: Duration::from_secs(10),
            token_retry: Duration::from_millis(500),
            start_give_up: Duration::from_secs(APNS_STALE_AFTER_SECS),
            pause_hold: Duration::from_secs(600),
            turn_hold: Duration::from_secs(120),
        }
    }
}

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
    Release {
        turn: String,
    },
    Control(Box<DeviceRequest>),
}

#[derive(Serialize, Deserialize)]
struct ControlReply {
    result: CommandResult,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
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

impl GoalDaemonReply {
    fn queued() -> Self {
        Self {
            ok: true,
            queued: true,
            ..Default::default()
        }
    }

    fn ok_event(transport: Option<&str>, event: impl Into<String>) -> Self {
        Self {
            ok: true,
            transport: transport.map(str::to_owned),
            event: Some(event.into()),
            ..Default::default()
        }
    }

    fn apns_accepted(outcome: ApnsSendOutcome, cleared: Option<bool>) -> Self {
        Self {
            ok: true,
            accepted: Some(true),
            apns_unique_id: outcome.apns_unique_id,
            transport: Some("apns".to_owned()),
            event: Some(outcome.event),
            cleared,
            ..Default::default()
        }
    }

    fn ok_warning(
        transport: Option<&str>,
        event: Option<&str>,
        warning: impl Into<String>,
        cleared: Option<bool>,
    ) -> Self {
        Self {
            ok: true,
            transport: transport.map(str::to_owned),
            event: event.map(str::to_owned),
            warning: Some(warning.into()),
            cleared,
            ..Default::default()
        }
    }

    fn err(transport: Option<&str>, error: impl Into<String>) -> Self {
        Self {
            ok: false,
            transport: transport.map(str::to_owned),
            error: Some(error.into()),
            ..Default::default()
        }
    }

    fn cleared(transport: &str, event: &str) -> Self {
        Self {
            ok: true,
            transport: Some(transport.to_owned()),
            event: Some(event.to_owned()),
            cleared: Some(true),
            ..Default::default()
        }
    }
}

#[derive(Default)]
struct DeviceTokens {
    bundle_id: String,
    environment: String,
    start_token: String,
    activity_token: String,
    ended_token_hash: String,
}

impl DeviceTokens {
    fn apply_refresh(&mut self, resp: &ProxyActivityTokensResponse) {
        if !resp.environment.is_empty() {
            self.environment = resp.environment.clone();
        }
        if !resp.bundle_id.is_empty() {
            self.bundle_id = resp.bundle_id.clone();
        }
        if !resp.push_to_start_token.is_empty() {
            self.start_token = resp.push_to_start_token.clone();
        }
        if !resp.activity_push_token.is_empty()
            && (self.ended_token_hash.is_empty()
                || self.ended_token_hash != token_hash_hex(&resp.activity_push_token))
        {
            self.activity_token = resp.activity_push_token.clone();
        }
    }

    fn live_activity_token(&self) -> Option<&str> {
        (!self.activity_token.is_empty()).then_some(self.activity_token.as_str())
    }

    fn mark_ended(&mut self, token: &str) {
        self.ended_token_hash = token_hash_hex(token);
        self.activity_token.clear();
    }
}

#[derive(Default)]
enum GoalDisplay {
    #[default]
    Idle,
    WaitingForDevice {
        goal: Option<String>,
        started_at: Instant,
        last_apns_goal: Option<String>,
        pending_update: bool,
        fallback_shown: bool,
    },
    LiveActivity {
        goal: String,
        started_at: Instant,
        fallback_shown: bool,
    },
    LocalNotification {
        goal: String,
    },
}

impl GoalDisplay {
    fn is_idle(&self) -> bool {
        matches!(self, Self::Idle)
    }

    fn current_goal(&self) -> Option<&str> {
        match self {
            Self::Idle => None,
            Self::WaitingForDevice { goal, .. } => goal.as_deref(),
            Self::LiveActivity { goal, .. } | Self::LocalNotification { goal } => Some(goal),
        }
    }

    fn last_apns_goal(&self) -> Option<&str> {
        match self {
            Self::WaitingForDevice { last_apns_goal, .. } => last_apns_goal.as_deref(),
            Self::LiveActivity { goal, .. } => Some(goal),
            Self::Idle | Self::LocalNotification { .. } => None,
        }
    }

    fn has_apns_activity(&self) -> bool {
        matches!(
            self,
            Self::WaitingForDevice { .. } | Self::LiveActivity { .. }
        )
    }

    fn started_at(&self) -> Option<Instant> {
        match self {
            Self::WaitingForDevice { started_at, .. } | Self::LiveActivity { started_at, .. } => {
                Some(*started_at)
            }
            Self::Idle | Self::LocalNotification { .. } => None,
        }
    }

    fn fallback_shown(&self) -> bool {
        match self {
            Self::WaitingForDevice { fallback_shown, .. }
            | Self::LiveActivity { fallback_shown, .. } => *fallback_shown,
            Self::LocalNotification { .. } => true,
            Self::Idle => false,
        }
    }

    fn set_fallback_shown(&mut self, shown: bool) {
        if let Self::WaitingForDevice { fallback_shown, .. }
        | Self::LiveActivity { fallback_shown, .. } = self
        {
            *fallback_shown = shown;
        }
    }

    fn on_apns_started(&mut self, goal: String, now: Instant) {
        *self = Self::WaitingForDevice {
            goal: Some(goal.clone()),
            started_at: now,
            last_apns_goal: Some(goal),
            pending_update: false,
            fallback_shown: false,
        };
    }

    fn on_activity_live(&mut self, goal: String) {
        *self = Self::LiveActivity {
            goal,
            started_at: self
                .started_at()
                .expect("only a started activity can go live"),
            fallback_shown: self.fallback_shown(),
        };
    }

    fn on_waiting_goal_set(&mut self, new_goal: String) {
        if let Self::WaitingForDevice {
            goal,
            pending_update,
            ..
        } = self
        {
            *goal = Some(new_goal);
            *pending_update = true;
        }
    }

    fn on_proxy_shown(&mut self, goal: String) {
        if let Some(started_at) = self.started_at() {
            *self = Self::WaitingForDevice {
                goal: Some(goal),
                started_at,
                last_apns_goal: self.last_apns_goal().map(str::to_owned),
                pending_update: true,
                fallback_shown: true,
            };
        } else {
            *self = Self::LocalNotification { goal };
        }
    }

    fn on_start_given_up(&mut self) {
        *self = match std::mem::take(self) {
            Self::WaitingForDevice {
                goal: Some(goal),
                fallback_shown: true,
                ..
            } => Self::LocalNotification { goal },
            _ => Self::Idle,
        };
    }

    fn clear_goal(&mut self) {
        *self = match self {
            Self::WaitingForDevice { started_at, .. } | Self::LiveActivity { started_at, .. } => {
                Self::WaitingForDevice {
                    goal: None,
                    started_at: *started_at,
                    last_apns_goal: self.last_apns_goal().map(str::to_owned),
                    pending_update: false,
                    fallback_shown: false,
                }
            }
            Self::LocalNotification { .. } | Self::Idle => Self::Idle,
        };
    }
}

#[derive(Default)]
struct GoalWorkerState {
    desired: Option<(DesiredAction, u64)>,
    display: GoalDisplay,
    tokens: DeviceTokens,
    last_sent_at: Option<Instant>,
    disconnected_since: Option<Instant>,
    paused_since: Option<Instant>,
    in_turn: bool,
    display_unconfirmed: bool,
    in_flight_set: bool,
    last_outcome: Option<GoalDaemonReply>,
    generation: u64,
    completed_generation: u64,
    shutting_down: bool,
}

impl GoalWorkerState {
    fn has_active_session(&self) -> bool {
        !self.display.is_idle() || self.tokens.live_activity_token().is_some()
    }

    fn can_coalesce_apns(&self, goal: &str) -> bool {
        match &self.display {
            GoalDisplay::LiveActivity { goal: current, .. } => {
                current == goal && !self.display_unconfirmed
            }
            GoalDisplay::WaitingForDevice {
                goal: Some(current),
                pending_update: false,
                fallback_shown: false,
                ..
            } => current == goal,
            _ => false,
        }
    }

    fn on_connection_closed(&mut self) {
        self.display_unconfirmed = true;
        self.display.set_fallback_shown(false);
    }

    fn on_goal_refused(&mut self, error: &str) {
        if error == "not_owner" && self.display.has_apns_activity() {
            self.on_connection_closed();
        } else {
            self.display.clear_goal();
        }
    }

    fn on_ended(&mut self, token: &str) {
        self.tokens.mark_ended(token);
        self.display = GoalDisplay::Idle;
        self.paused_since = None;
        self.disconnected_since = None;
    }
}

#[derive(Clone, PartialEq, Eq)]
enum DesiredAction {
    Set(String),
    Clear,
}

enum DeliveryOp<'a> {
    Set(&'a str),
    Clear,
}

struct PushTarget {
    token: String,
    bundle_id: String,
}

enum Settle {
    End(PushTarget),
    Update(PushTarget, String),
    ClearFallback,
}

pub struct GoalDaemon {
    proxy_addr: String,
    proxy_token: String,
    apns: Option<Arc<ApnsClient>>,
    timings: GoalTimings,
    state: Arc<Mutex<GoalWorkerState>>,
    wake: Arc<Notify>,
    done: Arc<Notify>,
}

impl GoalDaemon {
    pub fn new(
        proxy_addr: String,
        proxy_token: String,
        apns: Option<ApnsClient>,
        timings: GoalTimings,
    ) -> Arc<Self> {
        Arc::new(Self {
            proxy_addr,
            proxy_token,
            apns: apns.map(Arc::new),
            timings,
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
                return GoalDaemonReply::err(None, "shutting_down");
            }
            st.generation += 1;
            let g = st.generation;
            st.desired = Some((action, g));
            g
        };
        self.wake.notify_one();
        if !wait {
            return GoalDaemonReply::queued();
        }
        self.wait_for_generation(target_gen)
            .await
            .unwrap_or_else(|| GoalDaemonReply {
                ok: true,
                queued: true,
                warning: Some("goal_delivery_timed_out".to_owned()),
                ..Default::default()
            })
    }

    async fn wait_for_generation(&self, target_gen: u64) -> Option<GoalDaemonReply> {
        let deadline = Instant::now() + DAEMON_WAIT_TIMEOUT;
        loop {
            let notified = self.done.notified();
            {
                let st = self.state.lock().await;
                if st.completed_generation >= target_gen {
                    return Some(st.last_outcome.clone().unwrap_or(GoalDaemonReply {
                        ok: true,
                        ..Default::default()
                    }));
                }
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return None;
            }
            let _ = tokio::time::timeout(remaining, notified).await;
        }
    }

    pub async fn shutdown(&self) {
        let target_gen = {
            let mut st = self.state.lock().await;
            st.shutting_down = true;
            let needs_clear = st.in_flight_set
                || st.has_active_session()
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
        if let Some(target_gen) = target_gen {
            let _ = self.wait_for_generation(target_gen).await;
        }
    }

    fn push_target(&self, st: &GoalWorkerState) -> Option<PushTarget> {
        let apns = self.apns.as_deref()?;
        let token = st.tokens.live_activity_token()?;
        apns.verify_device_environment(&st.tokens.environment)
            .ok()?;
        Some(PushTarget {
            token: token.to_owned(),
            bundle_id: st.tokens.bundle_id.clone(),
        })
    }

    fn next_check(&self, st: &GoalWorkerState, last_check: Instant) -> Option<Instant> {
        let health_poll = self.timings.health_poll;
        let interval = match &st.display {
            GoalDisplay::LocalNotification { .. } => return None,
            GoalDisplay::Idle => {
                self.push_target(st)?;
                health_poll
            }
            GoalDisplay::LiveActivity { .. } => match st.paused_since {
                Some(since) => return Some(since + self.hold(st)),
                None => health_poll,
            },
            GoalDisplay::WaitingForDevice {
                goal: Some(_),
                started_at,
                ..
            } if started_at.elapsed() < self.timings.token_fallback
                && self.push_target(st).is_none() =>
            {
                health_poll.min(TOKEN_WAIT_POLL_INTERVAL)
            }
            GoalDisplay::WaitingForDevice { .. } => health_poll,
        };
        Some(last_check + interval)
    }

    fn hold(&self, st: &GoalWorkerState) -> Duration {
        if st.in_turn {
            self.timings.turn_hold
        } else {
            self.timings.pause_hold
        }
    }

    async fn on_agent_returned(&self, in_turn: bool) {
        let mut st = self.state.lock().await;
        st.paused_since = None;
        st.in_turn = in_turn;
        drop(st);
        self.wake.notify_one();
    }

    async fn worker_loop(self: Arc<Self>) {
        let mut last_check = Instant::now();
        loop {
            let (next_item, shutting_down, next_check) = {
                let mut st = self.state.lock().await;
                let item = st.desired.take();
                if matches!(item, Some((DesiredAction::Set(_), _))) {
                    st.in_flight_set = true;
                }
                (item, st.shutting_down, self.next_check(&st, last_check))
            };
            let Some((action, mut generation)) = next_item else {
                if shutting_down {
                    return;
                }
                let notified = self.wake.notified();
                if let Some(at) = next_check {
                    tokio::select! {
                        _ = notified => {}
                        _ = tokio::time::sleep_until(at.into()) => {
                            self.poll_background_health().await;
                            last_check = Instant::now();
                        }
                    }
                } else {
                    notified.await;
                    last_check = Instant::now();
                }
                continue;
            };
            let reply = match action {
                DesiredAction::Set(goal) => self.process_set(goal, &mut generation).await,
                DesiredAction::Clear => self.deliver(DeliveryOp::Clear).await,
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

    async fn send_proxy(&self, goal: Option<&str>) -> Result<ProxyGoalResponse, String> {
        let payload = match goal {
            Some(text) => ProxyGoalPayload {
                goal: text.to_owned(),
                clear: false,
            },
            None => ProxyGoalPayload {
                goal: String::new(),
                clear: true,
            },
        };
        send_proxy_goal(&self.proxy_addr, &self.proxy_token, &payload)
            .await
            .map_err(|e| e.to_string())
    }

    async fn try_end_apns(
        &self,
        apns: &ApnsClient,
        token: &str,
        bundle_id: &str,
    ) -> Result<ApnsSendOutcome, ApnsError> {
        apns.send_live_activity(
            token,
            bundle_id,
            LiveActivityEventKind::End,
            APNS_END_GOAL,
            APNS_AGENT_TITLE,
        )
        .await
    }

    async fn fetch_tokens(&self) -> Option<ProxyActivityTokensResponse> {
        let ended = self.state.lock().await.tokens.ended_token_hash.clone();
        fetch_proxy_activity_tokens(&self.proxy_addr, &self.proxy_token, &ended)
            .await
            .ok()
    }

    async fn finish_activity(&self, token: &str) {
        self.state.lock().await.on_ended(token);
        let _ = self.fetch_tokens().await;
    }

    async fn refresh_tokens(&self) -> Option<ProxyActivityTokensResponse> {
        let resp = self.fetch_tokens().await?;
        let mut st = self.state.lock().await;
        if matches!(
            resp.error.as_deref(),
            None | Some("not_owner" | "control_paused")
        ) {
            st.disconnected_since = None;
            if resp.error.is_none() {
                st.paused_since = None;
            }
            if !resp.bundle_id.is_empty()
                && resp.activity_push_token.is_empty()
                && resp.activity_id.is_empty()
                && st.tokens.live_activity_token().is_some()
            {
                let ended = std::mem::take(&mut st.tokens.activity_token);
                st.on_ended(&ended);
            }
            st.tokens.apply_refresh(&resp);
        }
        drop(st);
        Some(resp)
    }

    async fn poll_activity_token(&self, attempts: usize) -> Option<(String, String)> {
        for _ in 0..attempts {
            tokio::time::sleep(self.timings.token_retry).await;
            let _ = self.refresh_tokens().await;
            let st = self.state.lock().await;
            if let Some(tok) = st.tokens.live_activity_token() {
                return Some((st.tokens.bundle_id.clone(), tok.to_owned()));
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

    async fn send_apns_update(
        &self,
        apns: &ApnsClient,
        token: &str,
        bundle_id: &str,
        goal: &str,
        always_clear_proxy: bool,
    ) -> Result<ApnsSendOutcome, ApnsError> {
        let goal_changed = self.state.lock().await.display.last_apns_goal() != Some(goal);
        let outcome = apns
            .send_live_activity(
                token,
                bundle_id,
                LiveActivityEventKind::Update { goal_changed },
                goal,
                APNS_AGENT_TITLE,
            )
            .await?;
        let should_clear_proxy = {
            let mut st = self.state.lock().await;
            st.display.on_activity_live(goal.to_owned());
            st.display_unconfirmed = false;
            st.last_sent_at = Some(Instant::now());
            always_clear_proxy || st.display.fallback_shown()
        };
        if should_clear_proxy {
            self.clear_fallback().await;
        }
        Ok(outcome)
    }

    async fn clear_fallback(&self) {
        if self.send_proxy(None).await.is_ok() {
            self.state.lock().await.display.set_fallback_shown(false);
        }
    }

    async fn poll_background_health(&self) {
        let Some(apns) = self.apns.as_deref() else {
            return;
        };
        let asks_phone = {
            let st = self.state.lock().await;
            if st.desired.is_some() || st.shutting_down {
                return;
            }
            match st.display {
                GoalDisplay::LiveActivity { .. } => true,
                GoalDisplay::WaitingForDevice { .. } => self.push_target(&st).is_none(),
                GoalDisplay::Idle | GoalDisplay::LocalNotification { .. } => false,
            }
        };
        if asks_phone {
            self.check_phone().await;
        }
        self.settle(apns).await;
    }

    async fn check_phone(&self) {
        let reply = self.refresh_tokens().await;
        let fallback_goal = {
            let mut st = self.state.lock().await;
            if st.desired.is_some() {
                return;
            }
            let hold_over = st
                .paused_since
                .is_some_and(|since| since.elapsed() >= self.hold(&st));
            match reply.as_ref().map(|r| (r.error.as_deref(), r.call_active)) {
                Some((None, false)) => match &st.display {
                    GoalDisplay::WaitingForDevice {
                        goal: Some(goal),
                        started_at,
                        fallback_shown: false,
                        ..
                    } if self.push_target(&st).is_none()
                        && started_at.elapsed() >= self.timings.token_fallback =>
                    {
                        Some(goal.clone())
                    }
                    _ => None,
                },
                Some((None, true) | (Some("control_paused"), _)) => {
                    st.display.clear_goal();
                    None
                }
                Some((Some("not_owner"), _)) => {
                    st.paused_since.get_or_insert_with(Instant::now);
                    st.on_connection_closed();
                    if hold_over {
                        st.display.clear_goal();
                    }
                    None
                }
                Some(_) | None => {
                    let since = *st.disconnected_since.get_or_insert_with(Instant::now);
                    if hold_over || since.elapsed() >= self.timings.disconnect_grace {
                        st.disconnected_since = None;
                        st.display.clear_goal();
                    }
                    None
                }
            }
        };
        if let Some(goal) = fallback_goal
            && let Ok(shown) = self.send_proxy(Some(&goal)).await
            && shown.ok
            && shown.suppressed.is_none()
        {
            self.state.lock().await.display.set_fallback_shown(true);
        }
    }

    async fn settle(&self, apns: &ApnsClient) {
        let step = {
            let mut st = self.state.lock().await;
            if st.desired.is_some() {
                return;
            }
            let target = self.push_target(&st);
            match (&st.display, target) {
                (
                    GoalDisplay::Idle | GoalDisplay::WaitingForDevice { goal: None, .. },
                    Some(target),
                ) => Settle::End(target),
                (
                    GoalDisplay::WaitingForDevice {
                        goal: Some(goal),
                        pending_update: true,
                        ..
                    },
                    Some(target),
                ) => Settle::Update(target, goal.clone()),
                (
                    GoalDisplay::WaitingForDevice {
                        goal: Some(goal), ..
                    },
                    Some(_),
                ) => {
                    let goal = goal.clone();
                    st.display.on_activity_live(goal);
                    if !st.display.fallback_shown() {
                        return;
                    }
                    Settle::ClearFallback
                }
                (GoalDisplay::WaitingForDevice { started_at, .. }, None)
                    if started_at.elapsed() >= self.timings.start_give_up =>
                {
                    st.display.on_start_given_up();
                    st.paused_since = None;
                    st.disconnected_since = None;
                    return;
                }
                (
                    GoalDisplay::LiveActivity {
                        fallback_shown: true,
                        ..
                    },
                    _,
                ) => Settle::ClearFallback,
                _ => return,
            }
        };
        match step {
            Settle::End(target) => {
                if matches!(
                    self.try_end_apns(apns, &target.token, &target.bundle_id)
                        .await,
                    Ok(_) | Err(ApnsError::Rejected { status: 410, .. })
                ) {
                    self.finish_activity(&target.token).await;
                }
            }
            Settle::Update(target, goal) => {
                if let Err(ApnsError::Rejected { status: 410, .. }) = self
                    .send_apns_update(apns, &target.token, &target.bundle_id, &goal, false)
                    .await
                {
                    self.state.lock().await.tokens.mark_ended(&target.token);
                    let _ = self.fetch_tokens().await;
                }
            }
            Settle::ClearFallback => self.clear_fallback().await,
        }
    }

    async fn process_set(&self, mut goal: String, generation: &mut u64) -> GoalDaemonReply {
        let (coalesced, wait_for) = {
            let mut st = self.state.lock().await;
            st.paused_since = None;
            let delay =
                if st.display.has_apns_activity() || st.tokens.live_activity_token().is_some() {
                    st.last_sent_at
                        .map(|t| self.timings.min_update_interval.saturating_sub(t.elapsed()))
                        .unwrap_or(Duration::ZERO)
                } else {
                    Duration::ZERO
                };
            (st.can_coalesce_apns(&goal), delay)
        };
        if coalesced {
            return GoalDaemonReply::ok_event(Some("apns"), "coalesced");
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
                    DesiredAction::Clear => return self.deliver(DeliveryOp::Clear).await,
                    DesiredAction::Set(newer) => goal = newer,
                }
            }
            if self.state.lock().await.can_coalesce_apns(&goal) {
                return GoalDaemonReply::ok_event(Some("apns"), "coalesced");
            }
        }
        self.deliver(DeliveryOp::Set(&goal)).await
    }

    async fn deliver(&self, op: DeliveryOp<'_>) -> GoalDaemonReply {
        match op {
            DeliveryOp::Set(goal) => {
                if let Some(reply) = self.try_apns_set(goal).await {
                    return reply;
                }
                self.deliver_proxy_set(goal).await
            }
            DeliveryOp::Clear => {
                let proxy_res = self.send_proxy(None).await;
                if let Some(reply) = self.try_apns_clear().await {
                    return reply;
                }
                self.state.lock().await.display = GoalDisplay::Idle;
                match proxy_res {
                    Ok(resp) if resp.ok => GoalDaemonReply::cleared("proxy", "clear"),
                    Ok(resp) => GoalDaemonReply::ok_warning(
                        Some("proxy"),
                        None,
                        resp.error.unwrap_or_default(),
                        Some(false),
                    ),
                    Err(err) => GoalDaemonReply::ok_warning(Some("proxy"), None, err, Some(false)),
                }
            }
        }
    }

    async fn try_apns_set(&self, goal: &str) -> Option<GoalDaemonReply> {
        let apns = self.apns.as_deref()?;
        if let Some(tok_resp) = self.refresh_tokens().await {
            if let Some(err) = tok_resp.error {
                self.state.lock().await.on_goal_refused(&err);
                return Some(GoalDaemonReply::err(Some("apns"), err));
            }
            if tok_resp.call_active {
                self.state.lock().await.display.clear_goal();
                return Some(GoalDaemonReply::ok_event(
                    Some("apns"),
                    "suppressed:call_active",
                ));
            }
        }

        let (env, bundle_id, start_tok, mut act_tok, started_at) = {
            let st = self.state.lock().await;
            (
                st.tokens.environment.clone(),
                st.tokens.bundle_id.clone(),
                st.tokens.start_token.clone(),
                st.tokens.live_activity_token().unwrap_or("").to_owned(),
                st.display.started_at(),
            )
        };
        if apns.verify_device_environment(&env).is_err() {
            return None;
        }
        if !act_tok.is_empty() && started_at.is_none() {
            let _ = self.try_end_apns(apns, &act_tok, &bundle_id).await;
            self.finish_activity(&act_tok).await;
            act_tok.clear();
        }
        if act_tok.is_empty()
            && started_at
                .is_some_and(|t| t.elapsed() < Duration::from_millis(APNS_START_COOLDOWN_MS))
            && let Some((_, fresh)) = self.poll_activity_token(4).await
        {
            act_tok = fresh;
        }

        if !act_tok.is_empty() {
            match self
                .send_apns_update(apns, &act_tok, &bundle_id, goal, true)
                .await
            {
                Ok(outcome) => return Some(GoalDaemonReply::apns_accepted(outcome, None)),
                Err(ApnsError::Rejected { status: 410, .. }) => {
                    self.finish_activity(&act_tok).await;
                    if start_tok.is_empty() {
                        return None;
                    }
                    return self
                        .send_apns_start(apns, &start_tok, &bundle_id, goal)
                        .await;
                }
                Err(_) => return None,
            }
        }
        if started_at.is_some_and(|t| t.elapsed() < self.timings.start_give_up) {
            let should_fallback = {
                let mut st = self.state.lock().await;
                st.display.on_waiting_goal_set(goal.to_owned());
                st.last_sent_at = Some(Instant::now());
                st.display.fallback_shown()
                    || st
                        .display
                        .started_at()
                        .is_some_and(|t| t.elapsed() >= self.timings.token_fallback)
            };
            if should_fallback
                && let Ok(resp) = self.send_proxy(Some(goal)).await
                && resp.ok
            {
                self.state
                    .lock()
                    .await
                    .display
                    .set_fallback_shown(resp.suppressed.is_none());
                return Some(GoalDaemonReply::ok_warning(
                    Some("proxy"),
                    Some("fallback"),
                    "activity_token_timeout_fallback",
                    None,
                ));
            }
            return Some(GoalDaemonReply::ok_warning(
                Some("apns"),
                Some("waiting_activity_token"),
                "activity_token_not_ready",
                None,
            ));
        }
        if !start_tok.is_empty() {
            return self
                .send_apns_start(apns, &start_tok, &bundle_id, goal)
                .await;
        }
        None
    }

    async fn send_apns_start(
        &self,
        apns: &ApnsClient,
        start_tok: &str,
        bundle_id: &str,
        goal: &str,
    ) -> Option<GoalDaemonReply> {
        let outcome = apns
            .send_live_activity(
                start_tok,
                bundle_id,
                LiveActivityEventKind::Start,
                goal,
                APNS_AGENT_TITLE,
            )
            .await
            .ok()?;
        let now = Instant::now();
        {
            let mut st = self.state.lock().await;
            st.display.on_apns_started(goal.to_owned(), now);
            st.display_unconfirmed = false;
            st.last_sent_at = Some(now);
        }
        let _ = self.send_proxy(None).await;
        Some(GoalDaemonReply::apns_accepted(outcome, None))
    }

    async fn deliver_proxy_set(&self, goal: &str) -> GoalDaemonReply {
        match self.send_proxy(Some(goal)).await {
            Ok(resp) if resp.ok => {
                let mut st = self.state.lock().await;
                if resp.suppressed.is_some() {
                    st.display.clear_goal();
                } else {
                    st.display.on_proxy_shown(goal.to_owned());
                    st.last_sent_at = Some(Instant::now());
                }
                let event = if let Some(ref sup) = resp.suppressed {
                    format!("suppressed:{sup}")
                } else if resp.updated {
                    "update".to_owned()
                } else {
                    "set".to_owned()
                };
                GoalDaemonReply {
                    ok: true,
                    transport: Some("proxy".to_owned()),
                    event: Some(event),
                    warning: resp.suppressed,
                    ..Default::default()
                }
            }
            Ok(resp) => {
                let error = resp.error.unwrap_or_default();
                self.state.lock().await.on_goal_refused(&error);
                GoalDaemonReply::err(Some("proxy"), error)
            }
            Err(err) => {
                self.state.lock().await.display.clear_goal();
                GoalDaemonReply::err(Some("proxy"), err)
            }
        }
    }

    async fn try_apns_clear(&self) -> Option<GoalDaemonReply> {
        let apns = self.apns.as_deref()?;
        let _ = self.refresh_tokens().await;
        let (env, mut bundle_id, mut act_tok, has_started) = {
            let st = self.state.lock().await;
            (
                st.tokens.environment.clone(),
                st.tokens.bundle_id.clone(),
                st.tokens.live_activity_token().unwrap_or("").to_owned(),
                st.display.has_apns_activity(),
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
            return Some(match self.try_end_apns(apns, &act_tok, &bundle_id).await {
                Ok(outcome) => {
                    self.finish_activity(&act_tok).await;
                    GoalDaemonReply::apns_accepted(outcome, Some(true))
                }
                Err(ApnsError::Rejected { status: 410, .. }) => {
                    self.finish_activity(&act_tok).await;
                    GoalDaemonReply::cleared("apns", "already_ended")
                }
                Err(err) => {
                    self.state.lock().await.display.clear_goal();
                    GoalDaemonReply::ok_warning(Some("apns"), None, err.to_string(), Some(false))
                }
            });
        }
        if has_started {
            self.state.lock().await.display.clear_goal();
            return Some(GoalDaemonReply::ok_warning(
                Some("apns"),
                None,
                "activity_end_deferred",
                Some(false),
            ));
        }
        None
    }

    pub async fn serve(
        self: Arc<Self>,
        sock_path: &Path,
        device: Option<DeviceHandle>,
    ) -> Result<(), String> {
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
                _ = tokio::signal::ctrl_c() => break,
                _ = term_wait => break,
                _ = stop_notify.notified() => break,
                accepted = listener.accept() => match accepted {
                    Ok((stream, _)) => {
                        let daemon = self.clone();
                        let device = device.clone();
                        let stop = stop_notify.clone();
                        tokio::spawn(async move {
                            let _ = handle_client(stream, daemon, device, stop).await;
                        });
                    }
                    Err(_) => tokio::time::sleep(Duration::from_millis(50)).await,
                },
            }
        }

        if let Some(device) = device {
            device.close().await;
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
    device: Option<DeviceHandle>,
    stop: Arc<Notify>,
) -> Result<(), std::io::Error> {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    if reader.read_line(&mut line).await? == 0 {
        return Ok(());
    }
    let reply = match serde_json::from_str::<GoalDaemonRequest>(line.trim()) {
        Ok(GoalDaemonRequest::Control(request)) => {
            let Some(device) = device.filter(|_| request.proxy_addr == daemon.proxy_addr) else {
                return send_line(&mut write_half, &GoalDaemonReply::err(None, "other_device"))
                    .await;
            };
            let goal = request
                .goal
                .as_deref()
                .and_then(|goal| validate_goal(goal, &[]).ok());
            let in_turn = request.turn.is_some();
            let show_goal = move || {
                tokio::spawn(async move {
                    daemon.on_agent_returned(in_turn).await;
                    if let Some(goal) = goal {
                        let set = DesiredAction::Set(goal);
                        daemon.enqueue_and_maybe_wait(set, false).await;
                    }
                });
            };
            let mut gone = String::new();
            return tokio::select! {
                result = device.run(*request, show_goal) => {
                    let reply = ControlReply { result };
                    send_line(&mut write_half, &reply).await
                }
                _ = reader.read_line(&mut gone) => Ok(()),
            };
        }
        Ok(GoalDaemonRequest::Set { goal, wait }) => match validate_goal(&goal, &[]) {
            Ok(clean) => {
                daemon
                    .enqueue_and_maybe_wait(DesiredAction::Set(clean), wait)
                    .await
            }
            Err(err) => GoalDaemonReply::err(None, err.to_string()),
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
                transport: Some(
                    if daemon.apns.is_some() {
                        "apns"
                    } else {
                        "proxy"
                    }
                    .to_owned(),
                ),
                event: st.display.current_goal().map(|_| "active".to_owned()),
                ..Default::default()
            }
        }
        Ok(GoalDaemonRequest::Release { turn }) => {
            let last = match &device {
                Some(device) => device.release(turn).await,
                None => false,
            };
            if last {
                daemon
                    .enqueue_and_maybe_wait(DesiredAction::Clear, false)
                    .await;
            }
            GoalDaemonReply::queued()
        }
        Ok(GoalDaemonRequest::Stop) => {
            stop.notify_one();
            GoalDaemonReply::ok_event(None, "stopping")
        }
        Err(_) => GoalDaemonReply::err(None, "invalid_request"),
    };
    send_line(&mut write_half, &reply).await
}

async fn send_line(
    stream: &mut (impl AsyncWrite + Unpin),
    reply: &impl Serialize,
) -> Result<(), std::io::Error> {
    let mut encoded = serde_json::to_vec(reply)?;
    encoded.push(b'\n');
    stream.write_all(&encoded).await?;
    stream.flush().await
}

pub async fn run_on_daemon(sock_path: &Path, request: DeviceRequest) -> Option<CommandResult> {
    let mut stream = UnixStream::connect(sock_path).await.ok()?;
    let lost = || {
        Some(Err(json!({
            "ok": false,
            "error": "goal-daemon closed without a reply; read the screen before sending it again",
            "delivery_uncertain": true,
        })))
    };
    if send_line(&mut stream, &GoalDaemonRequest::Control(Box::new(request)))
        .await
        .is_err()
    {
        return lost();
    }
    let mut line = String::new();
    match BufReader::new(stream).read_line(&mut line).await {
        Ok(count) if count > 0 => serde_json::from_str::<ControlReply>(&line)
            .ok()
            .map(|reply| reply.result),
        _ => lost(),
    }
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
        return Ok(GoalDaemonReply::queued());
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
            GoalTimings {
                min_update_interval: Duration::from_millis(60),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
            GoalTimings {
                min_update_interval: Duration::from_secs(5),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            GoalTimings {
                min_update_interval: Duration::from_millis(50),
                health_poll: Duration::from_millis(60),
                disconnect_grace: Duration::from_millis(100),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
            GoalTimings::default(),
        );
        let err = daemon.serve(&regular, None).await.unwrap_err();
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
            GoalTimings {
                min_update_interval: Duration::from_millis(50),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
            GoalTimings {
                min_update_interval: Duration::from_millis(30),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
        let cleared = Arc::new(Notify::new());
        let cleared_srv = cleared.clone();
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
                        if c && allow_act_srv.load(Ordering::SeqCst) {
                            cleared_srv.notify_one();
                        }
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
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            GoalTimings {
                min_update_interval: Duration::from_millis(30),
                health_poll: Duration::from_millis(50),
                disconnect_grace: Duration::from_secs(5),
                token_fallback: Duration::from_millis(120),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
        tokio::time::timeout(Duration::from_secs(5), cleared.notified())
            .await
            .expect("late token should clear the fallback after APNs accepts the update");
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
        let cleared = Arc::new(Notify::new());
        let cleared_srv = cleared.clone();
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
                        if c && allow_act_srv.load(Ordering::SeqCst) {
                            cleared_srv.notify_one();
                        }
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
        let apns_events = Arc::new(Mutex::new(Vec::<(Value, u16)>::new()));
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
                    if ev == "update" && fail_next_srv.swap(false, Ordering::SeqCst) {
                        code = 503;
                    }
                    apns_events_srv.lock().await.push((val, code));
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
        let daemon = GoalDaemon::new(
            proxy_addr,
            "0123456789abcdef0123456789abcdef".to_owned(),
            Some(client),
            GoalTimings {
                min_update_interval: Duration::from_millis(20),
                health_poll: Duration::from_millis(50),
                disconnect_grace: Duration::from_secs(5),
                token_fallback: Duration::from_millis(80),
                ..Default::default()
            },
        );
        let serve_sock = sock_path.clone();
        let serve_daemon = daemon.clone();
        let serve_task = tokio::spawn(async move {
            let _ = serve_daemon.serve(&serve_sock, None).await;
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
        tokio::time::timeout(Duration::from_secs(5), cleared.notified())
            .await
            .expect("late token should clear the fallback after APNs accepts the update");
        {
            let evs = apns_events.lock().await;
            let updates: Vec<_> = evs
                .iter()
                .filter(|(val, _)| val["aps"]["event"] == "update")
                .collect();
            assert_eq!(
                updates.iter().map(|(_, code)| *code).collect::<Vec<_>>(),
                [503, 200]
            );
            for (val, _) in updates {
                assert_eq!(val["aps"]["content-state"]["goalText"], "Goal B");
                assert_eq!(
                    val["aps"]["alert"],
                    json!({"title": {"loc-key": "goalAgentTitle"}, "body": "Goal B"})
                );
                assert!(val["aps"].get("sound").is_none());
            }
        }

        daemon.state.lock().await.on_connection_closed();
        let repeated = send_goal_daemon_request(
            &sock_path,
            &GoalDaemonRequest::Set {
                goal: "Goal B".to_owned(),
                wait: true,
            },
        )
        .await
        .unwrap();
        assert_eq!(repeated.event.as_deref(), Some("update"));
        {
            let evs = apns_events.lock().await;
            let aps = &evs.last().unwrap().0["aps"];
            assert_eq!(aps["event"], "update");
            assert!(aps.get("alert").is_none());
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
