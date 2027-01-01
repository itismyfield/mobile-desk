use crate::bridge::adk::AdkClient;
use crate::bridge::catchup::project_agent_messages;
use crate::bridge::reply::Failure;
use crate::bridge::runner::{CallSession, data_block};
use futures::future::join_all;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch};
use uuid::Uuid;

const RECENT_CHAT_TURNS: usize = 20;
const RECENT_CHAT_CHARS: usize = 6000;
const RECENT_CHAT_MESSAGE_CHARS: usize = 800;
const RECENT_CHAT_UNREAD: &str = "[The recent chat could not be read. If the owner refers to it, say that you could not read it.]";

const FAST_POLL: Duration = Duration::from_secs(1);
const SLOW_POLL: Duration = Duration::from_secs(3);
const SETTLE_TIME: Duration = Duration::from_secs(30);
const STOP_CONFIRM_TIME: Duration = Duration::from_secs(10);
const DELIVERY_ATTEMPTS: u32 = 3;

const HANDOFF_HEADER: &str = "[통화에서 넘긴 일]";
const TALK_HEADER: &str = "[통화에서 나눈 말]";
const STOP_REQUEST: &str = "통화에서 넘긴 아래 일은 이제 하지 마세요. 하던 다른 일은 계속하세요.";

const STOPPED: &str = "맡긴 일을 멈췄어요.";
const STOP_ALREADY_DONE: &str = "맡긴 일은 이미 끝났어요. 답은 채팅에 있어요.";
const STOP_PASSED_ON: &str = "맡긴 일은 그만하라고 에이전트에게 전했어요.";
const STOP_UNCONFIRMED: &str = "맡긴 일을 멈췄는지 확인하지 못했어요. 채팅에서 확인해 주세요.";

const WORK_DONE: &str = "맡긴 일이 끝났어요. 답은 채팅에 있어요.";
const WORK_NOT_DONE: &str = "맡긴 일을 끝내지 못했어요. 채팅에서 확인해 주세요.";
pub(crate) const ACTIONS_UNTOLD: &str = "처리 결과를 전하지 못했어요. 다시 물어봐 주세요.";

pub(crate) enum Order {
    Work { task: String, talk: Vec<String> },
    Stop,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Report {
    task: String,
    state: &'static str,
    answer: Option<String>,
    turn: Option<String>,
}

#[derive(Default)]
pub(crate) struct Reports {
    pub(crate) ended: Vec<Report>,
    pub(crate) still_working: Vec<String>,
}

impl Reports {
    pub(crate) fn prompt(&self) -> String {
        let results = self.ended.iter().map(|report| {
            json!({
                "task": report.task,
                "state": report.state,
                "answer": report.answer,
            })
        });
        let working = (!self.still_working.is_empty())
            .then(|| json!({ "still_working": self.still_working }));
        format!(
            "{}\n[This is not the owner speaking. Work that you handed to the agent has ended. Tell the owner the result now in one or two short spoken sentences. Do not read the answer out. If `state` is not `completed`, say what happened. If `still_working` is listed, say that this is not the final result yet. Say more only when the owner asks.]",
            data_block("agent_result_data", results.chain(working))
        )
    }

    pub(crate) fn fallback(&self) -> &'static str {
        if self.ended.is_empty() {
            ACTIONS_UNTOLD
        } else if self.ended.iter().all(|report| report.state == "completed") {
            WORK_DONE
        } else {
            WORK_NOT_DONE
        }
    }
}

fn clip(text: &str, max_chars: usize) -> String {
    let mut chars = text.chars();
    let head: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{head}…")
    } else {
        head
    }
}

fn format_recent_chat(raw: &Value, agent_id: &str) -> String {
    let projected = project_agent_messages(raw, agent_id);
    let mut lines = Vec::new();
    let mut used = 0;
    for message in projected["messages"].as_array().into_iter().flatten().rev() {
        let text = message["text"].as_str().unwrap_or("").trim();
        if text.is_empty() {
            continue;
        }
        let text = clip(text, RECENT_CHAT_MESSAGE_CHARS);
        used += text.chars().count();
        if used > RECENT_CHAT_CHARS {
            break;
        }
        let from = if message["role"] == "user" {
            "owner"
        } else {
            "agent"
        };
        lines.push(json!({ "from": from, "at": message["created_at"], "text": text }));
    }
    if lines.is_empty() {
        return String::new();
    }
    data_block("recent_chat_data", lines.into_iter().rev())
}

