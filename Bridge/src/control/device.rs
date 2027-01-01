use crate::control::batch::{
    ActionChannel, BatchError, ControlDriver, ScreenElement, ScreenSnapshot,
    is_retriable_presend_error, normalize_open_url, parse_screenshot_output,
};
use crate::control::coords::{DisplayMetrics, parse_display_info};
use crate::control::session::{Device, ScreenshotCommand};
use idevice::{
    IdeviceService, ReadWrite, RsdService,
    core_device::{
        AppServiceClient, CoreDeviceServiceClient, GENERAL_PASTEBOARD, PasteboardServiceClient,
        hid::{
            DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, HidSurface, KeyboardUsage, MainKeyboardService,
            TOUCHSCREEN_STATE_CONTACT, TOUCHSCREEN_STATE_RELEASE, UniversalHidServiceClient,
            build_touchscreen_report,
        },
    },
    core_device_proxy::CoreDeviceProxy,
    dvt::{remote_server::RemoteServerClient, screenshot::ScreenshotClient},
    provider::{RsdProvider, UsbmuxdProvider},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
    usbmuxd::UsbmuxdAddr,
};
use mobile_desk_control::Status;
use mobile_desk_control::input::{HID_READY_WAIT, Point, launch_url_allowed};
use mobile_desk_control::screen_text::{self, Screen};
use plist::Value;
use serde::Deserialize;
use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::net::Ipv6Addr;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf};
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::sync::Mutex;
use tokio::time::Instant;

const DEVICE_INFO_SERVICE: &str = "com.apple.coredevice.deviceinfo";
const APP_SERVICE: &str = "com.apple.coredevice.appservice";
const UNIVERSAL_HID_SERVICE: &str = "com.apple.coredevice.hid.universalhidservice";
const PASTEBOARD_SERVICE: &str = "com.apple.coredevice.pasteboardservice";
const DVT_SERVICE: &str = "com.apple.instruments.dtservicehub";
const GET_DISPLAY_INFO: &str = "com.apple.coredevice.feature.getdisplayinfo";
const LAUNCH_APPLICATION: &str = "com.apple.coredevice.feature.launchapplication";

const MIN_IPV6_PACKET_LEN: usize = 40;
const MAX_IPV6_PACKET_LEN: usize = 65575;
const MAX_PROXY_HEADER_LEN: usize = 8192;
const MAX_QUEUED_WIRE_OUT: usize = 262_144;
const PROXY_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const PROXY_ATTACH_TIMEOUT: Duration = Duration::from_secs(12);

pub const INNER_UNAVAILABLE_GUIDANCE: &str =
    "폰에서 비행기 모드를 잠깐 켰다 꺼 주세요 (inner_unavailable)";

type Wire = Box<dyn ReadWrite>;

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ProxyTunnelInfo {
    pub client_address: Ipv6Addr,
    pub server_address: Ipv6Addr,
    pub mtu: u16,
    pub server_rsd_port: u16,
    #[serde(default)]
    pub footprint: u64,
    #[serde(default)]
    pub peak_footprint: u64,
}

#[derive(Deserialize)]
struct ProxyErrorEnvelope {
    error: String,
}

pub fn parse_proxy_tunnel_info(line: &str) -> Result<ProxyTunnelInfo, BatchError> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Err(BatchError::Driver("empty proxy header".into()));
    }
    if let Ok(err_env) = serde_json::from_str::<ProxyErrorEnvelope>(trimmed) {
        if err_env.error == "inner_unavailable" {
            return Err(BatchError::Driver(INNER_UNAVAILABLE_GUIDANCE.into()));
        }
        return Err(BatchError::Driver(format!(
            "proxy error: {}",
            err_env.error
        )));
    }
    let info: ProxyTunnelInfo = serde_json::from_str(trimmed)
        .map_err(|err| BatchError::Driver(format!("invalid proxy header JSON: {err}")))?;
    if info.server_rsd_port == 0
        || !(1280..=16000).contains(&info.mtu)
        || info.client_address == info.server_address
        || [info.client_address, info.server_address].iter().any(|ip| {
            ip.is_unspecified() || ip.is_multicast() || ip.is_loopback() || ip.to_ipv4().is_some()
        })
    {
        return Err(BatchError::Driver("invalid proxy tunnel parameters".into()));
    }
    Ok(info)
}

pub struct PrefixedStream<S> {
    prefix: Vec<u8>,
    offset: usize,
    inner: S,
}

impl<S> fmt::Debug for PrefixedStream<S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PrefixedStream")
            .field(
                "remaining_prefix",
                &(self.prefix.len().saturating_sub(self.offset)),
            )
            .finish()
    }
}

impl<S> PrefixedStream<S> {
    pub fn new(prefix: Vec<u8>, inner: S) -> Self {
        Self {
            prefix,
            offset: 0,
            inner,
        }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for PrefixedStream<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.offset < this.prefix.len() {
            let avail = &this.prefix[this.offset..];
            let n = avail.len().min(buf.remaining());
            buf.put_slice(&avail[..n]);
            this.offset += n;
            if this.offset == this.prefix.len() {
                this.prefix.clear();
                this.offset = 0;
            }
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut this.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for PrefixedStream<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.get_mut().inner).poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}

pub struct ProxyPacketStream<S> {
    inner: S,
    wire_in: Vec<u8>,
    read_plain: Vec<u8>,
    read_plain_off: usize,
    write_plain: Vec<u8>,
    wire_out: Vec<u8>,
    wire_out_off: usize,
}

impl<S> fmt::Debug for ProxyPacketStream<S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProxyPacketStream")
            .field("wire_in", &self.wire_in.len())
            .field(
                "wire_out",
                &(self.wire_out.len().saturating_sub(self.wire_out_off)),
            )
            .finish()
    }
}

impl<S> ProxyPacketStream<S> {
    pub fn new(inner: S) -> Self {
        Self {
            inner,
            wire_in: Vec::new(),
            read_plain: Vec::new(),
            read_plain_off: 0,
            write_plain: Vec::new(),
            wire_out: Vec::new(),
            wire_out_off: 0,
        }
    }

