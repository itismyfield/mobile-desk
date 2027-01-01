use super::*;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use std::{
    process::Command,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};
use tokio_rustls::TlsAcceptor;

const TEST_ECID: u64 = 0x0011_2233_4455_6677;
const TEST_CHIP_ID: u64 = 0x8120;
const TEST_BOARD_ID: u64 = 0x04;
const TEST_NONCE: [u8; 32] = [0xAB; 32];
const TEST_TICKET: &[u8] = b"IM4M-SIGNED-TEST-TICKET-BYTES";

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!("md-ddi-{label}-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&path).unwrap();
        Self { path }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn sample_build_manifest(include_cryptex: bool) -> Vec<u8> {
    let digest48 = vec![0x42u8; 48];
    let mut identities = Vec::new();

    if include_cryptex {
        let mut cryptex_manifest = plist::Dictionary::new();
        for (key, path, personalize) in [
            ("Cryptex1,GenericDmg", "090-00001.dmg", false),
            (
                "Cryptex1,GenericTrustCache",
                "090-00001.dmg.trustcache",
                true,
            ),
            (
                "Cryptex1,CryptexInfoPlist",
                "090-00001.dmg.cryptex_info",
                true,
            ),
            ("Cryptex1,GenericVolume", "090-00001.dmg.root_hash", true),
        ] {
            let mut info = plist::Dictionary::new();
            info.insert("Path".into(), Value::String(path.into()));
            info.insert("Personalize".into(), Value::Boolean(personalize));
            let mut entry = plist::Dictionary::new();
            entry.insert("Info".into(), Value::Dictionary(info));
            if personalize {
                entry.insert("Digest".into(), Value::Data(digest48.clone()));
            }
            cryptex_manifest.insert(key.into(), Value::Dictionary(entry));
        }

        let mut cryptex_info = plist::Dictionary::new();
        cryptex_info.insert(
            "Variant".into(),
            Value::String("iOS Developer Disk Image Cryptex".into()),
        );

        let mut cryptex_identity = plist::Dictionary::new();
        cryptex_identity.insert("Info".into(), Value::Dictionary(cryptex_info));
        cryptex_identity.insert("Cryptex1,ChipID".into(), Value::from(0x0001_0000u64));
        cryptex_identity.insert("Cryptex1,ProductClass".into(), Value::from(0x0002u64));
        cryptex_identity.insert("Cryptex1,Type".into(), Value::String("Cryptex".into()));
        cryptex_identity.insert("Cryptex1,SubType".into(), Value::from(1u64));
        cryptex_identity.insert("Cryptex1,UseProductClass".into(), Value::Boolean(true));
        cryptex_identity.insert("Cryptex1,NonceDomain".into(), Value::from(2u64));
        cryptex_identity.insert("Cryptex1,Version".into(), Value::String("27.0.0".into()));
        cryptex_identity.insert(
            "Cryptex1,PreauthorizationVersion".into(),
            Value::String("27.0.0".into()),
        );
        cryptex_identity.insert("Manifest".into(), Value::Dictionary(cryptex_manifest));
        identities.push(Value::Dictionary(cryptex_identity));
    }

    let mut ap_tc_info = plist::Dictionary::new();
    ap_tc_info.insert(
        "Path".into(),
        Value::String("090-00001.dmg.trustcache".into()),
    );
    ap_tc_info.insert("RestoreRequestRules".into(), Value::Array(vec![]));
    let mut ap_tc = plist::Dictionary::new();
    ap_tc.insert("Info".into(), Value::Dictionary(ap_tc_info));
    ap_tc.insert("Trusted".into(), Value::Boolean(true));
    ap_tc.insert("Digest".into(), Value::Data(digest48));
    let mut ap_manifest = plist::Dictionary::new();
    ap_manifest.insert("LoadableTrustCache".into(), Value::Dictionary(ap_tc));
    let mut ap_identity = plist::Dictionary::new();
    ap_identity.insert(
        "ApBoardID".into(),
        Value::String(format!("0x{TEST_BOARD_ID:x}")),
    );
    ap_identity.insert(
        "ApChipID".into(),
        Value::String(format!("0x{TEST_CHIP_ID:x}")),
    );
    ap_identity.insert("Manifest".into(), Value::Dictionary(ap_manifest));
    identities.push(Value::Dictionary(ap_identity));

    let mut root = plist::Dictionary::new();
    root.insert("BuildIdentities".into(), Value::Array(identities));
    let mut out = Vec::new();
    plist::to_writer_xml(&mut out, &Value::Dictionary(root)).unwrap();
    out
}

fn write_sample_bundle(dir: &Path, include_cryptex: bool) {
    let manifest = sample_build_manifest(include_cryptex);
    let image = b"MOCK-DDI-IMAGE-DATA".to_vec();
    let trustcache = b"MOCK-TRUSTCACHE-DATA".to_vec();
    let mut info_dict = plist::Dictionary::new();
    info_dict.insert(
        "CFBundleIdentifier".into(),
        Value::String(DDI_IDENTIFIER.into()),
    );
    let mut info = Vec::new();
    plist::to_writer_xml(&mut info, &Value::Dictionary(info_dict)).unwrap();
    let root_hash = b"MOCK-ROOT-HASH-DATA".to_vec();

    let files: [(&str, &str, &[u8]); 5] = [
        ("build_manifest", "BuildManifest.plist", &manifest),
        ("image", "090-00001.dmg", &image),
        ("trustcache", "090-00001.dmg.trustcache", &trustcache),
        ("cryptex_info", "090-00001.dmg.cryptex_info", &info),
        ("root_hash", "090-00001.dmg.root_hash", &root_hash),
    ];

    let mut entries = Vec::new();
    for (role, path, bytes) in files {
        std::fs::write(dir.join(path), bytes).unwrap();
        entries.push(serde_json::json!({
            "role": role,
            "path": path,
            "sha256": sha256_hex(bytes)
        }));
    }
    let index = serde_json::json!({
        "version": 1,
        "os_version": "27.0.0-24A100",
        "files": entries
    });
    std::fs::write(
        dir.join(CACHE_INDEX_FILE),
        serde_json::to_vec_pretty(&index).unwrap(),
    )
    .unwrap();
}

fn generate_ephemeral_tls_cert(
    dir: &Path,
) -> (
    CertificateDer<'static>,
    CertificateDer<'static>,
    PrivateKeyDer<'static>,
) {
    let ca_key = dir.join("ca.key");
    let ca_cert = dir.join("ca.pem");
    let leaf_key = dir.join("leaf.key");
    let leaf_csr = dir.join("leaf.csr");
    let leaf_cert = dir.join("leaf.pem");
    let ext_cfg = dir.join("ext.cnf");
    let ca_cfg = dir.join("ca.cnf");
    std::fs::write(
        &ca_cfg,
        "[req]\ndistinguished_name=dn\nx509_extensions=ca\n[dn]\n[ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n",
    )
    .unwrap();
    std::fs::write(
        &ext_cfg,
        "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n",
    )
    .unwrap();
    let run = |args: &[&str]| {
        let status = Command::new("openssl")
            .args(args)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(status.success());
    };
    run(&[
        "req",
        "-x509",
        "-sha256",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-pkeyopt",
        "ec_param_enc:named_curve",
        "-nodes",
        "-keyout",
        ca_key.to_str().unwrap(),
        "-out",
        ca_cert.to_str().unwrap(),
        "-days",
        "1",
        "-subj",
        "/CN=MobileDeskTestCA",
        "-config",
        ca_cfg.to_str().unwrap(),
    ]);
    run(&[
        "req",
        "-new",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-pkeyopt",
        "ec_param_enc:named_curve",
        "-nodes",
        "-keyout",
        leaf_key.to_str().unwrap(),
        "-out",
        leaf_csr.to_str().unwrap(),
        "-subj",
        "/CN=localhost",
        "-config",
        ca_cfg.to_str().unwrap(),
    ]);
    run(&[
        "x509",
        "-req",
        "-sha256",
        "-in",
        leaf_csr.to_str().unwrap(),
        "-CA",
        ca_cert.to_str().unwrap(),
        "-CAkey",
        ca_key.to_str().unwrap(),
        "-CAcreateserial",
        "-out",
        leaf_cert.to_str().unwrap(),
        "-days",
        "1",
        "-extfile",
        ext_cfg.to_str().unwrap(),
    ]);
    let root = CertificateDer::from_pem_file(&ca_cert).unwrap();
    let leaf = CertificateDer::from_pem_file(&leaf_cert).unwrap();
    let key = PrivateKeyDer::from_pem_file(&leaf_key).unwrap();
    (root, leaf, key)
}

#[derive(Clone)]
enum MockTssMode {
    AcceptCryptex,
    AcceptCryptexChunked,
    AcceptAp,
    Redirect307,
    RejectLeakingIds,
    Stall,
}

struct MockHttpsTssServer {
    url: String,
    cert: CertificateDer<'static>,
    calls: Arc<AtomicUsize>,
    last_body: Arc<Mutex<Option<Vec<u8>>>>,
    handle: tokio::task::JoinHandle<()>,
    _cert_dir: TempDir,
}

impl Drop for MockHttpsTssServer {
    fn drop(&mut self) {
        self.handle.abort();
    }
}

impl MockHttpsTssServer {
    async fn start(mode: MockTssMode) -> Self {
        let cert_dir = TempDir::new("tls");
        let (root_cert, leaf_cert, key) = generate_ephemeral_tls_cert(&cert_dir.path);
        let server_cfg = rustls::ServerConfig::builder_with_provider(ring_crypto_provider())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![leaf_cert, root_cert.clone()], key)
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_cfg));
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let calls = Arc::new(AtomicUsize::new(0));
        let last_body = Arc::new(Mutex::new(None));
        let calls_ref = calls.clone();
        let body_ref = last_body.clone();
        let handle = tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let acceptor = acceptor.clone();
                let mode = mode.clone();
                let calls = calls_ref.clone();
                let last_body = body_ref.clone();
                tokio::spawn(async move {
                    let Ok(mut tls) = acceptor.accept(tcp).await else {
                        return;
                    };
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 4096];
                    let head_end = loop {
                        let Ok(n) = tls.read(&mut tmp).await else {
                            return;
                        };
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break pos;
                        }
                    };
                    let header_text = String::from_utf8_lossy(&buf[..head_end]);
                    let content_len = header_text
                        .lines()
                        .find_map(|line| {
                            let (k, v) = line.split_once(':')?;
                            k.eq_ignore_ascii_case("content-length")
                                .then(|| v.trim().parse::<usize>().ok())
                                .flatten()
                        })
                        .unwrap_or(0);
                    while buf.len() < head_end + 4 + content_len {
                        let Ok(n) = tls.read(&mut tmp).await else {
                            return;
                        };
                        if n == 0 {
                            break;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                    }
                    let req_body = buf[head_end + 4..].to_vec();
                    calls.fetch_add(1, Ordering::SeqCst);
                    *last_body.lock().unwrap() = Some(req_body);
                    let http = match mode {
                        MockTssMode::Stall => {
                            tokio::time::sleep(Duration::from_secs(30)).await;
                            return;
                        }
                        MockTssMode::Redirect307 => {
                            let target =
                                format!("{}127.0.0.1:80/downgrade", concat!("http:", "/", "/"));
                            format!(
                                "HTTP/1.1 307 Temporary Redirect\r\nLocation: {target}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            )
                        }
                        MockTssMode::RejectLeakingIds => {
                            let body = format!(
                                "STATUS=94&MESSAGE=This device isn't eligible ECID={TEST_ECID:016X} CHIP={TEST_CHIP_ID:X} NONCE=ABABABAB"
                            );
                            format!(
                                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                body.len(),
                                body
                            )
                        }
                        MockTssMode::AcceptCryptex | MockTssMode::AcceptCryptexChunked => {
                            let mut resp = plist::Dictionary::new();
                            resp.insert(
                                "Cryptex1,Ticket".into(),
                                Value::Data(TEST_TICKET.to_vec()),
                            );
                            let mut xml = Vec::new();
                            plist::to_writer_xml(&mut xml, &Value::Dictionary(resp)).unwrap();
                            let body = format!(
                                "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING={}",
                                String::from_utf8(xml).unwrap()
                            );
                            if matches!(mode, MockTssMode::AcceptCryptexChunked) {
                                let mid = body.len() / 2;
                                let (a, b) = body.split_at(mid);
                                format!(
                                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{}\r\n{:x}\r\n{}\r\n0\r\n\r\n",
                                    a.len(),
                                    a,
                                    b.len(),
                                    b
                                )
                            } else {
                                format!(
                                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                    body.len(),
                                    body
                                )
                            }
                        }
                        MockTssMode::AcceptAp => {
                            let mut resp = plist::Dictionary::new();
                            resp.insert("ApImg4Ticket".into(), Value::Data(TEST_TICKET.to_vec()));
                            let mut xml = Vec::new();
                            plist::to_writer_xml(&mut xml, &Value::Dictionary(resp)).unwrap();
                            let body = format!(
                                "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING={}",
                                String::from_utf8(xml).unwrap()
                            );
                            format!(
                                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                body.len(),
                                body
                            )
                        }
                    };
                    let _ = tls.write_all(http.as_bytes()).await;
                    let _ = tls.flush().await;
                    let _ = tls.shutdown().await;
                });
            }
        });
        Self {
            url: format!(
                "{}127.0.0.1:{port}/TSS/controller?action=2",
                concat!("https:", "/", "/")
            ),
            cert: root_cert,
            calls,
            last_body,
            handle,
            _cert_dir: cert_dir,
        }
    }

    fn transport(&self) -> HttpsTssTransport {
        let mut roots = rustls::RootCertStore::empty();
        roots.add(self.cert.clone()).unwrap();
        HttpsTssTransport::with_roots(roots).unwrap()
    }
}

