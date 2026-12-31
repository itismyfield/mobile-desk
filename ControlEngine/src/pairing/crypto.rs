use crate::{
    Result, Secret,
    Status::{Mismatch, Rejected, Unverified},
};
use chacha20poly1305::{ChaCha20Poly1305, KeyInit, aead::Aead};
use ed25519_dalek::{Signature, VerifyingKey};
use hkdf::Hkdf;
use sha2::Sha512;
use std::collections::BTreeMap;
use zeroize::{ZeroizeOnDrop, Zeroizing};

#[derive(ZeroizeOnDrop)]
pub(super) struct Identity {
    pub id: Vec<u8>,
    pub key: [u8; 32],
}

pub(super) struct Fields(BTreeMap<u8, Secret>);

impl Fields {
    pub fn parse(mut bytes: &[u8]) -> Result<Self> {
        let mut all = BTreeMap::<u8, Secret>::new();
        let mut last = None;
        while !bytes.is_empty() {
            let [kind, len, rest @ ..] = bytes else {
                return Err(Unverified);
            };
            let (value, tail) = rest.split_at_checked(*len as usize).ok_or(Unverified)?;
            if Some(*kind) != last && all.contains_key(kind) {
                return Err(Unverified);
            }
            all.entry(*kind).or_default().extend_from_slice(value);
            bytes = tail;
            last = Some(*kind);
        }
        Ok(Self(all))
    }

    pub fn value(&self, kind: u8) -> Result<&[u8]> {
        self.0
            .get(&kind)
            .filter(|v| !v.is_empty())
            .map(|v| v.as_slice())
            .ok_or(Unverified)
    }

    pub fn key(&self) -> Result<[u8; 32]> {
        self.value(3)?.try_into().map_err(|_| Unverified)
    }

    pub fn packet(bytes: &[u8], state: u8) -> Result<Self> {
        let fields = Self::parse(bytes)?;
        if fields.0.contains_key(&7) {
            return Err(if matches!(state, 2 | 4) && fields.value(7)?.len() == 1 {
                Rejected
            } else {
                Unverified
            });
        }
        if fields.value(6)? != [state] {
            return Err(Unverified);
        }
        match state {
            1 | 2 => {
                fields.key()?;
            }
            _ => {}
        }
        if matches!(state, 2 | 3 | 5 | 6) && fields.value(5)?.len() <= 16 {
            return Err(Unverified);
        }
        Ok(fields)
    }

    fn identity(&self, expected: &[u8]) -> Result<&[u8]> {
        if self.0.contains_key(&7) || expected.is_empty() {
            return Err(Unverified);
        }
        let id = self.value(1)?;
        if id != expected {
            return Err(Mismatch);
        }
        Ok(id)
    }

    fn signature(&self, key: &[u8; 32], msg: &[u8]) -> Result<()> {
        let signature = Signature::from_slice(self.value(10)?).map_err(|_| Unverified)?;
        VerifyingKey::from_bytes(key)
            .map_err(|_| Mismatch)?
            .verify_strict(msg, &signature)
            .map_err(|_| Mismatch)
    }
}

pub(super) fn derive(
    secret: &[u8],
    salt: Option<&[u8]>,
    info: &[u8],
) -> Result<Zeroizing<[u8; 32]>> {
    if secret.is_empty() || secret.iter().all(|v| *v == 0) {
        return Err(Unverified);
    }
    let mut key = Zeroizing::new([0; 32]);
    Hkdf::<Sha512>::new(salt, secret)
        .expand(info, &mut *key)
        .map_err(|_| Unverified)?;
    Ok(key)
}

pub(super) fn cipher(secret: &[u8], salt: Option<&[u8]>, info: &[u8]) -> Result<ChaCha20Poly1305> {
    let key = derive(secret, salt, info)?;
    Ok(ChaCha20Poly1305::new((&*key).into()))
}

fn decrypt(
    data: &[u8],
    secret: &[u8],
    salt: &[u8],
    info: &[u8],
    nonce: &[u8; 12],
) -> Result<Fields> {
    let plain = Secret::new(
        cipher(secret, Some(salt), info)?
            .decrypt(nonce.into(), data)
            .map_err(|_| Unverified)?,
    );
    Fields::parse(&plain)
}

pub(super) fn verify_m2(m1: &[u8], m2: &[u8], secret: &[u8], peer: &Identity) -> Result<()> {
    if secret.len() != 32 {
        return Err(Unverified);
    }
    let client = Fields::packet(m1, 1)?.key()?;
    let server = Fields::packet(m2, 2)?;
    let proof = decrypt(
        server.value(5)?,
        secret,
        b"Pair-Verify-Encrypt-Salt",
        b"Pair-Verify-Encrypt-Info",
        b"\0\0\0\0PV-Msg02",
    )?;
    let id = proof.identity(&peer.id)?;
    let signed = Secret::new([server.key()?.as_slice(), id, &client].concat());
    proof.signature(&peer.key, &signed)
}

pub(super) fn verify_m5(m5: &[u8], secret: &[u8], account: &[u8]) -> Result<Identity> {
    let packet = Fields::packet(m5, 5)?;
    let proof = decrypt(
        packet.value(5)?,
        secret,
        b"Pair-Setup-Encrypt-Salt",
        b"Pair-Setup-Encrypt-Info",
        b"\0\0\0\0PS-Msg05",
    )?;
    let key = proof.key()?;
    let id = proof.identity(account)?;
    let material = derive(
        secret,
        Some(b"Pair-Setup-Controller-Sign-Salt"),
        b"Pair-Setup-Controller-Sign-Info",
    )?;
    let signed = Secret::new([material.as_slice(), id, &key].concat());
    proof.signature(&key, &signed)?;
    Ok(Identity {
        key,
        id: id.to_vec(),
    })
}

pub(super) fn negative_checks(m1: &[u8], m2: &[u8], secret: &[u8], peer: &Identity) -> Result<()> {
    let mut changed = Identity {
        id: peer.id.clone(),
        key: peer.key,
    };
    changed.key[0] ^= 1;
    if verify_m2(m1, m2, secret, &changed).is_ok() {
        return Err(Unverified);
    }
    changed.key = peer.key;
    changed.id[0] ^= 1;
    if verify_m2(m1, m2, secret, &changed).is_ok() {
        return Err(Unverified);
    }
    let flip = |bytes: &[u8], kind: u8| -> Result<Secret> {
        let mut copy = Secret::new(bytes.to_vec());
        let mut index = 0;
        while index + 2 <= copy.len() {
            let tag = copy[index];
            let size = copy[index + 1] as usize;
            if tag == kind && size > 0 {
                *copy.get_mut(index + 2).ok_or(Unverified)? ^= 1;
                return Ok(copy);
            }
            index += size + 2;
        }
        Err(Unverified)
    };
    if verify_m2(&flip(m1, 3)?, m2, secret, peer).is_ok()
        || verify_m2(m1, &flip(m2, 5)?, secret, peer).is_ok()
    {
        return Err(Unverified);
    }
    Ok(())
}
