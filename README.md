<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="branding/banner-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="branding/banner-light.svg" />
    <img alt="truss: Modular, strict-typed, zero-dependency Roblox Luau framework" src="branding/banner-dark.svg" width="100%" />
  </picture>
</p>

<p align="center">
  <img alt="License: MPL-2.0" src="https://img.shields.io/badge/license-MPL--2.0-2E7CF6?style=flat-square&labelColor=0F172A" />
  <img alt="Luau strict" src="https://img.shields.io/badge/Luau-strict-3B82F6?style=flat-square&labelColor=0F172A" />
  <img alt="Core cap: <= 2,000 SLOC" src="https://img.shields.io/badge/core_cap-%E2%89%A4_2%2C000_SLOC-10B981?style=flat-square&labelColor=0F172A" />
  <img alt="Dependencies: 0" src="https://img.shields.io/badge/deps-0-EAB308?style=flat-square&labelColor=0F172A" />
  <img alt="Release: v0.4.0" src="https://img.shields.io/badge/release-v0.4.0-0EA5E9?style=flat-square&labelColor=0F172A" />
</p>

<p align="center">
  <a href="#the-why">The Why</a> &nbsp;&middot;&nbsp;
  <a href="#packages">Packages</a> &nbsp;&middot;&nbsp;
  <a href="#architecture">Architecture</a> &nbsp;&middot;&nbsp;
  <a href="#checks">Checks</a> &nbsp;&middot;&nbsp;
  <a href="#branding">Branding</a> &nbsp;&middot;&nbsp;
  <a href="#license">License</a>
</p>

---

> [!NOTE]
> `truss` `v0.4.0` is publicly available under `MPL-2.0` (Waves 1 to 4 complete, including the optional Rust `truss-cli`). Use it in closed-source commercial Roblox games without restrictions on your game code; improvements to `truss` source files themselves remain shared under MPL-2.0.

## The Why

I built `truss` after hitting three recurring walls in Roblox development:

1. **Archived, dynamically typed frameworks like Knit.** Knit helped thousands of Roblox games ship after `FilteringEnabled` arrived in 2015, and its creator officially archived it in July 2024 (following his August 2022 retrospective). Once Luau gained real static analysis and Studio gained modern IntelliSense, Knit's core architecture worked against the language.
2. **Bloated all-in-one game templates.** Trying to solve every Roblox problem inside one shared template quickly balloons past 100,000+ lines of Luau, dozens of feature flags, and rigid UI dependencies. Real games end up disabling almost every capability and skipping the server layer altogether, while still rewriting 1,000+ lines of hand-rolled remote registries, rate limiters, validators, and client state stores per project.
3. **Uncovered 2026 engine gaps.** When Roblox shipped `Server Authority` to full release in July 2026 (`BindToSimulation`, client prediction, rollback, and resimulation), it created the biggest architectural shift since `FilteringEnabled`. Plain Luau tables do not roll back, predicted `Instance` attributes enforce strict limits (64 attributes, 50-character names and strings, no `buffer` attributes), `Destroy()` is forbidden inside simulation callbacks, and effects fire twice on resimulation.

The name `truss` comes from Roblox's classic `TrussPart` and structural engineering: a minimal frame that carries real load with very little mass.

### What Pain `truss` Solves