struct MockDdiBackend {
    dev_services: bool,
    cryptexd: bool,
    mounter: bool,
    installed: bool,
    host_uuid: Uuid,
    rehandshake_uuids: Vec<Uuid>,
    installed_requests: Vec<CryptexInstallRequest>,
    mounter_mounted: bool,
    cryptexd_queries: usize,
    mounter_uploads: usize,
}

impl MockDdiBackend {
    fn new(host_uuid: Uuid) -> Self {
        Self {
            dev_services: false,
            cryptexd: true,
            mounter: false,
            installed: false,
            host_uuid,
            rehandshake_uuids: Vec::new(),
            installed_requests: Vec::new(),
            mounter_mounted: false,
            cryptexd_queries: 0,
            mounter_uploads: 0,
        }
    }
}

impl DdiBackend for MockDdiBackend {
    fn has_developer_services(&self) -> bool {
        self.dev_services
    }

    fn has_cryptexd(&self) -> bool {
        self.cryptexd
    }

    fn has_image_mounter(&self) -> bool {
        self.mounter
    }

    async fn installed_ddi(&mut self) -> std::result::Result<Option<InstalledCryptex>, DdiError> {
        self.cryptexd_queries += 1;
        Ok(self.installed.then(|| InstalledCryptex {
            identifier: DDI_IDENTIFIER.into(),
            version: "27.0.0".into(),
        }))
    }

