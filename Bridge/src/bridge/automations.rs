use crate::bridge::adk::AdkClient;
use crate::bridge::reply::Failure;
use axum::http::StatusCode;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::HashMap;

const MAX_PROMPT_BYTES: usize = 8192;
const MAX_URL_BYTES: usize = 2048;
const MAX_FILE_WATCH_INPUT_BYTES: usize = 2048;
const ORIGIN_CACHE_TTL_SECS: i64 = 900;
const ORIGIN_CACHE_MAX_ENTRIES: usize = 256;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AutomationItem {
    pub id: String,
    pub name: String,
    pub agent_id: String,
    pub trigger_kind: String,
    pub schedule_label: String,
    pub paused: bool,
    pub pause_reason: Option<String>,
    pub next_due_at: Option<String>,
    pub last_run_status: Option<String>,
    pub last_run_at: Option<String>,
    pub one_shot: bool,
    pub schedule: Option<String>,
    pub description: Option<String>,
    pub in_flight: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AutomationCapabilities {
    pub file_watch: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AutomationsListResponse {
    pub automations: Vec<AutomationItem>,
    pub capabilities: AutomationCapabilities,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateAutomationRequest {
    pub agent_id: String,
    pub trigger_kind: String,
    #[serde(default)]
    pub origin_id: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    pub prompt: String,
    #[serde(default)]
    pub schedule: Option<String>,
    #[serde(default)]
    pub next_due_at: Option<String>,
    #[serde(default)]
    pub one_shot: Option<bool>,
    #[serde(default)]
    pub from_contains: Option<String>,
    #[serde(default)]
    pub subject_contains: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub web_contains: Option<String>,
    #[serde(default)]
    pub web_status: Option<u16>,
    #[serde(default)]
    pub repo: Option<String>,
    #[serde(default)]
    pub run_id: Option<u64>,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub file_contains: Option<String>,
    #[serde(default)]
    pub check_interval: Option<String>,
    #[serde(default)]
    pub expires_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: Option<&'static str>,
}

impl ValidationError {
    pub const INVALID: Self = Self {
        status: StatusCode::BAD_REQUEST,
        code: "invalid_request",
        message: None,
    };

    pub const fn with_message(code: &'static str, message: &'static str) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            code,
            message: Some(message),
        }
    }

    pub fn into_body(self) -> (StatusCode, Value) {
        match self.message {
            Some(msg) => (self.status, json!({ "error": self.code, "message": msg })),
            None => (self.status, json!({ "error": self.code })),
        }
    }
}

#[derive(Debug, Default)]
pub struct AutomationOriginCache {
    entries: HashMap<(String, String), (i64, AutomationItem)>,
}

impl AutomationOriginCache {
    fn prune(&mut self, now: i64) {
        self.entries
            .retain(|_, (created_at, _)| now.saturating_sub(*created_at) <= ORIGIN_CACHE_TTL_SECS);
        while self.entries.len() >= ORIGIN_CACHE_MAX_ENTRIES {
            let oldest_key = self
                .entries
                .iter()
                .min_by_key(|(_, (created_at, _))| *created_at)
                .map(|(k, _)| k.clone());
            match oldest_key {
                Some(k) => {
                    self.entries.remove(&k);
                }
                None => break,
            }
        }
    }

    pub fn get(&mut self, device_key: &str, origin_id: &str, now: i64) -> Option<AutomationItem> {
        self.prune(now);
        self.entries
            .get(&(device_key.to_owned(), origin_id.to_owned()))
            .map(|(_, item)| item.clone())
    }

    pub fn insert(&mut self, device_key: &str, origin_id: &str, now: i64, item: AutomationItem) {
        self.prune(now);
        self.entries
            .insert((device_key.to_owned(), origin_id.to_owned()), (now, item));
    }
}

fn non_empty_str(val: Option<&Value>) -> Option<String> {
    val.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn flatten_single_line(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn escape_regex_literal(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if matches!(
            ch,
            '.' | '+' | '*' | '?' | '(' | ')' | '|' | '[' | ']' | '{' | '}' | '^' | '$' | '\\'
        ) {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

fn valid_text(value: &str, max_bytes: usize) -> bool {
    let trimmed = value.trim();
    !trimmed.is_empty() && value.len() <= max_bytes && !value.contains('\0')
}

fn valid_single_line_bounded(value: &str, max_bytes: usize) -> bool {
    valid_text(value, max_bytes) && !value.contains('\n') && !value.contains('\r')
}

fn valid_single_line(value: &str) -> bool {
    let trimmed = value.trim();
    !trimmed.is_empty() && !value.contains('\0') && !value.contains('\n') && !value.contains('\r')
}

fn valid_script_ref(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || !valid_single_line_bounded(trimmed, 256)
    {
        return None;
    }
    Some(trimmed)
}

pub fn valid_schedule_expr(raw: &str) -> bool {
    let trimmed = raw.trim();
    if !valid_single_line_bounded(trimmed, 128) {
        return false;
    }
    if let Some(rest) = trimmed.strip_prefix("@every ") {
        let dur = rest.trim();
        if dur.len() < 2 {
            return false;
        }
        let unit = dur.as_bytes()[dur.len() - 1];
        if !matches!(unit, b's' | b'm' | b'h' | b'd') {
            return false;
        }
        return dur[..dur.len() - 1]
            .parse::<u64>()
            .map(|n| n >= 1)
            .unwrap_or(false);
    }
    trimmed.split_whitespace().count() == 5
}

fn valid_rfc3339(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.len() < 20 || trimmed.len() > 64 || !trimmed.is_ascii() {
        return false;
    }
    let bytes = trimmed.as_bytes();
    let has_date = bytes[4] == b'-' && bytes[7] == b'-' && (bytes[10] == b'T' || bytes[10] == b't');
    if !has_date {
        return false;
    }
    let time_part = &trimmed[11..];
    time_part.contains(':')
        && (time_part.ends_with('Z')
            || time_part.ends_with('z')
            || time_part.contains('+')
            || time_part.contains('-'))
}

fn valid_https_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if !valid_single_line_bounded(trimmed, MAX_URL_BYTES)
        || trimmed.chars().any(char::is_whitespace)
    {
        return false;
    }
    let Some(prefix) = trimmed.get(..8) else {
        return false;
    };
    if !prefix.eq_ignore_ascii_case("https://") {
        return false;
    }
    let after_slashes = &trimmed[8..];
    let authority = after_slashes.split('/').next().unwrap_or("");
    !authority.is_empty() && !authority.contains('@')
}

fn valid_repo_slug(raw: &str) -> bool {
    let trimmed = raw.trim();
    if !valid_single_line_bounded(trimmed, 200) || trimmed.chars().any(char::is_whitespace) {
        return false;
    }
    let mut parts = trimmed.split('/');
    let Some(owner) = parts.next() else {
        return false;
    };
    let Some(repo) = parts.next() else {
        return false;
    };
    parts.next().is_none() && !owner.is_empty() && !repo.is_empty()
}

pub fn normalize_routine_id(raw: &str) -> Result<&str, Failure> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > 128
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(Failure::INVALID);
    }
    Ok(trimmed)
}

pub fn classify_trigger_kind(
    script_ref: Option<&str>,
    file_watch_script_ref: Option<&str>,
) -> &'static str {
    let Some(raw) = script_ref else {
        return "time";
    };
    let trimmed = raw.trim();
    if let Some(configured) = file_watch_script_ref.and_then(valid_script_ref)
        && trimmed == configured
    {
        return "file";
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.contains("watch-mail") {
        "mail"
    } else if lower.contains("watch-web") {
        "web"
    } else if lower.contains("watch-build") {
        "build"
    } else if lower.contains("watch-file") {
        "file"
    } else {
        "time"
    }
}

fn format_weekday_korean(token: &str) -> Option<&'static str> {
    match token {
        "0" | "7" => Some("일"),
        "1" => Some("월"),
        "2" => Some("화"),
        "3" => Some("수"),
        "4" => Some("목"),
        "5" => Some("금"),
        "6" => Some("토"),
        _ => None,
    }
}

pub fn format_schedule_label(
    schedule: Option<&str>,
    next_due_at: Option<&str>,
    trigger_kind: &str,
    one_shot: bool,
) -> String {
    if let Some(raw) = schedule.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(interval) = raw.strip_prefix("@every ").map(str::trim) {
            if let Some(days) = interval
                .strip_suffix('d')
                .and_then(|v| v.parse::<u64>().ok())
            {
                return format!("{days}일마다 확인");
            }
            if let Some(mins) = interval
                .strip_suffix('m')
                .and_then(|v| v.parse::<u64>().ok())
            {
                return format!("{mins}분마다 확인");
            }
            if let Some(hours) = interval
                .strip_suffix('h')
                .and_then(|v| v.parse::<u64>().ok())
            {
                return format!("{hours}시간마다 확인");
            }
            if let Some(secs) = interval
                .strip_suffix('s')
                .and_then(|v| v.parse::<u64>().ok())
            {
                return format!("{secs}초마다 확인");
            }
            return format!("{interval} 간격");
        }
        let fields: Vec<&str> = raw.split_whitespace().collect();
        if fields.len() == 5
            && let (Ok(min), Ok(hour)) = (fields[0].parse::<u32>(), fields[1].parse::<u32>())
            && min < 60
            && hour < 24
        {
            let hm = format!("{hour:02}:{min:02}");
            let dom = fields[2];
            let month = fields[3];
            let dow = fields[4];
            if dom == "*" && month == "*" {
                if dow == "*" {
                    return format!("매일 {hm}");
                }
                if dow == "1-5" {
                    return format!("평일 {hm}");
                }
                if dow == "0,6" || dow == "6,0" {
                    return format!("주말 {hm}");
                }
                let day_names: Vec<&str> =
                    dow.split(',').filter_map(format_weekday_korean).collect();
                if !day_names.is_empty() && day_names.len() == dow.split(',').count() {
                    return format!("매주 {} {hm}", day_names.join("·"));
                }
            } else if month == "*"
                && dow == "*"
                && let Ok(day) = dom.parse::<u32>()
                && (1..=31).contains(&day)
            {
                return format!("매월 {day}일 {hm}");
            }
        }
        return raw.to_owned();
    }
    if next_due_at.is_some() || one_shot {
        return "1회 예약".to_owned();
    }
    match trigger_kind {
        "mail" => "메일 도착 감시".to_owned(),
        "web" => "웹 변경 감시".to_owned(),
        "build" => "빌드 완료 감시".to_owned(),
        "file" => "파일 생성 감시".to_owned(),
        _ => "일정 미정".to_owned(),
    }
}

