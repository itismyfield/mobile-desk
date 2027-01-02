use super::*;
use tokio::io::{DuplexStream, duplex};

fn put(archive: &mut Archive, node: &Node) -> Value {
    let value = match node {
        Node::Null => return Value::Uid(Uid::new(0)),
        Node::Bool(v) => (*v).into(),
        Node::Int(v) => Value::Integer((*v).into()),
        Node::Real(v) => (*v).into(),
        Node::Text(v) => v.clone().into(),
        Node::Data(v) => Value::Data(v.clone()),
        Node::List(items) => {
            let items = items.iter().map(|item| put(archive, item)).collect();
            let mut out = Dictionary::new();
            out.insert("$class".into(), archive.put(class("NSArray")));
            out.insert("NS.objects".into(), Value::Array(items));
            Value::Dictionary(out)
        }
        Node::Map(entries) => {
            let keys = entries.iter().map(|(k, _)| put(archive, k)).collect();
            let values = entries.iter().map(|(_, v)| put(archive, v)).collect();
            let mut out = Dictionary::new();
            out.insert("$class".into(), archive.put(class("NSDictionary")));
            out.insert("NS.keys".into(), Value::Array(keys));
            out.insert("NS.objects".into(), Value::Array(values));
            Value::Dictionary(out)
        }
        Node::Object(name, fields) => {
            let mut out = Dictionary::new();
            for (key, field) in fields {
                out.insert(key.clone(), put(archive, field));
            }
            out.insert("$class".into(), archive.put(class(name)));
            Value::Dictionary(out)
        }
    };
    archive.put(value)
}

fn object(name: &str, fields: Vec<(&str, Node)>) -> Node {
    Node::Object(
        name.into(),
        fields.into_iter().map(|(k, v)| (k.into(), v)).collect(),
    )
}

fn text(value: &str) -> Node {
    Node::Text(value.into())
}

fn frame(x: i32, y: i32, width: i32, height: i32) -> (u64, Node) {
    let rect = text(&format!("{{{{{x}, {y}}}, {{{width}, {height}}}}}"));
    (
        attribute::FRAME,
        object(
            "NSValue",
            vec![("NS.special", Node::Int(3)), ("NS.rectval", rect)],
        ),
    )
}

fn translation(pid: i64, id: i64) -> Node {
    object(
        "AXPTranslationObject",
        vec![
            ("pid", Node::Int(pid)),
            ("objectID", Node::Int(id)),
            ("isApplicationElement", Node::Bool(id == 1)),
        ],
    )
}

fn children(ids: &[(i64, i64)]) -> (u64, Node) {
    let ids = ids.iter().map(|(pid, id)| translation(*pid, *id)).collect();
    (attribute::CHILDREN, Node::List(ids))
}

pub(crate) const APP: i64 = 70;
const KEYBOARD: i64 = 80;
const WIDGET: i64 = 90;

type Tree = BTreeMap<i64, Vec<(u64, Node)>>;

