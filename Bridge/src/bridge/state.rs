use crate::bridge::reply::Failure;
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ring::digest::{SHA256, digest};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use uuid::Uuid;

const STATE_FILE_NAME: &str = "state.json";
const OWNER_TOKEN_FILE_NAME: &str = "owner-token";
const RATE_WINDOW_SECS: i64 = 60;
const MAX_WRONG_CODES: u32 = 5;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PairingRecord {
    pub pairing_id: Uuid,
    pub key_thumbprint: String,
    pub display_code: String,
    pub wrong_codes: u32,
    pub agents: Option<Vec<String>>,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GrantRecord {
    pub grant_version: Uuid,
    pub key_thumbprint: String,
    pub agents: Vec<String>,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct PersistedState {
    version: u32,
    pairings: Vec<PairingRecord>,
    grants: Vec<GrantRecord>,
}

pub struct StateStore {
    state_path: PathBuf,
    data: PersistedState,
    pairing_ttl_secs: i64,
    grant_ttl_secs: i64,
    rate_limit_per_key: usize,
    rate_limit_global: usize,
    per_key_hits: HashMap<String, VecDeque<i64>>,
    global_hits: VecDeque<i64>,
    expired_grants: Vec<Uuid>,
    purge_pending: bool,
    rng: SystemRandom,
}

pub fn ensure_private_dir(dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dir)
        .map_err(|err| format!("failed creating state dir {}: {err}", dir.display()))?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
        .map_err(|err| format!("failed setting 0700 on {}: {err}", dir.display()))
}

pub fn atomic_write_private(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let dir = path
        .parent()
        .ok_or_else(|| "state file path missing parent".to_owned())?;
    ensure_private_dir(dir)?;
    let tmp = dir.join(format!(".tmp-{}", Uuid::new_v4().simple()));
    let write_res = (|| -> Result<(), String> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|err| format!("failed creating temp file: {err}"))?;
        file.write_all(bytes)
            .map_err(|err| format!("failed writing temp file: {err}"))?;
        file.sync_all()
            .map_err(|err| format!("failed syncing temp file: {err}"))?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))
        .map_err(|err| format!("failed setting 0600 on temp file: {err}"))?;
    fs::rename(&tmp, path).map_err(|err| {
        let _ = fs::remove_file(&tmp);
        format!("failed renaming temp file into place: {err}")
    })
}

pub fn load_or_create_owner_token(state_dir: &Path) -> Result<String, String> {
    ensure_private_dir(state_dir)?;
    let token_path = state_dir.join(OWNER_TOKEN_FILE_NAME);
    if token_path.exists() {
        let raw = fs::read_to_string(&token_path)
            .map_err(|err| format!("failed reading owner token: {err}"))?;
        let token = raw.trim().to_owned();
        if token.is_empty() {
            return Err("owner token file is empty".to_owned());
        }
        fs::set_permissions(&token_path, fs::Permissions::from_mode(0o600))
            .map_err(|err| format!("failed tightening owner token mode: {err}"))?;
        return Ok(token);
    }
    let rng = SystemRandom::new();
    let mut bytes = [0u8; 32];
    rng.fill(&mut bytes)
        .map_err(|_| "failed generating owner token".to_owned())?;
    let token = URL_SAFE_NO_PAD.encode(bytes);
    atomic_write_private(&token_path, format!("{token}\n").as_bytes())?;
    Ok(token)
}

pub fn constant_time_eq(a: &str, b: &str) -> bool {
    let da = digest(&SHA256, a.as_bytes());
    let db = digest(&SHA256, b.as_bytes());
    let mut diff = 0u8;
    for (x, y) in da.as_ref().iter().zip(db.as_ref().iter()) {
        diff |= x ^ y;
    }
    diff == 0 && a.len() == b.len()
}

impl StateStore {
    pub fn open(
        state_dir: &Path,
        pairing_ttl_secs: i64,
        grant_ttl_secs: i64,
        rate_limit_per_key: usize,
        rate_limit_global: usize,
    ) -> Result<Self, String> {
        ensure_private_dir(state_dir)?;
        let state_path = state_dir.join(STATE_FILE_NAME);
        let data = if state_path.exists() {
            let bytes =
                fs::read(&state_path).map_err(|err| format!("failed reading state file: {err}"))?;
            serde_json::from_slice(&bytes)
                .map_err(|err| format!("failed parsing state file: {err}"))?
        } else {
            PersistedState {
                version: 1,
                pairings: Vec::new(),
                grants: Vec::new(),
            }
        };
        let store = Self {
            state_path,
            data,
            pairing_ttl_secs,
            grant_ttl_secs,
            rate_limit_per_key,
            rate_limit_global,
            per_key_hits: HashMap::new(),
            global_hits: VecDeque::new(),
            expired_grants: Vec::new(),
            purge_pending: false,
            rng: SystemRandom::new(),
        };
        if !store.state_path.exists() {
            store
                .persist()
                .map_err(|_| "failed writing initial state".to_owned())?;
        }
        Ok(store)
    }

