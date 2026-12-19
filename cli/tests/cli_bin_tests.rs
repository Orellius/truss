use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_truss-cli"))
}

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("cli has repo root parent")
        .to_path_buf()
}

#[test]
fn cli_audit_exit_codes_and_json_format() {
    let root = repo_root();
    // 0 on clean packages/core/src
    let clean = Command::new(bin())
        .args([
            "audit",
            root.join("packages/core/src").to_str().expect("utf8"),
        ])
        .output()
        .expect("run truss-cli audit");
    assert_eq!(
        clean.status.code(),
        Some(0),
        "expected exit 0 on clean code"
    );

    // 1 on finding with --format json
    let tmp = std::env::temp_dir().join(format!("truss_cli_bin_{}.luau", std::process::id()));
    fs::write(&tmp, "--!strict\nrf:InvokeClient(p)\n").expect("write tmp");
    let bad = Command::new(bin())
        .args(["audit", "--format", "json", tmp.to_str().expect("utf8")])
        .output()
        .expect("run truss-cli audit on bad file");
    let _ = fs::remove_file(&tmp);
    assert_eq!(bad.status.code(), Some(1), "expected exit 1 on TRUSS001");
    let stdout = String::from_utf8_lossy(&bad.stdout);
    assert!(
        stdout.contains("\"rule_id\":\"TRUSS001\""),
        "stdout: {stdout}"
    );

    // 2 on missing input path
    let missing = Command::new(bin())
        .args(["audit", "/nonexistent/truss/path.luau"])
        .output()
        .expect("run truss-cli audit on missing path");
    assert_eq!(
        missing.status.code(),
        Some(2),
        "expected exit 2 on I/O error"
    );
}
