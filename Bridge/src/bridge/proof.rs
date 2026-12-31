use axum::http::{HeaderMap, header};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ring::digest::{SHA256, digest};
use ring::signature::{ECDSA_P256_SHA256_FIXED, UnparsedPublicKey};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use std::collections::HashMap;
use uuid::Uuid;

pub const MAX_CLOCK_DIFFERENCE: u64 = 60;
pub const JTI_REPLAY_TTL_SECS: i64 = 60;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ProofHeader {
    typ: String,
    alg: String,
    jwk: Jwk,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Jwk {
    kty: String,
    crv: String,
    x: String,
    y: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Claims {
    htm: String,
    htu: String,
    iat: i64,
    jti: Uuid,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Proof {
    pub key_thumbprint: String,
    pub jti: Uuid,
    pub issued_at: i64,
}

pub fn only_header<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    let mut values = headers.get_all(name).iter();
    let value = values.next()?.to_str().ok()?;
    values.next().is_none().then_some(value)
}

fn decode_json<T: DeserializeOwned>(part: &str) -> Option<T> {
    serde_json::from_slice(&URL_SAFE_NO_PAD.decode(part).ok()?).ok()
}

fn coordinate(value: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD
        .decode(value)
        .ok()
        .filter(|bytes| bytes.len() == 32)
}

pub fn verify(headers: &HeaderMap, method: &str, url: &str, now: i64) -> Option<Proof> {
    if headers.contains_key(header::AUTHORIZATION) {
        return None;
    }
    let (signed, signature) = only_header(headers, "dpop")?.rsplit_once('.')?;
    let (proof_header, claims) = signed.split_once('.')?;
    let ProofHeader { typ, alg, jwk } = decode_json(proof_header)?;
    let claims: Claims = decode_json(claims)?;
    if typ != "dpop+jwt"
        || alg != "ES256"
        || jwk.kty != "EC"
        || jwk.crv != "P-256"
        || claims.htm != method
        || claims.htu != url
        || claims.iat.abs_diff(now) > MAX_CLOCK_DIFFERENCE
    {
        return None;
    }
    let public_key = [vec![4], coordinate(&jwk.x)?, coordinate(&jwk.y)?].concat();
    UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, public_key)
        .verify(signed.as_bytes(), &URL_SAFE_NO_PAD.decode(signature).ok()?)
        .ok()?;
    let canonical = format!(
        r#"{{"crv":"P-256","kty":"EC","x":"{}","y":"{}"}}"#,
        jwk.x, jwk.y
    );
    Some(Proof {
        key_thumbprint: URL_SAFE_NO_PAD.encode(digest(&SHA256, canonical.as_bytes())),
        jti: claims.jti,
        issued_at: claims.iat,
    })
}

#[derive(Default)]
pub struct ReplayCache {
    entries: HashMap<(String, Uuid), i64>,
}

impl ReplayCache {
    pub fn record(&mut self, key_thumbprint: &str, jti: Uuid, issued_at: i64, now: i64) -> bool {
        self.entries.retain(|_, expires_at| *expires_at >= now);
        let key = (key_thumbprint.to_owned(), jti);
        if self.entries.contains_key(&key) {
            return false;
        }
        let expires_at = issued_at.max(now).saturating_add(JTI_REPLAY_TTL_SECS);
        self.entries.insert(key, expires_at);
        true
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}
