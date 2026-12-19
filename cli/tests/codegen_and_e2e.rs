use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use truss_cli::codegen::GenOptions;
use truss_cli::io::write_contained;
use truss_cli::{generate_in_memory, run_gen};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("cli has repo root parent")
        .to_path_buf()
}

fn temp_dir(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "truss_cli_{label}_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("time went backwards")
            .as_nanos()
    ));
    fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "end-to-end integration test running stylua, selene, luau-lsp, and lune"
)]
fn end_to_end_generated_luau_passes_stylua_selene_luau_lsp_and_lune() {
    let root = repo_root();
    let fixture_dir = root.join("cli/tests/fixtures/example");
    let out_dir = temp_dir("e2e_gen");

    let options = GenOptions {
        truss_import: String::from("@truss"),
        sim_import: String::from("@truss-sim"),
        services_prefix: Some(String::from("@example")),
    };

    let written = run_gen(&fixture_dir, &out_dir, &options).expect("run_gen succeeds");
    assert_eq!(
        written.len(),
        4,
        "expected ShopNet, MovePacket codec, PlayerState, and boot.gen.luau"
    );

    // Ensure generated code has zero `any`, zero `:: unknown ::`, zero `<<`, and zero `{ read `
    for path in &written {
        let content = fs::read_to_string(path).expect("read generated file");
        assert!(
            content.starts_with("--!strict\n"),
            "missing --!strict in {}",
            path.display()
        );
        assert!(
            !content.contains(": any") && !content.contains("<any>"),
            "unexpected `any` in {}",
            path.display()
        );
        assert!(
            !content.contains(":: unknown ::"),
            "unexpected `:: unknown ::` in {}",
            path.display()
        );
        assert!(
            !content.contains("<<"),
            "unexpected `<<T>>` in {}",
            path.display()
        );
        assert!(
            !content.contains("{ read "),
            "stylua 2.5.2 trap `{{ read ` found in {}",
            path.display()
        );
    }

    // Write a temporary `.luaurc` inside out_dir so lune and luau-lsp resolve @truss, @truss-sim, @truss-test, @example.
    let luaurc = format!(
        "{{\n\t\"languageMode\": \"strict\",\n\t\"aliases\": {{\n\t\t\"truss\": \"{}\",\n\t\t\"truss-test\": \"{}\",\n\t\t\"truss-sim\": \"{}\",\n\t\t\"example\": \"{}\"\n\t}}\n}}\n",
        root.join("packages/core/src").display(),
        root.join("packages/test/src").display(),
        root.join("packages/sim/src").display(),
        fixture_dir.display(),
    );
    fs::write(out_dir.join(".luaurc"), luaurc).expect("write temp .luaurc");

    // 1. stylua --check (using repo stylua.toml)
    let stylua_out = Command::new("stylua")
        .args([
            "--config-path",
            root.join("stylua.toml").to_str().expect("utf8 path"),
            "--check",
        ])
        .arg(&out_dir)
        .output()
        .expect("run stylua");
    assert!(
        stylua_out.status.success(),
        "stylua --check failed:\n{}\n{}",
        String::from_utf8_lossy(&stylua_out.stdout),
        String::from_utf8_lossy(&stylua_out.stderr)
    );

    // 2. selene (using repo selene.toml)
    let selene_out = Command::new("selene")
        .args([
            "--config",
            root.join("selene.toml").to_str().expect("utf8 path"),
        ])
        .arg(&out_dir)
        .output()
        .expect("run selene");
    assert!(
        selene_out.status.success(),
        "selene failed:\n{}\n{}",
        String::from_utf8_lossy(&selene_out.stdout),
        String::from_utf8_lossy(&selene_out.stderr)
    );

    // 3. luau-lsp analyze (Solver V2)
    let defs_path = root.join("globalTypes.d.luau");
    if defs_path.is_file() {
        let lsp_out = Command::new("luau-lsp")
            .current_dir(&out_dir)
            .args([
                "analyze",
                &format!(
                    "--settings={}",
                    root.join(".vscode/settings.json").display()
                ),
                &format!("--definitions={}", defs_path.display()),
                ".",
            ])
            .output()
            .expect("run luau-lsp");
        assert!(
            lsp_out.status.success(),
            "luau-lsp analyze failed:\n{}\n{}",
            String::from_utf8_lossy(&lsp_out.stdout),
            String::from_utf8_lossy(&lsp_out.stderr)
        );
    }

    // 4. Write and execute a real Lune runtime verification script over all 4 generated files.
    let lune_script = r#"--!strict
local MovePacket = require("./MovePacket.codec.gen")
local PlayerState = require("./PlayerState.state.gen")
local ShopNet = require("./ShopNet.net.gen")
local Boot = require("./boot.gen")
local Test = require("@truss-test")

-- 1. MovePacket buffer codec round-trip + malformed wire rejection
local encoded = MovePacket.encode({
	seq = 42,
	x = 1.5,
	y = -2.25,
	sprint = true,
	tag = "hero",
})
local ok, decoded = MovePacket.decode(encoded)
assert(ok, "expected valid decode")
local pkt = decoded :: MovePacket.MovePacket
assert(pkt.seq == 42 and pkt.x == 1.5 and pkt.y == -2.25 and pkt.sprint == true and pkt.tag == "hero", "round-trip mismatch")

-- Reject truncated buffer
local truncOk = MovePacket.decode(buffer.create(3))
assert(not truncOk, "truncated buffer must fail")

-- Reject trailing bytes
local extra = buffer.create(buffer.len(encoded) + 1)
buffer.copy(extra, 0, encoded, 0, buffer.len(encoded))
local trailOk = MovePacket.decode(extra)
assert(not trailOk, "trailing bytes must fail")

-- 2. ShopNet contract with MockTransport + buffer codec + RPC
local clock = Test.FakeClock.new()
local players = Test.MockPlayers.new()
local transport = Test.MockTransport.new()
local p1 = players:add("Alice")

local server = ShopNet.mountServer({
	transport = transport,
	players = players,
	clock = clock.now,
	after = clock.after,
})

local receivedMove = 0
server:on(ShopNet.endpoints.move, function(_player, moveData)
	assert(moveData.seq == 7 and moveData.sprint == false and moveData.tag == "dash", "codec net payload mismatch")
	receivedMove += 1
end)
server:handle(ShopNet.endpoints.purchase, function(_player, req)
	return { balance = 100 - req.qty * 10, ok = true }
end)
server:publish()

local client = ShopNet.mountClient({
	transport = transport:clientFor(p1),
	after = clock.after,
})

client:fire(ShopNet.endpoints.move, { seq = 7, x = 0, y = 0, sprint = false, tag = "dash" })
assert(receivedMove == 1, "expected 1 move call")

local rpcRes = client:call(ShopNet.endpoints.purchase, { id = "sword", qty = 2 })
assert(rpcRes.ok and rpcRes.data.balance == 80 and rpcRes.data.ok == true, "rpc result mismatch")

-- 3. PlayerState bit-packed attributes
local storeAttrs: { [string]: unknown } = {}
local mockStore = {
	GetAttribute = function(_self: unknown, name: string): unknown
		return storeAttrs[name]
	end,
	SetAttribute = function(_self: unknown, name: string, value: unknown)
		storeAttrs[name] = value
	end,
	GetAttributes = function(_self: unknown): { [string]: unknown }
		return storeAttrs
	end,
}
assert(PlayerState.attributeCount <= 64 and PlayerState.estimatedBytes <= 1024, "state limits")
PlayerState.init(mockStore)
local snap = PlayerState.read(mockStore)
assert(snap.alive == true and snap.hp == 100 and snap.speed == 16 and snap.label == "Runner", "state defaults")
PlayerState.write(mockStore, { hp = 75, alive = false })
local snap2 = PlayerState.read(mockStore)
assert(snap2.alive == false and snap2.hp == 75, "state write mismatch")

-- 4. Boot Composition Root
local app = Boot.start({
	players = players,
	clock = clock.now,
	after = clock.after,
})
assert(app:getState() == "started", "boot app did not start")
app:stop()
assert(app:getState() == "stopped", "boot app did not stop")

server:destroy()
client:destroy()
print("lune e2e ok")
"#;
    let runner_path = out_dir.join("run_e2e.luau");
    fs::write(&runner_path, lune_script).expect("write lune runner");

    let lune_out = Command::new("lune")
        .current_dir(&out_dir)
        .args(["run", "run_e2e.luau"])
        .output()
        .expect("run lune");
    assert!(
        lune_out.status.success(),
        "lune run failed:\n{}\n{}",
        String::from_utf8_lossy(&lune_out.stdout),
        String::from_utf8_lossy(&lune_out.stderr)
    );

    let _ = fs::remove_dir_all(&out_dir);
}

