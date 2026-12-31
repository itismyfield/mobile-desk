mod crypto;
use crate::{Result, Secret, Stage, Status, Status::*};
use base64::{Engine, engine::general_purpose::STANDARD};
use chacha20poly1305::aead::Aead;
use crypto::{Fields, Identity, cipher, negative_checks, verify_m2, verify_m5};
use idevice::{
    IdeviceError,
    remote_pairing::{
        PairableHost, RemotePairingClient, RpPairingFile, RpPairingSocketProvider as Provider,
    },
};
use plist::Value;
use serde::Serialize;
use std::{fmt, pin::Pin};
use zeroize::{Zeroize, Zeroizing};

type Wire<'a, T> = Pin<Box<dyn Future<Output = std::result::Result<T, IdeviceError>> + Send + 'a>>;
const HELD: &str = "proof pending verification";

fn field<'a>(v: &'a Value, path: &[&str]) -> Option<&'a Value> {
    path.iter().try_fold(v, |v, k| v.as_dictionary()?.get(k))
}

fn data<S: Provider>(v: &Value) -> Result<Secret> {
    let raw = field(v, &["event", "_0", "pairingData", "_0", "data"]).ok_or(Unverified)?;
    S::deserialize_bytes(raw.clone())
        .map(Secret::new)
        .ok_or(Unverified)
}

#[derive(Default)]
struct Exchange {
    m1: Secret,
    m2: Secret,
    m5: Secret,
    pending: Option<(Secret, usize)>,
    error: Option<Status>,
}

struct Gate<'a, S> {
    inner: &'a mut S,
    record: &'a mut Exchange,
    enroll: bool,
    received: u8,
}

impl<S> fmt::Debug for Gate<'_, S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("PairingGate")
    }
}

impl<S: Provider> Gate<'_, S> {
    fn outgoing(&mut self, v: &Value, seq: usize) -> Result<bool> {
        if self.enroll {
            if self.received < 4 {
                return Ok(false);
            }
            Fields::packet(&data::<S>(v)?, 6)?;
        } else {
            match seq {
                0 if self.received == 0 && field(v, &["request", "_0", "handshake"]).is_some() => {
                    return Ok(false);
                }
                1 if self.received == 1 && self.record.m1.is_empty() => {
                    let bytes = data::<S>(v)?;
                    Fields::packet(&bytes, 1)?;
                    self.record.m1 = bytes;
                    return Ok(false);
                }
                2 if self.received == 2 && !self.record.m2.is_empty() => {
                    Fields::packet(&data::<S>(v)?, 3)?;
                }
                _ => return Err(Unverified),
            }
        }
        if self.record.pending.is_some() {
            return Err(Unverified);
        }
        self.record.pending = Some((
            Secret::new(serde_json::to_vec(v).map_err(|_| Protocol)?),
            seq,
        ));
        Ok(true)
    }

    fn incoming(&mut self, v: &Value) -> Result<()> {
        self.received += 1;
        match (self.enroll, self.received) {
            (_, 1) => {}
            (false, 2) if !self.record.m1.is_empty() => {
                let bytes = data::<S>(v)?;
                Fields::packet(&bytes, 2)?;
                self.record.m2 = bytes;
            }
            (true, 2..=3) => {
                if Fields::parse(&data::<S>(v)?)?.value(6)? != [2 * self.received - 3] {
                    return Err(Unverified);
                }
            }
            (true, 4) => {
                let bytes = data::<S>(v)?;
                Fields::packet(&bytes, 5)?;
                self.record.m5 = bytes;
            }
            _ => return Err(Unverified),
        }
        Ok(())
    }
}

