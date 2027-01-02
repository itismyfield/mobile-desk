use crate::{Secret, Status, device::tunnel_parameters_valid};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fmt, io,
    net::Ipv6Addr,
    pin::Pin,
    task::{Context, Poll, ready},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf},
    time::{Instant, Interval, MissedTickBehavior, interval_at},
};
use uuid::Uuid;

const MIN_PACKET: usize = 40;
const MAX_PACKET: usize = 65575;
const MAX_HEADER: u64 = 8192;
const MAX_QUEUED: usize = 262_144;
pub const HEARTBEAT: Duration = Duration::from_secs(10);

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

pub fn shared_tunnel_host_uuid(client_address: Ipv6Addr, server_address: Ipv6Addr) -> Uuid {
    let mut hasher = Sha256::new();
    hasher.update(b"mobile-desk:shared-tunnel-host:v1:");
    hasher.update(client_address.octets());
    hasher.update(server_address.octets());
    let digest = hasher.finalize();
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes)
}

impl ProxyTunnelInfo {
    pub fn rsd_host_uuid(&self) -> Uuid {
        shared_tunnel_host_uuid(self.client_address, self.server_address)
    }
}

#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnClaim {
    pub turn: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub agent: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub task: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub call: bool,
}

impl fmt::Debug for TurnClaim {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("TurnClaim(redacted)")
    }
}

#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnHolder {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub agent: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub task: String,
    #[serde(default)]
    pub since: i64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub call: bool,
}

