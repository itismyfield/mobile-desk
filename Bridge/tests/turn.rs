use mobile_call_bridge::control::batch::{BatchError, BatchInput};
use mobile_call_bridge::control::device::LiveDeviceSession;
use mobile_call_bridge::control::goal_daemon::{GoalDaemon, GoalTimings};
use mobile_call_bridge::control::session::{
    CommandResult, DeviceCommand, DeviceHandle, DeviceRequest,
};
use mobile_desk_control::proxy::{Refusal, TurnClaim};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, UnixStream};

#[path = "support/phone.rs"]
mod phone;
use phone::{FakeLine, FakePhone, PhoneState};

const LONG: Duration = Duration::from_secs(60);

fn wire(name: &str) -> Value {
    let all: Value = serde_json::from_str(include_str!("fixtures/turn.json")).unwrap();
    all[name].clone()
}

fn claim(turn: &str, call: bool) -> TurnClaim {
    TurnClaim {
        turn: turn.into(),
        agent: format!("agent of {turn}"),
        task: String::new(),
        call,
    }
}

fn refused(name: &str) -> BatchError {
    let refusal: Refusal = serde_json::from_value(wire(name)).unwrap();
    BatchError::Refused(Box::new(refusal))
}

struct Resident {
    phone: Arc<Mutex<PhoneState>>,
    device: DeviceHandle,
}

impl Resident {
    fn start() -> Self {
        let phone = FakePhone::with_fields(["검색", "메모"]).shared();
        let device = DeviceHandle::spawn(FakeLine(phone.clone()), LONG);
        Self { phone, device }
    }

    async fn tap(&self, turn: Option<TurnClaim>) -> CommandResult {
        let actions = json!([{ "op": "tap", "x": 500.0, "y": 100.0 }]);
        let input: BatchInput = serde_json::from_value(actions).unwrap();
        let request = DeviceRequest {
            id: uuid::Uuid::new_v4().to_string(),
            proxy_addr: "127.0.0.1:1".into(),
            in_call: turn.as_ref().is_some_and(|turn| turn.call),
            goal: None,
            turn,
            command: DeviceCommand::Batch {
                spec: input.into_spec(),
                full: false,
                screenshot: None,
            },
        };
        self.device.run(request, || {}).await
    }

    fn counts(&self) -> (usize, usize, usize) {
        let phone = self.phone.lock().unwrap();
        (phone.taps(), phone.connections, phone.goodbyes)
    }
}

#[tokio::test]
async fn a_retried_attachment_keeps_the_call_turn_and_reports_the_holder() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let expected = wire("attach_in_call");
    let claim: TurnClaim = serde_json::from_value(expected.clone()).unwrap();
    let relay = async {
        for attempt in 1..=2 {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut line = String::new();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            assert_eq!(serde_json::from_str::<Value>(&line).unwrap(), expected);
            if attempt == 2 {
                let reply = format!("{}\n", wire("busy"));
                stream.write_all(reply.as_bytes()).await.unwrap();
            }
        }
    };
    let connect = LiveDeviceSession::connect_proxy(&addr, "session", &claim);
    let (result, ()) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(connect, relay)
    })
    .await
    .expect("both connection attempts should finish");
    assert_eq!(result.err(), Some(refused("busy")));
}

#[tokio::test(start_paused = true)]
async fn replacing_a_silent_connection_reuses_the_same_named_turn() {
    let resident = Resident::start();
    let turn = claim("a", false);
    resident.tap(Some(turn.clone())).await.unwrap();
    resident.phone.lock().unwrap().silent = true;
    resident.tap(Some(turn.clone())).await.unwrap();
    assert_eq!(resident.phone.lock().unwrap().claims, [turn.clone(), turn]);
    assert_eq!(resident.counts(), (2, 2, 0));
}