pub fn project_routine(raw: &Value, file_watch_script_ref: Option<&str>) -> Option<AutomationItem> {
    let status = non_empty_str(raw.get("status")).unwrap_or_else(|| "enabled".to_owned());
    if status == "detached" {
        return None;
    }
    let id = non_empty_str(raw.get("id"))?;
    let agent_id = non_empty_str(raw.get("agent_id"))?;
    let script_ref = non_empty_str(raw.get("script_ref")).or_else(|| {
        raw.get("runner")
            .and_then(|r| non_empty_str(r.get("script_ref")))
    });
    let trigger_kind =
        classify_trigger_kind(script_ref.as_deref(), file_watch_script_ref).to_owned();
    let name = non_empty_str(raw.get("name"))
        .or_else(|| non_empty_str(raw.get("description")))
        .or_else(|| non_empty_str(raw.get("script_description")))
        .unwrap_or_else(|| id.clone());
    let description = non_empty_str(raw.get("description"))
        .or_else(|| non_empty_str(raw.get("script_description")));
    let schedule = non_empty_str(raw.get("schedule"));
    let next_due_at = non_empty_str(raw.get("next_due_at"));
    let one_shot = raw
        .get("one_shot")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let paused = status == "paused";
    let pause_reason = non_empty_str(raw.get("pause_reason"));
    let in_flight = non_empty_str(raw.get("in_flight_run_id")).is_some();
    let last_run = raw.get("last_run");
    let last_run_status = last_run
        .and_then(|r| non_empty_str(r.get("status")))
        .or_else(|| non_empty_str(raw.get("last_result")));
    let last_run_at = non_empty_str(raw.get("last_run_at"))
        .or_else(|| last_run.and_then(|r| non_empty_str(r.get("started_at"))));
    let schedule_label = format_schedule_label(
        schedule.as_deref(),
        next_due_at.as_deref(),
        &trigger_kind,
        one_shot,
    );
    Some(AutomationItem {
        id,
        name,
        agent_id,
        trigger_kind,
        schedule_label,
        paused,
        pause_reason,
        next_due_at,
        last_run_status,
        last_run_at,
        one_shot,
        schedule,
        description,
        in_flight,
    })
}

