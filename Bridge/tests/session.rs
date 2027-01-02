use mobile_call_bridge::control::batch::{
    BatchError, BatchInput, NO_APP_SWITCH_LIMIT_MS, NO_CHANGE_LIMIT_MS, SETTLE_LIMIT_MS,
    SETTLE_POLL_MS, execute_batch_with_options,
};
use mobile_call_bridge::control::goal_daemon::{GoalDaemon, GoalTimings};
use mobile_call_bridge::control::session::{
    CommandResult, DeviceCommand, DeviceHandle, DeviceLine, DeviceRequest, ProxyLine,
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::task::JoinHandle;

#[path = "support/phone.rs"]
mod phone;
use phone::{FakeLine, FakePhone, Field, Op, PhoneState, Read, V, button, screen_of_app};

const ADDR: &str = "127.0.0.1:1";
const LONG: Duration = Duration::from_secs(60);

fn phone_with_a_form() -> Arc<Mutex<PhoneState>> {
    let phone = FakePhone::with_fields(["검색", "메모"]);
    let rows = (0..8).map(|row| Field {
        label: "빈칸",
        text: row.to_string(),
        y: 200.0 + f64::from(row) * 50.0,
    });
    phone.state().fields.extend(rows);
    phone.shared()
}

struct Resident {
    phone: Arc<Mutex<PhoneState>>,
    device: DeviceHandle,
}

impl Resident {
    fn start(idle_close: Duration) -> Self {
        let phone = phone_with_a_form();
        let device = DeviceHandle::spawn(FakeLine(phone.clone()), idle_close);
        Self { phone, device }
    }

    async fn batch(&self, id: &str, actions: Value) -> CommandResult {
        self.send(id, false, actions).await
    }

    async fn send(&self, id: &str, in_call: bool, actions: Value) -> CommandResult {
        let input: BatchInput = serde_json::from_value(actions).unwrap();
        let request = DeviceRequest {
            id: id.into(),
            proxy_addr: ADDR.into(),
            in_call,
            goal: None,
            command: DeviceCommand::Batch {
                spec: input.into_spec(),
                full: false,
                screenshot: None,
            },
        };
        self.device.run(request, || {}).await
    }

    fn with<T>(&self, look: impl FnOnce(&mut PhoneState) -> T) -> T {
        look(&mut self.phone.lock().unwrap())
    }

    async fn until(&self, seen: impl Fn(&PhoneState) -> bool) {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !self.with(|phone| seen(phone)) {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("the phone never got there");
    }
}

fn tap(y: f64) -> Value {
    json!([{ "op": "tap", "x": 500.0, "y": y }])
}

#[tokio::test]
async fn a_lost_connection_is_reopened_and_the_tap_runs_once() {
    let resident = Resident::start(LONG);
    resident.batch("a", tap(100.0)).await.unwrap();
    resident.with(|phone| phone.lost = true);
    let body = resident.batch("b", tap(700.0)).await.unwrap();
    assert_eq!(body["ok"], true);
    assert!(body["screen"]["changes_since"].is_u64(), "{body}");
    assert_eq!(
        resident.with(|phone| (phone.taps(), phone.connections)),
        (2, 2)
    );
}

#[tokio::test(start_paused = true)]
async fn a_connection_that_does_not_answer_is_replaced_after_two_seconds() {
    let resident = Resident::start(LONG);
    resident.batch("a", tap(100.0)).await.unwrap();
    resident.with(|phone| phone.silent = true);
    let started = tokio::time::Instant::now();
    resident.batch("b", tap(700.0)).await.unwrap();
    assert!(started.elapsed() < Duration::from_millis(2500));
    assert_eq!(
        resident.with(|phone| (phone.taps(), phone.connections)),
        (2, 2)
    );
}

#[tokio::test]
async fn a_device_turned_between_commands_is_tapped_in_the_right_place() {
    let resident = Resident::start(LONG);
    resident.batch("a", tap(100.0)).await.unwrap();
    let turned = resident.with(|phone| {
        let mut turned = phone.display.clone();
        turned.current_orientation = 90;
        turned.panel.rotation = 90;
        phone.next_display = Some(turned.clone());
        turned
    });
    let body = resident.batch("b", tap(300.0)).await.unwrap();
    assert!(body["screen"].get("elements").is_some(), "{body}");
    let place = turned.map_display_point(500.0, 300.0).unwrap();
    assert_eq!(
        resident.with(|phone| (phone.tapped()[1], phone.connections)),
        (place, 1)
    );
}

#[tokio::test]
async fn a_tap_that_may_have_run_is_not_sent_again_and_the_screen_comes_back() {
    let resident = Resident::start(LONG);
    resident.with(|phone| phone.fail_touch_at = Some(1));
    let body = resident.batch("a", tap(100.0)).await.unwrap_err();
    assert_eq!(body["delivery_uncertain"], true);
    assert_eq!(body["screen"]["elements"][0]["focused"], true, "{body}");
    assert_eq!(
        resident.with(|phone| (phone.taps(), phone.connections)),
        (1, 2)
    );

    resident.with(|phone| phone.fail_touch_at = None);
    let again = resident.batch("a", tap(100.0)).await.unwrap_err();
    assert_eq!(again["repeated_id"], true);
    assert_eq!(again["screen"], body["screen"]);
    assert_eq!(resident.with(|phone| phone.taps()), 1);
}

#[tokio::test]
async fn the_same_id_returns_the_saved_result() {
    let resident = Resident::start(LONG);
    let text = json!([{ "op": "type", "text": "안녕" }]);
    let first = resident.batch("a", text.clone()).await.unwrap();
    let again = resident.batch("a", text.clone()).await.unwrap();
    assert_eq!(again["repeated_id"], true);
    assert_eq!(again["screen"], first["screen"]);
    assert_eq!(resident.with(|phone| phone.presses(V)), 1);
    resident.batch("b", text).await.unwrap();
    assert_eq!(resident.with(|phone| phone.presses(V)), 2);
}

#[tokio::test]
async fn a_command_that_never_started_can_be_sent_again_with_its_id() {
    let resident = Resident::start(LONG);
    resident.with(|phone| {
        let busy = BatchError::Driver("proxy error: busy".into());
        phone.connect_errors.push_back(busy);
    });
    let body = resident.batch("a", tap(100.0)).await.unwrap_err();
    assert_eq!(body["error"], "device driver error: proxy error: busy");
    assert_eq!(resident.batch("a", tap(100.0)).await.unwrap()["ok"], true);
    assert_eq!(resident.with(|phone| phone.taps()), 1);
}

#[tokio::test]
async fn a_caller_that_leaves_stops_the_command_and_can_ask_what_happened() {
    let resident = Resident::start(LONG);
    resident.with(|phone| {
        phone.reads = vec![
            Read::Screen(button("보내기", 500.0, 100.0)),
            Read::Hang(LONG),
        ]
        .into();
    });
    let two_taps = json!([
        { "op": "tap_text", "text": "보내기" },
        { "op": "tap_text", "text": "보내기" },
    ]);
    let left = tokio::time::timeout(
        Duration::from_millis(200),
        resident.batch("a", two_taps.clone()),
    );
    assert!(left.await.is_err());
    resident.until(|phone| phone.goodbyes == 1).await;

    let body = resident.batch("a", two_taps).await.unwrap_err();
    assert_eq!(body["error"], "stopped");
    assert_eq!(body["delivery_uncertain"], true);
    assert_eq!(body["screen"]["elements"][0]["label"], "보내기");
    assert_eq!(resident.with(|phone| phone.taps()), 1);
}

#[tokio::test]
async fn an_unused_connection_closes_with_a_goodbye() {
    let resident = Resident::start(Duration::from_millis(100));
    resident.batch("a", tap(100.0)).await.unwrap();
    assert_eq!(resident.with(|phone| phone.goodbyes), 0);
    resident.until(|phone| phone.goodbyes == 1).await;
    let body = resident.batch("b", tap(700.0)).await.unwrap();
    assert!(body["screen"].get("elements").is_some(), "{body}");
    assert_eq!(resident.with(|phone| phone.connections), 2);
}

#[tokio::test]
async fn the_app_gets_the_phone_as_soon_as_it_has_a_call() {
    let resident = Resident::start(LONG);
    resident.batch("a", tap(100.0)).await.unwrap();
    resident.with(|phone| phone.wanted_by_app = true);
    resident.until(|phone| phone.goodbyes == 1).await;

    resident.send("b", true, tap(700.0)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(resident.with(|phone| phone.goodbyes), 1);
    resident.device.close().await;
    assert_eq!(resident.with(|phone| phone.goodbyes), 2);
}

async fn answer_with(body: &'static str) -> (ProxyLine, JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let line = ProxyLine {
        addr: listener.local_addr().unwrap().to_string(),
        token: "tok".into(),
    };
    let server = tokio::spawn(async move {
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0u8; 1024];
            let _ = socket.read(&mut request).await.unwrap();
            let reply = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(reply.as_bytes()).await.unwrap();
        }
    });
    (line, server)
}