#[tokio::test]
async fn two_agents_on_one_resident_program_do_not_share_a_connection() {
    let resident = Resident::start();
    resident.tap(Some(claim("a", false))).await.unwrap();
    let busy = refused("busy");
    resident
        .phone
        .lock()
        .unwrap()
        .connect_errors
        .push_back(busy);
    let body = resident.tap(Some(claim("b", false))).await.unwrap_err();
    assert_eq!(body["code"], "busy");
    assert_eq!(body["holder"]["agent"], "desk");
    assert_eq!(body["holder"]["task"], "Check the weather");
    assert!(body["holder"]["for_seconds"].as_u64().unwrap() > 0);
    assert_eq!(body["ahead"], 1);
    assert_eq!(resident.counts(), (1, 1, 0));

    let body = resident.tap(Some(claim("a", false))).await.unwrap();
    assert!(body["screen"]["changes_since"].is_u64(), "{body}");
    assert_eq!(resident.counts(), (2, 1, 0));

    let body = resident.tap(Some(claim("b", false))).await.unwrap();
    assert!(body["screen"].get("elements").is_some(), "{body}");
    assert_eq!(resident.counts(), (3, 2, 1));
    let phone = resident.phone.lock().unwrap();
    let turns: Vec<&str> = phone.claims.iter().map(|c| c.turn.as_str()).collect();
    assert_eq!(turns, ["a", "b", "b"]);
}

#[tokio::test]
async fn a_call_closes_an_idle_connection_before_it_asks() {
    let resident = Resident::start();
    resident.tap(Some(claim("a", false))).await.unwrap();
    let busy = refused("busy");
    resident
        .phone
        .lock()
        .unwrap()
        .connect_errors
        .push_back(busy);
    resident.tap(Some(claim("call", true))).await.unwrap_err();
    assert_eq!(resident.counts(), (1, 1, 1));
}

#[tokio::test]
async fn commands_without_a_turn_share_one_number() {
    let resident = Resident::start();
    resident.tap(None).await.unwrap();
    resident.phone.lock().unwrap().lost = true;
    resident.tap(None).await.unwrap();
    let phone = resident.phone.lock().unwrap();
    assert_eq!(phone.claims.len(), 2);
    assert_eq!(phone.claims[0], phone.claims[1]);
    assert!(!phone.claims[0].turn.is_empty() && phone.claims[0].agent.is_empty());
}

#[tokio::test]
async fn a_stopped_turn_says_what_to_do_and_is_not_retried() {
    let resident = Resident::start();
    let stopped = refused("stopped");
    resident
        .phone
        .lock()
        .unwrap()
        .connect_errors
        .push_back(stopped);
    let body = resident.tap(Some(claim("a", false))).await.unwrap_err();
    assert_eq!(body["code"], "turn_stopped");
    assert!(body["error"].as_str().unwrap().contains("the user stopped"));
    assert_eq!(resident.counts(), (0, 0, 0));
}

type Requests = Arc<Mutex<Vec<(String, Value)>>>;

async fn phone_that_answers(replies: Vec<(u16, Value)>) -> (String, Requests) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let requests = Requests::default();
    let seen = requests.clone();
    let mut replies = VecDeque::from(replies);
    tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut raw = Vec::new();
            let mut chunk = [0u8; 4096];
            let (head, body) = loop {
                let count = socket.read(&mut chunk).await.unwrap();
                raw.extend_from_slice(&chunk[..count]);
                let text = String::from_utf8_lossy(&raw).into_owned();
                let (head, body) = text.split_once("\r\n\r\n").unwrap();
                if count == 0 || head.starts_with("GET") || body.ends_with('}') {
                    break (head.to_owned(), body.to_owned());
                }
            };
            let target = head.lines().next().unwrap().to_owned();
            let body = serde_json::from_str(&body).unwrap_or(Value::Null);
            let is_turn = target.contains("/proxy/turn") || target.contains("/proxy/health");
            let (status, reply) = if is_turn {
                seen.lock().unwrap().push((target, body));
                replies.pop_front().unwrap()
            } else {
                (409, json!({ "ok": false, "error": "not_owner" }))
            };
            let reply = format!("HTTP/1.1 {status} X\r\nConnection: close\r\n\r\n{reply}\n");
            socket.write_all(reply.as_bytes()).await.unwrap();
        }
    });
    (addr, requests)
}

async fn control_ctl(addr: &str, goal_sock: &str, args: &[&str]) -> (bool, Value) {
    let output = tokio::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .env_remove("CONTROL_CTL_HOLD_SOCK")
        .env("CONTROL_CTL_PROXY_TOKEN", "tok")
        .env("CONTROL_CTL_PROXY_ADDR", addr)
        .env("MOBILE_DESK_GOAL_SOCK", goal_sock)
        .args(args)
        .output()
        .await
        .unwrap();
    let ok = output.status.success();
    let raw = if ok { output.stdout } else { output.stderr };
    let body = serde_json::from_slice(&raw)
        .unwrap_or_else(|err| panic!("{err}: {}", String::from_utf8_lossy(&raw)));
    (ok, body)
}

