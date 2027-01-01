use crate::{
    Cancel, Deadline, Secret, Status,
    device::{HID, INFO},
};
use idevice::{
    IdeviceError, ReadWrite, RsdService,
    cryptexd::{Cryptex1Assets, CryptexInstallRequest, CryptexdClient, InstalledCryptex},
    mobile_image_mounter::ImageMounter,
    provider::RsdProvider,
    rsd::RsdHandshake,
    tss::{
        apply_restore_request_rules, cryptex1_udid, select_build_identity,
        select_cryptex_build_identity,
    },
};
use plist::Value;
use rustls::pki_types::{CertificateDer, ServerName, pem::PemObject};
use serde::Deserialize;
use sha2::{Digest, Sha256, Sha384};
use std::{
    collections::HashSet,
    future::Future,
    path::{Component, Path, PathBuf},
    sync::Arc,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};
use tokio_rustls::TlsConnector;
use uuid::Uuid;
use zeroize::Zeroize;

pub(crate) const CRYPTEXD: &str = "com.apple.security.cryptexd.remote";
pub(crate) const IMAGE_MOUNTER: &str = "com.apple.mobile.mobile_image_mounter.shim.remote";
pub(crate) const DDI_IDENTIFIER: &str = "com.apple.MobileAsset.DDI";
pub(crate) const APPLE_TSS_HTTPS_URL: &str =
    concat!("https:", "/", "/", "gs.apple.com/TSS/controller?action=2");
const TSS_CLIENT_VERSION: &str = "libauthinstall-1033.0.2";
const CACHE_INDEX_FILE: &str = "cache_index.json";
const DDI_BUDGET_MS: u64 = 60_000;
const APPLE_ROOT_CA_PEM: &[u8] = include_bytes!("apple_roots.pem");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DdiError {
    NotConfigured,
    Unsupported,
    BadBundle,
    TamperedDigest,
    InsecureEndpoint,
    TssTransport,
    TssRejected,
    InstallFailed,
    RehandshakeFailed,
    Cancelled,
    Expired,
}

impl DdiError {
    pub fn status(self) -> Status {
        match self {
            Self::NotConfigured | Self::Unsupported => Status::Unsupported,
            Self::BadBundle | Self::InsecureEndpoint => Status::Invalid,
            Self::TamperedDigest
            | Self::TssRejected
            | Self::InstallFailed
            | Self::RehandshakeFailed => Status::Protocol,
            Self::TssTransport => Status::Transport,
            Self::Cancelled => Status::Cancelled,
            Self::Expired => Status::Expired,
        }
    }

    pub fn detail(self) -> &'static str {
        match self {
            Self::NotConfigured => "ddi_not_mounted",
            Self::Unsupported => "ddi_service_unavailable",
            Self::BadBundle => "ddi_bundle_invalid",
            Self::TamperedDigest => "ddi_digest_mismatch",
            Self::InsecureEndpoint => "ddi_insecure_endpoint",
            Self::TssTransport => "ddi_tss_transport",
            Self::TssRejected => "ddi_tss_rejected",
            Self::InstallFailed => "ddi_install_failed",
            Self::RehandshakeFailed => "ddi_rehandshake_failed",
            Self::Cancelled => "ddi_cancelled",
            Self::Expired => "ddi_expired",
        }
    }
}

