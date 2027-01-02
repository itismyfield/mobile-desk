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
    xpc::default_handshake_uuid,
};
use mobile_desk_control::ddi::{AppleTss, ImageSource, LiveDdiBackend, TssTransport, ensure_image};
use mobile_desk_control::input::{HID_READY_WAIT, Point, launch_url_allowed};
use mobile_desk_control::proxy::{AttachError, TurnClaim, attach_proxy_stream};
use mobile_desk_control::screen_text::{self, Screen};
use mobile_desk_control::{Cancel, Deadline, Status};
use plist::Value;
use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::sync::Mutex;
use tokio::time::{Instant, timeout};
use uuid::Uuid;

const DEVICE_INFO_SERVICE: &str = "com.apple.coredevice.deviceinfo";
const APP_SERVICE: &str = "com.apple.coredevice.appservice";
const UNIVERSAL_HID_SERVICE: &str = "com.apple.coredevice.hid.universalhidservice";
const PASTEBOARD_SERVICE: &str = "com.apple.coredevice.pasteboardservice";
const DVT_SERVICE: &str = "com.apple.instruments.dtservicehub";
const GET_DISPLAY_INFO: &str = "com.apple.coredevice.feature.getdisplayinfo";
const LAUNCH_APPLICATION: &str = "com.apple.coredevice.feature.launchapplication";

const PROXY_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const PROXY_ATTACH_TIMEOUT: Duration = Duration::from_secs(12);
const IMAGE_LIMIT_NS: u64 = 60_000_000_000;
const READER_PROCESS: &str = "/axauditd";
const SIGKILL: u32 = 9;
const READER_SILENCE_LIMIT: Duration = Duration::from_secs(2);
const READER_STOP_LIMIT: Duration = Duration::from_secs(1);
const FRONT_APP_LIMIT: Duration = Duration::from_secs(1);
const XCODE_IMAGE: &str = "/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore";

pub const INNER_UNAVAILABLE_GUIDANCE: &str =
    "폰에서 비행기 모드를 잠깐 켰다 꺼 주세요 (inner_unavailable)";

type Wire = Box<dyn ReadWrite>;

fn attach_failed(err: AttachError) -> BatchError {
    BatchError::Driver(match err {
        AttachError::Rejected(refusal)
            if refusal.holder.is_some() || refusal.error == "turn_stopped" =>
        {
            return BatchError::Refused(refusal);
        }
        AttachError::Token => "invalid proxy token".into(),
        AttachError::Header => "invalid proxy header".into(),
        AttachError::Transport(io::ErrorKind::UnexpectedEof) => "proxy closed before header".into(),
        AttachError::Transport(kind) => format!("proxy attach failed: {kind}"),
        AttachError::Rejected(refusal) if refusal.error == "inner_unavailable" => {
            INNER_UNAVAILABLE_GUIDANCE.into()
        }
        AttachError::Rejected(refusal) => format!("proxy error: {}", refusal.error),
    })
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
    Usbmuxd {
        udid: String,
    },
    Proxy {
        addr: String,
        token: String,
        claim: TurnClaim,
    },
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
    #[cfg(test)]
    reader_peer: Option<reader_tests::ReaderPeer>,
}

impl LiveDeviceSession {
    async fn query_display(
        provider: &mut impl RsdProvider,
        rsd: &RsdHandshake,
    ) -> Result<DisplayMetrics, BatchError> {
        let info_port = rsd
            .services
            .get(DEVICE_INFO_SERVICE)
            .map(|s| s.port)
            .ok_or_else(|| BatchError::Driver("deviceinfo service unavailable".into()))?;
        let info_socket = provider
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
        #[cfg(test)]
        if self.reader_peer.is_some() {
            return Ok(self.display.clone());
        }
        let transport = self
            .transport
            .as_mut()
            .ok_or_else(|| BatchError::Driver("device session disconnected".into()))?;
        Self::query_display(&mut transport.adapter, &transport.rsd).await
    }

    async fn open_phone<P: RsdProvider, T: TssTransport>(
        provider: &mut P,
        rsd_port: u16,
        host_uuid: Uuid,
        tss: &T,
        source: Option<ImageSource<'_>>,
    ) -> Result<(RsdHandshake, DisplayMetrics), BatchError> {
        let rsd_socket = provider
            .connect_to_service_port(rsd_port)
            .await
            .map_err(|err| BatchError::Driver(format!("RSD connect failed: {err}")))?;
        let mut rsd = RsdHandshake::new_with_uuid(rsd_socket, host_uuid)
            .await
            .map_err(|err| BatchError::Driver(format!("RSD handshake failed: {err}")))?;
        let device = LiveDdiBackend {
            provider: &mut *provider,
            rsd: &mut rsd,
            rsd_port,
            host_uuid,
        };
        let (limit, stop) = (Deadline::after(IMAGE_LIMIT_NS), Cancel::default());
        Box::pin(ensure_image(device, tss, source, limit, &stop))
            .await
            .map_err(BatchError::DeveloperImage)?;
        let display = Self::query_display(provider, &rsd).await?;
        Ok((rsd, display))
    }