#[tokio::test]
async fn control_ctl_takes_waits_for_and_releases_a_turn() {
    let (addr, requests) = phone_that_answers(vec![
        (409, wire("busy")),
        (409, wire("busy")),
        (200, wire("taken")),
        (200, wire("released")),
        (
            200,
            json!({ "turn": wire("taken")["turn"], "waiting": 2, "control_paused": true }),
        ),
    ])
    .await;
    let task = ["--agent", "desk", "--task", "Check the weather"];
    let take = [&["turn", "take", "--turn", "turn-1"][..], &task].concat();
    let (ok, body) = control_ctl(&addr, "/nonexistent/goal.sock", &take).await;
    assert!(!ok);
    assert_eq!(body["code"], "busy");
    assert_eq!(body["holder"]["since"], 1_700_000_000);
    let error = body["error"].as_str().unwrap();
    assert!(error.contains("desk for \"Check the weather\""), "{error}");

    let (ok, body) = control_ctl(
        &addr,
        "/nonexistent/goal.sock",
        &[&take[..], &["--wait", "30"]].concat(),
    )
    .await;
    assert!(ok, "{body}");
    assert_eq!(
        (&body["turn"], &body["agent"]),
        (&json!("turn-1"), &json!("desk"))
    );
    let (ok, body) = control_ctl(
        &addr,
        "/nonexistent/goal.sock",
        &["turn", "release", "--turn", "turn-1"],
    )
    .await;
    assert!(ok && body["released"] == true, "{body}");
    let (ok, body) = control_ctl(&addr, "/nonexistent/goal.sock", &["turn", "status"]).await;
    assert!(ok, "{body}");
    assert_eq!(
        (&body["holder"]["agent"], &body["waiting"]),
        (&json!("desk"), &json!(2))
    );
    assert_eq!(body["control_paused"], true);

    let requests = requests.lock().unwrap();
    for request in &requests[..3] {
        assert_eq!(request.1, wire("take"));
    }
    assert_eq!(requests[3].1, wire("release"));
    assert!(requests[4].0.starts_with("GET /proxy/health"));
}

#[tokio::test]
async fn a_wait_that_ends_leaves_the_line() {
    let (addr, requests) = phone_that_answers(vec![
        (409, wire("busy")),
        (409, wire("busy")),
        (200, json!({ "ok": true })),
    ])
    .await;
    let take = [
        "turn", "take", "--turn", "turn-1", "--agent", "desk", "--wait", "1",
    ];
    let (ok, body) = control_ctl(&addr, "/nonexistent/goal.sock", &take).await;
    assert!(!ok);
    assert_eq!(body["code"], "busy");
    assert_eq!(requests.lock().unwrap()[2].1, wire("release"));
}

#[tokio::test]
async fn releasing_a_turn_closes_the_connection_of_the_resident_program() {
    let (addr, requests) =
        phone_that_answers(vec![(200, json!({ "ok": true })), (200, wire("released"))]).await;
    let phone = FakePhone::with_fields(["검색", "메모"]).shared();
    let dir: TempDir = tempfile::Builder::new()
        .prefix("desk")
        .tempdir_in("/tmp")
        .unwrap();
    let sock = dir.path().join("goal.sock");
    let device = DeviceHandle::spawn(FakeLine(phone.clone()), LONG);
    let daemon = GoalDaemon::new(addr.clone(), "tok".into(), None, GoalTimings::default());
    let served = sock.clone();
    let server = tokio::spawn(async move { daemon.serve(&served, Some(device)).await });
    while UnixStream::connect(&sock).await.is_err() {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    let sock = sock.to_str().unwrap();
    let named = ["display", "--turn", "turn-1", "--agent", "desk"];
    let (ok, body) = control_ctl(&addr, sock, &named).await;
    assert!(ok, "{body}");
    assert_eq!(phone.lock().unwrap().claims[0].agent, "desk");

    let (ok, _) = control_ctl(&addr, sock, &["turn", "release", "--turn", "other"]).await;
    assert!(ok);
    assert_eq!(phone.lock().unwrap().goodbyes, 0);
    let (ok, body) = control_ctl(&addr, sock, &["turn", "release", "--turn", "turn-1"]).await;
    assert!(ok && body["released"] == true, "{body}");
    assert_eq!(phone.lock().unwrap().goodbyes, 1);
    assert_eq!(requests.lock().unwrap()[1].1, wire("release"));
    server.abort();
}
