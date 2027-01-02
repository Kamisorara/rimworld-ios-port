# Port17 — RimWorld 1.7 on iOS (unofficial)

[![Build](https://github.com/Kamisorara/rimworld-ios-port/actions/workflows/m2-host.yml/badge.svg)](https://github.com/Kamisorara/rimworld-ios-port/actions/workflows/m2-host.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**English** | [简体中文](README.zh-CN.md)

> **Unofficial fan project — not affiliated with Ludeon Studios.**
> Port17 ships no game files and sells nothing. It runs only the files of a copy of RimWorld that **you already own on Steam**; without them there is nothing to run. See [Legal](#legal).

Port17 is an open-source compatibility layer that runs the Windows (Steam) build of **RimWorld 1.7** — Ludeon's Waylith engine, .NET code over a Vulkan renderer — on iPhone and iPad. No jailbreak, and no repackaged game: you copy the files over from your own Steam installation, and Port17 supplies the rest: its own .NET runtime, Vulkan on Metal, touch controls, mod support and a Steam Workshop downloader.

**Current build: 0.4.102** (2 January 2027, [Release v0.4.102](https://github.com/Kamisorara/rimworld-ios-port/releases/tag/v0.4.102)). The project is in active development; [docs/PLAN.md](docs/PLAN.md) is the round-by-round record.

## Status

Tested on an iPad (M4, iOS 27).

| Area | State |
|---|---|
| Game | Boots to the menu, generates new worlds, runs colony maps, saves and loads — the base game plus the DLCs you own |
| Speed | .NET code is JIT-compiled on the device (see [How it works](#how-it-works)) |
| Controls | Touch: tap, double tap, long-press for right-click, hold-then-drag box selection, two-finger zoom, tap assist, inertial scrolling, on-screen left/right mouse buttons, a key wheel (a ring of keyboard keys) and the soft keyboard for text fields |
| Screen | Landscape only: the two landscape orientations flip with the device; portrait is not supported (it breaks the game's UI), and launching while holding the device upright still comes up in landscape |
| Language | The game's own languages; a Simplified Chinese font and an emoji fallback font are bundled so that CJK text renders |
| Mods | Load with the game, Harmony mods included; import a mod as a `.zip` or a folder; a community load-order rule set is shipped |
| Steam Workshop | Sign in with your Steam account (QR code or password), browse your subscriptions, download and install mods; with **Count on Steam** on, your playtime counts on Steam |
| Saves | Import save files (`.rws`); compare, pull and push saves through Steam Cloud; back up saves and settings to a zip |

### Not there yet

- **Every launch needs a JIT session.** iOS does not let an ordinary app create executable memory, so Port17 has to be started through StikDebug (see [Install](#install)). Opened the normal way it stops with a notice and the game does not start.
- **Little Steam integration.** Achievements and the other Steam features are unavailable; Steam is used to download Workshop mods and, if you turn on **Count on Steam** in the Workshop window, to count your playtime.
- **No file watchers.** Mods that wait for files to change are never notified.
- **Memory.** iOS kills the app outright when it passes its memory limit. Since 0.4.45 the app keeps a memory ledger (see `port17-status.txt`) and the trimmer runs on iOS; since 0.4.46 it also trims on its own when the allowance left runs low (`mobile.txt`: `trimIosHeadroom`); since 0.4.47 a second lane walks the footprint down before that floor is ever reached on smaller (8 GB) devices (`trimIosGrowthMb`, active only under `trimIosDamperCeiling`). Long sessions with large mod lists are still untested.
- **A few PC-only APIs are missing.** External programs cannot be started (links open in Safari instead); a mod that needs one of them may fail — report it with `coreclr-stderr.log`.

Port17's own launcher supports English and Simplified Chinese. Starting in 0.4.77, choose **Language → English / 中文** on the Tools tab; the launcher remembers the choice. Its four tabs are `启动` (*Start*), `Mod` (mods), `创意工坊` (*Steam Workshop*) and `工具` (*Tools*); `启动游戏` is *Start the game*, `导入游戏资源` *Import game resources* (in Tools), and `导出存档与日志` *Export saves and logs*.

## How it works

- **Runtime.** A self-built hybrid .NET 11 runtime (`dotnet/runtime` v11.0.0): CoreCLR with the RyuJIT compiler linked in plus an interpreter. Three source patches go on top: [`patches/dualjit-arena.patch`](patches/dualjit-arena.patch) lets the JIT work from a pre-blessed arena, [`patches/loaderheap-data.patch`](patches/loaderheap-data.patch) keeps the runtime's own data out of that arena and logs the arena occupancy as `[rw17-arena] usage:` lines, and [`patches/waylithclr-corelib.patch`](patches/waylithclr-corelib.patch) re-creates the `WaylithClr.*` runtime switches the engine relies on. Microsoft's own iOS runtime is interpreter-only.
- **Executable memory.** At start-up the app raises a `brk` request. A debug session running [`probe/stikdebug/rw17-jit26.js`](probe/stikdebug/rw17-jit26.js) allocates a 128 MiB executable arena on the app's behalf, complete with a writable alias, hands over its address and detaches; from then on the runtime allocates from that arena.
- **Graphics and audio.** Vulkan on Metal through MoltenVK. The engine's windowing and input code talks to a GLFW-API shim with a UIKit back end ([`host/glfw/`](host/glfw/)); audio goes through Core Audio.
- **On-device set-up.** The first run patches the game's own assemblies in place with Mono.Cecil ([`setup/`](setup/)): machine type, OS detection and a short list of APIs that do not exist on iOS. No PC-side tool is needed.
- **Managed layer.** [`hooks/`](hooks/) and [`mobile/`](mobile/) load with the game as a start-up hook: runtime shims for the engine, touch input, mod import and preparation, Harmony/MonoMod support, and small per-app fixes for iOS.
- **Workshop.** [`workshop/`](workshop/) is a Steam Workshop downloader built on SteamKit2 that runs inside the game.
- **Launcher first (0.4.75).** The app opens on its launcher. The engine is already running on the main thread but waits for its window scene while the launcher shows this launch's JIT arena, the enabled mods (`ModsConfig.xml`) and the remembered Steam sign-in; tap `启动游戏` to hand the scene over and load the game. Create an empty `port17-engine-first.on` in the app's Documents folder to go straight into the game again. Design notes: [`docs/LAUNCHER-FIRST.md`](docs/LAUNCHER-FIRST.md).
- **Launcher pages (0.4.76).** The launcher's `Mod` tab is native (it reads the mods' `About/About.xml` and writes `ModsConfig.xml` itself, with RimSort-style auto-sorting from the community rules file), so it works without a JIT session. The `创意工坊` tab signs in to Steam, searches the Workshop and downloads mods before the game loads: in a JIT session the engine's runtime is already up, and a small bridge (`hooks/LauncherBridge.cs` → `host/glfw`) lends it to the launcher, so the game's own Workshop window later finds the same session and download list.
- **Launcher language (0.4.77).** The native launcher UI can switch between Simplified Chinese and English. The selected language is also passed to the managed Workshop/Steam messages.
- **Build.** The IPA is produced entirely on GitHub Actions (a macOS runner) by [`host/build-ipa.sh`](host/build-ipa.sh).

## Install

### 1. Get the app

- **Release package:** the latest version on the [Releases](https://github.com/Kamisorara/rimworld-ios-port/releases) page (v0.4.102, with a SHA256 checksum) — no GitHub account needed to download.
- **Latest build:** GitHub Actions → [M2 Host](https://github.com/Kamisorara/rimworld-ios-port/actions/workflows/m2-host.yml) → latest green run → artifact `port17host-m2-ipa`. Downloading an artifact needs a GitHub account.

### 2. Sideload it

Install the IPA with SideStore, AltStore, LiveContainer or any other tool that signs apps with your Apple ID. No Apple developer account is needed.

### 3. Copy your game files

From **your own** RimWorld installation (Steam → `steamapps/common/RimWorld`, version 1.7.x), Port17 needs `Assets.zip`, `Version.txt`, `Data/`, `Rendering/` and the game's managed assemblies. The easiest way is to put them into one zip. Zipping every `.dll` in the folder is fine; the `.exe`, `steam_api64*` and the `.vdf` / `.html` files are not needed. Include the folders of DLCs only for DLCs you own.

Get the zip (or the files) onto the device by any of these:

- the `导入游戏资源` button on Port17's screen (called `更新游戏` in 0.4.61–0.4.76 and `导入 zip` before that) — the system file picker; works with iCloud Drive, AirDrop and other apps' folders;
- the Files app: *On My iPad/iPhone → Port17 → Documents*;
- USB, with Finder;
- *Share → Open with → Port17* on a `port17…zip` in the Files app.

The first launch rewrites those game files in place for iOS (about half a minute) and then asks you to launch once more.

**Importing game resources (0.4.61 or later, on the phone):** when RimWorld ships a new version, update your Steam copy on the PC, pack it again, get the archive onto the phone, then **open Port17 plainly (no StikDebug)** and tap **导入游戏资源** (Import game resources) in the launcher's `工具` (*Tools*) tab to pick it. Close Port17 fully and open it once to install: the archive is deleted once installed, and the old game folder is not kept either — only mods and settings are merged into the new one. **Saves, the Workshop sign-in, installed mods and the settings stay.** The first opening re-prepares the game files (about half a minute) and closes by itself; open it once more for the new version. Picked wrong? Pack the older version on the PC again and run Import game resources with it.

### 4. Launch it (JIT session)

iOS gives an ordinary app no executable memory, and this runtime needs it for JIT code. Every launch therefore goes through a debug session that hands Port17 an executable arena:

**LiveContainer (recommended, one-tap JIT, 0.4.72+):**

1. Install the Port17 IPA in LiveContainer. The IPA already ships with an `LCAppInfo.plist` containing the current script; open Port17 once **without** JIT (the launcher is enough; the game does not need to be installed yet) to refresh it. If LiveContainer was already open, fully close and reopen it once so it reloads the app list.
2. Port17 writes the current `rw17-jit26.js` as base64 into the app bundle's `LCAppInfo.plist` (`jitLaunchScriptJs` + `isJITNeeded=YES`). The launcher's **LC 一键 JIT** card should say **已配置，请关闭后从 LC 重新打开**.
3. Close Port17, long-press it in LiveContainer → **Settings → Launch with JIT**, choose **StikDebug** as the JIT enabler, then tap **Run**. LiveContainer passes the script to StikDebug through `stikjit://enable-jit?...&script-data=...`; StikDebug attaches by PID and runs it. No manual script import and no manual StikDebug launch are needed.

**SideStore (manual fallback):**

1. **Once:** install StikDebug and import its pairing file; install a VPN app that provides JIT (for example LocalDevVPN), switch it on and stay on the same Wi-Fi network; import [`rw17-jit26.js`](probe/stikdebug/rw17-jit26.js) into StikDebug straight from Port17's launcher — in its `工具` (*Tools*) tab tap **JIT 脚本** and pick StikDebug in the share sheet (or, from StikDebug's import, choose Files → On My iPad → Port17 → stikdebug). The script ships inside the IPA and is refreshed on every install; no computer needed.
2. **Every time:** in StikDebug run `rw17-jit26` with **Port17** as the target. Port17 waits for the arena (up to 120 seconds) and then opens its launcher — tap `启动游戏` to start the game; the script window can be closed once it reports `detached`.

### 5. Mods and saves

- **Mods:** import a `.zip` or a folder through Port17, or use the Workshop window on the game's Mods screen.
- **Workshop sign-in:** by QR code or password; a Steam Guard code is asked for when Steam requires it. The sign-in is kept in the app's private storage and survives updates. Neither your password nor the sign-in token is written to any log or export. **Count on Steam** is off by default; turned on, every launch signs in with the remembered sign-in and tells Steam you are playing RimWorld for as long as the game is in the foreground.
- **Saves:** `导出` shares a zip of your saves and settings together with the log files.

## Troubleshooting

Port17 keeps its logs in *Files → On My iPad/iPhone → Port17 → Documents*. Since 0.4.48 only the last round is kept: at every launch the previous round moves into `Documents/prev-log/` (`round.txt` marks which round it was), and the launch after that discards it:

| File | What it holds |
|---|---|
| `port17-ui.log` | Port17's launcher: install, set-up and engine start-up |
| `coreclr-stderr.log` | Game and .NET runtime output — the last run only |
| `engine-trace.log` | Engine timing marks, plus one line per memory warning and the session's memory peak |
| `port17-status.txt` | One-line status of the last session: JIT arena, execution mode, and since 0.4.45 the memory footprint, the allowance left and its peak (`mem_*`) |
| `port17-workshop.log` | Workshop sign-in, downloads and installs, and the playtime lease |
| `prev-log/` (since 0.4.48) | The previous round: the same files as above plus `logs/`, moved aside at launch and dropped one launch later |

When you report a problem, attach these files. For a black screen, start with `port17-ui.log` and `coreclr-stderr.log`.

## Build from source

The iOS app is built in the cloud; nothing Apple-specific is needed on your machine.

- **IPA:** push to `main` (changes under `host/`) or run the **M2 Host** workflow by hand; the artifact is `port17host-m2-ipa`. The other workflows build the patched runtime (**m1-probe**, also published as a release asset), the interpreter baseline (**interp-probe**) and a macOS debug build (**mac-debug**).
- **Managed layer:** `python scripts/build-portlayers.py` compiles `hooks/`, `mobile/` and `workshop/` into `prebuilt/` and rewrites the runtime's file-watcher stub. It needs the .NET SDK, Mono.Cecil, the Harmony assembly, a local RimWorld 1.7 installation and network access on the first run to fetch the Workshop's NuGet dependencies (same pinned versions and package hashes as `host/build-ipa.sh`; paths can be overridden with environment variables, `WORKSHOP_PKG` for the package cache). The result is byte-identical to the committed DLLs.

## Repository layout

| Path | What it is |
|---|---|
| `host/` | Native iOS host: UIKit app and launcher, GLFW-API shim, Vulkan forwarder to MoltenVK, audio, stand-ins for Windows libraries, and `build-ipa.sh` |
| `hooks/`, `mobile/` | Managed phone layer: start-up hook, runtime shims, touch input, mod support |
| `setup/` | On-device set-up that patches the game's assemblies |
| `workshop/` | Steam Workshop downloader |
| `scripts/` | Build and patch tools (`build-portlayers.py`, `check-facades.py`, `patch-harmony`, `patch-platform`, `unstub-watcher`) |
| `patches/` | CoreCLR source patches |
| `probe/` | Runtime probes and the StikDebug launch scripts |
| `runtime-out-hybrid/`, `prebuilt/` | Runtime pieces, managed binaries and facades copied into the IPA |
| `docs/` | Decision log and guides (Chinese) |

## Legal

**You must own the game.** This repository and its installers contain no RimWorld game files: no code, data, art, audio or text from the game is stored here or distributed with Port17. The app only runs files copied from a copy of RimWorld that you have bought on Steam, and it adapts that copy on your own device. Nothing here lets anyone play without buying the game first — Port17 depends on that purchase; it does not replace it.

**Why we consider this legitimate.** Port17 is a compatibility tool for owners of the game, in the same sense as a translation layer that lets an existing program run on another system. It is free and open source, it is not sold, and it redistributes nothing of RimWorld. The only source of game content is the player's own purchase.

**Trademarks.** RimWorld and the RimWorld logo are trademarks of Ludeon Studios, Inc. Steam and the Steam logo are trademarks of Valve Corporation. This is an unofficial, fan-made project: it is not affiliated with, endorsed by or sponsored by Ludeon Studios or Valve. The Workshop features sign in with your own Steam account and are subject to your Steam Subscriber Agreement.

If you are a rights holder and have a concern, please open an issue — it will be answered.

## License

Port17's own code is released under the [MIT License](LICENSE).

Everything else keeps its own license: the .NET runtime and CoreCLR (MIT), MoltenVK (Apache-2.0), Harmony and MonoMod (MIT), SteamKit2 (LGPL-2.1-only), protobuf-net (Apache-2.0), QRCoder and ZstdSharp (MIT — see [workshop/LICENSES.txt](workshop/LICENSES.txt)), Noto Sans SC ([OFL](host/app/fonts/LICENSE-OFL.txt)), and the further libraries fetched or compiled by the build (`host/build-ipa.sh`, `host/fetch-*.sh`).

## Documentation

The project's documentation is written in Chinese.

- [docs/PLAN.md](docs/PLAN.md) — decisions, every round of work, device verdicts and package records
- [docs/GAME-IMPORT.md](docs/GAME-IMPORT.md) — game files, import and directory layout in detail
- [docs/ENGINE-NATIVE-CONTRACT.md](docs/ENGINE-NATIVE-CONTRACT.md) — native ABI between engine and host
- [docs/NET11-COMPARISON.md](docs/NET11-COMPARISON.md), [docs/PLAN-JIT26.md](docs/PLAN-JIT26.md), [docs/PERF-30FPS-PLAN.md](docs/PERF-30FPS-PLAN.md) — runtime study, JIT arena design, performance plan
