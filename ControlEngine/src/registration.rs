use crate::{Deadline, Result, Status::*, control::now};
use idevice::remote_pairing::{PAIRABLE_HOST_SERVICE_TYPE, PairableHostInfo, RpPairingFile};
use std::sync::Mutex;
use uuid::Uuid;
use zeroize::Zeroize;

static ENROLLING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static PENDING: Mutex<Option<Material>> = Mutex::new(None);

pub(crate) struct Material {
    exchange: Option<tokio::sync::MutexGuard<'static, ()>>,
    operation: Uuid,
    pub info: PairableHostInfo,
    pub file: RpPairingFile,
    pub deadline: Deadline,
}

impl Material {
    pub(crate) fn generate(operation: Uuid, name: String, model: String, limit: Deadline) -> Self {
        let mut info = PairableHostInfo::generate(name, model);
        info.allows_pinless_pairing = true;
        let file = RpPairingFile::generate(&Uuid::new_v4().to_string());
        info.identifier = file.identifier.clone();
        Self {
            exchange: None,
            operation,
            info,
            file,
            deadline: limit.cap(240_000),
        }
    }
    pub(crate) fn consume(operation: Uuid, name: &str, model: &str) -> Result<Self> {
        let exchange = ENROLLING.try_lock().map_err(|_| Blocked)?;
        let mut slot = PENDING.lock().map_err(|_| Internal)?;
        let ready = slot.as_ref().ok_or(Blocked)?;
        if ready.operation != operation || ready.info.name != name || ready.info.model != model {
            return Err(Blocked);
        }
        let mut material = slot.take().ok_or(Blocked)?;
        if now() >= material.deadline.0 {
            material.info.alt_irk.zeroize();
            return Err(Expired);
        }
        material.exchange = Some(exchange);
        Ok(material)
    }
}

pub struct Advertisement {
    operation: Uuid,
    pub service_type: &'static str,
    pub instance: String,
    pub records: Vec<(String, String)>,
    pub deadline: Deadline,
}
impl Drop for Advertisement {
    fn drop(&mut self) {
        if let Ok(mut slot) = PENDING.lock()
            && slot.as_ref().is_some_and(|m| {
                m.operation == self.operation && m.file.identifier == self.instance
            })
            && let Some(mut m) = slot.take()
        {
            m.info.alt_irk.zeroize()
        }
        for (_, v) in &mut self.records {
            v.zeroize()
        }
        self.instance.zeroize();
    }
}

pub fn prepare_enrollment(
    operation: Uuid,
    name: String,
    model: String,
    limit: Deadline,
) -> Result<Advertisement> {
    if !cfg!(any(
        feature = "private-proof",
        feature = "verified-device",
        test
    )) {
        return Err(Unsupported);
    }
    if operation.is_nil() || name.trim().is_empty() || model.trim().is_empty() {
        return Err(Invalid);
    }
    if limit.0 <= now() {
        return Err(Expired);
    }
    let _guard = ENROLLING.try_lock().map_err(|_| Blocked)?;
    let mut slot = PENDING.lock().map_err(|_| Internal)?;
    if slot
        .as_ref()
        .is_some_and(|m| m.operation == operation && m.deadline.0 > now())
    {
        return Err(Blocked);
    }
    if let Some(mut old) = slot.take() {
        old.info.alt_irk.zeroize()
    }
    let material = Material::generate(operation, name, model, limit);
    let advertisement = Advertisement {
        operation,
        service_type: PAIRABLE_HOST_SERVICE_TYPE,
        instance: material.file.identifier.clone(),
        records: material.info.mdns_txt_records(material.file.identifier()),
        deadline: material.deadline,
    };
    *slot = Some(material);
    Ok(advertisement)
}