#[tokio::test]
async fn the_phone_is_let_go_for_a_call_in_the_app_or_a_lost_attachment() {
    for (body, outside_a_call, in_a_call) in [
        (r#"{"call_active":false,"owner":"mac"}"#, false, false),
        (r#"{"call_active":true,"owner":"mac"}"#, true, false),
        (r#"{"error":"busy","owner":"app"}"#, true, true),
        (r#"{"error":"control_paused"}"#, true, true),
    ] {
        let (line, server) = answer_with(body).await;
        assert_eq!(line.should_let_go(false).await, outside_a_call, "{body}");
        assert_eq!(line.should_let_go(true).await, in_a_call, "{body}");
        server.abort();
    }
}

struct Daemon {
    phone: Arc<Mutex<PhoneState>>,
    dir: TempDir,
    server: JoinHandle<Result<(), String>>,
}

impl Daemon {
    async fn start() -> Self {
        let phone = phone_with_a_form();
        let dir = tempfile::Builder::new()
            .prefix("desk")
            .tempdir_in("/tmp")
            .unwrap();
        let sock = dir.path().join("goal.sock");
        let device = DeviceHandle::spawn(FakeLine(phone.clone()), LONG);
        let daemon = GoalDaemon::new(ADDR.into(), "tok".into(), None, GoalTimings::default());
        let served = sock.clone();
        let server = tokio::spawn(async move { daemon.serve(&served, Some(device)).await });
        while tokio::net::UnixStream::connect(&sock).await.is_err() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Self { phone, dir, server }
    }

    async fn control_ctl(&self, args: &[&str]) -> (bool, Value) {
        control_ctl(&self.dir, ADDR, args).await
    }
}

async fn control_ctl(dir: &TempDir, addr: &str, args: &[&str]) -> (bool, Value) {
    let output = tokio::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .env_remove("CONTROL_CTL_HOLD_SOCK")
        .env("CONTROL_CTL_PROXY_TOKEN", "tok")
        .env("CONTROL_CTL_PROXY_ADDR", addr)
        .env("MOBILE_DESK_GOAL_SOCK", dir.path().join("goal.sock"))
        .args(args)
        .output()
        .await
        .unwrap();
    let raw = if output.status.success() {
        &output.stdout
    } else {
        &output.stderr
    };
    let body = serde_json::from_slice(raw)
        .unwrap_or_else(|err| panic!("{err}: {}", String::from_utf8_lossy(raw)));
    (output.status.success(), body)
}

#[tokio::test]
async fn ten_taps_from_control_ctl_use_one_connection() {
    let daemon = Daemon::start().await;
    for turn in 0..10 {
        let y = if turn % 2 == 0 { 100.0 } else { 700.0 };
        let (ok, body) = daemon.control_ctl(&["batch", &tap(y).to_string()]).await;
        assert!(ok, "{body}");
        let screen = &body["screen"];
        assert_eq!(screen["id"], turn + 1);
        if turn == 0 {
            assert_eq!(screen["elements"].as_array().unwrap().len(), 10);
        } else {
            assert_eq!(screen["changes_since"], turn);
        }
    }
    let (ok, body) = daemon.control_ctl(&["elements"]).await;
    assert!(ok, "{body}");
    assert_eq!(body["elements"].as_array().unwrap().len(), 10);
    let (ok, body) = daemon
        .control_ctl(&["batch", "--full", &tap(100.0).to_string()])
        .await;
    assert!(ok, "{body}");
    assert_eq!(body["screen"]["elements"].as_array().unwrap().len(), 10);
    let (ok, body) = daemon.control_ctl(&["display"]).await;
    assert!(ok, "{body}");
    assert_eq!(body["displayed_points"], json!([1000.0, 1000.0]));
    let (ok, body) = daemon.control_ctl(&["screenshot"]).await;
    assert!(ok, "{body}");
    assert_eq!(body["png_base64"], "cG5nLWJ5dGVz");
    {
        let phone = daemon.phone.lock().unwrap();
        assert_eq!((phone.taps(), phone.connections), (11, 1));
        assert_eq!(phone.goodbyes, 0);
    }

    let stop = tokio::process::Command::new("/bin/sh")
        .args(["-c", r#"printf '{"op":"stop"}\n' | nc -U "$0""#])
        .arg(daemon.dir.path().join("goal.sock"))
        .status();
    assert!(stop.await.unwrap().success());
    daemon.server.await.unwrap().unwrap();
    assert_eq!(daemon.phone.lock().unwrap().goodbyes, 1);
}

#[tokio::test]
async fn a_repeated_id_and_a_killed_control_ctl_do_not_repeat_input() {
    let daemon = Daemon::start().await;
    let text = r#"[{"op":"type","text":"안녕"}]"#;
    for repeated in [Value::Null, json!(true)] {
        let (ok, body) = daemon.control_ctl(&["batch", "--id", "one", text]).await;
        assert!(ok, "{body}");
        assert_eq!(body["repeated_id"], repeated);
    }
    assert_eq!(daemon.phone.lock().unwrap().presses(V), 1);

    daemon.phone.lock().unwrap().reads = vec![Read::Hang(LONG)].into();
    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_control-ctl"))
        .env("CONTROL_CTL_PROXY_ADDR", ADDR)
        .env("MOBILE_DESK_GOAL_SOCK", daemon.dir.path().join("goal.sock"))
        .args(["batch", "--id", "two", &tap(100.0).to_string()])
        .spawn()
        .unwrap();
    while !daemon.phone.lock().unwrap().reads.is_empty() {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    child.kill().await.unwrap();
    let (ok, body) = daemon.control_ctl(&["batch", "--id", "three", text]).await;
    assert!(ok, "{body}");
    let phone = daemon.phone.lock().unwrap();
    assert_eq!((phone.taps(), phone.presses(V)), (0, 2));
}

#[tokio::test]
async fn control_ctl_connects_by_itself_without_a_resident_program_for_that_phone() {
    let phone = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = phone.local_addr().unwrap().to_string();
    let server = tokio::spawn(async move {
        loop {
            let (mut socket, _) = phone.accept().await.unwrap();
            let mut request = [0u8; 256];
            let n = socket.read(&mut request).await.unwrap();
            assert!(String::from_utf8_lossy(&request[..n]).contains("attach"));
            let reply = b"{\"error\":\"inner_unavailable\"}\n";
            socket.write_all(reply).await.unwrap();
        }
    });

    let empty = TempDir::new().unwrap();
    let (ok, body) = control_ctl(&empty, &addr, &["batch", &tap(1.0).to_string()]).await;
    assert!(!ok);
    assert_eq!(body["code"], "inner_unavailable", "{body}");

    let other = Daemon::start().await;
    let (ok, body) = control_ctl(&other.dir, &addr, &["elements"]).await;
    assert!(!ok);
    assert_eq!(body["code"], "inner_unavailable", "{body}");
    assert_eq!(other.phone.lock().unwrap().connections, 0);

    let old = tempfile::Builder::new().tempdir_in("/tmp").unwrap();
    let listener = tokio::net::UnixListener::bind(old.path().join("goal.sock")).unwrap();
    let old_daemon = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0u8; 4096];
        let _ = socket.read(&mut request).await.unwrap();
        let reply = b"{\"ok\":false,\"queued\":false,\"error\":\"invalid_request\"}\n";
        socket.write_all(reply).await.unwrap();
    });
    let (ok, body) = control_ctl(&old, &addr, &["elements"]).await;
    assert!(!ok);
    assert_eq!(body["code"], "inner_unavailable", "{body}");
    old_daemon.await.unwrap();
    server.abort();
}

async fn settle_after(
    action: Value,
    screens: Vec<mobile_call_bridge::control::batch::ScreenSnapshot>,
) -> (FakePhone, Value, bool) {
    let display = FakePhone::with_fields(["", ""]).state().display.clone();
    let mut phone = FakePhone::showing(display, screens);
    let input: BatchInput = serde_json::from_value(json!([action])).unwrap();
    let done = execute_batch_with_options(&mut phone, &input.into_spec())
        .await
        .unwrap();
    (phone, json!(done.screen.unwrap()), done.settled)
}

fn polled_ms(phone: &FakePhone) -> u64 {
    let sleeps = phone.state().sleeps();
    sleeps
        .iter()
        .filter(|ms| (SETTLE_POLL_MS - 50..=SETTLE_POLL_MS).contains(ms))
        .sum()
}

#[tokio::test]
async fn the_old_app_is_not_returned_right_after_a_switch() {
    let old = || screen_of_app(1, &["계산기"]);
    let busy_old = || screen_of_app(1, &["계산기", "1"]);
    let new = || screen_of_app(2, &["홈"]);
    for action in [
        json!({"op": "home"}),
        json!({"op": "open", "bundle_id": "com.example.app"}),
    ] {
        let (phone, screen, settled) = settle_after(
            action,
            vec![old(), old(), old(), busy_old(), busy_old(), new(), new()],
        )
        .await;
        assert_eq!(screen["elements"][0]["label"], "홈");
        assert!(settled);
        assert!(phone.state().reads.is_empty());
    }
}

#[tokio::test]
async fn a_screen_that_does_not_change_is_returned_after_a_short_wait() {
    let still = || vec![screen_of_app(1, &["그대로"])];
    let tap = json!({"op": "double_tap", "x": 5.0, "y": 5.0});
    let (phone, _, settled) = settle_after(tap, still()).await;
    assert!(settled);
    assert!((NO_CHANGE_LIMIT_MS - 150..NO_CHANGE_LIMIT_MS + 300).contains(&polled_ms(&phone)));
    let (phone, _, settled) = settle_after(json!({"op": "home"}), still()).await;
    assert!(settled);
    assert!(
        (NO_APP_SWITCH_LIMIT_MS - 150..NO_APP_SWITCH_LIMIT_MS + 300).contains(&polled_ms(&phone))
    );
}

#[tokio::test]
async fn a_screen_that_never_stops_is_returned_at_the_limit() {
    let frames = (0..100).map(|n| screen_of_app(1, &[&n.to_string()]));
    let (phone, screen, settled) = settle_after(
        json!({"op": "double_tap", "x": 5.0, "y": 5.0}),
        frames.collect(),
    )
    .await;
    assert!(!settled);
    assert!(screen["elements"][0]["label"].is_string());
    assert!((SETTLE_LIMIT_MS - 150..SETTLE_LIMIT_MS + 300).contains(&polled_ms(&phone)));
}

fn no_op_tap() -> Value {
    json!({"op": "double_tap", "x": 5.0, "y": 5.0})
}

fn timer(n: u64) -> String {
    let ms = 50_000 + n * SETTLE_POLL_MS;
    format!(
        "{}:{:02}.{:02}",
        ms / 60_000,
        ms / 1_000 % 60,
        ms % 1_000 / 10
    )
}

#[tokio::test]
async fn a_running_timer_does_not_keep_the_screen_from_settling() {
    let frames = (0..100).map(|n| screen_of_app(1, &["취소", &timer(n)]));
    let (phone, _, settled) = settle_after(no_op_tap(), frames.collect()).await;
    assert!(settled);
    assert!((NO_CHANGE_LIMIT_MS - 150..NO_CHANGE_LIMIT_MS + 300).contains(&polled_ms(&phone)));

    let frames = (0..100).map(|n| {
        let button = if n == 0 { "재생" } else { "일시 정지" };
        screen_of_app(1, &[button, &timer(n)])
    });
    let (phone, screen, settled) = settle_after(no_op_tap(), frames.collect()).await;
    assert!(settled);
    assert_eq!(polled_ms(&phone), SETTLE_POLL_MS);
    assert_eq!(screen["elements"][1]["label"], timer(2));
}

#[tokio::test]
async fn a_running_timer_is_not_taken_for_the_result_of_a_tap() {
    let frames = (0..100).map(|n| {
        let title = if n < 6 { "목록" } else { "상세" };
        screen_of_app(1, &[title, &timer(n)])
    });
    let (_, screen, settled) = settle_after(no_op_tap(), frames.collect()).await;
    assert!(settled);
    assert_eq!(screen["elements"][0]["label"], "상세");
}

#[tokio::test]
async fn a_timer_that_ran_during_a_long_action_is_not_taken_for_its_result() {
    let display = FakePhone::with_fields(["", ""]).state().display.clone();
    let shows = |title, time| Read::Screen(screen_of_app(1, &[title, time]));
    let mut reads = vec![Read::Hang(Duration::from_millis(600))];
    reads.extend((0..4).map(|_| shows("목록", "0:52")));
    reads.push(shows("상세", "0:53"));
    let mut phone = FakePhone::reading(display, reads);
    phone.state().last_read = Some(screen_of_app(1, &["목록", "0:50"]));
    let input: BatchInput = serde_json::from_value(json!([no_op_tap()])).unwrap();
    let done = execute_batch_with_options(&mut phone, &input.into_spec()).await;
    assert_eq!(done.unwrap().screen.unwrap().elements[0].label, "상세");
}

#[tokio::test]
async fn something_moving_next_to_a_timer_is_still_waited_for() {
    let frames = (0..100).map(|n| screen_of_app(1, &[&timer(n), &format!("{n}개")]));
    let (phone, _, settled) = settle_after(no_op_tap(), frames.collect()).await;
    assert!(!settled);
    assert!((SETTLE_LIMIT_MS - 150..SETTLE_LIMIT_MS + 300).contains(&polled_ms(&phone)));

    let frames = (0..100).map(|n| screen_of_app(1, &[&timer(n), &format!("{}%", 10 * n.min(10))]));
    let (_, screen, settled) = settle_after(no_op_tap(), frames.collect()).await;
    assert!(settled);
    assert_eq!(screen["elements"][0]["label"], timer(11));
    assert_eq!(screen["elements"][1]["label"], "100%");

    let sliding = (0..100).map(|n| {
        let mut screen = screen_of_app(1, &[&timer(n)]);
        screen.elements[0].y = Some(n as f64);
        screen
    });
    assert!(!settle_after(no_op_tap(), sliding.collect()).await.2);
}

#[tokio::test]
async fn a_picker_wheel_that_is_still_turning_is_waited_for() {
    let frames = (0..100).map(|n| {
        let mut screen = screen_of_app(1, &[&format!("{}초", n % 60)]);
        screen.elements[0].kind = "PickerWheel".into();
        screen
    });
    assert!(!settle_after(no_op_tap(), frames.collect()).await.2);
}

#[tokio::test]
async fn waits_work_on_a_screen_with_a_running_timer() {
    let display = FakePhone::with_fields(["", ""]).state().display.clone();
    let frames = || (0..100).map(|n| screen_of_app(1, &[&timer(n)])).collect();
    let run = async |wait: Value| {
        let mut phone = FakePhone::showing(display.clone(), frames());
        let input: BatchInput = serde_json::from_value(json!([wait])).unwrap();
        let done = execute_batch_with_options(&mut phone, &input.into_spec()).await;
        let reads = phone.state().screen_reads;
        (done, reads)
    };
    let (done, reads) = run(json!({"op": "wait_for_text", "text": timer(4), "exact": true})).await;
    assert_eq!(done.unwrap().screen.unwrap().elements[0].label, timer(4));
    assert_eq!(reads, 5);
    let (done, reads) = run(json!({"op": "wait_for_text_gone", "text": timer(0)})).await;
    assert!(done.is_ok());
    assert_eq!(reads, 2);
    let (done, reads) = run(json!({"op": "wait_for_stable"})).await;
    assert!(done.is_ok());
    assert_eq!(reads, 2);
}

#[tokio::test]
async fn a_label_is_looked_up_on_the_screen_the_last_action_opened() {
    let display = FakePhone::with_fields(["", ""]).state().display.clone();
    let old = || screen_of_app(1, &["확인", "취소"]);
    let new = || screen_of_app(2, &["취소", "확인"]);
    let mut phone = FakePhone::showing(display.clone(), vec![old(), old(), old(), new(), new()]);
    let input: BatchInput = serde_json::from_value(json!({
        "return_screen": false,
        "actions": [
            {"op": "open", "bundle_id": "com.example.app"},
            {"op": "tap_text", "text": "확인"},
        ],
    }))
    .unwrap();
    execute_batch_with_options(&mut phone, &input.into_spec())
        .await
        .unwrap();
    let right_place = display.map_display_point(100.0, 120.0).unwrap();
    assert_eq!(phone.state().tapped(), [right_place]);
    assert!(phone.state().ops.contains(&Op::RefreshDisplay));
}

#[tokio::test]
async fn batch_response_includes_typing_timings_without_text_or_labels() {
    let resident = Resident::start(LONG);
    let tap_body = resident.batch("tap-only", tap(100.0)).await.unwrap();
    assert!(tap_body.get("timings").is_none(), "{tap_body}");

    let secret = "비공개-입력-값";
    let body = resident
        .batch("type-one", json!([{ "op": "type", "text": secret }]))
        .await
        .unwrap();
    let typing = body["timings"]["typing"].as_array().unwrap();
    assert_eq!(typing.len(), 1);
    assert!(typing[0]["attach_ms"].is_u64());
    assert!(typing[0]["type_ms"].is_u64());
    assert!(typing[0]["confirm_ms"].is_u64());
    assert!(typing[0]["keyboard_wait_ms"].is_u64());
    let raw = body["timings"].to_string();
    assert!(!raw.contains(secret), "{raw}");
    assert!(!raw.contains("메모"), "{raw}");
    assert!(!raw.contains("검색"), "{raw}");
}
