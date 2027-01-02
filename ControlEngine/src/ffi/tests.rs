use super::*;
use crate::device::tests::{DeviceState, PANEL, ipad_pro_13, iphone_pro_1206x2622, surface};
use crate::input::{self, Event as InputEvent};
use crate::screen_text;
use serde_json::{Value, json};
use std::{
    io::{Read, Write},
    net::{Ipv4Addr, TcpListener},
    sync::mpsc,
    time::Instant,
};

static SESSION_TEST: Mutex<()> = Mutex::new(());
#[cfg(any(feature = "private-proof", feature = "verified-device"))]
static ENROLLMENT_TEST: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

type Reply = (i32, i32, u32, Id, Id, Vec<u8>, u32);

extern "C" fn callback(context: *mut c_void, ptr: *const Completion) {
    // SAFETY: the test owns this sender through callback return and the completion is live here.
    let (tx, c) = unsafe { (&*context.cast::<mpsc::Sender<Reply>>(), &*ptr) };
    // SAFETY: the ABI makes the result readable during the callback only.
    let bytes = unsafe { c.result.copy() }.unwrap_or_default();
    let _ = tx.send((
        c.status,
        c.delivery,
        c.stage,
        c.operation_id,
        c.step_id,
        bytes.to_vec(),
        c.accepted_count,
    ));
}

fn request() -> Request {
    Request {
        abi_version: 1,
        struct_size: size_of::<Request>() as u32,
        kind: 6,
        socket_fd: -1,
        operation_id: [1; 16],
        connection_generation: [2; 16],
        grant_id: [3; 16],
        step_id: ZERO,
        screen_revision: 0,
        remaining_ns: 3_000_000_000,
        trust_record: Bytes::new(&[]),
        input: Bytes::new(&[]),
    }
}
fn begin(req: &Request, tx: &mpsc::Sender<Reply>) -> (i32, *const Operation) {
    let mut out = ptr::dangling();
    // SAFETY: test inputs are readable for this call, tx outlives completion and out is writable.
    let status = unsafe {
        md_control_start(
            req,
            None,
            Some(callback),
            ptr::from_ref(tx).cast_mut().cast(),
            &mut out,
        )
    };
    (status, out)
}
fn release(op: *const Operation) {
    // SAFETY: the handle is still owned by this test and has not yet been released.
    let reference = std::mem::ManuallyDrop::new(unsafe { Arc::from_raw(op) });
    let start = Instant::now();
    while Arc::strong_count(&reference) > 1 {
        assert!(start.elapsed() < Duration::from_secs(2));
        std::thread::yield_now()
    }
    // SAFETY: the callback and worker have finished and the sole handle is released once.
    unsafe {
        md_control_cancel(op);
        md_control_release(op)
    }
}

#[test]
fn d52_sync_validation_and_copy() {
    let (tx, rx) = mpsc::channel();
    let mut req = request();
    req.struct_size -= 1;
    assert_eq!(begin(&req, &tx), (1, ptr::null()));
    req = request();
    req.kind = 4;
    req.input = Bytes {
        data: ptr::null(),
        length: 1,
    };
    assert_eq!(begin(&req, &tx), (1, ptr::null()));
    req.input = Bytes::new(br#"{"query":"display","query":"processes"}"#);
    assert_eq!(begin(&req, &tx), (1, ptr::null()));
    req.input = Bytes {
        data: ptr::dangling(),
        length: 65536,
    };
    assert_eq!(begin(&req, &tx), (1, ptr::null()));
    assert!(rx.try_recv().is_err());
    let mut input = br#"{"query":"display"}"#.to_vec();
    req.input = Bytes::new(&input);
    let (status, op) = begin(&req, &tx);
    assert_eq!(status, 0);
    input.fill(0);
    drop(input);
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(4)).unwrap(),
        (3, 0, 7, [1; 16], ZERO, vec![], 0)
    );
    release(op);
    assert!(rx.try_recv().is_err());
    assert_eq!(boundary(|| panic!("boundary")), 11)
}

fn sockets() -> (OwnedFd, std::net::TcpStream) {
    let local = Ipv4Addr::LOCALHOST;
    let listener = (64000..65000)
        .find_map(|p| TcpListener::bind((local, p)).ok())
        .unwrap();
    let peer = listener.local_addr().unwrap();
    let client = (0..128)
        .find_map(|_| {
            let stream = socket2::Socket::new(
                socket2::Domain::IPV4,
                socket2::Type::STREAM,
                Some(socket2::Protocol::TCP),
            )
            .unwrap();
            stream.bind(&SocketAddr::from((local, 0)).into()).unwrap();
            let bound = stream.local_addr().unwrap().as_socket().unwrap();
            crate::route::check_pair(bound, peer).ok()?;
            socket2::Socket::connect(&stream, &peer.into()).unwrap();
            Some(OwnedFd::from(stream))
        })
        .unwrap();
    let server = listener.accept().unwrap().0;
    server
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    (client, server)
}

#[test]
fn identify_transfer_completion_and_cancellation() {
    for cancel in [false, true] {
        let (fd, mut server) = sockets();
        let (tx, rx) = mpsc::channel();
        let mut req = request();
        req.kind = 2;
        req.socket_fd = fd.into_raw_fd();
        let (status, op) = begin(&req, &tx);
        assert_eq!(status, 0);
        let mut frame = [0; 11];
        server.read_exact(&mut frame).unwrap();
        assert_eq!(&frame[..9], b"RPPairing");
        let mut body = vec![0; usize::from(u16::from_be_bytes([frame[9], frame[10]]))];
        server.read_exact(&mut body).unwrap();
        assert!(
            String::from_utf8(body)
                .unwrap()
                .contains("attemptPairVerify")
        );
        if cancel {
            let start = Instant::now();
            // SAFETY: start transferred this retained handle, and release follows completion.
            unsafe {
                md_control_cancel(op);
                md_control_cancel(op)
            }
            assert!(start.elapsed() <= Duration::from_millis(5))
        } else {
            let reply=br#"{"message":{"plain":{"_0":{"response":{"_1":{"handshake":{"_0":{"wireProtocolVersion":19}}}}}}}}"#;
            server.write_all(b"RPPairing").unwrap();
            server
                .write_all(&(reply.len() as u16).to_be_bytes())
                .unwrap();
            server.write_all(reply).unwrap();
        }
        let result = rx.recv_timeout(Duration::from_secs(4)).unwrap();
        assert_eq!(result.0, if cancel { 4 } else { 0 });
        assert_eq!(result.1, 0);
        assert_eq!(server.read(&mut frame).unwrap(), 0);
        release(op);
        assert!(rx.try_recv().is_err());
    }
}