fn tree() -> Tree {
    let int = Node::Int;
    BTreeMap::from([
        (
            1,
            vec![
                frame(0, 0, 390, 844),
                children(&[
                    (APP, 2),
                    (APP, 3),
                    (WIDGET, 6),
                    (APP, 7),
                    (KEYBOARD, 8),
                    (APP, 9),
                    (APP, 10),
                    (APP, 11),
                    (APP, 12),
                ]),
            ],
        ),
        (
            2,
            vec![
                (attribute::LABEL, text(" 설정 ")),
                (attribute::KIND, int(48)),
                frame(16, 60, 100, 40),
            ],
        ),
        (
            3,
            vec![frame(0, 100, 390, 300), children(&[(APP, 4), (APP, 5)])],
        ),
        (
            4,
            vec![
                (attribute::LABEL, text("확인")),
                (attribute::TRAITS, int(traits::BUTTON | traits::NOT_ENABLED)),
                frame(10, 110, 100, 50),
            ],
        ),
        (
            5,
            vec![
                (attribute::PLACEHOLDER, text("암호")),
                (attribute::VALUE, text("hunter2")),
                (attribute::TRAITS, int(traits::SECURE_TEXT)),
                (attribute::FOCUSED, Node::Bool(true)),
                frame(10, 200, 370, 50),
            ],
        ),
        (
            6,
            vec![(attribute::LABEL, text("날씨 위젯")), frame(0, 0, 50, 50)],
        ),
        (
            7,
            vec![
                (attribute::TRAITS, int(traits::REMOTE_HOST)),
                frame(5, 500, 385, 344),
            ],
        ),
        (
            8,
            vec![
                (attribute::LABEL, text("ㅂ")),
                (attribute::KIND, int(20)),
                frame(10, 10, 30, 40),
            ],
        ),
        (
            9,
            vec![
                (attribute::IDENTIFIER, text("StandardInputView;value:1,363")),
                frame(0, 420, 390, 60),
            ],
        ),
        (
            10,
            vec![(attribute::LABEL, text("화면 밖")), frame(0, 900, 390, 50)],
        ),
        (
            11,
            vec![
                (attribute::LABEL, text("숨김")),
                (attribute::VISIBLE, Node::Bool(false)),
                frame(0, 420, 390, 50),
            ],
        ),
        (
            12,
            vec![
                (attribute::KIND, int(52)),
                (attribute::FOCUSED, Node::Bool(true)),
                frame(40, 20, 300, 30),
            ],
        ),
    ])
}

pub(crate) struct Phone {
    wire: DuplexStream,
    tree: Box<dyn Fn() -> Tree + Send>,
    hold_until: usize,
    pub(crate) mute: bool,
    host_version: Option<Value>,
    pub(crate) requests: usize,
    pub(crate) goodbye: bool,
}

impl Phone {
    async fn call(&mut self, id: u32, method: &str, argument: Option<Node>) {
        let aux = argument.map(|node| {
            let mut archive = Archive(vec!["$null".into()]);
            let root = put(&mut archive, &node);
            let bytes = archive.finish(root).unwrap();
            Aux::from_values(vec![AuxValue::archived_value(Value::Data(bytes))])
        });
        let message = Message::new(
            MessageHeader::new(0, 1, id, 0, 0, true),
            PayloadHeader::method_invocation(),
            aux,
            Some(method.into()),
        );
        self.wire.write_all(&message.serialize()).await.unwrap();
    }

    async fn respond(&mut self, id: u32, kind: i64, result: Node) {
        let response = object(
            "AXPTranslatorResponse",
            vec![
                ("associatedRequestType", Node::Int(kind)),
                ("resultData", result),
            ],
        );
        self.call(id, "processDataFromRemoteDevice:", Some(response))
            .await;
    }

    pub(crate) async fn serve(mut self) -> Self {
        let mut held = Vec::new();
        while let Ok(message) = Message::from_reader(&mut self.wire).await {
            let header = Header::of(&message);
            if header.conversation == 1 {
                if header.id == 900 {
                    self.host_version = message.data;
                }
                continue;
            }
            let method = message
                .data
                .as_ref()
                .and_then(Value::as_string)
                .unwrap_or_default();
            let argument = message.aux.as_ref().map(|aux| match &aux.values[0] {
                AuxValue::Array(bytes) => unarchive(bytes).unwrap(),
                other => panic!("unexpected argument {other:?}"),
            });
            match (method, argument) {
                ("_notifyOfPublishedCapabilities:", _) => {}
                ("clientNeedsAccessibility:", Some(Node::Bool(true))) => {
                    self.call(900, "hostAPIVersion", None).await;
                    self.respond(901, 11, text("pushed screen")).await;
                }
                ("clientNeedsAccessibility:", Some(Node::Bool(false))) => {
                    self.goodbye = true;
                    self.wire.shutdown().await.unwrap();
                    break;
                }
                ("processDataFromHost:", Some(Node::Data(bytes))) if !self.mute => {
                    self.requests += 1;
                    let request = unarchive(&bytes).unwrap();
                    if request.field("requestType") == Some(&Node::Int(4)) {
                        self.respond(1, 4, translation(APP, 1)).await;
                        continue;
                    }
                    let id = request
                        .field("translation")
                        .and_then(Node::target)
                        .unwrap()
                        .object_id;
                    held.push(id);
                    if id != 1 && held.len() < self.hold_until {
                        continue;
                    }
                    for id in held.drain(..) {
                        let entries = (self.tree)()[&id]
                            .iter()
                            .map(|(key, value)| (Node::Int(*key as i64), value.clone()))
                            .collect();
                        self.respond(100 + id as u32, 5, Node::Map(entries)).await;
                    }
                    if id == 1 {
                        self.respond(902, 11, text("pushed again")).await;
                    } else {
                        self.hold_until = 0;
                    }
                }
                ("processDataFromHost:", _) => {}
                other => panic!("unexpected call {other:?}"),
            }
        }
        self
    }
}