impl From<Status> for DdiError {
    fn from(status: Status) -> Self {
        match status {
            Status::Cancelled => Self::Cancelled,
            Status::Expired => Self::Expired,
            Status::Unsupported => Self::Unsupported,
            Status::Invalid => Self::BadBundle,
            Status::Transport => Self::TssTransport,
            _ => Self::InstallFailed,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DdiOutcome {
    AlreadyMounted,
    MountedCryptex,
    MountedPersonalized,
}

pub(crate) struct ZeroizingPlist(pub(crate) plist::Dictionary);

impl Drop for ZeroizingPlist {
    fn drop(&mut self) {
        zeroize_plist_dict(&mut self.0);
    }
}

pub(crate) fn zeroize_plist_dict(dict: &mut plist::Dictionary) {
    for (_, value) in dict.iter_mut() {
        zeroize_plist_value(value);
    }
    dict.clear();
}

fn zeroize_plist_value(value: &mut Value) {
    match value {
        Value::Data(bytes) => bytes.zeroize(),
        Value::String(text) => text.zeroize(),
        Value::Integer(number) => *number = plist::Integer::from(0u64),
        Value::Real(number) => *number = 0.0,
        Value::Boolean(flag) => *flag = false,
        Value::Uid(uid) => *uid = plist::Uid::new(0),
        Value::Array(items) => {
            for item in items.iter_mut() {
                zeroize_plist_value(item);
            }
            items.clear();
        }
        Value::Dictionary(dict) => zeroize_plist_dict(dict),
        Value::Date(_) => {}
        _ => {}
    }
}

pub(crate) fn validate_tss_url(raw: &str) -> std::result::Result<(), DdiError> {
    let https_prefix = concat!("https:", "/", "/");
    if !raw.starts_with(https_prefix) {
        return Err(DdiError::InsecureEndpoint);
    }
    let parsed = url::Url::parse(raw).map_err(|_| DdiError::InsecureEndpoint)?;
    if parsed.scheme() != "https"
        || parsed.host_str().is_none_or(|h| h.is_empty())
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.fragment().is_some()
    {
        return Err(DdiError::InsecureEndpoint);
    }
    Ok(())
}

#[allow(deprecated)]
fn ring_crypto_provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

pub(crate) fn apple_root_cert_store()
-> std::result::Result<(rustls::RootCertStore, usize), DdiError> {
    let mut roots = rustls::RootCertStore {
        roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
    };
    let mut apple_added = 0usize;
    for parsed in CertificateDer::pem_slice_iter(APPLE_ROOT_CA_PEM) {
        let cert = parsed.map_err(|_| DdiError::TssTransport)?;
        roots.add(cert).map_err(|_| DdiError::TssTransport)?;
        apple_added += 1;
    }
    if apple_added == 0 {
        return Err(DdiError::TssTransport);
    }
    Ok((roots, apple_added))
}

pub trait TssTransport: Send + Sync {
    fn post_tss(
        &self,
        url: &str,
        xml_body: &[u8],
    ) -> impl Future<Output = std::result::Result<Secret, DdiError>> + Send;
}

pub(crate) struct HttpsTssTransport {
    connector: TlsConnector,
}

impl HttpsTssTransport {
    pub(crate) fn with_roots(roots: rustls::RootCertStore) -> std::result::Result<Self, DdiError> {
        let config = rustls::ClientConfig::builder_with_provider(ring_crypto_provider())
            .with_safe_default_protocol_versions()
            .map_err(|_| DdiError::TssTransport)?
            .with_root_certificates(roots)
            .with_no_client_auth();
        Ok(Self {
            connector: TlsConnector::from(Arc::new(config)),
        })
    }

    pub(crate) fn apple() -> std::result::Result<Self, DdiError> {
        let (roots, _) = apple_root_cert_store()?;
        Self::with_roots(roots)
    }
}

pub struct AppleTss;

impl TssTransport for AppleTss {
    async fn post_tss(&self, url: &str, xml_body: &[u8]) -> std::result::Result<Secret, DdiError> {
        HttpsTssTransport::apple()?.post_tss(url, xml_body).await
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn decode_chunked_body(mut data: &[u8]) -> std::result::Result<Vec<u8>, DdiError> {
    let mut out = Vec::new();
    loop {
        let line_end = data
            .windows(2)
            .position(|w| w == b"\r\n")
            .ok_or(DdiError::TssTransport)?;
        let line = std::str::from_utf8(&data[..line_end]).map_err(|_| DdiError::TssTransport)?;
        let size_hex = line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_hex, 16).map_err(|_| DdiError::TssTransport)?;
        data = &data[line_end + 2..];
        if size == 0 {
            break;
        }
        if data.len() < size + 2 || &data[size..size + 2] != b"\r\n" {
            return Err(DdiError::TssTransport);
        }
        out.extend_from_slice(&data[..size]);
        data = &data[size + 2..];
    }
    Ok(out)
}

impl TssTransport for HttpsTssTransport {
    async fn post_tss(&self, url: &str, xml_body: &[u8]) -> std::result::Result<Secret, DdiError> {
        validate_tss_url(url)?;
        let parsed = url::Url::parse(url).map_err(|_| DdiError::InsecureEndpoint)?;
        let host = parsed.host_str().ok_or(DdiError::InsecureEndpoint)?;
        let port = parsed.port_or_known_default().unwrap_or(443);
        let tcp = TcpStream::connect((host, port))
            .await
            .map_err(|_| DdiError::TssTransport)?;
        let server_name =
            ServerName::try_from(host.to_owned()).map_err(|_| DdiError::InsecureEndpoint)?;
        let mut tls = TlsConnector::connect(&self.connector, server_name, tcp)
            .await
            .map_err(|_| DdiError::TssTransport)?;
        let path = match parsed.query() {
            Some(q) => format!("{}?{q}", parsed.path()),
            None => parsed.path().to_owned(),
        };
        let authority = match parsed.port() {
            Some(p) => format!("{host}:{p}"),
            None => host.to_owned(),
        };
        let head = format!(
            "POST {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\nCache-Control: no-cache\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nUser-Agent: InetURL/1.0\r\nContent-Length: {}\r\n\r\n",
            xml_body.len()
        );
        let mut wire_request = Secret::new(Vec::with_capacity(head.len() + xml_body.len()));
        wire_request.extend_from_slice(head.as_bytes());
        wire_request.extend_from_slice(xml_body);
        let write_result = async {
            tls.write_all(&wire_request).await?;
            tls.flush().await
        }
        .await;
        wire_request.zeroize();
        write_result.map_err(|_| DdiError::TssTransport)?;

        let mut raw = Secret::new(Vec::new());
        let mut tmp = [0u8; 4096];
        let head_end = loop {
            if let Some(pos) = find_header_end(&raw) {
                break pos;
            }
            let n = tls
                .read(&mut tmp)
                .await
                .map_err(|_| DdiError::TssTransport)?;
            if n == 0 {
                return Err(DdiError::TssTransport);
            }
            raw.extend_from_slice(&tmp[..n]);
        };
        let header_text =
            std::str::from_utf8(&raw[..head_end]).map_err(|_| DdiError::TssTransport)?;
        let mut lines = header_text.split("\r\n");
        let status_line = lines.next().ok_or(DdiError::TssTransport)?;
        let status_code = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .ok_or(DdiError::TssTransport)?;
        if status_code != 200 {
            tmp.zeroize();
            return Err(DdiError::TssRejected);
        }
        let mut content_length: Option<usize> = None;
        let mut chunked = false;
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                if k.eq_ignore_ascii_case("content-length") {
                    content_length = v.trim().parse::<usize>().ok();
                } else if k.eq_ignore_ascii_case("transfer-encoding")
                    && v.to_ascii_lowercase().contains("chunked")
                {
                    chunked = true;
                }
            }
        }
        let body_start = head_end + 4;
        let body = if chunked {
            loop {
                match tls.read(&mut tmp).await {
                    Ok(0) => break,
                    Ok(n) => raw.extend_from_slice(&tmp[..n]),
                    Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => break,
                    Err(_) => {
                        tmp.zeroize();
                        return Err(DdiError::TssTransport);
                    }
                }
            }
            Secret::new(decode_chunked_body(&raw[body_start..])?)
        } else if let Some(len) = content_length {
            while raw.len() < body_start.saturating_add(len) {
                let n = tls
                    .read(&mut tmp)
                    .await
                    .map_err(|_| DdiError::TssTransport)?;
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(&tmp[..n]);
            }
            let end = body_start.saturating_add(len).min(raw.len());
            Secret::new(raw[body_start..end].to_vec())
        } else {
            loop {
                match tls.read(&mut tmp).await {
                    Ok(0) => break,
                    Ok(n) => raw.extend_from_slice(&tmp[..n]),
                    Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => break,
                    Err(_) => {
                        tmp.zeroize();
                        return Err(DdiError::TssTransport);
                    }
                }
            }
            Secret::new(raw[body_start..].to_vec())
        };
        tmp.zeroize();
        Ok(body)
    }
}

pub(crate) trait DdiBackend: Send {
    fn has_developer_services(&self) -> bool;
    fn has_cryptexd(&self) -> bool;
    fn has_image_mounter(&self) -> bool;
    fn installed_ddi(
        &mut self,
    ) -> impl Future<Output = std::result::Result<Option<InstalledCryptex>, DdiError>> + Send;
    fn read_personalization_identifiers(
        &mut self,
    ) -> impl Future<Output = std::result::Result<ZeroizingPlist, DdiError>> + Send;
    fn cryptex_nonce(
        &mut self,
        domain_handle: u64,
    ) -> impl Future<Output = std::result::Result<Secret, DdiError>> + Send;
    fn install_cryptex(
        &mut self,
        request: CryptexInstallRequest,
    ) -> impl Future<Output = std::result::Result<(), DdiError>> + Send;
    fn mounter_is_mounted(
        &mut self,
    ) -> impl Future<Output = std::result::Result<bool, DdiError>> + Send;
    fn mounter_query_manifest(
        &mut self,
        image_sha384: &[u8],
    ) -> impl Future<Output = std::result::Result<Option<Secret>, DdiError>> + Send;
    fn mounter_personalization_identifiers(
        &mut self,
    ) -> impl Future<Output = std::result::Result<ZeroizingPlist, DdiError>> + Send;
    fn mounter_nonce(
        &mut self,
    ) -> impl Future<Output = std::result::Result<Secret, DdiError>> + Send;
    fn mounter_upload_and_mount(
        &mut self,
        image: &[u8],
        ticket: Secret,
        trustcache: Vec<u8>,
        info_plist: Option<Value>,
    ) -> impl Future<Output = std::result::Result<(), DdiError>> + Send;
    fn rehandshake_rsd(&mut self)
    -> impl Future<Output = std::result::Result<(), DdiError>> + Send;
}

pub struct LiveDdiBackend<'a, P> {
    pub provider: &'a mut P,
    pub rsd: &'a mut RsdHandshake,
    pub rsd_port: u16,
    pub host_uuid: Uuid,
}

impl<P: RsdProvider> LiveDdiBackend<'_, P> {
    async fn open_service(
        &mut self,
        name: &str,
    ) -> std::result::Result<Box<dyn ReadWrite>, DdiError> {
        let port = self
            .rsd
            .services
            .get(name)
            .map(|service| service.port)
            .ok_or(DdiError::Unsupported)?;
        self.provider
            .connect_to_service_port(port)
            .await
            .map_err(|_| DdiError::InstallFailed)
    }