#[test]
fn follow_up_is_one_shot_and_refusal_does_not_take_ownership() {
    use std::os::fd::AsRawFd;
    let (fd, mut peer) = sockets();
    let remote = socket::inspect(fd.as_raw_fd(), false).unwrap();
    let (tx, rx) = oneshot::channel();
    let op = Operation {
        stop: Arc::default(),
        follow: Mutex::new(Some(Pending {
            generation: [1; 16],
            remote,
            deadline: Deadline::after(1_000_000_000),
            tx,
        })),
    };
    let call = |id: Id, port: u16, raw: i32| {
        // SAFETY: the operation and id are live, and the descriptor transfers only for status zero.
        unsafe { md_control_supply_socket(&op, &id, port, raw) }
    };
    assert_eq!(call([2; 16], remote.port(), fd.as_raw_fd()), 3);
    assert_eq!(call([1; 16], 62078, fd.as_raw_fd()), 3);
    assert_eq!(call([1; 16], remote.port(), fd.into_raw_fd()), 0);
    let fd = rx.blocking_recv().unwrap();
    assert_eq!(call([1; 16], remote.port(), fd.as_raw_fd()), 3);
    drop(fd);
    assert_eq!(peer.read(&mut [0; 1]).unwrap(), 0)
}

#[test]
fn synchronous_run_rejections() {
    let (tx, rx) = mpsc::channel();
    let mut req = request();
    req.kind = 5;
    req.step_id = [5; 16];
    for text in [r#"{"type":"wait","milliseconds":1}"#, r#"{"type":"home"}"#] {
        let mut step: serde_json::Value = serde_json::from_str(text).unwrap();
        step["id"] = serde_json::json!(Uuid::new_v4());
        let input=serde_json::to_vec(&serde_json::json!({"step":step,"panel":{"width":1,"height":1,"rotation":0},"resolved_bundle_id":null})).unwrap();
        req.input = Bytes::new(&input);
        assert_eq!(begin(&req, &tx), (1, ptr::null()));
    }
    assert!(rx.try_recv().is_err())
}

fn open_input_session(grant: Uuid) -> (Binding, mpsc::Receiver<InputEvent>) {
    let _runtime = runtime().unwrap().enter();
    let binding = (Uuid::new_v4(), grant);
    let deadline = Deadline::after(10_000_000_000);
    let (tx, rx) = mpsc::channel();
    let mut reservation = Reservation::acquire(binding, deadline, Arc::default()).unwrap();
    let session = Session::for_test(binding, deadline, reservation.revoked.clone(), tx);
    reservation.session = Some(session);
    reservation.store().unwrap();
    (binding, rx)
}

fn run_input(binding: Binding, revision: u64, step: Value) -> (i32, i32) {
    run_input_on_panel(binding, revision, step, PANEL)
}

fn run_input_on_panel(
    binding: Binding,
    revision: u64,
    mut step: Value,
    panel: input::Panel,
) -> (i32, i32) {
    let mut req = request();
    req.remaining_ns = 3_000_000_000;
    req.kind = 5;
    req.operation_id = Uuid::new_v4().into_bytes();
    req.connection_generation = binding.0.into_bytes();
    req.grant_id = binding.1.into_bytes();
    req.screen_revision = revision;
    let id = Uuid::new_v4();
    req.step_id = id.into_bytes();
    step["id"] = json!(id);
    let bundle =
        matches!(step["type"].as_str(), Some("open_app" | "open_url")).then_some("com.example.app");
    let input = serde_json::to_vec(&json!({
        "step": step, "resolved_bundle_id": bundle,
        "panel": panel
    }))
    .unwrap();
    req.input = Bytes::new(&input);
    let (tx, rx) = mpsc::channel();
    let (status, op) = begin(&req, &tx);
    assert_eq!(status, 0);
    let reply = rx.recv_timeout(Duration::from_secs(4)).unwrap();
    release(op);
    assert_eq!(reply.4, req.step_id);
    assert_eq!(reply.6, u32::from(reply.1 == Delivery::Accepted as i32));
    (reply.0, reply.1)
}

fn check_tap(binding: Binding, events: &mpsc::Receiver<InputEvent>) {
    assert_eq!(
        run_input(binding, 7, json!({"type":"tap","x":0.5,"y":0})),
        (Success as i32, Delivery::Submitted as i32)
    );
    assert_eq!(
        events.try_iter().collect::<Vec<_>>(),
        [
            InputEvent::Contact((32768, 0), true),
            InputEvent::Contact((32768, 0), false),
        ]
    );
}

#[test]
fn submitted_hid_keeps_the_session_for_consecutive_steps_at_one_revision() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (binding, events) = open_input_session(Uuid::new_v4());
    let tap = json!({"type":"tap","x":0.5,"y":0.5});
    for (step, reports) in [
        (tap.clone(), 2),
        (tap, 2),
        (
            json!({"type":"swipe","from_x":0,"from_y":1,"to_x":1,"to_y":0,"duration_ms":32}),
            4,
        ),
        (
            json!({"type":"drag","from_x":0,"from_y":1,"to_x":1,"to_y":0,"duration_ms":32}),
            4,
        ),
        (json!({"type":"type_text","field":"f","text":"안녕 Ab"}), 4),
        (
            json!({"type":"long_press","x":0.5,"y":0.5,"duration_ms":16}),
            2,
        ),
        (json!({"type":"key","name":"spotlight"}), 4),
        (json!({"type":"key","name":"app_switcher"}), 52),
        (json!({"type":"key","name":"escape"}), 2),
        (json!({"type":"enter","field":"f"}), 2),
        (json!({"type":"delete","field":"f","count":2}), 4),
        (json!({"type":"home"}), 4),
    ] {
        assert_eq!(
            run_input(binding, 0, step),
            (Success as i32, Delivery::Submitted as i32)
        );
        assert_eq!(events.try_iter().count(), reports);
    }
    close_input_session(binding);
}

#[test]
fn stop_or_deadline_after_submission_cannot_undo_completion() {
    for cancelled in [false, true] {
        let (tx, rx) = mpsc::channel::<Reply>();
        let op = Operation {
            stop: Arc::default(),
            follow: Mutex::new(None),
        };
        let limit = if cancelled {
            op.stop.cancel();
            Deadline::after(1_000_000_000)
        } else {
            Deadline(0)
        };
        let work = Work {
            task: Task::Close,
            binding: (Uuid::new_v4(), Uuid::new_v4()),
            deadline: limit,
            started: now(),
            operation_id: Uuid::new_v4().into_bytes(),
            step_id: Uuid::new_v4().into_bytes(),
            peer: None,
            on_event: None,
            on_completion: callback,
            context: ptr::from_ref(&tx) as usize,
        };
        finish_work(
            Running {
                op: &op,
                work: &work,
                stage: Stage::Input,
                delivery: Delivery::Submitted,
                limit,
                restore: None,
                error_detail: None,
            },
            Ok(Secret::default()),
        );
        let reply = rx.try_recv().unwrap();
        assert_eq!(
            (reply.0, reply.1, reply.6),
            (Success as i32, Delivery::Submitted as i32, 0)
        );
    }
}

