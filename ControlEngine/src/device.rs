use crate::{
    Cancel, Deadline, Delivery, Result, Secret, Stage,
    Status::*,
    input::{self, Driver, Event, Execution, HID_READY_WAIT, Panel, Run, Step},
    proxy::ProxyTunnelInfo,
    route::CheckedStream,
    screen_text,
    typing::{self, Stopped, Typist},
};
use idevice::{
    ReadWrite, RsdService,
    core_device::{
        AppListEntry, AppServiceClient, CoreDeviceError, CoreDeviceServiceClient,
        GENERAL_PASTEBOARD, PasteboardServiceClient, ProcessToken, hid::*,
    },
    dvt::{notifications::NotificationsClient, remote_server::RemoteServerClient},
    provider::RsdProvider,
    remote_pairing::tls_psk::tls_psk_handshake,
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use plist::Value;
use serde::Deserialize;
use serde_json::json;
use std::{
    io,
    net::Ipv6Addr,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::time::{Instant, sleep, sleep_until, timeout};
use uuid::Uuid;

type Wire = Box<dyn ReadWrite>;
pub(crate) const INFO: &str = "com.apple.coredevice.deviceinfo";
const APPS: &str = "com.apple.coredevice.appservice";
pub(crate) const HID: &str = "com.apple.coredevice.hid.universalhidservice";
const PASTEBOARD: &str = "com.apple.coredevice.pasteboardservice";
const DVT: &str = "com.apple.instruments.dtservicehub";
const GET_DISPLAY: &str = "com.apple.coredevice.feature.getdisplayinfo";
const LAUNCH: &str = "com.apple.coredevice.feature.launchapplication";
const FRONT_APP_LIMIT: Duration = Duration::from_millis(300);
const PRESS_READ_LIMIT: Duration = Duration::from_secs(1);
const SCREEN_OPEN_LIMIT: Duration = Duration::from_secs(1);
const SCREEN_ATTEMPTS: u8 = 3;

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Purpose {
    IdentityProof,
    Control,
    Observe,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Query {
    Display,
    InstalledApps,
    Processes,
    AppState,
    FrontApp,
}

#[derive(Deserialize)]
pub(crate) struct Tunnel {
    #[serde(rename = "clientParameters")]
    client: Client,
    #[serde(rename = "serverAddress")]
    server: Ipv6Addr,
    #[serde(rename = "serverRSDPort")]
    port: u16,
}
#[derive(Deserialize)]
struct Client {
    address: Ipv6Addr,
    mtu: u16,
}

impl From<ProxyTunnelInfo> for Tunnel {
    fn from(info: ProxyTunnelInfo) -> Self {
        Self {
            client: Client {
                address: info.client_address,
                mtu: info.mtu,
            },
            server: info.server_address,
            port: info.server_rsd_port,
        }
    }
}

pub(crate) fn tunnel_parameters_valid(
    client: Ipv6Addr,
    server: Ipv6Addr,
    mtu: u16,
    port: u16,
) -> bool {
    port != 0
        && (1280..=16000).contains(&mtu)
        && client != server
        && [client, server].iter().all(|ip| {
            !(ip.is_unspecified() || ip.is_multicast() || ip.is_loopback())
                && ip.to_ipv4().is_none()
        })
}

fn tunnel_info(frame: &[u8]) -> Result<Tunnel> {
    let data = frame.strip_prefix(b"CDTunnel").ok_or(Protocol)?;
    let [a, b, body @ ..] = data else {
        return Err(Protocol);
    };
    if body.len() != u16::from_be_bytes([*a, *b]) as usize {
        return Err(Protocol);
    }
    let info: Tunnel = serde_json::from_slice(body).map_err(|_| Protocol)?;
    if !tunnel_parameters_valid(info.client.address, info.server, info.client.mtu, info.port) {
        return Err(Protocol);
    }
    Ok(info)
}

pub(crate) struct Session {
    pub purpose: Purpose,
    pub binding: (Uuid, Uuid),
    pub deadline: Deadline,
    pub revoked: Arc<Cancel>,
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    rsd_port: u16,
    host_uuid: Uuid,
    touch: Option<PreparedTouch>,
    keyboard: Option<PreparedKeyboard>,
    screen_text: Option<screen_text::Session<Wire>>,
    screen_failures: u8,
    #[cfg(test)]
    test: Option<tests::TestDevice>,
}

impl Drop for Session {
    fn drop(&mut self) {
        self.revoked.cancel()
    }
}

fn idevice_error_tag(err: &idevice::IdeviceError) -> String {
    match err {
        idevice::IdeviceError::Socket(io_err) => format!("io:{:?}", io_err.kind()),
        other => format!("{other:?}")
            .split(['(', '{', ' '])
            .next()
            .unwrap_or("other")
            .to_owned(),
    }
}

impl Session {
    pub async fn establish(
        stream: CheckedStream,
        key: Secret,
        purpose: Purpose,
        binding: (Uuid, Uuid),
        deadline: Deadline,
        revoked: Arc<Cancel>,
        progress: (&mut Stage, &mut Option<String>),
    ) -> Result<Self> {
        *progress.0 = Stage::Tunnel;
        let mut tls = tls_psk_handshake(stream, &key).await?;
        drop(key);
        let request = br#"{"type":"clientHandshakeRequest","mtu":16000}"#;
        let mut frame = b"CDTunnel".to_vec();
        frame.extend((request.len() as u16).to_be_bytes());
        frame.extend(request);
        tls.write_app_data(&frame).await?;
        let info = tunnel_info(&tls.read_app_data().await?)?;
        Self::open(tls, info, purpose, binding, deadline, revoked, progress).await
    }

    pub async fn open(
        wire: impl ReadWrite + 'static,
        info: Tunnel,
        purpose: Purpose,
        binding: (Uuid, Uuid),
        deadline: Deadline,
        revoked: Arc<Cancel>,
        progress: (&mut Stage, &mut Option<String>),
    ) -> Result<Self> {
        let mut tcp = Adapter::new(
            Box::new(wire),
            info.client.address.into(),
            info.server.into(),
        );
        tcp.set_mss(usize::from(info.client.mtu).min(8192) - 60);
        let mut adapter = tcp.to_async_handle();
        let (stage, error_detail) = progress;
        *stage = Stage::ServiceDiscovery;
        let host_uuid = crate::proxy::shared_tunnel_host_uuid(info.client.address, info.server);
        let socket = adapter
            .connect_to_service_port(info.port)
            .await
            .map_err(|err| {
                *error_detail = Some(format!("rsd_conn:{}", idevice_error_tag(&err)));
                crate::Status::from(err)
            })?;
        let rsd = RsdHandshake::new_with_uuid(socket, host_uuid)
            .await
            .map_err(|err| {
                *error_detail = Some(format!("rsd_hs:{}", idevice_error_tag(&err)));
                crate::Status::from(err)
            })?;
        if rsd.protocol_version == 0 || rsd.uuid.is_empty() || rsd.services.is_empty() {
            *error_detail = Some("rsd_empty".into());
            return Err(Protocol);
        }
        Ok(Self {
            purpose,
            binding,
            deadline,
            revoked,
            adapter,
            rsd,
            rsd_port: info.port,
            host_uuid,
            touch: None,
            keyboard: None,
            screen_text: None,
            screen_failures: 0,
            #[cfg(test)]
            test: None,
        })
    }

    pub(crate) async fn ensure_ddi(
        &mut self,
        ddi_path: Option<&std::path::Path>,
        limit: Deadline,
        stop: &Cancel,
        error_detail: &mut Option<String>,
    ) -> Result<()> {
        let device = crate::ddi::LiveDdiBackend {
            provider: &mut self.adapter,
            rsd: &mut self.rsd,
            rsd_port: self.rsd_port,
            host_uuid: self.host_uuid,
        };
        let source = ddi_path.map(crate::ddi::ImageSource::Cache);
        crate::ddi::ensure_image(device, &crate::ddi::AppleTss, source, limit, stop)
            .await
            .map_err(|err| {
                *error_detail = Some(err.detail().to_owned());
                err.status()
            })
    }

    fn port(&self, name: &str) -> Result<u16> {
        self.rsd
            .services
            .get(name)
            .map(|service| service.port)
            .ok_or(Unsupported)
    }

    async fn socket(&mut self, name: &str) -> Result<Wire> {
        self.deadline.check(&self.revoked)?;
        #[cfg(test)]
        if let Some(wire) = self.test.as_ref().and_then(|test| test.socket(name)) {
            return Ok(wire);
        }
        let port = self.port(name)?;
        Ok(self.adapter.connect_to_service_port(port).await?)
    }

    pub fn capabilities(&self) -> Result<Secret> {
        let available = [
            ("display", INFO),
            ("installed_apps", APPS),
            ("processes", APPS),
            ("app_state", DVT),
        ];
        let names = available
            .iter()
            .filter_map(|(label, name)| self.port(name).ok().map(|_| *label))
            .collect::<Vec<_>>();
        if names.is_empty() && self.purpose == Purpose::Control {
            return Err(Unsupported);
        }
        encode(&json!(names))
    }

    async fn display_detailed(
        &mut self,
        error_detail: Option<&mut Option<String>>,
    ) -> Result<DisplayInfo> {
        #[cfg(test)]
        if let Some(test) = &self.test {
            return test.display();
        }
        let wire = match self.socket(INFO).await {
            Ok(wire) => wire,
            Err(err) => {
                if let Some(detail) = error_detail {
                    *detail = Some(format!("disp_sock:{err:?}"));
                }
                return Err(err);
            }
        };
        let mut service = match CoreDeviceServiceClient::new(wire).await {
            Ok(service) => service,
            Err(err) => {
                if let Some(detail) = error_detail {
                    *detail = Some(format!("disp_cli:{}", idevice_error_tag(&err)));
                }
                return Err(crate::Status::from(err));
            }
        };
        let result = match service
            .invoke_with_plist(GET_DISPLAY, plist::Dictionary::new())
            .await
        {
            Ok(result) => result,
            Err(err) => {
                if let Some(detail) = error_detail {
                    *detail = Some(format!("disp_inv:{}", idevice_error_tag(&err)));
                }
                return Err(crate::Status::from(err));
            }
        };
        display(&result).inspect_err(|err| {
            if let Some(detail) = error_detail {
                *detail = Some(format!("disp_parse:{err:?}"));
            }
        })
    }

    async fn display(&mut self) -> Result<DisplayInfo> {
        self.display_detailed(None).await
    }
    async fn apps(&mut self) -> Result<Vec<AppListEntry>> {
        let mut client = AppServiceClient::new(self.socket(APPS).await?).await?;
        Ok(client.list_apps(true, true, true, true, true).await?)
    }

    async fn processes(&mut self) -> Result<Vec<ProcessToken>> {
        let mut client = AppServiceClient::new(self.socket(APPS).await?).await?;
        Ok(client.list_processes().await?)
    }

    async fn front_app(&mut self) -> Option<i64> {
        self.ask_screen(FRONT_APP_LIMIT, async |session| session.front_app().await)
            .await
    }

    async fn read_screen(&mut self) -> Option<screen_text::Screen> {
        self.ask_screen(screen_text::READ_TIMEOUT, async |session| {
            session.read(screen_text::READ_TIMEOUT).await
        })
        .await
    }

    async fn ask_screen<T>(
        &mut self,
        limit: Duration,
        ask: impl AsyncFnOnce(&mut screen_text::Session<Wire>) -> Result<T>,
    ) -> Option<T> {
        if self.screen_failures >= SCREEN_ATTEMPTS {
            return None;
        }
        let limit = match self.screen_text {
            Some(_) => limit,
            None => limit.max(SCREEN_OPEN_LIMIT),
        };
        let answer = timeout(limit, async {
            let mut session = match self.screen_text.take() {
                Some(session) => session,
                None => {
                    let wire = self.socket(screen_text::SERVICE).await?;
                    screen_text::Session::open(wire).await?
                }
            };
            let answer = ask(&mut session).await?;
            self.screen_text = Some(session);
            Result::Ok(answer)
        })
        .await;
        match answer {
            Ok(Ok(answer)) => {
                self.screen_failures = 0;
                Some(answer)
            }
            _ => {
                self.screen_failures += 1;
                None
            }
        }
    }

    pub async fn close_screen_text(&mut self) {
        if let Some(session) = self.screen_text.take() {
            let _ = timeout(FRONT_APP_LIMIT, session.close()).await;
        }
    }

    pub async fn observe(&mut self, query: Query) -> Result<Secret> {
        let result = match query {
            Query::Display => {
                let info = self.display().await?;
                json!({"display_id":info.display_id,"panel":info.panel})
            }
            Query::InstalledApps => {
                let list = self.apps().await?;
                json!(list.iter().map(|app|json!({"bundle_id":app.bundle_identifier,"path":app.path,"name":app.name,"hidden":app.is_hidden,"app_clip":app.is_app_clip,"internal":app.is_internal})).collect::<Vec<_>>())
            }
            Query::Processes => {
                let list = self.processes().await?;
                json!(list.iter().map(|process|json!({"pid":process.pid,"executable":process.executable_url.as_ref().map(|p|&p.relative)})).collect::<Vec<_>>())
            }
            Query::FrontApp => json!({"pid": self.front_app().await}),
            Query::AppState => {
                let mut dvt = RemoteServerClient::new(self.socket(DVT).await?);
                let mut sub = NotificationsClient::new(&mut dvt).await?;
                sub.start_notifications().await?;
                loop {
                    let n = sub.get_notification().await?;
                    let kind = n.notification_type.to_ascii_lowercase();
                    if kind.contains("memory") {
                        continue;
                    }
                    if !kind.contains("application")
                        || n.pid == 0
                        || n.state_description.is_empty()
                        || n.mach_absolute_time <= 0
                    {
                        return Err(Unsupported);
                    }
                    break json!({"pid":n.pid,"state_description":n.state_description,"mach_absolute_time":n.mach_absolute_time,"notification_type":n.notification_type,"foreground":null});
                }
            }
        };
        encode(&result)
    }

    async fn universal_hid(&mut self) -> Result<UniversalHid> {
        #[cfg(test)]
        if let Some(hid) = self.test.as_ref().and_then(tests::TestDevice::open) {
            return hid;
        }
        let socket = self.socket(HID).await.map_err(|error| match error {
            Cancelled | Expired => error,
            _ => Unsupported,
        })?;
        let (wire, written) = TrackedWire::wrap(socket);
        let client = UniversalHidServiceClient::from_stream(wire)
            .await
            .map_err(|_| Unsupported)?;
        Ok(UniversalHid::Device {
            client: Box::new(client),
            written,
        })
    }

    async fn open_touch(
        &mut self,
        display: DisplayInfo,
        stage: &mut Stage,
    ) -> Result<PreparedTouch> {
        *stage = Stage::Service;
        let mut hid = self.universal_hid().await?;
        let surfaces = hid.list().await?;
        *stage = Stage::Input;
        let surface = touch_surface(&surfaces, display.unique_id.as_deref())?;
        Ok(PreparedTouch {
            display,
            surface,
            hid,
            ready_at: Instant::now() + HID_READY_WAIT,
            reopened: false,
        })
    }

    pub(crate) async fn prepare_touch(
        &mut self,
        stage: &mut Stage,
        error_detail: &mut Option<String>,
    ) -> Result<()> {
        *stage = Stage::ServiceDiscovery;
        let display = self.display_detailed(Some(error_detail)).await?;
        self.touch = Some(self.open_touch(display, stage).await?);
        Ok(())
    }

    async fn reopen_touch(&mut self, touch: &mut PreparedTouch) -> Result<()> {
        if touch.reopened {
            return Err(Transport);
        }
        touch.reopened = true;
        let display = self.display().await?;
        touch.update_display(display)?;
        let mut hid = self.universal_hid().await?;
        touch.verify(&hid.list().await?)?;
        touch.hid = hid;
        sleep(HID_READY_WAIT).await;
        Ok(())
    }

    async fn take_touch(
        &mut self,
        display: DisplayInfo,
        stop: &Cancel,
        deadline: Deadline,
    ) -> Result<Channel> {
        let mut touch = match self.touch.take() {
            Some(mut touch) => {
                touch.update_display(display)?;
                touch
            }
            None => self.open_touch(display, &mut Stage::Service).await?,
        };
        match touch.hid.list().await {
            Ok(surfaces) => {
                if let Err(error) = touch.verify(&surfaces) {
                    self.touch = Some(touch);
                    return Err(error);
                }
            }
            Err(Transport) => {
                deadline.check(stop)?;
                self.deadline.check(&self.revoked)?;
                self.reopen_touch(&mut touch).await?;
            }
            Err(error) => {
                self.touch = Some(touch);
                return Err(error);
            }
        }
        sleep_until(touch.ready_at).await;
        Ok(Channel::Touch(touch))
    }

    async fn prepare(&mut self, run: &Run, stop: &Cancel, deadline: Deadline) -> Result<Channel> {
        let display = self.display().await?;
        check_panel_sides(display.panel, run.panel)?;
        if run.step.touch() {
            return self.take_touch(display, stop, deadline).await;
        }
        #[cfg(test)]
        if let Some(events) = self.test.as_ref().and_then(tests::TestDevice::fake_channel) {
            return Ok(Channel::Test(events));
        }
        if let Some((name, url)) = run.step.launch() {
            let entries = self.apps().await?;
            let bundle = run
                .resolved_bundle_id
                .as_deref()
                .or_else(|| {
                    entries
                        .iter()
                        .find(|app| {
                            app.bundle_identifier == name || app.name.eq_ignore_ascii_case(name)
                        })
                        .map(|app| app.bundle_identifier.as_str())
                })
                .ok_or(Unsupported)?;
            let _ = find_launch_app(&entries, bundle)?;
            let (wire, written) = TrackedWire::wrap(self.socket(APPS).await?);
            let client = if let Some(url) = url {
                LaunchClient::Url {
                    client: CoreDeviceServiceClient::new(wire).await?,
                    bundle: bundle.to_owned(),
                    url: url.to_owned(),
                }
            } else {
                LaunchClient::App {
                    client: AppServiceClient::from_stream(wire).await?,
                    bundle: bundle.to_owned(),
                }
            };
            return Ok(Channel::App(Box::new(Launch { client, written })));
        }
        if matches!(run.step, Step::TypeText { .. }) {
            let kb = self.take_keyboard().await?;
            let pasteboard =
                PasteboardServiceClient::from_stream(self.socket(PASTEBOARD).await?).await?;
            Ok(Channel::Paste(kb, Box::new(pasteboard)))
        } else {
            Ok(Channel::Keyboard(self.take_keyboard().await?))
        }
    }

    async fn take_keyboard(&mut self) -> Result<PreparedKeyboard> {
        if let Some(kb) = self.keyboard.take() {
            return Ok(kb);
        }
        let (wire, written) = TrackedWire::wrap(self.socket(HID).await?);
        let mut hid = UniversalHidServiceClient::from_stream(wire).await?;
        let service = hid.create_main_keyboard().await.map_err(kb_error)?;
        sleep(HID_READY_WAIT).await;
        Ok(PreparedKeyboard {
            hid: Box::new(hid),
            service,
            written,
        })
    }

    pub async fn run(
        &mut self,
        run: &Run,
        stop: &Cancel,
        limit: Deadline,
        delivery: &mut Delivery,
        error_detail: &mut Option<String>,
    ) -> Result<()> {
        match &run.step {
            Step::PressNamed { names, .. } => {
                self.press_named(run, names, stop, limit, delivery, error_detail)
                    .await
            }
            Step::TypeText { text, .. } => {
                let deadline = self.deadline.min(limit);
                let mut typist = StepTypist {
                    session: self,
                    run,
                    stop,
                    deadline,
                    delivery,
                    error_detail,
                };
                let stopped = typing::type_text(&mut typist, text).await;
                match stopped {
                    Ok(()) => Ok(()),
                    Err(Stopped::BeforeSending(error) | Stopped::AfterSending(error)) => Err(error),
                    Err(Stopped::FocusLost) => Err(TextUnconfirmed),
                    Err(Stopped::Unconfirmed(_)) => {
                        *delivery = Delivery::Failed;
                        Err(TextUnconfirmed)
                    }
                }
            }
            _ => self.send(run, stop, limit, delivery, error_detail).await,
        }
    }

    async fn press_named(
        &mut self,
        run: &Run,
        names: &[String],
        stop: &Cancel,
        limit: Deadline,
        delivery: &mut Delivery,
        error_detail: &mut Option<String>,
    ) -> Result<()> {
        let deadline = self.deadline.min(limit);
        deadline.check(stop)?;
        self.deadline.check(&self.revoked)?;
        let screen = deadline
            .run(stop, async {
                self.ask_screen(PRESS_READ_LIMIT, async |session| {
                    session.read(PRESS_READ_LIMIT).await
                })
                .await
                .ok_or(NameNotUnique)
            })
            .await?;
        let center = screen.only_control(names).ok_or(NameNotUnique)?;
        let display = deadline.run(stop, self.display()).await?;
        let tap = tap_for_screen(&screen, center, display.panel, run.panel, run.step.id()?)?
            .ok_or(NameNotUnique)?;
        self.send(&tap, stop, deadline, delivery, error_detail)
            .await
    }

    async fn send(
        &mut self,
        run: &Run,
        stop: &Cancel,
        limit: Deadline,
        delivery: &mut Delivery,
        error_detail: &mut Option<String>,
    ) -> Result<()> {
        let deadline = if run.step.launch().is_some() {
            self.deadline.min(limit).cap(10_000)
        } else {
            self.deadline.min(limit)
        };
        deadline.check(stop)?;
        let channel = deadline
            .run(stop, self.prepare(run, stop, deadline))
            .await?;
        let driver = Live {
            channel,
            session: self,
            error_detail,
        };
        let mut execution = Execution {
            driver,
            stop,
            deadline,
            delivery,
        };
        let outcome = execution.run(run).await;
        match execution.driver.channel {
            Channel::Touch(mut touch) if outcome.is_ok() => {
                touch.reopened = false;
                self.touch = Some(touch);
            }
            Channel::Keyboard(mut kb) | Channel::Paste(mut kb, _) => {
                let _ = kb.hid.reset_main_keyboard(&mut kb.service).await;
                if outcome.is_ok() {
                    self.keyboard = Some(kb);
                } else {
                    let _ = kb.hid.remove_main_keyboard(&mut kb.service).await;
                }
            }
            _ => {}
        }
        outcome
    }
}

struct StepTypist<'a> {
    session: &'a mut Session,
    run: &'a Run,
    stop: &'a Cancel,
    deadline: Deadline,
    delivery: &'a mut Delivery,
    error_detail: &'a mut Option<String>,
}

impl Typist for StepTypist<'_> {
    type Element = screen_text::Element;
    type Screen = screen_text::Screen;
    type Error = crate::Status;

    async fn read_screen(&mut self) -> Result<screen_text::Screen> {
        self.deadline
            .run(self.stop, async {
                self.session.read_screen().await.ok_or(TextUnconfirmed)
            })
            .await
    }

    async fn connect_keyboard(&mut self) -> Result<bool> {
        #[cfg(test)]
        if let Some(test) = &self.session.test
            && test.fake_channel().is_some()
        {
            return Ok(false);
        }
        if self.session.keyboard.is_some() {
            return Ok(false);
        }
        let keyboard = self
            .deadline
            .run(self.stop, self.session.take_keyboard())
            .await?;
        self.session.keyboard = Some(keyboard);
        Ok(true)
    }

    async fn tap(&mut self, screen: &screen_text::Screen, center: (f64, f64)) -> Result<()> {
        let display = self.deadline.run(self.stop, self.session.display()).await?;
        let tap = tap_for_screen(
            screen,
            center,
            display.panel,
            self.run.panel,
            Uuid::new_v4(),
        )?
        .ok_or(TextUnconfirmed)?;
        self.session
            .send(
                &tap,
                self.stop,
                self.deadline,
                &mut Delivery::NotSent,
                self.error_detail,
            )
            .await
    }

    async fn paste(&mut self) -> Result<()> {
        self.session
            .send(
                self.run,
                self.stop,
                self.deadline,
                self.delivery,
                self.error_detail,
            )
            .await
    }

    async fn wait_ms(&mut self, ms: u64) -> Result<()> {
        self.deadline
            .run(self.stop, async {
                sleep(Duration::from_millis(ms)).await;
                Ok(())
            })
            .await
    }
}

fn tap_for_screen(
    screen: &screen_text::Screen,
    (x, y): (f64, f64),
    display: Panel,
    panel: Panel,
    id: Uuid,
) -> Result<Option<Run>> {
    if !fills_panel(screen, display)? {
        return Ok(None);
    }
    Ok(Some(Run {
        step: Step::Tap {
            id: id.to_string(),
            x: x / screen.width,
            y: y / screen.height,
        },
        resolved_bundle_id: None,
        panel,
    }))
}

fn fills_panel(screen: &screen_text::Screen, panel: Panel) -> Result<bool> {
    let (width, height) = panel.displayed_size()?;
    let panel_shape = f64::from(width) / f64::from(height);
    Ok((screen.width / screen.height / panel_shape - 1.).abs() < 0.01)
}

fn check_panel_sides(device: Panel, app: Panel) -> Result<()> {
    if device.sides() != app.sides() {
        return Err(Blocked);
    }
    Ok(())
}

fn find_launch_app<'a>(entries: &'a [AppListEntry], bundle: &str) -> Result<&'a AppListEntry> {
    let mut matches = entries.iter().filter(|e| e.bundle_identifier == bundle);
    let app = matches.next().ok_or(Unsupported)?;
    if matches.next().is_some() || app.path.is_empty() {
        return Err(Blocked);
    }
    Ok(app)
}