    fn validate_ipv6_packet(pkt: &[u8]) -> bool {
        if !(MIN_IPV6_PACKET_LEN..=MAX_IPV6_PACKET_LEN).contains(&pkt.len()) {
            return false;
        }
        if pkt[0] >> 4 != 6 {
            return false;
        }
        let expected = MIN_IPV6_PACKET_LEN + usize::from(u16::from_be_bytes([pkt[4], pkt[5]]));
        expected == pkt.len()
    }

    fn drain_wire_out(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>>
    where
        S: AsyncWrite + Unpin,
    {
        while self.wire_out_off < self.wire_out.len() {
            match Pin::new(&mut self.inner).poll_write(cx, &self.wire_out[self.wire_out_off..]) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                Poll::Ready(Ok(0)) => {
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "proxy transport accepted zero bytes",
                    )));
                }
                Poll::Ready(Ok(n)) => {
                    self.wire_out_off += n;
                }
            }
        }
        self.wire_out.clear();
        self.wire_out_off = 0;
        Poll::Ready(Ok(()))
    }

    fn frame_pending_outbound(&mut self) -> io::Result<()> {
        while self.write_plain.len() >= MIN_IPV6_PACKET_LEN {
            if self.write_plain[0] >> 4 != 6 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "non-IPv6 outbound packet",
                ));
            }
            let total = MIN_IPV6_PACKET_LEN
                + usize::from(u16::from_be_bytes([
                    self.write_plain[4],
                    self.write_plain[5],
                ]));
            if total > MAX_IPV6_PACKET_LEN {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "oversized outbound IPv6 packet",
                ));
            }
            if self.write_plain.len() < total {
                break;
            }
            self.wire_out
                .extend_from_slice(&(total as u32).to_be_bytes());
            self.wire_out.extend_from_slice(&self.write_plain[..total]);
            self.write_plain.drain(..total);
        }
        Ok(())
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for ProxyPacketStream<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        loop {
            if this.read_plain_off < this.read_plain.len() {
                let avail = &this.read_plain[this.read_plain_off..];
                let n = avail.len().min(buf.remaining());
                buf.put_slice(&avail[..n]);
                this.read_plain_off += n;
                if this.read_plain_off == this.read_plain.len() {
                    this.read_plain.clear();
                    this.read_plain_off = 0;
                }
                return Poll::Ready(Ok(()));
            }

            if this.wire_in.len() >= 4 {
                let frame_len = u32::from_be_bytes([
                    this.wire_in[0],
                    this.wire_in[1],
                    this.wire_in[2],
                    this.wire_in[3],
                ]) as usize;
                if !(MIN_IPV6_PACKET_LEN..=MAX_IPV6_PACKET_LEN).contains(&frame_len) {
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid proxy frame length",
                    )));
                }
                if this.wire_in.len() >= 4 + frame_len {
                    let pkt = &this.wire_in[4..4 + frame_len];
                    if !Self::validate_ipv6_packet(pkt) {
                        return Poll::Ready(Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "invalid IPv6 packet in proxy frame",
                        )));
                    }
                    this.read_plain.extend_from_slice(pkt);
                    this.wire_in.drain(..4 + frame_len);
                    continue;
                }
            }

            let mut tmp = [0u8; 16384];
            let mut tmp_buf = ReadBuf::new(&mut tmp);
            match Pin::new(&mut this.inner).poll_read(cx, &mut tmp_buf) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                Poll::Ready(Ok(())) => {
                    let n = tmp_buf.filled().len();
                    if n == 0 {
                        if this.wire_in.is_empty() {
                            return Poll::Ready(Ok(()));
                        }
                        return Poll::Ready(Err(io::Error::new(
                            io::ErrorKind::UnexpectedEof,
                            "truncated proxy frame",
                        )));
                    }
                    this.wire_in.extend_from_slice(&tmp[..n]);
                }
            }
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for ProxyPacketStream<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if this.wire_out.len().saturating_sub(this.wire_out_off) >= MAX_QUEUED_WIRE_OUT {
            match this.drain_wire_out(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                Poll::Ready(Ok(())) => {}
            }
        }
        this.write_plain.extend_from_slice(data);
        if let Err(err) = this.frame_pending_outbound() {
            return Poll::Ready(Err(err));
        }
        if let Poll::Ready(Err(err)) = this.drain_wire_out(cx) {
            return Poll::Ready(Err(err));
        }
        Poll::Ready(Ok(data.len()))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if let Err(err) = this.frame_pending_outbound() {
            return Poll::Ready(Err(err));
        }
        match this.drain_wire_out(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
            Poll::Ready(Ok(())) => {}
        }
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        match this.drain_wire_out(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
            Poll::Ready(Ok(())) => {}
        }
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

pub async fn attach_proxy_stream<S>(
    mut stream: S,
    token: &str,
) -> Result<(ProxyTunnelInfo, ProxyPacketStream<PrefixedStream<S>>), BatchError>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + Sync + fmt::Debug + 'static,
{
    if token.is_empty() || token.contains('\n') || token.contains('\r') {
        return Err(BatchError::Driver("invalid proxy token".into()));
    }
    let mut attach = serde_json::to_vec(&serde_json::json!({
        "op": "attach",
        "token": token,
    }))
    .map_err(|err| BatchError::Driver(format!("encode attach request failed: {err}")))?;
    attach.push(b'\n');
    stream
        .write_all(&attach)
        .await
        .map_err(|err| BatchError::Driver(format!("proxy attach write failed: {err}")))?;
    stream
        .flush()
        .await
        .map_err(|err| BatchError::Driver(format!("proxy attach flush failed: {err}")))?;

    let mut reader = BufReader::new(stream);
    let mut line_bytes = Vec::new();
    loop {
        let available = reader
            .fill_buf()
            .await
            .map_err(|err| BatchError::Driver(format!("proxy header read failed: {err}")))?;
        if available.is_empty() {
            return Err(BatchError::Driver("proxy closed before header".into()));
        }
        if let Some(pos) = available.iter().position(|b| *b == b'\n') {
            if line_bytes.len() + pos > MAX_PROXY_HEADER_LEN {
                return Err(BatchError::Driver("proxy header exceeds limit".into()));
            }
            line_bytes.extend_from_slice(&available[..pos]);
            reader.consume(pos + 1);
            break;
        }
        let take = available.len();
        if line_bytes.len() + take > MAX_PROXY_HEADER_LEN {
            return Err(BatchError::Driver("proxy header exceeds limit".into()));
        }
        line_bytes.extend_from_slice(available);
        reader.consume(take);
    }
    let line = String::from_utf8(line_bytes)
        .map_err(|err| BatchError::Driver(format!("proxy header not UTF-8: {err}")))?;
    let info = parse_proxy_tunnel_info(&line)?;
    let leftover = reader.buffer().to_vec();
    let inner = reader.into_inner();
    Ok((
        info,
        ProxyPacketStream::new(PrefixedStream::new(leftover, inner)),
    ))
}

