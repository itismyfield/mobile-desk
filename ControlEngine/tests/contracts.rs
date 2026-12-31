use std::{fs, path::Path, process::Command};

#[test]
fn c11_abi_compiles() {
    let result = Command::new("cc")
        .args([
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Iinclude",
            "-fsyntax-only",
            "tests/abi.c",
            "include/mobile_desk_control.h",
        ])
        .status()
        .unwrap();
    assert!(result.success());
}

#[test]
fn pinned_public_archive_and_features() {
    let lock = include_str!("../Cargo.lock");
    let name = lock
        .split("[[package]]")
        .find(|item| item.contains("name = \"idevice\""))
        .unwrap();
    assert!(name.contains("version = \"0.1.69\""));
    assert!(name.contains("68b0583db774e64dc2395a5a701ca001937ce43581f46c83de1d62a61d3da156"));
    assert!(!lock.contains("aws-lc"));
    let manifest = include_str!("../Cargo.toml");
    let line = manifest
        .lines()
        .find(|line| line.starts_with("idevice = "))
        .unwrap();
    for mandatory in [
        "=0.1.69",
        "default-features = false",
        "core_device",
        "display_stream",
        "ring",
        "remote_pairing",
        "rsd",
        "tunnel_tcp_stack",
        "dvt",
        "cryptexd",
        "tss",
        "mobile_image_mounter",
    ] {
        assert!(line.contains(mandatory))
    }
    assert!(!manifest.contains("[patch"));
}

fn check_files(dir: &Path) {
    for item in fs::read_dir(dir).unwrap() {
        let path = item.unwrap().path();
        if path.is_dir() {
            check_files(&path);
            continue;
        }
        if path.extension().is_none_or(|e| e != "rs") {
            continue;
        }
        let bytes = fs::read(&path).unwrap();
        if path
            .file_name()
            .unwrap()
            .as_encoded_bytes()
            .starts_with(b"._")
            && bytes.starts_with(b"\x00\x05\x16\x07\x00\x02\x00\x00")
        {
            continue;
        }
        let source = std::str::from_utf8(&bytes).unwrap();
        let code: String = source.chars().filter(|ch| !ch.is_whitespace()).collect();
        for banned in [
            ".connect(",
            ".pair(",
            "RemotePairingClient::connect",
            "::connect::<",
            "get_with_policy(",
            "pasteboard.get(",
            "resolve_raw(",
            "println!(",
            "dbg!(",
            "trace!(",
            "debug!(",
            "info!(",
            "warn!(",
            "error!(",
        ] {
            assert!(!code.contains(banned), "{}", path.display());
        }
        for line in source.lines() {
            let line = line.trim_start();
            assert!(!line.starts_with("//") || line.starts_with("// SAFETY: "));
            assert!(!line.contains("/*"));
        }
    }
}

#[test]
fn no_automatic_pairing_or_payload_logging() {
    check_files(Path::new("src"));
    assert_eq!(
        tracing::level_filters::STATIC_MAX_LEVEL,
        tracing::level_filters::LevelFilter::OFF
    );
}