    async fn read_personalization_identifiers(
        &mut self,
    ) -> std::result::Result<ZeroizingPlist, DdiError> {
        let mut dict = plist::Dictionary::new();
        dict.insert("img4_chip_chip".into(), Value::from(TEST_CHIP_ID));
        dict.insert("img4_chip_ecid".into(), Value::from(TEST_ECID));
        dict.insert("img4_chip_bord".into(), Value::from(TEST_BOARD_ID));
        dict.insert("img4_chip_cpro".into(), Value::Boolean(true));
        Ok(ZeroizingPlist(dict))
    }

    async fn cryptex_nonce(&mut self, domain_handle: u64) -> std::result::Result<Secret, DdiError> {
        assert_eq!(domain_handle, 2);
        Ok(Secret::new(TEST_NONCE.to_vec()))
    }

    async fn install_cryptex(
        &mut self,
        request: CryptexInstallRequest,
    ) -> std::result::Result<(), DdiError> {
        assert_eq!(request.im4m, TEST_TICKET);
        self.installed_requests.push(request);
        self.installed = true;
        Ok(())
    }

    async fn mounter_is_mounted(&mut self) -> std::result::Result<bool, DdiError> {
        Ok(self.mounter_mounted)
    }

    async fn mounter_query_manifest(
        &mut self,
        _image_sha384: &[u8],
    ) -> std::result::Result<Option<Secret>, DdiError> {
        Ok(None)
    }

