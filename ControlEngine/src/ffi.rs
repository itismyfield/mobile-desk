mod socket;
use crate::{
    Cancel, Deadline, Delivery, Result, Secret, Stage,
    Status::*,
    control::now,
    device::{Purpose, Query, Session},
    input::Run,
    pairing::{self, Trust},
    proxy::attach_proxy_stream,
    registration::Material,
    route::CheckedStream,
};
use idevice::remote_pairing::RpPairingSocket;
use serde::Deserialize;
use std::{
    ffi::{CStr, c_char, c_void},
    mem::{offset_of, size_of},
    net::SocketAddr,
    os::fd::{FromRawFd, IntoRawFd, OwnedFd},
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    ptr, slice,
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};
use tokio::{net::TcpStream, runtime::Runtime, sync::oneshot};
use uuid::Uuid;
use zeroize::{Zeroize, Zeroizing};

type Id = [u8; 16];
const ZERO: Id = [0; 16];
const ABI: u32 = 1;
type OnEvent = extern "C" fn(*mut c_void, *const Event);
type OnCompletion = extern "C" fn(*mut c_void, *const Completion);
type Binding = (Uuid, Uuid);

#[repr(C)]
#[derive(Clone, Copy)]
struct Bytes {
    data: *const u8,
    length: usize,
}
impl Bytes {
    fn new(v: &[u8]) -> Self {
        Self {
            data: if v.is_empty() {
                ptr::null()
            } else {
                v.as_ptr()
            },
            length: v.len(),
        }
    }
    unsafe fn copy(self) -> Result<Secret> {
        if self.length == 0 {
            return Ok(Secret::default());
        }
        if self.length > 65535 || self.data.is_null() {
            return Err(Invalid);
        }
        // SAFETY: the ABI requires a readable caller buffer until start returns, and length is bounded.
        let data = unsafe { slice::from_raw_parts(self.data, self.length) };
        Ok(Secret::new(data.to_vec()))
    }
}
#[repr(C)]
struct Request {
    abi_version: u32,
    struct_size: u32,
    kind: u32,
    socket_fd: i32,
    operation_id: Id,
    connection_generation: Id,
    grant_id: Id,
    step_id: Id,
    screen_revision: u64,
    remaining_ns: u64,
    trust_record: Bytes,
    input: Bytes,
}
#[repr(C)]
struct Event {
    kind: u32,
    service_port: u16,
    reserved: u16,
    operation_id: Id,
    authentication_generation: Id,
    payload: Bytes,
}
#[repr(C)]
struct Completion {
    status: i32,
    delivery: i32,
    stage: u32,
    accepted_count: u32,
    operation_id: Id,
    step_id: Id,
    result: Bytes,
}
#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(
        size_of::<Request>() == 128 && size_of::<Event>() == 56 && size_of::<Completion>() == 64
    );
    assert!(
        offset_of!(Request, operation_id) == 16
            && offset_of!(Request, screen_revision) == 80
            && offset_of!(Request, trust_record) == 96
            && offset_of!(Request, input) == 112
    );
    assert!(
        offset_of!(Event, authentication_generation) == 24
            && offset_of!(Event, payload) == 40
            && offset_of!(Completion, result) == 48
    );
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Host {
    name: String,
    model: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConnectInput {
    purpose: Purpose,
    #[serde(default)]
    ddi_path: Option<String>,
}
impl ConnectInput {
    fn parse(input: &[u8]) -> Result<(Purpose, Option<PathBuf>)> {
        let Self { purpose, ddi_path } = decode(input)?;
        let enabled = match purpose {
            Purpose::IdentityProof => cfg!(feature = "private-proof"),
            Purpose::Control | Purpose::Observe => cfg!(feature = "verified-device"),
        };
        if !enabled {
            return Err(Unsupported);
        }
        if ddi_path
            .as_ref()
            .is_some_and(|raw| raw.is_empty() || raw.chars().any(char::is_control))
        {
            return Err(Invalid);
        }
        Ok((purpose, ddi_path.map(PathBuf::from)))
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Observation {
    query: Query,
}

enum Task {
    Enroll(Box<Material>),
    Identify,
    Connect(Box<Trust>, Purpose, Option<PathBuf>),
    Attach(Zeroizing<String>, Purpose, Option<PathBuf>),
    Observe(Query),
    Run(Run),
    Close,
}

struct Operation {
    stop: Arc<Cancel>,
    follow: Mutex<Option<Pending>>,
}
struct Pending {
    generation: Id,
    remote: SocketAddr,
    deadline: Deadline,
    tx: oneshot::Sender<OwnedFd>,
}

struct Work {
    task: Task,
    binding: Binding,
    deadline: Deadline,
    started: u64,
    operation_id: Id,
    step_id: Id,
    peer: Option<SocketAddr>,
    on_event: Option<OnEvent>,
    on_completion: OnCompletion,
    context: usize,
}

fn decode<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> Result<T> {
    serde_json::from_slice(bytes).map_err(|_| Invalid)
}

impl Work {
    unsafe fn parse(
        req: &Request,
        event: Option<OnEvent>,
        completion: OnCompletion,
        context: usize,
        start: u64,
    ) -> Result<Self> {
        if req.operation_id == ZERO || !(1..=7).contains(&req.kind) {
            return Err(Invalid);
        }
        if req.remaining_ns == 0 {
            return Err(Expired);
        }
        let takes_socket = matches!(req.kind, 1..=3 | 7);
        if (req.kind == 1 && (req.connection_generation != ZERO || req.grant_id != ZERO))
            || (req.kind != 1 && (req.connection_generation == ZERO || req.grant_id == ZERO))
            || (req.kind == 5) != (req.step_id != ZERO)
            || matches!(req.kind, 3 | 7) != (req.trust_record.length > 0)
            || matches!(req.kind, 2 | 6) != (req.input.length == 0)
            || (takes_socket && req.socket_fd < 0)
            || (!takes_socket && req.socket_fd != -1)
        {
            return Err(Invalid);
        }
        // SAFETY: both request buffers are borrowed only for synchronous validation and copying.
        let (input, record) = unsafe { (req.input.copy()?, req.trust_record.copy()?) };
        let mut deadline = Deadline(start.saturating_add(req.remaining_ns));
        let task = match req.kind {
            1 => {
                let host: Host = decode(&input)?;
                if host.name.trim().is_empty() || host.model.trim().is_empty() {
                    return Err(Invalid);
                }
                if !cfg!(any(feature = "private-proof", feature = "verified-device")) {
                    return Err(Unsupported);
                }
                socket::inspect(req.socket_fd, true)?;
                let material =
                    Material::consume(Uuid::from_bytes(req.operation_id), &host.name, &host.model)?;
                deadline = deadline.min(material.deadline);
                Task::Enroll(Box::new(material))
            }
            2 => Task::Identify,
            3 => {
                let (purpose, ddi_path) = ConnectInput::parse(&input)?;
                if purpose != Purpose::IdentityProof && event.is_none() {
                    return Err(Invalid);
                }
                Task::Connect(Box::new(Trust::parse(&record)?), purpose, ddi_path)
            }
            4 => Task::Observe(decode::<Observation>(&input)?.query),
            5 => Task::Run(Run::parse(&input, Uuid::from_bytes(req.step_id))?),
            6 => Task::Close,
            7 => {
                let (purpose, ddi_path) = ConnectInput::parse(&input)?;
                if purpose == Purpose::IdentityProof {
                    return Err(Invalid);
                }
                let token = std::str::from_utf8(&record).map_err(|_| Invalid)?;
                Task::Attach(Zeroizing::new(token.to_owned()), purpose, ddi_path)
            }
            _ => return Err(Invalid),
        };
        let peer = if matches!(req.kind, 2 | 3 | 7) {
            Some(socket::inspect(req.socket_fd, false)?)
        } else {
            None
        };
        Ok(Self {
            task,
            binding: (
                Uuid::from_bytes(req.connection_generation),
                Uuid::from_bytes(req.grant_id),
            ),
            deadline,
            started: start,
            operation_id: req.operation_id,
            step_id: req.step_id,
            peer,
            on_event: event,
            on_completion: completion,
            context,
        })
    }

    fn lifetime(&self, purpose: Purpose) -> Deadline {
        if purpose == Purpose::Control {
            Deadline(u64::MAX)
        } else {
            self.deadline
        }
    }
}

struct Active {
    binding: Binding,
    deadline: Deadline,
    revoked: Arc<Cancel>,
    session: Option<Session>,
    operation_stop: Option<Arc<Cancel>>,
}
static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

async fn close_session(binding: Binding, limit: Deadline, stop: &Cancel) -> Result<()> {
    let mut active = ACTIVE
        .lock()
        .map_err(|_| Internal)?
        .take_if(|active| active.binding == binding)
        .ok_or(Blocked)?;
    if let Some(session) = &mut active.session {
        session.close_screen_text().await;
    }
    let revoked = active.retire();
    limit
        .run(stop, async {
            revoked.wait().await;
            Ok(())
        })
        .await
}

impl Active {
    fn retire(self) -> Arc<Cancel> {
        if self.revoked.cancelled() {
            return self.revoked;
        }
        if let Some(operation) = self.operation_stop {
            operation.cancel();
        } else {
            self.revoked.cancel();
        }
        self.revoked
    }
}

fn retire(binding: Binding, expected: &Arc<Cancel>) -> Result<()> {
    let active = ACTIVE
        .lock()
        .map_err(|_| Internal)?
        .take_if(|a| a.binding == binding && Arc::ptr_eq(expected, &a.revoked))
        .ok_or(Blocked)?;
    active.retire();
    Ok(())
}

enum Access {
    Observe,
    Input,
}

struct Reservation {
    binding: Binding,
    revoked: Arc<Cancel>,
    session: Option<Session>,
    keep: bool,
}
impl Drop for Reservation {
    fn drop(&mut self) {
        if !self.keep {
            self.revoked.cancel();
            let _ = retire(self.binding, &self.revoked);
        }
    }
}
impl Reservation {
    fn acquire(binding: Binding, deadline: Deadline, stop: Arc<Cancel>) -> Result<Self> {
        let mut slot = ACTIVE.lock().map_err(|_| Internal)?;
        if slot
            .as_ref()
            .is_some_and(|active| active.deadline.0 > now())
        {
            return Err(Blocked);
        }
        if let Some(expired) = slot.take() {
            expired.retire();
        }
        let revoked = Arc::new(Cancel::default());
        *slot = Some(Active {
            binding,
            deadline,
            revoked: revoked.clone(),
            session: None,
            operation_stop: Some(stop),
        });
        if deadline.0 != u64::MAX {
            let token = revoked.clone();
            tokio::spawn(async move {
                tokio::select! {
                    _=token.wait()=>{},
                    _=deadline.elapsed()=>{let _=retire(binding,&token);}
                }
            });
        }
        Ok(Self {
            binding,
            revoked,
            session: None,
            keep: false,
        })
    }

    fn take(binding: Binding, access: Access, stop: Arc<Cancel>) -> Result<Self> {
        let mut slot = ACTIVE.lock().map_err(|_| Internal)?;
        let active = slot
            .as_mut()
            .filter(|a| a.binding == binding)
            .ok_or(Blocked)?;
        active.deadline.check(&active.revoked)?;
        if matches!(access, Access::Input)
            && active.session.as_ref().ok_or(Blocked)?.purpose != Purpose::Control
        {
            return Err(Unsupported);
        }
        let session = active.session.take().ok_or(Blocked)?;
        active.operation_stop = Some(stop);
        Ok(Self {
            binding,
            revoked: active.revoked.clone(),
            session: Some(session),
            keep: false,
        })
    }

    fn store(&mut self) -> Result<()> {
        let session = self.session.as_ref().ok_or(Internal)?;
        let mut slot = ACTIVE.lock().map_err(|_| Internal)?;
        let active = slot
            .as_mut()
            .filter(|a| a.binding == session.binding && Arc::ptr_eq(&a.revoked, &self.revoked))
            .ok_or(Blocked)?;
        active.deadline.check(&active.revoked)?;
        active.operation_stop = None;
        active.session = self.session.take();
        self.keep = true;
        Ok(())
    }

    async fn prepare_session(
        &mut self,
        session: Session,
        ddi_path: Option<&Path>,
        limit: Deadline,
        stop: &Cancel,
        stage: &mut Stage,
        error_detail: &mut Option<String>,
    ) -> Result<Secret> {
        *stage = Stage::ServiceDiscovery;
        let session = self.session.insert(session);
        if session.purpose == Purpose::Control {
            limit
                .run(
                    &self.revoked,
                    Box::pin(session.ensure_ddi(ddi_path, limit, stop, error_detail)),
                )
                .await?;
        }
        let capabilities = session.capabilities()?;
        if session.purpose == Purpose::Control {
            let touch_limit = limit.cap(10_000);
            touch_limit
                .run(
                    &self.revoked,
                    Box::pin(session.prepare_touch(stage, error_detail)),
                )
                .await?;
        }
        Ok(capabilities)
    }

    fn finish(mut self, keep: bool) -> Result<()> {
        if keep {
            self.store()?;
        }
        Ok(())
    }
}

struct Running<'a> {
    op: &'a Operation,
    work: &'a Work,
    stage: Stage,
    delivery: Delivery,
    limit: Deadline,
    restore: Option<Reservation>,
    error_detail: Option<String>,
}

fn stream(fd: OwnedFd, stop: Arc<Cancel>, deadline: Deadline) -> Result<CheckedStream> {
    let tcp = std::net::TcpStream::from(fd);
    tcp.set_nonblocking(true).map_err(|_| Transport)?;
    CheckedStream::new(
        TcpStream::from_std(tcp).map_err(|_| Transport)?,
        stop,
        deadline,
    )
    .map_err(|_| Transport)
}

impl Running<'_> {
    fn follow_event(&self, port: u16, generation: Id) -> Result<()> {
        self.limit.check(&self.op.stop)?;
        let event = Event {
            kind: 2,
            service_port: port,
            reserved: 0,
            operation_id: self.work.operation_id,
            authentication_generation: generation,
            payload: Bytes::new(&[]),
        };
        (self.work.on_event.ok_or(Invalid)?)(self.work.context as *mut c_void, &event);
        Ok(())
    }

    async fn follow(&self, port: u16) -> Result<OwnedFd> {
        let mut remote = self.work.peer.ok_or(Transport)?;
        remote.set_port(port);
        let generation = *Uuid::new_v4().as_bytes();
        let (tx, rx) = oneshot::channel();
        let deadline = self.limit.cap(3000);
        *self.op.follow.lock().map_err(|_| Internal)? = Some(Pending {
            generation,
            remote,
            deadline,
            tx,
        });
        self.follow_event(port, generation)?;
        deadline
            .run(&self.op.stop, async { rx.await.map_err(|_| Transport) })
            .await
    }

    async fn execute(&mut self, task: Task, fd: Option<OwnedFd>) -> Result<Secret> {
        let w = self.work;
        let stop = &self.op.stop;
        let limit = self.limit;
        let primary = |fd: Option<OwnedFd>| {
            stream(fd.ok_or(Invalid)?, stop.clone(), limit).map(CheckedStream::pairing)
        };
        match task {
            Task::Enroll(host) => {
                self.stage = Stage::Peer;
                let socket = RpPairingSocket::new_device(primary(fd)?);
                return pairing::enroll(socket, *host).await;
            }
            Task::Identify => {
                self.stage = Stage::Identify;
                pairing::identify(RpPairingSocket::new(primary(fd)?)).await?;
            }
            Task::Connect(trust, purpose, ddi_path) => {
                let proof = purpose == Purpose::IdentityProof;
                let lifetime = w.lifetime(purpose);
                let reservation = Reservation::acquire(w.binding, lifetime, stop.clone())?;
                let revoked = reservation.revoked.clone();
                let connect_limit = limit.cap(10_000);
                let received = async {
                    let socket = RpPairingSocket::new(primary(fd)?);
                    let verified =
                        pairing::authenticate(socket, *trust, proof, &mut self.stage).await?;
                    if proof {
                        return Ok(None);
                    }
                    self.stage = Stage::Follow;
                    let (port, key) = verified
                        .create_tcp_listener(w.peer.ok_or(Transport)?.port())
                        .await?;
                    let follow = self.follow(port).await?;
                    let tunnel = stream(follow, reservation.revoked.clone(), lifetime)?;
                    let session = Session::establish(
                        tunnel,
                        key,
                        purpose,
                        w.binding,
                        lifetime,
                        reservation.revoked.clone(),
                        (&mut self.stage, &mut self.error_detail),
                    )
                    .await?;
                    Ok(Some(session))
                };
                if let Some(session) = connect_limit.run(&revoked, Box::pin(received)).await? {
                    return self
                        .restore
                        .insert(reservation)
                        .prepare_session(
                            session,
                            ddi_path.as_deref(),
                            limit,
                            stop,
                            &mut self.stage,
                            &mut self.error_detail,
                        )
                        .await;
                }
            }
            Task::Attach(token, purpose, ddi_path) => {
                self.stage = Stage::Tunnel;
                let lifetime = w.lifetime(purpose);
                let reservation = Reservation::acquire(w.binding, lifetime, stop.clone())?;
                let revoked = reservation.revoked.clone();
                let attached = async {
                    let wire = stream(fd.ok_or(Invalid)?, revoked.clone(), lifetime)?;
                    let (info, packets) =
                        attach_proxy_stream(wire, &token, None)
                            .await
                            .map_err(|error| {
                                self.error_detail = Some(error.detail());
                                error.status()
                            })?;
                    Session::open(
                        packets,
                        info.into(),
                        purpose,
                        w.binding,
                        lifetime,
                        revoked.clone(),
                        (&mut self.stage, &mut self.error_detail),
                    )
                    .await
                };
                let session = limit.cap(10_000).run(&revoked, Box::pin(attached)).await?;
                return self
                    .restore
                    .insert(reservation)
                    .prepare_session(
                        session,
                        ddi_path.as_deref(),
                        limit,
                        stop,
                        &mut self.stage,
                        &mut self.error_detail,
                    )
                    .await;
            }
            Task::Close => close_session(w.binding, limit, stop).await?,
            Task::Observe(query) => {
                self.stage = Stage::Service;
                let reservation = self.restore.insert(Reservation::take(
                    w.binding,
                    Access::Observe,
                    stop.clone(),
                )?);
                let session = reservation.session.as_mut().ok_or(Internal)?;
                return session
                    .deadline
                    .run(&reservation.revoked, Box::pin(session.observe(query)))
                    .await;
            }
            Task::Run(run) => {
                self.stage = Stage::Input;
                let reservation =
                    self.restore
                        .insert(Reservation::take(w.binding, Access::Input, stop.clone())?);
                let session = reservation.session.as_mut().ok_or(Internal)?;
                session
                    .deadline
                    .run(
                        &reservation.revoked,
                        Box::pin(session.run(
                            &run,
                            stop,
                            self.limit,
                            &mut self.delivery,
                            &mut self.error_detail,
                        )),
                    )
                    .await?;
            }
        }
        Ok(Secret::default())
    }
}

fn complete(work: Work, fd: Option<OwnedFd>, op: Arc<Operation>, runtime: &Runtime) {
    let mut work = work;
    let task = std::mem::replace(&mut work.task, Task::Close);
    let cap = |ms: u64| {
        work.deadline
            .min(Deadline(work.started.saturating_add(ms * 1_000_000)))
    };
    let limit = match &task {
        Task::Enroll(_) => cap(60000),
        Task::Identify => cap(3000),
        Task::Connect(_, _, Some(_)) | Task::Attach(_, _, Some(_)) => cap(60000),
        Task::Connect(_, _, None) | Task::Attach(_, _, None) => cap(10000),
        _ => work.deadline,
    };
    let mut running = Running {
        op: &op,
        work: &work,
        stage: Stage::None,
        delivery: Delivery::NotSent,
        limit,
        restore: None,
        error_detail: None,
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        runtime.block_on(async {
            tokio::time::sleep(Duration::from_millis(1)).await;
            if matches!(task, Task::Run(_) | Task::Close) {
                Box::pin(running.execute(task, fd)).await
            } else {
                limit
                    .run(&op.stop, Box::pin(running.execute(task, fd)))
                    .await
            }
        })
    }))
    .unwrap_or(Err(Internal));
    finish_work(running, result);
}