pub(crate) async fn recent_chat(
    adk: AdkClient,
    agent_id: String,
    channel: Option<String>,
) -> Option<String> {
    let (_, raw) = adk
        .fetch_agent_transcripts(&agent_id, RECENT_CHAT_TURNS, None, channel.as_deref())
        .await
        .ok()?;
    Some(format_recent_chat(&raw, &agent_id))
}

pub(crate) async fn recent_chat_within(
    mut loading: tokio::task::JoinHandle<Option<String>>,
    limit: Duration,
) -> String {
    match tokio::time::timeout(limit, &mut loading).await {
        Ok(Ok(Some(chat))) => chat,
        _ => {
            loading.abort();
            RECENT_CHAT_UNREAD.to_owned()
        }
    }
}

struct Job {
    origin_id: String,
    channel: Option<String>,
    message_id: Option<String>,
    task: String,
    talk: Option<Vec<String>>,
    sent_at: Instant,
    missing_since: Option<Instant>,
}

enum Progress {
    Waiting,
    Running {
        turn: String,
    },
    Ended {
        turn: Option<String>,
        state: &'static str,
        answer: Option<String>,
    },
    Missing,
    Unreadable,
}

fn text_of(value: &Value) -> Option<String> {
    value
        .as_str()
        .filter(|text| !text.trim().is_empty())
        .map(ToOwned::to_owned)
}

fn message_of(turn: &str) -> &str {
    turn.rsplit(':').next().unwrap_or(turn)
}

fn progress_of(result: Result<Value, Failure>) -> Progress {
    let body = match result {
        Ok(body) => body,
        Err(Failure::NOT_FOUND) => return Progress::Missing,
        Err(_) => return Progress::Unreadable,
    };
    let turn = text_of(&body["execution_id"]).or_else(|| text_of(&body["turn_id"]));
    let terminal = &body["terminal"];
    if terminal.is_object() {
        return Progress::Ended {
            turn,
            state: match terminal["status"].as_str() {
                Some("success") => "completed",
                Some("partial") => "partial",
                Some("cancelled") => "cancelled",
                _ => "failed",
            },
            answer: text_of(&terminal["final_answer_text"])
                .or_else(|| text_of(&terminal["summary"])),
        };
    }
    if body["consumption"] == "retained" {
        return Progress::Ended {
            turn: None,
            state: "not_delivered",
            answer: None,
        };
    }
    match turn {
        Some(turn) => Progress::Running { turn },
        None => Progress::Waiting,
    }
}

#[derive(Default)]
struct Settled {
    reports: Vec<Report>,
    unsent_talk: Vec<String>,
}

fn unsent(job: Job) -> Vec<String> {
    let Some(mut lines) = job.talk else {
        return Vec::new();
    };
    lines.push(format!("전하지 못한 일: {}", job.task));
    lines
}

fn settle(
    jobs: &mut Vec<Job>,
    told: &mut HashSet<String>,
    progress: Vec<Progress>,
    now: Instant,
) -> Settled {
    let mut settled = Settled::default();
    for (mut job, progress) in std::mem::take(jobs).into_iter().zip(progress) {
        match progress {
            Progress::Ended {
                turn,
                state,
                answer,
            } => {
                let same_turn = settled
                    .reports
                    .iter_mut()
                    .find(|report| turn.is_some() && report.turn == turn);
                if let Some(report) = same_turn {
                    report.task = format!("{}\n{}", report.task, job.task);
                } else if turn.as_ref().is_none_or(|turn| told.insert(turn.clone())) {
                    settled.reports.push(Report {
                        task: job.task.clone(),
                        state,
                        answer,
                        turn,
                    });
                }
                if state == "not_delivered" {
                    settled.unsent_talk.extend(unsent(job));
                }
            }
            Progress::Missing => {
                let since = *job.missing_since.get_or_insert(now);
                if now.duration_since(since) < SETTLE_TIME {
                    jobs.push(job);
                    continue;
                }
                settled.reports.push(Report {
                    task: job.task.clone(),
                    state: "unknown",
                    answer: None,
                    turn: None,
                });
                settled.unsent_talk.extend(unsent(job));
            }
            Progress::Waiting => {
                job.missing_since = None;
                jobs.push(job);
            }
            Progress::Running { .. } => {
                job.missing_since = None;
                job.talk = None;
                jobs.push(job);
            }
            Progress::Unreadable => jobs.push(job),
        }
    }
    settled
}