    async fn cryptexd_client(
        &mut self,
    ) -> std::result::Result<CryptexdClient<Box<dyn ReadWrite>>, DdiError> {
        let stream = self.open_service(CRYPTEXD).await?;
        CryptexdClient::new(stream)
            .await
            .map_err(|_| DdiError::InstallFailed)
    }

    async fn mounter_client(&mut self) -> std::result::Result<ImageMounter, DdiError> {
        let stream = self.open_service(IMAGE_MOUNTER).await?;
        ImageMounter::from_stream(stream)
            .await
            .map_err(|_| DdiError::InstallFailed)
    }
}

impl<P: RsdProvider> DdiBackend for LiveDdiBackend<'_, P> {
    fn has_developer_services(&self) -> bool {
        self.rsd.services.contains_key(INFO) && self.rsd.services.contains_key(HID)
    }

    fn has_cryptexd(&self) -> bool {
        self.rsd.services.contains_key(CRYPTEXD)
    }

    fn has_image_mounter(&self) -> bool {
        self.rsd.services.contains_key(IMAGE_MOUNTER)
    }

    async fn installed_ddi(&mut self) -> std::result::Result<Option<InstalledCryptex>, DdiError> {
        let client = self.cryptexd_client().await?;
        let installed = client
            .copy_installed()
            .await
            .map_err(|_| DdiError::InstallFailed)?;
        Ok(installed
            .into_iter()
            .find(|item| item.identifier == DDI_IDENTIFIER))
    }

    async fn read_personalization_identifiers(
        &mut self,
    ) -> std::result::Result<ZeroizingPlist, DdiError> {
        let client = self.cryptexd_client().await?;
        let dict = client
            .read_personalization_identifiers()
            .await
            .map_err(|_| DdiError::InstallFailed)?;
        Ok(ZeroizingPlist(dict))
    }

    async fn cryptex_nonce(&mut self, domain_handle: u64) -> std::result::Result<Secret, DdiError> {
        let client = self.cryptexd_client().await?;
        let nonce = client
            .cryptex_nonce(domain_handle)
            .await
            .map_err(|_| DdiError::InstallFailed)?;
        Ok(Secret::new(nonce))
    }

    async fn install_cryptex(
        &mut self,
        request: CryptexInstallRequest,
    ) -> std::result::Result<(), DdiError> {
        let client = self.cryptexd_client().await?;
        client
            .install(request)
            .await
            .map_err(|_| DdiError::InstallFailed)
    }

    async fn mounter_is_mounted(&mut self) -> std::result::Result<bool, DdiError> {
        let mut client = self.mounter_client().await?;
        match client.lookup_image("Personalized").await {
            Ok(mut sig) => {
                sig.zeroize();
                Ok(true)
            }
            Err(IdeviceError::NotFound) => Ok(false),
            Err(_) => Err(DdiError::InstallFailed),
        }
    }

    async fn mounter_query_manifest(
        &mut self,
        image_sha384: &[u8],
    ) -> std::result::Result<Option<Secret>, DdiError> {
        let mut client = self.mounter_client().await?;
        match client
            .query_personalization_manifest("DeveloperDiskImage", image_sha384.to_vec())
            .await
        {
            Ok(manifest) => Ok(Some(Secret::new(manifest))),
            Err(_) => Ok(None),
        }
    }

    async fn mounter_personalization_identifiers(
        &mut self,
    ) -> std::result::Result<ZeroizingPlist, DdiError> {
        let mut client = self.mounter_client().await?;
        let dict = client
            .query_personalization_identifiers(None)
            .await
            .map_err(|_| DdiError::InstallFailed)?;
        Ok(ZeroizingPlist(dict))
    }

    async fn mounter_nonce(&mut self) -> std::result::Result<Secret, DdiError> {
        let mut client = self.mounter_client().await?;
        let nonce = client
            .query_nonce(Some("DeveloperDiskImage"))
            .await
            .map_err(|_| DdiError::InstallFailed)?;
        Ok(Secret::new(nonce))
    }

    async fn mounter_upload_and_mount(
        &mut self,
        image: &[u8],
        mut ticket: Secret,
        trustcache: Vec<u8>,
        info_plist: Option<Value>,
    ) -> std::result::Result<(), DdiError> {
        let mut client = self.mounter_client().await?;
        let upload = client
            .upload_image("Personalized", image, ticket.to_vec())
            .await;
        if upload.is_err() {
            ticket.zeroize();
            return Err(DdiError::InstallFailed);
        }
        let mount = client
            .mount_image(
                "Personalized",
                ticket.to_vec(),
                Some(trustcache),
                info_plist,
            )
            .await;
        ticket.zeroize();
        mount.map_err(|_| DdiError::InstallFailed)
    }

    async fn rehandshake_rsd(&mut self) -> std::result::Result<(), DdiError> {
        let socket = self
            .provider
            .connect_to_service_port(self.rsd_port)
            .await
            .map_err(|_| DdiError::RehandshakeFailed)?;
        let rsd = RsdHandshake::new_with_uuid(socket, self.host_uuid)
            .await
            .map_err(|_| DdiError::RehandshakeFailed)?;
        if rsd.protocol_version == 0 || rsd.uuid.is_empty() || rsd.services.is_empty() {
            return Err(DdiError::RehandshakeFailed);
        }
        *self.rsd = rsd;
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CacheIndex {
    version: u32,
    #[allow(dead_code)]
    os_version: String,
    files: Vec<CacheIndexFile>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CacheIndexFile {
    role: String,
    path: String,
    sha256: String,
}

pub(crate) struct VerifiedDdiFiles {
    pub manifest: plist::Dictionary,
    pub image: Vec<u8>,
    pub trustcache: Vec<u8>,
    pub info: Vec<u8>,
    pub volumehash: Vec<u8>,
}

impl VerifiedDdiFiles {
    fn into_cryptex_assets(self) -> std::result::Result<Cryptex1Assets, DdiError> {
        let build_identity = select_cryptex_build_identity(&self.manifest)
            .map_err(|_| DdiError::BadBundle)?
            .clone();
        validate_cryptex_manifest_digests(&build_identity)?;
        Ok(Cryptex1Assets::from_parts(
            self.image,
            self.trustcache,
            self.info,
            self.volumehash,
            build_identity,
        ))
    }
}

fn validate_relative_path(raw: &str) -> std::result::Result<PathBuf, DdiError> {
    if raw.is_empty()
        || raw.starts_with('/')
        || raw.contains('\\')
        || raw.chars().any(char::is_control)
    {
        return Err(DdiError::BadBundle);
    }
    let path = Path::new(raw);
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::Normal(part) => normalized.push(part),
            _ => return Err(DdiError::BadBundle),
        }
    }
    if normalized.as_os_str().is_empty() {
        return Err(DdiError::BadBundle);
    }
    Ok(normalized)
}