fn finish_work(mut running: Running<'_>, result: Result<Secret>) {
    let work = running.work;
    let op = running.op;
    if let Ok(mut pending) = op.follow.lock() {
        pending.take();
    }
    let mut status = match result.as_ref() {
        Ok(_) => Success,
        Err(e) => *e,
    };
    if op.stop.finish() {
        status = Cancelled
    } else if now() >= running.limit.0 {
        status = Expired
    }
    if let Some(reservation) = running.restore.take() {
        let keep = if work.step_id == ZERO {
            status == Success
        } else {
            running.delivery != Delivery::Uncertain
                && (running.delivery == Delivery::Failed
                    || !matches!(status, Transport | Protocol | Cancelled | Expired))
        };
        if let Err(error) =
            catch_unwind(AssertUnwindSafe(|| reservation.finish(keep))).unwrap_or(Err(Internal))
        {
            status = error;
        }
    }
    if running.delivery == Delivery::Submitted && matches!(status, Expired | Cancelled | Blocked) {
        status = Success;
    }
    let bytes = match result {
        Ok(data) if status == Success => data,
        _ => running
            .error_detail
            .map(|text| Secret::new(text.into_bytes()))
            .unwrap_or_default(),
    };
    let completion = Completion {
        status: status as i32,
        delivery: running.delivery as i32,
        stage: if status == Success {
            0
        } else {
            running.stage as u32
        },
        accepted_count: u32::from(running.delivery == Delivery::Accepted),
        operation_id: work.operation_id,
        step_id: work.step_id,
        result: Bytes::new(&bytes),
    };
    (work.on_completion)(work.context as *mut c_void, &completion);
}

