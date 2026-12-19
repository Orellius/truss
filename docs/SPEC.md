# Truss Specification

This document defines mandatory contracts for `truss`. Every requirement follows EARS patterns and strict modality (`shall` means mandatory, `should` means recommended, `may` means permitted).

## 1. Scope and Exclusions

`truss` splits functionality into four independent packages. A game installing `packages/core` shall require zero external Wally dependencies.

Non-goals for every wave:

- `truss` shall not include UI libraries, React wrappers, layout kits, or themes.
- `truss` shall not wrap `DataStoreService`, `MarketplaceService`, or `TextService`.
- `truss` shall not include gameplay systems (inventory, currency, combat, quests, shops, audio, or input wrappers).
- `truss` shall not include a global string service registry, `Promise`, `RemoteFunction`, `InvokeClient`, or `_G`.
- `truss` shall not require `cli/` to run `packages/core`, `packages/sim`, or `packages/replay`.

## 2. Hard Repository Budgets

`scripts/budget.luau` shall enforce every bound below and exit `1` on any violation. SLOC counts include executable code lines under `src/` and exclude blank lines, comments (`--` and `--[=[ ... ]=]`), and static type declarations (`type`, `export type`, `type function`).

| Target | Max SLOC | Max `.luau` Files | External Deps |
| :--- | :--- | :--- | :--- |
| `packages/core/src` | `2000` | `9` | `0` |
| `packages/test/src` | `600` | `5` | `core` (via `@truss` alias) |
| `packages/sim/src` | `900` | `6` | `core` only |
| `packages/replay/src` | `700` | `5` | `core` (optional `sim`) |

Type-escape rules:

- `packages/*/src/*.luau` shall contain zero `any` annotations outside `Schema.luau` and `Net.luau`.
- `Schema.luau` and `Net.luau` shall contain at most `4` combined `any` occurrences (counted individually outside comments and string literals, including generic positions such as `Schema<any>`).
- Every allowed `any` occurrence shall include `-- truss-any: <reason>` on the same line.
- `packages/*/src/*.luau` shall contain zero `:: unknown ::` double-casts (including parenthesized `(x :: unknown) :: T`).
- Every `.luau` file shall begin with `--!strict`.

## 3. Wave 1: `packages/core` and `packages/test`

Required modules under `packages/core/src/`: `init.luau`, `Runtime.luau` (internal, not re-exported), `Scope.luau`, `Signal.luau`, `Atom.luau`, `Schema.luau`, `RateLimit.luau`, `Net.luau`, and `App.luau`.
Testing harnesses live in the separate dev package `packages/test/src/` (`truss-test`): `init.luau`, `FakeClock.luau`, `MockPlayers.luau`, `MockTransport.luau`, and `fuzzEndpoint.luau`.

### 3.0 Typecheck Pattern (Luau New Type Solver)

`truss` targets the Luau New Type Solver (`LuauSolverV2`), configured via `.vscode/settings.json` (`"luau-lsp.fflags.enableNewSolver": true`) and verified against `luau-lsp 1.70.1`, `selene 0.32.0`, `stylua 2.5.2`, and `lune 0.10.5`:

- Public contracts use `read` property modifiers so frozen tables and handler payloads stay statically immutable while still accepting mutable table literals on send.
- `Schema<T>` carries an invariant phantom field `read _type: (T) -> T`. User-defined type functions (`Schema.Infer`, `Schema.InferStruct`, `Schema.InferUnion`) infer output types directly without duplicating payload `type` aliases or casting `Schema.struct(...) :: Schema<T>`.
- `Net` endpoint constructors (`c2s`, `c2sUnreliable`, `s2c`, `s2cUnreliable`, `rpc`) use `Net.InferOptionSchema` so nested `struct`, `array`, and `union` schemas preserve exact static types across `Net.define` and `ServerHandle` / `ClientHandle` (distinct static method sets plus runtime `__index` and direction guards).
- `Schema.array` returns `Schema<{ T }>` (not `{ read [number]: T }`) to keep indexing ergonomic inside invariant `Schema<T>` callbacks.
- Each `export type function` carries a single scoped `-- selene: allow(undefined_variable)` directive for the compiler-provided `types` library; `selene.toml` remains unchanged.
- Explicit generic call arguments (`fn<<T>>(...)`) are avoided until `lune` parses them (`0.10.5` does not). `RateLimit<K>` uses a contravariant `read _keyType: ((key: K) -> ())?` so `local rl: RateLimit<Player> = RateLimit.new(5, 1)` works without casts.