fn read_verified_file(
    root: &Path,
    relative: &Path,
    expected_sha256: &str,
) -> std::result::Result<Vec<u8>, DdiError> {
    if expected_sha256.len() != 64 || !expected_sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(DdiError::BadBundle);
    }
    let mut cursor = root.to_path_buf();
    for component in relative.components() {
        cursor.push(component);
        let meta = std::fs::symlink_metadata(&cursor).map_err(|_| DdiError::BadBundle)?;
        if meta.file_type().is_symlink() {
            return Err(DdiError::BadBundle);
        }
    }
    let bytes = std::fs::read(&cursor).map_err(|_| DdiError::BadBundle)?;
    let digest = Sha256::digest(&bytes);
    let mut actual = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write;
        let _ = write!(&mut actual, "{byte:02x}");
    }
    if !actual.eq_ignore_ascii_case(expected_sha256) {
        return Err(DdiError::TamperedDigest);
    }
    Ok(bytes)
}

pub(crate) fn load_verified_files(dir: &Path) -> std::result::Result<VerifiedDdiFiles, DdiError> {
    let meta = std::fs::symlink_metadata(dir).map_err(|_| DdiError::BadBundle)?;
    if !meta.is_dir() || meta.file_type().is_symlink() {
        return Err(DdiError::BadBundle);
    }
    let index_path = dir.join(CACHE_INDEX_FILE);
    let index_meta = std::fs::symlink_metadata(&index_path).map_err(|_| DdiError::BadBundle)?;
    if !index_meta.is_file() || index_meta.file_type().is_symlink() {
        return Err(DdiError::BadBundle);
    }
    let index_bytes = std::fs::read(&index_path).map_err(|_| DdiError::BadBundle)?;
    let index: CacheIndex =
        serde_json::from_slice(&index_bytes).map_err(|_| DdiError::BadBundle)?;
    if index.version != 1 || index.files.len() != 5 {
        return Err(DdiError::BadBundle);
    }
    let mut seen = HashSet::new();
    let mut manifest_bytes = None;
    let mut image = None;
    let mut trustcache = None;
    let mut info = None;
    let mut volumehash = None;
    for entry in &index.files {
        if !seen.insert(entry.role.as_str()) {
            return Err(DdiError::BadBundle);
        }
        let rel = validate_relative_path(&entry.path)?;
        let bytes = read_verified_file(dir, &rel, &entry.sha256)?;
        match entry.role.as_str() {
            "build_manifest" => manifest_bytes = Some(bytes),
            "image" => image = Some(bytes),
            "trustcache" => trustcache = Some(bytes),
            "cryptex_info" => info = Some(bytes),
            "root_hash" => volumehash = Some(bytes),
            _ => return Err(DdiError::BadBundle),
        }
    }
    let manifest_bytes = manifest_bytes.ok_or(DdiError::BadBundle)?;
    let manifest: plist::Dictionary =
        plist::from_bytes(&manifest_bytes).map_err(|_| DdiError::BadBundle)?;
    Ok(VerifiedDdiFiles {
        manifest,
        image: image.ok_or(DdiError::BadBundle)?,
        trustcache: trustcache.ok_or(DdiError::BadBundle)?,
        info: info.ok_or(DdiError::BadBundle)?,
        volumehash: volumehash.ok_or(DdiError::BadBundle)?,
    })
}