#[test]
fn home_allows_taps_after_reconnect() {
    let _guard = SESSION_TEST.lock().unwrap();
    let grant = Uuid::new_v4();
    let (binding, events) = open_input_session(grant);
    assert_eq!(
        run_input(binding, 7, json!({"type":"home"})),
        (Success as i32, Delivery::Submitted as i32)
    );
    assert_eq!(
        events.try_iter().collect::<Vec<_>>(),
        [
            InputEvent::Key(0xe3, true),
            InputEvent::Key(0x0b, true),
            InputEvent::Key(0x0b, false),
            InputEvent::Key(0xe3, false),
        ]
    );
    close_input_session(binding);
    let (reconnected, events) = open_input_session(grant);
    check_tap(reconnected, &events);
    close_input_session(reconnected);
    let (other, _events) = open_input_session(Uuid::new_v4());
    assert_eq!(
        run_input(other, 7, json!({"type":"tap","x":0,"y":0})),
        (Success as i32, Delivery::Submitted as i32)
    );
    close_input_session(other);
}

#[test]
fn accepted_launch_allows_an_immediate_tap() {
    let _guard = SESSION_TEST.lock().unwrap();
    for step in [
        json!({"type":"open_app","app_name":"Example"}),
        json!({"type":"open_url","receiver_name":"Example","url":"https://example.org/"}),
    ] {
        let (binding, events) = open_input_session(Uuid::new_v4());
        assert_eq!(
            run_input(binding, 7, step),
            (Success as i32, Delivery::Accepted as i32)
        );
        assert_eq!(events.try_recv().unwrap(), InputEvent::Launch);
        check_tap(binding, &events);
        close_input_session(binding);
    }
}

