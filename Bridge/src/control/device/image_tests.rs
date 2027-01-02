use super::hid_peer::{HTTP2_MAGIC_LEN, REPLY_STREAM, XPC_HEADER_LEN, data_frame};
use super::*;
use crate::control::session::failure;
use idevice::{
    IdeviceError,
    xpc::{Dictionary, XPCMessage, XPCObject},
};
use mobile_desk_control::{Secret, ddi::DdiError, proxy::Refusal};
use serde_json::json;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

const RSD_PORT: u16 = 1;
const CRYPTEXD_PORT: u16 = 2;
const INFO_PORT: u16 = 3;
const HID_PORT: u16 = 4;
const ROOT_STREAM: u8 = 1;
const END_STREAM: u8 = 1;
const TICKET: &[u8] = b"signed ticket";
const FILES: [(&str, &str, &[u8]); 4] = [
    ("Cryptex1,GenericDmg", "image.dmg", b"image"),
    (
        "Cryptex1,GenericTrustCache",
        "Firmware/image.trustcache",
        b"trust cache",
    ),
    (
        "Cryptex1,CryptexInfoPlist",
        "Firmware/image.cryptex_info",
        b"information",
    ),
    (
        "Cryptex1,GenericVolume",
        "Firmware/image.root_hash",
        b"root hash",
    ),
];

#[derive(Debug, Default)]
struct Phone {
    mounted: bool,
    refuses_install: bool,
    host_uuids: Vec<String>,
    image_requests: Vec<String>,
    files: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, Default)]
struct FakePhone(Arc<Mutex<Phone>>);

impl RsdProvider for FakePhone {
    async fn connect_to_service_port(&mut self, port: u16) -> Result<Wire, IdeviceError> {
        let (client, wire) = tokio::io::duplex(1 << 20);
        let phone = self.0.clone();
        tokio::spawn(async move {
            let _ = serve(phone, port, wire).await;
        });
        Ok(Box::new(client))
    }
}

async fn serve(phone: Arc<Mutex<Phone>>, port: u16, mut wire: DuplexStream) -> io::Result<()> {
    wire.read_exact(&mut [0; HTTP2_MAGIC_LEN]).await?;
    let mut requests = Vec::new();
    let mut files = BTreeMap::<u8, Vec<u8>>::new();
    let mut finished = 0;
    loop {
        let mut header = [0; 9];
        wire.read_exact(&mut header).await?;
        let length = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
        let mut body = vec![0; length];
        wire.read_exact(&mut body).await?;
        let (kind, flags, stream) = (header[3], header[4], header[8]);
        if kind != 0 || stream == REPLY_STREAM {
            continue;
        }
        if stream != ROOT_STREAM {
            files.entry(stream).or_default().extend(body);
            finished += usize::from(flags & END_STREAM != 0);
            if finished == FILES.len() + 1 {
                let reply = {
                    let mut phone = phone.lock().unwrap();
                    phone.files = std::mem::take(&mut files)
                        .into_values()
                        .map(|file| file[XPC_HEADER_LEN..].to_vec())
                        .collect();
                    phone.mounted = !phone.refuses_install;
                    json!({ "error": if phone.refuses_install { 1 } else { 0 } })
                };
                wire.write_all(&data_frame(REPLY_STREAM, object(reply)))
                    .await?;
            }
            continue;
        }
        requests.extend(body);
        while let Ok(message) = XPCMessage::decode(&requests) {
            let length = u64::from_le_bytes(requests[8..16].try_into().unwrap()) as usize;
            requests.drain(..XPC_HEADER_LEN + length);
            let Some(request) = message.message.as_ref().and_then(XPCObject::as_dictionary) else {
                continue;
            };
            let reply = phone.lock().unwrap().answer(port, request);
            if let Some(reply) = reply {
                let stream = if port == RSD_PORT {
                    ROOT_STREAM
                } else {
                    REPLY_STREAM
                };
                wire.write_all(&data_frame(stream, reply)).await?;
            }
        }
    }
}