| Source of Pain | What Goes Wrong in Practice | How `truss` Solves It |
| :--- | :--- | :--- |
| **Knit `GetService("Name")`** | String lookups destroy Luau type inference and autocomplete. | Direct `require` only. `Net.define` returns separate static types for `server` and `client`. |
| **Knit / AGF singletons** | Global singletons turn into disguised `_G` state and leak side effects across tests. | Explicit `create(deps)` factories wired in one Composition Root (`App`). No global registry and no runtime reflection required. |
| **AGF-style rigidity** | Every file is forced into a Service or Controller. | `App` is a thin lifecycle helper over ordinary `ModuleScript` files. |
| **Startup and shutdown races** | Yielding inside `Init` deadlocks startup. Remotes parented early drop or queue before handlers bind. Flat teardown breaks dependencies. | `init` runs sequentially and throws on yield with `debug.traceback`. Remotes stay unparented until `publish()` runs after all `init` calls. `stop` runs in reverse order (LIFO) within `25s`. |
| **Missing runtime validation** | Luau types are static and erase at runtime. Exploiters send `NaN`, `inf`, invalid UTF-8, sparse arrays, extra keys, deep tables, or extra arguments. | Composable `Schema` (no `anyTable`) checks finiteness, `utf8.len`, `maxDepth`, `maxNodes`, metatables, unknown keys, `Instance` ancestry, and `select("#")`. |
| **Remote security boilerplate** | Repeating `RemoteEvent` definitions, 15+ manual rate limiters, `inFlight` locks, and `PlayerRemoving` cleanup in every game. | One shared contract in `Net`. Enforces a global per-player bucket (`200/s`, below the ~`500/s` engine pool), per-endpoint limits, `inFlight` locks before the first yield, `maxPending` RPC caps, and aggregated `onReject` callbacks. |
| **`RemoteFunction` / `InvokeClient`** | `InvokeClient` can stall or crash the server on a misbehaving client. `RemoteFunction` breaks ordering relative to `RemoteEvent`. | Banned in CI. `rpc` uses one shared pair of `RemoteEvent` instances with `u32` request IDs, timeouts, and closed error codes (`INVALID`, `RATE_LIMITED`, `BUSY`, `TIMEOUT`, `INTERNAL`). |
| **`UnreliableRemoteEvent` traps** | Payloads above `1,000` bytes drop silently. Packets arrive out of order. | `Net.define` rejects `maxBytes > 900` at startup. Optional `ordered = true` drops stale sequence numbers. |
| **Framework bloat** | Frameworks silently absorb UI kits, DataStore wrappers, and gameplay systems until nobody wants to maintain them. | Hard CI caps in `scripts/budget.luau` (`<= 2,000` executable SLOC and `<= 9` files for `core`, excluding blanks, comments, and static type blocks, plus a ban on `:: unknown ::` double-casts). |
| **Server Authority friction (Wave 2)** | Developers fight attribute limits, duplicate VFX on resimulation, and invisible mispredictions. | Optional `packages/sim` (`<= 900` SLOC) packs typed rollback state into attributes with `RunService.Rollback(time)`, runs `Effects` once in `PreRender` with undo, and defers `Destroy()` to `PostSimulation`. |
| **Hard-to-reproduce bugs (Wave 3)** | Multiplayer dupes and rubberbanding are painful to inspect from console logs alone. | Optional `packages/replay` (`<= 700` SLOC) records compact binary tapes, emits field diffs on rollback, and replays deterministically in Lune. |
| **Type duplication (Wave 4)** | Pure Luau lacks decorators and reflection, forcing either `roblox-ts` or a separate IDL file. | Optional Rust `cli/` parses standard `--!strict` Luau and generates `Net` contracts, `buffer` codecs, `sim` packers, and explicit boot wiring without making the runtime depend on it. |

## Packages

Each package installs independently and enforces its own executable SLOC and file ceiling in CI (`scripts/budget.luau`). Blank lines, comments, and static type declarations (`type`, `export type`, `type function`) are excluded from SLOC so readability and strict typing are never penalized.

| | Package | Path | Hard Cap | Role | Wave |
| :---: | :--- | :--- | :--- | :--- | :--- |
| <img src="branding/icons/core.svg" width="24" height="24" alt="core" /> | **`truss`** | `packages/core` | `<= 2,000` SLOC, `<= 9` files | `Scope`, `Signal`, `Atom`, `Schema`, `RateLimit`, `Net`, `App` (0 deps) | Wave 1 (`0.1.0`) |
| <img src="branding/icons/core.svg" width="24" height="24" alt="test" /> | **`truss-test`** | `packages/test` | `<= 600` SLOC, `<= 5` files | Dev-only `FakeClock`, `MockPlayers`, `MockTransport`, `fuzzEndpoint` | Wave 1 (`0.1.0`) |
| <img src="branding/icons/sim.svg" width="24" height="24" alt="sim" /> | **`truss-sim`** | `packages/sim` | `<= 900` SLOC, `<= 6` files | Rollback-packed `State`, undoable `Effects`, deferred `Sim` for Server Authority | Wave 2 (`0.2.0`) |
| <img src="branding/icons/replay.svg" width="24" height="24" alt="replay" /> | **`truss-replay`** | `packages/replay` | `<= 700` SLOC, `<= 5` files | Rollback diff `Probe`, binary tape recorder, deterministic Lune replay | Wave 3 (`0.3.0`) |
| <img src="branding/icons/cli.svg" width="24" height="24" alt="cli" /> | **`truss-cli`** | `cli/` | Optional Rust binary | Zero-IDL Luau codegen and static security audits (never required at runtime) | Wave 4 (`0.4.0`) |