pub fn build_launch_no_activate_options(
    env: &BTreeMap<String, String>,
) -> (plist::Dictionary, plist::Dictionary) {
    let mut env_dict = plist::Dictionary::new();
    for (k, v) in env {
        env_dict.insert(k.clone(), Value::String(v.clone()));
    }
    let mut platform_options = plist::Dictionary::new();
    platform_options.insert("__ActivateSuspended".into(), Value::Boolean(true));
    (env_dict, platform_options)
}

pub fn resolve_launch_url(bundle_id: &str, url: &str) -> Result<String, BatchError> {
    if launch_url_allowed(bundle_id, url) {
        Ok(url.to_owned())
    } else {
        normalize_open_url(url)
    }
}

pub fn build_launch_url_input(bundle_id: &str, url: &str) -> Result<plist::Dictionary, BatchError> {
    let safe_url = resolve_launch_url(bundle_id, url)?;
    let mut options = plist::Dictionary::new();
    options.insert("arguments".into(), Value::Array(vec![]));
    options.insert(
        "environmentVariables".into(),
        Value::Dictionary(plist::Dictionary::new()),
    );
    options.insert("standardIOUsesPseudoterminals".into(), Value::Boolean(true));
    options.insert("startStopped".into(), Value::Boolean(false));
    options.insert("terminateExisting".into(), Value::Boolean(false));
    let mut user = plist::Dictionary::new();
    user.insert("active".into(), Value::Boolean(true));
    options.insert("user".into(), Value::Dictionary(user));
    let mut platform_bytes = Vec::new();
    plist::to_writer_xml(&mut platform_bytes, &plist::Dictionary::new())
        .map_err(|err| BatchError::Driver(err.to_string()))?;
    options.insert(
        "platformSpecificOptions".into(),
        Value::Data(platform_bytes),
    );
    let mut payload_url = plist::Dictionary::new();
    payload_url.insert("relative".into(), Value::String(safe_url));
    options.insert("payloadURL".into(), Value::Dictionary(payload_url));
    let mut bundle_spec = plist::Dictionary::new();
    bundle_spec.insert("_0".into(), Value::String(bundle_id.to_owned()));
    let mut app_spec = plist::Dictionary::new();
    app_spec.insert("bundleIdentifier".into(), Value::Dictionary(bundle_spec));
    let mut input = plist::Dictionary::new();
    input.insert("applicationSpecifier".into(), Value::Dictionary(app_spec));
    input.insert("options".into(), Value::Dictionary(options));
    input.insert(
        "standardIOIdentifiers".into(),
        Value::Dictionary(plist::Dictionary::new()),
    );
    Ok(input)
}

pub fn select_touch_surface(surfaces: &[HidSurface], unique_id: Option<&str>) -> u64 {
    let Some(unique_id) = unique_id else {
        return DIGITIZER_SURFACE_MAIN_TOUCHSCREEN;
    };
    let suffix = format!("touchscreen({unique_id})");
    surfaces
        .iter()
        .find(|s| {
            s.primary_usage_page == Some(13)
                && s.primary_usage == Some(4)
                && s.service_id != 0
                && s.product
                    .as_ref()
                    .is_some_and(|product| product.ends_with(&suffix))
        })
        .or_else(|| {
            surfaces
                .iter()
                .find(|s| s.service_id == DIGITIZER_SURFACE_MAIN_TOUCHSCREEN)
        })
        .map_or(DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, |s| s.service_id)
}

pub fn split_command_line(raw: &str) -> Result<Vec<String>, BatchError> {
    let mut parts = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    let mut escaped = false;
    for ch in raw.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && quote != Some('\'') {
            escaped = true;
            continue;
        }
        if let Some(q) = quote {
            if ch == q {
                quote = None;
            } else {
                current.push(ch);
            }
            continue;
        }
        if ch == '\'' || ch == '"' {
            quote = Some(ch);
            continue;
        }
        if ch.is_whitespace() {
            if !current.is_empty() {
                parts.push(std::mem::take(&mut current));
            }
            continue;
        }
        current.push(ch);
    }
    if escaped || quote.is_some() {
        return Err(BatchError::InvalidAction(
            "unterminated quote or escape in screen command".into(),
        ));
    }
    if !current.is_empty() {
        parts.push(current);
    }
    if parts.is_empty() {
        return Err(BatchError::InvalidAction("empty screen command".into()));
    }
    Ok(parts)
}