    async fn mounter_personalization_identifiers(
        &mut self,
    ) -> std::result::Result<ZeroizingPlist, DdiError> {
        let mut dict = plist::Dictionary::new();
        dict.insert("BoardId".into(), Value::from(TEST_BOARD_ID));
        dict.insert("ChipID".into(), Value::from(TEST_CHIP_ID));
        dict.insert("UniqueChipID".into(), Value::from(TEST_ECID));
        Ok(ZeroizingPlist(dict))
    }

    async fn mounter_nonce(&mut self) -> std::result::Result<Secret, DdiError> {
        Ok(Secret::new(TEST_NONCE.to_vec()))
    }

    async fn mounter_upload_and_mount(
        &mut self,
        _image: &[u8],
        ticket: Secret,
        _trustcache: Vec<u8>,
        _info_plist: Option<Value>,
    ) -> std::result::Result<(), DdiError> {
        assert_eq!(ticket.as_slice(), TEST_TICKET);
        self.mounter_uploads += 1;
        self.mounter_mounted = true;
        Ok(())
    }

    async fn rehandshake_rsd(&mut self) -> std::result::Result<(), DdiError> {
        self.rehandshake_uuids.push(self.host_uuid);
        if self.installed || self.mounter_mounted {
            self.dev_services = true;
        }
        Ok(())
    }
}