fn work_text(task: &str, talk: &[String]) -> String {
    if talk.is_empty() {
        return format!("{HANDOFF_HEADER}\n{task}");
    }
    format!(
        "{HANDOFF_HEADER}\n{task}\n\n{TALK_HEADER}\n{}",
        talk.join("\n")
    )
}

pub(crate) struct Desk {
    adk: AdkClient,
    agent_id: String,
    channel: Option<String>,
    mirror: bool,
    jobs: Vec<Job>,
    own_messages: HashSet<String>,
    told: HashSet<String>,
}

impl Desk {
    pub(crate) fn new(
        adk: AdkClient,
        agent_id: String,
        channel: Option<String>,
        mirror: bool,
    ) -> Self {
        Self {
            adk,
            agent_id,
            channel,
            mirror,
            jobs: Vec::new(),
            own_messages: HashSet::new(),
            told: HashSet::new(),
        }
    }

    pub(crate) async fn run(
        mut self,
        session: Arc<CallSession>,
        mut orders: mpsc::UnboundedReceiver<Order>,
        mut closed: watch::Receiver<bool>,
    ) {
        loop {
            let recent = self
                .jobs
                .iter()
                .any(|job| job.sent_at.elapsed() < SETTLE_TIME);
            let delay = if recent { FAST_POLL } else { SLOW_POLL };
            let order = tokio::select! {
                biased;
                order = orders.recv() => order,
                _ = async { let _ = closed.wait_for(|closed| *closed).await; } => None,
                progress = async {
                    tokio::time::sleep(delay).await;
                    self.progress().await
                }, if !self.jobs.is_empty() => {
                    self.report(&session, progress).await;
                    continue;
                }
            };
            match order {
                Some(Order::Work { task, talk }) => self.send(&session, task, talk).await,
                Some(Order::Stop) => self.stop(&session).await,
                None => return,
            }
        }
    }

    async fn progress(&self) -> Vec<Progress> {
        join_all(self.jobs.iter().map(|job| async {
            let result = self
                .adk
                .fetch_input_result(&self.agent_id, &job.origin_id)
                .await;
            progress_of(result.map(|(_, body)| body))
        }))
        .await
    }

    async fn report(&mut self, session: &CallSession, progress: Vec<Progress>) {
        let before = self.jobs.len();
        let settled = settle(&mut self.jobs, &mut self.told, progress, Instant::now());
        session
            .handoffs_ended(before - self.jobs.len(), settled.unsent_talk)
            .await;
        if !settled.reports.is_empty() {
            let still_working = self.jobs.iter().map(|job| job.task.clone()).collect();
            session.report(settled.reports, still_working).await;
        }
    }

    async fn deliver(&self, text: &str, origin_id: &str) -> Result<Value, Failure> {
        let mut attempt = 1;
        loop {
            let delivered = self
                .adk
                .deliver_agent_turn(&self.agent_id, text, origin_id, self.channel.as_deref())
                .await;
            match delivered {
                Err(Failure::DELIVERY_UNKNOWN) if attempt < DELIVERY_ATTEMPTS => {
                    attempt += 1;
                    tokio::time::sleep(FAST_POLL).await;
                }
                Err(failure) => return Err(failure),
                Ok((_, body)) => {
                    if self.mirror {
                        let _ = self
                            .adk
                            .mirror_discord_message(&self.agent_id, self.channel.as_deref(), text)
                            .await;
                    }
                    return Ok(body);
                }
            }
        }
    }

