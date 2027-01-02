use base64::{Engine as _, engine::general_purpose::STANDARD};
use mobile_call_bridge::control::apns::{
    ApnsClient, ApnsConfig, ApnsEnvironment, ApnsKeySource, token_hash_hex,
};
use mobile_call_bridge::control::goal_daemon::{
    GoalDaemon, GoalDaemonReply, GoalDaemonRequest, GoalTimings, run_on_daemon,
    send_goal_daemon_request,
};
use mobile_call_bridge::control::session::{DeviceCommand, DeviceHandle, DeviceRequest};
use mobile_desk_control::proxy::TurnClaim;
use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

#[path = "support/phone.rs"]
mod phone;
use phone::{FakeLine, FakePhone};

const CHECK: Duration = Duration::from_millis(40);
const OLD_GRACE: Duration = Duration::from_millis(100);
const GIVE_UP: Duration = Duration::from_millis(600);
const HOLD: Duration = Duration::from_millis(1200);

#[derive(Default)]
struct World {
    closed: bool,
    paused: bool,
    call_active: bool,
    activity_token: String,
    keep_ended_token: bool,
    token_checks: usize,
    shown: Vec<String>,
    clears: usize,
    lost_clears: usize,
    pushes: Vec<(String, String, u16)>,
    refuse: Vec<(&'static str, u16)>,
}

impl World {
    fn connections(&self) -> usize {
        self.token_checks + self.shown.len() + self.clears
    }

    fn sent(&self, event: &str) -> Vec<&str> {
        let accepted = self
            .pushes
            .iter()
            .filter(|(e, _, s)| e == event && *s == 200);
        accepted.map(|(_, goal, _)| goal.as_str()).collect()
    }

    fn tokens(&self) -> (u16, Value) {
        let error = match (self.paused, self.closed) {
            (true, _) => Some("control_paused"),
            (_, true) => Some("not_owner"),
            _ => None,
        };
        let mut body = json!({
            "environment": "sandbox",
            "bundle_id": "org.example.mobiledesk",
            "activity_push_token": self.activity_token,
        });
        match error {
            Some(error) => body["error"] = json!(error),
            None => {
                body["push_to_start_token"] = json!("ab".repeat(32));
                body["call_active"] = json!(self.call_active);
            }
        }
        (if error.is_some() { 409 } else { 200 }, body)
    }

    fn goal(&mut self, request: &Value) -> Option<(u16, Value)> {
        if request["clear"] == json!(true) {
            self.clears += 1;
            if self.lost_clears > 0 {
                self.lost_clears -= 1;
                return None;
            }
        } else {
            self.shown.push(request["goal"].as_str().unwrap().into());
        }
        Some(if self.closed {
            (
                409,
                json!({ "ok": false, "error": "not_owner", "footprint": 1, "peak_footprint": 1 }),
            )
        } else {
            (
                200,
                json!({ "ok": true, "footprint": 1, "peak_footprint": 1 }),
            )
        })
    }

    fn push(&mut self, body: &Value) -> u16 {
        let event = body["aps"]["event"].as_str().unwrap().to_owned();
        let goal = body["aps"]["content-state"]["goalText"].as_str().unwrap();
        let refused = self.refuse.iter().position(|(e, _)| *e == event);
        let status = refused.map_or(200, |at| self.refuse.remove(at).1);
        self.pushes.push((event, goal.to_owned(), status));
        status
    }
}

async fn read_request(socket: &mut TcpStream) -> (String, Value) {
    let mut raw = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let count = socket.read(&mut chunk).await.unwrap_or(0);
        raw.extend_from_slice(&chunk[..count]);
        let text = String::from_utf8_lossy(&raw);
        if let Some((head, body)) = text.split_once("\r\n\r\n") {
            let length = head.lines().find_map(|line| {
                let (name, value) = line.split_once(':')?;
                name.eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse::<usize>().unwrap())
            });
            if body.len() >= length.unwrap_or(0) {
                let body = serde_json::from_str(body).unwrap_or(Value::Null);
                return (head.to_owned(), body);
            }
        }
        if count == 0 {
            return (String::new(), Value::Null);
        }
    }
}