### 3.1 `Scope`

- `Scope.new()` shall create an ownership container for functions, connections, instances, threads, and child scopes.
- When `scope:clean()` runs, `Scope` shall dispose items in reverse insertion order (LIFO).
- If `scope:clean()` runs more than once, then `Scope` shall perform zero work after the first call.
- If `scope:add(item)` runs after `scope:clean()`, then `Scope` shall dispose `item` immediately.
- `scope:isDead()` shall return `true` after `scope:clean()` starts and `false` beforehand.

### 3.2 `Signal` and `Atom`

- `Signal.new()` shall provide `connect`, `once`, `wait`, `fire`, and `destroy`.
- `Signal` shall not depend on `Workspace.SignalBehavior = Immediate`.
- `Atom.new(initial)` shall provide `get`, `set`, `update`, and `subscribe`.
- `Atom` shall not include `derived` or reactive dependency graphs.
- When `atom:set(next)` receives a value equal to the current value (`==`), `Atom` shall not notify listeners.

### 3.3 `Schema`

- `Schema` shall expose: `void`, `bool`, `number`, `int`, `string`, `key`, `literal`, `oneOf`, `vec3`, `cframe`, `buffer`, `instance`, `optional`, `nullable`, `array`, `map`, `struct`, `union`, `refine`, and `codec`.
- `Schema` shall not expose an untyped `anyTable` combinator.
- `number`, `vec3`, and `cframe` shall reject `NaN`, `math.huge`, and `-math.huge` by default.
- `int(min, max)` shall reject non-finite numbers, fractional numbers (`math.floor(x) ~= x`), and values outside `[min, max]`.
- `string` shall reject values failing `utf8.len(value)` unless the caller sets `rawBytes = true`.
- `string` shall enforce `max` byte length with a mandatory finite default (`256` bytes).
- `key` shall require length `1..32` matching `^[%w_%-]+$`.
- `struct` shall reject unknown keys and tables with metatables.
- `array` shall reject sparse tables (`#t` mismatch against key count) and tables with metatables.
- `struct`, `array`, and `map` shall enforce both `maxDepth` (default `8`) and `maxNodes` (default `256`).
- `instance(className, root?)` shall verify `typeof(value) == "Instance"`, `value:IsA(className)`, and `value:IsDescendantOf(root)` when `root` is present.
- `schema.check(value)` shall return `(true, typedValue)` on success or `(false, reason)` on failure.
- `Schema.codec` encodes and decodes automatically in `Net` when placed at the top level of an endpoint (or wrapped in `optional`, `nullable`, or `refine`). Container combinators (`struct`, `array`, `map`) decode nested `codec` values during `check()`, and callers encode nested `codec` fields explicitly before sending.

### 3.4 `RateLimit`

- `RateLimit.new(burst, refillPerSec, clock?)` shall implement a per-key token bucket.
- `RateLimit` shall default `clock` to `os.clock`.
- `RateLimit` shall key buckets by `Player` object reference rather than numeric `UserId`.
- When `limiter:evict(player)` runs, `RateLimit` shall delete that player's bucket.

### 3.5 `Net`

Supported endpoint constructors: `c2s`, `c2sUnreliable`, `s2c`, `s2cUnreliable`, and `rpc`.