fn encode(value: &serde_json::Value) -> Result<Secret> {
    serde_json::to_vec(value)
        .map(Secret::new)
        .map_err(|_| Internal)
}

#[derive(Debug, PartialEq, Eq)]
struct DisplayInfo {
    display_id: Option<u64>,
    unique_id: Option<String>,
    panel: Panel,
}

fn dimension(value: &Value) -> Result<u16> {
    if let Some(n) = value.as_real() {
        let rounded = n.round();
        if n.is_finite() && (1.0..=f64::from(u16::MAX)).contains(&rounded) {
            return Ok(rounded as u16);
        }
        return Err(Unsupported);
    }
    value
        .as_unsigned_integer()
        .and_then(|n| u16::try_from(n).ok())
        .filter(|n| *n > 0)
        .ok_or(Unsupported)
}

fn orientation(value: &Value) -> Result<u16> {
    match value.as_string() {
        Some("rot0") => Ok(0),
        Some("rot90") => Ok(90),
        Some("rot180") => Ok(180),
        Some("rot270") => Ok(270),
        _ => match value.as_unsigned_integer() {
            Some(angle @ (0 | 90 | 180 | 270)) => Ok(angle as u16),
            _ => Err(Unsupported),
        },
    }
}

fn display(output: &Value) -> Result<DisplayInfo> {
    let screens = output
        .as_dictionary()
        .and_then(|d| d.get("displays"))
        .and_then(Value::as_array)
        .ok_or(Unsupported)?;
    let screen = screens
        .iter()
        .filter_map(Value::as_dictionary)
        .filter(|d| matches!(d.get("external"), None | Some(Value::Boolean(false))))
        .min_by_key(|d| {
            if d.get("active").and_then(Value::as_boolean) == Some(true) {
                0
            } else if d.get("primary").and_then(Value::as_boolean) == Some(true) {
                1
            } else {
                2
            }
        })
        .ok_or(Unsupported)?;
    let unique_id = screen
        .get("uniqueId")
        .map(|value| {
            value
                .as_string()
                .filter(|id| !id.trim().is_empty() && !id.chars().any(char::is_control))
                .map(str::to_owned)
                .ok_or(Unsupported)
        })
        .transpose()?;
    let size = screen
        .get("nativeSize")
        .or_else(|| screen.get("currentMode")?.as_dictionary()?.get("size"))
        .ok_or(Unsupported)?;
    let (width, height) = match size {
        Value::Array(a) if a.len() == 2 => (dimension(&a[0])?, dimension(&a[1])?),
        Value::Dictionary(d) => (
            dimension(d.get("width").ok_or(Unsupported)?)?,
            dimension(d.get("height").ok_or(Unsupported)?)?,
        ),
        _ => return Err(Unsupported),
    };
    let native = screen
        .get("nativeOrientation")
        .map(orientation)
        .transpose()?
        .unwrap_or(0);
    let current = orientation(screen.get("currentOrientation").ok_or(Unsupported)?)?;
    Ok(DisplayInfo {
        display_id: screen.get("displayId").and_then(Value::as_unsigned_integer),
        unique_id,
        panel: Panel {
            width,
            height,
            rotation: (native + current) % 360,
        },
    })
}

