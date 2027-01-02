use crate::{Result, Status};
use idevice::dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader};
use plist::{Dictionary, Uid, Value};
use std::collections::{BTreeMap, VecDeque};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::timeout;

pub const SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";

#[derive(Debug, Clone, PartialEq)]
enum Node {
    Null,
    Bool(bool),
    Int(i64),
    Real(f64),
    Text(String),
    Data(Vec<u8>),
    List(Vec<Node>),
    Map(Vec<(Node, Node)>),
    Object(String, BTreeMap<String, Node>),
}

fn integer(value: u64) -> Value {
    Value::Integer(value.into())
}

fn class(name: &str) -> Value {
    let mut out = Dictionary::new();
    out.insert("$classname".into(), name.into());
    out.insert(
        "$classes".into(),
        Value::Array(vec![name.into(), "NSObject".into()]),
    );
    Value::Dictionary(out)
}

#[derive(Debug, Clone, PartialEq)]
struct Target {
    pid: i64,
    object_id: i64,
    application: bool,
}

struct Archive(Vec<Value>);

impl Archive {
    fn put(&mut self, value: Value) -> Value {
        self.0.push(value);
        Value::Uid(Uid::new(self.0.len() as u64 - 1))
    }

    fn finish(self, root: Value) -> Result<Vec<u8>> {
        let mut top = Dictionary::new();
        top.insert("root".into(), root);
        let mut out = Dictionary::new();
        out.insert("$version".into(), integer(100_000));
        out.insert("$archiver".into(), "NSKeyedArchiver".into());
        out.insert("$top".into(), Value::Dictionary(top));
        out.insert("$objects".into(), Value::Array(self.0));
        let mut bytes = Vec::new();
        Value::Dictionary(out)
            .to_writer_binary(&mut bytes)
            .map_err(|_| Status::Internal)?;
        Ok(bytes)
    }
}

fn request(kind: u64, attributes: &[u64], target: Option<&Target>) -> Result<Vec<u8>> {
    let null = Value::Uid(Uid::new(0));
    let mut archive = Archive(vec!["$null".into()]);
    let parameters = if attributes.is_empty() {
        null.clone()
    } else {
        let key = archive.put("attributes".into());
        let numbers = attributes
            .iter()
            .map(|n| archive.put(integer(*n)))
            .collect();
        let mut list = Dictionary::new();
        list.insert("$class".into(), archive.put(class("NSArray")));
        list.insert("NS.objects".into(), Value::Array(numbers));
        let list = archive.put(Value::Dictionary(list));
        let mut map = Dictionary::new();
        map.insert("$class".into(), archive.put(class("NSDictionary")));
        map.insert("NS.keys".into(), Value::Array(vec![key]));
        map.insert("NS.objects".into(), Value::Array(vec![list]));
        archive.put(Value::Dictionary(map))
    };
    let translation = match target {
        None => null,
        Some(target) => {
            let id = archive.put(Value::Integer(target.object_id.into()));
            let mut object = Dictionary::new();
            object.insert("$class".into(), archive.put(class("AXPTranslationObject")));
            object.insert("objectID".into(), id);
            object.insert("pid".into(), Value::Integer(target.pid.into()));
            object.insert("isApplicationElement".into(), target.application.into());
            object.insert("didPopuldateAppInfo".into(), false.into());
            object.insert("rawElementData".into(), Value::Uid(Uid::new(0)));
            object.insert("bridgeDelegateToken".into(), Value::Uid(Uid::new(0)));
            archive.put(Value::Dictionary(object))
        }
    };
    let mut root = Dictionary::new();
    root.insert("$class".into(), archive.put(class("AXPTranslatorRequest")));
    root.insert("requestType".into(), integer(kind));
    root.insert("attributeType".into(), integer(0));
    root.insert("actionType".into(), integer(0));
    root.insert("clientType".into(), integer(2));
    root.insert("parameters".into(), parameters);
    root.insert("translation".into(), translation);
    let root = archive.put(Value::Dictionary(root));
    archive.finish(root)
}

const MAX_DEPTH: usize = 48;
const MAX_NODES: usize = 200_000;

struct Reader<'a> {
    objects: &'a [Value],
    left: usize,
}