impl Phone {
    fn answer(&mut self, port: u16, request: &Dictionary) -> Option<XPCObject> {
        match port {
            RSD_PORT => {
                let Some(XPCObject::Uuid(uuid)) = request.get("UUID") else {
                    return None;
                };
                self.host_uuids.push(uuid.to_string());
                Some(object(self.services()))
            }
            CRYPTEXD_PORT => {
                let routine = request.get("routine")?.as_string()?.to_owned();
                let reply = match routine.as_str() {
                    "copy-installed" => object(json!({ "argv": {
                        "remote-cryptex-array": if self.mounted {
                            json!([{
                                "remote-cryptex-identifier": "com.apple.MobileAsset.DDI",
                                "remote-cryptex-version": "27.0",
                            }])
                        } else {
                            json!([])
                        },
                    }})),
                    "read-personalization-id" => object(json!({ "argv": {
                        "img4_chip_chip": 1,
                        "img4_chip_ecid": 2,
                        "img4_chip_cpro": true,
                    }})),
                    "get-nonce" => {
                        let nonce = [&[0, 0][..], &[7; 32], &32u32.to_le_bytes()].concat();
                        let argv = [("nonce".into(), XPCObject::Data(nonce))];
                        let argv = XPCObject::Dictionary(argv.into_iter().collect());
                        XPCObject::Dictionary([("argv".into(), argv)].into_iter().collect())
                    }
                    "install" => {
                        self.image_requests.push(routine);
                        return None;
                    }
                    other => panic!("unexpected request {other}"),
                };
                self.image_requests.push(routine);
                Some(reply)
            }
            INFO_PORT => request.get("CoreDevice.featureIdentifier").map(|_| {
                object(json!({ "CoreDevice.output": { "displays": [{
                    "uniqueId": "internal",
                    "nativeSize": [1206, 2622],
                    "currentOrientation": "rot0",
                    "scaleFactor": 3.0,
                }]}}))
            }),
            other => panic!("unexpected connection to {other}"),
        }
    }

    fn services(&self) -> serde_json::Value {
        let mut services = json!({ "com.apple.security.cryptexd.remote": service(CRYPTEXD_PORT) });
        if self.mounted {
            services[DEVICE_INFO_SERVICE] = service(INFO_PORT);
            services[UNIVERSAL_HID_SERVICE] = service(HID_PORT);
        }
        json!({
            "MessagingProtocolVersion": 7,
            "UUID": "phone",
            "Properties": {},
            "Services": services,
        })
    }
}

fn service(port: u16) -> serde_json::Value {
    json!({ "Entitlement": "", "Port": port.to_string() })
}

fn object(value: serde_json::Value) -> XPCObject {
    plist::to_value(&value).unwrap().into()
}

struct FakeApple {
    signs: bool,
    requests: AtomicUsize,
}

impl TssTransport for FakeApple {
    async fn post_tss(&self, _url: &str, _body: &[u8]) -> Result<Secret, DdiError> {
        self.requests.fetch_add(1, Ordering::SeqCst);
        if !self.signs {
            return Ok(Secret::new(b"STATUS=94&MESSAGE=refused".to_vec()));
        }
        let ticket = [("Cryptex1,Ticket", Value::Data(TICKET.to_vec()))];
        let ticket: plist::Dictionary = ticket
            .map(|(key, value)| (key.to_owned(), value))
            .into_iter()
            .collect();
        let mut body = b"STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=".to_vec();
        plist::to_writer_xml(&mut body, &ticket).unwrap();
        Ok(Secret::new(body))
    }
}

fn apple(signs: bool) -> FakeApple {
    FakeApple {
        signs,
        requests: AtomicUsize::new(0),
    }
}

fn xcode_image() -> tempfile::TempDir {
    let folder = tempfile::tempdir().unwrap();
    std::fs::create_dir(folder.path().join("Firmware")).unwrap();
    let mut manifest = plist::Dictionary::new();
    for (key, path, bytes) in FILES {
        std::fs::write(folder.path().join(path), bytes).unwrap();
        let mut entry = plist::Dictionary::new();
        let info = json!({ "Path": path, "Personalize": key != "Cryptex1,GenericDmg" });
        entry.insert("Info".into(), plist::to_value(&info).unwrap());
        entry.insert("Digest".into(), Value::Data(vec![1; 48]));
        manifest.insert(key.into(), Value::Dictionary(entry));
    }
    let mut identity = plist::to_value(&json!({
        "Info": { "Variant": "iOS Developer Disk Image Cryptex" },
        "Cryptex1,ChipID": 1,
        "Cryptex1,ProductClass": 2,
        "Cryptex1,Type": 3,
        "Cryptex1,SubType": 4,
        "Cryptex1,UseProductClass": true,
        "Cryptex1,NonceDomain": 2,
        "Cryptex1,Version": "27.0",
        "Cryptex1,PreauthorizationVersion": "27.0",
    }))
    .unwrap();
    let fields = identity.as_dictionary_mut().unwrap();
    fields.insert("Manifest".into(), Value::Dictionary(manifest));
    let mut root = plist::Dictionary::new();
    root.insert("BuildIdentities".into(), Value::Array(vec![identity]));
    plist::to_file_xml(folder.path().join("BuildManifest.plist"), &root).unwrap();
    folder
}