fn launch_url_input(bundle: &str, url: &str) -> Result<plist::Dictionary> {
    if !input::launch_url_allowed(bundle, url) {
        return Err(Invalid);
    }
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
    let mut platform_bytes = vec![];
    plist::to_writer_xml(&mut platform_bytes, &plist::Dictionary::new()).map_err(|_| Internal)?;
    options.insert(
        "platformSpecificOptions".into(),
        Value::Data(platform_bytes),
    );
    let mut payload_url = plist::Dictionary::new();
    payload_url.insert("relative".into(), Value::String(url.to_owned()));
    options.insert("payloadURL".into(), Value::Dictionary(payload_url));
    let mut bundle_spec = plist::Dictionary::new();
    bundle_spec.insert("_0".into(), Value::String(bundle.to_owned()));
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

fn launch_output_ok(value: &Value) -> bool {
    value
        .as_dictionary()
        .and_then(|d| d.get("processToken"))
        .is_some()
}

fn sanitize_error(text: &str) -> String {
    text.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .trim()
        .to_owned()
}

enum LaunchClient {
    App {
        client: AppServiceClient<Wire>,
        bundle: String,
    },
    Url {
        client: CoreDeviceServiceClient<Wire>,
        bundle: String,
        url: String,
    },
}

struct Launch {
    client: LaunchClient,
    written: Arc<AtomicBool>,
}

#[derive(Debug, PartialEq, Eq)]
struct TouchSurface {
    id: u64,
    product: Option<String>,
    usage_page: Option<u64>,
    usage: Option<u64>,
}

fn touch_surface(surfaces: &[HidSurface], unique_id: Option<&str>) -> Result<TouchSurface> {
    let Some(unique_id) = unique_id else {
        return Ok(TouchSurface {
            id: DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,
            product: None,
            usage_page: None,
            usage: None,
        });
    };
    let suffix = format!("touchscreen({unique_id})");
    let mut matches = surfaces.iter().filter(|s| {
        s.primary_usage_page == Some(13)
            && s.primary_usage == Some(4)
            && s.product
                .as_ref()
                .is_some_and(|product| product.ends_with(&suffix))
    });
    let selected = matches.next().or_else(|| {
        surfaces
            .iter()
            .find(|s| s.service_id == DIGITIZER_SURFACE_MAIN_TOUCHSCREEN)
    });
    if matches.next().is_some() || selected.is_some_and(|s| s.service_id == 0) {
        return Err(Unsupported);
    }
    Ok(TouchSurface {
        id: selected.map_or(DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, |s| s.service_id),
        product: selected.and_then(|s| s.product.clone()),
        usage_page: selected.and_then(|s| s.primary_usage_page),
        usage: selected.and_then(|s| s.primary_usage),
    })
}

struct PreparedTouch {
    display: DisplayInfo,
    surface: TouchSurface,
    hid: UniversalHid,
    ready_at: Instant,
    reopened: bool,
}

impl PreparedTouch {
    fn update_display(&mut self, current: DisplayInfo) -> Result<()> {
        if current.unique_id != self.display.unique_id
            || current.display_id != self.display.display_id
        {
            return Err(Blocked);
        }
        check_panel_sides(current.panel, self.display.panel)?;
        self.display = current;
        Ok(())
    }

    fn verify(&self, surfaces: &[HidSurface]) -> Result<()> {
        if touch_surface(surfaces, self.display.unique_id.as_deref())? != self.surface {
            return Err(Unsupported);
        }
        Ok(())
    }
}

enum UniversalHid {
    #[cfg(test)]
    Test(tests::TestDevice),
    Device {
        client: Box<UniversalHidServiceClient<Wire>>,
        written: Arc<AtomicBool>,
    },
}

fn hid_error(error: idevice::IdeviceError) -> crate::Status {
    use idevice::{IdeviceError, xpc::errors::XpcError};
    use std::io::ErrorKind::*;
    match error {
        IdeviceError::Socket(e)
            if matches!(
                e.kind(),
                BrokenPipe
                    | ConnectionReset
                    | ConnectionAborted
                    | UnexpectedEof
                    | NotConnected
                    | WriteZero
            ) =>
        {
            Transport
        }
        IdeviceError::Xpc(XpcError::HttpStreamReset | XpcError::HttpGoAway(_)) => Transport,
        _ => Protocol,
    }
}

impl UniversalHid {
    async fn list(&mut self) -> Result<Vec<HidSurface>> {
        match self {
            #[cfg(test)]
            Self::Test(test) => test.list().await,
            Self::Device { client, .. } => {
                client.list_connected_services().await.map_err(hid_error)
            }
        }
    }

    async fn report(&mut self, id: u64, x: u16, y: u16, down: bool) -> Result<Delivery> {
        match self {
            #[cfg(test)]
            Self::Test(test) => test.report(id, Event::Contact((x, y), down)),
            Self::Device { client, written } => {
                let state = if down {
                    TOUCHSCREEN_STATE_CONTACT
                } else {
                    TOUCHSCREEN_STATE_RELEASE
                };
                let report = build_touchscreen_report(state, x, y, None);
                written.store(false, Ordering::Relaxed);
                match client.send_report(id, report).await.map_err(hid_error) {
                    Ok(()) => Ok(Delivery::Submitted),
                    Err(Transport) if !written.load(Ordering::Relaxed) => Ok(Delivery::NotSent),
                    Err(error) => Err(error),
                }
            }
        }
    }
}

#[derive(Debug)]
struct TrackedWire {
    socket: Wire,
    written: Arc<AtomicBool>,
}

impl TrackedWire {
    fn wrap(socket: Wire) -> (Wire, Arc<AtomicBool>) {
        let written = Arc::default();
        let wire = Self {
            socket,
            written: Arc::clone(&written),
        };
        (Box::new(wire), written)
    }
}

impl AsyncRead for TrackedWire {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_read(cx, buf)
    }
}