impl Reader<'_> {
    fn node(&mut self, value: &Value, depth: usize) -> Result<Node> {
        self.left = self.left.checked_sub(1).ok_or(Status::Protocol)?;
        if depth > MAX_DEPTH {
            return Err(Status::Protocol);
        }
        Ok(match value {
            Value::Uid(uid) => {
                let index = usize::try_from(uid.get()).map_err(|_| Status::Protocol)?;
                if index == 0 {
                    return Ok(Node::Null);
                }
                let objects = self.objects;
                self.node(objects.get(index).ok_or(Status::Protocol)?, depth + 1)?
            }
            Value::Boolean(v) => Node::Bool(*v),
            Value::Integer(v) => Node::Int(
                v.as_signed()
                    .or_else(|| v.as_unsigned().map(|n| n as i64))
                    .ok_or(Status::Protocol)?,
            ),
            Value::Real(v) => Node::Real(*v),
            Value::String(v) => Node::Text(v.clone()),
            Value::Data(v) => Node::Data(v.clone()),
            Value::Array(items) => Node::List(
                items
                    .iter()
                    .map(|v| self.node(v, depth + 1))
                    .collect::<Result<_>>()?,
            ),
            Value::Dictionary(fields) => self.object(fields, depth)?,
            _ => return Err(Status::Protocol),
        })
    }

    fn object(&mut self, fields: &Dictionary, depth: usize) -> Result<Node> {
        let name = fields
            .get("$class")
            .and_then(Value::as_uid)
            .and_then(|uid| self.objects.get(uid.get() as usize))
            .and_then(Value::as_dictionary)
            .and_then(|class| class.get("$classname"))
            .and_then(Value::as_string)
            .unwrap_or_default()
            .to_owned();
        let mut out = BTreeMap::new();
        for (key, value) in fields {
            if key != "$class" {
                out.insert(key.clone(), self.node(value, depth + 1)?);
            }
        }
        Ok(match (out.remove("NS.keys"), out.remove("NS.objects")) {
            (Some(Node::List(keys)), Some(Node::List(values))) => {
                Node::Map(keys.into_iter().zip(values).collect())
            }
            (None, Some(Node::List(values))) => Node::List(values),
            _ => match (
                out.get("NS.string"),
                out.get("NS.bytes"),
                out.get("NS.data"),
            ) {
                (Some(Node::Text(v)), _, _) => Node::Text(v.clone()),
                (_, Some(Node::Data(v)), _) | (_, _, Some(Node::Data(v))) => Node::Data(v.clone()),
                _ => Node::Object(name, out),
            },
        })
    }
}

fn unarchive(bytes: &[u8]) -> Result<Node> {
    let archive: Dictionary = plist::from_bytes(bytes).map_err(|_| Status::Protocol)?;
    let objects = archive
        .get("$objects")
        .and_then(Value::as_array)
        .ok_or(Status::Protocol)?;
    let top = archive
        .get("$top")
        .and_then(Value::as_dictionary)
        .ok_or(Status::Protocol)?;
    let root = top
        .get("root")
        .or_else(|| top.get("$0"))
        .ok_or(Status::Protocol)?;
    Reader {
        objects,
        left: MAX_NODES,
    }
    .node(root, 0)
}

impl Node {
    fn field(&self, name: &str) -> Option<&Node> {
        match self {
            Node::Object(_, fields) => fields.get(name).filter(|v| **v != Node::Null),
            _ => None,
        }
    }

    fn entry(&self, key: u64) -> Option<&Node> {
        match self {
            Node::Map(entries) => entries
                .iter()
                .find(|(k, _)| *k == Node::Int(key as i64))
                .map(|(_, v)| v)
                .filter(|v| **v != Node::Null),
            _ => None,
        }
    }

    fn int(&self) -> Option<i64> {
        match self {
            Node::Int(v) => Some(*v),
            Node::Bool(v) => Some(i64::from(*v)),
            _ => None,
        }
    }

    fn text(&self) -> Option<String> {
        let text = match self {
            Node::Text(v) => v.trim().to_owned(),
            Node::Int(v) => v.to_string(),
            Node::Real(v) => v.to_string(),
            Node::Object(_, fields) => fields.get("NSString")?.text()?,
            _ => return None,
        };
        (!text.is_empty()).then_some(text)
    }