pub fn project_routines(
    raw: &Value,
    allowed_agents: &[String],
    file_watch_script_ref: Option<&str>,
) -> AutomationsListResponse {
    let mut items: Vec<AutomationItem> = raw
        .get("routines")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| project_routine(v, file_watch_script_ref))
                .filter(|item| {
                    allowed_agents
                        .iter()
                        .any(|allowed| allowed == &item.agent_id)
                })
                .collect()
        })
        .unwrap_or_default();

    items.sort_by(|a, b| {
        a.paused
            .cmp(&b.paused)
            .then_with(|| b.in_flight.cmp(&a.in_flight))
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.id.cmp(&b.id))
    });

    AutomationsListResponse {
        automations: items,
        capabilities: AutomationCapabilities {
            file_watch: file_watch_script_ref.and_then(valid_script_ref).is_some(),
        },
    }
}

fn watch_instruction_name(name: Option<&str>, prompt: &str) -> String {
    let prompt_flat = flatten_single_line(prompt);
    match name.map(flatten_single_line).filter(|n| !n.is_empty()) {
        Some(title) if title != prompt_flat => format!("{title} — {prompt_flat}"),
        Some(title) => title,
        None => prompt_flat,
    }
}

pub fn build_create_routine_payload(
    req: &CreateAutomationRequest,
    file_watch_script_ref: Option<&str>,
) -> Result<Value, ValidationError> {
    if !valid_text(&req.prompt, MAX_PROMPT_BYTES) {
        return Err(ValidationError::INVALID);
    }
    if let Some(ref oid) = req.origin_id
        && !valid_single_line_bounded(oid, 128)
    {
        return Err(ValidationError::INVALID);
    }
    if let Some(ref exp) = req.expires_at
        && !exp.trim().is_empty()
        && !valid_rfc3339(exp)
    {
        return Err(ValidationError::INVALID);
    }
    let prompt = req.prompt.trim();
    let single_line_instruction = flatten_single_line(prompt);
    let display_name = req
        .name
        .as_deref()
        .map(flatten_single_line)
        .filter(|n| !n.is_empty());

    let mut payload = Map::new();
    payload.insert("agent_id".to_owned(), Value::String(req.agent_id.clone()));
    payload.insert(
        "execution_mode".to_owned(),
        Value::String("channel".to_owned()),
    );
    if !single_line_instruction.is_empty() {
        payload.insert(
            "description".to_owned(),
            Value::String(single_line_instruction.clone()),
        );
    }
    if let Some(ref exp) = req.expires_at {
        let trimmed = exp.trim();
        if !trimmed.is_empty() {
            payload.insert("expires_at".to_owned(), Value::String(trimmed.to_owned()));
        }
    }

    match req.trigger_kind.trim() {
        "time" => {
            let schedule = req
                .schedule
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let next_due_at = req
                .next_due_at
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if schedule.is_none() && next_due_at.is_none() {
                return Err(ValidationError::INVALID);
            }
            if let Some(sch) = schedule {
                if !valid_schedule_expr(sch) {
                    return Err(ValidationError::INVALID);
                }
                payload.insert("schedule".to_owned(), Value::String(sch.to_owned()));
            }
            if let Some(due) = next_due_at {
                if !valid_rfc3339(due) {
                    return Err(ValidationError::INVALID);
                }
                payload.insert("next_due_at".to_owned(), Value::String(due.to_owned()));
            }
            let one_shot = req.one_shot.unwrap_or(schedule.is_none());
            if one_shot {
                payload.insert("one_shot".to_owned(), Value::Bool(true));
            }
            payload.insert("prompt".to_owned(), Value::String(prompt.to_owned()));
            if let Some(name) = display_name {
                payload.insert("name".to_owned(), Value::String(name));
            }
            Ok(Value::Object(payload))
        }
        "mail" => {
            let from_contains = req
                .from_contains
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ValidationError::with_message(
                    "mail_condition_incomplete",
                    "메일 감시는 보낸이와 제목 조건을 모두 입력해야 합니다.",
                ))?;
            let subject_contains = req
                .subject_contains
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ValidationError::with_message(
                    "mail_condition_incomplete",
                    "메일 감시는 보낸이와 제목 조건을 모두 입력해야 합니다.",
                ))?;
            if !valid_single_line(from_contains) || !valid_single_line(subject_contains) {
                return Err(ValidationError::INVALID);
            }
            let mut check = Map::new();
            check.insert(
                "from_contains".to_owned(),
                Value::String(from_contains.to_owned()),
            );
            check.insert(
                "subject_contains".to_owned(),
                Value::String(subject_contains.to_owned()),
            );
            let interval = req
                .check_interval
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("@every 5m");
            if !valid_schedule_expr(interval) {
                return Err(ValidationError::INVALID);
            }
            payload.insert(
                "name".to_owned(),
                Value::String(watch_instruction_name(display_name.as_deref(), prompt)),
            );
            payload.insert(
                "script_ref".to_owned(),
                Value::String("builtin/watch-mail".to_owned()),
            );
            payload.insert("schedule".to_owned(), Value::String(interval.to_owned()));
            payload.insert("wake_on_check".to_owned(), Value::Bool(true));
            payload.insert("one_shot".to_owned(), Value::Bool(true));
            payload.insert("check_input".to_owned(), Value::Object(check));
            Ok(Value::Object(payload))
        }
        "web" => {
            let url = req
                .url
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ValidationError::INVALID)?;
            if !valid_https_url(url) {
                return Err(ValidationError::with_message(
                    "https_required",
                    "웹 감시는 https:// 주소만 지원합니다.",
                ));
            }
            let (expect, is_changed_mode) = if let Some(contains) = req
                .web_contains
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !valid_single_line(contains) {
                    return Err(ValidationError::INVALID);
                }
                (json!({ "contains": contains }), false)
            } else if let Some(status_code) = req.web_status {
                if !(100..=599).contains(&status_code) {
                    return Err(ValidationError::INVALID);
                }
                (json!({ "status": status_code }), false)
            } else {
                (json!({ "changed": true }), true)
            };
            let one_shot = req.one_shot.unwrap_or(true);
            if is_changed_mode && !one_shot {
                return Err(ValidationError::with_message(
                    "web_changed_requires_one_shot",
                    "내용 변화 감시는 1회 실행만 지원합니다.",
                ));
            }
            let interval = req
                .check_interval
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("@every 5m");
            if !valid_schedule_expr(interval) {
                return Err(ValidationError::INVALID);
            }
            payload.insert(
                "name".to_owned(),
                Value::String(watch_instruction_name(display_name.as_deref(), prompt)),
            );
            payload.insert(
                "script_ref".to_owned(),
                Value::String("builtin/watch-web".to_owned()),
            );
            payload.insert("schedule".to_owned(), Value::String(interval.to_owned()));
            payload.insert("wake_on_check".to_owned(), Value::Bool(true));
            payload.insert("one_shot".to_owned(), Value::Bool(one_shot));
            payload.insert(
                "check_input".to_owned(),
                json!({ "url": url, "expect": expect }),
            );
            Ok(Value::Object(payload))
        }
        "build" => {
            let repo = req
                .repo
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ValidationError::INVALID)?;
            if !valid_repo_slug(repo) {
                return Err(ValidationError::INVALID);
            }
            let run_id = req
                .run_id
                .filter(|id| *id >= 1)
                .ok_or(ValidationError::INVALID)?;
            let interval = req
                .check_interval
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("@every 5m");
            if !valid_schedule_expr(interval) {
                return Err(ValidationError::INVALID);
            }
            payload.insert(
                "name".to_owned(),
                Value::String(watch_instruction_name(display_name.as_deref(), prompt)),
            );
            payload.insert(
                "script_ref".to_owned(),
                Value::String("builtin/watch-build".to_owned()),
            );
            payload.insert("schedule".to_owned(), Value::String(interval.to_owned()));
            payload.insert("wake_on_check".to_owned(), Value::Bool(true));
            payload.insert("one_shot".to_owned(), Value::Bool(true));
            payload.insert(
                "check_input".to_owned(),
                json!({ "repo": repo, "run_id": run_id }),
            );
            Ok(Value::Object(payload))
        }
        "file" => {
            let script_ref = file_watch_script_ref.and_then(valid_script_ref).ok_or(
                ValidationError::with_message(
                    "file_watch_unconfigured",
                    "파일 감시 스크립트가 Mac 브리지에 설정되지 않았습니다.",
                ),
            )?;
            let path = req
                .path
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ValidationError::INVALID)?;
            if !valid_single_line(path) {
                return Err(ValidationError::INVALID);
            }
            let mut check = Map::new();
            check.insert("path".to_owned(), Value::String(path.to_owned()));
            check.insert("todo".to_owned(), Value::String(prompt.to_owned()));
            if let Some(contains) = req
                .file_contains
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !valid_single_line(contains) {
                    return Err(ValidationError::INVALID);
                }
                check.insert(
                    "contains".to_owned(),
                    Value::String(escape_regex_literal(contains)),
                );
            }
            let check_val = Value::Object(check);
            let encoded_len = serde_json::to_vec(&check_val)
                .map(|v| v.len())
                .unwrap_or(usize::MAX);
            if encoded_len > MAX_FILE_WATCH_INPUT_BYTES {
                return Err(ValidationError::with_message(
                    "file_watch_input_too_large",
                    "파일 감시 조건(경로·지시·문구)은 2,048바이트 이하만 등록할 수 있습니다.",
                ));
            }
            let interval = req
                .check_interval
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("@every 1m");
            if !valid_schedule_expr(interval) {
                return Err(ValidationError::INVALID);
            }
            let one_shot = req.one_shot.unwrap_or(true);
            payload.insert(
                "name".to_owned(),
                Value::String(display_name.unwrap_or_else(|| single_line_instruction.clone())),
            );
            payload.insert(
                "script_ref".to_owned(),
                Value::String(script_ref.to_owned()),
            );
            payload.insert("schedule".to_owned(), Value::String(interval.to_owned()));
            payload.insert("wake_on_check".to_owned(), Value::Bool(true));
            payload.insert("one_shot".to_owned(), Value::Bool(one_shot));
            payload.insert("check_input".to_owned(), check_val);
            Ok(Value::Object(payload))
        }
        _ => Err(ValidationError::INVALID),
    }
}