async fn serve_world(world: Arc<Mutex<World>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let world = world.clone();
            tokio::spawn(async move {
                let (head, request) = read_request(&mut socket).await;
                let reply = {
                    let mut world = world.lock().unwrap();
                    if head.starts_with("GET /proxy/activity-tokens") {
                        world.token_checks += 1;
                        if !world.keep_ended_token && !world.activity_token.is_empty() {
                            let hash = token_hash_hex(&world.activity_token);
                            let header = format!("X-Ended-Activity: {hash}");
                            if head.lines().any(|line| line == header) {
                                world.activity_token.clear();
                            }
                        }
                        Some(world.tokens())
                    } else if head.starts_with("POST /proxy/goal") {
                        world.goal(&request)
                    } else if head.starts_with("POST /3/device/") {
                        Some((world.push(&request), json!({})))
                    } else {
                        None
                    }
                };
                if let Some((status, body)) = reply {
                    let body = body.to_string();
                    let reply = format!(
                        "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(reply.as_bytes()).await;
                }
            });
        }
    });
    addr
}

struct Desk {
    world: Arc<Mutex<World>>,
    addr: String,
    sock: PathBuf,
    _dir: TempDir,
    server: tokio::task::JoinHandle<Result<(), String>>,
}

impl Desk {
    async fn start() -> Self {
        Self::with(GoalTimings {
            min_update_interval: Duration::from_millis(1),
            health_poll: CHECK,
            disconnect_grace: OLD_GRACE,
            token_fallback: Duration::from_millis(150),
            token_retry: Duration::from_millis(10),
            start_give_up: GIVE_UP,
            pause_hold: HOLD,
            turn_hold: HOLD / 4,
        })
        .await
    }

    async fn with(timings: GoalTimings) -> Self {
        let world = Arc::new(Mutex::new(World::default()));
        let addr = serve_world(world.clone()).await;
        Self::launch(world, addr, timings).await
    }

