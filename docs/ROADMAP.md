# Truss Roadmap

Execute waves strictly in order. Finish every verification gate in the current wave before starting the next wave.

## Wave 1: `packages/core` (`v0.1.0`)

Goal: Ship the zero-dependency runtime core and offline Lune test harness.

1. Run a 20-line typecheck spike with `luau-lsp 1.70.1`. Verify `Schema` struct inference and separate `server` and `client` endpoint types.
2. Implement `Scope`, `Signal`, `Atom`, `RateLimit`, and `App` in `packages/core/src/`.
3. Implement `Schema`, `Net`, internal `Runtime`, and `init` in `packages/core/src/`, and place the dev harness (`FakeClock`, `MockPlayers`, `MockTransport`, `fuzzEndpoint`) in `packages/test/src/`.
4. Add unit tests, abuse fuzz tests, and a `scripts/check.luau` runner under `tests/` and `scripts/`.
5. Update `README.md`, `CHANGELOG.md` (`0.1.0`), and `.github/workflows/ci.yml` to run tests and `luau-lsp`.

Exit gate:

- `stylua --check packages scripts tests` exits `0`.
- `selene packages scripts` exits `0`.
- `lune run scripts/budget.luau` exits `0` (`core` `<= 2,000` SLOC, `<= 9` files; `test` `<= 600` SLOC, `<= 5` files; `<= 4` `any`; zero `:: unknown ::`).
- `luau-lsp analyze --settings=.vscode/settings.json` (New Type Solver) exits `0` with zero errors.
- `rojo build` (`core` and `test`) exits `0`.
- `lune run tests` exits `0` and proves zero handler calls on malformed inputs.

## Wave 2: `packages/sim` (`v0.2.0`)

Goal: Ship the optional Server Authority extension for `Workspace.AuthorityMode = Server`.

1. Run a live Roblox Studio spike via `roblox-studio` MCP on a test place with `AuthorityMode = Server`.
2. Measure `RunService.Rollback(time)`, `RunService:BindToSimulation()`, attribute byte limits, and `PostSimulation` timing in Studio.
3. Implement `State` (packed attributes within 64 attributes and 50 characters), `Effects` (deduplicated `PreRender` with rollback undo), and `Sim` (deferred despawn).
4. Add a `dev.project.json` test scene, `packages/sim/wally.toml` (`private = true`), and Lune plus live Studio tests.

Exit gate:

- Live Studio playtest verifies rollback recovery and single-fire effects under induced misprediction.
- `lune run scripts/budget.luau` exits `0` (`packages/sim/src` `<= 900` SLOC, `<= 6` files).
- Full static and test suite exits `0`.

## Wave 3: `packages/replay` (`v0.3.0`)

Goal: Ship the optional deterministic recorder, rollback diff probe, and replay runner.

1. Implement `Probe` to emit checksums and field diffs on `Rollback` and remote ingress.
2. Implement a compact binary tape recorder storing tick, player index, event name, payload, and state hash.
3. Implement a Lune replay runner and input shrinker that reproduces desyncs and duplicate-spend bugs from a tape.
4. Add a `packages/replay/wally.toml` (`private = true`) and regression tests.

Exit gate:

- Recording and replaying a simulated multi-client session produces identical final hashes.
- Fault-injection test pinpoints the exact tick and field of an injected mismatch.
- `lune run scripts/budget.luau` exits `0` (`packages/replay/src` `<= 700` SLOC, `<= 5` files).
- Full static and test suite exits `0`.

## Wave 4: `cli/` (`v0.4.0`)

Goal: Ship the optional Rust CLI (`truss-cli`) for zero-IDL Luau code generation and static audits.

1. Initialize `cli/` with `cargo init --name truss-cli` and parse `--!strict` Luau files with `full-moon`.
2. Generate `Net` contracts, `buffer` codecs, `sim` bit-packers, and explicit `boot.luau` wiring from annotated `export type` blocks.
3. Add a static audit command checking for `InvokeClient`, unchecked `Instance` parameters, and yielding between check and write.
4. Verify that every Luau runtime package remains usable without installing `truss-cli`.

Exit gate:

- `cargo test`, `cargo clippy -- -D warnings`, and `cargo fmt --check` exit `0`.
- Generated output from an example project passes `luau-lsp analyze`, `selene`, and `lune run tests`.
