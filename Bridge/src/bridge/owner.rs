use super::adk::{read_cookie, request_json};
use super::server::system_clock;
use super::state::{PairingRecord, atomic_write_private};
use axum::http::{HeaderMap, Method, StatusCode, header};
use serde::Deserialize;
use serde_json::{Value, json};
use std::fs::{self, OpenOptions};
use std::net::SocketAddr;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};
use tokio::time::{sleep, timeout};
use uuid::Uuid;

const SESSION: &str = "/api/user-session";
const PAIRINGS: &str = "/api/user-session/pairings";
const EXPIRED: &str =
    "소유자 세션이 만료되었거나 유효하지 않습니다. owner-session login을 실행해 주세요.";

fn cookie<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get_all(header::SET_COOKIE)
        .iter()
        .find_map(|value| {
            let (key, value) = value.to_str().ok()?.split(';').next()?.split_once('=')?;
            (key == name && !value.is_empty()).then_some(value)
        })
}

async fn session_request(
    base: &str,
    path: &str,
    data: Option<Value>,
    binding: Option<String>,
) -> Result<(HeaderMap, Value), String> {
    let mut headers = vec![("origin", base.trim_end_matches('/').to_owned())];
    if let Some(value) = binding {
        headers.push(("cookie", value));
    }
    let method = if data.is_some() {
        Method::POST
    } else {
        Method::GET
    };
    let (code, headers, body) = request_json(base, method, path, data, &headers, None)
        .await
        .map_err(|_| "AgentDesk 세션 요청에 실패했습니다.")?;
    if code == StatusCode::UNAUTHORIZED {
        return Err(EXPIRED.into());
    }
    if !code.is_success() {
        return Err(format!("AgentDesk 세션 요청 실패 (HTTP {code})"));
    }
    if path == SESSION && (body["authenticated"] != true || body["user"]["role"] != "owner") {
        return Err(EXPIRED.into());
    }
    Ok((headers, body))
}

async fn pair(base: &str) -> Result<String, String> {
    let (headers, mut body) = session_request(base, PAIRINGS, Some(json!({})), None).await?;
    let binding = format!(
        "adk_pairing={}",
        cookie(&headers, "adk_pairing").ok_or("페어링 쿠키가 없습니다.")?
    );
    let id: Uuid = serde_json::from_value(body["pairing"]["pairing_id"].take())
        .map_err(|_| "페어링 ID가 없습니다.")?;
    let path = format!("{PAIRINGS}/{id}");
    println!("Discord DM에서 승인 버튼을 눌러 주세요…");
    loop {
        let pairing = &body["pairing"];
        match pairing["state"].as_str() {
            Some("approved") => break,
            Some("pending") if pairing["dm_state"] == "failed" => {
                return Err("Discord DM 전송에 실패했습니다.".into());
            }
            Some("pending") => {}
            Some("rejected") => return Err("승인이 거절되었습니다.".into()),
            Some("expired") => return Err("페어링이 만료되었습니다.".into()),
            Some("consumed") => return Err("이미 사용한 페어링입니다.".into()),
            _ => return Err("잘못된 페어링 응답입니다.".into()),
        }
        sleep(Duration::from_secs(2)).await;
        (_, body) = session_request(base, &path, None, Some(binding.clone())).await?;
    }
    let (headers, _) =
        session_request(base, SESSION, Some(json!({"pairing_id":id})), Some(binding)).await?;
    cookie(&headers, "adk_user_session")
        .map(str::to_owned)
        .ok_or_else(|| "세션 쿠키가 없습니다.".into())
}

pub async fn login(base: &str, path: &Path, seconds: u64) -> Result<(), String> {
    let value = timeout(Duration::from_secs(seconds), pair(base))
        .await
        .map_err(|_| "승인 대기 시간이 초과되었습니다.")??;
    atomic_write_private(path, value.as_bytes())?;
    println!("소유자 세션을 저장했습니다.");
    Ok(())
}

async fn refresh(base: &str, path: &Path, value: &str) -> Result<(), String> {
    let (headers, _) = session_request(
        base,
        SESSION,
        None,
        Some(format!("adk_user_session={value}")),
    )
    .await?;
    if let Some(new) = cookie(&headers, "adk_user_session")
        && new != value
        && read_cookie(path).await.as_deref() == Some(value)
    {
        atomic_write_private(path, new.as_bytes())?;
    }
    Ok(())
}