impl<S: Provider + Send> Provider for Gate<'_, S> {
    fn serialize_bytes(b: &[u8]) -> Value {
        S::serialize_bytes(b)
    }
    fn deserialize_bytes(v: Value) -> Option<Vec<u8>> {
        S::deserialize_bytes(v)
    }
    fn send_plain(&mut self, value: impl Serialize, seq: usize) -> Wire<'_, ()> {
        match plist::to_value(&value)
            .map_err(|_| Protocol)
            .and_then(|v| self.outgoing(&v, seq))
        {
            Ok(false) => self.inner.send_plain(value, seq),
            Ok(true) if self.enroll => Box::pin(async { Ok(()) }),
            Ok(true) => Box::pin(async { Err(IdeviceError::InternalError(HELD.into())) }),
            Err(err) => {
                self.record.error = Some(err);
                Box::pin(async { Err(IdeviceError::UnexpectedResponse("invalid proof".into())) })
            }
        }
    }
    fn send_encrypted(&mut self, _: Vec<u8>, _: usize) -> Wire<'_, ()> {
        Box::pin(async { Err(IdeviceError::UnexpectedResponse("premature RPC".into())) })
    }
    fn recv_plain(&mut self) -> Wire<'_, Value> {
        Box::pin(async move {
            let v = self.inner.recv_plain().await?;
            if let Err(err) = self.incoming(&v) {
                self.record.error = Some(err);
                return Err(IdeviceError::UnexpectedResponse("invalid proof".into()));
            }
            Ok(v)
        })
    }
}

impl Exchange {
    async fn flush_verified<S: Provider>(&mut self, socket: &mut S) -> Result<usize> {
        let (bytes, seq) = self.pending.take().ok_or(Unverified)?;
        let value: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| Protocol)?;
        socket.send_plain(value, seq).await?;
        Ok(seq + 1)
    }
}

pub(crate) struct Trust {
    file: RpPairingFile,
    peer: Identity,
}
impl Drop for Trust {
    fn drop(&mut self) {
        self.file.identifier.zeroize();
        self.file.alt_irk.zeroize();
    }
}

impl Trust {
    fn pack(&self) -> Result<Secret> {
        let file = Secret::new(self.file.to_bytes());
        let n = u16::try_from(file.len()).map_err(|_| Invalid)?;
        let mut out = Secret::new(Vec::with_capacity(35 + file.len() + self.peer.id.len()));
        out.push(1);
        out.extend(n.to_be_bytes());
        out.extend_from_slice(&file);
        out.extend(self.peer.key);
        out.extend_from_slice(&self.peer.id);
        if out.len() > 65535 {
            return Err(Invalid);
        }
        Ok(out)
    }

    pub(crate) fn parse(bytes: &[u8]) -> Result<Self> {
        let [1, hi, lo, tail @ ..] = bytes else {
            return Err(Invalid);
        };
        if bytes.len() > 65535 {
            return Err(Invalid);
        }
        let (plist, tail) = tail
            .split_at_checked(u16::from_be_bytes([*hi, *lo]) as usize)
            .ok_or(Invalid)?;
        let (key, id) = tail.split_at_checked(32).ok_or(Invalid)?;
        let key = key.try_into().map_err(|_| Invalid)?;
        let file = RpPairingFile::from_bytes(plist).map_err(|_| Invalid)?;
        if id.is_empty()
            || file.identifier.is_empty()
            || file.identifier.len() > 255
            || file.e_private_key.verifying_key() != file.e_public_key
            || file.alt_irk().is_some_and(|v| v.len() != 16)
            || ed25519_dalek::VerifyingKey::from_bytes(&key)
                .map_err(|_| Invalid)?
                .is_weak()
        {
            return Err(Invalid);
        }
        Ok(Self {
            file,
            peer: Identity {
                id: id.to_vec(),
                key,
            },
        })
    }
}

pub(crate) async fn enroll<S: Provider + Send>(
    mut socket: S,
    material: crate::registration::Material,
) -> Result<Secret> {
    let mut record = Exchange::default();
    let gate = Gate {
        inner: &mut socket,
        record: &mut record,
        enroll: true,
        received: 0,
    };
    let (info, mut file) = (material.info, material.file);
    let mut host = PairableHost::new(gate, info);
    let remote = host
        .accept(&mut file, |mut pin| {
            pin.zeroize();
            std::future::ready(())
        })
        .await
        .map_err(|e| match e {
            IdeviceError::Socket(_) => Transport,
            idevice::IdeviceError::RemotePairing(
                idevice::remote_pairing::errors::RemotePairingError::SrpAuthFailed,
            ) => Rejected,
            _ => Unverified,
        })?;
    let secret = Secret::new(host.encryption_key().to_vec());
    drop(host);
    let peer = verify_m5(&record.m5, &secret, remote.account_id.as_bytes())?;
    let result = Trust { file, peer }.pack()?;
    record.flush_verified(&mut socket).await?;
    Ok(result)
}