    fn target(&self) -> Option<Target> {
        Some(Target {
            pid: self.field("pid")?.int()?,
            object_id: self.field("objectID")?.int()?,
            application: self.field("isApplicationElement") == Some(&Node::Bool(true)),
        })
    }

    fn frame(&self) -> Option<Frame> {
        let Node::Text(text) = self.field("NS.rectval")? else {
            return None;
        };
        let mut parts = text
            .split(|c: char| matches!(c, '{' | '}' | ',') || c.is_whitespace())
            .filter(|part| !part.is_empty())
            .map(str::parse::<f64>);
        let mut next = || parts.next()?.ok().filter(|v| v.is_finite());
        Some(Frame {
            x: next()?,
            y: next()?,
            width: next()?,
            height: next()?,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Frame {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

impl Frame {
    fn center_in(self, bounds: Frame) -> Option<(f64, f64)> {
        let left = self.x.max(bounds.x);
        let top = self.y.max(bounds.y);
        let right = (self.x + self.width).min(bounds.x + bounds.width);
        let bottom = (self.y + self.height).min(bounds.y + bounds.height);
        (right > left && bottom > top).then_some(((left + right) / 2.0, (top + bottom) / 2.0))
    }
}

mod attribute {
    pub const CHILDREN: u64 = 9;
    pub const FRAME: u64 = 21;
    pub const IDENTIFIER: u64 = 25;
    pub const ENABLED: u64 = 27;
    pub const FOCUSED: u64 = 28;
    pub const VISIBLE: u64 = 32;
    pub const LABEL: u64 = 33;
    pub const PLACEHOLDER: u64 = 42;
    pub const VALUE: u64 = 53;
    pub const KIND: u64 = 61;
    pub const VALUE_TEXT: u64 = 64;
    pub const TRAITS: u64 = 77;
    pub const ALL: [u64; 12] = [
        CHILDREN,
        FRAME,
        IDENTIFIER,
        ENABLED,
        FOCUSED,
        VISIBLE,
        LABEL,
        PLACEHOLDER,
        VALUE,
        KIND,
        VALUE_TEXT,
        TRAITS,
    ];
}

mod traits {
    pub const BUTTON: i64 = 1;
    pub const LINK: i64 = 1 << 1;
    pub const IMAGE: i64 = 1 << 2;
    pub const KEYBOARD_KEY: i64 = 1 << 5;
    pub const STATIC_TEXT: i64 = 1 << 6;
    pub const NOT_ENABLED: i64 = 1 << 8;
    pub const SEARCH_FIELD: i64 = 1 << 10;
    pub const TEXT_ENTRY: i64 = 1 << 18;
    pub const SECURE_TEXT: i64 = 1 << 24;
    pub const REMOTE_HOST: i64 = 1 << 34;
}

fn kind(automation_type: i64, traits: i64) -> &'static str {
    if traits & traits::SECURE_TEXT != 0 {
        return "SecureTextField";
    }
    match automation_type {
        9 | 14 | 16 | 17 => "Button",
        12 => "Checkbox",
        20 => "Key",
        33 => "Slider",
        39 => "PickerWheel",
        40 => "Switch",
        41 => "Toggle",
        42 => "Link",
        43 => "Image",
        44 => "Icon",
        45 => "SearchField",
        48 => "Text",
        49 => "TextField",
        50 => "SecureTextField",
        52 => "TextView",
        54 => "MenuItem",
        75 => "Cell",
        80 => "Tab",
        _ => [
            (traits::SEARCH_FIELD, "SearchField"),
            (traits::TEXT_ENTRY, "TextField"),
            (traits::KEYBOARD_KEY, "Key"),
            (traits::BUTTON, "Button"),
            (traits::LINK, "Link"),
            (traits::IMAGE, "Image"),
            (traits::STATIC_TEXT, "Text"),
        ]
        .into_iter()
        .find(|(bit, _)| traits & bit != 0)
        .map_or("Other", |(_, name)| name),
    }
}

pub(crate) fn takes_text(kind: &str) -> bool {
    matches!(
        kind,
        "TextField" | "SecureTextField" | "SearchField" | "TextView"
    )
}

#[derive(Debug, Clone, PartialEq)]
pub struct Element {
    pub kind: &'static str,
    pub label: String,
    pub value: Option<String>,
    pub center: Option<(f64, f64)>,
    pub enabled: bool,
    pub focused: bool,
    pub foreign: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Screen {
    pub app: i64,
    pub width: f64,
    pub height: f64,
    pub complete: bool,
    pub elements: Vec<Element>,
}

fn is_trailing_punctuation(c: char) -> bool {
    matches!(c, '.' | '?' | '!' | ',' | '。' | '？' | '！' | '…')
}

fn ends_with_word(text: &str) -> bool {
    let mut chars = text.chars().rev();
    let Some(last) = chars.next() else {
        return false;
    };
    if !last.is_alphabetic() {
        return false;
    }
    !last.is_ascii_alphabetic() || chars.next().is_some_and(char::is_alphabetic)
}

fn normalize_name(text: &str) -> String {
    let trimmed = text.trim();
    let stem = trimmed.trim_end_matches(|c: char| is_trailing_punctuation(c) || c.is_whitespace());
    let trimmed = if ends_with_word(stem) { stem } else { trimmed };
    let mut out = String::with_capacity(trimmed.len());
    let mut saw_space = false;
    for ch in trimmed.chars() {
        if ch.is_whitespace() {
            saw_space = true;
            continue;
        }
        if saw_space && out.chars().next_back().is_some_and(char::is_numeric) && ch.is_numeric() {
            out.push(' ');
        }
        saw_space = false;
        let ch = match ch {
            '’' | '‘' => '\'',
            '“' | '”' => '"',
            '−' | '‑' => '-',
            other => other,
        };
        out.extend(ch.to_lowercase());
    }
    if out.chars().all(is_trailing_punctuation) {
        return String::new();
    }
    out
}

fn is_pressable(element: &Element) -> bool {
    element.enabled
        && (matches!(
            element.kind,
            "Button"
                | "Checkbox"
                | "Switch"
                | "Toggle"
                | "Link"
                | "Icon"
                | "MenuItem"
                | "Cell"
                | "Tab"
        ) || takes_text(element.kind)
            || (element.kind == "Key" && !element.foreign))
}

impl Screen {
    pub fn only_control(&self, names: &[String]) -> Option<(f64, f64)> {
        if !self.complete {
            return None;
        }
        let wanted: Vec<String> = names
            .iter()
            .map(|name| normalize_name(name))
            .filter(|name| !name.is_empty())
            .collect();
        if wanted.is_empty() {
            return None;
        }
        let mut matched: Option<Option<(f64, f64)>> = None;
        for element in &self.elements {
            if !is_pressable(element) {
                continue;
            }
            let label = normalize_name(&element.label);
            if label.is_empty() || !wanted.iter().any(|name| name == &label) {
                continue;
            }
            if matched.is_some() {
                return None;
            }
            matched = Some(element.center);
        }
        matched.flatten()
    }
}

struct Item {
    pid: i64,
    answer: Node,
    children: Vec<usize>,
}

impl Item {
    fn traits(&self) -> i64 {
        self.answer
            .entry(attribute::TRAITS)
            .and_then(Node::int)
            .unwrap_or(0)
    }

    fn frame(&self) -> Option<Frame> {
        self.answer.entry(attribute::FRAME)?.frame()
    }

    fn text(&self, key: u64) -> Option<String> {
        self.answer.entry(key)?.text()
    }

    fn flag(&self, key: u64) -> Option<bool> {
        self.answer.entry(key)?.int().map(|v| v != 0)
    }

    fn element(&self, frame: Option<Frame>, bounds: Frame, foreign: bool) -> Option<Element> {
        if self.flag(attribute::VISIBLE) == Some(false) {
            return None;
        }
        let traits = self.traits();
        let kind = kind(
            self.answer
                .entry(attribute::KIND)
                .and_then(Node::int)
                .unwrap_or(0),
            traits,
        );
        let identifier = self.text(attribute::IDENTIFIER);
        let label = self.text(attribute::LABEL);
        let mut value = self
            .text(attribute::VALUE_TEXT)
            .or_else(|| self.text(attribute::VALUE));
        if label.is_none() && value.is_none() {
            value = identifier
                .as_deref()
                .and_then(|id| id.split_once(";value:"))
                .map(|(_, value)| value.to_owned())
                .filter(|value| !value.is_empty());
        }
        if kind == "SecureTextField" {
            value = value.filter(|value| value.chars().all(|c| c == '•'));
        }
        let label = label
            .or_else(|| self.text(attribute::PLACEHOLDER))
            .or_else(|| value.clone())
            .or_else(|| identifier.filter(|_| self.children.is_empty()))
            .or_else(|| takes_text(kind).then(String::new))?;
        let center = match frame {
            Some(frame) => Some(frame.center_in(bounds)?),
            None => None,
        };
        Some(Element {
            kind,
            value: value.filter(|value| *value != label),
            label,
            center,
            enabled: self.flag(attribute::ENABLED) != Some(false)
                && traits & traits::NOT_ENABLED == 0,
            focused: self.flag(attribute::FOCUSED) == Some(true),
            foreign,
        })
    }
}

fn flatten(items: &[Item], bounds: Frame) -> Vec<Element> {
    let app = items[0].pid;
    let mut out = Vec::new();
    let mut host: Option<Frame> = None;
    let mut stack: Vec<usize> = items[0].children.iter().rev().copied().collect();
    while let Some(index) = stack.pop() {
        let item = &items[index];
        let own = item.frame();
        let frame = if item.pid == app {
            if item.traits() & traits::REMOTE_HOST != 0 {
                host = own;
                continue;
            }
            own
        } else {
            host.zip(own).map(|(host, own)| Frame {
                x: host.x + own.x,
                y: host.y + own.y,
                ..own
            })
        };
        out.extend(item.element(frame, bounds, item.pid != app));
        stack.extend(item.children.iter().rev());
    }
    out
}

const HOST_API_VERSION: u64 = 7;
const MAX_ITEMS: usize = 600;
const MAX_IN_FLIGHT: usize = 64;
pub const READ_TIMEOUT: Duration = Duration::from_secs(10);
const GOODBYE_TIMEOUT: Duration = Duration::from_secs(1);

struct Header {
    id: u32,
    conversation: u32,
    expects_reply: bool,
}

impl Header {
    fn of(message: &Message) -> Self {
        let raw = message.message_header.serialize();
        let word = |at: usize| u32::from_le_bytes([raw[at], raw[at + 1], raw[at + 2], raw[at + 3]]);
        Self {
            id: word(16),
            conversation: word(20),
            expects_reply: word(28) == 1,
        }
    }
}

async fn within<T>(limit: Duration, step: impl Future<Output = Result<T>>) -> Result<T> {
    timeout(limit, step).await.map_err(|_| Status::Expired)?
}

pub struct Session<S> {
    wire: S,
    next: u32,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Session<S> {
    pub async fn open(wire: S) -> Result<Self> {
        let mut session = Self { wire, next: 0 };
        let mut capabilities = Dictionary::new();
        capabilities.insert("com.apple.private.DTXConnection".into(), integer(1));
        capabilities.insert("com.apple.private.DTXBlockCompression".into(), integer(0));
        session
            .call(
                "_notifyOfPublishedCapabilities:",
                Some(Value::Dictionary(capabilities)),
                false,
            )
            .await?;
        session
            .call("clientNeedsAccessibility:", Some(true.into()), false)
            .await?;
        Ok(session)
    }

    pub async fn read(&mut self, silence: Duration) -> Result<Screen> {
        timeout(READ_TIMEOUT, self.walk(silence))
            .await
            .map_err(|_| Status::Expired)?
    }

    pub async fn close(mut self) -> Result<()> {
        let goodbye = async {
            self.call("clientNeedsAccessibility:", Some(false.into()), true)
                .await?;
            let mut rest = [0; 4096];
            while matches!(self.wire.read(&mut rest).await, Ok(count) if count > 0) {}
            Ok(())
        };
        let done = timeout(GOODBYE_TIMEOUT, goodbye)
            .await
            .unwrap_or(Err(Status::Expired));
        let _ = self.wire.shutdown().await;
        done
    }

    pub async fn front_app(&mut self) -> Result<i64> {
        Ok(self.front().await?.pid)
    }

    async fn front(&mut self) -> Result<Target> {
        self.send(&request(4, &[], None)?).await?;
        self.answer(4)
            .await?
            .as_ref()
            .and_then(Node::target)
            .ok_or(Status::Protocol)
    }

    async fn walk(&mut self, silence: Duration) -> Result<Screen> {
        let app = within(silence, self.front()).await?;
        let mut items = Vec::new();
        let mut waiting = VecDeque::from([(None, app)]);
        let mut asked: VecDeque<(Option<usize>, i64)> = VecDeque::new();
        loop {
            while asked.len() < MAX_IN_FLIGHT && items.len() + asked.len() < MAX_ITEMS {
                let Some((parent, target)) = waiting.pop_front() else {
                    break;
                };
                let request = request(5, &attribute::ALL, Some(&target))?;
                within(silence, self.send(&request)).await?;
                asked.push_back((parent, target.pid));
            }
            let Some((parent, pid)) = asked.pop_front() else {
                break;
            };
            let Some(answer) = within(silence, self.answer(5)).await? else {
                continue;
            };
            let index = items.len();
            if let Some(Node::List(children)) = answer.entry(attribute::CHILDREN) {
                waiting.extend(
                    children
                        .iter()
                        .filter_map(Node::target)
                        .map(|child| (Some(index), child)),
                );
            }
            items.push(Item {
                pid,
                answer,
                children: Vec::new(),
            });
            if let Some(parent) = parent {
                items[parent].children.push(index);
            }
        }
        let bounds = items
            .first()
            .and_then(Item::frame)
            .ok_or(Status::Protocol)?;
        Ok(Screen {
            app: items[0].pid,
            width: bounds.width,
            height: bounds.height,
            complete: waiting.is_empty(),
            elements: flatten(&items, bounds),
        })
    }

    async fn answer(&mut self, kind: i64) -> Result<Option<Node>> {
        loop {
            let message = self.receive().await?;
            let Some(AuxValue::Array(bytes)) = message.aux.as_ref().and_then(|a| a.values.first())
            else {
                continue;
            };
            let Ok(Node::Data(bytes)) = unarchive(bytes) else {
                continue;
            };
            let response = unarchive(&bytes)?;
            if response.field("associatedRequestType").and_then(Node::int) == Some(kind) {
                return Ok(response.field("resultData").cloned());
            }
        }
    }

    async fn receive(&mut self) -> Result<Message> {
        let message = Message::from_reader(&mut self.wire).await?;
        let header = Header::of(&message);
        if header.expects_reply {
            let version =
                message.data.as_ref().and_then(Value::as_string) == Some("hostAPIVersion");
            self.reply(&header, version.then(|| integer(HOST_API_VERSION)))
                .await?;
        }
        Ok(message)
    }

    async fn send(&mut self, archive: &[u8]) -> Result<()> {
        self.call(
            "processDataFromHost:",
            Some(Value::Data(archive.to_vec())),
            false,
        )
        .await
        .map(|_| ())
    }

    async fn call(&mut self, method: &str, argument: Option<Value>, reply: bool) -> Result<u32> {
        self.next += 1;
        let message = Message::new(
            MessageHeader::new(0, 1, self.next, 0, 0, reply),
            PayloadHeader::method_invocation(),
            argument.map(|value| Aux::from_values(vec![AuxValue::archived_value(value)])),
            Some(method.into()),
        );
        self.write(&message.serialize()).await?;
        Ok(self.next)
    }

    async fn reply(&mut self, to: &Header, value: Option<Value>) -> Result<()> {
        const PAYLOAD_KIND: usize = 32;
        const OBJECT: u8 = 3;
        let has_value = value.is_some();
        let mut bytes = Message::new(
            MessageHeader::new(0, 1, to.id, to.conversation + 1, 0, false),
            PayloadHeader::new(),
            None,
            value,
        )
        .serialize();
        if has_value {
            bytes[PAYLOAD_KIND] = OBJECT;
        }
        self.write(&bytes).await
    }

    async fn write(&mut self, bytes: &[u8]) -> Result<()> {
        self.wire
            .write_all(bytes)
            .await
            .map_err(|_| Status::Transport)?;
        self.wire.flush().await.map_err(|_| Status::Transport)
    }
}

#[cfg(test)]
pub(crate) mod tests;
