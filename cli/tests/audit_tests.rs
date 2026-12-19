use std::path::{Path, PathBuf};

use truss_cli::audit::{AuditFormat, AuditOptions, audit_source, format_findings};
use truss_cli::run_audit;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("cli has repo root parent")
        .to_path_buf()
}

#[test]
fn detects_forbidden_apis_truss001() {
    let source = r#"--!strict
local rf = Instance.new("RemoteFunction")
local rf2 = Instance.new "RemoteFunction"
local rf3 = Instance.new([[RemoteFunction]])
rf:InvokeClient(player, "ping")
rf["InvokeClient"](rf, player)
local g = _G
local _ = pcall(getfenv, 0)
local f = loadstring("return 1")
local spoof = "-- truss-audit-allow: forbidden-api"
shared.x = 1
return f, rf2, rf3, g, spoof
"#;
    let mut findings = Vec::new();
    audit_source(
        Path::new("bad.luau"),
        source,
        &AuditOptions::default(),
        &mut findings,
    )
    .expect("audit succeeds");

    let ids: Vec<&str> = findings.iter().map(|f| f.rule_id).collect();
    assert!(
        ids.iter().all(|id| *id == "TRUSS001"),
        "unexpected rules: {ids:?}"
    );
    assert_eq!(
        findings.len(),
        9,
        "expected 9 TRUSS001 findings, got {findings:?}"
    );
}

#[test]
fn detects_unchecked_instance_truss002_and_allows_descendant_check() {
    let bad = r"--!strict
remote.OnServerEvent:Connect(function(player, target: BasePart)
	target:Destroy()
end)
";
    let mut bad_findings = Vec::new();
    audit_source(
        Path::new("bad_inst.luau"),
        bad,
        &AuditOptions::default(),
        &mut bad_findings,
    )
    .expect("audit succeeds");
    assert_eq!(
        bad_findings.len(),
        1,
        "expected 1 TRUSS002: {bad_findings:?}"
    );
    assert_eq!(bad_findings[0].rule_id, "TRUSS002");

    let good = r"--!strict
remote.OnServerEvent:Connect(function(player, target: BasePart)
	if not target:IsDescendantOf(workspace.Loot) then
		return
	end
	target:Destroy()
end)
";
    let mut good_findings = Vec::new();
    audit_source(
        Path::new("good_inst.luau"),
        good,
        &AuditOptions::default(),
        &mut good_findings,
    )
    .expect("audit succeeds");
    assert!(
        good_findings.is_empty(),
        "validated instance should not trigger TRUSS002: {good_findings:?}"
    );
}

#[test]
fn detects_yield_toctou_truss003_and_respects_suppression_and_safe_ordering() {
    let bad = r"--!strict
server:on(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		task.wait(0.1)
		balances[player] -= req.cost
	end
end)
";
    let mut bad_findings = Vec::new();
    audit_source(
        Path::new("toctou.luau"),
        bad,
        &AuditOptions::default(),
        &mut bad_findings,
    )
    .expect("audit succeeds");
    assert_eq!(
        bad_findings.len(),
        1,
        "expected 1 TRUSS003: {bad_findings:?}"
    );
    assert_eq!(bad_findings[0].rule_id, "TRUSS003");
    assert_eq!(bad_findings[0].line, 5);

    // Safe: deduct before yielding
    let safe = r"--!strict
server:on(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		balances[player] -= req.cost
		task.wait(0.1)
	end
end)
";
    let mut safe_findings = Vec::new();
    audit_source(
        Path::new("safe.luau"),
        safe,
        &AuditOptions::default(),
        &mut safe_findings,
    )
    .expect("audit succeeds");
    assert!(
        safe_findings.is_empty(),
        "deduct-before-yield should not trigger TRUSS003: {safe_findings:?}"
    );

    // Suppressed via comment
    let suppressed = r"--!strict
server:on(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		task.wait(0.1)
		-- truss-audit-allow: yield-toctou (protected by inFlight = true)
		balances[player] -= req.cost
	end
end)
";
    let mut sup_findings = Vec::new();
    audit_source(
        Path::new("suppressed.luau"),
        suppressed,
        &AuditOptions::default(),
        &mut sup_findings,
    )
    .expect("audit succeeds");
    assert!(
        sup_findings.is_empty(),
        "suppressed write should not trigger TRUSS003: {sup_findings:?}"
    );

    // Custom --yield-fn
    let custom = r"--!strict
server:handle(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		saveProfile(player)
		balances[player] -= req.cost
	end
end)
";
    let mut custom_findings = Vec::new();
    audit_source(
        Path::new("custom.luau"),
        custom,
        &AuditOptions {
            extra_yield_fns: vec![String::from("saveProfile")],
        },
        &mut custom_findings,
    )
    .expect("audit succeeds");
    assert_eq!(
        custom_findings.len(),
        1,
        "expected 1 TRUSS003 for custom yield fn"
    );

    let json = format_findings(&custom_findings, AuditFormat::Json);
    assert!(
        json.contains("\"rule_id\":\"TRUSS003\""),
        "bad json: {json}"
    );
}

#[test]
fn toctou_isolates_if_else_branches_and_scans_loops() {
    // Mutually exclusive if/else must NOT leak a yield from `if` into `else`.
    let exclusive = r"--!strict
server:on(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		task.wait(0.1)
	else
		balances[player] -= req.cost
	end
end)
";
    let mut exclusive_findings = Vec::new();
    audit_source(
        Path::new("exclusive.luau"),
        exclusive,
        &AuditOptions::default(),
        &mut exclusive_findings,
    )
    .expect("audit succeeds");
    assert!(
        exclusive_findings.is_empty(),
        "else branch must not inherit yield from sibling if branch: {exclusive_findings:?}"
    );

    // Yield + write inside a loop MUST be caught.
    let loop_toctou = r"--!strict
server:on(Shop.endpoints.buy, function(player, req)
	if balances[player] >= req.cost then
		for i = 1, 2 do
			task.wait(0.1)
			balances[player] -= 1
		end
	end
end)
";
    let mut loop_findings = Vec::new();
    audit_source(
        Path::new("loop.luau"),
        loop_toctou,
        &AuditOptions::default(),
        &mut loop_findings,
    )
    .expect("audit succeeds");
    assert_eq!(
        loop_findings.len(),
        1,
        "loop TOCTOU must be reported: {loop_findings:?}"
    );
}

#[test]
fn runtime_packages_pass_audit_cleanly() {
    let root = repo_root();
    for pkg in ["core", "sim", "replay"] {
        let findings = run_audit(
            &root.join("packages").join(pkg).join("src"),
            &AuditOptions::default(),
        )
        .expect("audit package");
        assert!(
            findings.is_empty(),
            "packages/{pkg}/src had unexpected audit findings: {findings:?}"
        );
    }
}