fn runtime() -> Result<&'static Runtime> {
    static RUNTIME: OnceLock<std::io::Result<Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
        })
        .as_ref()
        .map_err(|_| Internal)
}

fn boundary(f: impl FnOnce() -> Result<()>) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => e as i32,
        Err(_) => Internal as i32,
    }
}

#[unsafe(no_mangle)]
extern "C" fn md_control_abi_version() -> u32 {
    ABI
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_start(
    request: *const Request,
    on_event: Option<OnEvent>,
    on_completion: Option<OnCompletion>,
    context: *mut c_void,
    out: *mut *const Operation,
) -> i32 {
    boundary(|| {
        if out.is_null() || !out.is_aligned() {
            return Err(Invalid);
        }
        // SAFETY: out is a caller-owned aligned pointer slot writable for this call.
        unsafe { out.write(ptr::null()) };
        let started = now();
        if request.is_null() || !request.is_aligned() {
            return Err(Invalid);
        }
        // SAFETY: the ABI prefix consists of two readable aligned u32 fields even for a mismatched version.
        let prefix = unsafe { request.cast::<[u32; 2]>().read() };
        if prefix != [ABI, size_of::<Request>() as u32] {
            return Err(Invalid);
        }
        // SAFETY: the validated ABI size and caller contract provide a complete, immutable request.
        let req = unsafe { &*request };
        // SAFETY: the caller keeps both buffers alive until the synchronous copies finish.
        let work = unsafe {
            Work::parse(
                req,
                on_event,
                on_completion.ok_or(Invalid)?,
                context as usize,
                started,
            )
        }?;
        let runtime = runtime()?;
        let op = Arc::new(Operation {
            stop: Arc::default(),
            follow: Mutex::new(None),
        });
        let worker = op.clone();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("md-control".into())
            .stack_size(8 * 1024 * 1024)
            .spawn(move || {
                if let Ok(fd) = rx.recv() {
                    complete(work, fd, worker, runtime)
                }
            })
            .map_err(|_| Internal)?;
        let fd = if req.socket_fd >= 0 {
            // SAFETY: the socket was checked and is transferred exclusively on successful dispatch.
            Some(unsafe { OwnedFd::from_raw_fd(req.socket_fd) })
        } else {
            None
        };
        let handle = Arc::into_raw(op);
        // SAFETY: publish one retained strong reference in the caller's out slot before dispatch.
        unsafe { out.write(handle) };
        if let Err(e) = tx.send(fd) {
            if let Some(fd) = e.0 {
                let _ = fd.into_raw_fd();
            }
            // SAFETY: dispatch failed and the unpublished reference must be reclaimed exactly once.
            unsafe {
                out.write(ptr::null());
                drop(Arc::from_raw(handle))
            };
            return Err(Internal);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_supply_socket(
    operation: *const Operation,
    generation: *const Id,
    port: u16,
    fd: i32,
) -> i32 {
    boundary(|| {
        if operation.is_null() || generation.is_null() || !operation.is_aligned() || fd < 0 {
            return Err(Invalid);
        }
        // SAFETY: both pointers are borrowed under the ABI until supply_socket returns.
        let (op, id) = unsafe { (&*operation, generation.read()) };
        let mut slot = op.follow.lock().map_err(|_| Internal)?;
        let pending = slot.as_ref().ok_or(Blocked)?;
        pending.deadline.check(&op.stop)?;
        if id != pending.generation || port != pending.remote.port() {
            return Err(Blocked);
        }
        if socket::inspect(fd, false)? != pending.remote {
            return Err(Transport);
        }
        pending.deadline.check(&op.stop)?;
        let pending = slot.take().ok_or(Blocked)?;
        // SAFETY: this valid caller-owned socket is transferred only on a successful send.
        let owned = unsafe { OwnedFd::from_raw_fd(fd) };
        if let Err(fd) = pending.tx.send(owned) {
            let _ = fd.into_raw_fd();
            return Err(Cancelled);
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_cancel(operation: *const Operation) {
    let _ = catch_unwind(|| {
        if !operation.is_null() && operation.is_aligned() {
            // SAFETY: release may not race a call on this retained operation.
            unsafe { (*operation).stop.cancel() }
        }
    });
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_release(operation: *const Operation) {
    let _ = catch_unwind(|| {
        if !operation.is_null() && operation.is_aligned() {
            // SAFETY: release is called once for the strong reference exported by start.
            unsafe { drop(Arc::from_raw(operation)) }
        }
    });
}

#[repr(C)]
#[derive(Default)]
struct OwnedBytes {
    data: *mut u8,
    length: usize,
}

impl OwnedBytes {
    fn new(bytes: Box<[u8]>) -> Self {
        Self {
            length: bytes.len(),
            data: Box::into_raw(bytes).cast(),
        }
    }
}

unsafe fn read_uuid(id: *const Id) -> Result<Uuid> {
    if id.is_null() {
        return Err(Invalid);
    }
    // SAFETY: the caller supplies a readable 16-byte UUID with byte alignment.
    let bytes = unsafe { id.read() };
    if bytes == ZERO {
        return Err(Invalid);
    }
    Ok(Uuid::from_bytes(bytes))
}

unsafe fn read_text(text: *const c_char) -> Result<String> {
    if text.is_null() {
        return Err(Invalid);
    }
    // SAFETY: non-null input strings are NUL-terminated and live until return.
    let value = unsafe { CStr::from_ptr(text) }
        .to_str()
        .map_err(|_| Invalid)?;
    if value.trim().is_empty() || value.chars().any(char::is_control) {
        return Err(Invalid);
    }
    Ok(value.to_owned())
}

fn txt_record(records: &[(String, String)]) -> Result<Box<[u8]>> {
    let size = records.iter().map(|(k, v)| k.len() + v.len() + 2).sum();
    let mut bytes = Secret::new(Vec::with_capacity(size));
    for (key, value) in records {
        let length = u8::try_from(key.len() + 1 + value.len()).map_err(|_| Invalid)?;
        bytes.push(length);
        bytes.extend_from_slice(key.as_bytes());
        bytes.push(b'=');
        bytes.extend_from_slice(value.as_bytes());
    }
    Ok(std::mem::take(&mut *bytes).into_boxed_slice())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_prepare_enrollment(
    operation_id: *const Id,
    host_name: *const c_char,
    model_name: *const c_char,
    remaining_ns: u64,
    out_instance_name: *mut OwnedBytes,
    out_txt_record: *mut OwnedBytes,
) -> i32 {
    boundary(|| {
        if out_instance_name.is_null()
            || !out_instance_name.is_aligned()
            || out_txt_record.is_null()
            || !out_txt_record.is_aligned()
            || out_instance_name == out_txt_record
        {
            return Err(Invalid);
        }
        // SAFETY: both distinct, aligned output slots are writable until return.
        unsafe {
            out_instance_name.write(OwnedBytes::default());
            out_txt_record.write(OwnedBytes::default());
        }
        if !cfg!(any(feature = "private-proof", feature = "verified-device")) {
            return Err(Unsupported);
        }
        let deadline = Deadline::after(remaining_ns);
        // SAFETY: the UUID and both strings are borrowed for this synchronous call.
        let (operation, name, model) = unsafe {
            (
                read_uuid(operation_id)?,
                read_text(host_name)?,
                read_text(model_name)?,
            )
        };
        let mut ad = crate::registration::prepare_enrollment(operation, name, model, deadline)?;
        let runtime = runtime()?;
        if now() >= ad.deadline.0 {
            return Err(Expired);
        }
        let txt = txt_record(&ad.records)?;
        ad.records.zeroize();
        let instance = Box::from(ad.instance.as_bytes());
        runtime.spawn(async move {
            ad.deadline.elapsed().await;
            drop(ad);
        });
        // SAFETY: each output transfers one boxed slice to be returned once via free_bytes.
        unsafe {
            out_instance_name.write(OwnedBytes::new(instance));
            out_txt_record.write(OwnedBytes::new(txt));
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn md_control_free_bytes(bytes: OwnedBytes) {
    if !bytes.data.is_null() {
        let slice = ptr::slice_from_raw_parts_mut(bytes.data, bytes.length);
        // SAFETY: the caller returns the original pointer and length exactly once.
        let mut owned = unsafe { Box::from_raw(slice) };
        owned.zeroize();
    }
}

#[cfg(test)]
mod tests;