impl AsyncWrite for TrackedWire {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.socket).poll_write(cx, buf);
        if matches!(result, Poll::Ready(Ok(n)) if n > 0) {
            self.written.store(true, Ordering::Relaxed);
        }
        result
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_shutdown(cx)
    }
}

struct PreparedKeyboard {
    hid: Box<UniversalHidServiceClient<Wire>>,
    service: MainKeyboardService,
    written: Arc<AtomicBool>,
}

fn kb_error(error: MainKeyboardError) -> crate::Status {
    match error {
        MainKeyboardError::Transport => Transport,
        MainKeyboardError::InvalidUsage => Invalid,
        _ => Protocol,
    }
}

enum Channel {
    #[cfg(test)]
    Test(std::sync::mpsc::Sender<Event>),
    App(Box<Launch>),
    Touch(PreparedTouch),
    Keyboard(PreparedKeyboard),
    Paste(PreparedKeyboard, Box<PasteboardServiceClient<Wire>>),
}

struct Live<'a> {
    channel: Channel,
    session: &'a mut Session,
    error_detail: &'a mut Option<String>,
}

impl Driver for Live<'_> {
    fn touch_panel(&self) -> Result<Panel> {
        match &self.channel {
            Channel::Touch(touch) => Ok(touch.display.panel),
            _ => Err(Unsupported),
        }
    }

    fn ready(&self) -> Result<()> {
        if self.session.revoked.cancelled() {
            return Err(Cancelled);
        }
        Ok(())
    }
    async fn reopen_touch(&mut self) -> Result<()> {
        let Channel::Touch(touch) = &mut self.channel else {
            return Err(Transport);
        };
        self.session.reopen_touch(touch).await
    }
    fn write_flag(&self) -> Option<Arc<AtomicBool>> {
        match &self.channel {
            Channel::App(app) => Some(app.written.clone()),
            Channel::Keyboard(kb) | Channel::Paste(kb, _) => Some(kb.written.clone()),
            Channel::Touch(touch) => match &touch.hid {
                UniversalHid::Device { written, .. } => Some(written.clone()),
                #[cfg(test)]
                UniversalHid::Test(_) => None,
            },
            #[cfg(test)]
            Channel::Test(_) => None,
        }
    }
    async fn set_pasteboard(&mut self, text: &str) -> Result<()> {
        self.ready()?;
        match &mut self.channel {
            Channel::Paste(_, pasteboard) => pasteboard
                .set_text(text, GENERAL_PASTEBOARD)
                .await
                .map_err(hid_error),
            #[cfg(test)]
            Channel::Test(_) => Ok(()),
            _ => Err(Unsupported),
        }
    }
    async fn send(&mut self, event: Event) -> Result<Delivery> {
        self.ready()?;
        match (&mut self.channel, event) {
            #[cfg(test)]
            (Channel::Test(events), event) => {
                events.send(event).map_err(|_| Transport)?;
                if event == Event::Launch {
                    return Ok(Delivery::Accepted);
                }
            }
            (Channel::Keyboard(kb) | Channel::Paste(kb, _), Event::Key(code, down)) => {
                let usage = KeyboardUsage::new(u16::from(code)).map_err(|_| Invalid)?;
                let res = if down {
                    kb.hid.main_keyboard_key_down(&mut kb.service, usage).await
                } else {
                    kb.hid.main_keyboard_key_up(&mut kb.service, usage).await
                };
                if let Err(error) = res {
                    *self.error_detail = Some(sanitize_error(&error.to_string()));
                    return Err(kb_error(error));
                }
            }
            (Channel::Touch(touch), Event::Contact((x, y), down)) => {
                return touch.hid.report(touch.surface.id, x, y, down).await;
            }
            (Channel::App(app), Event::Launch) => {
                let outcome = match &mut app.client {
                    LaunchClient::App { client, bundle } => client
                        .launch_application(bundle.as_str(), &[], false, false, None, None, None)
                        .await
                        .map(|_| true),
                    LaunchClient::Url {
                        client,
                        bundle,
                        url,
                    } => {
                        let input = launch_url_input(bundle, url)?;
                        client
                            .invoke_with_plist(LAUNCH, input)
                            .await
                            .map(|res| launch_output_ok(&res))
                    }
                };
                return match outcome {
                    Ok(true) => Ok(Delivery::Accepted),
                    Ok(false) => Err(Protocol),
                    Err(idevice::IdeviceError::CoreDevice(CoreDeviceError::DeviceError(msg))) => {
                        *self.error_detail = Some(sanitize_error(&msg));
                        Ok(Delivery::Failed)
                    }
                    Err(error) => {
                        *self.error_detail = Some(sanitize_error(&error.to_string()));
                        Err(hid_error(error))
                    }
                };
            }
            _ => return Err(Unsupported),
        }
        Ok(Delivery::Submitted)
    }
}

#[cfg(test)]
#[path = "../tests/support/hid_peer.rs"]
mod hid_peer;
#[cfg(test)]
pub(crate) mod tests;