pub(crate) struct Shown {
    pub(crate) kind: i64,
    pub(crate) label: String,
    pub(crate) value: String,
    pub(crate) focused: bool,
    pub(crate) enabled: bool,
    pub(crate) foreign: bool,
    pub(crate) y: i32,
}

impl Default for Shown {
    fn default() -> Self {
        Self {
            kind: 0,
            label: String::new(),
            value: String::new(),
            focused: false,
            enabled: true,
            foreign: false,
            y: 0,
        }
    }
}

pub(crate) const BUTTON: i64 = 9;
pub(crate) const KEY: i64 = 20;
pub(crate) const TEXT_FIELD: i64 = 49;
pub(crate) const IMAGE: i64 = 43;

pub(crate) fn phone_showing(
    (width, height): (i32, i32),
    shown: impl Fn() -> Vec<Shown> + Send + 'static,
) -> (DuplexStream, Phone) {
    let (host, mut phone) = phone();
    phone.tree = Box::new(move || {
        let shown = shown();
        let has_foreign = shown.iter().any(|item| item.foreign);
        let mut ids: Vec<(i64, i64)> = Vec::new();
        let mut entries: Vec<(i64, Vec<(u64, Node)>)> = Vec::new();
        let mut next_id = 2_i64;
        if has_foreign {
            ids.push((APP, next_id));
            entries.push((
                next_id,
                vec![
                    (attribute::TRAITS, Node::Int(traits::REMOTE_HOST)),
                    frame(0, 0, width, height),
                ],
            ));
            next_id += 1;
        }
        for item in shown {
            let pid = if item.foreign { KEYBOARD } else { APP };
            ids.push((pid, next_id));
            let fields = vec![
                (attribute::KIND, Node::Int(item.kind)),
                (attribute::LABEL, text(&item.label)),
                (attribute::VALUE, text(&item.value)),
                (attribute::FOCUSED, Node::Bool(item.focused)),
                (attribute::ENABLED, Node::Bool(item.enabled)),
                frame(0, item.y, width, 40),
            ];
            entries.push((next_id, fields));
            next_id += 1;
        }
        let root = (1, vec![frame(0, 0, width, height), children(&ids)]);
        std::iter::once(root).chain(entries).collect()
    });
    (host, phone)
}

pub(crate) fn phone() -> (DuplexStream, Phone) {
    let (host, wire) = duplex(1 << 20);
    let phone = Phone {
        wire,
        tree: Box::new(tree),
        hold_until: 0,
        mute: false,
        host_version: None,
        requests: 0,
        goodbye: false,
    };
    (host, phone)
}