#[cfg(not(feature = "private-proof"))]
#[test]
fn ordinary_build_has_no_proof_mode() {
    let (tx, rx) = mpsc::channel();
    let mut req = request();
    req.kind = 3;
    req.socket_fd = 0;
    req.trust_record = Bytes::new(&[1]);
    req.input = Bytes::new(br#"{"purpose":"identity_proof"}"#);
    assert_eq!(begin(&req, &tx), (2, ptr::null()));
    assert!(rx.try_recv().is_err())
}

#[cfg(feature = "private-proof")]
#[test]
fn proof_session_stops_at_m4() {
    use crate::pairing::tests::{m2, sample_trust};
    use base64::{Engine, engine::general_purpose::STANDARD};
    fn read(socket: &mut std::net::TcpStream) -> Value {
        let mut header = [0; 11];
        socket.read_exact(&mut header).unwrap();
        assert_eq!(&header[..9], b"RPPairing");
        let mut body = vec![0; u16::from_be_bytes([header[9], header[10]]) as usize];
        socket.read_exact(&mut body).unwrap();
        serde_json::from_slice(&body).unwrap()
    }
    fn send(socket: &mut std::net::TcpStream, body: Value) {
        let mut bytes = b"RPPairing".to_vec();
        let body = serde_json::to_vec(&json!({"message":{"plain":{"_0":body}}})).unwrap();
        bytes.extend((body.len() as u16).to_be_bytes());
        bytes.extend(body);
        socket.write_all(&bytes).unwrap();
    }
    let _guard = SESSION_TEST.lock().unwrap();
    for code in [0, 8, 9, 7] {
        let (fd, mut server) = sockets();
        let (tx, rx) = mpsc::channel();
        let mut req = request();
        req.kind = 3;
        req.socket_fd = fd.into_raw_fd();
        let trust = sample_trust();
        req.trust_record = Bytes::new(&trust);
        req.input = Bytes::new(br#"{"purpose":"identity_proof"}"#);
        let (status, op) = begin(&req, &tx);
        assert_eq!(status, 0);
        drop(trust);
        let _ = read(&mut server);
        send(
            &mut server,
            json!({"response":{"_1":{"handshake":{"_0":{"wireProtocolVersion":19}}}}}),
        );
        let m1 = read(&mut server);
        let data = STANDARD
            .decode(
                m1.pointer("/message/plain/_0/event/_0/pairingData/_0/data")
                    .unwrap()
                    .as_str()
                    .unwrap(),
            )
            .unwrap();
        let (_, mut bytes) = m2(
            data[5..37].try_into().unwrap(),
            if code == 9 { 9 } else { 0x33 },
        );
        if code == 8 {
            bytes.truncate(37)
        }
        if code == 7 {
            bytes = vec![6, 1, 2, 7, 1, 2]
        }
        let pairing = |data: &[u8]| json!({"event":{"_0":{"pairingData":{"_0":{"data":STANDARD.encode(data)}}}}});
        send(&mut server, pairing(&bytes));
        if code == 0 {
            let _ = read(&mut server);
            send(&mut server, pairing(&[6, 1, 4]));
        }
        let result = rx.recv_timeout(Duration::from_secs(4)).unwrap();
        assert_eq!(result.0, code);
        assert!(result.5.is_empty());
        assert_eq!(server.read(&mut [0; 1]).unwrap(), 0);
        release(op)
    }
}

#[cfg(any(feature = "private-proof", feature = "verified-device"))]
#[tokio::test]
async fn pinless_first_local_connection_consumes_identity_even_when_m5_fails() {
    use crate::pairing::tests::{SetupProof::*, setup_client};
    use std::os::fd::AsRawFd;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static EVENTS: AtomicUsize = AtomicUsize::new(0);
    extern "C" fn event(_: *mut c_void, _: *const Event) {
        EVENTS.fetch_add(1, Ordering::Relaxed);
    }

    let _guard = ENROLLMENT_TEST.lock().await;
    let mut identities = std::collections::HashSet::new();
    let mut stored = Vec::new();
    for (proof, expected) in [
        (BadSignature, Mismatch),
        (Missing, Unverified),
        (Disconnected, Transport),
        (WrongAccount, Mismatch),
        (Valid, Success),
    ] {
        let operation = Uuid::new_v4();
        let (status, instance, txt) = prepare(operation, c"test", 10_000_000_000);
        assert_eq!(status, Success as i32);
        // SAFETY: copy the instance while live and free each original buffer once.
        unsafe {
            assert!(
                identities.insert(slice::from_raw_parts(instance.data, instance.length).to_vec())
            );
            md_control_free_bytes(instance);
            md_control_free_bytes(txt);
        }
        let (client, accepted) = sockets();
        let client = std::net::TcpStream::from(client);
        client.set_nonblocking(true).unwrap();
        let mut req = request();
        req.kind = 1;
        req.operation_id = operation.into_bytes();
        req.grant_id = ZERO;
        req.connection_generation = ZERO;
        req.socket_fd = accepted.into_raw_fd();
        req.remaining_ns = 10_000_000_000;
        req.input = Bytes::new(br#"{"name":"test","model":"model"}"#);
        let (done, reply) = mpsc::channel::<Reply>();
        let mut op = ptr::null();
        // SAFETY: the request and output are valid, and done stays live through worker exit.
        let status = unsafe {
            md_control_start(
                &req,
                Some(event),
                Some(callback),
                ptr::from_ref(&done).cast_mut().cast(),
                &mut op,
            )
        };
        assert_eq!(status, Success as i32);
        assert_eq!(
            prepare(Uuid::new_v4(), c"test", 10_000_000_000).0,
            Blocked as i32
        );
        let (_other, second) = sockets();
        req.socket_fd = second.as_raw_fd();
        assert_eq!(begin(&req, &done), (Blocked as i32, ptr::null()));
        let socket = RpPairingSocket::new(TcpStream::from_std(client).unwrap());
        tokio::time::timeout(Duration::from_secs(10), setup_client(socket, proof))
            .await
            .unwrap();
        let answer = reply.recv_timeout(Duration::from_secs(3)).unwrap();
        release(op);
        assert_eq!(answer.0, expected as i32);
        assert_eq!(EVENTS.load(Ordering::Relaxed), 0);
        assert_eq!(begin(&req, &done), (Blocked as i32, ptr::null()));
        assert!(reply.try_recv().is_err());
        if !answer.5.is_empty() {
            stored.push(Trust::parse(&Secret::new(answer.5)).unwrap());
        }
        assert_eq!(stored.len(), usize::from(expected == Success));
    }
}

fn prepare(operation: Uuid, name: &CStr, remaining_ns: u64) -> (i32, OwnedBytes, OwnedBytes) {
    let mut instance = OwnedBytes::default();
    let mut txt = OwnedBytes::default();
    // SAFETY: both output slots are distinct and the UUID and C strings outlive the call.
    let status = unsafe {
        md_control_prepare_enrollment(
            operation.as_bytes(),
            name.as_ptr(),
            c"model".as_ptr(),
            remaining_ns,
            &mut instance,
            &mut txt,
        )
    };
    if status != Success as i32 {
        assert!(instance.data.is_null() && txt.data.is_null());
        assert_eq!((instance.length, txt.length), (0, 0));
    }
    (status, instance, txt)
}

#[cfg(not(any(feature = "private-proof", feature = "verified-device")))]
#[test]
fn default_enrollment_returns_empty_outputs() {
    let (status, instance, txt) = prepare(Uuid::new_v4(), c"test", 1_000_000_000);
    assert_eq!(status, Unsupported as i32);
    // SAFETY: both outputs are empty.
    unsafe {
        md_control_free_bytes(instance);
        md_control_free_bytes(txt);
    }
}

#[cfg(any(feature = "private-proof", feature = "verified-device"))]
#[test]
fn enrollment_returns_dns_txt_and_preserves_one_shot_identity_after_free() {
    let _guard = ENROLLMENT_TEST.blocking_lock();
    let operation = Uuid::new_v4();
    let limit = 10_000_000_000;
    assert_eq!(prepare(operation, c"test", 0).0, Expired as i32);
    assert_eq!(prepare(operation, c"\xff", limit).0, Invalid as i32);
    let oversized = std::ffi::CString::new("a".repeat(251)).unwrap();
    assert_eq!(prepare(operation, &oversized, limit).0, Invalid as i32);
    let (status, instance, txt) = prepare(operation, c"시험", limit);
    assert_eq!(status, Success as i32);
    assert_eq!(prepare(operation, c"other", limit).0, Blocked as i32);
    let copy = |bytes: OwnedBytes| {
        assert!(!bytes.data.is_null() && bytes.length > 0);
        // SAFETY: copy each returned slice while live and return it to Rust exactly once.
        unsafe {
            let value = slice::from_raw_parts(bytes.data, bytes.length).to_vec();
            md_control_free_bytes(bytes);
            value
        }
    };
    let instance = String::from_utf8(copy(instance)).unwrap();
    let txt = copy(txt);
    assert!(Material::consume(operation, "wrong", "model").is_err());
    let material = Material::consume(operation, "시험", "model").unwrap();
    assert_eq!(instance, material.file.identifier);
    let mut bytes = txt.as_slice();
    let records = material.info.mdns_txt_records(&instance);
    assert!(
        records
            .iter()
            .any(|(k, v)| k == "identifier" && *v == instance)
    );
    for (key, value) in records {
        let (len, rest) = bytes.split_first().unwrap();
        let (record, next) = rest.split_at(usize::from(*len));
        assert_eq!(record, format!("{key}={value}").as_bytes());
        bytes = next;
    }
    assert!(bytes.is_empty());
    assert!(Material::consume(operation, "시험", "model").is_err());
}

struct HidSession {
    binding: Binding,
    events: mpsc::Receiver<InputEvent>,
    state: Arc<Mutex<DeviceState>>,
}

impl Drop for HidSession {
    fn drop(&mut self) {
        let holds = ACTIVE
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|s| s.binding == self.binding))
            .unwrap_or(false);
        if holds {
            close_input_session(self.binding);
        }
    }
}

impl HidSession {
    fn tap(&self) -> (i32, i32) {
        run_input(self.binding, 7, json!({"type":"tap","x":0,"y":0}))
    }

    fn assert_tap(&self, id: u64, opens: usize) {
        assert_eq!(self.tap(), (Success as i32, Delivery::Submitted as i32));
        assert_eq!(
            self.events.try_iter().collect::<Vec<_>>(),
            [
                InputEvent::Contact((0, 0), true),
                InputEvent::Contact((0, 0), false)
            ]
        );
        let state = self.state.lock().unwrap();
        assert_eq!(state.opens, opens);
        assert_eq!(state.reports, [id, id]);
        drop(state);
        close_input_session(self.binding);
    }
}

fn hid_session(
    purpose: Purpose,
    deadline: Deadline,
) -> (HidSession, impl FnOnce() -> Reply + Send) {
    let _runtime = runtime().unwrap().enter();
    let binding = (Uuid::new_v4(), Uuid::new_v4());
    let limit = deadline.cap(10_000);
    let stop = Arc::new(Cancel::default());
    let mut reservation = Reservation::acquire(binding, deadline, stop.clone()).unwrap();
    let (tx, events) = mpsc::channel();
    let mut session = Session::for_test(binding, deadline, reservation.revoked.clone(), tx);
    session.purpose = purpose;
    let state = session.unprepared();
    let prepare = move || {
        let (tx, rx) = mpsc::channel::<Reply>();
        let work = Work {
            task: Task::Close,
            binding,
            deadline,
            started: now(),
            operation_id: Uuid::new_v4().into_bytes(),
            step_id: ZERO,
            peer: None,
            on_event: None,
            on_completion: callback,
            context: ptr::from_ref(&tx) as usize,
        };
        let op = Operation {
            stop,
            follow: Mutex::new(None),
        };
        let mut stage = Stage::None;
        let mut error_detail = None;
        let result = runtime().unwrap().block_on(limit.run(
            &op.stop,
            reservation.prepare_session(
                session,
                None,
                limit,
                &op.stop,
                &mut stage,
                &mut error_detail,
            ),
        ));
        finish_work(
            Running {
                op: &op,
                work: &work,
                stage,
                delivery: Delivery::NotSent,
                limit,
                restore: Some(reservation),
                error_detail,
            },
            result,
        );
        let reply = rx.try_recv().unwrap();
        assert_eq!(reply.1, Delivery::NotSent as i32);
        if reply.0 == Success as i32 {
            assert_eq!(reply.2, 0);
            assert_eq!(reply.5, br#"["display"]"#);
        }
        reply
    };
    (
        HidSession {
            binding,
            events,
            state,
        },
        prepare,
    )
}

fn prepared_hid() -> HidSession {
    let (device, prepare) = hid_session(Purpose::Control, Deadline::after(10_000_000_000));
    assert_eq!(prepare().0, Success as i32);
    device
}

#[test]
fn control_connect_reports_abi_stage_and_never_sends_test_input() {
    let _guard = SESSION_TEST.lock().unwrap();
    for (fault, expected, code) in [
        ("display", Unsupported, 6),
        ("open", Unsupported, 7),
        ("list", Protocol, 7),
        ("ambiguous", Unsupported, 8),
    ] {
        let (device, prepare) = hid_session(Purpose::Control, Deadline::after(3_000_000_000));
        {
            let mut state = device.state.lock().unwrap();
            match fault {
                "display" => {
                    state.display = Some(plist::to_value(&json!({"displays":[]})).unwrap())
                }
                "open" => state.fail_open = true,
                "list" => state.list_errors.push_back(Protocol),
                _ => state.surfaces = vec![surface(11), surface(12)],
            }
        }
        let reply = prepare();
        assert_eq!((reply.0, reply.2), (expected as i32, code));
        assert!(device.events.try_recv().is_err());
        assert!(ACTIVE.lock().unwrap().is_none());
    }
}

#[test]
fn direct_hid_tap_uses_selected_product_or_default_without_media() {
    let _guard = SESSION_TEST.lock().unwrap();
    for id in [257, 903] {
        let (device, prepare) = hid_session(Purpose::Control, Deadline::after(10_000_000_000));
        if id != 257 {
            let mut state = device.state.lock().unwrap();
            state.display = Some(
                plist::to_value(&json!({"displays":[{
                    "uniqueId":"internal","nativeSize":[600.1,799.9],"currentOrientation":"rot0"
                }]}))
                .unwrap(),
            );
            state.surfaces.push(surface(id));
        }
        assert_eq!(prepare().0, Success as i32);
        assert!(device.events.try_recv().is_err());
        device.assert_tap(id, 1);
    }
}

#[test]
fn ipad_pro_13_still_requires_hid_connection_and_service_list() {
    let _guard = SESSION_TEST.lock().unwrap();
    for expected in [Unsupported, Protocol] {
        let (device, prepare) = hid_session(Purpose::Control, Deadline::after(3_000_000_000));
        {
            let mut state = device.state.lock().unwrap();
            state.display = Some(ipad_pro_13("rot0"));
            state.fail_open = expected == Unsupported;
            state.list_errors.push_back(Protocol);
        }
        assert_eq!(prepare().0, expected as i32);
        assert!(device.events.try_recv().is_err());
    }
}

#[test]
fn ipad_pro_13_taps_follow_current_rotation_and_check_dimensions() {
    let _guard = SESSION_TEST.lock().unwrap();
    for (width, current, x, y, point) in [
        (2064, "rot0", 0.5, 0.5, Some((32768, 32768))),
        (2064, "rot0", 0.25, 0.0, Some((65535, 16384))),
        (2063, "rot0", 0.5, 0.5, None),
        (2064, "rot90", 0.25, 0.0, Some((16384, 0))),
    ] {
        let (device, prepare) = hid_session(Purpose::Control, Deadline::after(3_000_000_000));
        {
            let mut state = device.state.lock().unwrap();
            state.display = Some(ipad_pro_13("rot0"));
            state.surfaces = vec![surface(901), surface(902)];
        }
        assert_eq!(prepare().0, Success as i32);
        device.state.lock().unwrap().display = Some(ipad_pro_13(current));
        let panel = input::Panel {
            width,
            height: 2752,
            rotation: 90,
        };
        let result =
            run_input_on_panel(device.binding, 7, json!({"type":"tap","x":x,"y":y}), panel);
        if let Some(point) = point {
            assert_eq!(result, (Success as i32, Delivery::Submitted as i32));
            assert_eq!(
                device.events.try_iter().collect::<Vec<_>>(),
                [
                    InputEvent::Contact(point, true),
                    InputEvent::Contact(point, false)
                ]
            );
            assert_eq!(device.state.lock().unwrap().reports, [257, 257]);
            close_input_session(device.binding);
        } else {
            assert_eq!(result, (Blocked as i32, Delivery::NotSent as i32));
            assert!(device.events.try_recv().is_err());
        }
    }
}

#[test]
fn iphone_pro_1206x2622_portrait_open_touch_and_rotation_taps() {
    let _guard = SESSION_TEST.lock().unwrap();
    for (unique_id, expected_surface) in [(None, 257), (Some("internal"), 905)] {
        for (width, current, x, y, point) in [
            (1206, "rot0", 0.5, 0.5, Some((32768, 32768))),
            (1206, "rot0", 0.25, 0.75, Some((16384, 49151))),
            (1206, "rot90", 0.25, 0.75, Some((49151, 49151))),
            (1206, "rot180", 0.25, 0.75, Some((49151, 16384))),
            (1206, "rot270", 0.25, 0.75, Some((16384, 16384))),
            (1205, "rot0", 0.5, 0.5, None),
        ] {
            let (device, prepare) = hid_session(Purpose::Control, Deadline::after(3_000_000_000));
            {
                let mut state = device.state.lock().unwrap();
                state.display = Some(iphone_pro_1206x2622("rot0", unique_id));
                state.surfaces = vec![surface(905)];
            }
            assert_eq!(prepare().0, Success as i32);
            device.state.lock().unwrap().display = Some(iphone_pro_1206x2622(current, unique_id));
            let panel = input::Panel {
                width,
                height: 2622,
                rotation: 0,
            };
            let result =
                run_input_on_panel(device.binding, 7, json!({"type":"tap","x":x,"y":y}), panel);
            if let Some(point) = point {
                assert_eq!(result, (Success as i32, Delivery::Submitted as i32));
                assert_eq!(
                    device.events.try_iter().collect::<Vec<_>>(),
                    [
                        InputEvent::Contact(point, true),
                        InputEvent::Contact(point, false)
                    ]
                );
                assert_eq!(
                    device.state.lock().unwrap().reports,
                    [expected_surface, expected_surface]
                );
                close_input_session(device.binding);
            } else {
                assert_eq!(result, (Blocked as i32, Delivery::NotSent as i32));
                assert!(device.events.try_recv().is_err());
            }
        }
    }
}

#[test]
fn tap_reopens_once_on_disconnect_before_first_report() {
    let _guard = SESSION_TEST.lock().unwrap();
    for during_list in [false, true] {
        let device = prepared_hid();
        if during_list {
            device
                .state
                .lock()
                .unwrap()
                .list_errors
                .push_back(Transport);
        } else {
            device
                .state
                .lock()
                .unwrap()
                .writes
                .push_back(Ok(Delivery::NotSent));
        }
        device.assert_tap(257, 2);
    }
}

#[test]
fn tap_has_one_shared_reopen_attempt_and_none_after_submission() {
    let _guard = SESSION_TEST.lock().unwrap();
    let unsent = Ok(Delivery::NotSent);
    for (errors, writes, opens, submitted) in [
        (vec![Transport, Transport], vec![], 2, 0),
        (vec![Transport], vec![unsent], 2, 0),
        (vec![], vec![unsent, unsent], 2, 0),
        (vec![], vec![Err(Transport)], 1, 1),
        (vec![], vec![Ok(Delivery::Submitted), unsent], 1, 1),
        (vec![], vec![Ok(Delivery::Submitted), Err(Transport)], 1, 2),
    ] {
        let device = prepared_hid();
        {
            let mut state = device.state.lock().unwrap();
            state.list_errors = errors.into();
            state.writes = writes.into();
        }
        let delivery = if submitted == 0 {
            Delivery::NotSent
        } else {
            Delivery::Uncertain
        };
        assert_eq!(device.tap(), (Transport as i32, delivery as i32));
        assert_eq!(device.state.lock().unwrap().opens, opens);
        assert_eq!(device.events.try_iter().count(), submitted);
        assert!(ACTIVE.lock().unwrap().is_none());
    }
}

#[test]
fn interruption_on_the_second_report_retires_the_session() {
    let _guard = SESSION_TEST.lock().unwrap();
    for error in [Transport, Cancelled, Expired] {
        let device = prepared_hid();
        device.state.lock().unwrap().writes = [Ok(Delivery::Submitted), Err(error)].into();
        assert_eq!(device.tap(), (error as i32, Delivery::Uncertain as i32));
        assert_eq!(device.events.try_iter().count(), 2);
        assert_eq!(device.state.lock().unwrap().opens, 1);
        assert!(ACTIVE.lock().unwrap().is_none());
    }
}

#[test]
fn tap_rechecks_the_fallback_surface_even_when_its_id_is_unchanged() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (device, prepare) = hid_session(Purpose::Control, Deadline::after(3_000_000_000));
    let mut fallback = surface(257);
    fallback.product = Some("CoreDevice touchscreen(nil)".into());
    device.state.lock().unwrap().surfaces.push(fallback);
    assert_eq!(prepare().0, Success as i32);
    device.state.lock().unwrap().surfaces[0].product = Some("CoreDevice touchscreen(other)".into());
    assert_eq!(device.tap(), (Unsupported as i32, Delivery::NotSent as i32));
    assert_eq!(device.state.lock().unwrap().opens, 1);
    assert!(device.events.try_recv().is_err());
}

#[test]
fn changed_surface_display_or_malformed_list_blocks_the_tap() {
    let _guard = SESSION_TEST.lock().unwrap();
    for (fault, expected, opens) in [
        ("surface", Unsupported, 1),
        ("reopened", Unsupported, 2),
        ("display", Blocked, 1),
        ("list", Protocol, 1),
    ] {
        let device = prepared_hid();
        {
            let mut state = device.state.lock().unwrap();
            match fault {
                "surface" => state.surfaces.push(surface(17)),
                "reopened" => {
                    state.list_errors.push_back(Transport);
                    state.surfaces.push(surface(17));
                }
                "display" => state.display = Some(plist::to_value(&json!({"displays":[{
                    "uniqueId":"changed","displayId":1,"nativeSize":[600,800],"currentOrientation":0
                }]})).unwrap()),
                _ => state.list_errors.push_back(Protocol),
            }
        }
        assert_eq!(device.tap(), (expected as i32, Delivery::NotSent as i32));
        assert_eq!(device.state.lock().unwrap().opens, opens);
        assert!(device.events.try_recv().is_err());
        if fault == "surface" {
            device.state.lock().unwrap().surfaces.pop();
            assert_eq!(device.tap(), (Success as i32, Delivery::Submitted as i32));
        }
        if expected != Protocol {
            close_input_session(device.binding);
        }
    }
}

#[test]
fn cancelling_tap_during_recheck_prevents_reopening() {
    let _guard = SESSION_TEST.lock().unwrap();
    let device = prepared_hid();
    device
        .state
        .lock()
        .unwrap()
        .list_errors
        .push_back(Transport);
    device.state.lock().unwrap().before_list = Some(Box::new(|| {
        ACTIVE
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .operation_stop
            .as_ref()
            .unwrap()
            .cancel();
    }));
    assert_eq!(device.tap(), (Cancelled as i32, Delivery::NotSent as i32));
    assert!(device.events.try_recv().is_err());
    assert_eq!(device.state.lock().unwrap().opens, 1);
    assert!(ACTIVE.lock().unwrap().is_none());
}

fn close_input_session(binding: Binding) {
    let mut req = request();
    req.connection_generation = binding.0.into_bytes();
    req.grant_id = binding.1.into_bytes();
    let (tx, rx) = mpsc::channel();
    let (status, op) = begin(&req, &tx);
    assert_eq!(status, 0);
    assert_eq!(rx.recv_timeout(Duration::from_secs(4)).unwrap().0, 0);
    release(op);
    assert!(ACTIVE.lock().unwrap().is_none());
}

fn front_app(binding: Binding) -> Value {
    let mut query = request();
    query.kind = 4;
    query.connection_generation = binding.0.into_bytes();
    query.grant_id = binding.1.into_bytes();
    query.input = Bytes::new(br#"{"query":"front_app"}"#);
    let (tx, rx) = mpsc::channel();
    let (status, op) = begin(&query, &tx);
    assert_eq!(status, Success as i32);
    let reply = rx.recv_timeout(Duration::from_secs(4)).unwrap();
    release(op);
    assert_eq!(reply.0, Success as i32);
    serde_json::from_slice(&reply.5).unwrap()
}

#[test]
fn unconfirmed_text_keeps_control() {
    let _guard = SESSION_TEST.lock().unwrap();
    for delivery in [Delivery::NotSent, Delivery::Failed] {
        let device = prepared_hid();
        let stop = Arc::new(Cancel::default());
        let (tx, rx) = mpsc::channel::<Reply>();
        let limit = Deadline::after(1_000_000_000);
        let work = Work {
            task: Task::Close,
            binding: device.binding,
            deadline: limit,
            started: now(),
            operation_id: Uuid::new_v4().into_bytes(),
            step_id: Uuid::new_v4().into_bytes(),
            peer: None,
            on_event: None,
            on_completion: callback,
            context: ptr::from_ref(&tx) as usize,
        };
        let restore = Reservation::take(device.binding, Access::Input, stop.clone()).unwrap();
        finish_work(
            Running {
                op: &Operation {
                    stop,
                    follow: Mutex::new(None),
                },
                work: &work,
                stage: Stage::Input,
                delivery,
                limit,
                restore: Some(restore),
                error_detail: None,
            },
            Err(TextUnconfirmed),
        );
        let reply = rx.try_recv().unwrap();
        assert_eq!((reply.0, reply.1), (12, delivery as i32));
        assert!(reply.5.is_empty());
        device.assert_tap(257, 1);
    }
}

#[test]
fn name_not_unique_keeps_control_and_hides_names() {
    let _guard = SESSION_TEST.lock().unwrap();
    let device = prepared_hid();
    let stop = Arc::new(Cancel::default());
    let limit = Deadline::after(60_000_000_000);
    let (tx, rx) = mpsc::channel::<Reply>();
    let work = Work {
        task: Task::Close,
        binding: device.binding,
        deadline: limit,
        started: now(),
        operation_id: Uuid::new_v4().into_bytes(),
        step_id: Uuid::new_v4().into_bytes(),
        peer: None,
        on_event: None,
        on_completion: callback,
        context: ptr::from_ref(&tx) as usize,
    };
    let restore = Reservation::take(device.binding, Access::Input, stop.clone()).unwrap();
    finish_work(
        Running {
            op: &Operation {
                stop,
                follow: Mutex::new(None),
            },
            work: &work,
            stage: Stage::Input,
            delivery: Delivery::NotSent,
            limit,
            restore: Some(restore),
            error_detail: None,
        },
        Err(NameNotUnique),
    );
    let reply = rx.try_recv().unwrap();
    assert_eq!((reply.0, reply.1), (13, Delivery::NotSent as i32));
    assert!(reply.5.is_empty());
    device.assert_tap(257, 1);
}

#[test]
fn front_app_is_read_on_one_connection_and_close_says_goodbye() {
    let _guard = SESSION_TEST.lock().unwrap();
    let device = prepared_hid();
    let (wire, phone) = screen_text::tests::phone();
    device.state.lock().unwrap().screen_text.push_back(wire);
    let served = runtime().unwrap().spawn(phone.serve());
    for _ in 0..2 {
        assert_eq!(
            front_app(device.binding),
            json!({"pid": screen_text::tests::APP})
        );
    }
    device.assert_tap(257, 1);
    let phone = runtime().unwrap().block_on(served).unwrap();
    assert_eq!((phone.requests, phone.goodbye), (2, true));
}

#[test]
fn front_app_without_an_answer_keeps_control_and_stops_asking() {
    let _guard = SESSION_TEST.lock().unwrap();
    let device = prepared_hid();
    for _ in 0..4 {
        let (wire, mut phone) = screen_text::tests::phone();
        phone.mute = true;
        device.state.lock().unwrap().screen_text.push_back(wire);
        runtime().unwrap().spawn(phone.serve());
    }
    for _ in 0..3 {
        assert_eq!(front_app(device.binding), json!({"pid": null}));
    }
    let asked = std::time::Instant::now();
    assert_eq!(front_app(device.binding), json!({"pid": null}));
    assert!(asked.elapsed() < Duration::from_millis(500));
    assert_eq!(device.state.lock().unwrap().screen_text.len(), 1);
    device.assert_tap(257, 1);
}

#[test]
fn close_during_hid_query_revokes_tunnel() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (device, prepare) = hid_session(Purpose::Control, Deadline::after(10_000_000_000));
    let (tx, rx) = mpsc::channel();
    device.state.lock().unwrap().pending = true;
    device.state.lock().unwrap().before_list = Some(Box::new(move || tx.send(()).unwrap()));
    let preparing = std::thread::spawn(prepare);
    rx.recv_timeout(Duration::from_secs(2)).unwrap();
    close_input_session(device.binding);
    assert_eq!(preparing.join().unwrap().0, Cancelled as i32);
    assert!(device.events.try_recv().is_err());
}

#[test]
fn idle_grant_expiry_revokes_prepared_hid() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (device, prepare) = hid_session(Purpose::Control, Deadline::after(500_000_000));
    assert_eq!(prepare().0, Success as i32);
    let revoked = ACTIVE.lock().unwrap().as_ref().unwrap().revoked.clone();
    runtime().unwrap().block_on(async {
        tokio::time::timeout(Duration::from_secs(2), revoked.wait())
            .await
            .unwrap();
    });
    assert!(ACTIVE.lock().unwrap().is_none());
    assert!(device.events.try_recv().is_err());
}

