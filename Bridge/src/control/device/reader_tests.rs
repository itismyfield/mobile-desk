use super::hid_peer::{
    HTTP2_MAGIC_LEN, HidPeer, Input, REPLY_STREAM, XPC_HEADER_LEN, data_frame, with_paused_clock,
};
use super::input_tests::session;
use super::*;
use crate::control::batch::BatchInput;
use crate::control::session::{DeviceCommand, run_command};
use idevice::dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader};
use idevice::xpc::{Dictionary, XPCMessage, XPCObject};
use serde_json::json;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};
use tokio::task::JoinHandle;

const READER_PID: u64 = 12;
const SIGKILL: u64 = 9;

#[derive(Default)]
struct Reader {
    answers_left: Option<usize>,
    first_answer_after: Duration,
    signals: Vec<(u64, u64)>,
    launches: usize,
    lines: Vec<JoinHandle<()>>,
}

#[derive(Clone, Default)]
pub(super) struct ReaderPeer(Arc<std::sync::Mutex<Reader>>);

impl ReaderPeer {
    pub(super) fn dial(&self, name: &str) -> DuplexStream {
        let (client, wire) = tokio::io::duplex(1 << 20);
        let peer = self.clone();
        if name == APP_SERVICE {
            tokio::spawn(async move { peer.serve_apps(wire).await });
        } else {
            let line = tokio::spawn(async move {
                let _ = peer.serve_screen(wire).await;
            });
            self.with(|reader| reader.lines.push(line));
        }
        client
    }

    fn with<T>(&self, look: impl FnOnce(&mut Reader) -> T) -> T {
        look(&mut self.0.lock().unwrap())
    }

    fn stop_answering_after(&self, answers: usize) {
        self.with(|reader| reader.answers_left = Some(answers));
    }

    async fn serve_screen(&self, mut wire: DuplexStream) -> Result<(), idevice::IdeviceError> {
        let mut first_answer_after = self.with(|reader| reader.first_answer_after);
        loop {
            let message = Message::from_reader(&mut wire).await?;
            if message.data.as_ref().and_then(Value::as_string) != Some("processDataFromHost:") {
                continue;
            }
            let silent = self.with(|reader| match &mut reader.answers_left {
                Some(0) => true,
                Some(left) => {
                    *left -= 1;
                    false
                }
                None => false,
            });
            if silent {
                continue;
            }
            tokio::time::sleep(std::mem::take(&mut first_answer_after)).await;
            let answer = archive(shown(&message));
            let message = Message::new(
                MessageHeader::new(0, 1, 1, 0, 0, false),
                PayloadHeader::method_invocation(),
                Some(Aux::from_values(vec![AuxValue::archived_value(
                    Value::Data(answer),
                )])),
                Some("processDataFromRemoteDevice:".into()),
            );
            wire.write_all(&message.serialize()).await?;
        }
    }

    async fn serve_apps(&self, mut wire: DuplexStream) {
        let mut pending = Vec::new();
        if wire.read_exact(&mut [0; HTTP2_MAGIC_LEN]).await.is_err() {
            return;
        }
        let mut header = [0; 9];
        while wire.read_exact(&mut header).await.is_ok() {
            let length = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
            let mut body = vec![0; length];
            wire.read_exact(&mut body).await.unwrap();
            if header[3] != 0 || header[8] == REPLY_STREAM {
                continue;
            }
            pending.extend(body);
            while let Ok(message) = XPCMessage::decode(&pending) {
                let length = u64::from_le_bytes(pending[8..16].try_into().unwrap()) as usize;
                pending.drain(..XPC_HEADER_LEN + length);
                let request = message.message.as_ref().and_then(XPCObject::as_dictionary);
                if let Some(output) = request.and_then(|request| self.answer_app(request)) {
                    let reply = [("CoreDevice.output".to_owned(), output)];
                    let reply = XPCObject::Dictionary(reply.into_iter().collect());
                    wire.write_all(&data_frame(REPLY_STREAM, reply))
                        .await
                        .unwrap();
                }
            }
        }
    }

    fn answer_app(&self, request: &Dictionary) -> Option<XPCObject> {
        let feature = request.get("CoreDevice.featureIdentifier")?.as_string()?;
        let input = request.get("CoreDevice.input")?.as_dictionary()?;
        let reader = json!({
            "processIdentifier": READER_PID,
            "executableURL": { "relative": "file:///usr/libexec/axauditd" },
        });
        match feature.rsplit('.').next()? {
            "listprocesses" => Some(object(json!({ "processTokens": [
                { "processIdentifier": 1, "executableURL": { "relative": "file:///sbin/launchd" } },
                { "processIdentifier": 2 },
                reader,
            ]}))),
            "sendsignaltoprocess" => {
                let process = input.get("process")?.as_dictionary()?;
                let number = |value: &XPCObject| plist_number(value);
                let pid = number(process.get("processIdentifier")?);
                let signal = number(input.get("signal")?);
                self.with(|reader| {
                    reader.signals.push((pid, signal));
                    reader.answers_left = None;
                    for line in reader.lines.drain(..) {
                        line.abort();
                    }
                });
                let mut reply = object(json!({ "process": reader, "signal": signal }));
                if let XPCObject::Dictionary(fields) = &mut reply {
                    let now = std::time::SystemTime::now();
                    fields.insert("deviceTimestamp".into(), XPCObject::Date(now));
                }
                Some(reply)
            }
            "launchapplication" => {
                self.with(|reader| reader.launches += 1);
                Some(object(json!({ "processToken": {
                    "processIdentifierVersion": 1,
                    "processIdentifier": 50,
                    "executableURL": { "relative": "file:///Calculator" },
                    "auditToken": [1],
                }})))
            }
            other => panic!("unexpected request {other}"),
        }
    }
}