#[tokio::test]
async fn reads_text_and_positions_of_the_front_app() {
    let (host, phone) = phone();
    let served = tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    let screen = session.read(READ_TIMEOUT).await.unwrap();
    session.close().await.unwrap();
    let phone = served.await.unwrap();

    assert_eq!(screen.app, APP);
    assert_eq!((screen.width, screen.height), (390.0, 844.0));
    assert!(screen.complete);
    let seen: Vec<_> = screen
        .elements
        .iter()
        .map(|e| {
            (
                e.kind,
                e.label.as_str(),
                e.value.as_deref(),
                e.center,
                e.enabled,
                e.focused,
                e.foreign,
            )
        })
        .collect();
    assert_eq!(
        seen,
        [
            ("Text", "설정", None, Some((66.0, 80.0)), true, false, false),
            (
                "Button",
                "확인",
                None,
                Some((60.0, 135.0)),
                false,
                false,
                false
            ),
            (
                "SecureTextField",
                "암호",
                None,
                Some((195.0, 225.0)),
                true,
                true,
                false
            ),
            ("Other", "날씨 위젯", None, None, true, false, true),
            ("Key", "ㅂ", None, Some((30.0, 530.0)), true, false, true),
            (
                "Other",
                "1,363",
                None,
                Some((195.0, 450.0)),
                true,
                false,
                false
            ),
            ("TextView", "", None, Some((190.0, 35.0)), true, true, false),
        ]
    );
    assert_eq!(phone.host_version, Some(integer(HOST_API_VERSION)));
    assert!(phone.goodbye);
}

#[tokio::test]
async fn asks_only_which_app_is_in_front() {
    let (host, phone) = phone();
    let served = tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    assert_eq!(session.front_app().await, Ok(APP));
    session.close().await.unwrap();
    assert_eq!(served.await.unwrap().requests, 1);
}

#[tokio::test]
async fn asks_for_every_child_before_waiting() {
    let (host, mut phone) = phone();
    phone.hold_until = 9;
    tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    let screen = timeout(Duration::from_secs(5), session.read(READ_TIMEOUT))
        .await
        .expect("children must be asked together")
        .unwrap();
    assert_eq!(screen.elements.len(), 7);
}

#[tokio::test]
async fn reads_again_on_the_same_connection() {
    let (host, phone) = phone();
    tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    let first = session.read(READ_TIMEOUT).await.unwrap();
    assert_eq!(session.read(READ_TIMEOUT).await.unwrap(), first);
}

#[tokio::test(start_paused = true)]
async fn says_goodbye_after_a_read_that_got_no_answer() {
    let (host, mut phone) = phone();
    phone.mute = true;
    let served = tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    assert_eq!(session.read(READ_TIMEOUT).await, Err(Status::Expired));
    session.close().await.unwrap();
    assert!(served.await.unwrap().goodbye);
}

#[tokio::test(start_paused = true)]
async fn close_does_not_wait_forever() {
    let (host, _wire) = duplex(1 << 16);
    let session = Session::open(host).await.unwrap();
    assert_eq!(session.close().await, Err(Status::Expired));
}

#[test]
fn request_matches_the_archive_apple_writes() {
    let target = Target {
        pid: 123,
        object_id: -456,
        application: false,
    };
    let bytes = request(5, &[21, 33], Some(&target)).unwrap();
    let archive: Dictionary = plist::from_bytes(&bytes).unwrap();
    assert_eq!(archive["$archiver"].as_string(), Some("NSKeyedArchiver"));
    let objects = archive["$objects"].as_array().unwrap();
    let at = |value: &Value| {
        objects[value.as_uid().unwrap().get() as usize]
            .as_dictionary()
            .unwrap()
    };
    let root = at(&archive["$top"].as_dictionary().unwrap()["root"]);
    let mut keys: Vec<_> = root.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "$class",
            "actionType",
            "attributeType",
            "clientType",
            "parameters",
            "requestType",
            "translation"
        ]
    );
    assert_eq!(
        at(&root["$class"])["$classname"].as_string(),
        Some("AXPTranslatorRequest")
    );
    let translation = at(&root["translation"]);
    let mut keys: Vec<_> = translation.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "$class",
            "bridgeDelegateToken",
            "didPopuldateAppInfo",
            "isApplicationElement",
            "objectID",
            "pid",
            "rawElementData"
        ]
    );
    let request = unarchive(&bytes).unwrap();
    assert_eq!(request.field("translation").unwrap().target(), Some(target));
    assert_eq!(
        request.field("parameters"),
        Some(&Node::Map(vec![(
            text("attributes"),
            Node::List(vec![Node::Int(21), Node::Int(33)])
        )]))
    );
}