- `Net.define(spec)` shall return separate static types for `server` and `client` handles.
- Calling a server method on a client handle shall fail static typechecking and throw at runtime.
- Calling a client method on a server handle shall fail static typechecking and throw at runtime.
- If a `c2s`, `c2sUnreliable`, or `rpc` definition omits `schema` or `rate`, then `Net.define` shall throw.
- A caller requesting no per-endpoint rate limit shall pass the explicit `Net.UNLIMITED` sentinel.
- If `c2sUnreliable` or `s2cUnreliable` declares `maxBytes > 900`, then `Net.define` shall throw.
- Where `ordered = true` is set on an unreliable endpoint, `Net` shall drop packets older than the latest sequence number.
- `rpc` shall send request and response frames over one shared pair of `RemoteEvent` instances with a `u32` request ID.
- When `rpc` times out (default `5` seconds), the client call shall return `{ ok = false, code = "TIMEOUT" }`.
- `Net` shall enforce a global per-player rate bucket defaulting to `200` requests per second.
- `Net` shall enforce `maxPending` per-player open `rpc` calls defaulting to `8`.
- `Net` shall check outgoing `s2c` and `rpc` response schemas only when `checkOutgoing` is `true` (default: Studio and Lune).
- When `mountServer` runs, `Net` shall create remotes and bind listeners in an unparented `Folder`.
- `Net` shall assign `folder.Parent = ReplicatedStorage` only when `publish()` runs after all `init` callbacks finish.
- If `Net` registers a duplicate endpoint name or a duplicate handler, then `Net` shall throw.
- `Net` shall report rejections through an aggregated `onReject` callback rather than calling `warn` per packet.
- If a server `rpc` handler throws or returns an invalid payload, then `Net` shall log the error internally and return `{ ok = false, code = "INTERNAL" }` to the client.

#### DMN Ingress Decision Table (Hit Policy: `First`)

| # | Global Bucket | Endpoint Bucket | `rpc` Pending / `reqId` | `select("#")` Valid | `inFlight` Busy | Schema Valid | Action | Client `rpc` Reply |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | Empty | Any | Any | Any | Any | Any | Drop and count `RATE_LIMITED` | Silent drop (prevents flood reply) |
| 2 | OK | Empty | Any | Any | Any | Any | Drop and count `RATE_LIMITED` | `RATE_LIMITED` (if valid `u32` `reqId`) |
| 3 | OK | OK | `>= maxPending` or duplicate | Any | Any | Any | Drop and count `BUSY` | `BUSY` (if non-duplicate valid `reqId`) |
| 4 | OK | OK | OK or N/A | No | Any | Any | Drop and count `INVALID` | `INVALID` |
| 5 | OK | OK | OK or N/A | Yes | Yes | Any | Drop and count `BUSY` | `BUSY` |
| 6 | OK | OK | OK or N/A | Yes | No | No | Drop and count `INVALID` | `INVALID` |
| 7 | OK | OK | OK or N/A | Yes | No | Yes | Lock `inFlight`, run `pcall(handler)`, unlock | `{ ok = true, data }` or `INTERNAL` |

### 3.6 `App`

- `App.new(opts?)` shall accept optional `clock`, `players`, `onError`, and `bindToClose`.
- `app:add(name, service)` shall register a pre-constructed service object and throw on duplicate `name`.
- When `app:start()` runs, `App` shall execute every `service.init(scope)` sequentially in registration order.
- If any `service.init` yields or throws, then `App` shall abort `start()` with the coroutine `debug.traceback`.
- After all `init` callbacks succeed, `App` shall invoke registered `onReady` hooks (including `net.publish()`) and then spawn every `service.start(scope)`.
- `app:onPlayer(fn)` shall subscribe to `PlayerAdded`, invoke `fn(player, playerScope)` for existing players, and clean `playerScope` on `PlayerRemoving`.
- When `app:stop()` runs, `App` shall invoke every `service.stop()` in reverse order (LIFO), allowing yields up to `25` seconds total, then clean `app.scope`.

### 3.7 `Test` (`packages/test`)