impl fmt::Debug for TurnHolder {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("TurnHolder(redacted)")
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct Refusal {
    pub error: String,
    pub owner: Option<String>,
    pub holder: Option<TurnHolder>,
    #[serde(default)]
    pub ahead: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AttachError {
    Token,
    Transport(io::ErrorKind),
    Header,
    Rejected(Box<Refusal>),
}

impl From<io::Error> for AttachError {
    fn from(error: io::Error) -> Self {
        Self::Transport(error.kind())
    }
}

impl AttachError {
    pub fn status(&self) -> Status {
        match self {
            Self::Token => Status::Invalid,
            Self::Transport(_) => Status::Transport,
            Self::Header => Status::Protocol,
            Self::Rejected(refusal) if refusal.error == "busy" => Status::Blocked,
            Self::Rejected(_) => Status::Transport,
        }
    }

    pub fn detail(&self) -> String {
        match self {
            Self::Token => "attach_token".into(),
            Self::Transport(_) => "attach_transport".into(),
            Self::Header => "attach_header".into(),
            Self::Rejected(refusal) => {
                let code = match refusal.error.as_str() {
                    "busy" | "unauthorized" | "inner_unavailable" | "control_paused"
                    | "turn_stopped" | "peer_not_allowed" | "bad_request" | "unknown_op" => {
                        refusal.error.as_str()
                    }
                    _ => "rejected",
                };
                match refusal.owner.as_deref() {
                    Some("app") => format!("attach_{code}:app"),
                    Some("mac") => format!("attach_{code}:mac"),
                    _ => format!("attach_{code}"),
                }
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Reply {
    Rejected(Box<Refusal>),
    Attached(ProxyTunnelInfo),
}

#[derive(Serialize)]
struct AttachRequest<'a> {
    op: &'static str,
    token: &'a str,
    #[serde(flatten)]
    claim: Option<&'a TurnClaim>,
}

fn parse_reply(line: &[u8]) -> Result<ProxyTunnelInfo, AttachError> {
    match serde_json::from_slice(line).map_err(|_| AttachError::Header)? {
        Reply::Rejected(refusal) => Err(AttachError::Rejected(refusal)),
        Reply::Attached(info)
            if tunnel_parameters_valid(
                info.client_address,
                info.server_address,
                info.mtu,
                info.server_rsd_port,
            ) =>
        {
            Ok(info)
        }
        Reply::Attached(_) => Err(AttachError::Header),
    }
}

pub async fn attach_proxy_stream<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    token: &str,
    claim: Option<&TurnClaim>,
) -> Result<(ProxyTunnelInfo, ProxyPacketStream<BufReader<S>>), AttachError> {
    if token.is_empty() || token.chars().any(char::is_control) {
        return Err(AttachError::Token);
    }
    let op = "attach";
    let request = AttachRequest { op, token, claim };
    let mut request = Secret::new(serde_json::to_vec(&request).map_err(|_| AttachError::Token)?);
    request.push(b'\n');
    let mut stream = BufReader::new(stream);
    stream.write_all(&request).await?;
    stream.flush().await?;
    let mut line = Vec::new();
    (&mut stream)
        .take(MAX_HEADER)
        .read_until(b'\n', &mut line)
        .await?;
    if line.last() != Some(&b'\n') {
        return Err(if (line.len() as u64) < MAX_HEADER {
            AttachError::Transport(io::ErrorKind::UnexpectedEof)
        } else {
            AttachError::Header
        });
    }
    Ok((parse_reply(&line)?, ProxyPacketStream::new(stream)))
}

pub struct ProxyPacketStream<S> {
    inner: S,
    heartbeat: Interval,
    wire_in: Vec<u8>,
    packet: Vec<u8>,
    packet_read: usize,
    pending: Vec<u8>,
    wire_out: Vec<u8>,
    wire_sent: usize,
}

impl<S> fmt::Debug for ProxyPacketStream<S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ProxyPacketStream")
    }
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn packet_length(header: &[u8]) -> io::Result<usize> {
    if header[0] >> 4 != 6 {
        return Err(invalid("not an IPv6 packet"));
    }
    Ok(MIN_PACKET + usize::from(u16::from_be_bytes([header[4], header[5]])))
}

impl<S> ProxyPacketStream<S> {
    fn new(inner: S) -> Self {
        let mut heartbeat = interval_at(Instant::now() + HEARTBEAT, HEARTBEAT);
        heartbeat.set_missed_tick_behavior(MissedTickBehavior::Delay);
        Self {
            inner,
            heartbeat,
            wire_in: Vec::new(),
            packet: Vec::new(),
            packet_read: 0,
            pending: Vec::new(),
            wire_out: Vec::new(),
            wire_sent: 0,
        }
    }

    fn unframe(&mut self) -> io::Result<bool> {
        let Some((header, body)) = self.wire_in.split_first_chunk::<4>() else {
            return Ok(false);
        };
        let length = u32::from_be_bytes(*header) as usize;
        if !(MIN_PACKET..=MAX_PACKET).contains(&length) {
            return Err(invalid("invalid proxy frame length"));
        }
        let Some(packet) = body.get(..length) else {
            return Ok(false);
        };
        if packet_length(packet)? != length {
            return Err(invalid("proxy frame does not match its packet"));
        }
        self.packet.clear();
        self.packet.extend_from_slice(packet);
        self.packet_read = 0;
        self.wire_in.drain(..4 + length);
        Ok(true)
    }

    fn frame(&mut self) -> io::Result<()> {
        while self.pending.len() >= MIN_PACKET {
            let length = packet_length(&self.pending)?;
            if self.pending.len() < length {
                break;
            }
            self.wire_out
                .extend_from_slice(&(length as u32).to_be_bytes());
            self.wire_out.extend(self.pending.drain(..length));
        }
        Ok(())
    }
}

impl<S: AsyncWrite + Unpin> ProxyPacketStream<S> {
    fn poll_drain(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        while self.wire_sent < self.wire_out.len() {
            let sent =
                ready!(Pin::new(&mut self.inner).poll_write(cx, &self.wire_out[self.wire_sent..]))?;
            if sent == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            }
            self.wire_sent += sent;
        }
        self.wire_out.clear();
        self.wire_sent = 0;
        Poll::Ready(Ok(()))
    }

    fn poll_heartbeat(&mut self, cx: &mut Context<'_>) -> io::Result<()> {
        let mut due = false;
        while self.heartbeat.poll_tick(cx).is_ready() {
            due = true;
        }
        if !due && self.wire_out.is_empty() {
            return Ok(());
        }
        let Poll::Ready(drained) = self.poll_drain(cx) else {
            return Ok(());
        };
        drained?;
        if due {
            self.wire_out.extend_from_slice(&[0; 4]);
            let Poll::Ready(sent) = self.poll_drain(cx) else {
                return Ok(());
            };
            sent?;
        }
        if let Poll::Ready(flushed) = Pin::new(&mut self.inner).poll_flush(cx) {
            flushed?;
        }
        Ok(())
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin> AsyncRead for ProxyPacketStream<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        this.poll_heartbeat(cx)?;
        while this.packet_read == this.packet.len() {
            if this.unframe()? {
                break;
            }
            let mut chunk = [0; 16384];
            let mut chunk = ReadBuf::new(&mut chunk);
            ready!(Pin::new(&mut this.inner).poll_read(cx, &mut chunk))?;
            if chunk.filled().is_empty() {
                return Poll::Ready(if this.wire_in.is_empty() {
                    Ok(())
                } else {
                    Err(io::ErrorKind::UnexpectedEof.into())
                });
            }
            this.wire_in.extend_from_slice(chunk.filled());
        }
        let rest = &this.packet[this.packet_read..];
        let count = rest.len().min(buf.remaining());
        buf.put_slice(&rest[..count]);
        this.packet_read += count;
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for ProxyPacketStream<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if this.wire_out.len() - this.wire_sent >= MAX_QUEUED {
            ready!(this.poll_drain(cx))?;
        }
        this.pending.extend_from_slice(data);
        this.frame()?;
        if let Poll::Ready(result) = this.poll_drain(cx) {
            result?;
        }
        Poll::Ready(Ok(data.len()))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.poll_drain(cx))?;
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.poll_drain(cx))?;
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests;