async fn handshake<S: Provider>(client: &mut RemotePairingClient<S>) -> Result<()> {
    let info = client.attempt_pair_verify().await?;
    let version = field(&info, &["wireProtocolVersion"])
        .and_then(Value::as_unsigned_integer)
        .ok_or(Protocol)?;
    if version < 8
        || field(&info, &["minimumSupportedWireProtocolVersion"])
            .is_some_and(|v| v.as_unsigned_integer().is_none_or(|n| n > 19))
    {
        return Err(Protocol);
    }
    Ok(())
}

pub(crate) async fn identify<S: Provider>(socket: S) -> Result<()> {
    handshake(&mut RemotePairingClient::new(socket, "Mobile Desk")).await
}

pub(crate) struct Authenticated<S> {
    socket: S,
    next: usize,
    secret: Secret,
}

pub(crate) async fn authenticate<S: Provider + Send>(
    mut socket: S,
    mut trust: Trust,
    proof_only: bool,
    stage: &mut Stage,
) -> Result<Authenticated<S>> {
    let mut record = Exchange::default();
    let gate = Gate {
        inner: &mut socket,
        record: &mut record,
        enroll: false,
        received: 0,
    };
    let mut client = RemotePairingClient::new(gate, "Mobile Desk");
    *stage = Stage::Identify;
    handshake(&mut client).await?;
    *stage = Stage::Trust;
    let outcome = client.validate_pairing(&mut trust.file).await;
    let secret = Secret::new(client.encryption_key().to_vec());
    drop(client);
    if let Some(err) = record.error {
        if err != Rejected {
            *stage = Stage::Peer
        }
        return Err(err);
    }
    match outcome {
        Err(IdeviceError::InternalError(tag)) if tag == HELD && record.pending.is_some() => {}
        Err(IdeviceError::Socket(_)) => return Err(Transport),
        _ => return Err(Unverified),
    }
    *stage = Stage::Peer;
    verify_m2(&record.m1, &record.m2, &secret, &trust.peer)?;
    if proof_only {
        negative_checks(&record.m1, &record.m2, &secret, &trust.peer)?
    }
    *stage = Stage::Trust;
    let next = record.flush_verified(&mut socket).await?;
    let reply = socket.recv_plain().await?;
    Fields::packet(&data::<S>(&reply)?, 4)?;
    Ok(Authenticated {
        socket,
        next,
        secret,
    })
}

impl<S: Provider> Authenticated<S> {
    pub(crate) async fn create_tcp_listener(mut self, primary: u16) -> Result<(u16, Secret)> {
        let key = Zeroizing::new(STANDARD.encode(&self.secret));
        let req = Zeroizing::new(format!(
            r#"{{"request":{{"_0":{{"createListener":{{"key":"{}","transportProtocolType":"tcp"}}}}}}}}"#,
            *key
        ));
        let nonce = (&[0u8; 12]).into();
        let enc = cipher(&self.secret, None, b"ClientEncrypt-main")?
            .encrypt(nonce, req.as_bytes())
            .map_err(|_| Protocol)?;
        self.socket.send_encrypted(enc, self.next).await?;
        let v = self.socket.recv_plain().await?;
        let data = field(&v, &["message", "streamEncrypted", "_0"])
            .and_then(|v| S::deserialize_bytes(v.clone()))
            .ok_or(Protocol)?;
        let plain = Secret::new(
            cipher(&self.secret, None, b"ServerEncrypt-main")?
                .decrypt(nonce, data.as_slice())
                .map_err(|_| Protocol)?,
        );
        let reply: serde_json::Value = serde_json::from_slice(&plain).map_err(|_| Protocol)?;
        let value = &reply["response"]["_1"];
        let port = value["createListener"]["port"]
            .as_u64()
            .and_then(|n| u16::try_from(n).ok())
            .ok_or(Protocol)?;
        if !crate::route::port_allowed(port)
            || port == primary
            || value.as_object().is_none_or(|v| v.len() != 1)
        {
            return Err(Protocol);
        }
        Ok((port, self.secret))
    }
}

#[cfg(test)]
pub(crate) mod tests;