fn validate_cryptex_manifest_digests(
    build_identity: &plist::Dictionary,
) -> std::result::Result<(), DdiError> {
    let manifest = build_identity
        .get("Manifest")
        .and_then(Value::as_dictionary)
        .ok_or(DdiError::BadBundle)?;
    let mut personalized = 0usize;
    for (key, entry) in manifest {
        if !key.starts_with("Cryptex1,") {
            continue;
        }
        let Some(dict) = entry.as_dictionary() else {
            continue;
        };
        let is_personalized = dict
            .get("Info")
            .and_then(Value::as_dictionary)
            .and_then(|info| info.get("Personalize"))
            .and_then(Value::as_boolean)
            .unwrap_or(false);
        if !is_personalized {
            continue;
        }
        let digest = dict
            .get("Digest")
            .and_then(Value::as_data)
            .ok_or(DdiError::BadBundle)?;
        if !matches!(digest.len(), 32 | 48) {
            return Err(DdiError::BadBundle);
        }
        personalized += 1;
    }
    if personalized == 0 {
        return Err(DdiError::BadBundle);
    }
    Ok(())
}

fn parse_u64_field(value: &Value) -> std::result::Result<u64, DdiError> {
    match value {
        Value::Integer(num) => num.as_unsigned().ok_or(DdiError::BadBundle),
        Value::String(text) => {
            let trimmed = text.trim_start_matches("0x");
            let radix = if trimmed.len() == text.len() { 10 } else { 16 };
            u64::from_str_radix(trimmed, radix).map_err(|_| DdiError::BadBundle)
        }
        _ => Err(DdiError::BadBundle),
    }
}