fn assert_no_sensitive_leak(detail: &str) {
    let lower = detail.to_ascii_lowercase();
    for forbidden in [
        "0011223344556677",
        "11223344556677",
        "8120",
        "ababab",
        "ecid",
        "chipid",
        "nonce",
        "im4m",
    ] {
        assert!(!lower.contains(forbidden), "leaked {forbidden} in {detail}");
    }
}

#[test]
fn apple_tss_endpoint_and_root_ca_store_are_valid_https() {
    assert_eq!(
        APPLE_TSS_HTTPS_URL,
        concat!("https:", "/", "/", "gs.apple.com/TSS/controller?action=2")
    );
    assert_eq!(validate_tss_url(APPLE_TSS_HTTPS_URL), Ok(()));
    let (roots, apple_count) = apple_root_cert_store().unwrap();
    assert_eq!(apple_count, 3);
    assert!(roots.len() > webpki_roots::TLS_SERVER_ROOTS.len());
    assert!(HttpsTssTransport::apple().is_ok());
}

#[tokio::test]
async fn already_mounted_ddi_makes_zero_tss_calls() {
    let server = MockHttpsTssServer::start(MockTssMode::AcceptCryptex).await;
    let transport = server.transport();
    let stop = Cancel::default();
    let host_uuid = Uuid::new_v4();

    let mut backend = MockDdiBackend::new(host_uuid);
    backend.dev_services = true;
    let outcome = ensure_ddi_mounted(
        &mut backend,
        &transport,
        &server.url,
        None,
        Deadline::after(5_000_000_000),
        &stop,
    )
    .await
    .unwrap();
    assert_eq!(outcome, DdiOutcome::AlreadyMounted);
    assert_eq!(server.calls.load(Ordering::SeqCst), 0);
    assert_eq!(backend.cryptexd_queries, 0);
    assert!(backend.rehandshake_uuids.is_empty());

    let mut cryptex_already = MockDdiBackend::new(host_uuid);
    cryptex_already.installed = true;
    let outcome = ensure_ddi_mounted(
        &mut cryptex_already,
        &transport,
        &server.url,
        None,
        Deadline::after(5_000_000_000),
        &stop,
    )
    .await
    .unwrap();
    assert_eq!(outcome, DdiOutcome::AlreadyMounted);
    assert_eq!(server.calls.load(Ordering::SeqCst), 0);
    assert_eq!(cryptex_already.rehandshake_uuids, vec![host_uuid]);
    assert!(cryptex_already.dev_services);
}

