use crate::bridge::adk::AdkClient;
use crate::control::keychain::{NotifyKind, NotifyOption, ProxyNotifyPayload};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{broadcast, watch};
use tokio::task::JoinHandle;

const MAX_HISTORY_EVENTS: usize = 256;
const MAX_ACKED_IDS_PER_DEVICE: usize = 4096;
const DEFAULT_FAST_POLL_INTERVAL: Duration = Duration::from_secs(1);
const DEFAULT_SLOW_POLL_INTERVAL: Duration = Duration::from_secs(3);
const DEFAULT_SLOW_AFTER: Duration = Duration::from_secs(30);
const DEFAULT_ORPHAN_GRACE: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TurnWatchTarget {
    AnyBase,
    BaseChannel { provider: String },
    Thread(String),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TaskFinishedEvent {
    pub seq: u64,
    pub event_id: String,
    pub source: String,
    pub kind: String,
    pub agent_id: String,
    pub agent_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub title: String,
    pub summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notification_body: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<NotifyOption>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct TurnWatchKey {
    agent_id: String,
    channel_id: Option<String>,
}

struct ActiveTurnWatch {
    handle: JoinHandle<()>,
    turn_ids: Arc<Mutex<Vec<Option<String>>>>,
}

#[derive(Default)]
struct DeviceAckSet {
    order: VecDeque<String>,
    set: HashSet<String>,
}

impl DeviceAckSet {
    fn insert(&mut self, id: &str) -> bool {
        if self.set.contains(id) {
            return false;
        }
        if self.order.len() >= MAX_ACKED_IDS_PER_DEVICE
            && let Some(evicted) = self.order.pop_front()
        {
            self.set.remove(&evicted);
        }
        let owned = id.to_owned();
        self.set.insert(owned.clone());
        self.order.push_back(owned);
        true
    }

    fn contains(&self, id: &str) -> bool {
        self.set.contains(id)
    }
}

#[derive(Default)]
struct HubInner {
    next_seq: u64,
    history: VecDeque<TaskFinishedEvent>,
    in_call_by_device: HashMap<String, usize>,
    acked_by_device: HashMap<String, DeviceAckSet>,
    active_watches: HashMap<TurnWatchKey, ActiveTurnWatch>,
}

pub struct TaskEventSubscriberGuard {
    hub: Arc<TaskEventHub>,
    device_key: String,
    in_call: bool,
}

impl Drop for TaskEventSubscriberGuard {
    fn drop(&mut self) {
        if self.in_call {
            if let Ok(mut inner) = self.hub.inner.lock()
                && let Some(count) = inner.in_call_by_device.get_mut(&self.device_key)
            {
                if *count <= 1 {
                    inner.in_call_by_device.remove(&self.device_key);
                } else {
                    *count -= 1;
                }
            }
            self.hub.bump_state();
        }
    }
}

pub struct TaskEventHub {
    inner: Mutex<HubInner>,
    tx: broadcast::Sender<TaskFinishedEvent>,
    state_tx: watch::Sender<u64>,
    state_version: AtomicU64,
    fast_poll_interval: Duration,
    slow_poll_interval: Duration,
    slow_after: Duration,
    orphan_grace: Duration,
}

impl Default for TaskEventHub {
    fn default() -> Self {
        Self::new(
            DEFAULT_FAST_POLL_INTERVAL,
            DEFAULT_SLOW_POLL_INTERVAL,
            DEFAULT_SLOW_AFTER,
            DEFAULT_ORPHAN_GRACE,
        )
    }
}

impl TaskEventHub {
    pub fn new(
        fast_poll_interval: Duration,
        slow_poll_interval: Duration,
        slow_after: Duration,
        orphan_grace: Duration,
    ) -> Self {
        let (tx, _) = broadcast::channel(256);
        let (state_tx, _) = watch::channel(0);
        Self {
            inner: Mutex::new(HubInner::default()),
            tx,
            state_tx,
            state_version: AtomicU64::new(0),
            fast_poll_interval: fast_poll_interval.max(Duration::from_millis(5)),
            slow_poll_interval: slow_poll_interval.max(Duration::from_millis(5)),
            slow_after,
            orphan_grace: orphan_grace.max(Duration::from_millis(20)),
        }
    }

    fn bump_state(&self) {
        let next = self.state_version.fetch_add(1, Ordering::AcqRel) + 1;
        let _ = self.state_tx.send(next);
    }

    pub fn subscribe_state(&self) -> watch::Receiver<u64> {
        self.state_tx.subscribe()
    }

    pub fn has_in_call_subscriber_for(&self, device_key: Option<&str>) -> bool {
        let Some(key) = device_key.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.inner
            .lock()
            .map(|inner| inner.in_call_by_device.get(key).copied().unwrap_or(0) > 0)
            .unwrap_or(false)
    }

    pub fn subscribe(
        self: &Arc<Self>,
        device_key: &str,
        after_seq: Option<u64>,
        in_call: bool,
    ) -> (
        Vec<TaskFinishedEvent>,
        broadcast::Receiver<TaskFinishedEvent>,
        TaskEventSubscriberGuard,
    ) {
        let rx = self.tx.subscribe();
        let replay = match self.inner.lock() {
            Ok(mut inner) => {
                if in_call {
                    *inner
                        .in_call_by_device
                        .entry(device_key.to_owned())
                        .or_insert(0) += 1;
                }
                match after_seq {
                    Some(seq) => inner
                        .history
                        .iter()
                        .filter(|ev| ev.seq > seq)
                        .cloned()
                        .collect(),
                    None => Vec::new(),
                }
            }
            Err(_) => Vec::new(),
        };
        if in_call {
            self.bump_state();
        }
        let guard = TaskEventSubscriberGuard {
            hub: Arc::clone(self),
            device_key: device_key.to_owned(),
            in_call,
        };
        (replay, rx, guard)
    }

    pub fn recent_turn_event(
        &self,
        agent_id: &str,
        channel_id: Option<&str>,
        turn_id: Option<&str>,
    ) -> Option<TaskFinishedEvent> {
        let target_turn = turn_id.map(str::trim).filter(|s| !s.is_empty())?;
        let target_channel = channel_id.map(str::trim).filter(|s| !s.is_empty());
        self.inner.lock().ok().and_then(|inner| {
            inner
                .history
                .iter()
                .rev()
                .find(|ev| {
                    ev.source == "agent_turn"
                        && ev.agent_id == agent_id
                        && ev.turn_id.as_deref() == Some(target_turn)
                        && (target_channel.is_none() || ev.channel_id.as_deref() == target_channel)
                })
                .cloned()
        })
    }

    pub fn event_agent_id(&self, event_id: &str) -> Option<String> {
        let trimmed = event_id.trim();
        self.inner.lock().ok().and_then(|inner| {
            inner
                .history
                .iter()
                .rev()
                .find(|ev| ev.event_id == trimmed)
                .map(|ev| ev.agent_id.clone())
        })
    }

    pub fn ack(&self, device_key: &str, event_id: &str) -> bool {
        let trimmed = event_id.trim();
        let key = device_key.trim();
        if trimmed.is_empty() || key.is_empty() {
            return false;
        }
        let inserted = match self.inner.lock() {
            Ok(mut inner) => inner
                .acked_by_device
                .entry(key.to_owned())
                .or_default()
                .insert(trimmed),
            Err(_) => return false,
        };
        if inserted {
            self.bump_state();
        }
        true
    }

    pub fn is_acked_for(&self, device_key: Option<&str>, event_id: &str) -> bool {
        let Some(key) = device_key.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.inner
            .lock()
            .map(|inner| {
                inner
                    .acked_by_device
                    .get(key)
                    .is_some_and(|set| set.contains(event_id))
            })
            .unwrap_or(false)
    }

    pub fn publish_notifier_item(
        &self,
        payload: &ProxyNotifyPayload,
        agent_name: Option<&str>,
        notification_body: Option<&str>,
    ) -> Option<TaskFinishedEvent> {
        let kind = match payload.kind {
            NotifyKind::Completed => "completed",
            NotifyKind::Failed => "failed",
            NotifyKind::Decision => "decision",
        };
        let resolved_name = agent_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let id = payload.agent_id.trim();
                if id.is_empty() { "Mobile Desk" } else { id }
            })
            .to_owned();
        let channel_id = {
            let trimmed = payload.channel_id.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        };
        self.publish_event(
            payload.id.clone(),
            "notifier".to_owned(),
            kind.to_owned(),
            payload.agent_id.clone(),
            resolved_name,
            channel_id,
            None,
            payload.title.clone(),
            payload.body.clone(),
            notification_body.map(str::to_owned),
            payload.options.clone(),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn publish_event(
        &self,
        event_id: String,
        source: String,
        kind: String,
        agent_id: String,
        agent_name: String,
        channel_id: Option<String>,
        turn_id: Option<String>,
        title: String,
        summary: String,
        notification_body: Option<String>,
        options: Vec<NotifyOption>,
    ) -> Option<TaskFinishedEvent> {
        let ev = {
            let mut inner = self.inner.lock().ok()?;
            if inner
                .history
                .iter()
                .any(|existing| existing.event_id == event_id)
            {
                return None;
            }
            inner.next_seq += 1;
            let ev = TaskFinishedEvent {
                seq: inner.next_seq,
                event_id,
                source,
                kind,
                agent_id,
                agent_name,
                channel_id,
                turn_id,
                title,
                summary,
                notification_body,
                options,
            };
            if inner.history.len() >= MAX_HISTORY_EVENTS {
                inner.history.pop_front();
            }
            inner.history.push_back(ev.clone());
            ev
        };
        let _ = self.tx.send(ev.clone());
        Some(ev)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn watch_agent_turn(
        self: &Arc<Self>,
        adk: AdkClient,
        agent_id: String,
        agent_name: String,
        channel_id: Option<String>,
        target: TurnWatchTarget,
        turn_id: Option<String>,
    ) {
        let normalized_channel = channel_id
            .map(|c| c.trim().to_owned())
            .filter(|c| !c.is_empty());
        let normalized_turn = turn_id
            .map(|t| t.trim().to_owned())
            .filter(|t| !t.is_empty());
        let key = TurnWatchKey {
            agent_id: agent_id.clone(),
            channel_id: normalized_channel.clone(),
        };
        let mut inner = match self.inner.lock() {
            Ok(guard) => guard,
            Err(_) => return,
        };
        if let Some(existing) = inner.active_watches.get(&key) {
            if !existing.handle.is_finished() {
                if let Ok(mut turns) = existing.turn_ids.lock()
                    && !turns.contains(&normalized_turn)
                {
                    turns.push(normalized_turn);
                }
                return;
            }
            inner.active_watches.remove(&key);
        }
        let turn_ids = Arc::new(Mutex::new(vec![normalized_turn]));
        let turn_ids_for_task = Arc::clone(&turn_ids);
        let hub = Arc::clone(self);
        let key_for_task = key.clone();
        let fast_interval = self.fast_poll_interval;
        let slow_interval = self.slow_poll_interval;
        let slow_after = self.slow_after;
        let orphan_grace = self.orphan_grace;
        let handle = tokio::spawn(async move {
            let started = tokio::time::Instant::now();
            let mut orphaned_since: Option<tokio::time::Instant> = None;
            let mut saw_active = false;
            let mut consecutive_idle = 0u8;
            let terminal_kind = loop {
                if hub.tx.receiver_count() == 0 {
                    let since = *orphaned_since.get_or_insert_with(tokio::time::Instant::now);
                    if since.elapsed() >= orphan_grace {
                        break None;
                    }
                } else {
                    orphaned_since = None;
                }
                if let Ok((status, body)) = adk.fetch_agent_turn(&agent_id).await
                    && status.is_success()
                {
                    let (active, kind) = inspect_turn_status(&body, &target);
                    if active {
                        saw_active = true;
                        consecutive_idle = 0;
                    } else {
                        consecutive_idle = consecutive_idle.saturating_add(1);
                        if saw_active || consecutive_idle >= 2 {
                            break Some(kind);
                        }
                    }
                }
                let poll_interval = if started.elapsed() < slow_after {
                    fast_interval
                } else {
                    slow_interval
                };
                tokio::time::sleep(poll_interval).await;
            };
            if let Ok(mut inner) = hub.inner.lock() {
                inner.active_watches.remove(&key_for_task);
            }
            if let Some(kind) = terminal_kind {
                let collected_turns = turn_ids_for_task
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_else(|_| vec![None]);
                for watched_turn in collected_turns {
                    let event_id = match watched_turn.as_deref() {
                        Some(tid) => format!("turn:{agent_id}:{tid}:{kind}"),
                        None => format!(
                            "turn:{agent_id}:{}:{kind}",
                            hub.state_version.fetch_add(1, Ordering::AcqRel) + 1
                        ),
                    };
                    let _ = hub.publish_event(
                        event_id,
                        "agent_turn".to_owned(),
                        kind.to_owned(),
                        agent_id.clone(),
                        agent_name.clone(),
                        normalized_channel.clone(),
                        watched_turn,
                        agent_name.clone(),
                        String::new(),
                        None,
                        Vec::new(),
                    );
                }
            }
        });
        inner
            .active_watches
            .insert(key, ActiveTurnWatch { handle, turn_ids });
    }
}

fn is_empty_channel(value: Option<&Value>) -> bool {
    match value.and_then(Value::as_str) {
        Some(s) => s.trim().is_empty(),
        None => true,
    }
}

fn provider_matches(value: Option<&Value>, expected: &str) -> bool {
    value
        .and_then(Value::as_str)
        .is_some_and(|p| p.trim().eq_ignore_ascii_case(expected.trim()))
}

pub fn inspect_turn_status(body: &Value, target: &TurnWatchTarget) -> (bool, &'static str) {
    match target {
        TurnWatchTarget::Thread(ch) => {
            let ch = ch.trim();
            if let Some(sessions) = body.get("active_sessions").and_then(Value::as_array) {
                for session in sessions {
                    let matches_channel = session
                        .get("thread_channel_id")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        == Some(ch);
                    if matches_channel {
                        let st = session.get("status").and_then(Value::as_str).unwrap_or("");
                        if is_active_status(st) {
                            return (true, "completed");
                        }
                        return (false, terminal_kind(st));
                    }
                }
            }
            let top_channel = body
                .get("thread_channel_id")
                .and_then(Value::as_str)
                .map(str::trim);
            if top_channel == Some(ch) {
                let st = body.get("status").and_then(Value::as_str).unwrap_or("");
                if is_active_status(st) {
                    return (true, "completed");
                }
                return (false, terminal_kind(st));
            }
            (false, "completed")
        }
        TurnWatchTarget::BaseChannel { provider } => {
            if let Some(sessions) = body.get("active_sessions").and_then(Value::as_array) {
                for session in sessions {
                    if is_empty_channel(session.get("thread_channel_id"))
                        && provider_matches(session.get("provider"), provider)
                    {
                        let st = session.get("status").and_then(Value::as_str).unwrap_or("");
                        if is_active_status(st) {
                            return (true, "completed");
                        }
                        return (false, terminal_kind(st));
                    }
                }
            }
            if is_empty_channel(body.get("thread_channel_id"))
                && provider_matches(body.get("provider"), provider)
            {
                let st = body.get("status").and_then(Value::as_str).unwrap_or("");
                if is_active_status(st) {
                    return (true, "completed");
                }
                let presence_busy = body
                    .get("turn_presence")
                    .and_then(|p| p.get("activity"))
                    .and_then(Value::as_str)
                    .is_some_and(|a| matches!(a, "busy" | "working" | "running"));
                if presence_busy {
                    return (true, "completed");
                }
                return (false, terminal_kind(st));
            }
            (false, "completed")
        }
        TurnWatchTarget::AnyBase => {
            let top_status = body.get("status").and_then(Value::as_str).unwrap_or("");
            if is_active_status(top_status) {
                return (true, "completed");
            }
            let presence_busy = body
                .get("turn_presence")
                .and_then(|p| p.get("activity"))
                .and_then(Value::as_str)
                .is_some_and(|a| matches!(a, "busy" | "working" | "running"));
            if presence_busy {
                return (true, "completed");
            }
            if let Some(sessions) = body.get("active_sessions").and_then(Value::as_array) {
                for session in sessions {
                    if is_empty_channel(session.get("thread_channel_id")) {
                        let st = session.get("status").and_then(Value::as_str).unwrap_or("");
                        if is_active_status(st) {
                            return (true, "completed");
                        }
                    }
                }
            }
            (false, terminal_kind(top_status))
        }
    }
}

pub(crate) fn is_active_status(status: &str) -> bool {
    matches!(
        status.trim().to_ascii_lowercase().as_str(),
        "turn_active" | "active" | "running" | "in_progress" | "working" | "busy"
    )
}

fn terminal_kind(status: &str) -> &'static str {
    match status.trim().to_ascii_lowercase().as_str() {
        "failed" | "error" => "failed",
        "stopped" | "cancelled" | "aborted" => "stopped",
        _ => "completed",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::config::fixtures::test_config;
    use serde_json::json;
    use std::sync::atomic::AtomicUsize;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn inspect_turn_status_base_channel_matches_null_thread_and_provider() {
        let cc_working = json!({
            "status": "turn_active",
            "provider": "claude",
            "thread_channel_id": null,
            "turn_presence": { "activity": "busy" },
            "active_sessions": [
                { "status": "turn_active", "provider": "claude", "thread_channel_id": null }
            ]
        });
        assert_eq!(
            inspect_turn_status(
                &cc_working,
                &TurnWatchTarget::BaseChannel {
                    provider: "claude".to_owned()
                }
            ),
            (true, "completed")
        );
        assert_eq!(
            inspect_turn_status(
                &cc_working,
                &TurnWatchTarget::BaseChannel {
                    provider: "codex".to_owned()
                }
            ),
            (false, "completed")
        );
        assert_eq!(
            inspect_turn_status(&cc_working, &TurnWatchTarget::Thread("999".to_owned())),
            (false, "completed")
        );

        let thread_working = json!({
            "status": "idle",
            "provider": "claude",
            "thread_channel_id": null,
            "active_sessions": [
                { "status": "turn_active", "provider": "claude", "thread_channel_id": "555" }
            ]
        });
        assert_eq!(
            inspect_turn_status(
                &thread_working,
                &TurnWatchTarget::BaseChannel {
                    provider: "claude".to_owned()
                }
            ),
            (false, "completed")
        );
        assert_eq!(
            inspect_turn_status(&thread_working, &TurnWatchTarget::Thread("555".to_owned())),
            (true, "completed")
        );

        let failed = json!({ "status": "failed", "active_sessions": [] });
        assert_eq!(
            inspect_turn_status(&failed, &TurnWatchTarget::AnyBase),
            (false, "failed")
        );
    }

    #[tokio::test]
    async fn shared_turn_watcher_queries_server_once_across_multiple_watchers_and_turns() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let turn_hits = Arc::new(AtomicUsize::new(0));
        let transcript_hits = Arc::new(AtomicUsize::new(0));
        let turn_hits_srv = Arc::clone(&turn_hits);
        let transcript_hits_srv = Arc::clone(&transcript_hits);

        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let turn_hits_c = Arc::clone(&turn_hits_srv);
                let transcript_hits_c = Arc::clone(&transcript_hits_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 1024];
                    let n = stream.read(&mut buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]);
                    if req.contains("/transcripts") {
                        transcript_hits_c.fetch_add(1, Ordering::SeqCst);
                    }
                    let count = turn_hits_c.fetch_add(1, Ordering::SeqCst);
                    let body = if count < 2 {
                        r#"{"status":"turn_active","provider":"claude","thread_channel_id":null,"active_sessions":[{"status":"turn_active","provider":"claude","thread_channel_id":null}]}"#
                    } else {
                        r#"{"status":"idle","provider":"claude","thread_channel_id":null,"active_sessions":[]}"#
                    };
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                });
            }
        });

        let dir = tempfile::tempdir().unwrap();
        let cfg = test_config(&dir, format!("http://{addr}"), String::new());
        let adk = AdkClient::from_config(&cfg);
        let hub = Arc::new(TaskEventHub::new(
            Duration::from_millis(10),
            Duration::from_millis(30),
            Duration::from_millis(25),
            Duration::from_secs(2),
        ));
        let (_, mut rx1, _g1) = hub.subscribe("dev-1", None, false);
        let (_, mut rx2, _g2) = hub.subscribe("dev-2", None, false);

        hub.watch_agent_turn(
            adk.clone(),
            "alpha".to_owned(),
            "Alpha".to_owned(),
            Some("1001".to_owned()),
            TurnWatchTarget::BaseChannel {
                provider: "claude".to_owned(),
            },
            Some("t-1".to_owned()),
        );
        hub.watch_agent_turn(
            adk.clone(),
            "alpha".to_owned(),
            "Alpha".to_owned(),
            Some("1001".to_owned()),
            TurnWatchTarget::BaseChannel {
                provider: "claude".to_owned(),
            },
            Some("t-2".to_owned()),
        );

        let ev1a = tokio::time::timeout(Duration::from_secs(2), rx1.recv())
            .await
            .unwrap()
            .unwrap();
        let ev1b = tokio::time::timeout(Duration::from_secs(2), rx1.recv())
            .await
            .unwrap()
            .unwrap();
        let ev2a = tokio::time::timeout(Duration::from_secs(2), rx2.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(ev1a.turn_id.as_deref(), Some("t-1"));
        assert_eq!(ev1b.turn_id.as_deref(), Some("t-2"));
        assert_eq!(ev1a, ev2a);
        assert_eq!(ev1a.source, "agent_turn");
        assert_eq!(ev1a.kind, "completed");
        assert_eq!(transcript_hits.load(Ordering::SeqCst), 0);
        assert_eq!(turn_hits.load(Ordering::SeqCst), 3);
        server.abort();
    }

    #[tokio::test]
    async fn long_running_turn_stays_watched_past_slow_threshold_without_transcript_reads() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let turn_hits = Arc::new(AtomicUsize::new(0));
        let turn_hits_srv = Arc::clone(&turn_hits);

        let server = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let hits = Arc::clone(&turn_hits_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 512];
                    let _ = stream.read(&mut buf).await;
                    let count = hits.fetch_add(1, Ordering::SeqCst);
                    let body = if count < 5 {
                        r#"{"status":"turn_active","provider":"claude","thread_channel_id":null,"active_sessions":[{"status":"turn_active","provider":"claude","thread_channel_id":null}]}"#
                    } else {
                        r#"{"status":"idle","provider":"claude","thread_channel_id":null,"active_sessions":[]}"#
                    };
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                });
            }
        });

        let dir = tempfile::tempdir().unwrap();
        let cfg = test_config(&dir, format!("http://{addr}"), String::new());
        let adk = AdkClient::from_config(&cfg);
        let hub = Arc::new(TaskEventHub::new(
            Duration::from_millis(8),
            Duration::from_millis(25),
            Duration::from_millis(20),
            Duration::from_secs(2),
        ));
        let (_, mut rx, _g) = hub.subscribe("dev-long", None, false);

        hub.watch_agent_turn(
            adk,
            "alpha".to_owned(),
            "Alpha".to_owned(),
            Some("1001".to_owned()),
            TurnWatchTarget::BaseChannel {
                provider: "claude".to_owned(),
            },
            Some("t-long".to_owned()),
        );

        let ev = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(ev.kind, "completed");
        assert_eq!(ev.turn_id.as_deref(), Some("t-long"));
        assert_eq!(turn_hits.load(Ordering::SeqCst), 6);
        let replayed = hub.recent_turn_event("alpha", Some("1001"), Some("t-long"));
        assert_eq!(replayed, Some(ev));
        server.abort();
    }

    #[test]
    fn per_device_in_call_and_ack_isolation() {
        let hub = Arc::new(TaskEventHub::default());
        assert!(!hub.has_in_call_subscriber_for(Some("dev-a")));
        assert!(!hub.has_in_call_subscriber_for(Some("dev-b")));
        let payload = ProxyNotifyPayload {
            id: "routine:r-1".to_owned(),
            kind: NotifyKind::Completed,
            agent_id: "alpha".to_owned(),
            channel_id: String::new(),
            title: "Alpha: Build".to_owned(),
            body: "Done".to_owned(),
            options: Vec::new(),
        };
        let first = hub
            .publish_notifier_item(&payload, Some("Alpha"), None)
            .expect("first publish");
        assert!(
            hub.publish_notifier_item(&payload, Some("Alpha"), None)
                .is_none()
        );
        assert_eq!(hub.event_agent_id("routine:r-1").as_deref(), Some("alpha"));

        let (replay, _rx, guard_a) = hub.subscribe("dev-a", Some(0), true);
        assert_eq!(replay, vec![first.clone()]);
        assert!(hub.has_in_call_subscriber_for(Some("dev-a")));
        assert!(!hub.has_in_call_subscriber_for(Some("dev-b")));
        assert!(hub.ack("dev-a", &first.event_id));
        assert!(hub.is_acked_for(Some("dev-a"), &first.event_id));
        assert!(!hub.is_acked_for(Some("dev-b"), &first.event_id));
        drop(guard_a);
        assert!(!hub.has_in_call_subscriber_for(Some("dev-a")));
    }
}