#[cfg(any(feature = "private-proof", feature = "verified-device"))]
#[test]
fn new_enrollment_replaces_only_an_unconsumed_identity() {
    let _guard = ENROLLMENT_TEST.blocking_lock();
    let first = Uuid::new_v4();
    let retry = Uuid::new_v4();
    let advertise = |operation| {
        let (status, instance, txt) = prepare(operation, c"test", 180_000_000_000);
        assert_eq!(status, Success as i32);
        // SAFETY: the instance is copied before returning both live buffers once.
        unsafe {
            let id = slice::from_raw_parts(instance.data, instance.length).to_vec();
            md_control_free_bytes(instance);
            md_control_free_bytes(txt);
            id
        }
    };
    let old = advertise(first);
    let new = advertise(retry);
    assert_ne!(old, new);
    assert!(matches!(
        Material::consume(first, "test", "model"),
        Err(Blocked)
    ));
    let material = Material::consume(retry, "test", "model").unwrap();
    assert_eq!(material.file.identifier.as_bytes(), new);
    assert_eq!(
        prepare(Uuid::new_v4(), c"test", 1_000_000_000).0,
        Blocked as i32
    );
    drop(material);
    assert!(matches!(
        Material::consume(retry, "test", "model"),
        Err(Blocked)
    ));
}