fn plist_number(value: &XPCObject) -> u64 {
    match value {
        XPCObject::Int64(value) => *value as u64,
        XPCObject::UInt64(value) => *value,
        other => panic!("not a number: {other:?}"),
    }
}

fn object(value: serde_json::Value) -> XPCObject {
    plist::to_value(&value).unwrap().into()
}

fn archive(root: serde_json::Value) -> Vec<u8> {
    let mut bytes = Vec::new();
    let mut value = plist::to_value(&json!({ "$objects": ["$null", root] })).unwrap();
    let mut top = plist::Dictionary::new();
    top.insert("root".into(), Value::Uid(plist::Uid::new(1)));
    let fields = value.as_dictionary_mut().unwrap();
    fields.insert("$top".into(), Value::Dictionary(top));
    value.to_writer_binary(&mut bytes).unwrap();
    bytes
}

fn objects(bytes: &[u8]) -> Vec<Value> {
    let archive: plist::Dictionary = plist::from_bytes(bytes).unwrap();
    archive["$objects"].as_array().unwrap().clone()
}

fn shown(request: &Message) -> serde_json::Value {
    let Some(AuxValue::Array(bytes)) = request.aux.as_ref().and_then(|aux| aux.values.first())
    else {
        panic!("a request without an argument");
    };
    let request = objects(bytes);
    let request = objects(request.iter().find_map(Value::as_data).unwrap());
    let field = |name: &str| {
        request
            .iter()
            .filter_map(Value::as_dictionary)
            .find_map(|fields| fields.get(name))
    };
    let kind = field("requestType").and_then(Value::as_signed_integer);
    let asked = field("objectID").map(|id| match id {
        Value::Uid(id) => request[id.get() as usize].as_signed_integer(),
        id => id.as_signed_integer(),
    });
    let element = |id: i64| json!({ "pid": 70, "objectID": id, "isApplicationElement": id == 1 });
    let frame = json!({ "NS.rectval": "{{0, 0}, {1000, 1000}}" });
    let result = match (kind, asked.flatten()) {
        (Some(4), _) => element(1),
        (Some(5), Some(1)) => json!({
            "NS.keys": [21, 9],
            "NS.objects": [frame, { "NS.objects": [element(2), element(3)] }],
        }),
        (Some(5), Some(id)) => json!({
            "NS.keys": [21, 33],
            "NS.objects": [frame, format!("label {id}")],
        }),
        other => panic!("unexpected request {other:?}"),
    };
    json!({ "associatedRequestType": kind, "resultData": result })
}

fn connected(reader: &ReaderPeer) -> (LiveDeviceSession, HidPeer) {
    let keys = HidPeer::default();
    let mut session = session(&keys);
    session.reader_peer = Some(reader.clone());
    (session, keys)
}

async fn labels(session: &mut LiveDeviceSession) -> Vec<String> {
    let screen = session.read_screen(false).await.unwrap();
    screen.elements.into_iter().map(|e| e.label).collect()
}

#[test]
fn a_read_cut_off_by_a_network_change_works_again_within_five_seconds() {
    with_paused_clock(|| async {
        for answered_before_the_cut in [0, 1, 3] {
            let reader = ReaderPeer::default();
            let (mut session, _) = connected(&reader);
            let whole = ["label 2", "label 3"];
            assert_eq!(labels(&mut session).await, whole);
            reader.stop_answering_after(answered_before_the_cut);
            let started = Instant::now();
            assert_eq!(labels(&mut session).await, whole);
            assert!(started.elapsed() < Duration::from_secs(5));
            let signals = reader.with(|reader| reader.signals.clone());
            assert_eq!(signals, [(READER_PID, SIGKILL)]);
        }
    });
}

#[test]
fn a_screen_that_is_only_slow_to_answer_is_still_read() {
    with_paused_clock(|| async {
        let reader = ReaderPeer::default();
        reader.with(|reader| reader.first_answer_after = Duration::from_secs(3));
        let (mut session, _) = connected(&reader);
        assert_eq!(labels(&mut session).await, ["label 2", "label 3"]);
    });
}

#[test]
fn going_home_and_opening_an_app_do_not_wait_for_a_reader_that_does_not_answer() {
    with_paused_clock(|| async {
        for action in [
            json!({ "op": "home" }),
            json!({ "op": "key", "key": "home" }),
            json!({ "op": "open", "bundle_id": "com.apple.calculator" }),
        ] {
            for read_before in [false, true] {
                let reader = ReaderPeer::default();
                let (mut session, keys) = connected(&reader);
                if read_before {
                    session.read_screen(false).await.unwrap();
                }
                reader.stop_answering_after(0);
                let input = json!({ "actions": [action], "return_screen": true });
                let input = BatchInput::parse_json(&input.to_string()).unwrap();
                let command = DeviceCommand::Batch {
                    spec: input.into_spec(),
                    full: false,
                    screenshot: None,
                };
                let started = Instant::now();
                let body = run_command(&mut session, &command, None).await.unwrap();
                assert!(started.elapsed() < Duration::from_secs(2), "{body}");
                assert_eq!((&body["ok"], &body["executed"]), (&json!(true), &json!(1)));
                assert_eq!(
                    body["screen_error"],
                    "device driver error: screen read failed: Expired"
                );
                let pressed = keys.take().await;
                let pressed = pressed.iter().filter(|key| key.input == Input::Keys(1));
                let launched = reader.with(|reader| reader.launches);
                assert_eq!(pressed.count().min(1) + launched, 1);
            }
        }
    });
}