- `packages/test` (`truss-test`, imported via `@truss-test` in repo tests) shall expose `FakeClock`, `MockPlayers`, `MockTransport`, and `fuzzEndpoint` so production builds of `packages/core` ship zero mock or fuzzer code.
- `packages/test` imports only public `@truss` modules (`@truss/Net`, `@truss/Schema`, `@truss/Signal`), never internal `@truss/Runtime`. Consumers outside this repository must configure a `.luaurc` `@truss` alias pointing to the installed `truss` source directory (and declare the `orellius/truss` Wally dependency once published).
- `MockTransport` shall support reliable delivery, unreliable drop, unreliable reordering, and `rpc` timeouts.
- `fuzzEndpoint(endpoint, harness)` shall send `nil`, `NaN`, `math.huge`, `-math.huge`, oversized strings, invalid UTF-8, wrong types, extra keys, deep tables, cyclic tables, extra arguments, and burst traffic.
- `fuzzEndpoint` shall fail the test if the server handler runs even once on rejected inputs.

## 4. Wave 2: `packages/sim` (`v0.2.0`)

Required modules under `packages/sim/src/`: `init.luau`, `State.luau`, `Effects.luau`, and `Sim.luau` (`<= 900` executable SLOC, `<= 6` files, zero `any`, zero `:: unknown ::`, depends only on `packages/core` via `@truss`).

### 4.0 Live Studio Spike Findings (`Workspace.AuthorityMode = Server`)

Verified live in Roblox Studio `0.751.0.7511587` (`2026-12-17`) on a blank test place (`truss-wave2-spike.rbxl`) with `Workspace.AuthorityMode = Enum.AuthorityMode.Server` and `solo_playtest` under `poor` network latency (`150 ms` min delay, `100 ms` jitter, `50%` loss):

- **Workspace configuration:** `Workspace.AuthorityMode` defaults to `Enum.AuthorityMode.Automatic` and accepts `Enum.AuthorityMode.Server`. `Workspace.SignalBehavior` and `Workspace.UseFixedSimulation` are not exposed properties in Studio `0.751` (Deferred events and fixed simulation are active automatically).
- **Simulation binding:** `RunService:BindToSimulation(fn, frequency?, priority?)` returns an `RBXScriptConnection` (there is no `UnbindFromSimulation` method). Callbacks receive `1` argument: `dt` (`0.01666666753590107`, `f32(1/60)` in `f64`). `Enum.StepFrequency` provides `Hz60` (default), `Hz30`, `Hz15`, `Hz10`, `Hz5`, and `Hz1`.
- **Prediction & rollback eligibility:** Both `Part` and `Folder` instances default to `Authoritative` on the server and `None` on the client; calling `RunService:SetPredictionMode(instance, Enum.PredictionMode.On)` on the client transitions both to `Predicted`. Attributes on both `Part` and `Folder` are already rolled back to the authoritative snapshot before `RunService.Rollback(time)` fires.
- **Attribute limits (enforced both inside and outside `BindToSimulation`):**
  - Maximum count: **`64`** attributes (`"Attribute count exceeds 64 attributes"` at `65`).
  - Maximum name length: **`50` bytes** (`"Attribute name exceeds 50 character limit"` at `51`).
  - Maximum string value length: **`50` bytes** (not UTF-8 codepoints: `25` 2-byte `"א"` chars = `50` bytes succeeds; `26` = `52` bytes fails). Raw binary bytes (`"\0\1\127\128\255"`) round-trip and replicate from server to client intact.
  - `buffer` is rejected (`"buffer is not a supported attribute type"`). `number` (exact `2^53 - 1` `int53` precision verified), `boolean`, `string`, `Vector3`, `CFrame`, `Vector2`, `Color3`, `UDim2`, `Rect`, `BrickColor`, `NumberRange`, and `EnumItem` succeed.
  - Maximum total serialized payload per instance: **`1024` bytes** (`"Attribute total payload exceeds 1024 bytes"`). Empirically observed capacities with 2-byte names: `64` booleans, `64` numbers (`64 * 16 = 1024`), `51` `Vector3`s (`51 * 20 = 1020`), `17` `CFrame`s (`17 * 58 = 986`), and `16` 50-byte strings (`16 * 62 = 992`). `State` therefore models per-attribute byte cost as `#name + 6 + valueSize` (`boolean = 1`, `number = 8`, `Vector3 = 12`, `CFrame = 50`, `string = 4 + maxBytes`).
