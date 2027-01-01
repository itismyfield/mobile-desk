use crate::bridge::adk::AdkClient;
use crate::bridge::catchup::{CatchUpItem, RoutineAnswers, project_catchup};
use crate::bridge::config::{AgentCatalog, BridgeConfig};
use crate::bridge::revocation::Revocations;
use crate::bridge::server::Clock;
use crate::bridge::state::atomic_write_private;
use crate::bridge::task_events::TaskEventHub;
use crate::control::keychain::{
    NotifyError, NotifyKind, NotifyOption, ProxyNotifyPayload, load_proxy_token,
    send_proxy_notification,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashSet, VecDeque};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{broadcast, watch};
use tokio::task::JoinHandle;

const DEFAULT_MAX_SEEN_IDS: usize = 8192;
const MAX_BODY_CHARS: usize = 1000;
const MAX_NOTIFICATION_ACTIONS: usize = 4;
const DECISION_BODY: &str = "Decision waiting for your reply";

pub fn catchup_item_to_notify_payload(
    item: &CatchUpItem,
    agent_display_name: Option<&str>,
) -> Option<ProxyNotifyPayload> {
    let kind = if item.id.starts_with("decision:") && item.kind == "needs_reply" {
        NotifyKind::Decision
    } else if item.id.starts_with("routine:") && item.kind == "completed" {
        NotifyKind::Completed
    } else if item.id.starts_with("routine:") && item.kind == "failed" {
        NotifyKind::Failed
    } else {
        return None;
    };

    let raw_title = item.title.trim();
    let title = match agent_display_name.map(str::trim).filter(|s| !s.is_empty()) {
        Some(label) if !raw_title.is_empty() && !raw_title.starts_with(label) => {
            format!("{label}: {raw_title}")
        }
        Some(label) if raw_title.is_empty() => label.to_owned(),
        _ if !raw_title.is_empty() => raw_title.to_owned(),
        _ => "Mobile Desk".to_owned(),
    };

    let fallback_body = match kind {
        NotifyKind::Decision => DECISION_BODY,
        NotifyKind::Completed => "Routine completed",
        NotifyKind::Failed => "Routine failed",
    };
    let summary = item.summary.trim();
    let body = if summary.is_empty() {
        fallback_body.to_owned()
    } else if let Some((end, _)) = summary.char_indices().nth(MAX_BODY_CHARS) {
        format!("{}…", &summary[..end])
    } else {
        summary.to_owned()
    };

    Some(ProxyNotifyPayload {
        id: item.id.clone(),
        kind,
        agent_id: item.agent_id.clone(),
        channel_id: item.thread_id.clone().unwrap_or_default(),
        title,
        body,
        options: answerable_options(item),
    })
}

fn answerable_options(item: &CatchUpItem) -> Vec<NotifyOption> {
    if item.kind != "needs_reply" || item.multiple || item.options.len() > MAX_NOTIFICATION_ACTIONS
    {
        return Vec::new();
    }
    item.options
        .iter()
        .map(|option| NotifyOption {
            ordinal: option.ordinal,
            label: option.label.clone(),
        })
        .collect()
}

fn decision_body(item: &CatchUpItem) -> String {
    if item.options.is_empty() {
        return String::new();
    }
    let labels: Vec<&str> = item.options.iter().map(|o| o.label.as_str()).collect();
    labels.join("\n")
}

#[derive(Serialize, Deserialize)]
pub struct NotifyTracker {
    #[serde(default)]
    deferred: Vec<ProxyNotifyPayload>,
    #[serde(default)]
    bound_key: Option<String>,
    #[serde(default)]
    bound_addr: Option<String>,
    decisions_seeded: bool,
    routines_seeded: bool,
    #[serde(skip)]
    max_seen: usize,
    order: VecDeque<String>,
    #[serde(skip)]
    seen: HashSet<String>,
    #[serde(skip)]
    dirty: bool,
    #[serde(skip)]
    last_failure: Option<String>,
}

impl Default for NotifyTracker {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_SEEN_IDS)
    }
}

impl NotifyTracker {
    pub fn new(max_seen: usize) -> Self {
        Self {
            deferred: Vec::new(),
            bound_key: None,
            bound_addr: None,
            decisions_seeded: false,
            routines_seeded: false,
            max_seen: max_seen.max(1),
            order: VecDeque::new(),
            seen: HashSet::new(),
            last_failure: None,
            dirty: false,
        }
    }

    fn bind(&mut self, address: &str, key: Option<&str>) {
        if self.bound_addr.as_deref() != Some(address) {
            self.deferred.clear();
            self.bound_addr = Some(address.to_owned());
            self.bound_key = None;
            self.dirty = true;
        }
        if let Some(key) = key
            && self.bound_key.as_deref() != Some(key)
        {
            if self.bound_key.is_some() {
                self.deferred.clear();
            }
            self.bound_key = Some(key.to_owned());
            self.dirty = true;
        }
    }

    fn load(path: &Path) -> Result<Self, String> {
        let bytes = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e.to_string()),
        };
        let mut tracker: Self = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
        tracker.max_seen = DEFAULT_MAX_SEEN_IDS;
        tracker.seen.extend(tracker.order.iter().cloned());
        Ok(tracker)
    }

    fn save(&mut self, path: &Path) -> Result<(), String> {
        if self.dirty {
            let bytes = serde_json::to_vec(self).map_err(|e| e.to_string())?;
            atomic_write_private(path, &bytes)?;
            self.dirty = false;
        }
        Ok(())
    }

    pub fn is_seeded(&self) -> bool {
        self.decisions_seeded && self.routines_seeded
    }

    pub fn is_decisions_seeded(&self) -> bool {
        self.decisions_seeded
    }

    pub fn is_routines_seeded(&self) -> bool {
        self.routines_seeded
    }

    pub fn last_failure(&self) -> Option<&str> {
        self.last_failure.as_deref()
    }

    pub fn contains(&self, id: &str) -> bool {
        self.seen.contains(id)
    }

    fn remove_acked(&mut self, hub: &TaskEventHub, device_key: Option<&str>) {
        let mut remaining = Vec::with_capacity(self.deferred.len());
        let mut changed = false;
        for item in std::mem::take(&mut self.deferred) {
            if hub.is_acked_for(device_key, &item.id) {
                self.mark_seen(&item.id);
                changed = true;
            } else {
                remaining.push(item);
            }
        }
        self.deferred = remaining;
        if changed {
            self.dirty = true;
        }
    }

    fn discard_deferred(&mut self) {
        for item in std::mem::take(&mut self.deferred) {
            self.mark_seen(&item.id);
        }
        self.dirty = true;
    }

    pub fn mark_seen(&mut self, id: &str) {
        if id.is_empty() || self.seen.contains(id) {
            return;
        }
        if self.order.len() >= self.max_seen
            && let Some(evicted) = self.order.pop_front()
        {
            self.seen.remove(&evicted);
        }
        let owned = id.to_owned();
        self.seen.insert(owned.clone());
        self.order.push_back(owned);
        self.dirty = true;
    }

    fn note_failure(&mut self, kind: &str, detail: &str) {
        if self.last_failure.as_deref() != Some(kind) {
            eprintln!("mobile-call-bridge notifier: {kind}: {detail}");
            self.last_failure = Some(kind.to_owned());
        }
    }

    fn note_recovered(&mut self) {
        if let Some(previous) = self.last_failure.take() {
            eprintln!("mobile-call-bridge notifier: recovered from {previous}");
        }
    }

    pub fn collect_pending<'a, F>(
        &mut self,
        items: &'a [CatchUpItem],
        resolve_agent_name: F,
    ) -> Vec<ProxyNotifyPayload>
    where
        F: Fn(&str) -> Option<&'a str>,
    {
        self.collect_pending_with_health(items, true, true, resolve_agent_name)
    }

    pub fn collect_pending_with_health<'a, F>(
        &mut self,
        items: &'a [CatchUpItem],
        decisions_complete: bool,
        routines_complete: bool,
        resolve_agent_name: F,
    ) -> Vec<ProxyNotifyPayload>
    where
        F: Fn(&str) -> Option<&'a str>,
    {
        let mut pending = Vec::new();
        for item in items {
            let Some(payload) =
                catchup_item_to_notify_payload(item, resolve_agent_name(&item.agent_id))
            else {
                continue;
            };
            let source_seeded = match payload.kind {
                NotifyKind::Decision => self.decisions_seeded,
                NotifyKind::Completed | NotifyKind::Failed => self.routines_seeded,
            };
            if !source_seeded {
                self.mark_seen(&item.id);
                continue;
            }
            if !self.seen.contains(&item.id) {
                pending.push(payload);
            }
        }
        if !self.decisions_seeded && decisions_complete {
            self.decisions_seeded = true;
            self.dirty = true;
        }
        if !self.routines_seeded && routines_complete {
            self.routines_seeded = true;
            self.dirty = true;
        }
        pending
    }
}