#[tokio::test]
async fn unmounted_ddi_uses_real_https_transport_and_chunked_encoding() {
    for mode in [
        MockTssMode::AcceptCryptex,
        MockTssMode::AcceptCryptexChunked,
    ] {
        let bundle_dir = TempDir::new("bundle");
        write_sample_bundle(&bundle_dir.path, true);
        let server = MockHttpsTssServer::start(mode).await;
        let transport = server.transport();
        let stop = Cancel::default();
        let host_uuid = Uuid::new_v4();
        let mut backend = MockDdiBackend::new(host_uuid);

        let outcome = ensure_ddi_mounted(
            &mut backend,
            &transport,
            &server.url,
            Some(ImageSource::Cache(&bundle_dir.path)),
            Deadline::after(10_000_000_000),
            &stop,
        )
        .await
        .unwrap();

        assert_eq!(outcome, DdiOutcome::MountedCryptex);
        assert_eq!(server.calls.load(Ordering::SeqCst), 1);
        assert_eq!(backend.installed_requests.len(), 1);
        assert_eq!(backend.installed_requests[0].image, b"MOCK-DDI-IMAGE-DATA");
        assert_eq!(
            backend.installed_requests[0].trustcache,
            b"MOCK-TRUSTCACHE-DATA"
        );
        assert_eq!(
            backend.installed_requests[0].volumehash,
            b"MOCK-ROOT-HASH-DATA"
        );
        assert_eq!(backend.rehandshake_uuids, vec![host_uuid]);
        assert!(backend.dev_services);

        let req_bytes = server.last_body.lock().unwrap().clone().unwrap();
        let req_plist: plist::Dictionary = plist::from_bytes(&req_bytes).unwrap();
        assert_eq!(
            req_plist
                .get("@Cryptex1,Ticket")
                .and_then(Value::as_boolean),
            Some(true)
        );
        let mut expected_udid = TEST_CHIP_ID.to_be_bytes().to_vec();
        expected_udid.extend_from_slice(&TEST_ECID.to_be_bytes());
        assert_eq!(
            req_plist.get("Cryptex1,UDID").and_then(Value::as_data),
            Some(expected_udid.as_slice())
        );
        assert_eq!(
            req_plist.get("Cryptex1,Nonce").and_then(Value::as_data),
            Some(TEST_NONCE.as_slice())
        );
        assert!(req_plist.contains_key("Cryptex1,GenericTrustCache"));
        assert!(req_plist.contains_key("Cryptex1,CryptexInfoPlist"));
        assert!(req_plist.contains_key("Cryptex1,GenericVolume"));
        assert!(!req_plist.contains_key("Cryptex1,GenericDmg"));
    }
}

