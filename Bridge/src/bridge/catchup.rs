use crate::bridge::adk::AdkClient;
use crate::bridge::reply::Failure;
use futures::{StreamExt, stream};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::Path;
use std::sync::Mutex;

const KST_OFFSET_SECS: i64 = 9 * 3600;
const SECONDS_PER_DAY: i64 = 86_400;
const ROUTINE_ARCHIVE_MAX_LIMIT: usize = 2000;
const ROUTINE_ANSWER_LOOKUPS: usize = 8;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CatchUpSourceError {
    pub source: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CatchUpOption {
    pub ordinal: u32,
    pub label: String,
    pub detail: Option<String>,
    pub recommended: bool,
    pub recommendation_percent: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CatchUpItem {
    pub id: String,
    pub kind: String,
    pub agent_id: String,
    pub title: String,
    pub summary: String,
    pub created_at: String,
    pub evidence: Vec<String>,
    pub options: Vec<CatchUpOption>,
    pub multiple: bool,
    pub decision_request_id: Option<String>,
    pub latest_agent_reply: Option<String>,
    pub thread_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CatchUpResponse {
    pub items: Vec<CatchUpItem>,
    pub owner_session_ready: bool,
    pub partial_errors: Vec<CatchUpSourceError>,
}

pub fn kst_date_string(unix_secs: i64) -> String {
    let days = (unix_secs + KST_OFFSET_SECS).div_euclid(SECONDS_PER_DAY);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}")
}

fn non_empty_str(val: Option<&Value>) -> Option<String> {
    val.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

pub fn match_latest_agent_reply(
    decision_ref: Option<&str>,
    request_id: &str,
    transcripts: &[Value],
) -> Option<String> {
    let mut keys = Vec::new();
    if let Some(r) = decision_ref.map(str::trim).filter(|s| !s.is_empty()) {
        keys.push(r.to_owned());
    }
    if !request_id.trim().is_empty() && !keys.iter().any(|k| k == request_id) {
        keys.push(request_id.to_owned());
    }
    for entry in transcripts {
        let Some(user_msg) = entry.get("user_message").and_then(Value::as_str) else {
            continue;
        };
        let matched = keys.iter().any(|key| {
            let dec_exact = format!("[사용자 결정 ref={key}]");
            let dec_prefix = format!("[사용자 결정 ref={key} ");
            let op_exact = format!("[사용자 의견 ref={key}]");
            let op_prefix = format!("[사용자 의견 ref={key} ");
            user_msg.contains(&dec_exact)
                || user_msg.contains(&dec_prefix)
                || user_msg.contains(&op_exact)
                || user_msg.contains(&op_prefix)
        });
        if matched && let Some(reply) = non_empty_str(entry.get("assistant_message")) {
            return Some(reply);
        }
    }
    None
}

fn parse_decision_options(val: Option<&Value>) -> Vec<CatchUpOption> {
    let Some(list) = val.and_then(Value::as_array) else {
        return Vec::new();
    };
    list.iter()
        .enumerate()
        .filter_map(|(idx, opt)| {
            let ordinal = opt
                .get("ordinal")
                .and_then(Value::as_u64)
                .map(|n| n as u32)
                .unwrap_or((idx + 1) as u32);
            let label = non_empty_str(opt.get("label"))?;
            let recommended = opt
                .get("recommended")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let recommendation_percent = opt
                .get("recommendation_percent")
                .and_then(Value::as_u64)
                .map(|n| n.min(100) as u32);
            Some(CatchUpOption {
                ordinal,
                label,
                detail: non_empty_str(opt.get("detail")),
                recommended,
                recommendation_percent,
            })
        })
        .collect()
}

#[derive(Clone)]
struct RoutineAnswer {
    kind: &'static str,
    text: String,
    channel_id: Option<String>,
}

#[derive(Default)]
pub struct RoutineAnswers(Mutex<HashMap<String, RoutineAnswer>>);

impl RoutineAnswers {
    async fn resolve(
        &self,
        adk: &AdkClient,
        runs: &[Value],
        allowed_agents: &[String],
    ) -> Result<(HashMap<String, RoutineAnswer>, Option<Failure>), Failure> {
        let mut answers = self.0.lock().map_err(|_| Failure::INTERNAL)?.clone();
        let waiting: Vec<_> = runs
            .iter()
            .filter(|run| only_delivered_input(run))
            .filter_map(|run| {
                let run_id = non_empty_str(run.get("id"))?;
                let agent_id = non_empty_str(run.get("agent_id"))?;
                let routine_id = non_empty_str(run.get("routine_id"))?;
                (allowed_agents.contains(&agent_id) && !answers.contains_key(&run_id))
                    .then_some((run_id, agent_id, routine_id))
            })
            .collect();
        let found: Vec<_> = stream::iter(waiting)
            .map(|(run_id, agent_id, routine_id)| async move {
                let answer = fetch_routine_answer(adk, &agent_id, &routine_id, &run_id).await;
                (run_id, answer)
            })
            .buffer_unordered(ROUTINE_ANSWER_LOOKUPS)
            .collect()
            .await;
        let mut failure = None;
        let mut known = self.0.lock().map_err(|_| Failure::INTERNAL)?;
        for (run_id, answer) in found {
            match answer {
                Ok(Some(answer)) => {
                    known.insert(run_id.clone(), answer.clone());
                    answers.insert(run_id, answer);
                }
                Ok(None) => {}
                Err(error) => failure = Some(error),
            }
        }
        known.retain(|id, _| runs.iter().any(|run| run["id"] == id.as_str()));
        Ok((answers, failure))
    }
}

fn only_delivered_input(run: &Value) -> bool {
    run["status"] == "succeeded" && run["result_json"]["reason"] == "input_enqueued"
}

fn check_found_nothing(run: &Value) -> bool {
    run["status"] == "skipped" && run["result_json"]["reason"] == "check_not_met"
}

async fn fetch_routine_answer(
    adk: &AdkClient,
    agent_id: &str,
    routine_id: &str,
    run_id: &str,
) -> Result<Option<RoutineAnswer>, Failure> {
    for origin in [
        format!("routine:{routine_id}:run:{run_id}"),
        format!("routine:{routine_id}:once"),
    ] {
        match adk.fetch_input_result(agent_id, &origin).await {
            Ok((_, body)) => return Ok(routine_answer(&body)),
            Err(Failure::NOT_FOUND) => {}
            Err(failure) => return Err(failure),
        }
    }
    Ok(None)
}

fn routine_answer(body: &Value) -> Option<RoutineAnswer> {
    let terminal = &body["terminal"];
    let text = non_empty_str(terminal.get("summary"))
        .or_else(|| non_empty_str(terminal.get("final_answer_text")));
    let kind = match terminal["status"].as_str()? {
        "failed" => "failed",
        "cancelled" => "stalled",
        _ if text.is_some() => "completed",
        _ => return None,
    };
    Some(RoutineAnswer {
        kind,
        text: text.unwrap_or_default(),
        channel_id: non_empty_str(body.get("channel_id")),
    })
}

fn routine_title(run: &Value) -> String {
    let script = run["script_ref"].as_str().unwrap_or_default();
    let stem = Path::new(script).file_stem().and_then(|stem| stem.to_str());
    non_empty_str(run.get("name"))
        .filter(|name| name != script && Some(name.as_str()) != stem)
        .unwrap_or_default()
}

pub async fn project_catchup(
    adk: &AdkClient,
    answers: &RoutineAnswers,
    allowed_agents: &[String],
    now: i64,
) -> Result<CatchUpResponse, Failure> {
    let today = kst_date_string(now);
    let yesterday = kst_date_string(now - SECONDS_PER_DAY);

    let owner_session = adk.owner_session().await;
    let owner = owner_session.as_ref().ok().and_then(Option::as_deref);
    let (open_res, selecting_res, closed_res, runs_yesterday_res, runs_today_res) = tokio::join!(
        adk.fetch_decision_inbox_all_for_status("open", owner),
        adk.fetch_decision_inbox_all_for_status("selecting", owner),
        adk.fetch_decision_inbox_page("closed", 50, None, owner),
        adk.fetch_routine_archive(&yesterday, &today, &yesterday, ROUTINE_ARCHIVE_MAX_LIMIT),
        adk.fetch_routine_archive(&yesterday, &today, &today, ROUTINE_ARCHIVE_MAX_LIMIT),
    );

    let mut partial_errors = Vec::new();
    let mut primary_denied_failure: Option<Failure> = None;
    let mut record_failure = |source: &str, failure: Failure, is_primary: bool| {
        if is_primary
            && primary_denied_failure.is_none()
            && matches!(failure, Failure::UPSTREAM_DENIED | Failure::OWNER_SESSION)
        {
            primary_denied_failure = Some(failure);
        }
        partial_errors.push(CatchUpSourceError {
            source: source.to_owned(),
            reason: failure.1.to_owned(),
        });
    };
    if let Err(failure) = owner_session {
        record_failure("owner_session", failure, false);
    }
    let mut any_primary_succeeded = false;

    let mut raw_decisions = Vec::new();
    let mut seen_decision_ids = HashSet::new();
    let mut push_decisions = |rows: Vec<Value>| {
        for dec in rows {
            if let Some(req_id) = non_empty_str(dec.get("request_id"))
                && seen_decision_ids.insert(req_id)
            {
                raw_decisions.push(dec);
            }
        }
    };

    let closed_rows = closed_res.map(|(_, body)| {
        body.get("decisions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    });
    for (source, result) in [
        ("decisions_open", open_res),
        ("decisions_selecting", selecting_res),
        ("decisions_closed", closed_rows),
    ] {
        match result {
            Ok(rows) => {
                any_primary_succeeded = true;
                push_decisions(rows);
            }
            Err(err) => record_failure(source, err, true),
        }
    }

    let mut raw_runs = Vec::new();
    let mut seen_run_ids = HashSet::new();
    for (source_name, res) in [
        ("routines_yesterday", runs_yesterday_res),
        ("routines_today", runs_today_res),
    ] {
        match res {
            Ok((_, body)) => {
                any_primary_succeeded = true;
                if let Some(runs) = body.get("runs").and_then(Value::as_array) {
                    for run in runs {
                        if let Some(run_id) = non_empty_str(run.get("id"))
                            && seen_run_ids.insert(run_id)
                        {
                            raw_runs.push(run.clone());
                        }
                    }
                }
            }
            Err(err) => record_failure(source_name, err, true),
        }
    }

    if !any_primary_succeeded {
        return Err(primary_denied_failure.unwrap_or(Failure::UPSTREAM));
    }

    let mut agents_to_fetch = BTreeSet::new();
    for dec in &raw_decisions {
        if let Some(agent_id) = non_empty_str(dec.get("agent_id"))
            && allowed_agents.contains(&agent_id)
        {
            agents_to_fetch.insert(agent_id);
        }
    }

    let mut transcripts_by_agent: HashMap<String, Vec<Value>> = HashMap::new();
    for agent_id in agents_to_fetch {
        match adk.fetch_agent_transcripts(&agent_id, 20, None, None).await {
            Ok((_, body)) => {
                if let Some(rows) = body.get("transcripts").and_then(Value::as_array) {
                    transcripts_by_agent.insert(agent_id, rows.clone());
                }
            }
            Err(err) => record_failure(&format!("transcripts:{agent_id}"), err, false),
        }
    }

    let (answers, failure) = answers.resolve(adk, &raw_runs, allowed_agents).await?;
    if let Some(failure) = failure {
        record_failure("routine_results", failure, false);
    }

    let mut items = Vec::new();

    for dec in raw_decisions {
        let Some(request_id) = non_empty_str(dec.get("request_id")) else {
            continue;
        };
        let Some(agent_id) = non_empty_str(dec.get("agent_id")) else {
            continue;
        };
        if !allowed_agents.contains(&agent_id) {
            continue;
        }
        let decision_ref = non_empty_str(dec.get("ref"));
        let latest_agent_reply = transcripts_by_agent
            .get(&agent_id)
            .and_then(|rows| match_latest_agent_reply(decision_ref.as_deref(), &request_id, rows));
        let lifecycle = dec
            .get("lifecycle")
            .and_then(Value::as_str)
            .unwrap_or("open");
        let selectable = dec
            .get("selectable")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let has_selection = dec.get("selection").is_some_and(|v| !v.is_null());
        let kind = if lifecycle == "closed" || has_selection {
            "completed"
        } else if selectable || lifecycle == "open" {
            "needs_reply"
        } else {
            "completed"
        };

        let title = non_empty_str(dec.get("title")).unwrap_or_else(|| request_id.clone());
        let summary = non_empty_str(dec.get("context"))
            .or_else(|| non_empty_str(dec.get("conclusion")))
            .unwrap_or_default();
        let created_at = non_empty_str(dec.get("created_at")).unwrap_or_default();

        let mut evidence = Vec::new();
        if let Some(conclusion) = non_empty_str(dec.get("conclusion")) {
            evidence.push(conclusion);
        }
        if let Some(sel_label) = dec
            .get("selection")
            .and_then(|s| non_empty_str(s.get("label")))
        {
            evidence.push(sel_label);
        }
        if let Some(detail) = non_empty_str(dec.get("delivery_detail")) {
            evidence.push(detail);
        }

        let options = parse_decision_options(dec.get("options"));
        let multiple = dec
            .get("multiple")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let thread_id = dec
            .get("discord")
            .and_then(|d| non_empty_str(d.get("thread_id")));

        items.push(CatchUpItem {
            id: format!("decision:{request_id}"),
            kind: kind.to_owned(),
            agent_id,
            title,
            summary,
            created_at,
            evidence,
            options,
            multiple,
            decision_request_id: Some(request_id),
            latest_agent_reply,
            thread_id,
        });
    }

    for run in raw_runs {
        let Some(run_id) = non_empty_str(run.get("id")) else {
            continue;
        };
        let Some(agent_id) = non_empty_str(run.get("agent_id")) else {
            continue;
        };
        if !allowed_agents.contains(&agent_id) || check_found_nothing(&run) {
            continue;
        }
        let (kind, summary) = if only_delivered_input(&run) {
            let Some(answer) = answers.get(&run_id) else {
                continue;
            };
            (answer.kind, answer.text.clone())
        } else {
            let kind = match run["status"].as_str() {
                Some("succeeded") => "completed",
                Some("failed" | "error") => "failed",
                Some("stalled" | "interrupted") => "stalled",
                Some("skipped" | "paused") => "skipped",
                _ => continue,
            };
            let summary = non_empty_str(run.get("error"))
                .or_else(|| non_empty_str(run["result_json"].get("summary")))
                .unwrap_or_default();
            (kind, summary)
        };
        let created_at = non_empty_str(run.get("started_at"))
            .or_else(|| non_empty_str(run.get("created_at")))
            .unwrap_or_default();
        items.push(CatchUpItem {
            id: format!("routine:{run_id}"),
            kind: kind.to_owned(),
            agent_id,
            title: routine_title(&run),
            summary,
            created_at,
            evidence: non_empty_str(run.get("error")).into_iter().collect(),
            options: Vec::new(),
            multiple: false,
            decision_request_id: None,
            latest_agent_reply: None,
            thread_id: non_empty_str(run["result_json"].get("input_thread_id"))
                .or_else(|| answers.get(&run_id)?.channel_id.clone()),
        });
    }

    items.sort_by(|a, b| {
        b.created_at
            .cmp(&a.created_at)
            .then_with(|| a.id.cmp(&b.id))
    });

    Ok(CatchUpResponse {
        items,
        owner_session_ready: owner.is_some(),
        partial_errors,
    })
}

fn parse_attachment_line(line: &str) -> Option<(String, String)> {
    let rest = line.strip_prefix("- ")?;
    let (meta, path) = rest.split_once("): ")?;
    if path.trim().is_empty() {
        return None;
    }
    let (filename, mime_type) = meta.rsplit_once(" (")?;
    let filename = filename.trim();
    let mime_type = mime_type.trim();
    if filename.is_empty()
        || filename.contains('/')
        || filename.contains('\\')
        || mime_type.is_empty()
        || !mime_type.contains('/')
    {
        return None;
    }
    Some((filename.to_owned(), mime_type.to_owned()))
}

fn parse_user_attachments(raw: &str, turn_id: &str) -> (String, Vec<Value>) {
    let marker = "[첨부 파일]";
    let trimmed = raw.trim();
    let candidate_positions: Vec<(usize, usize)> = if let Some(rest) = trimmed.strip_prefix(marker)
    {
        if rest.starts_with('\n') || rest.starts_with("\r\n") {
            let offset = raw.find(marker).unwrap_or(0);
            vec![(offset, offset + marker.len())]
        } else {
            Vec::new()
        }
    } else {
        Vec::new()
    };

    let mut split_offsets = candidate_positions;
    let needle = format!("\n{marker}");
    if let Some(pos) = raw.rfind(&needle) {
        let after_marker = pos + needle.len();
        let rest = &raw[after_marker..];
        if rest.starts_with('\n') || rest.starts_with("\r\n") {
            split_offsets.push((pos, after_marker));
        }
    }

    if let Some(&(block_start, after_marker)) = split_offsets.last() {
        let block_body = &raw[after_marker..];
        let mut parsed = Vec::new();
        let mut valid_block = true;
        for line in block_body.lines() {
            let line_trimmed = line.trim();
            if line_trimmed.is_empty() {
                continue;
            }
            if let Some((filename, mime_type)) = parse_attachment_line(line_trimmed) {
                let idx = parsed.len();
                parsed.push(json!({
                    "id": format!("{turn_id}:att:{idx}"),
                    "filename": filename,
                    "mime_type": mime_type,
                }));
            } else {
                valid_block = false;
                break;
            }
        }
        if valid_block && !parsed.is_empty() {
            let clean_text = raw[..block_start].trim().to_owned();
            return (clean_text, parsed);
        }
    }

    (trimmed.to_owned(), Vec::new())
}

pub fn project_agent_messages(raw: &Value, agent_id: &str) -> Value {
    let mut messages = Vec::new();
    if let Some(transcripts) = raw.get("transcripts").and_then(Value::as_array) {
        for entry in transcripts.iter().rev() {
            let turn_id = non_empty_str(entry.get("turn_id"))
                .or_else(|| {
                    entry
                        .get("id")
                        .and_then(|v| v.as_i64().map(|n| n.to_string()))
                })
                .or_else(|| non_empty_str(entry.get("id")))
                .unwrap_or_else(|| "turn".to_owned());
            let created_at = non_empty_str(entry.get("created_at")).unwrap_or_default();
            let channel_id = non_empty_str(entry.get("channel_id"));
            let model = non_empty_str(entry.get("model"));
            let attachments = entry
                .get("attachments")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            if let Some(raw_user) = entry.get("user_message").and_then(Value::as_str)
                && !raw_user.trim().is_empty()
            {
                let (user_text, user_attachments) = parse_user_attachments(raw_user, &turn_id);
                if !user_text.is_empty() || !user_attachments.is_empty() {
                    let mut message = json!({
                        "id": format!("{turn_id}:user"),
                        "turn_id": turn_id,
                        "role": "user",
                        "text": user_text,
                        "created_at": created_at,
                        "channel_id": channel_id,
                        "model": Value::Null,
                        "attachments": user_attachments,
                    });
                    if let Some(kind) = non_empty_str(entry.get("origin")) {
                        let name = non_empty_str(entry.get("routine_name"));
                        message["origin"] = json!({ "kind": kind, "name": name });
                    }
                    messages.push(message);
                }
            }
            if let Some(assistant_text) = non_empty_str(entry.get("assistant_message")) {
                messages.push(json!({
                    "id": format!("{turn_id}:assistant"),
                    "turn_id": turn_id,
                    "role": "assistant",
                    "text": assistant_text,
                    "created_at": created_at,
                    "channel_id": channel_id,
                    "model": model,
                    "attachments": attachments,
                }));
            }
        }
    }
    json!({
        "agent_id": agent_id,
        "messages": messages,
        "next_before": raw.get("next_before").cloned().unwrap_or(Value::Null),
        "channels": raw.get("channels").cloned().unwrap_or_else(|| json!([])),
    })
}

pub fn project_latest_messages(raw: &Value, allowed: &[String]) -> Value {
    let mut messages = serde_json::Map::new();
    let agents = raw.get("agents").and_then(Value::as_array);
    for agent in agents.into_iter().flatten() {
        let Some(agent_id) = non_empty_str(agent.get("id")).filter(|id| allowed.contains(id))
        else {
            continue;
        };
        let talk = &agent["last_talk"];
        let (Some(role), Some(text), Some(created_at)) = (
            non_empty_str(talk.get("role")),
            non_empty_str(talk.get("text")),
            non_empty_str(talk.get("created_at")),
        ) else {
            continue;
        };
        let created_at = match created_at.split_once('.') {
            Some((seconds, fraction)) if fraction.ends_with('Z') => format!("{seconds}Z"),
            _ => created_at,
        };
        let id = format!("latest:{created_at}");
        let (mut text, attachments) = parse_user_attachments(&text, &id);
        if attachments.is_empty()
            && role == "user"
            && let Some(block) = text.find("[첨부 파일]\n")
        {
            text = text[..block].trim().to_owned();
        }
        if text.is_empty() && attachments.is_empty() {
            continue;
        }
        messages.insert(
            agent_id,
            json!({
                "id": id,
                "turn_id": id,
                "role": role,
                "text": text,
                "created_at": created_at,
                "channel_id": non_empty_str(talk.get("channel_id")),
                "model": Value::Null,
                "attachments": attachments,
            }),
        );
    }
    json!({ "messages": messages })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_agent_messages_strips_attachment_block_and_exposes_metadata_without_paths() {
        let raw = json!({
            "transcripts": [
                {
                    "id": 302,
                    "turn_id": "turn-302",
                    "channel_id": "1002",
                    "created_at": "2026-12-31T05:10:00Z",
                    "user_message": "[첨부 파일]\n- notes.txt (text/plain): /tmp/example/state/attachments/abc123-notes.txt",
                    "assistant_message": "메모를 확인했습니다."
                },
                {
                    "id": 301,
                    "turn_id": "turn-301",
                    "channel_id": "1002",
                    "created_at": "2026-12-31T05:00:00Z",
                    "user_message": "스크린샷 확인해 줘\n\n[첨부 파일]\n- screen_capture.png (image/png): /tmp/example/state/attachments/def456-screen_capture.png\n- spec.pdf (application/pdf): /tmp/example/state/attachments/7890ab-spec.pdf",
                    "assistant_message": "두 파일 모두 확인했습니다."
                }
            ]
        });

        let projected = project_agent_messages(&raw, "alpha");
        let msgs = projected["messages"].as_array().unwrap();
        assert_eq!(msgs.len(), 4);

        let user1 = &msgs[0];
        assert_eq!(user1["role"], "user");
        assert_eq!(user1["text"], "스크린샷 확인해 줘");
        assert!(!user1["text"].as_str().unwrap().contains("/Users/"));
        assert!(!user1["text"].as_str().unwrap().contains("/tmp/example/"));
        assert!(!user1["text"].as_str().unwrap().contains("[첨부 파일]"));
        let att1 = user1["attachments"].as_array().unwrap();
        assert_eq!(att1.len(), 2);
        assert_eq!(att1[0]["filename"], "screen_capture.png");
        assert_eq!(att1[0]["mime_type"], "image/png");
        assert!(att1[0].get("path").is_none());
        assert_eq!(att1[1]["filename"], "spec.pdf");
        assert_eq!(att1[1]["mime_type"], "application/pdf");
        assert!(att1[1].get("path").is_none());

        let user2 = &msgs[2];
        assert_eq!(user2["role"], "user");
        assert_eq!(user2["text"], "");
        let att2 = user2["attachments"].as_array().unwrap();
        assert_eq!(att2.len(), 1);
        assert_eq!(att2[0]["filename"], "notes.txt");
        assert_eq!(att2[0]["mime_type"], "text/plain");
        assert!(
            !serde_json::to_string(&projected)
                .unwrap()
                .contains("/Users/")
        );
        assert!(
            !serde_json::to_string(&projected)
                .unwrap()
                .contains("/tmp/example/")
        );
    }

    #[test]
    fn project_agent_messages_keeps_plain_mention_of_attachment_header_untouched() {
        let raw = json!({
            "transcripts": [
                {
                    "id": 303,
                    "turn_id": "turn-303",
                    "created_at": "2026-12-31T05:15:00Z",
                    "user_message": "[첨부 파일]\n그냥 일반 텍스트입니다.",
                    "assistant_message": "알겠습니다."
                }
            ]
        });
        let projected = project_agent_messages(&raw, "alpha");
        let msgs = projected["messages"].as_array().unwrap();
        assert_eq!(msgs[0]["text"], "[첨부 파일]\n그냥 일반 텍스트입니다.");
        assert_eq!(msgs[0]["attachments"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn project_agent_messages_says_what_started_the_turn() {
        let turn = |extra: Value| {
            let mut entry = json!({
                "turn_id": "turn-1",
                "created_at": "2027-01-01T00:00:00Z",
                "user_message": "점검해 줘",
                "assistant_message": "점검했습니다.",
            });
            entry
                .as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            let projected = project_agent_messages(&json!({ "transcripts": [entry] }), "alpha");
            assert!(projected["messages"][1].get("origin").is_none());
            projected["messages"][0].get("origin").cloned()
        };
        assert_eq!(
            turn(json!({"origin": "routine", "routine_name": "아침 점검"})),
            Some(json!({"kind": "routine", "name": "아침 점검"}))
        );
        for origin in ["routine", "agent", "decision", "human", "later"] {
            assert_eq!(
                turn(json!({ "origin": origin })),
                Some(json!({"kind": origin, "name": null}))
            );
        }
        assert_eq!(turn(json!({ "origin": null })), None);
        assert_eq!(turn(json!({})), None);
    }
}