    async fn launch(world: Arc<Mutex<World>>, addr: String, timings: GoalTimings) -> Self {
        let pkcs8 =
            EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &SystemRandom::new())
                .unwrap();
        let (begin, end) = ("-----BEGIN ", "-----END ");
        let key = STANDARD.encode(pkcs8.as_ref());
        let apns = ApnsClient::new(ApnsConfig {
            key_source: ApnsKeySource::PemMemory(format!(
                "{begin}PRIVATE KEY-----\n{key}\n{end}PRIVATE KEY-----\n"
            )),
            key_id: "KEY1234567".into(),
            team_id: "TEAM123456".into(),
            bundle_id: None,
            environment: ApnsEnvironment::Sandbox,
            base_url: Some(format!("http://{addr}")),
        })
        .unwrap();
        let dir = TempDir::new_in("/tmp").unwrap();
        let sock = dir.path().join("goal.sock");
        let daemon = GoalDaemon::new(addr.clone(), "tok".into(), Some(apns), timings);
        let phone = FakePhone::with_fields(["a", "b"]).shared();
        let device = DeviceHandle::spawn(FakeLine(phone), Duration::from_secs(60));
        let served = sock.clone();
        let server = tokio::spawn(async move { daemon.serve(&served, Some(device)).await });
        while tokio::net::UnixStream::connect(&sock).await.is_err() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Self {
            world,
            addr,
            sock,
            _dir: dir,
            server,
        }
    }

    fn see<T>(&self, look: impl FnOnce(&mut World) -> T) -> T {
        look(&mut self.world.lock().unwrap())
    }

    async fn until(&self, what: &str, met: impl Fn(&World) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !self.see(|world| met(world)) {
            assert!(Instant::now() < deadline, "never happened: {what}");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    async fn stays_quiet(&self, time: Duration) {
        let before = self.see(|world| world.connections());
        tokio::time::sleep(time).await;
        assert_eq!(self.see(|world| world.connections()), before);
    }

    async fn goes_quiet(&self) {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut before = self.see(|world| world.connections());
        loop {
            tokio::time::sleep(CHECK * 5).await;
            let now = self.see(|world| world.connections());
            if now == before {
                return;
            }
            assert!(Instant::now() < deadline, "still connecting: {now}");
            before = now;
        }
    }

    async fn ask(&self, request: GoalDaemonRequest) -> GoalDaemonReply {
        send_goal_daemon_request(&self.sock, &request)
            .await
            .unwrap()
    }

    async fn set(&self, goal: &str) -> GoalDaemonReply {
        let goal = goal.to_owned();
        self.ask(GoalDaemonRequest::Set { goal, wait: true }).await
    }

    async fn clear(&self) -> GoalDaemonReply {
        self.ask(GoalDaemonRequest::Clear { wait: true }).await
    }

    async fn goal_is_active(&self) -> bool {
        self.ask(GoalDaemonRequest::Status).await.event.is_some()
    }

    fn token_arrives(&self) {
        self.see(|world| world.activity_token = "cd".repeat(32));
    }

    async fn show(&self, goal: &str) {
        assert_eq!(self.set(goal).await.event.as_deref(), Some("start"));
        self.token_arrives();
        let checks = self.see(|world| world.token_checks);
        self.until("the token is read", |world| {
            world.token_checks >= checks + 2
        })
        .await;
    }

    async fn agent_pauses(&self) {
        let checks = self.see(|world| {
            world.closed = true;
            world.token_checks
        });
        self.until("the closed connection is seen", |world| {
            world.token_checks > checks
        })
        .await;
        tokio::time::sleep(CHECK / 2).await;
    }
}

#[tokio::test]
async fn a_restarted_daemon_starts_a_new_goal_after_clear() {
    for keep in [true, false] {
        let desk = Desk::start().await;
        desk.see(|world| world.keep_ended_token = keep);
        desk.show("Weather").await;
        assert_eq!(desk.clear().await.cleared, Some(true));
        desk.see(|world| assert_eq!(world.activity_token.is_empty(), !keep));
        assert!(desk.ask(GoalDaemonRequest::Stop).await.ok);
        desk.server.await.unwrap().unwrap();

        let next = Desk::launch(desk.world, desk.addr, GoalTimings::default()).await;
        assert_eq!(next.set("Alarm").await.event.as_deref(), Some("start"));
        next.see(|world| {
            assert_eq!(world.sent("start"), ["Weather", "Alarm"]);
            assert!(world.sent("update").is_empty());
            assert_eq!(world.sent("end").len(), if keep { 2 } else { 1 });
        });
    }
}

#[tokio::test]
async fn a_dropped_start_stops_connecting_after_the_goal_is_cleared() {
    for closed in [false, true] {
        let desk = Desk::start().await;
        desk.set("Weather").await;
        desk.see(|world| world.closed = closed);
        desk.clear().await;
        let after_clear = desk.see(|world| world.connections());
        desk.goes_quiet().await;
        let waited = desk.see(|world| world.connections()) - after_clear;
        assert!((1..=17).contains(&waited), "{waited} connections");
        desk.stays_quiet(HOLD).await;
        assert_eq!(desk.see(|world| world.clears), 2);
        assert_eq!(desk.see(|world| world.pushes.len()), 1);
        assert!(!desk.goal_is_active().await);
    }
}

#[tokio::test]
async fn a_dropped_start_stops_connecting_while_the_goal_stays() {
    let desk = Desk::start().await;
    desk.set("Weather").await;
    desk.goes_quiet().await;
    desk.stays_quiet(HOLD).await;
    desk.see(|world| {
        assert_eq!(world.shown, ["Weather"]);
        assert_eq!(world.pushes.len(), 1);
    });
    assert!(desk.goal_is_active().await);

    assert_eq!(desk.set("Weather").await.event.as_deref(), Some("start"));
}

#[tokio::test]
async fn a_late_start_is_ended_after_the_connection_closed() {
    for stop in [
        |world: &mut World| world.closed = true,
        |world: &mut World| world.paused = true,
    ] {
        let desk = Desk::start().await;
        desk.set("Weather").await;
        assert_eq!(
            desk.clear().await.warning.as_deref(),
            Some("activity_end_deferred")
        );
        desk.see(stop);
        tokio::time::sleep(CHECK * 4).await;
        desk.token_arrives();
        desk.until("the late activity ends", |world| {
            world.sent("end").len() == 1 && world.activity_token.is_empty()
        })
        .await;
        desk.stays_quiet(GIVE_UP).await;
        desk.see(|world| assert_eq!(world.pushes.len(), 2));
    }
}

#[tokio::test]
async fn clear_ends_the_goal_after_the_connection_closed() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.agent_pauses().await;
    assert_eq!(desk.clear().await.cleared, Some(true));
    desk.see(|world| assert_eq!(world.sent("end").len(), 1));
    desk.stays_quiet(CHECK * 4).await;
}