    fn persist(&self) -> Result<(), Failure> {
        let bytes = serde_json::to_vec_pretty(&self.data).map_err(|_| Failure::INTERNAL)?;
        atomic_write_private(&self.state_path, &bytes).map_err(|_| Failure::INTERNAL)
    }

    fn prune_expired(&mut self, now: i64) -> bool {
        let before_p = self.data.pairings.len();
        let before_g = self.data.grants.len();
        self.data.pairings.retain(|p| p.expires_at > now);
        let expired = &mut self.expired_grants;
        self.data.grants.retain(|g| {
            if g.expires_at > now {
                true
            } else {
                expired.push(g.grant_version);
                false
            }
        });
        self.data.pairings.len() != before_p || self.data.grants.len() != before_g
    }

    pub fn drain_expired_grants(&mut self, now: i64) -> Vec<Uuid> {
        if self.prune_expired(now) {
            let _ = self.persist();
        }
        std::mem::take(&mut self.expired_grants)
    }

    fn check_pairing_rate(&mut self, key_thumbprint: &str, now: i64) -> Result<(), Failure> {
        let cutoff = now - RATE_WINDOW_SECS;
        while self.global_hits.front().is_some_and(|t| *t <= cutoff) {
            self.global_hits.pop_front();
        }
        if self.global_hits.len() >= self.rate_limit_global {
            return Err(Failure::RATE_LIMITED);
        }
        let hits = self
            .per_key_hits
            .entry(key_thumbprint.to_owned())
            .or_default();
        while hits.front().is_some_and(|t| *t <= cutoff) {
            hits.pop_front();
        }
        if hits.len() >= self.rate_limit_per_key {
            return Err(Failure::RATE_LIMITED);
        }
        hits.push_back(now);
        self.global_hits.push_back(now);
        Ok(())
    }

    fn generate_display_code(&self) -> Result<String, Failure> {
        let mut bytes = [0u8; 4];
        self.rng.fill(&mut bytes).map_err(|_| Failure::INTERNAL)?;
        let value = u32::from_be_bytes(bytes) % 1_000_000;
        Ok(format!("{value:06}"))
    }

    pub fn start_pairing(
        &mut self,
        key_thumbprint: &str,
        now: i64,
    ) -> Result<(Uuid, String, i64), Failure> {
        self.prune_expired(now);
        self.check_pairing_rate(key_thumbprint, now)?;
        let pairing_id = Uuid::new_v4();
        let display_code = self.generate_display_code()?;
        self.data
            .pairings
            .retain(|p| p.key_thumbprint != key_thumbprint);
        self.data.pairings.push(PairingRecord {
            pairing_id,
            key_thumbprint: key_thumbprint.to_owned(),
            display_code: display_code.clone(),
            wrong_codes: 0,
            agents: None,
            expires_at: now + self.pairing_ttl_secs,
        });
        self.persist()?;
        Ok((pairing_id, display_code, self.pairing_ttl_secs))
    }

    pub fn pairing_status(
        &mut self,
        pairing_id: Uuid,
        key_thumbprint: &str,
        now: i64,
    ) -> Result<(bool, i64), Failure> {
        if self.prune_expired(now) {
            let _ = self.persist();
        }
        let rec = self
            .data
            .pairings
            .iter()
            .find(|p| p.pairing_id == pairing_id && p.key_thumbprint == key_thumbprint)
            .ok_or(Failure::NOT_FOUND)?;
        Ok((rec.agents.is_some(), (rec.expires_at - now).max(0)))
    }

    pub fn cancel_pairing(
        &mut self,
        pairing_id: Uuid,
        key_thumbprint: &str,
        now: i64,
    ) -> Result<(), Failure> {
        self.prune_expired(now);
        let before = self.data.pairings.len();
        self.data
            .pairings
            .retain(|p| !(p.pairing_id == pairing_id && p.key_thumbprint == key_thumbprint));
        if self.data.pairings.len() == before {
            return Err(Failure::NOT_FOUND);
        }
        self.persist()
    }

    pub fn list_pairings(&mut self, now: i64) -> Vec<(Uuid, String, bool, i64)> {
        if self.prune_expired(now) {
            let _ = self.persist();
        }
        let mut list: Vec<_> = self
            .data
            .pairings
            .iter()
            .map(|p| {
                (
                    p.pairing_id,
                    p.key_thumbprint.clone(),
                    p.agents.is_some(),
                    (p.expires_at - now).max(0),
                )
            })
            .collect();
        list.sort_by_key(|item| item.3);
        list
    }

    fn verify_pairing_code(
        &mut self,
        pairing_id: Uuid,
        display_code: &str,
        now: i64,
    ) -> Result<usize, Failure> {
        self.prune_expired(now);
        let idx = self
            .data
            .pairings
            .iter()
            .position(|p| p.pairing_id == pairing_id)
            .ok_or(Failure::NOT_FOUND)?;
        if constant_time_eq(&self.data.pairings[idx].display_code, display_code) {
            return Ok(idx);
        }
        self.data.pairings[idx].wrong_codes += 1;
        if self.data.pairings[idx].wrong_codes >= MAX_WRONG_CODES {
            self.data.pairings.remove(idx);
        }
        self.persist()?;
        Err(Failure::CODE_MISMATCH)
    }

