# Truss Brand Guidelines

`truss` takes its mark from Roblox's classic `TrussPart` and structural engineering: a tilted cross-braced frame locked around a compact core hub.

## Color Palette

| Role | Name | Hex | Stop Range |
| :--- | :--- | :--- | :--- |
| Canvas (Dark) | Obsidian | `#080B12` | `#111827` -> `#080B12` |
| Canvas (Light) | Drafting Paper | `#F1F5F9` | `#FFFFFF` -> `#F1F5F9` |
| Frame (Dark) | Chalk Steel | `#F1F5F9` | Solid |
| Frame (Light) | Carbon Ink | `#0F172A` | Solid |
| Struts (Dark) | Slate Beam | `#526D92` | Solid |
| Struts (Light) | Draft Slate | `#8093AC` | Solid |
| `core` (`truss`) | Blueprint Cobalt | `#2E7CF6` | `#5AA2FF` -> `#1E60D5` |
| `sim` (`truss-sim`) | Signal Emerald | `#10B981` | `#34D399` -> `#059669` |
| `replay` (`truss-replay`) | Telemetry Gold | `#EAB308` | `#FDE047` -> `#CA8A04` |
| `cli` (`truss-cli`) | Forge Vermilion | `#EA580C` | `#FB923C` -> `#C2410C` |

## File Inventory

| File | Dimensions | Use |
| :--- | :--- | :--- |
| `banner-dark.svg`, `banner-light.svg` | `1280x360` | README hero via `<picture>` with `prefers-color-scheme`. |
| `wordmark-dark.svg`, `wordmark-light.svg` | `590x180` | Docs headers and release posts (pure-vector wordmark paths). |
| `logo-mark-dark.svg`, `logo-mark-light.svg` | `512x512` | Transparent standalone emblem for dark or light surfaces. |
| `logo-mark-mono-white.svg`, `logo-mark-mono-black.svg` | `512x512` | Single-color print, badges, and overlays. |
| `favicon.svg` | `64x64` | Browser and documentation tab icon. |
| `icons/core.svg`, `sim.svg`, `replay.svg`, `cli.svg` | `512x512` | Dark rounded tile icons per package. |
| `icons/truss-light.svg` | `512x512` | Light rounded tile icon. |
| `icons/truss-icon-512.png`, `truss-icon-256.png` | `512`, `256` | Raster dark icons for Roblox Creator Store, Discord, and avatars. |
| `icons/truss-icon-light-512.png` | `512x512` | Raster light icon. |
| `social-preview.png` | `1280x640` | GitHub repository social preview (Settings -> General -> Social preview). |

## Usage Rules

- Keep at least `20%` clearspace around the mark.
- Pair `*-dark.svg` exclusively with dark surfaces and `*-light.svg` exclusively with light surfaces.
- Do not stretch, re-rotate away from `-12deg`, or replace the cobalt core on the primary `truss` mark.