#[tokio::test]
async fn a_long_pause_keeps_the_same_live_activity() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.agent_pauses().await;
    desk.stays_quiet(OLD_GRACE * 4).await;

    assert_eq!(
        desk.set("Weather").await.error.as_deref(),
        Some("not_owner")
    );
    desk.see(|world| world.closed = false);
    assert_eq!(desk.set("Weather").await.event.as_deref(), Some("update"));
    assert_eq!(
        desk.set("Weather").await.event.as_deref(),
        Some("coalesced")
    );
    desk.agent_pauses().await;
    desk.stays_quiet(OLD_GRACE * 4).await;
    desk.see(|world| world.closed = false);
    assert_eq!(desk.set("Alarm").await.event.as_deref(), Some("update"));
    desk.see(|world| {
        assert_eq!(world.sent("start"), ["Weather"]);
        assert_eq!(world.sent("update"), ["Weather", "Alarm"]);
        assert!(world.sent("end").is_empty());
    });

    desk.agent_pauses().await;
    desk.until("the hold ends and the phone retires the token", |world| {
        world.activity_token.is_empty()
    })
    .await;
    desk.stays_quiet(CHECK * 4).await;
    desk.see(|world| assert_eq!(world.sent("end").len(), 1));
}

#[tokio::test]
async fn control_without_a_goal_restarts_the_hold() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.agent_pauses().await;
    tokio::time::sleep(HOLD / 2).await;
    let request = DeviceRequest {
        id: "one".into(),
        proxy_addr: desk.addr.clone(),
        in_call: false,
        goal: None,
        turn: None,
        command: DeviceCommand::Display,
    };
    assert!(run_on_daemon(&desk.sock, request).await.unwrap().is_ok());
    tokio::time::sleep(HOLD * 3 / 4).await;
    desk.see(|world| assert!(world.sent("end").is_empty()));
    desk.until("the hold ends", |world| world.sent("end").len() == 1)
        .await;
}

#[tokio::test]
async fn the_goal_of_a_lost_turn_ends_sooner() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    let request = DeviceRequest {
        id: "one".into(),
        proxy_addr: desk.addr.clone(),
        in_call: false,
        goal: None,
        turn: Some(TurnClaim {
            turn: "turn-1".into(),
            ..TurnClaim::default()
        }),
        command: DeviceCommand::Display,
    };
    assert!(run_on_daemon(&desk.sock, request).await.unwrap().is_ok());
    desk.agent_pauses().await;
    let paused = Instant::now();
    desk.until("the hold ends", |world| world.sent("end").len() == 1)
        .await;
    assert!(paused.elapsed() < HOLD * 3 / 4);
}

#[tokio::test]
async fn a_goal_the_phone_removed_during_a_pause_is_started_again() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.agent_pauses().await;
    desk.see(|world| {
        world.closed = false;
        world.refuse.push(("update", 410));
    });
    assert_eq!(desk.set("Weather").await.event.as_deref(), Some("start"));
    desk.see(|world| assert!(world.activity_token.is_empty()));
}