pub async fn verify_routine_access(
    adk: &AdkClient,
    routine_id: &str,
    allowed_agents: &[String],
) -> Result<Value, Failure> {
    let (status, body) = adk.fetch_routines().await.map_err(|_| Failure::UPSTREAM)?;
    if !status.is_success() {
        return Err(Failure::UPSTREAM);
    }
    let found = body
        .get("routines")
        .and_then(Value::as_array)
        .and_then(|arr| {
            arr.iter().find(|item| {
                non_empty_str(item.get("id")).as_deref() == Some(routine_id)
                    && non_empty_str(item.get("status")).as_deref() != Some("detached")
            })
        })
        .cloned()
        .ok_or(Failure::NOT_FOUND)?;
    let agent_id = non_empty_str(found.get("agent_id")).ok_or(Failure::NOT_FOUND)?;
    if !allowed_agents.iter().any(|allowed| allowed == &agent_id) {
        return Err(Failure::NOT_FOUND);
    }
    Ok(found)
}

pub fn extract_routine_from_response(resp_body: &Value) -> Option<&Value> {
    resp_body
        .get("routine")
        .filter(|v| v.is_object())
        .or_else(|| {
            if resp_body.get("id").is_some() {
                Some(resp_body)
            } else {
                None
            }
        })
}

pub fn map_upstream_error(status: StatusCode, body: Value) -> (StatusCode, Value) {
    match status {
        StatusCode::UNPROCESSABLE_ENTITY => (StatusCode::BAD_REQUEST, body),
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => (
            StatusCode::BAD_GATEWAY,
            json!({
                "error": "upstream_auth_failed",
                "message": "AgentDesk 인증에 실패했습니다. Mac 브리지 토큰 설정을 확인하세요."
            }),
        ),
        _ => (status, body),
    }
}