pub async fn status(base: &str, path: &Path) -> Result<(), String> {
    let value = read_cookie(path)
        .await
        .ok_or("저장된 세션을 읽을 수 없습니다. owner-session login을 실행해 주세요.")?;
    refresh(base, path, &value).await?;
    println!("소유자 세션이 유효합니다.");
    Ok(())
}

const DAY: Duration = Duration::from_secs(86400);

fn claim_refresh(dir: &Path) -> std::io::Result<bool> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(dir.join("owner-session-last-check"))?;
    match file.try_lock() {
        Ok(()) => {}
        Err(std::fs::TryLockError::WouldBlock) => return Ok(false),
        Err(std::fs::TryLockError::Error(err)) => return Err(err),
    }
    let meta = file.metadata()?;
    if meta.len() != 0 && meta.modified()?.elapsed().unwrap_or_default() < DAY {
        return Ok(false);
    }
    file.set_len(1)?;
    file.set_modified(SystemTime::now())?;
    Ok(true)
}

pub async fn keepalive(base: String, path: PathBuf, dir: PathBuf) {
    let mut last_error = None;
    loop {
        if let Some(value) = read_cookie(&path).await {
            let result = match claim_refresh(&dir) {
                Ok(true) => Some(refresh(&base, &path, &value).await),
                Ok(false) => None,
                Err(_) => Some(Err("세션 갱신 시각을 기록할 수 없습니다.".to_owned())),
            };
            if let Some(result) = result {
                let error = result.err();
                if let Some(message) = &error
                    && error != last_error
                {
                    eprintln!("mobile-call-bridge: {message}");
                }
                last_error = error;
            }
        } else {
            last_error = None;
        }
        sleep(Duration::from_secs(60)).await;
    }
}

async fn owner_request(
    base: &str,
    token: &str,
    path: &str,
    data: Option<Value>,
) -> Result<Value, String> {
    let method = if data.is_some() {
        Method::POST
    } else {
        Method::GET
    };
    let (code, _, body) = request_json(
        base,
        method,
        &format!("/api/mobile-owner/v1/{path}"),
        data,
        &[],
        Some(token),
    )
    .await
    .map_err(|_| "브리지 소유자 API에 연결할 수 없습니다.")?;
    if !code.is_success() {
        return Err(format!("브리지 소유자 요청 실패 (HTTP {code})"));
    }
    Ok(body)
}

pub async fn approve(
    addr: SocketAddr,
    dir: &Path,
    code: &str,
    mut agents: Vec<String>,
) -> Result<(), String> {
    #[derive(Deserialize)]
    struct Snapshot {
        pairings: Vec<PairingRecord>,
    }
    let data = fs::read(dir.join("state.json")).map_err(|_| "state.json을 읽을 수 없습니다.")?;
    let snapshot: Snapshot =
        serde_json::from_slice(&data).map_err(|_| "잘못된 state.json입니다.")?;
    let now = system_clock()();
    let mut matches = snapshot
        .pairings
        .iter()
        .filter(|p| p.display_code == code && p.agents.is_none() && p.expires_at > now);
    let id = matches
        .next()
        .ok_or("일치하는 대기 중인 페어링이 없습니다.")?
        .pairing_id;
    if matches.next().is_some() {
        return Err("동일한 코드의 요청이 여러 개입니다. 다시 페어링해 주세요.".into());
    }
    let token = fs::read_to_string(dir.join("owner-token"))
        .map_err(|_| "owner-token을 읽을 수 없습니다.")?;
    let token = token.trim();
    if token.is_empty() {
        return Err("owner-token이 비어 있습니다.".into());
    }
    let base = format!("http://{addr}");
    if agents.is_empty() {
        let body = owner_request(&base, token, "agents", None).await?;
        agents = body["agents"]
            .as_array()
            .ok_or("에이전트 목록이 없습니다.")?
            .iter()
            .filter_map(|a| a["id"].as_str().map(str::to_owned))
            .collect();
    }
    if agents.is_empty() || agents.iter().any(|a| a.trim().is_empty()) {
        return Err("승인할 에이전트를 지정해 주세요.".into());
    }
    let path = format!("pairings/{}/approve", id.simple());
    let result = owner_request(
        &base,
        token,
        &path,
        Some(json!({"display_code":code, "agents":agents})),
    )
    .await?;
    if result["approved"] != true {
        return Err("기기 승인을 확인할 수 없습니다.".into());
    }
    println!("기기 페어링을 승인했습니다.");
    Ok(())
}