pub(crate) fn build_cryptex1_tss_xml(
    build_identity: &plist::Dictionary,
    chip_instance: &plist::Dictionary,
    nonce: &[u8],
) -> std::result::Result<Secret, DdiError> {
    let mut request = ZeroizingPlist(plist::Dictionary::new());
    let dict = &mut request.0;
    dict.insert("@HostPlatformInfo".into(), Value::String("mac".into()));
    dict.insert(
        "@VersionInfo".into(),
        Value::String(TSS_CLIENT_VERSION.into()),
    );
    dict.insert(
        "@UUID".into(),
        Value::String(Uuid::new_v4().to_string().to_uppercase()),
    );
    dict.insert("@Cryptex1,Ticket".into(), Value::Boolean(true));
    dict.insert(
        "Cryptex1,ChipID".into(),
        Value::from(parse_u64_field(
            build_identity
                .get("Cryptex1,ChipID")
                .ok_or(DdiError::BadBundle)?,
        )?),
    );
    dict.insert(
        "Cryptex1,ProductClass".into(),
        Value::from(parse_u64_field(
            build_identity
                .get("Cryptex1,ProductClass")
                .ok_or(DdiError::BadBundle)?,
        )?),
    );
    for key in [
        "Cryptex1,Type",
        "Cryptex1,SubType",
        "Cryptex1,UseProductClass",
        "Cryptex1,NonceDomain",
        "Cryptex1,Version",
        "Cryptex1,PreauthorizationVersion",
    ] {
        let value = build_identity.get(key).ok_or(DdiError::BadBundle)?.clone();
        dict.insert(key.into(), value);
    }
    dict.insert("Cryptex1,Nonce".into(), Value::Data(nonce.to_vec()));
    let prod = chip_instance
        .get("img4_chip_cpro")
        .and_then(|v| {
            v.as_boolean()
                .or_else(|| v.as_unsigned_integer().map(|n| n != 0))
        })
        .ok_or(DdiError::InstallFailed)?;
    dict.insert("Cryptex1,ProductionMode".into(), Value::Boolean(prod));
    let mut udid = Secret::new(cryptex1_udid(chip_instance).map_err(|_| DdiError::InstallFailed)?);
    dict.insert("Cryptex1,UDID".into(), Value::Data(udid.to_vec()));
    udid.zeroize();
    dict.insert("Cryptex1,UniqueTagList".into(), Value::Data(Vec::new()));
    let manifest = build_identity
        .get("Manifest")
        .and_then(Value::as_dictionary)
        .ok_or(DdiError::BadBundle)?;
    for (key, entry) in manifest {
        if !key.starts_with("Cryptex1,") {
            continue;
        }
        let Some(entry_dict) = entry.as_dictionary() else {
            continue;
        };
        let personalize = entry_dict
            .get("Info")
            .and_then(Value::as_dictionary)
            .and_then(|info| info.get("Personalize"))
            .and_then(Value::as_boolean)
            .unwrap_or(false);
        if !personalize {
            continue;
        }
        let digest = entry_dict.get("Digest").ok_or(DdiError::BadBundle)?.clone();
        let mut item = plist::Dictionary::new();
        item.insert("Digest".into(), digest);
        dict.insert(key.clone(), Value::Dictionary(item));
    }
    let mut xml = Secret::new(Vec::new());
    plist::to_writer_xml(&mut *xml, &request.0).map_err(|_| DdiError::InstallFailed)?;
    Ok(xml)
}

