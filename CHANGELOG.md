# Changelog

All notable changes to `truss` are documented in this file.
Versioning follows [Semantic Versioning](https://semver.org/).

## [Unreleased]

## 0.4.0 (2026-12-17)

### Added

- Wave 4 `cli/` (`truss-cli` `0.4.0`, `publish = false`, `#![forbid(unsafe_code)]`) optional Rust CLI built on `full_moon 3.2` (`features = ["luau"]`), keeping every Luau runtime package 100% usable without installing the CLI:
  - `truss-cli gen`: parses standard `--!strict` Luau files with `-- @truss ...` comment annotations (zero custom IDL) and emits `stylua`/`selene`/`LuauSolverV2`-clean `Net.define` contracts (`*.net.gen.luau`), bounds-checked binary `buffer` codecs (`*.codec.gen.luau`), Studio `0.751`-validated `State.define` bit-packers (`*.state.gen.luau`), and topologically sorted `App` Composition Root wiring (`boot.gen.luau`).
  - `truss-cli audit`: intra-procedural AST security scanner (`--format text|json`, exit `0`/`1`/`2`) checking `TRUSS001` (`forbidden-api`: `InvokeClient`, `Instance.new("RemoteFunction")`, `_G`, `shared`, `getfenv`, `setfenv`, `loadstring`), `TRUSS002` (`unchecked-instance`: server remote handler `Instance` parameters missing `:IsDescendantOf(...)`), and `TRUSS003` (`yield-toctou`: guard check -> yielding call -> state write inside remote handlers, with `--yield-fn` and `-- truss-audit-allow: <rule>` support).
  - Hardened bounded file reads (`4 MiB` cap) and path-contained output writes rejecting `..` traversal and symlink escapes.
  - End-to-end integration test suite (`cli/tests/`) verifying `full_moon 3.2` parsing on all `packages/*/src/*.luau`, `audit` rules, CLI exit codes, and live `stylua --check`, `selene`, `luau-lsp analyze` (Solver V2), and `lune run` execution on generated code.
- Expanded `docs/SPEC.md` section `6` with EARS contracts and the `truss-cli audit` DMN rule table.

### Changed

- Updated `README.md` with `truss-cli` `0.4.0` package status and Rust verification commands.

## 0.3.0 (2026-12-17)

### Added

- Wave 3 `packages/replay` (`truss-replay` `0.3.0`, `private = true`) optional deterministic recording, diffing, and replay package:
  - `Probe`: deterministic 32-bit FNV-1a structural hashing (`Probe.hash`) across primitives, sorted nested tables, `buffer`, `Vector3`, and `CFrame` (distinguishing `-0` vs `+0` via IEEE-754 bytes and handling canonical `NaN` or `rejectNaN`), dotted-path field diffing (`Probe.diff`), and stateful `Probe.new` observation emitting `snapshot` / `rollback` / `ingress` events with `attachRollback`, `wrapIngress`, and `attachRecorder` hooks.
  - `Tape`: versioned `TRSP` v1 compact binary tape format (`24`-byte header with magic, version, flags, `seed`, `tickRate`, event dictionary, and `16`-byte record frames storing `tick`, `playerIndex`, `eventId`, `stateHash`, and raw payload bytes), growable `Tape.Recorder`, `Tape.encode`, and fail-closed `Tape.decode` / `Tape.tryDecode`.
  - `Runner`: deterministic offline `Runner.replay` verifying per-record state hashes and pinpointing exact tick, record index, event ID, and `Probe.diff` entries against expected states or a baseline driver, plus deterministic `ddmin` `Runner.shrink` reproducing desync and duplicate-spend bugs within `maxAttempts`.
  - `init`: public package entrypoint exporting `VERSION = "0.3.0"`, `Probe`, `Tape`, `Runner`, and public types.
- Expanded `docs/SPEC.md` section `5` with EARS contracts and the `TRSP` v1 binary wire format table.
- Added `tests/replay.luau` (registered in `tests/init.luau`) and `packages/replay` manifest/build steps in `scripts/check.luau`.

### Changed

- Added `"truss-replay": "./packages/replay/src"` alias to `.luaurc`.
- Updated `README.md` and `AGENTS.md` to reflect `truss-replay` `0.3.0` and `build.replay.rbxm`.

## 0.2.0 (2026-12-17)

### Added

- Wave 2 `packages/sim` (`truss-sim` `0.2.0`, `private = true`) optional Server Authority extension depending only on `packages/core` via `@truss`:
  - `State`: deterministic bit-packed attribute schema (`bool`, `uint`, `int`, `fixed` packed into 32-bit unsigned `bit32` `number` words, plus `number`, `string`, `vec3`, `cframe`), define-time enforcement of verified Roblox Studio `0.751` limits (`<= 64` attributes, `<= 50`-byte names, `<= 50`-byte raw-byte strings, `<= 1024`-byte payload, no `buffer`), unforgeable weak-key descriptor registry, `LuauSolverV2` user-defined type functions (`InferState`, `PartialState`, `StateAccessors`), O(N) per-field `fields.<name>.{get, set}` accessors, atomic `write` validation, batched dirty-word `SetAttribute` writes, and `bind()` views.
  - `Effects`: rollback-aware, deduplicated `PreRender` effect scheduler with deferred FIFO playback, flicker-free re-confirmation during resimulation, explicit or returned `undo` callbacks, `pcall` isolation, `destroy`-during-`play` cleanup, and `historyWindow` (`2.0s`) pruning.
  - `Sim`: fixed-step `RunService` coordinator using `@truss/Scope`, rollback-safe `simTime` clock (`Hz60`, priority `-1000000`, compensating for frozen `Workspace.DistributedGameTime` during resimulation), `step` returning an idempotent `ConnectionLike`, entry-based `onRollback`, `predict`, `emitEffect`, and deferred `despawn` that cancels entries newer than `rollbackTime + epsilon` and flushes `Destroy()` only in non-resimulated `PostSimulation`.
  - `init`: public package entrypoint exporting `VERSION = "0.2.0"`, `State`, `Effects`, `Sim`, and public types.
- `packages/sim/dev.project.json`, native Roblox `.config` alias module (`dev/config.luau`), and `dev/Server.server.luau` + `dev/Client.client.luau` Server Authority test scene (`Workspace.AuthorityMode = "Server"`).
- Live Roblox Studio `0.751.0.7511587` spike measurements and `.config` alias replication findings recorded in `docs/SPEC.md` section `4.0`, plus EARS contracts for `State`, `Effects`, and `Sim` (`4.1` to `4.3`).
- Offline Lune test suite in `tests/sim.luau` registered in `tests/init.luau` (`68` total tests passing) and `packages/sim` manifest/build checks in `scripts/check.luau`.

### Changed

- Added `"truss-sim": "./packages/sim/src"` alias to `.luaurc`.
- Updated `README.md` and `AGENTS.md` to reflect `truss-sim` `0.2.0` and `build.sim.rbxm`.

## 0.1.0 (2026-12-17)

### Added

- Wave 1 `packages/core` (`truss` `0.1.0`) zero-dependency runtime: `Scope`, `Signal` (with free-thread recycling), `Atom`, `RateLimit`, `Schema` (20 combinators, no `anyTable`, plus `Infer`, `InferStruct`, and `InferUnion` user-defined type functions), `Net` (separate static `ServerHandle` and `ClientHandle`, DMN ingress enforcement, shared RPC `RemoteEvent` pair, `UNLIMITED` sentinel, `maxBytes <= 900`, `ordered` sequence filtering, `inFlight` locking, aggregated `onReject`, deferred `publish()`), `App` (sync-only `init` with traceback on yield/error, `onReady`, `onPlayer` with early joiners and `isDead()`, LIFO async `stop` with 25s budget), internal `Runtime`, and `init`.
- Separate dev-only `packages/test` (`truss-test` `0.1.0`) package containing `FakeClock`, `MockPlayers`, `MockTransport`, and `fuzzEndpoint` so production builds of `packages/core` ship zero mock or fuzzer code.
- Automated Lune test suite under `tests/` (`core_primitives`, `schema`, `net`, `budget_neg`), unified `scripts/check.luau` runner, and `.vscode/settings.json` / `.luaurc` configuring the Luau New Type Solver (`LuauSolverV2`) and `@truss` / `@truss-test` aliases.
- Verified `luau-lsp 1.70.1` New Type Solver (`LuauSolverV2`) typecheck pattern in `docs/SPEC.md` section 3.0.
- Concise usage example in `README.md`.
- Initial repository scaffold, tooling pins, CI workflow, budget guard, `docs/ROADMAP.md`, and `docs/SPEC.md`.
- Contributor-ready `AGENTS.md`, `The Why` rationale in `README.md`, MIT `LICENSE`, and the `branding/` asset suite.

### Changed

- Rewrote Wave 1 `packages/core` in idiomatic 2026 Luau targeting `LuauSolverV2` (`read` modifiers, typed `__index` prototypes, `AppState` string union, full identifiers, blank lines, doc comments, and `type function` inference) with zero `:: unknown ::` double-casts and removed unused non-spec helpers `RateLimit.clear` and `FakeClock.set`.
- Upgraded `scripts/budget.luau` to measure executable SLOC (excluding blank lines, comments, and static `type` / `export type` / `type function` declarations; `core <= 2000`, `test <= 600`), count every `any` occurrence outside strings/comments, tighten `shared` matching to include `shared["x"]`, require `--!strict` on line 1, and ban `:: unknown ::` double-casts.
- Updated `.github/workflows/ci.yml` to fetch `globalTypes.d.luau` and run `lune run scripts/check.luau`.

### Fixed

- Guarded `Scope` method lookup with `pcall` so `scope:add(server)` and `scope:add(client)` dispose cleanly on `Net` handles.
- Rewrote `Schema.map` to write into a fresh table (preserving overlapping key codecs), reject `nil`/`NaN`/duplicate decoded keys, exit early on `max`, and honor nested `maxNodes`; changed `pred` to invoke its predicate once.
- Froze `Signal`'s `DEAD` connection sentinel; isolated `App` player-scope teardown with `pcall`; guarded `App:onPlayer` snapshots against removed players, mid-loop `stop()`, and unsubscribed hooks; guarded `App:start()` against `stop()` during `init`/`onReady`/`bindToClose` and `bindToClose` throws.
- Cleaned up `Net` `client:call` on `FireServer` throw and re-checked `scope:isDead()` after `encode`; added `FuzzHarness.folder` plus exact RPC suffix and folder-identity `Destroy` checks in `MockTransport`.
- Fixed `App:onPlayer` to avoid redundant `GetPlayers()` scans when no removal occurred, tracked `startedCount` in `App:stop()` so unstarted services are skipped if an earlier `start()` calls `stop()`, made `App:onPlayer` and `Net` `client:on` unsubscribes entry-based (safe for duplicate functions), pruned `entry.invoked` on `onPlayer` unsubscribe, and made `Net` `Players` lookup lazy when `cfg.players` is supplied.
- Fixed `FakeClock.advance` stale `bestIndex` when removing cancelled timers in the descending scan, cleared `Signal` `Connection._handler` on `Disconnect()`/`destroy()`, cloned and eagerly validated `Schema.struct`/`Schema.union` inputs, invalidated `aliveTokens` and cleared per-player maps in `server:destroy()`, guarded late `client:on` and `s2c` decoding after `client:destroy()`, restored static option/endpoint validation on `Net` constructors and `Net.define` via constrained intersections and UDTF errors, rejected reused endpoint handles and non-finite `maxPending`/`rejectWindow`, fixed `guardHandle` error level (`2`), switched `MockPlayers` from internal `@truss/Runtime` to `@truss/Net`, and hardened `scripts/budget.luau` against interpolated strings, long-bracket strings, `type function` `if`-expressions, multi-line double-casts, string-literal `RemoteFunction`/`InvokeClient`, and split union-type continuation lines.