#[cfg(not(feature = "verified-device"))]
#[test]
fn observe_requires_verified_device() {
    let (tx, _rx) = mpsc::channel();
    let mut req = request();
    req.kind = 3;
    req.socket_fd = 0;
    req.input = Bytes::new(br#"{"purpose":"observe"}"#);
    req.trust_record = Bytes::new(b"trust");
    assert_eq!(begin(&req, &tx), (Unsupported as i32, ptr::null()));
}

#[cfg(feature = "verified-device")]
#[test]
fn observe_connect_skips_touch_and_rejects_input_without_losing_observations() {
    use std::os::fd::AsRawFd;
    extern "C" fn event(_: *mut c_void, _: *const Event) {}
    let _guard = SESSION_TEST.lock().unwrap();
    let (fd, _peer) = sockets();
    let trust = crate::pairing::tests::sample_trust();
    let mut req = request();
    req.kind = 3;
    req.socket_fd = fd.as_raw_fd();
    req.input = Bytes::new(br#"{"purpose":"observe"}"#);
    req.trust_record = Bytes::new(&trust);
    // SAFETY: the request and both borrowed buffers remain live through parsing.
    let work = unsafe { Work::parse(&req, Some(event), callback, 0, now()) }.unwrap();
    let Task::Connect(_, purpose @ Purpose::Observe, None) = work.task else {
        panic!()
    };
    let (device, prepare) = hid_session(purpose, Deadline::after(10_000_000_000));
    device.state.lock().unwrap().fail_open = true;
    assert_eq!(prepare().0, Success as i32);
    assert_eq!(device.tap(), (Unsupported as i32, Delivery::NotSent as i32));
    assert_eq!(
        run_input(device.binding, 7, json!({"type":"home"})),
        (Unsupported as i32, Delivery::NotSent as i32)
    );
    let mut query = request();
    query.kind = 4;
    query.connection_generation = device.binding.0.into_bytes();
    query.grant_id = device.binding.1.into_bytes();
    query.input = Bytes::new(br#"{"query":"display"}"#);
    let (tx, rx) = mpsc::channel();
    let (status, op) = begin(&query, &tx);
    assert_eq!(status, Success as i32);
    let reply = rx.recv_timeout(Duration::from_secs(4)).unwrap();
    release(op);
    assert_eq!(reply.0, Success as i32);
    assert_eq!(
        serde_json::from_slice::<Value>(&reply.5).unwrap()["display_id"],
        1
    );
    close_input_session(device.binding);
    assert_eq!(device.state.lock().unwrap().opens, 0);
    assert!(device.events.try_recv().is_err());
}

#[cfg(feature = "verified-device")]
#[test]
fn connect_input_validates_optional_ddi_path() {
    use std::os::fd::AsRawFd;
    extern "C" fn event(_: *mut c_void, _: *const Event) {}
    let (fd, _peer) = sockets();
    let trust = crate::pairing::tests::sample_trust();
    let mut req = request();
    req.kind = 3;
    req.socket_fd = fd.as_raw_fd();
    req.trust_record = Bytes::new(&trust);

    for bad in [
        br#"{"purpose":"control","ddi_path":""}"#.as_slice(),
        br#"{"purpose":"control","ddi_path":"/tmp/bad\npath"}"#.as_slice(),
    ] {
        req.input = Bytes::new(bad);
        // SAFETY: the request and both borrowed buffers remain live through parsing.
        assert_eq!(
            unsafe { Work::parse(&req, Some(event), callback, 0, now()) }.err(),
            Some(Invalid)
        );
    }

    req.input = Bytes::new(br#"{"purpose":"control","ddi_path":"/tmp/ddi-cache"}"#);
    // SAFETY: the request and both borrowed buffers remain live through parsing.
    let work = unsafe { Work::parse(&req, Some(event), callback, 0, now()) }.unwrap();
    let Task::Connect(_, Purpose::Control, Some(path)) = work.task else {
        panic!()
    };
    assert_eq!(path, PathBuf::from("/tmp/ddi-cache"));
}

#[cfg(not(feature = "verified-device"))]
#[test]
fn attach_requires_verified_device() {
    let (tx, _rx) = mpsc::channel();
    let mut req = request();
    req.kind = 7;
    req.socket_fd = 0;
    req.input = Bytes::new(br#"{"purpose":"control"}"#);
    req.trust_record = Bytes::new(b"token");
    assert_eq!(begin(&req, &tx), (Unsupported as i32, ptr::null()));
}

#[test]
fn attach_requires_a_socket_credential_and_input() {
    let (tx, _rx) = mpsc::channel();
    let valid = || {
        let mut req = request();
        req.kind = 7;
        req.socket_fd = 0;
        req.input = Bytes::new(br#"{"purpose":"control"}"#);
        req.trust_record = Bytes::new(b"token");
        req
    };
    let faults: [fn(&mut Request); 5] = [
        |req| req.socket_fd = -1,
        |req| req.trust_record = Bytes::new(&[]),
        |req| req.input = Bytes::new(&[]),
        |req| req.step_id = [9; 16],
        |req| req.kind = 8,
    ];
    for fault in faults {
        let mut req = valid();
        fault(&mut req);
        assert_eq!(begin(&req, &tx), (Invalid as i32, ptr::null()));
    }
}

#[cfg(feature = "verified-device")]
fn begin_attach(tx: &mpsc::Sender<Reply>) -> (*const Operation, std::net::TcpStream) {
    let (fd, mut relay) = sockets();
    let mut req = request();
    req.kind = 7;
    req.socket_fd = fd.into_raw_fd();
    req.input = Bytes::new(br#"{"purpose":"control"}"#);
    req.trust_record = Bytes::new(b"per-session");
    let (status, op) = begin(&req, tx);
    assert_eq!(status, Success as i32);
    let mut line = Vec::new();
    while line.last() != Some(&b'\n') {
        let mut byte = [0];
        relay.read_exact(&mut byte).unwrap();
        line.push(byte[0]);
    }
    assert_eq!(
        serde_json::from_slice::<Value>(&line).unwrap(),
        json!({"op":"attach","token":"per-session"})
    );
    (op, relay)
}

#[cfg(feature = "verified-device")]
#[test]
fn attach_reports_the_busy_owner_without_a_follow_up_connection() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (tx, rx) = mpsc::channel();
    let (op, mut relay) = begin_attach(&tx);
    relay
        .write_all(b"{\"error\":\"busy\",\"owner\":\"mac\"}\n")
        .unwrap();
    let reply = rx.recv_timeout(Duration::from_secs(4)).unwrap();
    assert_eq!((reply.0, reply.1, reply.2), (Blocked as i32, 0, 5));
    assert_eq!(reply.5, b"attach_busy:mac");
    release(op);
    assert_eq!(relay.read(&mut [0; 1]).unwrap(), 0);
    assert!(ACTIVE.lock().unwrap().is_none());
}

#[cfg(feature = "verified-device")]
#[test]
fn attach_reaches_rsd_through_the_shared_tunnel_and_releases_it() {
    let _guard = SESSION_TEST.lock().unwrap();
    let (tx, rx) = mpsc::channel();
    let (op, mut relay) = begin_attach(&tx);
    relay
        .write_all(b"{\"client_address\":\"fd12::2\",\"server_address\":\"fd12::1\",\"mtu\":16000,\"server_rsd_port\":58783}\n")
        .unwrap();
    let mut length = [0; 4];
    relay.read_exact(&mut length).unwrap();
    let mut packet = vec![0; u32::from_be_bytes(length) as usize];
    relay.read_exact(&mut packet).unwrap();
    assert_eq!((packet[0] >> 4, packet[6]), (6, 6));
    assert_eq!(
        packet[8..24],
        "fd12::2".parse::<std::net::Ipv6Addr>().unwrap().octets()
    );
    assert_eq!(
        packet[24..40],
        "fd12::1".parse::<std::net::Ipv6Addr>().unwrap().octets()
    );
    assert_eq!(packet[42..44], 58783u16.to_be_bytes());
    assert_eq!(packet[53] & 0x12, 0x02);
    // SAFETY: the operation is retained by this test until release.
    unsafe { md_control_cancel(op) };
    let cancelled = Instant::now();
    while relay.read(&mut [0; 256]).unwrap() != 0 {}
    assert!(cancelled.elapsed() < Duration::from_secs(1));
    let reply = rx.recv_timeout(Duration::from_secs(4)).unwrap();
    assert_eq!((reply.0, reply.1, reply.2), (Cancelled as i32, 0, 6));
    release(op);
    assert!(ACTIVE.lock().unwrap().is_none());
}