pub async fn run_screen_command(template: &str, udid: &str) -> Result<String, BatchError> {
    let parts = split_command_line(template)?;
    let (program, args) = parts
        .split_first()
        .ok_or_else(|| BatchError::InvalidAction("empty screen command".into()))?;
    let mut cmd = Command::new(program);
    cmd.args(args);
    if !udid.is_empty() {
        cmd.arg(udid);
    }
    cmd.kill_on_drop(true);
    let output = cmd
        .output()
        .await
        .map_err(|err| BatchError::Driver(format!("screen command {program} failed: {err}")))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(BatchError::Driver(format!(
            "screen command {program} exited with {}: {}",
            output.status,
            stderr.trim()
        )));
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn read_failed(status: Status) -> BatchError {
    BatchError::Driver(format!("screen read failed: {status:?}"))
}

fn turned(screen: &Screen, display: &DisplayMetrics) -> Result<bool, BatchError> {
    let (width, height) = display.displayed_points()?;
    let same = |a: f64, b: f64| (a - b).abs() < 1.0;
    Ok(!same(width, height) && same(screen.width, height) && same(screen.height, width))
}

pub fn snapshot_of(screen: Screen, display: &DisplayMetrics) -> Result<ScreenSnapshot, BatchError> {
    let turned = turned(&screen, display)?;
    let elements = screen
        .elements
        .into_iter()
        .map(|element| {
            let center = element.center.filter(|_| !turned);
            ScreenElement {
                kind: element.kind.to_owned(),
                label: element.label,
                text: None,
                value: element.value,
                x: center.map(|(x, _)| x),
                y: center.map(|(_, y)| y),
                enabled: (!element.enabled).then_some(false),
                focused: element.focused,
            }
        })
        .collect();
    Ok(ScreenSnapshot {
        elements,
        screenshot_path: None,
        app: Some(screen.app),
    })
}

struct ActiveTouch {
    hid: UniversalHidServiceClient<Wire>,
    surface_id: u64,
    ready_at: Instant,
    unchecked: bool,
}

struct ActiveKeyboard {
    hid: UniversalHidServiceClient<Wire>,
    service: MainKeyboardService,
    unchecked: bool,
}

#[derive(Clone)]
enum ReconnectTarget {
    Usbmuxd { udid: String },
    Proxy { addr: String, token: String },
}

struct SessionTransport {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
}

enum PreparedAppService {
    Launch(AppServiceClient<Wire>),
    LaunchUrl(CoreDeviceServiceClient<Wire>),
}

pub struct LiveDeviceSession {
    transport: Option<SessionTransport>,
    display: DisplayMetrics,
    reconnect_target: Option<ReconnectTarget>,
    touch_hid: Option<ActiveTouch>,
    keyboard: Option<ActiveKeyboard>,
    pasteboard: Option<PasteboardServiceClient<Wire>>,
    app_service: Option<PreparedAppService>,
    screenshot_command: Option<ScreenshotCommand>,
    screen_text: Arc<Mutex<Option<screen_text::Session<Wire>>>>,
    #[cfg(test)]
    hid_peer: Option<hid_peer::HidPeer>,
}

impl LiveDeviceSession {
    async fn query_display(
        adapter: &mut AdapterHandle,
        rsd: &RsdHandshake,
    ) -> Result<DisplayMetrics, BatchError> {
        let info_port = rsd
            .services
            .get(DEVICE_INFO_SERVICE)
            .map(|s| s.port)
            .ok_or_else(|| BatchError::Driver("deviceinfo service unavailable".into()))?;
        let info_socket = adapter
            .connect_to_service_port(info_port)
            .await
            .map_err(|err| BatchError::Driver(format!("deviceinfo connect failed: {err}")))?;
        let mut info_client = CoreDeviceServiceClient::new(info_socket)
            .await
            .map_err(|err| BatchError::Driver(format!("deviceinfo init failed: {err}")))?;
        let display_plist = info_client
            .invoke_with_plist(GET_DISPLAY_INFO, plist::Dictionary::new())
            .await
            .map_err(|err| BatchError::Driver(format!("getdisplayinfo failed: {err}")))?;
        Ok(parse_display_info(&display_plist)?)
    }

    async fn query_current_display(&mut self) -> Result<DisplayMetrics, BatchError> {
        let transport = self
            .transport
            .as_mut()
            .ok_or_else(|| BatchError::Driver("device session disconnected".into()))?;
        Self::query_display(&mut transport.adapter, &transport.rsd).await
    }

    async fn from_adapter(
        mut adapter: AdapterHandle,
        rsd_port: u16,
        host_uuid: Option<uuid::Uuid>,
    ) -> Result<Self, BatchError> {
        let rsd_socket = adapter
            .connect_to_service_port(rsd_port)
            .await
            .map_err(|err| BatchError::Driver(format!("RSD connect failed: {err}")))?;
        let rsd = match host_uuid {
            Some(uuid) => RsdHandshake::new_with_uuid(rsd_socket, uuid).await,
            None => RsdHandshake::new(rsd_socket).await,
        }
        .map_err(|err| BatchError::Driver(format!("RSD handshake failed: {err}")))?;
        let display = Self::query_display(&mut adapter, &rsd).await?;
        Ok(Self {
            transport: Some(SessionTransport { adapter, rsd }),
            display,
            reconnect_target: None,
            touch_hid: None,
            keyboard: None,
            pasteboard: None,
            app_service: None,
            screenshot_command: None,
            screen_text: Arc::default(),
            #[cfg(test)]
            hid_peer: None,
        })
    }

    async fn connect_usbmuxd_once(udid: &str) -> Result<Self, BatchError> {
        let addr = UsbmuxdAddr::from_env_var()
            .map_err(|err| BatchError::Driver(format!("usbmuxd address error: {err}")))?;
        let mut usbmuxd = addr
            .connect(0)
            .await
            .map_err(|err| BatchError::Driver(format!("usbmuxd connect failed: {err}")))?;
        let dev = usbmuxd
            .get_device(udid)
            .await
            .map_err(|err| BatchError::Driver(format!("device lookup failed: {err}")))?;
        let provider = UsbmuxdProvider {
            addr,
            tag: 0,
            udid: dev.udid,
            device_id: dev.device_id,
            label: "control-ctl".to_owned(),
        };
        let proxy = CoreDeviceProxy::connect(&provider)
            .await
            .map_err(|err| BatchError::Driver(format!("CoreDeviceProxy failed: {err}")))?;
        let rsd_port = proxy.tunnel_info().server_rsd_port;
        let tcp = proxy
            .create_software_tunnel()
            .map_err(|err| BatchError::Driver(format!("software tunnel failed: {err}")))?;
        let mut session = Self::from_adapter(tcp.to_async_handle(), rsd_port, None).await?;
        session.reconnect_target = Some(ReconnectTarget::Usbmuxd {
            udid: udid.to_owned(),
        });
        Ok(session)
    }

    pub async fn connect(udid: &str) -> Result<Self, BatchError> {
        match Self::connect_usbmuxd_once(udid).await {
            Ok(session) => Ok(session),
            Err(err) if is_retriable_presend_error(&err) => Self::connect_usbmuxd_once(udid).await,
            Err(err) => Err(err),
        }
    }

    async fn connect_proxy_once(addr: &str, token: &str) -> Result<Self, BatchError> {
        if addr.trim().is_empty() {
            return Err(BatchError::Driver("proxy address required".into()));
        }
        let stream = tokio::time::timeout(PROXY_CONNECT_TIMEOUT, TcpStream::connect(addr))
            .await
            .map_err(|_| BatchError::Driver("proxy TCP connect timed out".into()))?
            .map_err(|err| BatchError::Driver(format!("proxy TCP connect failed: {err}")))?;
        let _ = stream.set_nodelay(true);
        let mut session = Self::connect_proxy_stream(stream, token).await?;
        session.reconnect_target = Some(ReconnectTarget::Proxy {
            addr: addr.to_owned(),
            token: token.to_owned(),
        });
        Ok(session)
    }

    pub async fn connect_proxy(addr: &str, token: &str) -> Result<Self, BatchError> {
        match Self::connect_proxy_once(addr, token).await {
            Ok(session) => Ok(session),
            Err(err) if is_retriable_presend_error(&err) => {
                Self::connect_proxy_once(addr, token).await
            }
            Err(err) => Err(err),
        }
    }

    pub async fn connect_proxy_stream<S>(stream: S, token: &str) -> Result<Self, BatchError>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + Sync + fmt::Debug + 'static,
    {
        let (info, packet_stream) =
            tokio::time::timeout(PROXY_ATTACH_TIMEOUT, attach_proxy_stream(stream, token))
                .await
                .map_err(|_| BatchError::Driver("proxy attach handshake timed out".into()))??;
        let mut tcp = Adapter::new(
            Box::new(packet_stream),
            info.client_address.into(),
            info.server_address.into(),
        );
        tcp.set_mss(usize::from(info.mtu).min(8192) - 60);
        let host_uuid = Self::proxy_rsd_host_uuid(&info);
        Self::from_adapter(tcp.to_async_handle(), info.server_rsd_port, Some(host_uuid)).await
    }

    fn proxy_rsd_host_uuid(info: &ProxyTunnelInfo) -> uuid::Uuid {
        mobile_desk_control::proxy::shared_tunnel_host_uuid(
            info.client_address,
            info.server_address,
        )
    }

    async fn reconnect_session(&mut self) -> Result<(), BatchError> {
        let target = self
            .reconnect_target
            .clone()
            .ok_or_else(|| BatchError::Driver("session reconnect target unavailable".into()))?;
        self.close_reader().await;
        self.touch_hid = None;
        self.keyboard = None;
        self.pasteboard = None;
        self.app_service = None;
        self.transport = None;
        let fresh = match target {
            ReconnectTarget::Proxy { addr, token } => {
                Self::connect_proxy_once(&addr, &token).await?
            }
            ReconnectTarget::Usbmuxd { udid } => Self::connect_usbmuxd_once(&udid).await?,
        };
        self.transport = fresh.transport;
        self.display = fresh.display;
        Ok(())
    }

    async fn connect_service(&mut self, name: &str) -> Result<Wire, BatchError> {
        #[cfg(test)]
        if let (UNIVERSAL_HID_SERVICE, Some(peer)) = (name, &self.hid_peer) {
            return Ok(Box::new(peer.dial()));
        }
        let transport = self
            .transport
            .as_mut()
            .ok_or_else(|| BatchError::Driver("device session disconnected".into()))?;
        let port = transport
            .rsd
            .services
            .get(name)
            .map(|s| s.port)
            .ok_or_else(|| BatchError::Driver(format!("service unavailable: {name}")))?;
        transport
            .adapter
            .connect_to_service_port(port)
            .await
            .map_err(|err| BatchError::Driver(format!("connect {name} failed: {err}")))
    }

    async fn take_screenshot_once(&mut self) -> Result<Vec<u8>, BatchError> {
        let wire = self.connect_service(DVT_SERVICE).await?;
        let mut dvt = RemoteServerClient::new(wire);
        let mut screenshot = ScreenshotClient::new(&mut dvt)
            .await
            .map_err(|err| BatchError::Driver(format!("DVT screenshot channel failed: {err}")))?;
        screenshot
            .take_screenshot()
            .await
            .map_err(|err| BatchError::Driver(format!("take_screenshot failed: {err}")))
    }

    async fn ensure_touch_once(&mut self) -> Result<(), BatchError> {
        if let Some(mut touch) = self.touch_hid.take_if(|touch| touch.unchecked)
            && let Ok(surfaces) = touch.hid.list_connected_services().await
        {
            touch.surface_id = select_touch_surface(&surfaces, self.display.unique_id.as_deref());
            touch.unchecked = false;
            self.touch_hid = Some(touch);
        }
        if self.touch_hid.is_none() {
            let wire = self.connect_service(UNIVERSAL_HID_SERVICE).await?;
            let mut hid = UniversalHidServiceClient::from_stream(wire)
                .await
                .map_err(|err| BatchError::Driver(format!("HID init failed: {err}")))?;
            let surfaces = hid
                .list_connected_services()
                .await
                .map_err(|err| BatchError::Driver(format!("HID surface list failed: {err}")))?;
            self.touch_hid = Some(ActiveTouch {
                hid,
                surface_id: select_touch_surface(&surfaces, self.display.unique_id.as_deref()),
                ready_at: Instant::now() + HID_READY_WAIT,
                unchecked: false,
            });
        }
        Ok(())
    }

    async fn ensure_keyboard_once(&mut self) -> Result<(), BatchError> {
        if let Some(mut kb) = self.keyboard.take_if(|kb| kb.unchecked)
            && kb.hid.list_connected_services().await.is_ok()
        {
            kb.unchecked = false;
            self.keyboard = Some(kb);
        }
        if self.keyboard.is_none() {
            let wire = self.connect_service(UNIVERSAL_HID_SERVICE).await?;
            let mut hid = UniversalHidServiceClient::from_stream(wire)
                .await
                .map_err(|err| BatchError::Driver(format!("keyboard HID init failed: {err}")))?;
            let service = hid
                .create_main_keyboard()
                .await
                .map_err(|err| BatchError::Driver(format!("create_main_keyboard failed: {err}")))?;
            tokio::time::sleep(HID_READY_WAIT).await;
            self.keyboard = Some(ActiveKeyboard {
                hid,
                service,
                unchecked: false,
            });
        }
        Ok(())
    }

    async fn ensure_pasteboard_once(&mut self) -> Result<(), BatchError> {
        if self.pasteboard.is_none() {
            let wire = self.connect_service(PASTEBOARD_SERVICE).await?;
            let client = PasteboardServiceClient::from_stream(wire)
                .await
                .map_err(|err| BatchError::Driver(format!("pasteboard init failed: {err}")))?;
            self.pasteboard = Some(client);
        }
        Ok(())
    }

    async fn ensure_app_service_once(&mut self, with_url: bool) -> Result<(), BatchError> {
        let already_ready = matches!(
            (&self.app_service, with_url),
            (Some(PreparedAppService::LaunchUrl(_)), true)
                | (Some(PreparedAppService::Launch(_)), false)
        );
        if already_ready {
            return Ok(());
        }
        self.app_service = None;
        let wire = self.connect_service(APP_SERVICE).await?;
        if with_url {
            let client = CoreDeviceServiceClient::new(wire)
                .await
                .map_err(|err| BatchError::Driver(format!("appservice init failed: {err}")))?;
            self.app_service = Some(PreparedAppService::LaunchUrl(client));
        } else {
            let client = AppServiceClient::from_stream(wire)
                .await
                .map_err(|err| BatchError::Driver(format!("appservice init failed: {err}")))?;
            self.app_service = Some(PreparedAppService::Launch(client));
        }
        Ok(())
    }

    async fn prepare_channel_once(&mut self, channel: ActionChannel) -> Result<(), BatchError> {
        match channel {
            ActionChannel::Touch => self.ensure_touch_once().await,
            ActionChannel::Keyboard => self.ensure_keyboard_once().await,
            ActionChannel::Paste => {
                self.ensure_pasteboard_once().await?;
                self.ensure_keyboard_once().await
            }
            ActionChannel::App { with_url } => self.ensure_app_service_once(with_url).await,
        }
    }

    async fn prepare_channel_with_reconnect(
        &mut self,
        channel: ActionChannel,
    ) -> Result<(), BatchError> {
        match self.prepare_channel_once(channel).await {
            Ok(()) => Ok(()),
            Err(err) if self.reconnect_target.is_some() && is_retriable_presend_error(&err) => {
                self.reconnect_session().await?;
                self.prepare_channel_once(channel).await
            }
            Err(err) => Err(err),
        }
    }

    async fn take_launch_app_service(&mut self) -> Result<AppServiceClient<Wire>, BatchError> {
        if !matches!(self.app_service, Some(PreparedAppService::Launch(_))) {
            self.prepare_channel_with_reconnect(ActionChannel::App { with_url: false })
                .await?;
        }
        match self.app_service.take() {
            Some(PreparedAppService::Launch(client)) => Ok(client),
            _ => Err(BatchError::Driver("appservice unavailable".into())),
        }
    }

    async fn take_launch_url_service(
        &mut self,
    ) -> Result<CoreDeviceServiceClient<Wire>, BatchError> {
        if !matches!(self.app_service, Some(PreparedAppService::LaunchUrl(_))) {
            self.prepare_channel_with_reconnect(ActionChannel::App { with_url: true })
                .await?;
        }
        match self.app_service.take() {
            Some(PreparedAppService::LaunchUrl(client)) => Ok(client),
            _ => Err(BatchError::Driver("appservice unavailable".into())),
        }
    }

    async fn read_screen_text_once(&mut self) -> Result<Screen, BatchError> {
        let mut slot = self.screen_text.clone().lock_owned().await;
        let mut session = match slot.take() {
            Some(session) => session,
            None => {
                let wire = self.connect_service(screen_text::SERVICE).await?;
                screen_text::Session::open(wire)
                    .await
                    .map_err(read_failed)?
            }
        };
        tokio::spawn(async move {
            match session.read().await {
                Ok(screen) => {
                    *slot = Some(session);
                    Ok(screen)
                }
                Err(err) => {
                    let _ = session.close().await;
                    Err(read_failed(err))
                }
            }
        })
        .await
        .map_err(|err| BatchError::Driver(format!("screen read stopped: {err}")))?
    }

    async fn read_screen_text(&mut self) -> Result<ScreenSnapshot, BatchError> {
        let held = self.screen_text.lock().await.is_some();
        let mut read = self.read_screen_text_once().await;
        if held && read.is_err() {
            read = self.read_screen_text_once().await;
        }
        let screen = match read {
            Ok(screen) => screen,
            Err(err) if self.reconnect_target.is_some() && err != read_failed(Status::Expired) => {
                self.reconnect_session().await?;
                self.read_screen_text_once().await?
            }
            Err(err) => return Err(err),
        };
        if turned(&screen, &self.display)? {
            self.refresh_display().await?;
        }
        snapshot_of(screen, &self.display)
    }

    async fn close_reader(&mut self) {
        if let Some(session) = self.screen_text.lock().await.take() {
            let _ = session.close().await;
        }
    }
}

impl Device for LiveDeviceSession {
    fn set_screenshot_command(&mut self, command: Option<ScreenshotCommand>) {
        self.screenshot_command = command;
    }

    async fn take_screenshot(&mut self) -> Result<Vec<u8>, BatchError> {
        match self.take_screenshot_once().await {
            Ok(bytes) => Ok(bytes),
            Err(err) if self.reconnect_target.is_some() && is_retriable_presend_error(&err) => {
                self.reconnect_session().await?;
                self.take_screenshot_once().await
            }
            Err(err) => Err(err),
        }
    }

    async fn launch_no_activate(
        &mut self,
        bundle_id: &str,
        env: &BTreeMap<String, String>,
        terminate_existing: bool,
    ) -> Result<u32, BatchError> {
        let (env_dict, platform_options) = build_launch_no_activate_options(env);
        let mut client = self.take_launch_app_service().await?;
        let launched = client
            .launch_application(
                bundle_id,
                &[],
                terminate_existing,
                false,
                Some(env_dict),
                Some(platform_options),
                None,
            )
            .await
            .map_err(|err| BatchError::Driver(format!("launch-no-activate failed: {err}")))?;
        Ok(launched.pid)
    }

    async fn end_command(&mut self) {
        if let Some(mut kb) = self.keyboard.take()
            && kb.hid.reset_main_keyboard(&mut kb.service).await.is_ok()
        {
            kb.unchecked = true;
            self.keyboard = Some(kb);
        }
        if let Some(touch) = &mut self.touch_hid {
            touch.unchecked = true;
        }
        self.pasteboard = None;
        self.app_service = None;
    }

    async fn close(&mut self) {
        self.close_reader().await;
        if let Some(mut kb) = self.keyboard.take() {
            let _ = kb.hid.remove_main_keyboard(&mut kb.service).await;
        }
        self.touch_hid = None;
        self.pasteboard = None;
        self.app_service = None;
    }
}

impl ControlDriver for LiveDeviceSession {
    fn display(&self) -> &DisplayMetrics {
        &self.display
    }

    async fn prepare_channel(&mut self, channel: ActionChannel) -> Result<(), BatchError> {
        self.prepare_channel_once(channel).await
    }

    fn can_reconnect(&self) -> bool {
        self.reconnect_target.is_some()
    }

    async fn reconnect(&mut self) -> Result<(), BatchError> {
        self.reconnect_session().await
    }

    async fn refresh_display(&mut self) -> Result<(), BatchError> {
        let updated = match self.query_current_display().await {
            Ok(updated) => updated,
            Err(err) if self.reconnect_target.is_some() && is_retriable_presend_error(&err) => {
                self.reconnect_session().await?;
                return Ok(());
            }
            Err(err) => return Err(err),
        };
        if updated.unique_id != self.display.unique_id {
            self.touch_hid = None;
        }
        self.display = updated;
        Ok(())
    }

    async fn open_app(&mut self, bundle_id: &str, url: Option<&str>) -> Result<(), BatchError> {
        if let Some(target_url) = url {
            let input = build_launch_url_input(bundle_id, target_url)?;
            let mut client = self.take_launch_url_service().await?;
            let res = client
                .invoke_with_plist(LAUNCH_APPLICATION, input)
                .await
                .map_err(|err| BatchError::Driver(format!("launch url failed: {err}")))?;
            if res
                .as_dictionary()
                .and_then(|d| d.get("processToken"))
                .is_none()
            {
                return Err(BatchError::Driver("missing processToken".into()));
            }
            Ok(())
        } else {
            let mut client = self.take_launch_app_service().await?;
            client
                .launch_application(bundle_id, &[], false, false, None, None, None)
                .await
                .map_err(|err| BatchError::Driver(format!("launch app failed: {err}")))?;
            Ok(())
        }
    }

    async fn touch_contact(&mut self, point: Point, down: bool) -> Result<(), BatchError> {
        if self.touch_hid.is_none() {
            if down {
                self.prepare_channel_with_reconnect(ActionChannel::Touch)
                    .await?;
            } else {
                self.ensure_touch_once().await?;
            }
        }
        let touch = self
            .touch_hid
            .as_mut()
            .ok_or_else(|| BatchError::Driver("touch HID unavailable".into()))?;
        tokio::time::sleep_until(touch.ready_at).await;
        let state = if down {
            TOUCHSCREEN_STATE_CONTACT
        } else {
            TOUCHSCREEN_STATE_RELEASE
        };
        let report = build_touchscreen_report(state, point.0, point.1, None);
        touch
            .hid
            .send_report(touch.surface_id, report)
            .await
            .map_err(|err| BatchError::Driver(format!("touch report failed: {err}")))
    }

    async fn key_event(&mut self, usage: u8, down: bool) -> Result<(), BatchError> {
        let usage = KeyboardUsage::new(u16::from(usage))
            .map_err(|_| BatchError::InvalidAction(format!("invalid HID usage {usage}")))?;
        if self.keyboard.is_none() {
            if down {
                self.prepare_channel_with_reconnect(ActionChannel::Keyboard)
                    .await?;
            } else {
                self.ensure_keyboard_once().await?;
            }
        }
        let kb = self
            .keyboard
            .as_mut()
            .ok_or_else(|| BatchError::Driver("keyboard unavailable".into()))?;
        let res = if down {
            kb.hid.main_keyboard_key_down(&mut kb.service, usage).await
        } else {
            kb.hid.main_keyboard_key_up(&mut kb.service, usage).await
        };
        res.map_err(|err| BatchError::Driver(format!("keyboard event failed: {err}")))
    }

    async fn set_pasteboard(&mut self, text: &str) -> Result<(), BatchError> {
        if self.pasteboard.is_none() {
            match self.ensure_pasteboard_once().await {
                Ok(()) => {}
                Err(err) if self.reconnect_target.is_some() && is_retriable_presend_error(&err) => {
                    self.reconnect_session().await?;
                    self.ensure_pasteboard_once().await?;
                }
                Err(err) => return Err(err),
            }
        }
        let pb = self
            .pasteboard
            .as_mut()
            .ok_or_else(|| BatchError::Driver("pasteboard unavailable".into()))?;
        pb.set_text(text, GENERAL_PASTEBOARD)
            .await
            .map_err(|err| BatchError::Driver(format!("pasteboard set_text failed: {err}")))
    }

    async fn sleep_ms(&mut self, ms: u64) -> Result<(), BatchError> {
        tokio::time::sleep(Duration::from_millis(ms)).await;
        Ok(())
    }

    fn has_screen_reader(&self) -> bool {
        true
    }

    async fn read_screen(
        &mut self,
        include_screenshot: bool,
    ) -> Result<ScreenSnapshot, BatchError> {
        let mut snapshot = self.read_screen_text().await?;
        if include_screenshot
            && let Some(shot) = self.screenshot_command.clone()
            && let Ok(raw) = run_screen_command(&shot.command, &shot.udid).await
        {
            snapshot.screenshot_path = parse_screenshot_output(&raw);
        }
        Ok(snapshot)
    }
}

#[cfg(test)]
#[path = "../../../ControlEngine/tests/support/hid_peer.rs"]
mod hid_peer;
#[cfg(test)]
mod input_tests;
#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn make_ipv6(payload: &[u8]) -> Vec<u8> {
        let mut pkt = vec![0u8; 40 + payload.len()];
        pkt[0] = 0x60;
        pkt[4..6].copy_from_slice(&(payload.len() as u16).to_be_bytes());
        pkt[6] = 17;
        pkt[7] = 64;
        pkt[8..24].copy_from_slice(&Ipv6Addr::new(0xfd12, 0, 0, 0, 0, 0, 0, 2).octets());
        pkt[24..40].copy_from_slice(&Ipv6Addr::new(0xfd12, 0, 0, 0, 0, 0, 0, 1).octets());
        pkt[40..].copy_from_slice(payload);
        pkt
    }

    #[test]
    fn parses_valid_and_rejects_invalid_proxy_tunnel_info() {
        let valid = r#"{"client_address":"fd12:3456:789a::2","server_address":"fd12:3456:789a::1","mtu":16000,"server_rsd_port":58783,"footprint":12000000,"peak_footprint":14000000}"#;
        let info = parse_proxy_tunnel_info(valid).unwrap();
        assert_eq!(
            info.client_address,
            "fd12:3456:789a::2".parse::<Ipv6Addr>().unwrap()
        );
        assert_eq!(
            info.server_address,
            "fd12:3456:789a::1".parse::<Ipv6Addr>().unwrap()
        );
        assert_eq!(info.mtu, 16000);
        assert_eq!(info.server_rsd_port, 58783);
        assert_eq!(info.footprint, 12_000_000);
        assert_eq!(info.peak_footprint, 14_000_000);

        let unauth = parse_proxy_tunnel_info(r#"{"error":"unauthorized"}"#).unwrap_err();
        assert!(unauth.to_string().contains("unauthorized"));

        let unavailable = parse_proxy_tunnel_info(r#"{"error":"inner_unavailable"}"#).unwrap_err();
        assert!(unavailable.to_string().contains(INNER_UNAVAILABLE_GUIDANCE));

        assert!(parse_proxy_tunnel_info(r#"{"client_address":"::1","server_address":"fd12::1","mtu":16000,"server_rsd_port":1234}"#).is_err());
        assert!(parse_proxy_tunnel_info(r#"{"client_address":"fd12::1","server_address":"fd12::1","mtu":16000,"server_rsd_port":1234}"#).is_err());
        assert!(parse_proxy_tunnel_info(r#"{"client_address":"fd12::2","server_address":"fd12::1","mtu":500,"server_rsd_port":1234}"#).is_err());
        assert!(parse_proxy_tunnel_info(r#"{"client_address":"fd12::2","server_address":"fd12::1","mtu":16000,"server_rsd_port":0}"#).is_err());
    }

    #[tokio::test]
    async fn proxy_packet_stream_frames_and_unframes_across_fragments() {
        let (client_io, mut server_io) = tokio::io::duplex(4096);
        let pkt_a = make_ipv6(b"first-ipv6-packet");
        let pkt_b = make_ipv6(b"second-ipv6-packet-longer");
        let pkt_reply = make_ipv6(b"reply-from-inner-cdtunnel");

        let server_task = tokio::spawn({
            let pkt_a = pkt_a.clone();
            let pkt_b = pkt_b.clone();
            let pkt_reply = pkt_reply.clone();
            async move {
                let mut reader = BufReader::new(&mut server_io);
                let mut line = String::new();
                reader.read_line(&mut line).await.unwrap();
                let cmd: serde_json::Value = serde_json::from_str(&line).unwrap();
                assert_eq!(cmd["op"], "attach");
                assert_eq!(cmd["token"], "test-tok");

                let header = "{\"client_address\":\"fd12::2\",\"server_address\":\"fd12::1\",\"mtu\":16000,\"server_rsd_port\":54321,\"footprint\":100,\"peak_footprint\":200}\n";
                let mut wire_reply = Vec::new();
                wire_reply.extend_from_slice(header.as_bytes());
                wire_reply.extend_from_slice(&(pkt_reply.len() as u32).to_be_bytes());
                wire_reply.extend_from_slice(&pkt_reply);
                server_io.write_all(&wire_reply).await.unwrap();
                server_io.flush().await.unwrap();

                for expected in [&pkt_a, &pkt_b] {
                    let mut len_buf = [0u8; 4];
                    server_io.read_exact(&mut len_buf).await.unwrap();
                    let len = u32::from_be_bytes(len_buf) as usize;
                    let mut body = vec![0u8; len];
                    server_io.read_exact(&mut body).await.unwrap();
                    assert_eq!(&body, expected);
                }
            }
        });

        let (info, mut stream) = attach_proxy_stream(client_io, "test-tok").await.unwrap();
        assert_eq!(info.server_rsd_port, 54321);
        assert_eq!(info.mtu, 16000);

        let mut received = vec![0u8; pkt_reply.len()];
        stream.read_exact(&mut received).await.unwrap();
        assert_eq!(received, pkt_reply);

        let mut combined = Vec::new();
        combined.extend_from_slice(&pkt_a);
        combined.extend_from_slice(&pkt_b);
        stream.write_all(&combined[..17]).await.unwrap();
        stream.write_all(&combined[17..]).await.unwrap();
        stream.flush().await.unwrap();

        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn proxy_packet_stream_rejects_invalid_frame_length() {
        let (client_io, mut server_io) = tokio::io::duplex(1024);
        tokio::spawn(async move {
            let mut reader = BufReader::new(&mut server_io);
            let mut line = String::new();
            let _ = reader.read_line(&mut line).await;
            let _ = server_io
                .write_all(b"{\"client_address\":\"fd12::2\",\"server_address\":\"fd12::1\",\"mtu\":16000,\"server_rsd_port\":54321}\n")
                .await;
            let _ = server_io.write_all(&10u32.to_be_bytes()).await;
            let _ = server_io.flush().await;
        });

        let (_, mut stream) = attach_proxy_stream(client_io, "tok").await.unwrap();
        let mut buf = [0u8; 64];
        let err = stream.read(&mut buf).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn proxy_rsd_host_uuid_matches_control_engine_helper() {
        let info = ProxyTunnelInfo {
            client_address: "fd12::2".parse().unwrap(),
            server_address: "fd12::1".parse().unwrap(),
            mtu: 16000,
            server_rsd_port: 54321,
            footprint: 0,
            peak_footprint: 0,
        };
        let expected = mobile_desk_control::proxy::shared_tunnel_host_uuid(
            info.client_address,
            info.server_address,
        );
        assert_eq!(LiveDeviceSession::proxy_rsd_host_uuid(&info), expected);
        assert_eq!(expected.get_version_num(), 5);
    }
}
