use std::fs;
use std::path::PathBuf;

#[test]
fn parses_all_truss_runtime_packages() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let packages_dir = manifest_dir
        .parent()
        .expect("cli has repo parent")
        .join("packages");

    let mut count = 0usize;
    let mut failures = Vec::new();

    for pkg in ["core", "test", "sim", "replay"] {
        let src_dir = packages_dir.join(pkg).join("src");
        for entry in fs::read_dir(&src_dir).expect("read package src dir") {
            let path = entry.expect("dir entry").path();
            if path.extension().and_then(|ext| ext.to_str()) != Some("luau") {
                continue;
            }
            count += 1;
            let source = fs::read_to_string(&path).expect("read luau file");
            if let Err(err) = truss_cli::parse_luau(&source) {
                failures.push(format!("{}: {err}", path.display()));
            }
        }
    }

    assert!(
        count >= 20,
        "expected >= 20 package luau files, found {count}"
    );
    assert!(
        failures.is_empty(),
        "full_moon failed to parse package files:\n{}",
        failures.join("\n")
    );
}
