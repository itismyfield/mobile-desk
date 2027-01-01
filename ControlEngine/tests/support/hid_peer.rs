#![allow(dead_code)]

use idevice::xpc::{Dictionary, XPCMessage, XPCObject};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};
use tokio::task::JoinHandle;
use tokio::time::{Duration, Instant};

pub const HTTP2_MAGIC_LEN: usize = 24;
pub const XPC_HEADER_LEN: usize = 24;
pub const REPLY_STREAM: u8 = 3;
const KEYBOARD_ID: u64 = 900;
const TOUCH_REPORT: u8 = 0x09;
const CONTACT: u8 = 0xc2;

const STACK: usize = 16 << 20;

pub fn with_paused_clock<F: Future<Output = ()> + 'static>(test: fn() -> F) {
    let run = move || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(test());
    };
    let thread = std::thread::Builder::new().stack_size(STACK).spawn(run);
    if let Err(panic) = thread.unwrap().join() {
        std::panic::resume_unwind(panic);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Input {
    Touch(bool),
    Keys(u32),
}

#[derive(Debug, Clone, Copy)]
pub struct Received {
    pub connection: usize,
    pub after_open: Duration,
    pub at: Instant,
    pub input: Input,
}

#[derive(Default)]
struct Log {
    opened: usize,
    received: Vec<Received>,
    resets: usize,
    removals: usize,
}

#[derive(Clone, Default)]
pub struct HidPeer {
    log: Arc<Mutex<Log>>,
    lines: Arc<Mutex<Vec<JoinHandle<()>>>>,
}

impl HidPeer {
    pub fn dial(&self) -> DuplexStream {
        let (client, device) = tokio::io::duplex(1 << 20);
        let connection = {
            let mut log = self.log.lock().unwrap();
            log.opened += 1;
            log.opened
        };
        let line = Line {
            log: self.log.clone(),
            connection,
            opened: Instant::now(),
            keyboard: None,
        };
        let task = tokio::spawn(async move {
            let _ = line.serve(device).await;
        });
        self.lines.lock().unwrap().push(task);
        client
    }

    pub async fn hang_up(&self) {
        let lines = std::mem::take(&mut *self.lines.lock().unwrap());
        for line in lines {
            line.abort();
            let _ = line.await;
        }
    }

    pub async fn take(&self) -> Vec<Received> {
        for _ in 0..32 {
            tokio::task::yield_now().await;
        }
        std::mem::take(&mut self.log.lock().unwrap().received)
    }

    pub fn opened(&self) -> usize {
        self.log.lock().unwrap().opened
    }

    pub fn resets(&self) -> usize {
        self.log.lock().unwrap().resets
    }

    pub fn removals(&self) -> usize {
        self.log.lock().unwrap().removals
    }
}

struct Line {
    log: Arc<Mutex<Log>>,
    connection: usize,
    opened: Instant,
    keyboard: Option<Dictionary>,
}

impl Line {
    async fn serve(mut self, mut wire: DuplexStream) -> std::io::Result<()> {
        wire.read_exact(&mut [0; HTTP2_MAGIC_LEN]).await?;
        let mut pending = Vec::new();
        loop {
            let mut header = [0; 9];
            wire.read_exact(&mut header).await?;
            let length = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
            let mut body = vec![0; length];
            wire.read_exact(&mut body).await?;
            if header[3] != 0 || header[8] == REPLY_STREAM {
                continue;
            }
            pending.extend(body);
            while let Ok(message) = XPCMessage::decode(&pending) {
                let length = u64::from_le_bytes(pending[8..16].try_into().unwrap()) as usize;
                pending.drain(..XPC_HEADER_LEN + length);
                let request = message
                    .message
                    .as_ref()
                    .and_then(XPCObject::as_dictionary)
                    .and_then(|message| message.get("payload"))
                    .and_then(XPCObject::as_dictionary)
                    .and_then(|payload| payload.first());
                if let Some((operation, argument)) = request
                    && let Some(reply) = self.answer(operation, argument)
                {
                    wire.write_all(&data_frame(REPLY_STREAM, reply)).await?;
                }
            }
        }
    }

    fn answer(&mut self, operation: &str, argument: &XPCObject) -> Option<XPCObject> {
        let first = argument.as_dictionary().and_then(|value| value.get("_0"));
        match operation {
            "connectedServices" => {
                let services = std::iter::once(touchscreen())
                    .chain(self.keyboard.clone())
                    .map(XPCObject::Dictionary)
                    .collect();
                Some(reply("connectedServices", XPCObject::Array(services)))
            }
            "createService" => {
                let mut keyboard = first?.as_dictionary()?.clone();
                keyboard.insert("_ServiceID".into(), XPCObject::UInt64(KEYBOARD_ID));
                if let Some(XPCObject::Dictionary(storage)) =
                    keyboard.get_mut("_CoreDevice_codablePropertyStorage")
                {
                    let id = reply("uint", XPCObject::UInt64(KEYBOARD_ID));
                    storage.insert("_ServiceID".into(), id);
                }
                self.keyboard = Some(keyboard);
                Some(reply("serviceID", XPCObject::UInt64(KEYBOARD_ID)))
            }
            "send" => {
                let Some(XPCObject::Data(report)) = first else {
                    panic!("an input without a report")
                };
                self.log.lock().unwrap().received.push(Received {
                    connection: self.connection,
                    after_open: self.opened.elapsed(),
                    at: Instant::now(),
                    input: if report[0] == TOUCH_REPORT {
                        Input::Touch(report[3] == CONTACT)
                    } else {
                        Input::Keys(report[1..30].iter().map(|byte| byte.count_ones()).sum())
                    },
                });
                None
            }
            "resetGestureState" => {
                self.log.lock().unwrap().resets += 1;
                None
            }
            "removeService" => {
                self.keyboard = None;
                self.log.lock().unwrap().removals += 1;
                None
            }
            other => panic!("unexpected request {other}"),
        }
    }
}

fn reply(key: &str, value: XPCObject) -> XPCObject {
    XPCObject::Dictionary([(key.to_owned(), value)].into_iter().collect())
}

fn touchscreen() -> Dictionary {
    [
        ("_ServiceID", XPCObject::UInt64(257)),
        (
            "Product",
            XPCObject::String("CoreDevice touchscreen(internal)".into()),
        ),
        ("PrimaryUsage", XPCObject::UInt64(4)),
        ("PrimaryUsagePage", XPCObject::UInt64(13)),
    ]
    .map(|(key, value)| (key.to_owned(), value))
    .into_iter()
    .collect()
}

pub fn data_frame(stream: u8, message: XPCObject) -> Vec<u8> {
    let body = XPCMessage::new(None, Some(message), None)
        .encode(1)
        .unwrap();
    let mut frame = (body.len() as u32).to_be_bytes()[1..].to_vec();
    frame.extend([0, 0, 0, 0, 0, stream]);
    frame.extend(body);
    frame
}