- **Mutation restrictions inside `BindToSimulation`:** `Instance:Destroy()` throws (`"Function Instance.Destroy is not allowed for simulation callbacks"`). Setting `Instance.Parent = nil` on an existing DataModel instance throws (`"Writing to Instance.Parent is not allowed for simulation callbacks on Instances in the DataModel"`). Creating and parenting a brand-new `Instance.new("Part")` succeeds. `Instance:Destroy()` succeeds inside `RunService.PostSimulation`.
- **Critical clock and resimulation ordering traps:**
  - `RunService.Rollback(time)` fires with `1` argument on the `Workspace.DistributedGameTime` clock scale, with `RunService:IsResimulating() == false` inside the `Rollback` callback itself.
  - `Workspace.DistributedGameTime` stays **frozen** during every replayed `BindToSimulation` step (`IsResimulating() == true`). The client also simulates ahead of `DistributedGameTime` by its prediction lead (~`11` ticks observed under `poor` latency). `Sim` therefore tracks its own rollback-safe `simTime` clock (reset to `rollbackTime` on `Rollback`, incremented by `dt` at the start of each `Hz60` step).
  - `RunService.PostSimulation` fires after **every** resimulation step with `IsResimulating() == true`, and `Instance:Destroy()` is **silently allowed** there. `Sim` must therefore flush deferred despawns in `PostSimulation` only when `IsResimulating() == false`, and cancel queued despawns with `time > rollbackTime + epsilon` on `Rollback`.
- **Require-by-string aliases in Studio:** Rojo `7.7.1` does not serialize `.luaurc` files, and Roblox Studio `0.751` rejects `@truss/...` without a native `.config` `ModuleScript` returning `{ luau = { aliases = { ... } } }`. Furthermore, `DataModel[".config"]` does **not** replicate to clients, so `.config` must be placed inside replicated/service containers (such as `ReplicatedStorage`, `ServerScriptService`, and `StarterPlayerScripts`), while `.luaurc` stays at repo root for `luau-lsp` and `lune`.

### 4.1 `State`

- `State` shall expose field constructors: `bool`, `uint(bits, default?)`, `int(bits, default?)`, `fixed(bits, scale, default?)`, `number`, `string(maxBytes?, default?)`, `vec3`, and `cframe`.
- `State.define(fields, options?)` shall deterministically pack bit-level fields (`bool`, `uint`, `int`, `fixed`) into 32-bit unsigned `bit32` words stored in `number` attributes (`{prefix}w0`, `{prefix}w1`, ...) and store remaining fields in compact named attributes (`{prefix}a0`, `{prefix}a1`, ...).
- `State.define` shall fail fast if the resulting layout exceeds `64` attributes, any attribute name exceeds `50` bytes, any string field declares `maxBytes > 50`, or `estimatedBytes` exceeds `1024` bytes.
- `State.define` shall expose `InferState<Fields>`, `PartialState<Fields>`, and `StateAccessors<Target, Fields>` user-defined type functions under `LuauSolverV2`, providing O(N) typed `schema.fields.<name>.get(target)` / `set(target, value)` and `view.fields.<name>.get()` / `set(value)` accessors without function-intersection overload limits, and rejecting non-table, indexer, or non-field entries statically and at runtime (descriptors are validated against a module-private weak-key registry).
- `schema.init`, `schema.read`, `schema.write`, and `schema.bind` shall batch bit-word writes so `SetAttribute` is invoked at most once per dirty 32-bit word per call. `schema.write` shall validate all fields (including unknown keys, which Luau width subtyping on `read` tables allows statically) before issuing any `SetAttribute` call.

### 4.2 `Effects`