    async fn send(&mut self, session: &CallSession, task: String, talk: Vec<String>) {
        let origin_id = format!("call:{}", Uuid::new_v4().simple());
        let delivered = self.deliver(&work_text(&task, &talk), &origin_id).await;
        let mut job = Job {
            origin_id,
            channel: self.channel.clone(),
            message_id: None,
            task,
            talk: Some(talk),
            sent_at: Instant::now(),
            missing_since: None,
        };
        match delivered {
            Ok(body) => {
                job.channel = text_of(&body["channel_id"]).or(job.channel);
                if matches!(body["delivery"].as_str(), Some("started" | "queued")) {
                    job.message_id =
                        text_of(&body["turn_id"]).map(|turn| message_of(&turn).to_owned());
                }
                self.own_messages.extend(job.message_id.clone());
                self.jobs.push(job);
            }
            Err(Failure::DELIVERY_UNKNOWN) => self.jobs.push(job),
            Err(failure) => {
                eprintln!(
                    "mobile-call-bridge: work from a call was not delivered: {}",
                    failure.1
                );
                let report = Report {
                    task: job.task.clone(),
                    state: "not_delivered",
                    answer: None,
                    turn: None,
                };
                session.handoffs_ended(1, unsent(job)).await;
                let still_working = self.jobs.iter().map(|job| job.task.clone()).collect();
                session.report(vec![report], still_working).await;
            }
        }
    }

    async fn stop(&mut self, session: &CallSession) {
        if self.jobs.is_empty() {
            return;
        }
        let before = self.jobs.len();
        let asked_at = Instant::now();
        let mut asked = HashSet::new();
        let mut outcome = STOP_ALREADY_DONE;
        loop {
            let progress = self.progress().await;
            let mut shared_turns = Vec::new();
            for (job, progress) in std::mem::take(&mut self.jobs).into_iter().zip(progress) {
                match progress {
                    Progress::Ended { state, .. } => {
                        if state == "cancelled" && outcome == STOP_ALREADY_DONE {
                            outcome = STOPPED;
                        }
                    }
                    Progress::Waiting if self.cancel_waiting(&job).await => {
                        if outcome == STOP_ALREADY_DONE {
                            outcome = STOPPED;
                        }
                    }
                    Progress::Running { turn } if self.own_messages.contains(message_of(&turn)) => {
                        if !asked.contains(&turn) && self.cancel_running(&job, &turn).await {
                            asked.insert(turn);
                        }
                        self.jobs.push(job);
                    }
                    Progress::Running { .. } => shared_turns.push(job),
                    Progress::Waiting | Progress::Missing | Progress::Unreadable => {
                        self.jobs.push(job);
                    }
                }
            }
            if !shared_turns.is_empty() {
                if self.ask_to_drop(&shared_turns).await {
                    outcome = STOP_PASSED_ON;
                } else {
                    self.jobs.append(&mut shared_turns);
                }
            }
            if self.jobs.is_empty() {
                break;
            }
            if asked_at.elapsed() >= STOP_CONFIRM_TIME {
                outcome = STOP_UNCONFIRMED;
                break;
            }
            tokio::time::sleep(FAST_POLL).await;
        }
        session
            .handoffs_ended(before - self.jobs.len(), Vec::new())
            .await;
        session.handoffs_stopped(outcome).await;
    }

    async fn cancel_waiting(&self, job: &Job) -> bool {
        let (Some(channel), Some(message)) = (&job.channel, &job.message_id) else {
            return false;
        };
        self.adk
            .cancel_queued_input(channel, message)
            .await
            .is_ok_and(|(_, body)| body["outcome"] == "cancelled")
    }

    async fn cancel_running(&self, job: &Job, turn: &str) -> bool {
        let Some(channel) = &job.channel else {
            return false;
        };
        self.adk
            .cancel_channel_turn(channel, Some(message_of(turn)))
            .await
            .is_ok_and(|(_, body)| body["turn_status"] != "refused")
    }