fn build_ap_tss_xml(
    build_manifest: &plist::Dictionary,
    identifiers: &plist::Dictionary,
    nonce: &[u8],
) -> std::result::Result<Secret, DdiError> {
    let board_id = identifiers
        .get("BoardId")
        .and_then(Value::as_unsigned_integer)
        .ok_or(DdiError::InstallFailed)?;
    let chip_id = identifiers
        .get("ChipID")
        .and_then(Value::as_unsigned_integer)
        .ok_or(DdiError::InstallFailed)?;
    let ecid = identifiers
        .get("UniqueChipID")
        .or_else(|| identifiers.get("ApECID"))
        .and_then(Value::as_unsigned_integer)
        .ok_or(DdiError::InstallFailed)?;
    let build_identity = select_build_identity(build_manifest, board_id, chip_id, None)
        .map_err(|_| DdiError::BadBundle)?;
    let mut request = ZeroizingPlist(plist::Dictionary::new());
    let dict = &mut request.0;
    dict.insert("@HostPlatformInfo".into(), Value::String("mac".into()));
    dict.insert(
        "@VersionInfo".into(),
        Value::String(TSS_CLIENT_VERSION.into()),
    );
    dict.insert(
        "@UUID".into(),
        Value::String(Uuid::new_v4().to_string().to_uppercase()),
    );
    for (key, value) in identifiers {
        if key.starts_with("Ap,") {
            dict.insert(key.clone(), value.clone());
        }
    }
    dict.insert("@ApImg4Ticket".into(), Value::Boolean(true));
    dict.insert("@BBTicket".into(), Value::Boolean(true));
    dict.insert("ApBoardID".into(), Value::from(board_id));
    dict.insert("ApChipID".into(), Value::from(chip_id));
    dict.insert("ApECID".into(), Value::from(ecid));
    dict.insert("ApProductionMode".into(), Value::Boolean(true));
    dict.insert("ApSecurityDomain".into(), Value::from(1u64));
    dict.insert("ApSecurityMode".into(), Value::Boolean(true));
    dict.insert("UID_MODE".into(), Value::Boolean(false));
    dict.insert("ApNonce".into(), Value::Data(nonce.to_vec()));
    dict.insert("SepNonce".into(), Value::Data(vec![0u8; 20]));
    let mut parameters = plist::Dictionary::new();
    parameters.insert("ApProductionMode".into(), Value::Boolean(true));
    parameters.insert("ApSecurityMode".into(), Value::Boolean(true));
    parameters.insert("ApSupportsImg4".into(), Value::Boolean(true));
    let manifest = build_identity
        .get("Manifest")
        .and_then(Value::as_dictionary)
        .ok_or(DdiError::BadBundle)?;
    let ddi_rules = manifest
        .get("LoadableTrustCache")
        .and_then(Value::as_dictionary)
        .and_then(|c| c.get("Info"))
        .and_then(Value::as_dictionary)
        .and_then(|i| i.get("RestoreRequestRules"))
        .and_then(Value::as_array)
        .map(Vec::as_slice);
    for (key, item) in manifest {
        let Some(item_dict) = item.as_dictionary() else {
            continue;
        };
        let Some(info) = item_dict.get("Info").and_then(Value::as_dictionary) else {
            continue;
        };
        if !matches!(item_dict.get("Trusted"), Some(Value::Boolean(true))) {
            continue;
        }
        let mut entry = item_dict.clone();
        entry.remove("Info");
        let rules = ddi_rules.or_else(|| {
            info.get("RestoreRequestRules")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
        });
        if let Some(rules) = rules {
            apply_restore_request_rules(&mut entry, &parameters, rules);
        }
        if !entry.contains_key("Digest") {
            entry.insert("Digest".into(), Value::Data(Vec::new()));
        }
        dict.insert(key.clone(), Value::Dictionary(entry));
    }
    let mut xml = Secret::new(Vec::new());
    plist::to_writer_xml(&mut *xml, &request.0).map_err(|_| DdiError::InstallFailed)?;
    Ok(xml)
}

pub(crate) fn parse_tss_ticket(body: &Secret) -> std::result::Result<Secret, DdiError> {
    let text = std::str::from_utf8(body.as_slice()).map_err(|_| DdiError::TssRejected)?;
    let trimmed = text
        .trim_start_matches("STATUS=0&")
        .trim_start_matches("MESSAGE=");
    if !trimmed.starts_with("SUCCESS") {
        return Err(DdiError::TssRejected);
    }
    let (_, plist_text) = text
        .split_once("REQUEST_STRING=")
        .ok_or(DdiError::TssRejected)?;
    let parsed: plist::Dictionary =
        plist::from_bytes(plist_text.as_bytes()).map_err(|_| DdiError::TssRejected)?;
    let response = ZeroizingPlist(parsed);
    let ticket = response
        .0
        .get("Cryptex1,Ticket")
        .or_else(|| response.0.get("ApImg4Ticket"))
        .and_then(Value::as_data)
        .filter(|bytes| !bytes.is_empty())
        .map(|bytes| Secret::new(bytes.to_vec()))
        .ok_or(DdiError::TssRejected)?;
    Ok(ticket)
}

#[derive(Debug, Clone, Copy)]
pub enum ImageSource<'a> {
    Cache(&'a Path),
    Restore(&'a Path),
}

impl ImageSource<'_> {
    async fn cryptex_assets(self) -> std::result::Result<Cryptex1Assets, DdiError> {
        match self {
            Self::Cache(dir) => load_verified_files(dir)?.into_cryptex_assets(),
            Self::Restore(dir) => {
                let assets = Cryptex1Assets::load(dir)
                    .await
                    .map_err(|_| DdiError::BadBundle)?;
                validate_cryptex_manifest_digests(&assets.build_identity)?;
                Ok(assets)
            }
        }
    }

    fn mounter_files(self) -> std::result::Result<VerifiedDdiFiles, DdiError> {
        match self {
            Self::Cache(dir) => load_verified_files(dir),
            Self::Restore(_) => Err(DdiError::BadBundle),
        }
    }
}