## Usage

Requires the Luau New Type Solver (`LuauSolverV2`, enabled in `.vscode/settings.json`). `Schema.struct` and `Schema.union` infer payload types automatically.

```luau
--!strict
local Truss = require(ReplicatedStorage.Packages.Truss)
local S = Truss.Schema
local Net = Truss.Net
local App = Truss.App

-- Inferred as `{ read id: string, read qty: number }` with no duplicate `type` alias.
local BuySchema = S.struct({
	id = S.key(),
	qty = S.int(1, 10),
})

local Shop = Net.define({
	buy = Net.c2s({ schema = BuySchema, rate = { burst = 5, perSec = 2 }, inFlight = true }),
	toast = Net.s2c({ schema = S.string({ max = 120 }) }),
})

-- Server Composition Root
local server = Shop.mountServer({ name = "Shop" })
local app = App.new()
app:add("shop", {
	init = function(scope)
		scope:add(server:on(Shop.endpoints.buy, function(player, item)
			server:fire(Shop.endpoints.toast, player, `Bought {item.qty}x {item.id}`)
		end))
	end,
})
app:onReady(function()
	server:publish()
end)
app:start()

-- Client
local client = Shop.mountClient({ name = "Shop" })
client:on(Shop.endpoints.toast, function(msg)
	print(msg)
end)
client:fire(Shop.endpoints.buy, { id = "sword", qty = 1 })
```

## Architecture

```mermaid
flowchart LR
    CORE["truss (packages/core) / 0 deps, <= 2,000 SLOC"]
    TEST["truss-test (packages/test) / dev-only, <= 600 SLOC"]
    SIM["truss-sim (packages/sim) / Server Authority, <= 900 SLOC"]
    REPLAY["truss-replay (packages/replay) / Probe & Tape, <= 700 SLOC"]
    CLI["truss-cli (cli/) / Optional Rust Codegen"]

    TEST -. dev .-> CORE
    SIM --> CORE
    REPLAY --> CORE
    REPLAY -. optional .-> SIM
    CLI -. generates code for .-> CORE
    CLI -. generates packers for .-> SIM
```

**Explicit exclusions:** `truss` never ships UI libraries, React wrappers, DataStore wrappers, monetization wrappers, `Promise`, `RemoteFunction`, `InvokeClient`, `_G`, or gameplay systems. Bring `ProfileStore`, `Charm`, `Jecs`, or React Luau directly when your game needs them.

## Documentation

| Document | Purpose |
| :--- | :--- |
| [AGENTS.md](AGENTS.md) | Guide for human contributors and AI coding agents. |
| [docs/ROADMAP.md](docs/ROADMAP.md) | Four sequential waves with strict exit gates. |
| [docs/SPEC.md](docs/SPEC.md) | EARS requirements and the DMN `Net` ingress table. |
| [branding/BRAND.md](branding/BRAND.md) | Palette tokens, logo usage rules, and asset inventory. |
| [CHANGELOG.md](CHANGELOG.md) | Release history (SemVer). |

## Checks

Install pinned tool versions with `rokit install`, provide gitignored `globalTypes.d.luau` (see `AGENTS.md`), then run:

```bash
lune run scripts/check.luau
```

`scripts/check.luau` runs `stylua --check`, `selene packages scripts`, `scripts/budget.luau`, `wally manifest-to-json`, `rojo sourcemap`, `luau-lsp analyze` (New Type Solver via `.vscode/settings.json`), `rojo build` (`core`, `test`, `sim`, and `replay`), and `lune run tests`.

Optional Rust CLI checks (`cli/`):

```bash
cargo fmt --manifest-path cli/Cargo.toml --check
cargo clippy --manifest-path cli/Cargo.toml --all-targets -- -D warnings
cargo test --manifest-path cli/Cargo.toml
```

## Branding

All vector marks, light/dark banners, wordmarks, package tile icons, and raster PNG exports (`512px`, `256px`, and `1280x640` GitHub social preview) live in [`branding/`](branding/). See [branding/BRAND.md](branding/BRAND.md) for color hex codes and clearspace rules.

## License

Licensed under the [Mozilla Public License 2.0 (MPL-2.0)](LICENSE). Copyright &copy; 2026 Orellius.

File-level copyleft: you may use `truss` inside commercial, closed-source Roblox games, while modifications to `truss` source files themselves must stay under MPL-2.0.