    async fn from_adapter(
        mut adapter: AdapterHandle,
        rsd_port: u16,
        host_uuid: Uuid,
    ) -> Result<Self, BatchError> {
        let folder = Path::new(XCODE_IMAGE);
        let source = folder.is_dir().then_some(ImageSource::Restore(folder));
        let (rsd, display) =
            Self::open_phone(&mut adapter, rsd_port, host_uuid, &AppleTss, source).await?;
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
            #[cfg(test)]
            reader_peer: None,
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
        let mut session =
            Self::from_adapter(tcp.to_async_handle(), rsd_port, default_handshake_uuid()).await?;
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

    async fn connect_proxy_once(
        addr: &str,
        token: &str,
        claim: &TurnClaim,
    ) -> Result<Self, BatchError> {
        if addr.trim().is_empty() {
            return Err(BatchError::Driver("proxy address required".into()));
        }
        let stream = timeout(PROXY_CONNECT_TIMEOUT, TcpStream::connect(addr))
            .await
            .map_err(|_| BatchError::Driver("proxy TCP connect timed out".into()))?
            .map_err(|err| BatchError::Driver(format!("proxy TCP connect failed: {err}")))?;
        let _ = stream.set_nodelay(true);
        let mut session = Self::connect_proxy_stream(stream, token, Some(claim)).await?;
        session.reconnect_target = Some(ReconnectTarget::Proxy {
            addr: addr.to_owned(),
            token: token.to_owned(),
            claim: claim.clone(),
        });
        Ok(session)
    }

    pub async fn connect_proxy(
        addr: &str,
        token: &str,
        claim: &TurnClaim,
    ) -> Result<Self, BatchError> {
        match Self::connect_proxy_once(addr, token, claim).await {
            Ok(session) => Ok(session),
            Err(err) if is_retriable_presend_error(&err) => {
                Self::connect_proxy_once(addr, token, claim).await
            }
            Err(err) => Err(err),
        }
    }

    pub async fn connect_proxy_stream<S>(
        stream: S,
        token: &str,
        claim: Option<&TurnClaim>,
    ) -> Result<Self, BatchError>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + Sync + fmt::Debug + 'static,
    {
        let (info, packet_stream) = timeout(
            PROXY_ATTACH_TIMEOUT,
            attach_proxy_stream(stream, token, claim),
        )
        .await
        .map_err(|_| BatchError::Driver("proxy attach handshake timed out".into()))?
        .map_err(attach_failed)?;
        let mut tcp = Adapter::new(
            Box::new(packet_stream),
            info.client_address.into(),
            info.server_address.into(),
        );
        tcp.set_mss(usize::from(info.mtu).min(8192) - 60);
        Self::from_adapter(
            tcp.to_async_handle(),
            info.server_rsd_port,
            info.rsd_host_uuid(),
        )
        .await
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
            ReconnectTarget::Proxy { addr, token, claim } => {
                Self::connect_proxy_once(&addr, &token, &claim).await?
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
        #[cfg(test)]
        if let (screen_text::SERVICE | APP_SERVICE, Some(peer)) = (name, &self.reader_peer) {
            return Ok(Box::new(peer.dial(name)));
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

    async fn open_reader(&mut self) -> Result<screen_text::Session<Wire>, BatchError> {
        let wire = self.connect_service(screen_text::SERVICE).await?;
        screen_text::Session::open(wire).await.map_err(read_failed)
    }

    async fn stop_reader(&mut self) -> Result<(), BatchError> {
        let failed = |err| BatchError::Driver(format!("screen reader restart failed: {err}"));
        let wire = self.connect_service(APP_SERVICE).await?;
        let mut apps = AppServiceClient::from_stream(wire).await.map_err(failed)?;
        for process in apps.list_processes().await.map_err(failed)? {
            if process
                .executable_url
                .is_some_and(|url| url.relative.ends_with(READER_PROCESS))
            {
                apps.send_signal(process.pid, SIGKILL)
                    .await
                    .map_err(failed)?;
            }
        }
        Ok(())
    }

    async fn restart_reader(&mut self) -> Result<(), BatchError> {
        let stopped = timeout(READER_STOP_LIMIT, self.stop_reader())
            .await
            .unwrap_or_else(|_| Err(read_failed(Status::Expired)));
        match stopped {
            Err(_) if self.reconnect_target.is_some() => self.reconnect_session().await,
            stopped => stopped,
        }
    }

    async fn front_app(&mut self) -> Result<i64, BatchError> {
        let mut slot = self.screen_text.clone().lock_owned().await;
        if let Some(mut session) = slot.take()
            && let Ok(app) = session.front_app().await
        {
            *slot = Some(session);
            return Ok(app);
        }
        let mut session = self.open_reader().await?;
        let app = session.front_app().await.map_err(read_failed)?;
        *slot = Some(session);
        Ok(app)
    }

    async fn read_screen_text_once(&mut self, silence: Duration) -> Result<Screen, BatchError> {
        let mut slot = self.screen_text.clone().lock_owned().await;
        let mut session = match slot.take() {
            Some(session) => session,
            None => timeout(silence, self.open_reader())
                .await
                .unwrap_or_else(|_| Err(read_failed(Status::Expired)))?,
        };
        tokio::spawn(async move {
            let screen = session.read(silence).await.map_err(read_failed)?;
            *slot = Some(session);
            Ok(screen)
        })
        .await
        .map_err(|err| BatchError::Driver(format!("screen read stopped: {err}")))?
    }

    async fn read_screen_text(&mut self) -> Result<ScreenSnapshot, BatchError> {
        let screen = match self.read_screen_text_once(READER_SILENCE_LIMIT).await {
            Ok(screen) => screen,
            Err(_) => {
                self.restart_reader().await?;
                self.read_screen_text_once(screen_text::READ_TIMEOUT)
                    .await?
            }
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

    async fn read_front_app(&mut self) -> Result<Option<ScreenSnapshot>, BatchError> {
        let app = timeout(FRONT_APP_LIMIT, self.front_app())
            .await
            .map_err(|_| read_failed(Status::Expired))?;
        Ok(app.ok().map(|app| ScreenSnapshot {
            app: Some(app),
            ..Default::default()
        }))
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
mod image_tests;
#[cfg(test)]
mod input_tests;
#[cfg(test)]
mod reader_tests;