- `Effects.new(options?)` shall queue side effects keyed by `key` with timestamp `simTime` and optional `undo` (or cleanup function returned by `play`; `EffectPlay` accepts both `() -> EffectUndo?` and `() -> ()`).
- `effects:emit(key, simTime, play, undo?)` shall require a finite `simTime` and defer execution until `effects:flush(currentSimTime?)` (invoked in `PreRender`). Re-emitting an already-queued key with `simTime >= existing.time` or an already-confirmed active key shall be a no-op that preserves its earliest timestamp; `onRollback` and `flush` (when given `currentSimTime`) shall also require finite timestamps.
- When `effects:onRollback(rollbackTime)` runs, `Effects` shall drop unplayed queued entries with `time > rollbackTime + epsilon` and mark already-played active entries with `time > rollbackTime + epsilon` as unconfirmed without immediately calling `undo`.
- If resimulation re-emits an active `key` before `flush`, `Effects` shall re-confirm it without re-running `play` (zero double-fire or flicker).
- When `effects:flush` runs, `Effects` shall invoke `undo` (via `pcall`) for any active entry still unconfirmed, invoke `play` (via `pcall`) once in FIFO order for newly queued entries, and prune confirmed active entries older than `historyWindow` (default `2` seconds).

### 4.3 `Sim`

- `Sim.new(options?)` shall wrap `RunService` (or an injected mock `RunServiceLike`), maintain a rollback-safe `simTime` clock reset on `Rollback(time)` and incremented by `dt` at `Hz60` priority `-1000000`, wire an owned `Effects` instance to `Rollback` and `PreRender`, and manage all subscriptions inside a `Scope`.
- `sim:step(callback, frequency?, priority?)` shall bind to `BindToSimulation`, invoke `callback(dt, simTime, isResimulating)`, and return an idempotent `ConnectionLike` handle released from `Sim` tracking upon `Disconnect()`.
- `sim:emitEffect(key, play, undo?)` shall be a no-op when `IsClient()` is `false` so shared simulation steps never accumulate unflushed effects on the server (call `sim.effects` directly for manual headless flushing).
- `sim:despawn(instance)` shall defer `Destroy()` to `PostSimulation` when `IsResimulating() == false`, deduplicating instances and cancelling entries stamped `time > rollbackTime + epsilon` on `Rollback`. For client-predicted destruction across network RTT, callers should hide visuals via `emitEffect` with `undo` and call `despawn` on the authoritative server.
- `sim:destroy()` shall disconnect all owned engine signals and destroy its `Effects` instance.

## 5. Wave 3: `packages/replay` (`v0.3.0`)

Required modules under `packages/replay/src/`: `init.luau`, `Probe.luau`, `Tape.luau`, and `Runner.luau`.
`packages/replay/src` shall stay within `700` executable SLOC and `5` `.luau` files with zero `any` occurrences and zero `:: unknown ::` casts.
`packages/replay` shall operate without requiring `packages/sim` at runtime and shall accept `Sim` or `Net` callbacks via structural helpers.

### 5.1 `Probe`

- `Probe.hash(value, options?)` shall compute a deterministic unsigned 32-bit FNV-1a checksum (`0..4294967295`) across `nil`, `boolean`, `number`, `string`, `buffer`, `Vector3`, `CFrame`, and tables.
- `Probe.hash` shall serialize numbers via IEEE-754 64-bit bytes so `-0` hashes differently from `+0`.
- `Probe.hash` shall emit a canonical `NaN` tag by default and shall throw when `rejectNaN = true` is set.
- `Probe.hash` shall sort table keys by deterministic type rank (`boolean`, numeric `number`, `string`) regardless of insertion order.
- `Probe.hash` shall reject unsupported values, non-primitive table keys, ancestor cycles, and nesting exceeding `maxDepth` (default `32`).
- `Probe.diff(expected, actual, options?)` shall emit deterministic dotted-path entries (`added`, `removed`, `changed`) comparing `buffer` contents byte-for-byte and honoring `-0` and canonical `NaN`.
- `Probe.new(options?)` shall emit checksums and diffs (`snapshot`, `rollback`, `ingress`) to listeners, support `attachRollback`, `wrapIngress`, and `attachRecorder`, and expose idempotent `destroy()`.

### 5.2 `Tape` and Binary Format (`TRSP` v1)

All multi-byte integers in a `TRSP` buffer are unsigned little-endian values:

