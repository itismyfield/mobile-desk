use crate::{Cancel, Deadline, Status, control::now, pairing};
use futures::{StreamExt, stream};
use idevice::remote_pairing::RpPairingSocket;
use std::{
    collections::{BTreeSet, VecDeque},
    io,
    net::{Ipv4Addr, SocketAddr},
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf},
    net::{TcpSocket, TcpStream},
};

pub const DEVICE: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
pub const SOURCE: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 2);
const LOCAL: Ipv4Addr = Ipv4Addr::LOCALHOST;
pub const DEFAULT_SERVICE: u16 = 49152;
pub const MAX_CANDIDATES: usize = 16;

pub fn port_allowed(port: u16) -> bool {
    port >= DEFAULT_SERVICE && port != 62078
}
pub fn source_for(target: Ipv4Addr) -> Option<Ipv4Addr> {
    match target {
        DEVICE => Some(SOURCE),
        LOCAL if !cfg!(target_vendor = "apple") || cfg!(test) => Some(LOCAL),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Pair {
    pub client: u16,
    pub service: u16,
}
impl Pair {
    pub fn valid(self) -> bool {
        self.client != self.service && port_allowed(self.client) && port_allowed(self.service)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    Source,
    Denied,
    Refused,
    Timeout,
    Resources,
    Transport,
    Identify,
    Cancelled,
    Challenge,
}

impl From<io::Error> for Failure {
    fn from(err: io::Error) -> Self {
        match err.raw_os_error() {
            Some(libc::EMFILE | libc::ENFILE | libc::ENOBUFS | libc::ENOMEM) => Self::Resources,
            _ => match err.kind() {
                io::ErrorKind::TimedOut => Self::Timeout,
                io::ErrorKind::ConnectionRefused => Self::Refused,
                _ => Self::Transport,
            },
        }
    }
}

type Outcome<T> = std::result::Result<T, Failure>;

async fn bounded<T>(
    deadline: Deadline,
    stop: &Cancel,
    work: impl Future<Output = Outcome<T>>,
) -> Outcome<T> {
    deadline
        .run(stop, async { Ok(work.await) })
        .await
        .map_err(|err| {
            if err == Status::Cancelled {
                Failure::Cancelled
            } else {
                Failure::Timeout
            }
        })?
}

pub struct Bound {
    socket: TcpSocket,
    local: SocketAddr,
    remote: SocketAddr,
}

impl Bound {
    pub fn prepare(target: Ipv4Addr, service: u16) -> Outcome<Self> {
        let source = source_for(target).ok_or(Failure::Source)?;
        if !port_allowed(service) {
            return Err(Failure::Denied);
        }
        let socket = TcpSocket::new_v4()?;
        socket
            .bind((source, 0).into())
            .map_err(|_| Failure::Source)?;
        let local = socket.local_addr().map_err(|_| Failure::Source)?;
        let remote = (target, service).into();
        check_pair(local, remote)?;
        Ok(Self {
            socket,
            local,
            remote,
        })
    }
    pub fn ports(&self) -> Pair {
        Pair {
            client: self.local.port(),
            service: self.remote.port(),
        }
    }

    async fn dial(self, deadline: Deadline, stop: &Cancel) -> Outcome<TcpStream> {
        bounded(deadline, stop, async {
            if self.socket.local_addr().ok() != Some(self.local) {
                return Err(Failure::Source);
            }
            let stream = TcpSocket::connect(self.socket, self.remote).await?;
            if let Some(e) = stream.take_error()? {
                return Err(e.into());
            }
            check_connected(
                self.local,
                self.remote,
                stream.local_addr(),
                stream.peer_addr(),
            )?;
            Ok(stream)
        })
        .await
    }
}

fn check_connected(
    bound: SocketAddr,
    target: SocketAddr,
    local: io::Result<SocketAddr>,
    peer: io::Result<SocketAddr>,
) -> Outcome<()> {
    if local.ok() != Some(bound) || peer.ok() != Some(target) {
        return Err(Failure::Source);
    }
    check_pair(bound, target)?;
    Ok(())
}

pub(crate) fn check_pair(local: SocketAddr, remote: SocketAddr) -> Outcome<Pair> {
    let (SocketAddr::V4(local), SocketAddr::V4(remote)) = (local, remote) else {
        return Err(Failure::Source);
    };
    let pair = Pair {
        client: local.port(),
        service: remote.port(),
    };
    if source_for(*remote.ip()) != Some(*local.ip()) || !pair.valid() {
        return Err(Failure::Source);
    }
    Ok(pair)
}

pub async fn open<L>(
    target: Ipv4Addr,
    service: u16,
    deadline: Deadline,
    stop: &Cancel,
    permit: impl FnOnce(Pair) -> Outcome<L>,
) -> Outcome<(TcpStream, L)> {
    let deadline = deadline.cap(3000);
    bounded(deadline, stop, async {
        let bound = Bound::prepare(target, service)?;
        let lease = permit(bound.ports())?;
        Ok((bound.dial(deadline, stop).await?, lease))
    })
    .await
}

async fn echo(
    stream: &mut (impl AsyncRead + AsyncWrite + Unpin),
    challenge: [u8; 8],
) -> Outcome<()> {
    let mut buf = [0; 8];
    stream.read_exact(&mut buf).await?;
    if buf != challenge {
        return Err(Failure::Challenge);
    }
    stream.write_all(&buf).await?;
    Ok(())
}

pub async fn check_path<L>(
    target: Ipv4Addr,
    deadline: Deadline,
    stop: &Cancel,
    permit: impl FnOnce(Pair) -> Outcome<L>,
) -> Outcome<()> {
    let deadline = deadline.cap(1000);
    bounded(deadline, stop, async {
        let source = source_for(target).ok_or(Failure::Source)?;
        let listen = TcpSocket::new_v4()?;
        listen
            .bind((source, 0).into())
            .map_err(|_| Failure::Source)?;
        let local = listen.local_addr().map_err(|_| Failure::Source)?;
        if local.ip() != source || !port_allowed(local.port()) {
            return Err(Failure::Source);
        }
        let listener = listen.listen(1)?;
        let client = Bound::prepare(target, local.port())?;
        let expected = SocketAddr::from((target, client.ports().client));
        let _lease = permit(client.ports())?;
        let mut sender = client.dial(deadline, stop).await?;
        let (mut receiver, addr) = listener.accept().await?;
        if expected != addr || receiver.local_addr()? != local {
            return Err(Failure::Source);
        }
        let mut challenge = [0; 8];
        getrandom::fill(&mut challenge).map_err(|_| Failure::Challenge)?;
        sender.write_all(&challenge).await?;
        echo(&mut receiver, challenge).await?;
        let mut answer = [0; 8];
        sender.read_exact(&mut answer).await?;
        if answer != challenge {
            return Err(Failure::Challenge);
        }
        Ok(())
    })
    .await
}

#[derive(Default, Debug)]
pub struct Discovery {
    pub selected: Option<u16>,
    pub attempts: usize,
    pub refused: usize,
    pub no_response: usize,
    pub invalid: usize,
    pub resources: usize,
    pub peak: usize,
    pub elapsed_ns: u64,
    pub stopped: Option<Failure>,
    pub ambiguous: bool,
}

pub async fn discover<L>(
    target: Ipv4Addr,
    ports: &[u16],
    deadline: Deadline,
    stop: Arc<Cancel>,
    permit: impl Fn(Pair) -> Outcome<L>,
) -> Discovery {
    let start = now();
    let deadline = deadline.cap(30000);
    let unique: BTreeSet<_> = ports.iter().copied().filter(|&p| port_allowed(p)).collect();
    let mut stats = Discovery::default();
    let active = std::cell::Cell::new(0usize);
    let peak = std::cell::Cell::new(0usize);
    let attempted = std::cell::Cell::new(0usize);
    let mut candidates = stream::iter(unique)
        .map(|port| {
            let (active, peak, attempted, permit, stop) =
                (&active, &peak, &attempted, &permit, stop.clone());
            async move {
                let tcp = deadline.cap(1000);
                if stop.cancelled() {
                    return Err(Failure::Cancelled);
                }
                if now() >= deadline.0 {
                    return Err(Failure::Timeout);
                }
                let socket = Bound::prepare(target, port)?;
                let _lease = permit(socket.ports())?;
                active.set(active.get() + 1);
                peak.set(peak.get().max(active.get()));
                attempted.set(attempted.get() + 1);
                let stream = socket.dial(tcp, &stop).await?;
                let identify_deadline = deadline.cap(3000);
                let stream = CheckedStream::new(stream, stop.clone(), identify_deadline)
                    .map_err(|_| Failure::Source)?;
                bounded(identify_deadline, &stop, async {
                    pairing::identify(RpPairingSocket::new(stream.pairing()))
                        .await
                        .map_err(|_| Failure::Identify)
                })
                .await?;
                Ok(port)
            }
        })
        .buffer_unordered(MAX_CANDIDATES);
    let work = async {
        while let Some(result) = candidates.next().await {
            match result {
                Ok(port) => {
                    if stats.selected.replace(port).is_some() {
                        stats.ambiguous = true;
                        stats.selected = None;
                        break;
                    }
                }
                Err(Failure::Refused) => stats.refused += 1,
                Err(Failure::Timeout) => stats.no_response += 1,
                Err(Failure::Identify) => stats.invalid += 1,
                Err(f) => {
                    if f == Failure::Resources {
                        stats.resources += 1
                    }
                    return Err(f);
                }
            }
            active.set(active.get().saturating_sub(1));
        }
        Ok(())
    };
    stats.stopped = bounded(deadline, &stop, work).await.err();
    stats.attempts = attempted.get();
    stats.peak = peak.get();
    if stats.stopped.is_some() {
        stats.selected = None
    }
    stats.elapsed_ns = now().saturating_sub(start);
    stats
}

#[derive(Default)]
pub struct PortWindow {
    primary: Option<u16>,
    clients: BTreeSet<u16>,
    replies: BTreeSet<u16>,
    follow: VecDeque<(u16, BTreeSet<u16>)>,
    discovery: Option<Deadline>,
    candidates: BTreeSet<Pair>,
}

impl PortWindow {
    pub fn start_discovery(&mut self, grant: Deadline) {
        self.discovery.get_or_insert(grant.cap(40000));
    }
    pub fn end_discovery(&mut self) {
        self.discovery = None;
        self.candidates.clear()
    }
    pub fn candidate(&mut self, pair: Pair) -> bool {
        if self.discovery.is_none_or(|d| now() >= d.0) {
            self.end_discovery();
            return false;
        }
        pair.valid()
            && (self.candidates.contains(&pair)
                || self.candidates.len() < MAX_CANDIDATES && self.candidates.insert(pair))
    }
    pub fn retire(&mut self, pair: Pair) {
        self.candidates.remove(&pair);
    }
    pub fn primary(&mut self, pair: Pair) -> bool {
        if !pair.valid() {
            return false;
        }
        if self.primary != Some(pair.service) {
            *self = Self {
                primary: Some(pair.service),
                ..Self::default()
            };
        }
        self.end_discovery();
        self.clients.contains(&pair.client)
            || self.clients.len() < 32 && self.clients.insert(pair.client)
    }
    pub fn response(&mut self, primary: Pair, ack: bool, rst: bool, payload_len: usize) {
        if ack
            && !rst
            && payload_len > 0
            && self.primary == Some(primary.service)
            && self.clients.contains(&primary.client)
        {
            self.replies.insert(primary.client);
        }
    }
    pub fn follow_up(&mut self, pair: Pair, authenticated: Pair) -> bool {
        if !pair.valid()
            || self.primary != Some(authenticated.service)
            || pair.service == authenticated.service
            || !self.replies.contains(&authenticated.client)
        {
            return false;
        }
        if let Some((_, set)) = self.follow.iter_mut().find(|(p, _)| *p == pair.service) {
            return set.contains(&pair.client) || set.len() < 6 && set.insert(pair.client);
        }
        if self.follow.len() == 3 {
            self.follow.pop_front();
        }
        self.follow
            .push_back((pair.service, BTreeSet::from([pair.client])));
        true
    }
}

#[derive(Default)]
struct Framing {
    header: [u8; 11],
    used: usize,
    remaining: usize,
}

impl Framing {
    fn accept(&mut self, mut bytes: &[u8]) -> io::Result<()> {
        while !bytes.is_empty() {
            if self.remaining > 0 {
                let n = self.remaining.min(bytes.len());
                bytes = &bytes[n..];
                self.remaining -= n;
            } else {
                let n = bytes.len().min(11 - self.used);
                self.header[self.used..self.used + n].copy_from_slice(&bytes[..n]);
                self.used += n;
                bytes = &bytes[n..];
                if self.used == 11 {
                    self.remaining =
                        usize::from(u16::from_be_bytes([self.header[9], self.header[10]]));
                    if &self.header[..9] != b"RPPairing" || self.remaining == 0 {
                        return Err(io::ErrorKind::InvalidData.into());
                    }
                    self.used = 0;
                }
            }
        }
        Ok(())
    }
}

pub(crate) struct CheckedStream {
    frames: Option<Framing>,
    inner: TcpStream,
    local: SocketAddr,
    peer: SocketAddr,
    stop: Arc<Cancel>,
    deadline: Deadline,
}
impl std::fmt::Debug for CheckedStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("CheckedStream")
    }
}
impl CheckedStream {
    pub(crate) fn new(inner: TcpStream, stop: Arc<Cancel>, deadline: Deadline) -> io::Result<Self> {
        Ok(Self {
            frames: None,
            local: inner.local_addr()?,
            peer: inner.peer_addr()?,
            inner,
            stop,
            deadline,
        })
    }
    pub(crate) fn pairing(mut self) -> Self {
        self.frames = Some(Framing::default());
        self
    }
    fn valid(&self) -> io::Result<()> {
        if self.deadline.check(&self.stop).is_err()
            || self.inner.local_addr()? != self.local
            || self.inner.peer_addr()? != self.peer
        {
            return Err(io::ErrorKind::ConnectionAborted.into());
        }
        Ok(())
    }
}
impl AsyncRead for CheckedStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        self.valid()?;
        let start = buf.filled().len();
        let read = Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(read, Poll::Ready(Ok(())))
            && let Some(frame) = self.frames.as_mut()
            && let Err(e) = frame.accept(&buf.filled()[start..])
        {
            buf.set_filled(start);
            return Poll::Ready(Err(e));
        }
        read
    }
}
impl AsyncWrite for CheckedStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.valid()?;
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.valid()?;
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests;