fn classify_notify_error(err: &NotifyError) -> (&'static str, String, bool) {
    match err {
        NotifyError::Unauthorized => ("delivery_unauthorized", "unauthorized".to_owned(), true),
        NotifyError::PeerNotAllowed => (
            "delivery_peer_not_allowed",
            "peer_not_allowed".to_owned(),
            false,
        ),
        NotifyError::Transport(msg) => ("delivery_transport", msg.clone(), true),
        NotifyError::PayloadTooLarge(bytes) => (
            "delivery_payload_too_large",
            format!("{bytes} bytes"),
            false,
        ),
        NotifyError::InvalidAddress(_) => (
            "delivery_invalid_address",
            "invalid proxy address".to_owned(),
            false,
        ),
        NotifyError::InvalidToken(_) => (
            "delivery_invalid_token",
            "invalid proxy token".to_owned(),
            false,
        ),
        NotifyError::Protocol(msg) => ("delivery_protocol", msg.clone(), false),
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Delivery {
    Send,
    Defer,
    Block,
}

fn delivery(list: &Revocations, key: Option<&str>, now: i64) -> Delivery {
    if !list.fresh(now) {
        Delivery::Defer
    } else if list.allows_notification(key) {
        Delivery::Send
    } else {
        Delivery::Block
    }
}

async fn decision_is_shared(adk: &AdkClient, item_id: &str) -> bool {
    let request_id = item_id.strip_prefix("decision:").unwrap_or(item_id);
    adk.fetch_decision_detail(request_id, None).await.is_ok()
}

#[allow(clippy::too_many_arguments)]
async fn poll_and_push_once(
    adk: &AdkClient,
    catalog: &AgentCatalog,
    phone_addr: &str,
    explicit_token: Option<&str>,
    now: i64,
    tracker: &mut NotifyTracker,
    hub: &TaskEventHub,
    answers: &RoutineAnswers,
    permission: impl Fn() -> Delivery,
) -> usize {
    let bound_key = tracker.bound_key.clone();
    tracker.remove_acked(hub, bound_key.as_deref());
    let allowed = catalog.known_ids();
    let catchup = match project_catchup(adk, answers, &allowed, now).await {
        Ok(catchup) => catchup,
        Err(failure) => {
            tracker.note_failure("catchup_failed", failure.1);
            return push_deferred(phone_addr, explicit_token, tracker, hub, permission).await;
        }
    };
    let mut partial_sources: Vec<&str> = catchup
        .partial_errors
        .iter()
        .map(|e| e.source.as_str())
        .filter(|s| {
            matches!(
                *s,
                "owner_session"
                    | "decisions_open"
                    | "decisions_selecting"
                    | "routines_yesterday"
                    | "routines_today"
            )
        })
        .collect();
    partial_sources.sort_unstable();
    partial_sources.dedup();
    let decisions_complete = !partial_sources.iter().any(|s| {
        matches!(
            *s,
            "owner_session" | "decisions_open" | "decisions_selecting"
        )
    });
    let routines_complete = !partial_sources
        .iter()
        .any(|s| *s == "routines_yesterday" || *s == "routines_today");

    let pending = tracker.collect_pending_with_health(
        &catchup.items,
        decisions_complete,
        routines_complete,
        |agent_id| catalog.get(agent_id).map(|info| info.display_name()),
    );
    for mut item in pending {
        if hub.is_acked_for(tracker.bound_key.as_deref(), &item.id) {
            tracker.mark_seen(&item.id);
            continue;
        }
        if catchup.owner_session_ready
            && item.kind == NotifyKind::Decision
            && item.channel_id.is_empty()
            && !decision_is_shared(adk, &item.id).await
        {
            item.body.clear();
            item.options.clear();
        }
        let agent_name = catalog.get(&item.agent_id).map(|info| info.display_name());
        let notification_body = if item.kind == NotifyKind::Decision && !item.body.is_empty() {
            catchup
                .items
                .iter()
                .find(|source| source.id == item.id)
                .map(decision_body)
        } else {
            None
        };
        let fallback = notification_body
            .as_deref()
            .filter(|body| item.options.is_empty() && !body.is_empty());
        let _ = hub.publish_notifier_item(&item, agent_name, fallback);
        if let Some(body) = notification_body {
            item.body = body;
        }
        if !tracker.deferred.iter().any(|p| p.id == item.id) {
            tracker.deferred.push(item);
            tracker.dirty = true;
        }
    }
    let pushed = push_deferred(phone_addr, explicit_token, tracker, hub, permission).await;
    if !partial_sources.is_empty() {
        let kind = format!("partial_catchup:{}", partial_sources.join(","));
        tracker.note_failure(&kind, "upstream source error");
    }
    pushed
}

async fn push_deferred(
    phone_addr: &str,
    explicit_token: Option<&str>,
    tracker: &mut NotifyTracker,
    hub: &TaskEventHub,
    permission: impl Fn() -> Delivery,
) -> usize {
    let device_key = tracker.bound_key.clone();
    tracker.remove_acked(hub, device_key.as_deref());
    if tracker.deferred.is_empty() {
        tracker.note_recovered();
        return 0;
    }
    if hub.has_in_call_subscriber_for(device_key.as_deref()) {
        return 0;
    }
    match permission() {
        Delivery::Defer => return 0,
        Delivery::Block => {
            tracker.discard_deferred();
            return 0;
        }
        Delivery::Send => {}
    }
    let token = match explicit_token.filter(|t| !t.is_empty()) {
        Some(t) => t.to_owned(),
        None => match load_proxy_token(phone_addr).await {
            Ok(t) => t,
            Err(_) => {
                tracker.note_failure("token_load_failed", "keychain lookup failed");
                return 0;
            }
        },
    };
    let mut pushed = 0;
    let mut tick_failure: Option<(String, String)> = None;
    let mut pending = std::mem::take(&mut tracker.deferred).into_iter();
    while let Some(payload) = pending.next() {
        let decision = permission();
        if decision != Delivery::Send {
            tracker.deferred.push(payload);
            tracker.deferred.extend(pending);
            if decision == Delivery::Block {
                tracker.discard_deferred();
            }
            return pushed;
        }
        match send_proxy_notification(phone_addr, &token, &payload).await {
            Ok(resp) if resp.ok => {
                tracker.mark_seen(&payload.id);
                if resp.delivered {
                    pushed += 1;
                }
            }
            Ok(resp) => {
                let detail = resp.error.unwrap_or_else(|| "unknown".to_owned());
                if matches!(
                    detail.as_str(),
                    "temporary"
                        | "notify_unavailable"
                        | "notification_timeout"
                        | "notification_delivery_failed"
                ) {
                    tracker.deferred.push(payload);
                } else {
                    tracker.mark_seen(&payload.id);
                }
                tick_failure = Some(("delivery_rejected".to_owned(), detail));
            }
            Err(err) => {
                let (kind, detail, retry) = classify_notify_error(&err);
                tick_failure = Some((kind.to_owned(), detail));
                if retry {
                    tracker.deferred.push(payload);
                    break;
                }
                tracker.mark_seen(&payload.id);
            }
        }
    }
    tracker.deferred.extend(pending);
    if let Some((kind, detail)) = tick_failure {
        tracker.note_failure(&kind, &detail);
    } else {
        tracker.note_recovered();
    }
    pushed
}

pub(crate) fn spawn_notifier(
    config: Arc<BridgeConfig>,
    catalog: Arc<AgentCatalog>,
    clock: Clock,
    mut lists: watch::Receiver<Revocations>,
    hub: Arc<TaskEventHub>,
    answers: Arc<RoutineAnswers>,
    mut stop: broadcast::Receiver<()>,
) -> Option<JoinHandle<()>> {
    let phone_addr = config
        .notify_phone_addr
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    let explicit_token = config
        .notify_phone_token
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let poll_secs = config.notify_poll_secs.max(1);
    let adk = AdkClient::from_config(&config);
    Some(tokio::spawn(async move {
        let path = config.state_dir.join("notifier-seen.json");
        let mut tracker = match NotifyTracker::load(&path) {
            Ok(tracker) => tracker,
            Err(err) => {
                let backup = path.with_extension("json.corrupt");
                let _ = std::fs::rename(&path, &backup);
                eprintln!(
                    "mobile-call-bridge notifier: reset corrupt watermark (moved aside): {err}"
                );
                NotifyTracker::new(DEFAULT_MAX_SEEN_IDS)
            }
        };
        tracker.bind(&phone_addr, config.notify_phone_thumbprint.as_deref());
        let key = tracker.bound_key.clone();
        let latest = lists.clone();
        let permission = || delivery(&latest.borrow(), key.as_deref(), clock());
        let mut hub_state = hub.subscribe_state();
        let mut interval = tokio::time::interval(Duration::from_secs(poll_secs));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                biased;
                _ = stop.recv() => break,
                changed = lists.changed() => {
                    if changed.is_err() { break; }
                    if tracker.deferred.is_empty() { continue; }
                    push_deferred(&phone_addr, explicit_token.as_deref(), &mut tracker, &hub, permission).await;
                }
                changed = hub_state.changed() => {
                    if changed.is_err() { break; }
                    tracker.remove_acked(&hub, key.as_deref());
                    if !tracker.deferred.is_empty() {
                        push_deferred(&phone_addr, explicit_token.as_deref(), &mut tracker, &hub, permission).await;
                    }
                }
                _ = interval.tick() => {
                    let _ = poll_and_push_once(
                        &adk,
                        &catalog,
                        &phone_addr,
                        explicit_token.as_deref(),
                        (clock)(),
                        &mut tracker,
                        &hub,
                        &answers,
                        permission,
                    )
                    .await;
                }
            }
            if let Err(err) = tracker.save(&path) {
                tracker.note_failure("save_watermark_failed", &err);
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::config::fixtures::{test_catalog, test_config};
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;

    fn sample_item(
        id: &str,
        kind: &str,
        agent_id: &str,
        title: &str,
        summary: &str,
    ) -> CatchUpItem {
        CatchUpItem {
            id: id.to_owned(),
            kind: kind.to_owned(),
            agent_id: agent_id.to_owned(),
            title: title.to_owned(),
            summary: summary.to_owned(),
            created_at: "2026-12-31T05:00:00Z".to_owned(),
            evidence: Vec::new(),
            options: Vec::new(),
            multiple: false,
            decision_request_id: None,
            latest_agent_reply: None,
            thread_id: Some("111222333444555666".to_owned()),
        }
    }

    #[test]
    fn tracker_seeds_baseline_and_dedups_across_polls() {
        let mut tracker = NotifyTracker::new(4);
        let initial = vec![
            sample_item(
                "decision:old-1",
                "needs_reply",
                "alpha",
                "Old decision",
                "Context",
            ),
            sample_item(
                "routine:old-r1",
                "completed",
                "alpha",
                "Old routine",
                "Done",
            ),
        ];
        let first = tracker.collect_pending(&initial, |_| Some("Alpha Assistant"));
        assert!(first.is_empty());
        assert!(tracker.is_seeded());
        assert!(tracker.contains("decision:old-1"));
        assert!(tracker.contains("routine:old-r1"));

        let second_items = vec![
            sample_item(
                "decision:old-1",
                "needs_reply",
                "alpha",
                "Old decision",
                "Context",
            ),
            sample_item(
                "decision:new-2",
                "needs_reply",
                "alpha",
                "Approve deploy",
                "Ready?",
            ),
            sample_item(
                "decision:closed-3",
                "completed",
                "alpha",
                "Closed decision",
                "Ignored",
            ),
            sample_item(
                "routine:new-r2",
                "completed",
                "alpha",
                "Nightly test",
                "Passed",
            ),
            sample_item("routine:new-r3", "failed", "alpha", "Release job", "Exit 1"),
            sample_item(
                "routine:skip-r4",
                "skipped",
                "alpha",
                "Skipped job",
                "Skipped",
            ),
        ];
        let pending = tracker.collect_pending(&second_items, |_| Some("Alpha Assistant"));
        assert_eq!(pending.len(), 3);
        assert_eq!(pending[0].id, "decision:new-2");
        assert_eq!(pending[0].kind, NotifyKind::Decision);
        assert_eq!(pending[0].title, "Alpha Assistant: Approve deploy");
        assert_eq!(pending[0].channel_id, "111222333444555666");
        assert_eq!(pending[1].id, "routine:new-r2");
        assert_eq!(pending[1].kind, NotifyKind::Completed);
        assert_eq!(pending[2].id, "routine:new-r3");
        assert_eq!(pending[2].kind, NotifyKind::Failed);

        tracker.mark_seen("decision:new-2");
        tracker.mark_seen("routine:new-r2");
        let third = tracker.collect_pending(&second_items, |_| Some("Alpha Assistant"));
        assert_eq!(third.len(), 1);
        assert_eq!(third[0].id, "routine:new-r3");
    }

    #[test]
    fn restart_notifies_offline_items_even_after_an_empty_first_poll() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("notifier-seen.json");
        let mut first = NotifyTracker::load(&path).unwrap();
        assert!(first.collect_pending(&[], |_| None).is_empty());
        first.save(&path).unwrap();
        let mut second = NotifyTracker::load(&path).unwrap();
        assert!(second.is_seeded());
        second.mark_seen("decision:old");
        second.save(&path).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let items = [
            sample_item("decision:old", "needs_reply", "alpha", "", ""),
            sample_item("decision:new", "needs_reply", "alpha", "", ""),
            sample_item("routine:new", "completed", "alpha", "", ""),
        ];
        let mut restarted = NotifyTracker::load(&path).unwrap();
        let pending = restarted.collect_pending(&items, |_| None);
        assert_eq!(
            pending.iter().map(|p| p.id.as_str()).collect::<Vec<_>>(),
            ["decision:new", "routine:new"]
        );
        for payload in pending {
            restarted.mark_seen(&payload.id);
        }
        restarted.save(&path).unwrap();
        assert!(
            NotifyTracker::load(&path)
                .unwrap()
                .collect_pending(&items, |_| None)
                .is_empty()
        );
    }

    #[test]
    fn tracker_evicts_oldest_when_capacity_exceeded() {
        let mut tracker = NotifyTracker::new(2);
        tracker.mark_seen("a");
        tracker.mark_seen("b");
        assert!(tracker.contains("a"));
        assert!(tracker.contains("b"));
        tracker.mark_seen("c");
        assert!(!tracker.contains("a"));
        assert!(tracker.contains("b"));
        assert!(tracker.contains("c"));
    }

    #[test]
    fn payload_preserves_long_title_and_body_without_truncation() {
        let long_title = "T".repeat(250);
        let long_body = "가".repeat(600);
        let item = sample_item(
            "decision:long-1",
            "needs_reply",
            "alpha",
            &long_title,
            &long_body,
        );
        let payload = catchup_item_to_notify_payload(&item, Some("Alpha Assistant")).unwrap();
        assert_eq!(payload.title, format!("Alpha Assistant: {long_title}"));
        assert_eq!(payload.body, long_body);
    }

    #[test]
    fn partial_fetch_failure_seeds_sources_independently() {
        let mut tracker = NotifyTracker::default();
        let poll0_items = vec![sample_item(
            "decision:old-1",
            "needs_reply",
            "alpha",
            "Old decision",
            "Existing",
        )];
        let p0 = tracker
            .collect_pending_with_health(&poll0_items, true, false, |_| Some("Alpha Assistant"));
        assert!(p0.is_empty());
        assert!(tracker.is_decisions_seeded());
        assert!(!tracker.is_routines_seeded());
        assert!(!tracker.is_seeded());

        let poll1_items = vec![
            sample_item(
                "decision:old-1",
                "needs_reply",
                "alpha",
                "Old decision",
                "Existing",
            ),
            sample_item(
                "decision:new-2",
                "needs_reply",
                "alpha",
                "New decision",
                "Approve",
            ),
            sample_item(
                "routine:old-r1",
                "completed",
                "alpha",
                "Old routine 1",
                "Done",
            ),
            sample_item("routine:old-r2", "failed", "alpha", "Old routine 2", "Err"),
        ];
        let p1 = tracker
            .collect_pending_with_health(&poll1_items, true, true, |_| Some("Alpha Assistant"));
        assert_eq!(p1.len(), 1);
        assert_eq!(p1[0].id, "decision:new-2");
        assert!(tracker.is_seeded());
        assert!(tracker.contains("routine:old-r1"));
        assert!(tracker.contains("routine:old-r2"));
        tracker.mark_seen("decision:new-2");

        let poll2_items = vec![
            sample_item(
                "decision:old-1",
                "needs_reply",
                "alpha",
                "Old decision",
                "Existing",
            ),
            sample_item(
                "decision:new-2",
                "needs_reply",
                "alpha",
                "New decision",
                "Approve",
            ),
            sample_item(
                "routine:old-r1",
                "completed",
                "alpha",
                "Old routine 1",
                "Done",
            ),
            sample_item("routine:old-r2", "failed", "alpha", "Old routine 2", "Err"),
            sample_item(
                "routine:new-r3",
                "failed",
                "alpha",
                "Fresh failure",
                "Exit 2",
            ),
        ];
        let p2 = tracker
            .collect_pending_with_health(&poll2_items, true, true, |_| Some("Alpha Assistant"));
        assert_eq!(p2.len(), 1);
        assert_eq!(p2[0].id, "routine:new-r3");
        assert_eq!(p2[0].kind, NotifyKind::Failed);
    }

    #[tokio::test]
    async fn running_routine_is_skipped_and_notifies_when_later_failed() {
        let base_now = 1_767_160_000;
        let today_param = format!("date={}", crate::bridge::catchup::kst_date_string(base_now));
        let adk_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let adk_addr = adk_listener.local_addr().unwrap();
        let adk_server = tokio::spawn(async move {
            for round in 0..3 {
                for _ in 0..5 {
                    let (stream, _) = adk_listener.accept().await.unwrap();
                    let (read_half, mut write_half) = stream.into_split();
                    let mut br = BufReader::new(read_half);
                    let mut req_line = String::new();
                    br.read_line(&mut req_line).await.unwrap();
                    loop {
                        let mut hdr = String::new();
                        let n = br.read_line(&mut hdr).await.unwrap();
                        if n == 0 || hdr == "\r\n" || hdr == "\n" {
                            break;
                        }
                    }
                    let body = if req_line.contains("/decisions") {
                        r#"{"decisions":[]}"#
                    } else if req_line.contains(&today_param) {
                        match round {
                            0 => {
                                r#"{"runs":[{"id":"run-old","agent_id":"alpha","name":"Old job","status":"succeeded","started_at":"2026-12-31T01:00:00Z"},{"id":"run-start","agent_id":"alpha","name":"Long job","status":"running","started_at":"2026-12-31T02:00:00Z"}]}"#
                            }
                            1 => {
                                r#"{"runs":[{"id":"run-old","agent_id":"alpha","name":"Old job","status":"succeeded","started_at":"2026-12-31T01:00:00Z"},{"id":"run-start","agent_id":"alpha","name":"Long job","status":"running","started_at":"2026-12-31T02:00:00Z"},{"id":"run-mid","agent_id":"alpha","name":"Mid job","status":"running","started_at":"2026-12-31T02:05:00Z"}]}"#
                            }
                            _ => {
                                r#"{"runs":[{"id":"run-old","agent_id":"alpha","name":"Old job","status":"succeeded","started_at":"2026-12-31T01:00:00Z"},{"id":"run-start","agent_id":"alpha","name":"Long job","status":"failed","error":"exit 1","started_at":"2026-12-31T02:00:00Z"},{"id":"run-mid","agent_id":"alpha","name":"Mid job","status":"failed","error":"timeout","started_at":"2026-12-31T02:05:00Z"}]}"#
                            }
                        }
                    } else {
                        r#"{"runs":[]}"#
                    };
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    write_half.write_all(resp.as_bytes()).await.unwrap();
                    let _ = write_half.shutdown().await;
                }
            }
        });

        let phone_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let phone_addr = phone_listener.local_addr().unwrap().to_string();
        let phone_server = tokio::spawn(async move {
            let mut received = Vec::new();
            for _ in 0..2 {
                let (stream, _) = phone_listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                let mut content_len = 0usize;
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                    if let Some(v) = hdr.strip_prefix("Content-Length:") {
                        content_len = v.trim().parse().unwrap();
                    }
                }
                let mut body = vec![0u8; content_len];
                br.read_exact(&mut body).await.unwrap();
                let payload: ProxyNotifyPayload = serde_json::from_slice(&body).unwrap();
                received.push((payload.id, payload.kind));
                let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":100,\"peak_footprint\":200}\n";
                write_half.write_all(response.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
            received
        });

        let tmp = tempfile::tempdir().unwrap();
        let config = test_config(&tmp, format!("http://{adk_addr}"), phone_addr.clone());
        let adk = AdkClient::from_config(&config);
        let catalog = test_catalog();
        let mut tracker = NotifyTracker::default();
        let hub = TaskEventHub::default();

        let pushed0 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_000,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || Delivery::Send,
        )
        .await;
        assert_eq!(pushed0, 0);
        assert!(tracker.contains("routine:run-old"));
        assert!(!tracker.contains("routine:run-start"));

        let pushed1 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_030,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || Delivery::Send,
        )
        .await;
        assert_eq!(pushed1, 0);
        assert!(!tracker.contains("routine:run-start"));
        assert!(!tracker.contains("routine:run-mid"));

        let pushed2 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_060,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || Delivery::Send,
        )
        .await;
        assert_eq!(pushed2, 2);
        assert!(tracker.contains("routine:run-start"));
        assert!(tracker.contains("routine:run-mid"));

        adk_server.await.unwrap();
        let received = phone_server.await.unwrap();
        assert_eq!(received.len(), 2);
        assert!(received.contains(&("routine:run-start".to_owned(), NotifyKind::Failed)));
        assert!(received.contains(&("routine:run-mid".to_owned(), NotifyKind::Failed)));
    }

    #[tokio::test]
    async fn delivered_input_is_announced_once_when_the_answer_arrives() {
        use axum::extract::{Query, State};
        use axum::http::StatusCode;
        use axum::routing::{get, post};
        use axum::{Json, Router};
        use serde_json::{Value, json};
        use std::collections::HashMap;
        use std::sync::Mutex;

        let today = crate::bridge::catchup::kst_date_string(1_767_160_000);
        let terminal = Arc::new(Mutex::new(Value::Null));
        let received = Arc::new(Mutex::new(Vec::<Value>::new()));
        let app = Router::new()
            .route(
                "/api/decision-inbox",
                get(|| async { Json(json!({"decisions": [], "next_cursor": null})) }),
            )
            .route(
                "/api/routines/runs/archive",
                get(move |Query(query): Query<HashMap<String, String>>| async move {
                    let run = json!({
                        "id": "run-1", "routine_id": "rt-1", "agent_id": "alpha",
                        "script_ref": "builtin/prompt", "name": "Morning briefing",
                        "status": "succeeded", "action": "agent",
                        "result_json": {
                            "agent_id": "alpha", "provider": "claude", "delivery": "turn_start",
                            "turn_id": "discord:1001:9001", "start_status": "accepted",
                            "reason": "input_enqueued", "completion_evidence": "input_enqueued"
                        },
                        "error": null,
                        "started_at": "2025-12-31T05:46:00Z", "finished_at": "2025-12-31T05:46:01Z",
                        "created_at": "2025-12-31T05:46:00Z", "updated_at": "2025-12-31T05:46:01Z"
                    });
                    let runs = if query["date"] == today { vec![run] } else { vec![] };
                    Json(json!({ "runs": runs }))
                }),
            )
            .route(
                "/api/agents/{id}/input-result",
                get({
                    let terminal = Arc::clone(&terminal);
                    move |Query(query): Query<HashMap<String, String>>| async move {
                        if query["origin_id"] != "routine:rt-1:run:run-1" {
                            return (
                                StatusCode::NOT_FOUND,
                                Json(json!({"ok": false, "error": "origin_not_found"})),
                            );
                        }
                        let terminal = terminal.lock().unwrap().clone();
                        (
                            StatusCode::OK,
                            Json(json!({
                                "ok": true, "contract": "input-result-v1", "agent_id": "alpha",
                                "origin_id": query["origin_id"], "channel_id": "1001",
                                "consumption": "consumed", "execution_id": "discord:1001:9001",
                                "turn_id": "discord:1001:9001", "terminal": terminal
                            })),
                        )
                    }
                }),
            )
            .fallback(
                post(
                    |State(received): State<Arc<Mutex<Vec<Value>>>>, body: String| async move {
                        received
                            .lock()
                            .unwrap()
                            .push(serde_json::from_str(&body).unwrap());
                        Json(json!({
                            "ok": true, "delivered": true,
                            "footprint": 100, "peak_footprint": 200
                        }))
                    },
                ),
            )
            .with_state(Arc::clone(&received));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap().to_string();
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        let tmp = tempfile::tempdir().unwrap();
        let config = test_config(&tmp, format!("http://{address}"), address.clone());
        let adk = AdkClient::from_config(&config);
        let catalog = test_catalog();
        let hub = Arc::new(TaskEventHub::default());
        let (_, mut events, _guard) = hub.subscribe("device", None, false);
        let mut tracker = NotifyTracker {
            decisions_seeded: true,
            routines_seeded: true,
            ..NotifyTracker::default()
        };
        let answers = RoutineAnswers::default();
        let answer = format!("Two meetings today. {}", "가".repeat(5000));
        let missing = json!({
            "outcome": "completed", "status": "partial", "summary": null,
            "final_answer_text": null, "answer_absence_reason": "record_missing"
        });
        let done = json!({
            "outcome": "completed", "status": "success", "summary": answer,
            "final_answer_text": answer, "answer_absence_reason": null
        });
        for (state, expected) in [(Value::Null, 0), (missing, 0), (done.clone(), 1), (done, 0)] {
            *terminal.lock().unwrap() = state;
            let pushed = poll_and_push_once(
                &adk,
                &catalog,
                &address,
                Some("test-token"),
                1_767_160_000,
                &mut tracker,
                &hub,
                &answers,
                || Delivery::Send,
            )
            .await;
            assert_eq!(pushed, expected);
        }
        server.abort();

        let received = received.lock().unwrap();
        assert_eq!(received.len(), 1);
        let body = received[0]["body"].as_str().unwrap();
        assert!(body.starts_with("Two meetings today. 가"), "{body}");
        assert!(body.ends_with('…'));
        assert!(!received[0].to_string().contains("builtin/prompt"));
        let spoken = events.try_recv().unwrap();
        assert_eq!(spoken.event_id, "routine:run-1");
        assert_eq!(spoken.summary, body);
        assert!(events.try_recv().is_err());
    }

    #[tokio::test]
    async fn connection_error_aborts_tick_and_tracks_failure_recovery() {
        let base_now = 1_767_160_000;
        let today_param = format!("date={}", crate::bridge::catchup::kst_date_string(base_now));
        let adk_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let adk_addr = adk_listener.local_addr().unwrap();
        let adk_server = tokio::spawn(async move {
            for round in 0..4 {
                for _ in 0..5 {
                    let (stream, _) = adk_listener.accept().await.unwrap();
                    let (read_half, mut write_half) = stream.into_split();
                    let mut br = BufReader::new(read_half);
                    let mut req_line = String::new();
                    br.read_line(&mut req_line).await.unwrap();
                    loop {
                        let mut hdr = String::new();
                        let n = br.read_line(&mut hdr).await.unwrap();
                        if n == 0 || hdr == "\r\n" || hdr == "\n" {
                            break;
                        }
                    }
                    let body = if req_line.contains("/decisions") {
                        r#"{"decisions":[]}"#
                    } else if req_line.contains(&today_param) && round >= 1 {
                        r#"{"runs":[{"id":"run-1","agent_id":"alpha","name":"Job 1","status":"succeeded","started_at":"2026-12-31T02:00:00Z"},{"id":"run-2","agent_id":"alpha","name":"Job 2","status":"succeeded","started_at":"2026-12-31T02:01:00Z"}]}"#
                    } else {
                        r#"{"runs":[]}"#
                    };
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    write_half.write_all(resp.as_bytes()).await.unwrap();
                    let _ = write_half.shutdown().await;
                }
            }
        });

        let dead_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let dead_addr = dead_listener.local_addr().unwrap().to_string();
        drop(dead_listener);

        let phone_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let phone_addr = phone_listener.local_addr().unwrap().to_string();
        let phone_server = tokio::spawn(async move {
            let mut requests = Vec::new();
            for step in 0..3 {
                let (stream, _) = phone_listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                let mut content_len = 0usize;
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                    if let Some(v) = hdr.strip_prefix("Content-Length:") {
                        content_len = v.trim().parse().unwrap();
                    }
                }
                let mut body = vec![0u8; content_len];
                br.read_exact(&mut body).await.unwrap();
                let payload: ProxyNotifyPayload = serde_json::from_slice(&body).unwrap();
                requests.push(payload.id);
                let response = if step == 0 {
                    "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized\"}\n"
                } else {
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":100,\"peak_footprint\":200}\n"
                };
                write_half.write_all(response.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
            requests
        });

        let tmp = tempfile::tempdir().unwrap();
        let config = test_config(&tmp, format!("http://{adk_addr}"), phone_addr.clone());
        let adk = AdkClient::from_config(&config);
        let catalog = test_catalog();
        let mut tracker = NotifyTracker::default();
        let hub = TaskEventHub::default();

        assert_eq!(
            poll_and_push_once(
                &adk,
                &catalog,
                &phone_addr,
                Some("test-token"),
                1_767_160_000,
                &mut tracker,
                &hub,
                &RoutineAnswers::default(),
                || Delivery::Send,
            )
            .await,
            0
        );
        assert_eq!(tracker.last_failure(), None);

        assert_eq!(
            poll_and_push_once(
                &adk,
                &catalog,
                &dead_addr,
                Some("test-token"),
                1_767_160_030,
                &mut tracker,
                &hub,
                &RoutineAnswers::default(),
                || Delivery::Send,
            )
            .await,
            0
        );
        assert_eq!(tracker.last_failure(), Some("delivery_transport"));

        assert_eq!(
            poll_and_push_once(
                &adk,
                &catalog,
                &phone_addr,
                Some("test-token"),
                1_767_160_060,
                &mut tracker,
                &hub,
                &RoutineAnswers::default(),
                || Delivery::Send,
            )
            .await,
            0
        );
        assert_eq!(tracker.last_failure(), Some("delivery_unauthorized"));

        assert_eq!(
            poll_and_push_once(
                &adk,
                &catalog,
                &phone_addr,
                Some("test-token"),
                1_767_160_090,
                &mut tracker,
                &hub,
                &RoutineAnswers::default(),
                || Delivery::Send,
            )
            .await,
            2
        );
        assert_eq!(tracker.last_failure(), None);

        adk_server.await.unwrap();
        let requests = phone_server.await.unwrap();
        assert_eq!(requests.len(), 3);
    }

    #[tokio::test]
    async fn blocked_notification_targets_never_reach_the_phone() {
        let key = "A".repeat(43);
        for (required, target) in [
            (false, Some(key.as_str())),
            (true, None),
            (true, Some(key.as_str())),
        ] {
            let mut list: Revocations = serde_json::from_value(serde_json::json!({
                "link_required": required, "linked": [],
                "ended": if required { vec![] } else { vec![key.as_str()] }
            }))
            .unwrap();
            list.fetched_at = Some(100);
            let mut tracker = NotifyTracker::default();
            let address = "127.0.0.1:0";
            tracker.bind(address, target);
            tracker.deferred.push(ProxyNotifyPayload {
                id: "test".into(),
                kind: NotifyKind::Completed,
                agent_id: "alpha".into(),
                channel_id: String::new(),
                title: "done".into(),
                body: String::new(),
                options: Vec::new(),
            });
            let hub = TaskEventHub::default();
            let sent = push_deferred(address, Some("test-token"), &mut tracker, &hub, || {
                delivery(&list, target, 100)
            })
            .await;
            assert_eq!(sent, 0);
            assert!(tracker.deferred.is_empty());
            assert!(tracker.contains("test"));
            assert!(tracker.last_failure().is_none());
        }
    }

    #[tokio::test]
    async fn permanent_notification_failures_are_seen_after_restart() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap().to_string();
        let router = axum::Router::new().fallback(|| async {
            (
                axum::http::StatusCode::BAD_REQUEST,
                axum::Json(serde_json::json!({"ok":false,"error":"invalid_notify_payload"})),
            )
        });
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let mut tracker = NotifyTracker::default();
        let mut payload = catchup_item_to_notify_payload(
            &sample_item("routine:big", "completed", "alpha", "Done", "ok"),
            None,
        )
        .unwrap();
        payload.body = "x".repeat(crate::control::keychain::MAX_NOTIFY_BODY_BYTES);
        tracker.deferred.push(payload.clone());
        payload.id = "routine:rejected".into();
        payload.body = "ok".into();
        tracker.deferred.push(payload);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("queue.json");
        let hub = TaskEventHub::default();
        let sent = push_deferred(&address, Some("test-token"), &mut tracker, &hub, || {
            Delivery::Send
        })
        .await;
        server.abort();
        assert_eq!(sent, 0);
        assert_eq!(tracker.last_failure(), Some("delivery_rejected"));
        tracker.save(&path).unwrap();
        let restored = NotifyTracker::load(&path).unwrap();
        assert!(restored.deferred.is_empty());
        assert!(restored.contains("routine:big"));
        assert!(restored.contains("routine:rejected"));
    }

    #[tokio::test]
    async fn deferred_notification_survives_restart_and_retries_delivery_after_reconciliation() {
        let adk_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let adk_addr = adk_listener.local_addr().unwrap();
        let adk_server = tokio::spawn(async move {
            for round in 0..3 {
                for _ in 0..5 {
                    let (stream, _) = adk_listener.accept().await.unwrap();
                    let (read_half, mut write_half) = stream.into_split();
                    let mut br = BufReader::new(read_half);
                    let mut req_line = String::new();
                    br.read_line(&mut req_line).await.unwrap();
                    loop {
                        let mut hdr = String::new();
                        let n = br.read_line(&mut hdr).await.unwrap();
                        if n == 0 || hdr == "\r\n" || hdr == "\n" {
                            break;
                        }
                    }
                    let body = if req_line.contains("status=open") {
                        if round != 1 {
                            r#"{"decisions":[{"request_id":"req-0","agent_id":"alpha","title":"Old","context":"old","lifecycle":"open","selectable":true,"created_at":"2026-12-31T01:00:00Z"}]}"#
                        } else {
                            r#"{"decisions":[{"request_id":"req-0","agent_id":"alpha","title":"Old","context":"old","lifecycle":"open","selectable":true,"created_at":"2026-12-31T01:00:00Z"},{"request_id":"req-1","agent_id":"alpha","title":"Ship to staging","context":"Ready to ship","lifecycle":"open","selectable":true,"created_at":"2026-12-31T02:00:00Z","discord":{"thread_id":"999"}}]}"#
                        }
                    } else if req_line.contains("/decisions") {
                        r#"{"decisions":[]}"#
                    } else if req_line.contains("/transcripts") {
                        r#"{"transcripts":[]}"#
                    } else {
                        r#"{"runs":[]}"#
                    };
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    write_half.write_all(resp.as_bytes()).await.unwrap();
                    let _ = write_half.shutdown().await;
                }
                let (stream, _) = adk_listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                }
                let body = r#"{"transcripts":[]}"#;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                write_half.write_all(resp.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
        });

        let phone_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let phone_addr = phone_listener.local_addr().unwrap().to_string();
        let phone_server = tokio::spawn(async move {
            let responses = [
                "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":false,\"error\":\"temporary\"}\n",
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":100,\"peak_footprint\":200}\n",
            ];
            let mut ids = Vec::new();
            for response in responses {
                let (stream, _) = phone_listener.accept().await.unwrap();
                let (read_half, mut write_half) = stream.into_split();
                let mut br = BufReader::new(read_half);
                let mut req_line = String::new();
                br.read_line(&mut req_line).await.unwrap();
                let mut content_len = 0usize;
                loop {
                    let mut hdr = String::new();
                    let n = br.read_line(&mut hdr).await.unwrap();
                    if n == 0 || hdr == "\r\n" || hdr == "\n" {
                        break;
                    }
                    if let Some(v) = hdr.strip_prefix("Content-Length:") {
                        content_len = v.trim().parse().unwrap();
                    }
                }
                let mut body = vec![0u8; content_len];
                br.read_exact(&mut body).await.unwrap();
                let payload: ProxyNotifyPayload = serde_json::from_slice(&body).unwrap();
                ids.push(payload.id);
                write_half.write_all(response.as_bytes()).await.unwrap();
                let _ = write_half.shutdown().await;
            }
            ids
        });

        let tmp = tempfile::tempdir().unwrap();
        let config = test_config(&tmp, format!("http://{adk_addr}"), phone_addr.clone());
        let adk = AdkClient::from_config(&config);
        let catalog = test_catalog();
        let mut tracker = NotifyTracker::default();
        let hub = TaskEventHub::default();

        let pushed0 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_000,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || Delivery::Send,
        )
        .await;
        assert_eq!(pushed0, 0);
        assert!(tracker.contains("decision:req-0"));

        let key = "A".repeat(43);
        let mut list: Revocations = serde_json::from_value(serde_json::json!({
            "link_required":true, "linked":[key], "ended":[]
        }))
        .unwrap();
        let now = 1_767_160_030;
        list.fetched_at = Some(now - 46);
        tracker.bind(&phone_addr, Some(&key));
        let pushed1 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_030,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || delivery(&list, Some(&key), now),
        )
        .await;
        assert_eq!(pushed1, 0);
        assert!(!tracker.contains("decision:req-1"));
        assert_eq!(tracker.deferred.len(), 1);
        let path = tmp.path().join("queue.json");
        tracker.save(&path).unwrap();
        let mut tracker = NotifyTracker::load(&path).unwrap();
        tracker.bind(&phone_addr, None);
        assert_eq!(tracker.bound_key.as_deref(), Some(key.as_str()));
        list.fetched_at = Some(now);
        assert_eq!(delivery(&list, None, now), Delivery::Block);
        assert_eq!(delivery(&list, Some(&key), now + 45), Delivery::Send);
        let failed = push_deferred(&phone_addr, Some("test-token"), &mut tracker, &hub, || {
            delivery(&list, Some(&key), now)
        })
        .await;
        assert_eq!(failed, 0);
        assert_eq!(tracker.last_failure(), Some("delivery_rejected"));

        let pushed2 = poll_and_push_once(
            &adk,
            &catalog,
            &phone_addr,
            Some("test-token"),
            1_767_160_060,
            &mut tracker,
            &hub,
            &RoutineAnswers::default(),
            || delivery(&list, Some(&key), now + 30),
        )
        .await;
        assert_eq!(pushed2, 1);
        assert!(tracker.deferred.is_empty());
        list.block(&key);
        assert_eq!(delivery(&list, Some(&key), now), Delivery::Block);
        assert!(tracker.contains("decision:req-1"));
        assert_eq!(tracker.last_failure(), None);

        adk_server.await.unwrap();
        let received_ids = phone_server.await.unwrap();
        assert_eq!(received_ids, vec!["decision:req-1", "decision:req-1"]);
    }

    #[tokio::test]
    async fn direct_message_decisions_are_pushed_with_only_their_title() {
        use axum::extract::{Path as AxPath, State};
        use axum::http::{HeaderMap, StatusCode};
        use axum::routing::{get, post};
        use axum::{Json, Router};
        use serde_json::{Value, json};
        use std::sync::Mutex;
        use std::sync::atomic::{AtomicBool, Ordering};

        fn owner(headers: &HeaderMap) -> bool {
            headers
                .get("cookie")
                .is_some_and(|cookie| cookie == "adk_user_session=owner-cookie")
        }

        let asked = Arc::new(AtomicBool::new(false));
        let adk_router = Router::new()
            .route(
                "/api/user-session",
                get(|headers: HeaderMap| async move {
                    Json(json!({"authenticated": owner(&headers), "user": {"role": "owner"}}))
                }),
            )
            .route(
                "/api/decision-inbox",
                get(
                    |State(asked): State<Arc<AtomicBool>>, headers: HeaderMap| async move {
                        let decision = |id: &str, thread: Value| {
                            json!({
                                "request_id": id, "agent_id": "alpha", "title": format!("Title {id}"),
                                "context": format!("Description {id}"), "lifecycle": "open",
                                "selectable": true, "created_at": "2026-12-31T02:00:00Z",
                                "multiple": id == "multiple",
                                "options": (1..=match id { "five" => 5, "posting" => 4, _ => 2 })
                                    .map(|n| json!({
                                        "ordinal": n, "label": format!("Label {id} {n}"),
                                        "detail": format!("Detail {id}")
                                    }))
                                    .collect::<Vec<_>>(),
                                "discord": {"thread_id": thread}
                            })
                        };
                        let mut decisions = Vec::new();
                        if asked.load(Ordering::SeqCst) {
                            decisions.push(decision("posted", json!("999")));
                            decisions.push(decision("posting", Value::Null));
                            decisions.push(decision("five", json!("999")));
                            decisions.push(decision("multiple", json!("999")));
                            if owner(&headers) {
                                decisions.push(decision("direct", Value::Null));
                                decisions.push(decision("unclear", Value::Null));
                            }
                        }
                        Json(json!({"decisions": decisions, "next_cursor": null}))
                    },
                ),
            )
            .route(
                "/api/decision-inbox/{id}",
                get(|AxPath(id): AxPath<String>, headers: HeaderMap| async move {
                    let status = match id.as_str() {
                        "direct" if !owner(&headers) => StatusCode::NOT_FOUND,
                        "unclear" => StatusCode::SERVICE_UNAVAILABLE,
                        _ => StatusCode::OK,
                    };
                    (status, Json(json!({"decision": {"request_id": id}})))
                }),
            )
            .fallback(|| async { Json(json!({"runs": [], "transcripts": []})) })
            .with_state(Arc::clone(&asked));
        let adk_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let adk_addr = adk_listener.local_addr().unwrap();
        let adk_server =
            tokio::spawn(async move { axum::serve(adk_listener, adk_router).await.unwrap() });

        let pushed = Arc::new(Mutex::new(Vec::<Value>::new()));
        let phone_router = Router::new()
            .route(
                "/proxy/notify",
                post(
                    |State(pushed): State<Arc<Mutex<Vec<Value>>>>, Json(body): Json<Value>| async move {
                        pushed.lock().unwrap().push(body);
                        Json(json!({"ok": true, "delivered": true, "footprint": 1, "peak_footprint": 1}))
                    },
                ),
            )
            .with_state(Arc::clone(&pushed));
        let phone_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let phone_addr = phone_listener.local_addr().unwrap().to_string();
        let phone_server =
            tokio::spawn(async move { axum::serve(phone_listener, phone_router).await.unwrap() });

        let tmp = tempfile::tempdir().unwrap();
        let config = test_config(&tmp, format!("http://{adk_addr}"), phone_addr.clone());
        std::fs::write(config.owner_session_file.as_ref().unwrap(), "owner-cookie").unwrap();
        let adk = AdkClient::from_config(&config);
        let catalog = test_catalog();
        let mut tracker = NotifyTracker::default();
        let hub = Arc::new(TaskEventHub::default());
        let answers = RoutineAnswers::default();
        let poll = async |tracker: &mut NotifyTracker, delivery: fn() -> Delivery| {
            poll_and_push_once(
                &adk,
                &catalog,
                &phone_addr,
                Some("test-token"),
                1_767_160_000,
                tracker,
                &hub,
                &answers,
                delivery,
            )
            .await
        };

        assert_eq!(poll(&mut tracker, || Delivery::Send).await, 0);
        asked.store(true, Ordering::SeqCst);
        assert_eq!(poll(&mut tracker, || Delivery::Defer).await, 0);
        assert_eq!(tracker.deferred.len(), 6);
        let path = tmp.path().join("queue.json");
        tracker.save(&path).unwrap();
        let kept = std::fs::read_to_string(&path).unwrap();
        assert_eq!(poll(&mut tracker, || Delivery::Send).await, 6);
        adk_server.abort();
        phone_server.abort();
        let (events, _rx, _guard) = hub.subscribe("phone", Some(0), false);
        let spoken = |id: &str| {
            let event = events
                .iter()
                .find(|event| event.event_id == format!("decision:{id}"));
            serde_json::to_value(event.unwrap()).unwrap()
        };

        let pushed = pushed.lock().unwrap();
        let sent = |id: &str| {
            let id = format!("decision:{id}");
            pushed
                .iter()
                .find(|body| body["id"] == id.as_str())
                .unwrap()
        };
        for id in ["posted", "posting"] {
            let count = if id == "posting" { 4 } else { 2 };
            let labels: Vec<_> = (1..=count).map(|n| format!("Label {id} {n}")).collect();
            let options = json!(
                labels
                    .iter()
                    .enumerate()
                    .map(|(n, label)| { json!({"ordinal": n + 1, "label": label}) })
                    .collect::<Vec<_>>()
            );
            assert_eq!(sent(id)["body"], labels.join("\n"));
            assert_eq!(sent(id)["options"], options);
            assert_eq!(spoken(id)["summary"], format!("Description {id}"));
            assert_eq!(spoken(id)["options"], options);
            assert!(kept.contains(&format!("Label {id} 1")));
        }
        for (id, last) in [("five", 5), ("multiple", 2)] {
            assert!(sent(id).get("options").is_none());
            assert!(spoken(id).get("options").is_none());
            let body = sent(id)["body"].as_str().unwrap();
            assert_eq!(spoken(id)["notification_body"], body);
            assert!(body.ends_with(&format!("\nLabel {id} {last}")), "{body}");
        }
        assert!(!kept.contains("Description") && !kept.contains("Detail"));
        for id in ["direct", "unclear"] {
            let title = sent(id)["title"].as_str().unwrap();
            assert!(title.ends_with(&format!("Title {id}")), "{title}");
            assert_eq!(sent(id)["body"], "");
            assert!(spoken(id).get("notification_body").is_none());
            assert!(sent(id).get("options").is_none());
            assert_eq!(spoken(id)["summary"], "");
            assert!(spoken(id).get("options").is_none());
            assert!(!kept.contains(&format!("Label {id}")));
            assert!(!kept.contains(&format!("Description {id}")));
            let sent = sent(id).to_string();
            assert!(
                !sent.contains("Label") && !sent.contains("Detail"),
                "{sent}"
            );
        }
    }

    #[tokio::test]
    async fn in_call_defers_push_and_flushes_only_unacked_on_call_end() {
        let phone_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let phone_addr = phone_listener.local_addr().unwrap().to_string();
        let phone_server = tokio::spawn(async move {
            let (stream, _) = phone_listener.accept().await.unwrap();
            let (read_half, mut write_half) = stream.into_split();
            let mut br = BufReader::new(read_half);
            let mut req_line = String::new();
            br.read_line(&mut req_line).await.unwrap();
            let mut content_len = 0usize;
            loop {
                let mut hdr = String::new();
                let n = br.read_line(&mut hdr).await.unwrap();
                if n == 0 || hdr == "\r\n" || hdr == "\n" {
                    break;
                }
                if let Some(v) = hdr.strip_prefix("Content-Length:") {
                    content_len = v.trim().parse().unwrap();
                }
            }
            let mut body = vec![0u8; content_len];
            br.read_exact(&mut body).await.unwrap();
            let payload: ProxyNotifyPayload = serde_json::from_slice(&body).unwrap();
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"ok\":true,\"delivered\":true,\"footprint\":100,\"peak_footprint\":200}\n";
            write_half.write_all(resp.as_bytes()).await.unwrap();
            let _ = write_half.shutdown().await;
            payload.id
        });

        let hub = Arc::new(TaskEventHub::default());
        let dev_key = "B".repeat(43);
        let (_replay, _rx, in_call_guard) = hub.subscribe(&dev_key, None, true);
        let mut tracker = NotifyTracker::default();
        tracker.bind(&phone_addr, Some(&dev_key));
        let spoken = catchup_item_to_notify_payload(
            &sample_item("routine:spoken-1", "completed", "alpha", "Build", "Done"),
            Some("Alpha"),
        )
        .unwrap();
        let unspoken = catchup_item_to_notify_payload(
            &sample_item("routine:unspoken-2", "failed", "alpha", "Deploy", "Timeout"),
            Some("Alpha"),
        )
        .unwrap();
        tracker.deferred.push(spoken.clone());
        tracker.deferred.push(unspoken.clone());

        assert_eq!(
            push_deferred(&phone_addr, Some("test-token"), &mut tracker, &hub, || {
                Delivery::Send
            })
            .await,
            0
        );
        assert_eq!(tracker.deferred.len(), 2);

        hub.ack(&dev_key, &spoken.id);
        drop(in_call_guard);

        let sent = push_deferred(&phone_addr, Some("test-token"), &mut tracker, &hub, || {
            Delivery::Send
        })
        .await;
        assert_eq!(sent, 1);
        assert!(tracker.contains("routine:spoken-1"));
        assert!(tracker.contains("routine:unspoken-2"));
        assert!(tracker.deferred.is_empty());
        let delivered_id = phone_server.await.unwrap();
        assert_eq!(delivered_id, "routine:unspoken-2");
    }
}