#[test]
fn rejects_missing_rate_and_oversized_unreliable_and_state_limits() {
    let dir = temp_dir("neg_cases");

    // Missing rate on c2s
    let no_rate = dir.join("NoRate.luau");
    fs::write(
        &no_rate,
        "--!strict\n-- @truss net\nexport type BadNet = {\n\t-- @truss c2s\n\tread ping: boolean,\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&no_rate, &GenOptions::default()).unwrap_err();
    assert!(
        err.to_string().contains("requires rate"),
        "unexpected err: {err}"
    );

    // maxBytes > 900 on unreliable
    let big_unrel = dir.join("BigUnrel.luau");
    fs::write(
        &big_unrel,
        "--!strict\n-- @truss net\nexport type BadNet = {\n\t-- @truss c2s rate=5/5 unreliable maxBytes=901\n\tread ping: boolean,\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&big_unrel, &GenOptions::default()).unwrap_err();
    assert!(err.to_string().contains("<= 900"), "unexpected err: {err}");

    // Bare Instance without @truss instance(ClassName)
    let bare_inst = dir.join("BareInst.luau");
    fs::write(
        &bare_inst,
        "--!strict\n-- @truss net\nexport type BadNet = {\n\t-- @truss c2s rate=5/5\n\tread target: Instance,\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&bare_inst, &GenOptions::default()).unwrap_err();
    assert!(
        err.to_string().contains("instance(ClassName)"),
        "unexpected err: {err}"
    );

    // State buffer field forbidden
    let buf_state = dir.join("BufState.luau");
    fs::write(
        &buf_state,
        "--!strict\n-- @truss state\nexport type BadState = {\n\tread raw: buffer,\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&buf_state, &GenOptions::default()).unwrap_err();
    assert!(err.to_string().contains("buffer"), "unexpected err: {err}");

    // State string > 50 bytes forbidden
    let long_str_state = dir.join("LongStrState.luau");
    fs::write(
        &long_str_state,
        "--!strict\n-- @truss state\nexport type BadState = {\n\tread name: string, -- @truss string(max=51)\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&long_str_state, &GenOptions::default()).unwrap_err();
    assert!(err.to_string().contains("50"), "unexpected err: {err}");

    // Path traversal rejected by write_contained
    let esc_err = write_contained(&dir, Path::new("../escape.luau"), "--!strict\n").unwrap_err();
    assert!(
        esc_err.to_string().contains("escapes root"),
        "unexpected err: {esc_err}"
    );

    // Codec int bounds outside i32 rejected
    let big_int_codec = dir.join("BigIntCodec.luau");
    fs::write(
        &big_int_codec,
        "--!strict\n-- @truss codec\nexport type BigInt = {\n\tread n: number, -- @truss int(0, 4000000000)\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&big_int_codec, &GenOptions::default()).unwrap_err();
    assert!(
        err.to_string().contains("i32 range"),
        "unexpected err: {err}"
    );

    // Codec string min > default max (256) rejected
    let bad_str_codec = dir.join("BadStrCodec.luau");
    fs::write(
        &bad_str_codec,
        "--!strict\n-- @truss codec\nexport type BadStr = {\n\tread s: string, -- @truss string(min=300)\n}\nreturn {}\n",
    )
    .expect("write");
    let err = generate_in_memory(&bad_str_codec, &GenOptions::default()).unwrap_err();
    assert!(
        err.to_string().contains("exceeds max length"),
        "unexpected err: {err}"
    );

    // Single-file service boot.gen.luau uses relative `./MyService`, never `/Users/...`
    let single_svc = dir.join("MyService.luau");
    fs::write(
        &single_svc,
        "--!strict\n-- @truss service my_svc\nreturn {}\n",
    )
    .expect("write");
    let generated =
        generate_in_memory(&single_svc, &GenOptions::default()).expect("single file gen");
    assert_eq!(generated.len(), 1, "expected boot.gen.luau");
    assert!(
        generated[0].content.contains("require(\"./MyService\")"),
        "unexpected boot require: {}",
        generated[0].content
    );

    let _ = fs::remove_dir_all(&dir);
}