    async fn ask_to_drop(&self, jobs: &[Job]) -> bool {
        let tasks: Vec<String> = jobs.iter().map(|job| format!("- {}", job.task)).collect();
        let text = format!("{HANDOFF_HEADER}\n{STOP_REQUEST}\n{}", tasks.join("\n"));
        let origin_id = format!("call:{}", Uuid::new_v4().simple());
        self.deliver(&text, &origin_id).await.is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job(task: &str) -> Job {
        Job {
            origin_id: task.to_owned(),
            channel: None,
            message_id: None,
            task: task.to_owned(),
            talk: Some(vec!["사용자: 파란색으로".to_owned()]),
            sent_at: Instant::now(),
            missing_since: None,
        }
    }

    fn ended(turn: &str) -> Progress {
        Progress::Ended {
            turn: Some(turn.to_owned()),
            state: "completed",
            answer: Some("답".to_owned()),
        }
    }

    #[test]
    fn work_that_stays_missing_is_told_as_unknown_and_its_talk_is_kept() {
        let (mut jobs, mut told) = (vec![job("조사")], HashSet::new());
        let start = Instant::now();
        for seconds in [0, 29] {
            let now = start + Duration::from_secs(seconds);
            let settled = settle(&mut jobs, &mut told, vec![Progress::Missing], now);
            assert!(settled.reports.is_empty() && jobs.len() == 1);
        }
        let now = start + Duration::from_secs(30);
        let settled = settle(&mut jobs, &mut told, vec![Progress::Missing], now);
        assert!(jobs.is_empty());
        assert_eq!(settled.reports[0].state, "unknown");
        assert_eq!(
            settled.unsent_talk,
            ["사용자: 파란색으로", "전하지 못한 일: 조사"]
        );
        let reports = Reports {
            ended: settled.reports,
            still_working: Vec::new(),
        };
        assert_eq!(reports.fallback(), WORK_NOT_DONE);
    }

    #[test]
    fn work_that_was_not_delivered_keeps_its_name_unless_the_agent_had_it() {
        let mut second = job("둘째 일");
        second.talk = Some(Vec::new());
        assert_eq!(unsent(second), ["전하지 못한 일: 둘째 일"]);

        let (mut jobs, mut told) = (vec![job("시작한 일")], HashSet::new());
        let running = Progress::Running {
            turn: "t1".to_owned(),
        };
        settle(&mut jobs, &mut told, vec![running], Instant::now());
        assert!(unsent(jobs.remove(0)).is_empty());
    }

    #[test]
    fn work_that_shares_a_turn_is_told_once_even_when_it_is_read_later() {
        let (mut jobs, mut told) = (vec![job("처음"), job("수정")], HashSet::new());
        let running = Progress::Running {
            turn: "t1".to_owned(),
        };
        let first = settle(
            &mut jobs,
            &mut told,
            vec![ended("t1"), running],
            Instant::now(),
        );
        assert_eq!(first.reports.len(), 1);
        let later = settle(&mut jobs, &mut told, vec![ended("t1")], Instant::now());
        assert!(later.reports.is_empty() && jobs.is_empty());

        let mut jobs = vec![job("처음"), job("수정")];
        let both = vec![ended("t2"), ended("t2")];
        let settled = settle(&mut jobs, &mut told, both, Instant::now());
        assert_eq!(settled.reports.len(), 1);
        assert_eq!(settled.reports[0].task, "처음\n수정");
    }

    #[test]
    fn results_without_a_verified_success_are_not_told_as_done() {
        for (body, state) in [
            (json!({ "terminal": { "status": "partial" } }), "partial"),
            (json!({ "terminal": { "status": "failed" } }), "failed"),
            (
                json!({ "terminal": { "status": "cancelled" } }),
                "cancelled",
            ),
            (
                json!({ "consumption": "retained", "terminal": null }),
                "not_delivered",
            ),
        ] {
            let Progress::Ended { state: read, .. } = progress_of(Ok(body)) else {
                panic!("{state} must end the work");
            };
            assert_eq!(read, state);
        }
        assert!(matches!(
            progress_of(Err(Failure::UPSTREAM)),
            Progress::Unreadable
        ));
    }
}