| Section | Offset / Order | Field | Type | Constraints |
| :--- | :--- | :--- | :--- | :--- |
| Header | `0..3` | `magic` | `4` ASCII bytes | Must equal `"TRSP"` |
| Header | `4..5` | `version` | `u16` | Must equal `1` |
| Header | `6..7` | `flags` | `u16` | Must equal `0` in v1 |
| Header | `8..11` | `seed` | `u32` | `0..4294967295` |
| Header | `12..13` | `tickRate` | `u16` | `0..65535` (default `60`) |
| Header | `14..15` | `eventCount` | `u16` | `0..65535` |
| Header | `16..19` | `recordCount` | `u32` | `<= maxRecords` and `offset + recordCount * 16 <= totalBytes` |
| Header | `20..23` | `reserved` | `u32` | Must equal `0` in v1 |
| Event Entry | Repeated `eventCount` times | `nameLen`, `name` | `u16`, UTF-8/raw bytes | `1 <= nameLen <= maxEventNameBytes`, unique names |
| Record | Repeated `recordCount` times | `tick`, `playerIndex`, `eventId`, `stateHash`, `payloadLen`, `payload` | `u32`, `u16`, `u16`, `u32`, `u32`, bytes | `1 <= eventId <= eventCount`, `payloadLen <= maxPayloadBytes` |

- `Tape.Recorder.new(options?)` shall validate every `append(tick, playerIndex, eventName, payload?, stateHash?)` input, intern `eventName`, grow its `buffer`, and enforce `maxRecords` and `maxBytes`.
- `Tape.decode(input, options?)` shall throw and `Tape.tryDecode(input, options?)` shall return `(false, reason)` on bad magic, unsupported version, nonzero flags or reserved fields, duplicate event names, out-of-range `eventId`, truncated frames, exceeded caps, or trailing bytes.
- `Tape.encode(tapeData, options?)` shall serialize any valid `TapeData` table into an identical `TRSP` v1 `buffer`, and `Tape.withRecords(tapeData, records)` shall return a frozen copy with cloned records.

### 5.3 `Runner` and Input Shrinking

- `Runner.replay(tape, driver, options?)` shall decode binary input if given, call `driver.reset(seed, tickRate)` once, and invoke `driver.apply(record, index)` in record order.
- Where `driver.stepTick` is provided, `Runner.replay` shall step elapsed ticks (`prevTick .. record.tick - 1`) before applying a higher tick and step the final tick afterward.
- Where `verifyHashes` is enabled (default `true`), `Runner.replay` shall compare `Probe.hash(driver.getState())` against `record.stateHash` after each `apply`.
- When a hash mismatches, `Runner.replay` shall record `recordIndex`, `tick`, `playerIndex`, `eventId`, `event`, `expectedHash`, `actualHash`, and `Probe.diff` entries against any supplied `expectedStates` or `baselineDriver`.
- `Runner.shrink(tape, predicate, options?)` shall check `predicate(original)` first, return `{ reproduced = false }` when it passes, and apply deterministic `ddmin` with single-record removal up to `maxAttempts` (default `1000`) otherwise.

## 6. Wave 4: `cli/` (`truss-cli` `v0.4.0`)

`truss-cli` is an optional Rust binary (`cli/`, `publish = false`, `#![forbid(unsafe_code)]`) built on `full_moon 3.2` (`features = ["luau"]`). Every Luau runtime package (`packages/core`, `packages/test`, `packages/sim`, `packages/replay`) shall remain 100% usable without installing `truss-cli`.

### 6.1 Parsing, I/O, and Zero-IDL Annotations

- `truss-cli` shall parse standard `--!strict` Luau files without requiring a custom IDL syntax.
- `truss-cli` shall read directives exclusively from standard Luau comments (`-- @truss ...`) attached to `export type` blocks, table fields, or module headers so input files stay valid under `luau-lsp` (`LuauSolverV2`), `selene`, and `stylua`.
- `truss-cli` shall bound every source file read to `4 MiB` (`File::open` + `.take(limit + 1)`) and exit `2` if a file exceeds the limit or fails UTF-8 decoding.
- `truss-cli` shall reject any output path containing `..`, absolute components, or symlink escapes outside the canonicalized `--out` directory.
- If an input file contains an unknown `-- @truss` directive, unknown option key, untyped `any`/`unknown` field, generic annotated `export type`, or bare `Instance` without `@truss instance(ClassName)`, then `truss-cli gen` shall fail closed and exit `2`.