#[test]
fn refuses_an_archive_that_refers_to_itself() {
    let mut list = Dictionary::new();
    list.insert(
        "NS.objects".into(),
        Value::Array(vec![Value::Uid(Uid::new(1)); 2]),
    );
    let archive = Archive(vec!["$null".into(), Value::Dictionary(list)]);
    let bytes = archive.finish(Value::Uid(Uid::new(1))).unwrap();
    assert_eq!(unarchive(&bytes), Err(Status::Protocol));
}

#[tokio::test]
async fn marks_screen_incomplete_past_item_limit() {
    let (host, phone) = phone_showing((300, 400), || {
        (0..MAX_ITEMS)
            .map(|index| Shown {
                kind: BUTTON,
                label: format!("btn{index}"),
                y: 20,
                ..Shown::default()
            })
            .collect()
    });
    tokio::spawn(phone.serve());
    let mut session = Session::open(host).await.unwrap();
    let screen = session.read(READ_TIMEOUT).await.unwrap();
    assert!(!screen.complete);
    assert_eq!(screen.only_control(&["btn0".into()]), None);
}

#[test]
fn only_control_enforces_kind_uniqueness_and_normalization() {
    let elem = |kind, label: &str, center, enabled, foreign| Element {
        kind,
        label: label.into(),
        value: None,
        center,
        enabled,
        focused: false,
        foreign,
    };
    let screen = |complete, elements| Screen {
        app: APP,
        width: 390.0,
        height: 844.0,
        complete,
        elements,
    };

    for kind in [
        "Button",
        "Checkbox",
        "Switch",
        "Toggle",
        "Link",
        "Icon",
        "MenuItem",
        "Cell",
        "Tab",
        "TextField",
        "SecureTextField",
        "SearchField",
        "TextView",
    ] {
        let s = screen(
            true,
            vec![elem(kind, "OK!", Some((10.0, 20.0)), true, false)],
        );
        assert_eq!(s.only_control(&["ok".into()]), Some((10.0, 20.0)), "{kind}");
    }
    for kind in ["Text", "Image", "Other", "Slider", "PickerWheel"] {
        let s = screen(
            true,
            vec![elem(kind, "OK", Some((10.0, 20.0)), true, false)],
        );
        assert_eq!(s.only_control(&["OK".into()]), None, "{kind}");
    }

    let calc_key = screen(
        true,
        vec![elem("Key", "7", Some((50.0, 60.0)), true, false)],
    );
    assert_eq!(calc_key.only_control(&["7".into()]), Some((50.0, 60.0)));

    let keyboard_key = screen(
        true,
        vec![elem("Key", "ㅂ", Some((50.0, 60.0)), true, true)],
    );
    assert_eq!(keyboard_key.only_control(&["ㅂ".into()]), None);

    let web_button = screen(
        true,
        vec![elem("Button", "Submit", Some((70.0, 80.0)), true, true)],
    );
    assert_eq!(
        web_button.only_control(&["submit".into()]),
        Some((70.0, 80.0))
    );

    let one_disabled = screen(
        true,
        vec![
            elem("Button", "확인", Some((10.0, 20.0)), false, false),
            elem("Button", "확인", Some((30.0, 40.0)), true, false),
        ],
    );
    assert_eq!(
        one_disabled.only_control(&["확인".into()]),
        Some((30.0, 40.0))
    );

    let duplicate = screen(
        true,
        vec![
            elem("Button", "확인", Some((10.0, 20.0)), true, false),
            elem("Tab", "확인", Some((30.0, 40.0)), true, false),
        ],
    );
    assert_eq!(duplicate.only_control(&["확인".into()]), None);

    let both_candidates = screen(
        true,
        vec![
            elem("Button", "가을", Some((10.0, 20.0)), true, false),
            elem("Button", "가", Some((30.0, 40.0)), true, false),
        ],
    );
    assert_eq!(
        both_candidates.only_control(&["가을".into(), "가".into()]),
        None
    );

    let missing_center_alone = screen(true, vec![elem("Button", "확인", None, true, false)]);
    assert_eq!(missing_center_alone.only_control(&["확인".into()]), None);

    let missing_center_pair = screen(
        true,
        vec![
            elem("Button", "확인", None, true, false),
            elem("Button", "확인", Some((30.0, 40.0)), true, false),
        ],
    );
    assert_eq!(missing_center_pair.only_control(&["확인".into()]), None);

    let spaced = screen(
        true,
        vec![elem("Button", "Wi-Fi…", Some((25.0, 35.0)), true, false)],
    );
    assert_eq!(spaced.only_control(&["Wi-Fi".into()]), Some((25.0, 35.0)));
    assert_eq!(spaced.only_control(&["wifi".into()]), None);
    assert_eq!(spaced.only_control(&["...".into()]), None);

    let incomplete = screen(
        false,
        vec![elem("Button", "확인", Some((10.0, 20.0)), true, false)],
    );
    assert_eq!(incomplete.only_control(&["확인".into()]), None);
}

