use std::fs;
use std::path::Path;

fn check_source(dir: &Path) {
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            check_source(&path);
            continue;
        }
        if path.extension().is_none_or(|e| e != "rs") {
            continue;
        }
        let source = fs::read_to_string(&path).unwrap();
        for prefix in ["/Users/", "/home/"] {
            assert!(
                !source
                    .split(prefix)
                    .skip(1)
                    .any(|tail| tail.starts_with(char::is_alphanumeric)),
                "local account path in {}",
                path.display()
            );
        }
        for marker in [
            concat!("-----BEGIN ", "PRIVATE KEY-----"),
            "ghp_",
            "sk-live-",
            "tskey-auth-",
        ] {
            assert!(!source.contains(marker), "credential in {}", path.display());
        }
        assert!(
            !source.contains("displayservice"),
            "control-ctl must not depend on displayservice in {}",
            path.display()
        );
    }
}

#[test]
fn no_hardcoded_secrets_or_host_paths() {
    check_source(Path::new("src"));
}

#[test]
fn lockfile_pins_idevice_and_forbids_aws_lc() {
    let lock = fs::read_to_string("Cargo.lock").unwrap();
    let idevice_pkg = lock
        .split("[[package]]")
        .find(|item| item.contains("name = \"idevice\""))
        .expect("idevice must be in Cargo.lock");
    assert!(idevice_pkg.contains("version = \"0.1.69\""));
    assert!(!lock.contains("aws-lc"));
}