### 6.2 Code Generation (`truss-cli gen`)

- Every generated `.gen.luau` file shall begin with `--!strict` on line 1, use Tabs with `<= 120` column width, emit zero `any`, zero `:: unknown ::`, zero `<<T>>`, and zero `{ read T }` array syntax (`stylua 2.5.2` safety).
- Generated output shall pass `stylua --check`, `selene`, `luau-lsp analyze` (`LuauSolverV2`), and `lune run`.
- For `-- @truss net`, `truss-cli gen` shall emit `<Name>.net.gen.luau` using `Net.define`, enforce `rate` (or `rate=unlimited` -> `Net.UNLIMITED`) on every `c2s` and `rpc`, enforce `(Req) -> Res` signatures on `rpc`, reject reserved wire names (`__truss_rpc_req`, `__truss_rpc_res`), and reject `maxBytes > 900` on unreliable endpoints.
- For `-- @truss codec` (and `codec=buffer` endpoints), `truss-cli gen` shall emit bounds-checked `buffer` `encode`/`decode` functions wrapped in `Schema.codec(Schema.buffer(...), decode, encode)` that reject truncated buffers, trailing bytes, non-finite floats, invalid booleans, and invalid UTF-8.
- For `-- @truss state`, `truss-cli gen` shall emit `<Name>.state.gen.luau` using `State.define` and fail closed at build time if the layout exceeds Roblox Studio `0.751` limits (`> 64` attributes, `> 50`-byte attribute names or string values, `> 1024` estimated bytes, or any `buffer` field).
- For `-- @truss service` modules, `truss-cli gen` shall emit `boot.gen.luau` with explicit `require(...)` calls and `App.new` registration in deterministic topological order, failing closed on duplicate names, missing dependencies, or cycles.

### 6.3 Static Security Audit (`truss-cli audit`)

`truss-cli audit` performs conservative, single-file, intra-procedural AST analysis. It does not trace cross-module call graphs or dynamic metatable yields unless a function name is listed in the built-in Roblox yield table or passed via `--yield-fn`. Any finding may be suppressed on the same or preceding line with `-- truss-audit-allow: <rule-name> (<reason>)`.

#### DMN Audit Rule Table (Hit Policy: `Unique`)

| Rule ID | Rule Name | Severity | Trigger Condition | Exit Code |
| :--- | :--- | :--- | :--- | :--- |
| `TRUSS001` | `forbidden-api` | `error` | `:InvokeClient`, `.InvokeClient`, `Instance.new("RemoteFunction")`, `_G`, `shared`, `getfenv`, `setfenv`, or `loadstring` | `1` |
| `TRUSS002` | `unchecked-instance` | `error` | Server remote handler (`OnServerEvent:Connect`, `OnServerInvoke`, `server:on`, `server:handle`) parameter `>= 2` typed or used as an `Instance` without `:IsDescendantOf(...)` | `1` |
| `TRUSS003` | `yield-toctou` | `error` | Server remote handler executes state check (`if` reading state) -> known yielding call (`task.wait`, `wait`, `coroutine.yield`, `*Async`, `:WaitForChild`, `client:call`, or `--yield-fn`) -> state write | `1` |
| Clean | None | None | Zero `error` findings across all scanned `.luau` files | `0` |
| Fault | I/O or Parse | `fatal` | Unreadable path, file `> 4 MiB`, or Luau syntax error | `2` |

- Where `--format json` is passed, `truss-cli audit` shall emit a valid JSON array of finding objects (`rule_id`, `rule_name`, `severity`, `path`, `line`, `message`, `hint`) sorted deterministically by `(path, line, rule_id, message)`.