#[test]
fn only_control_preserves_signs_decimals_and_operators() {
    let screen_with = |label: &str| Screen {
        app: APP,
        width: 390.0,
        height: 844.0,
        complete: true,
        elements: vec![Element {
            kind: "Button",
            label: label.into(),
            value: None,
            center: Some((25.0, 35.0)),
            enabled: true,
            focused: false,
            foreign: false,
        }],
    };

    for (label, spoken) in [
        ("+1", "1"),
        ("-1", "1"),
        ("−1", "1"),
        ("1.", "1"),
        ("1%", "1"),
        ("1×", "1"),
        ("1.5×", "15"),
        ("1.5", "15"),
        ("1 5", "15"),
        ("1-5", "15"),
        ("1/5", "15"),
        ("1:5", "15"),
        ("1,5", "15"),
        ("$1.00", "100"),
        ("₩100", "100"),
        ("100%", "100"),
        ("C++", "C"),
        ("C#", "C"),
        ("A+", "A"),
        ("A-", "A"),
        ("5!", "5"),
        ("x!", "x"),
        ("A-B", "AB"),
        ("A/B", "AB"),
        ("A+B", "AB"),
        ("A&B", "AB"),
        ("(1)", "1"),
        ("1...", "1"),
    ] {
        assert_eq!(
            screen_with(label).only_control(&[spoken.into()]),
            None,
            "{spoken} must not match {label}"
        );
    }

    for (label, spoken) in [
        ("+1", "+1"),
        ("-1", "-1"),
        ("−1", "-1"),
        ("C++", "c++"),
        ("100%", "100%"),
        ("+", "+"),
        ("OK!", "ok"),
        ("OK?!", "ok"),
        ("Done.", "done"),
        ("More...", "more"),
        ("확인…", "확인"),
        ("확인!", "확인"),
        ("Don’t Allow", "Don't Allow"),
        ("비밀 버튼", "비밀버튼"),
        ("1 5", "1  5"),
    ] {
        assert_eq!(
            screen_with(label).only_control(&[spoken.into()]),
            Some((25.0, 35.0)),
            "{spoken} must match {label}"
        );
    }

    let both = Screen {
        app: APP,
        width: 390.0,
        height: 844.0,
        complete: true,
        elements: vec![
            Element {
                kind: "Button",
                label: "+1".into(),
                value: None,
                center: Some((10.0, 20.0)),
                enabled: true,
                focused: false,
                foreign: false,
            },
            Element {
                kind: "Button",
                label: "1".into(),
                value: None,
                center: Some((30.0, 40.0)),
                enabled: true,
                focused: false,
                foreign: false,
            },
        ],
    };
    assert_eq!(both.only_control(&["1".into()]), Some((30.0, 40.0)));
    assert_eq!(both.only_control(&["+1".into()]), Some((10.0, 20.0)));
}