async fn open(
    phone: &FakePhone,
    apple: &FakeApple,
    folder: Option<&Path>,
) -> Result<DisplayMetrics, BatchError> {
    let source = folder.map(ImageSource::Restore);
    let host = Uuid::from_u128(5);
    LiveDeviceSession::open_phone(&mut phone.clone(), RSD_PORT, host, apple, source)
        .await
        .map(|(_, display)| display)
}

fn assert_stopped(result: Result<DisplayMetrics, BatchError>, code: &str) {
    let err = result.unwrap_err();
    let body = failure(&err);
    assert_eq!(body["code"], code, "{body}");
    assert_eq!(body["ok"], false);
    assert!(body["error"].as_str().unwrap().contains(code));
    assert!(!is_retriable_presend_error(&err));
}

#[tokio::test]
async fn a_mac_without_the_image_says_so_and_sends_nothing() {
    let (phone, apple) = (FakePhone::default(), apple(true));
    assert_stopped(open(&phone, &apple, None).await, "ddi_not_mounted");
    assert_eq!(apple.requests.load(Ordering::SeqCst), 0);
    let phone = phone.0.lock().unwrap();
    assert_eq!(phone.image_requests, ["copy-installed"]);
    assert_eq!(phone.host_uuids.len(), 1);
}

#[tokio::test]
async fn a_failed_mount_stops_after_one_attempt() {
    let folder = xcode_image();
    for (signs, code, installs) in [
        (false, "ddi_tss_rejected", 0),
        (true, "ddi_install_failed", 1),
    ] {
        let (phone, apple) = (FakePhone::default(), apple(signs));
        phone.0.lock().unwrap().refuses_install = true;
        assert_stopped(open(&phone, &apple, Some(folder.path())).await, code);
        assert_eq!(apple.requests.load(Ordering::SeqCst), 1);
        let phone = phone.0.lock().unwrap();
        let sent = phone
            .image_requests
            .iter()
            .filter(|name| *name == "install");
        assert_eq!(sent.count(), installs);
        assert_eq!(phone.host_uuids.len(), 1);
    }
}

#[tokio::test]
async fn an_unmounted_image_is_mounted_before_the_display_is_read() {
    let folder = xcode_image();
    let (phone, apple) = (FakePhone::default(), apple(true));
    let display = open(&phone, &apple, Some(folder.path())).await.unwrap();
    assert_eq!((display.panel.width, display.panel.height), (1206, 2622));
    assert_eq!(apple.requests.load(Ordering::SeqCst), 1);
    let phone = phone.0.lock().unwrap();
    let [image, trust_cache, information, root_hash] = FILES.map(|(_, _, bytes)| bytes);
    assert_eq!(
        phone.files,
        [image, trust_cache, TICKET, information, root_hash]
    );
    assert_eq!(phone.host_uuids, vec![Uuid::from_u128(5).to_string(); 2]);
}

#[tokio::test]
async fn a_mounted_image_is_left_alone() {
    let (phone, apple) = (FakePhone::default(), apple(true));
    phone.0.lock().unwrap().mounted = true;
    open(&phone, &apple, None).await.unwrap();
    assert_eq!(apple.requests.load(Ordering::SeqCst), 0);
    let phone = phone.0.lock().unwrap();
    assert!(phone.image_requests.is_empty());
    assert_eq!(phone.host_uuids.len(), 1);
}

#[test]
fn proxy_failures_keep_their_messages_and_retries() {
    let rejected = |error: &str| {
        AttachError::Rejected(Box::new(Refusal {
            error: error.into(),
            owner: Some("app".into()),
            ..Refusal::default()
        }))
    };
    for (err, message, retried) in [
        (AttachError::Token, "invalid proxy token", false),
        (AttachError::Header, "invalid proxy header", false),
        (
            AttachError::Transport(io::ErrorKind::UnexpectedEof),
            "proxy closed before header",
            true,
        ),
        (
            AttachError::Transport(io::ErrorKind::ConnectionReset),
            "proxy attach failed: connection reset",
            true,
        ),
        (
            rejected("inner_unavailable"),
            INNER_UNAVAILABLE_GUIDANCE,
            false,
        ),
        (rejected("busy"), "proxy error: busy", false),
    ] {
        let err = attach_failed(err);
        assert_eq!(err, BatchError::Driver(message.into()));
        assert_eq!(is_retriable_presend_error(&err), retried, "{message}");
    }
}