pub async fn ensure_image<P: RsdProvider, T: TssTransport>(
    mut device: LiveDdiBackend<'_, P>,
    tss: &T,
    source: Option<ImageSource<'_>>,
    limit: Deadline,
    stop: &Cancel,
) -> std::result::Result<(), DdiError> {
    if device.has_developer_services() || !(device.has_cryptexd() || device.has_image_mounter()) {
        return Ok(());
    }
    ensure_ddi_mounted(&mut device, tss, APPLE_TSS_HTTPS_URL, source, limit, stop)
        .await
        .map(|_| ())
}

async fn run_budgeted<T>(
    limit: Deadline,
    stop: &Cancel,
    work: impl Future<Output = std::result::Result<T, DdiError>>,
) -> std::result::Result<T, DdiError> {
    limit.check(stop).map_err(DdiError::from)?;
    tokio::select! {
        biased;
        _ = stop.wait() => Err(DdiError::Cancelled),
        _ = limit.elapsed() => Err(DdiError::Expired),
        result = work => {
            limit.check(stop).map_err(DdiError::from)?;
            result
        }
    }
}

pub(crate) async fn ensure_ddi_mounted<B: DdiBackend, T: TssTransport>(
    backend: &mut B,
    tss: &T,
    tss_url: &str,
    source: Option<ImageSource<'_>>,
    deadline: Deadline,
    stop: &Cancel,
) -> std::result::Result<DdiOutcome, DdiError> {
    if backend.has_developer_services() {
        return Ok(DdiOutcome::AlreadyMounted);
    }
    let budget = deadline.cap(DDI_BUDGET_MS);
    if backend.has_cryptexd() {
        if run_budgeted(budget, stop, backend.installed_ddi())
            .await?
            .is_some()
        {
            run_budgeted(budget, stop, backend.rehandshake_rsd()).await?;
            return Ok(DdiOutcome::AlreadyMounted);
        }
        let source = source.ok_or(DdiError::NotConfigured)?;
        validate_tss_url(tss_url)?;
        let cryptex = source.cryptex_assets().await?;
        let chip_instance =
            run_budgeted(budget, stop, backend.read_personalization_identifiers()).await?;
        let domain = cryptex.nonce_domain().map_err(|_| DdiError::BadBundle)?;
        let nonce = run_budgeted(budget, stop, backend.cryptex_nonce(domain)).await?;
        let xml = build_cryptex1_tss_xml(&cryptex.build_identity, &chip_instance.0, &nonce)?;
        drop(chip_instance);
        drop(nonce);
        let response = run_budgeted(budget, stop, tss.post_tss(tss_url, &xml)).await?;
        drop(xml);
        let mut ticket = parse_tss_ticket(&response)?;
        drop(response);
        let properties = cryptex
            .cryptex1_properties()
            .map_err(|_| DdiError::BadBundle)?;
        let request = CryptexInstallRequest::new(
            cryptex.image,
            cryptex.trustcache,
            ticket.to_vec(),
            cryptex.info,
            cryptex.volumehash,
            properties,
        );
        ticket.zeroize();
        run_budgeted(budget, stop, backend.install_cryptex(request)).await?;
        let verified = run_budgeted(budget, stop, backend.installed_ddi()).await?;
        if verified.is_none() {
            return Err(DdiError::InstallFailed);
        }
        run_budgeted(budget, stop, backend.rehandshake_rsd()).await?;
        if !backend.has_developer_services() {
            return Err(DdiError::RehandshakeFailed);
        }
        return Ok(DdiOutcome::MountedCryptex);
    }
    if backend.has_image_mounter() {
        if run_budgeted(budget, stop, backend.mounter_is_mounted()).await? {
            run_budgeted(budget, stop, backend.rehandshake_rsd()).await?;
            return Ok(DdiOutcome::AlreadyMounted);
        }
        let source = source.ok_or(DdiError::NotConfigured)?;
        validate_tss_url(tss_url)?;
        let files = source.mounter_files()?;
        let digest = Sha384::digest(&files.image);
        let ticket = if let Some(cached) =
            run_budgeted(budget, stop, backend.mounter_query_manifest(&digest)).await?
        {
            cached
        } else {
            let identifiers =
                run_budgeted(budget, stop, backend.mounter_personalization_identifiers()).await?;
            let nonce = run_budgeted(budget, stop, backend.mounter_nonce()).await?;
            let xml = build_ap_tss_xml(&files.manifest, &identifiers.0, &nonce)?;
            drop(identifiers);
            drop(nonce);
            let response = run_budgeted(budget, stop, tss.post_tss(tss_url, &xml)).await?;
            drop(xml);
            let parsed = parse_tss_ticket(&response)?;
            drop(response);
            parsed
        };
        let info_plist = plist::from_bytes::<Value>(&files.info).ok();
        run_budgeted(
            budget,
            stop,
            backend.mounter_upload_and_mount(&files.image, ticket, files.trustcache, info_plist),
        )
        .await?;
        run_budgeted(budget, stop, backend.rehandshake_rsd()).await?;
        if !backend.has_developer_services() {
            return Err(DdiError::RehandshakeFailed);
        }
        return Ok(DdiOutcome::MountedPersonalized);
    }
    Err(DdiError::NotConfigured)
}

#[cfg(test)]
mod tests;
