# AGENTS.md

Instructions for contributors and AI coding agents working in `truss`.
Read `README.md` (especially `The Why`), `docs/SPEC.md`, and `docs/ROADMAP.md` before changing any code.

## 1. Repository Status and Licensing (Hard Gate)

- **Visibility:** `github.com/Orellius/truss` stays private until explicit maintainer approval.
- **License:** MIT (see root `LICENSE`). Keep `license = "MIT"` in package manifests, and keep `private = true` in every `wally.toml` until explicit maintainer approval to publish on Wally. Do not publish packages or change repository visibility on your own.
- **No personal or secret leakage:** Never commit `.env` files, tokens, credentials, `*.rbxl` binaries with private assets, or machine-specific absolute paths.

## 2. Architecture and Hard Caps

`truss` is a modular framework split into independent packages.
`packages/core` has zero external dependencies and ships no test harness code.
`packages/test` is an optional dev package (`truss-test`) containing deterministic harnesses and `fuzzEndpoint`.
`packages/sim` and `packages/replay` depend only on `packages/core` (and `replay` may integrate optionally with `sim`).
`cli/` is an optional Rust accelerator and is never required to run any Luau package.

`scripts/budget.luau` enforces executable SLOC caps (excluding blank lines, comments, and `type` / `export type` / `type function` declarations), file caps, `--!strict` headers, `any` limits, and a ban on `:: unknown ::` double-casts, exiting `1` on any violation:

| Package | Path | Max SLOC | Max `.luau` Files | External Deps |
| :--- | :--- | :--- | :--- | :--- |
| `truss` | `packages/core/src` | `2000` | `9` | `0` |
| `truss-test` | `packages/test/src` | `600` | `5` | `core` (via `@truss` alias) |
| `truss-sim` | `packages/sim/src` | `900` | `6` | `core` only |
| `truss-replay` | `packages/replay/src` | `700` | `5` | `core` (optional `sim`) |
| `truss-cli` | `cli/` | Uncapped | Rust only | Optional at build time |

## 3. Non-Negotiable Invariants

1. **Never weaken `scripts/budget.luau`.** If a change exceeds a cap, shrink or remove existing code instead of raising limits.
2. **Strict Luau and New Type Solver everywhere.** Start every `.luau` file with `--!strict` and analyze under `LuauSolverV2` (`--settings=.vscode/settings.json`).
3. **Strict `any` and cast ceiling.** Zero `any` occurrences outside `Schema.luau` and `Net.luau`. At most `4` combined inside those two files, each annotated on the same line with `-- truss-any: <reason>`. Zero `:: unknown ::` double-casts anywhere under `packages/*/src/`.
4. **Forbidden APIs in runtime code.** Never use `InvokeClient`, `RemoteFunction`, `_G`, `shared`, `getfenv`, `setfenv`, or `loadstring` under `packages/*/src/`.
5. **No hidden magic or singletons.** Use direct `require` and explicit `create(deps)` factories wired in a Composition Root. Never add string-based `GetService("Name")` registries.
6. **Fail-closed networking.** Every client-to-server endpoint requires both a `Schema` and a rate limit (or the explicit `Net.UNLIMITED` sentinel). Never add an untyped `anyTable` combinator. Never allow `UnreliableRemoteEvent` endpoints to declare `maxBytes` above `900` bytes at `Net.define` time.
7. **Strict scope firewall.** Never add UI libraries, React wrappers, DataStore wrappers, `Promise`, monetization wrappers, localization, Studio plugins, or gameplay systems (inventory, currency, shops, combat, quests, audio, input).
8. **Deferred-safe and 2026-ready.** Never depend on `Workspace.SignalBehavior = Immediate`.

## 4. Contributor Workflow

1. **Follow wave order.** Check `docs/ROADMAP.md` and work only on the active wave until every exit gate for that wave passes.
2. **Branch cleanly.** Create a short-lived kebab-case branch off `main` (`feat/`, `fix/`, `refactor/`, `docs/`, `chore/`, `test/`). Keep `main` releasable.
3. **Keep diffs surgical.** Change only files required for the task. Match `stylua.toml` and `selene.toml`. Do not reformat or refactor unrelated code.
4. **Edit code on disk only.** Edit `.luau` files, project files, and configs in Git and sync via Rojo. Never overwrite repository scripts directly inside Roblox Studio (`multi_edit` is blocked by the `RojoGuard` hook in Rojo workspaces). Use official Roblox `StudioMCP` (`roblox-studio` MCP: `list_roblox_studios`, `list/open/close/save_place`, `start_stop_play`, `execute_luau`, `screen_capture`, `get_console_output`) strictly for DataModel inspection, isolated test places, live playtests, and Output logs; use `axle_ui` (when available) for Studio-UI-only dialogs (e.g. Start Server & Clients, Device Emulator). When using the local `roblox-dev` plugin, follow its skill router (`roblox-luau`, `roblox-networking`, `luau-auditor`, `roblox-sec-auditor`).
5. **Verify engine behavior live.** Never guess undocumented Roblox runtime behavior. Wave 2 (`packages/sim`) requires a live Studio spike on `Workspace.AuthorityMode = Server` before finalizing code.
6. **Test every logic change.** Add or update Lune tests under `tests/`. For bug fixes, write a failing reproduction test first.
7. **Version in lockstep.** On every `feat`, `fix`, or breaking PR, bump `VERSION` and every touched `wally.toml` version together and add an entry to root `CHANGELOG.md`. Skip version bumps on pure `docs`, `chore`, `ci`, or `test` changes.
8. **Commit hygiene.** Use Conventional Commits (`<type>(<scope>): <imperative summary>`). Include zero AI attribution in commits or PR descriptions.
9. **When stuck.** After two failed fix attempts on the same defect, stop editing and report the failing evidence, root-cause hypotheses, and proposed options.

## 5. Toolchain and Verification Commands

Install pinned versions from `rokit.toml` via `rokit install`.
Provide Roblox global definitions at `globalTypes.d.luau` (gitignored) for `luau-lsp`.

```bash
lune run scripts/check.luau
```

`scripts/check.luau` runs `stylua --check`, `selene packages scripts`, `lune run scripts/budget.luau`, `wally manifest-to-json` (`core`, `test`, `sim`, and `replay`), `rojo sourcemap`, `luau-lsp analyze --settings=.vscode/settings.json --definitions=globalTypes.d.luau --sourcemap=sourcemap.json packages`, `rojo build` (`core`, `test`, `sim`, and `replay`), and `lune run tests`.

Remove generated `build.rbxm`, `build.test.rbxm`, `build.sim.rbxm`, `build.replay.rbxm`, and `sourcemap.json` files after verifying if they are not needed locally.