    pub fn approve_pairing(
        &mut self,
        pairing_id: Uuid,
        display_code: &str,
        mut agents: Vec<String>,
        known_agents: &[String],
        now: i64,
    ) -> Result<(), Failure> {
        let requested = agents.len();
        agents.sort();
        agents.dedup();
        if agents.is_empty()
            || agents.len() != requested
            || agents.iter().any(|agent| !known_agents.contains(agent))
        {
            return Err(Failure::INVALID);
        }
        let idx = self.verify_pairing_code(pairing_id, display_code, now)?;
        if self.data.pairings[idx].agents.is_some() {
            return Err(Failure::ALREADY_APPROVED);
        }
        self.data.pairings[idx].agents = Some(agents);
        self.persist()
    }

    pub fn deny_pairing(
        &mut self,
        pairing_id: Uuid,
        display_code: &str,
        now: i64,
    ) -> Result<(), Failure> {
        let idx = self.verify_pairing_code(pairing_id, display_code, now)?;
        self.data.pairings.remove(idx);
        self.persist()
    }

    pub fn redeem_pairing(
        &mut self,
        pairing_id: Uuid,
        key_thumbprint: &str,
        now: i64,
    ) -> Result<(GrantRecord, Option<Uuid>), Failure> {
        self.prune_expired(now);
        let idx = self
            .data
            .pairings
            .iter()
            .position(|p| p.pairing_id == pairing_id && p.key_thumbprint == key_thumbprint)
            .ok_or(Failure::NOT_FOUND)?;
        let Some(agents) = self.data.pairings[idx].agents.clone() else {
            return Err(Failure::PAIRING_PENDING);
        };
        self.data.pairings.remove(idx);
        let replaced = self
            .data
            .grants
            .iter()
            .find(|g| g.key_thumbprint == key_thumbprint)
            .map(|g| g.grant_version);
        self.data
            .grants
            .retain(|g| g.key_thumbprint != key_thumbprint);
        let grant = GrantRecord {
            grant_version: Uuid::new_v4(),
            key_thumbprint: key_thumbprint.to_owned(),
            agents,
            expires_at: now + self.grant_ttl_secs,
        };
        self.data.grants.push(grant.clone());
        self.persist()?;
        Ok((grant, replaced))
    }

    pub fn active_grant(&mut self, key_thumbprint: &str, now: i64) -> Result<GrantRecord, Failure> {
        if self.prune_expired(now) {
            let _ = self.persist();
        }
        self.data
            .grants
            .iter()
            .find(|g| g.key_thumbprint == key_thumbprint)
            .cloned()
            .ok_or(Failure::UNAUTHORIZED)
    }

    pub fn versioned_grant(
        &mut self,
        key_thumbprint: &str,
        version_header: Option<&str>,
        now: i64,
    ) -> Result<GrantRecord, Failure> {
        let grant = self.active_grant(key_thumbprint, now)?;
        let expected = grant.grant_version.simple().to_string();
        if version_header != Some(expected.as_str()) {
            return Err(Failure::UNAUTHORIZED);
        }
        Ok(grant)
    }

    pub fn list_grants(&mut self, now: i64) -> Vec<(Uuid, String, Vec<String>, i64)> {
        if self.prune_expired(now) {
            let _ = self.persist();
        }
        let mut list: Vec<_> = self
            .data
            .grants
            .iter()
            .map(|g| {
                (
                    g.grant_version,
                    g.key_thumbprint.clone(),
                    g.agents.clone(),
                    (g.expires_at - now).max(0),
                )
            })
            .collect();
        list.sort_by_key(|item| item.3);
        list
    }

    pub fn purge_keys(
        &mut self,
        denied: impl Fn(&str) -> bool,
    ) -> (Vec<Uuid>, Result<(), Failure>) {
        let mut versions = Vec::new();
        self.data.grants.retain(|grant| {
            if denied(&grant.key_thumbprint) {
                versions.push(grant.grant_version);
                return false;
            }
            true
        });
        let before = self.data.pairings.len();
        self.data.pairings.retain(|p| !denied(&p.key_thumbprint));
        if self.purge_pending || !versions.is_empty() || before != self.data.pairings.len() {
            let saved = self.persist();
            self.purge_pending = saved.is_err();
            return (versions, saved);
        }
        (versions, Ok(()))
    }

    pub fn revoke_grant_detached(
        &mut self,
        version: Uuid,
        now: i64,
    ) -> Result<(String, Result<(), Failure>), Failure> {
        let key = self
            .data
            .grants
            .iter()
            .find(|grant| grant.grant_version == version && grant.expires_at > now)
            .ok_or(Failure::NOT_FOUND)?
            .key_thumbprint
            .clone();
        let (_, saved) = self.purge_keys(|candidate| candidate == key);
        Ok((key, saved))
    }
}