#[tokio::test]
async fn restore_folder_from_xcode_mounts_without_a_cache_index() {
    let folder = TempDir::new("restore");
    write_sample_bundle(&folder.path, true);
    std::fs::remove_file(folder.path.join(CACHE_INDEX_FILE)).unwrap();
    let server = MockHttpsTssServer::start(MockTssMode::AcceptCryptex).await;
    let transport = server.transport();
    let stop = Cancel::default();
    let mount = async |backend: &mut MockDdiBackend, source| {
        let limit = Deadline::after(10_000_000_000);
        ensure_ddi_mounted(backend, &transport, &server.url, Some(source), limit, &stop).await
    };

    let mut backend = MockDdiBackend::new(Uuid::new_v4());
    let result = mount(&mut backend, ImageSource::Cache(&folder.path)).await;
    assert_eq!(result, Err(DdiError::BadBundle));
    assert_eq!(server.calls.load(Ordering::SeqCst), 0);

    let result = mount(&mut backend, ImageSource::Restore(&folder.path)).await;
    assert_eq!(result, Ok(DdiOutcome::MountedCryptex));
    assert_eq!(server.calls.load(Ordering::SeqCst), 1);
    let sent = &backend.installed_requests[0];
    assert_eq!(sent.image, b"MOCK-DDI-IMAGE-DATA");
    assert_eq!(sent.trustcache, b"MOCK-TRUSTCACHE-DATA");
    assert_eq!(sent.volumehash, b"MOCK-ROOT-HASH-DATA");

    let mut mounter = MockDdiBackend::new(Uuid::new_v4());
    (mounter.cryptexd, mounter.mounter) = (false, true);
    let result = mount(&mut mounter, ImageSource::Restore(&folder.path)).await;
    assert_eq!(result, Err(DdiError::BadBundle));

    std::fs::remove_file(folder.path.join("090-00001.dmg.trustcache")).unwrap();
    let mut backend = MockDdiBackend::new(Uuid::new_v4());
    let result = mount(&mut backend, ImageSource::Restore(&folder.path)).await;
    assert_eq!(result, Err(DdiError::BadBundle));
    assert!(backend.installed_requests.is_empty());
    assert_eq!(server.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn image_mounter_fallback_mounts_non_cryptex_bundle_when_cryptexd_absent() {
    let bundle_dir = TempDir::new("mounter");
    write_sample_bundle(&bundle_dir.path, false);
    let server = MockHttpsTssServer::start(MockTssMode::AcceptAp).await;
    let transport = server.transport();
    let stop = Cancel::default();
    let host_uuid = Uuid::new_v4();
    let mut backend = MockDdiBackend::new(host_uuid);
    backend.cryptexd = false;
    backend.mounter = true;

    let outcome = ensure_ddi_mounted(
        &mut backend,
        &transport,
        &server.url,
        Some(ImageSource::Cache(&bundle_dir.path)),
        Deadline::after(10_000_000_000),
        &stop,
    )
    .await
    .unwrap();

    assert_eq!(outcome, DdiOutcome::MountedPersonalized);
    assert_eq!(server.calls.load(Ordering::SeqCst), 1);
    assert_eq!(backend.mounter_uploads, 1);
    assert_eq!(backend.rehandshake_uuids, vec![host_uuid]);
    assert!(backend.dev_services);
}

#[tokio::test]
async fn rejects_plaintext_http_and_307_redirect_without_following() {
    let bundle_dir = TempDir::new("insecure");
    write_sample_bundle(&bundle_dir.path, true);
    let accept_server = MockHttpsTssServer::start(MockTssMode::AcceptCryptex).await;
    let stop = Cancel::default();

    for bad in [
        concat!("http:", "/", "/", "gs.apple.com/TSS/controller?action=2"),
        concat!("http:", "/", "/", "127.0.0.1:443/TSS/controller?action=2"),
        concat!(
            "https:",
            "/",
            "/",
            "user:pass@gs.apple.com/TSS/controller?action=2"
        ),
        concat!(
            "https:",
            "/",
            "/",
            "gs.apple.com/TSS/controller?action=2#frag"
        ),
    ] {
        assert_eq!(validate_tss_url(bad), Err(DdiError::InsecureEndpoint));
        let mut backend = MockDdiBackend::new(Uuid::new_v4());
        let err = ensure_ddi_mounted(
            &mut backend,
            &accept_server.transport(),
            bad,
            Some(ImageSource::Cache(&bundle_dir.path)),
            Deadline::after(5_000_000_000),
            &stop,
        )
        .await
        .unwrap_err();
        assert_eq!(err, DdiError::InsecureEndpoint);
        assert_eq!(err.status(), Status::Invalid);
        assert_no_sensitive_leak(err.detail());
    }
    assert_eq!(accept_server.calls.load(Ordering::SeqCst), 0);

    let redirect_server = MockHttpsTssServer::start(MockTssMode::Redirect307).await;
    let mut redirect_backend = MockDdiBackend::new(Uuid::new_v4());
    let err = ensure_ddi_mounted(
        &mut redirect_backend,
        &redirect_server.transport(),
        &redirect_server.url,
        Some(ImageSource::Cache(&bundle_dir.path)),
        Deadline::after(5_000_000_000),
        &stop,
    )
    .await
    .unwrap_err();
    assert_eq!(err, DdiError::TssRejected);
    assert_eq!(redirect_server.calls.load(Ordering::SeqCst), 1);
    assert!(redirect_backend.installed_requests.is_empty());
    assert_no_sensitive_leak(err.detail());
}

#[tokio::test]
async fn tss_rejection_tampered_digest_timeout_and_cancel_never_leak_identifiers() {
    let bundle_dir = TempDir::new("faults");
    write_sample_bundle(&bundle_dir.path, true);

    let reject_server = MockHttpsTssServer::start(MockTssMode::RejectLeakingIds).await;
    let mut backend = MockDdiBackend::new(Uuid::new_v4());
    let err = ensure_ddi_mounted(
        &mut backend,
        &reject_server.transport(),
        &reject_server.url,
        Some(ImageSource::Cache(&bundle_dir.path)),
        Deadline::after(5_000_000_000),
        &Cancel::default(),
    )
    .await
    .unwrap_err();
    assert_eq!(err, DdiError::TssRejected);
    assert_eq!(err.status(), Status::Protocol);
    assert_eq!(err.detail(), "ddi_tss_rejected");
    assert_no_sensitive_leak(err.detail());
    assert!(backend.installed_requests.is_empty());

    let stall_server = MockHttpsTssServer::start(MockTssMode::Stall).await;
    let mut timeout_backend = MockDdiBackend::new(Uuid::new_v4());
    let err = ensure_ddi_mounted(
        &mut timeout_backend,
        &stall_server.transport(),
        &stall_server.url,
        Some(ImageSource::Cache(&bundle_dir.path)),
        Deadline::after(120_000_000),
        &Cancel::default(),
    )
    .await
    .unwrap_err();
    assert_eq!(err, DdiError::Expired);
    assert_eq!(err.status(), Status::Expired);
    assert_no_sensitive_leak(err.detail());

    let cancel = Arc::new(Cancel::default());
    let trigger = cancel.clone();
    let cancelled_flag = Arc::new(AtomicBool::new(false));
    let flag_ref = cancelled_flag.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(60)).await;
        trigger.cancel();
        flag_ref.store(true, Ordering::SeqCst);
    });
    let mut cancel_backend = MockDdiBackend::new(Uuid::new_v4());
    let err = ensure_ddi_mounted(
        &mut cancel_backend,
        &stall_server.transport(),
        &stall_server.url,
        Some(ImageSource::Cache(&bundle_dir.path)),
        Deadline::after(5_000_000_000),
        &cancel,
    )
    .await
    .unwrap_err();
    assert_eq!(err, DdiError::Cancelled);
    assert_eq!(err.status(), Status::Cancelled);
    assert!(cancelled_flag.load(Ordering::SeqCst));
    assert_no_sensitive_leak(err.detail());

    let tampered_dir = TempDir::new("tampered");
    write_sample_bundle(&tampered_dir.path, true);
    std::fs::write(tampered_dir.path.join("090-00001.dmg"), b"TAMPERED-BYTES").unwrap();
    let accept_server = MockHttpsTssServer::start(MockTssMode::AcceptCryptex).await;
    let mut tampered_backend = MockDdiBackend::new(Uuid::new_v4());
    let err = ensure_ddi_mounted(
        &mut tampered_backend,
        &accept_server.transport(),
        &accept_server.url,
        Some(ImageSource::Cache(&tampered_dir.path)),
        Deadline::after(5_000_000_000),
        &Cancel::default(),
    )
    .await
    .unwrap_err();
    assert_eq!(err, DdiError::TamperedDigest);
    assert_eq!(err.status(), Status::Protocol);
    assert_eq!(err.detail(), "ddi_digest_mismatch");
    assert_eq!(accept_server.calls.load(Ordering::SeqCst), 0);
    assert!(tampered_backend.installed_requests.is_empty());
    assert_no_sensitive_leak(err.detail());
}

#[test]
fn zeroizing_plist_clears_identifiers_and_ticket_bytes() {
    let mut dict = plist::Dictionary::new();
    dict.insert("img4_chip_ecid".into(), Value::from(TEST_ECID));
    dict.insert("img4_chip_chip".into(), Value::from(TEST_CHIP_ID));
    dict.insert("Cryptex1,Nonce".into(), Value::Data(TEST_NONCE.to_vec()));
    dict.insert("Cryptex1,Ticket".into(), Value::Data(TEST_TICKET.to_vec()));
    zeroize_plist_dict(&mut dict);
    assert!(dict.is_empty());
}