#[tokio::test]
async fn the_phone_clearing_a_dismissed_activity_invalidates_the_cached_token() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.see(|world| world.activity_token.clear());
    assert_eq!(desk.set("Alarm").await.event.as_deref(), Some("start"));
    desk.see(|world| assert!(world.sent("update").is_empty()));
}

#[tokio::test]
async fn clear_ends_a_background_goal_when_its_token_arrives_after_the_reply() {
    let desk = Desk::with(GoalTimings::default()).await;
    assert_eq!(desk.set("Weather").await.event.as_deref(), Some("start"));
    tokio::time::timeout(Duration::from_secs(10), async {
        assert_eq!(
            desk.clear().await.warning.as_deref(),
            Some("activity_end_deferred")
        );
        desk.token_arrives();
        desk.until("the late token is retired", |world| {
            world.activity_token.is_empty()
        })
        .await;
    })
    .await
    .expect("the goal should end within ten seconds");
    desk.see(|world| assert_eq!(world.sent("end").len(), 1));
}

#[tokio::test]
async fn a_start_that_arrives_during_a_pause_shows_the_latest_goal() {
    let desk = Desk::start().await;
    desk.set("Weather").await;
    desk.set("Alarm").await;
    desk.see(|world| world.closed = true);
    tokio::time::sleep(OLD_GRACE * 2).await;
    desk.token_arrives();
    desk.until("the latest goal is shown", |world| {
        world.sent("update") == ["Alarm"]
    })
    .await;
    tokio::time::sleep(CHECK * 2).await;
    desk.stays_quiet(OLD_GRACE * 2).await;
    desk.see(|world| assert_eq!(world.pushes.len(), 2));
}

#[tokio::test]
async fn a_new_goal_before_the_late_start_reuses_it() {
    let desk = Desk::start().await;
    desk.set("Weather").await;
    desk.clear().await;
    desk.set("Alarm").await;
    desk.token_arrives();
    desk.until("the new goal is shown", |world| {
        world.sent("update") == ["Alarm"]
    })
    .await;
    tokio::time::sleep(CHECK * 3).await;
    desk.see(|world| assert_eq!(world.pushes.len(), 2));
}

#[tokio::test]
async fn a_failed_end_is_retried_without_connecting_to_the_phone() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.see(|world| world.refuse = vec![("end", 503); 3]);
    assert_eq!(desk.clear().await.cleared, Some(false));
    let before = desk.see(|world| {
        assert!(!world.activity_token.is_empty());
        world.connections()
    });
    desk.until("the successful retry retires the token", |world| {
        world.activity_token.is_empty()
    })
    .await;
    desk.stays_quiet(CHECK * 4).await;
    desk.see(|world| {
        assert_eq!(world.connections(), before + 1);
        assert_eq!(world.sent("end").len(), 1);
        assert_eq!(world.pushes.len(), 5);
    });
}

#[tokio::test]
async fn a_late_activity_replaces_the_notification_even_if_clearing_it_fails_once() {
    let desk = Desk::start().await;
    desk.set("Weather").await;
    desk.until("the notification is shown", |world| world.shown.len() == 1)
        .await;
    let clears = desk.see(|world| {
        world.lost_clears = 1;
        world.clears
    });
    desk.token_arrives();
    desk.until("the clear is repeated", |world| world.clears == clears + 2)
        .await;
    tokio::time::sleep(CHECK * 4).await;
    desk.see(|world| {
        assert_eq!(world.clears, clears + 2);
        assert_eq!(world.shown, ["Weather"]);
        assert_eq!(world.pushes.len(), 1);
    });
}

#[tokio::test]
async fn a_call_still_ends_the_goal_at_once() {
    let desk = Desk::start().await;
    desk.show("Weather").await;
    desk.see(|world| world.call_active = true);
    desk.until("the goal ends", |world| world.sent("end").len() == 1)
        .await;
    tokio::time::sleep(CHECK).await;
    desk.stays_quiet(CHECK * 4).await;
}
