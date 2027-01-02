use crate::control::goal::{GoalError, proxy_request, validate_goal};
use mobile_desk_control::proxy::{Refusal, TurnClaim, TurnHolder};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fmt;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::time::{Instant, sleep};
use uuid::Uuid;

const ASK_AGAIN: Duration = Duration::from_secs(2);
const MAX_TURN_BYTES: usize = 64;

pub fn unnamed_claim(call: bool) -> TurnClaim {
    TurnClaim {
        turn: Uuid::new_v4().to_string(),
        call,
        ..TurnClaim::default()
    }
}

pub fn named_claim(
    turn: Option<String>,
    agent: Option<&str>,
    task: Option<&str>,
    call: bool,
) -> Result<TurnClaim, String> {
    let turn = turn.unwrap_or_else(|| Uuid::new_v4().to_string());
    let plain = |byte: u8| byte.is_ascii_alphanumeric() || byte == b'-';
    if turn.is_empty() || turn.len() > MAX_TURN_BYTES || !turn.bytes().all(plain) {
        return Err("--turn must be up to 64 letters, digits or hyphens".to_owned());
    }
    let agent = match agent {
        Some(name) => validate_goal(name, &[]).map_err(|_| "--agent is not a usable name")?,
        None => String::new(),
    };
    let task = task.and_then(|task| validate_goal(task, &[]).ok());
    Ok(TurnClaim {
        turn,
        agent,
        task: task.unwrap_or_default(),
        call,
    })
}

fn held_for(holder: &TurnHolder) -> u64 {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    now.as_secs()
        .saturating_sub(u64::try_from(holder.since).unwrap_or_default())
}

fn holder_body(holder: &TurnHolder) -> Value {
    let mut body = json!(holder);
    if holder.since > 0 {
        body["for_seconds"] = json!(held_for(holder));
    } else if let Some(fields) = body.as_object_mut() {
        fields.remove("since");
    }
    body
}

fn who(holder: &TurnHolder) -> String {
    let name = match (holder.agent.as_str(), holder.call) {
        ("", true) => "a call on the phone".to_owned(),
        ("", false) => "a program that gave no name".to_owned(),
        (agent, true) => format!("{agent} in a call"),
        (agent, false) => agent.to_owned(),
    };
    if holder.task.is_empty() {
        name
    } else {
        format!("{name} for \"{}\"", holder.task)
    }
}

pub fn explain(refusal: &Refusal) -> String {
    match (refusal.error.as_str(), &refusal.holder) {
        ("busy", Some(holder)) if holder.since > 0 => format!(
            "the phone is used by {}, {} seconds so far; wait for your turn with `control-ctl turn take --wait <seconds>`",
            who(holder),
            held_for(holder)
        ),
        ("busy", Some(holder)) => format!("the phone goes to {} first", who(holder)),
        ("turn_stopped", _) => {
            "the user stopped this turn on the phone; take a new turn only when the user asks again"
                .to_owned()
        }
        ("control_paused", _) => "the user paused control from every Mac on the phone".to_owned(),
        (error, _) => format!("proxy error: {error}"),
    }
}

pub fn refusal_body(refusal: &Refusal) -> Value {
    let mut body = json!({ "ok": false, "code": refusal.error, "error": explain(refusal) });
    if let Some(holder) = &refusal.holder {
        body["holder"] = holder_body(holder);
    }
    if refusal.ahead > 0 {
        body["ahead"] = json!(refusal.ahead);
    }
    body
}

#[derive(Debug)]
pub enum TurnError {
    Refused(Refusal),
    Proxy(GoalError),
}

impl From<GoalError> for TurnError {
    fn from(error: GoalError) -> Self {
        Self::Proxy(error)
    }
}

impl fmt::Display for TurnError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Refused(refusal) => f.write_str(&explain(refusal)),
            Self::Proxy(error) => write!(f, "{error}"),
        }
    }
}

impl TurnError {
    pub fn body(&self) -> Value {
        match self {
            Self::Refused(refusal) => refusal_body(refusal),
            Self::Proxy(error) => json!({ "ok": false, "error": error.to_string() }),
        }
    }

    fn may_pass(&self) -> bool {
        match self {
            Self::Refused(refusal) => refusal.error == "busy",
            Self::Proxy(error) => matches!(error, GoalError::Transport(_)),
        }
    }
}

#[derive(Serialize)]
struct TurnRequest<'a> {
    op: &'static str,
    #[serde(flatten)]
    claim: &'a TurnClaim,
}

#[derive(Deserialize)]
struct TurnReply {
    #[serde(default)]
    released: bool,
    turn: Option<TurnHolder>,
}

async fn ask(
    addr: &str,
    token: &str,
    op: &'static str,
    claim: &TurnClaim,
) -> Result<TurnReply, TurnError> {
    let broken = |e: serde_json::Error| GoalError::Protocol(format!("invalid turn JSON: {e}"));
    let body = serde_json::to_vec(&TurnRequest { op, claim }).map_err(broken)?;
    let (status, reply) = proxy_request(addr, token, "POST /proxy/turn", Some(&body), "").await?;
    match status {
        200 => Ok(serde_json::from_str(&reply).map_err(broken)?),
        400 | 409 => Err(TurnError::Refused(
            serde_json::from_str(&reply).map_err(broken)?,
        )),
        404 => Err(GoalError::Protocol("update Mobile Desk on the phone".to_owned()).into()),
        other => Err(GoalError::Protocol(format!("unexpected HTTP status {other}")).into()),
    }
}

pub async fn take_turn(
    addr: &str,
    token: &str,
    claim: &TurnClaim,
    wait: Duration,
) -> Result<Value, TurnError> {
    let until = Instant::now() + wait;
    loop {
        let error = match ask(addr, token, "take", claim).await {
            Ok(reply) => {
                let mut body = holder_body(&reply.turn.unwrap_or_default());
                body["ok"] = json!(true);
                body["turn"] = json!(claim.turn);
                return Ok(body);
            }
            Err(error) => error,
        };
        let left = until.saturating_duration_since(Instant::now());
        if !error.may_pass() || left.is_zero() {
            if !wait.is_zero() {
                let _ = release_turn(addr, token, &claim.turn).await;
            }
            return Err(error);
        }
        sleep(ASK_AGAIN.min(left)).await;
    }
}

pub async fn release_turn(addr: &str, token: &str, turn: &str) -> Result<Value, TurnError> {
    let claim = TurnClaim {
        turn: turn.to_owned(),
        ..TurnClaim::default()
    };
    let reply = ask(addr, token, "release", &claim).await?;
    Ok(json!({ "ok": true, "released": reply.released }))
}

pub async fn turn_status(addr: &str, token: &str) -> Result<Value, TurnError> {
    #[derive(Deserialize)]
    struct Health {
        #[serde(default)]
        control_paused: bool,
        turn: Option<TurnHolder>,
        #[serde(default)]
        waiting: u32,
    }
    let (status, reply) = proxy_request(addr, token, "GET /proxy/health", None, "").await?;
    if status != 200 {
        return Err(GoalError::Protocol(format!("unexpected HTTP status {status}")).into());
    }
    let health: Health = serde_json::from_str(&reply)
        .map_err(|e| GoalError::Protocol(format!("invalid status JSON: {e}")))?;
    Ok(json!({
        "ok": true,
        "holder": health.turn.as_ref().map(holder_body),
        "waiting": health.waiting,
        "control_paused": health.control_paused,
    }))
}
