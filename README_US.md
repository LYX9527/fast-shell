<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell v1.0.0 — Cross-Platform Native Terminal, Database, Messaging & API Workbench" width="100%">
</p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><img src="https://img.shields.io/badge/Release-v1.0.0-9f7aea?style=flat-square" alt="Release v1.0.0"></a>
  <img src="https://img.shields.io/badge/macOS_14+-Apple_Silicon_%7C_Intel-1f2937?style=flat-square&logo=apple" alt="macOS Apple Silicon & Intel">
  <img src="https://img.shields.io/badge/Windows_10%2F11-x64_%7C_ARM64-0f4c81?style=flat-square&logo=windows" alt="Windows x64 & ARM64">
  <img src="https://img.shields.io/badge/Core-Rust_%2B_Swift_6_%2B_Tauri_v2_%2B_Go-2d3748?style=flat-square" alt="Tech Stack">
  <img src="https://img.shields.io/badge/Database_%26_Kafka-Zero_JVM_.fsplugin-0d9488?style=flat-square" alt="Zero JVM">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38a169?style=flat-square" alt="MIT License"></a>
</p>

<p align="center"><strong>Work on a host in the terminal. Inspect its databases, streams, and APIs in the exact same window.</strong></p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>Download FastShell v1.0.0</strong></a>
  · <a href="#downloads--native-plugins">4-Platform Downloads</a>
  · <a href="#features">Features</a>
  · <a href="#architecture--tech-stack">Architecture</a>
  · <a href="#quick-start--verification">Quick Start</a>
  · <a href="#build-from-source">Build from Source</a>
  · <a href="README.md"><strong>简体中文</strong></a>
</p>

---

Debugging a production incident shouldn't mean juggling **five separate desktop apps**—a terminal client, Navicat, a Redis GUI, a Kafka tool, Postman, and Remote Desktop—just to trace one `Request ID`.

**FastShell** unifies **11 native engineering workbenches** into a single lightweight desktop window: tail logs over a 3-hop SSH bastion on the left, edit remote configs via SFTP or query PostgreSQL / MySQL / SQL Server / ClickHouse on the right, inspect Kafka consumer lag or replay an HTTP / SSE request below, and right-click any TraceID or Order ID to filter an open SQL table or locate a Redis key in one click.

> **FastShell v1.0.0 (Build 100) Stable Release is Here!**
> Now shipping natively across **four hardware targets**—**macOS Apple Silicon (`arm64`)**, **macOS Intel (`x86_64`)**, **Windows `x64`**, and **Windows `ARM64`**—with a **100% JVM-free native `.fsplugin` database & Kafka engine**, multi-cell batch SQL editing, multi-row TSV paste, database & user administration, and an integrated AI SQL Assistant. Read the **[v1.0.0 Bilingual Release Notes](docs/release-notes/1.0.0-build100.md)**.

<p align="center">
  <img src="docs/assets/fastshell-workbench-en.svg" alt="FastShell Unified Engineering Workbenches" width="100%">
</p>

---

## Downloads & Native Plugins

Grab the installer for your OS and CPU architecture from **[GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest)**. Every database and messaging client runs as **100% pure native machine code—no JDK, no JVM memory overhead, and no vendor JDBC JARs**:

| OS & CPU Architecture | Application Installer | Native `.fsplugin` Packages (On-Demand or Offline Import) |
| :--- | :--- | :--- |
| **macOS · Apple Silicon**<br>M1 / M2 / M3 / M4 (macOS 14+) | `FastShell-1.0.0-build100-macos-arm64.dmg`<br>`FastShell-1.0.0-build100-macos-arm64.zip` | `FastShell-Plugin-sql-1.0.0-macos-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.0.0-macos-arm64.tar.gz` |
| **macOS · Intel**<br>`x86_64` (macOS 14+) | `FastShell-1.0.0-build100-macos-x86_64.dmg`<br>`FastShell-1.0.0-build100-macos-x86_64.zip` | `FastShell-Plugin-sql-1.0.0-macos-x86_64.tar.gz`<br>`FastShell-Plugin-kafka-1.0.0-macos-x86_64.tar.gz` |
| **Windows · x64**<br>`x86_64` (Win 10 1809+ / Win 11) | `FastShell_1.0.0_x64-setup.exe` (NSIS)<br>`FastShell_1.0.0_x64_en-US.msi` (MSI) | *Pre-bundled out of the box inside installer*<br>Offline archives: `FastShell-Plugin-{sql,kafka}-1.0.0-windows-amd64.tar.gz` |
| **Windows · ARM64**<br>Snapdragon / ARM64 (Win 11) | `FastShell_1.0.0_arm64-setup.exe` (NSIS) | *Pre-bundled out of the box inside installer*<br>Offline archives: `FastShell-Plugin-{sql,kafka}-1.0.0-windows-arm64.tar.gz` |

- **Built-In Out-of-the-Box Engines:** Local Terminal, SSH / SFTP / Docker Inspector, RDP / VNC / Telnet / Serial / Mosh, `SQLite`, `ClickHouse`, `Redis`, `MQTT`, five Vector Databases (`Milvus`, `Qdrant`, `Weaviate`, `pgvector`, `Elasticsearch`), and the `API Workbench`.
- **On-Demand Native Plugins (one-click install in macOS or offline `.tar.gz` / `.fsplugin` import in Plugin Manager):**
  - `sql.fsplugin` (~7.5 MB): Connects directly to **PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, Dameng DM8, and KingbaseES**.
  - `kafka.fsplugin` (~3.8 MB): Full **Apache Kafka** broker, topic/partition, consumer-group lag, and zero-commit message preview & producer support.

---

## Architecture & Tech Stack

<p align="center">
  <img src="docs/assets/fastshell-architecture-en.svg" alt="FastShell v1.0.0 Cross-Platform Native Architecture" width="100%">
</p>

FastShell is engineered around **native OS hosts + a shared memory-safe Rust protocol core + process-isolated native data workers**, avoiding Electron bloat and JVM startup penalties:

| Layer | Technology Stack | Engineering Role & Guarantees |
| :--- | :--- | :--- |
| **macOS Native Host** | `Swift 6` · `SwiftUI` + `AppKit` · `SwiftTerm` · `WorkbenchKit` | Modular `WorkbenchCore` / `WorkbenchConnectors` / `WorkbenchUI` packages; live Light/Dark/System Core Animation themes; static C-ABI linkage with Hardened Runtime enabled. |
| **Windows Native Host** | `Tauri v2` (Rust Host) · `React 18` · `TypeScript` · `WebView2` | Custom frameless unified titlebar with 1:1 visual, layout, context-menu, and shortcut parity; links `fastshell-engine` directly in Rust alongside `fastshell_rdp.dll`. |
| **Shared Rust Core (`core/`)** | `Rust 1.100` · `tokio` · `russh 0.65` (audited rekey patch) · `IronRDP` | Powers POSIX `PTY` & Windows `ConPTY`, 3-hop SSH jump routes, `-L/-R/-D` port forwarding & automatic DB SSH tunnel bridging, pipelined SFTP v3 transfers with `posix-rename` + SHA-256 compare-and-swap text saving, and embedded NLA Remote Desktop (`4096×4096` dynamic reactivation & `CLIPRDR` sync). |
| **Pure-Native Plugins (`plugins/`)** | `Go 1.24` (`CGO_ENABLED=0` static binaries) · `.fsplugin` JSON-RPC IPC | Isolates 7 relational wire drivers (`sql.fsplugin` Protocol v4) and Kafka (`kafka.fsplugin` Protocol v1) in lightweight out-of-process workers verified by exact file size, `SHA-256` digest, and platform code signature before every launch. |
| **Security & Secret Vault** | `macOS Keychain` · `Windows Credential Vault / DPAPI` · `rustls` | Passwords, key passphrases, API auth tokens, and AI keys live in OS-encrypted credential vaults—never written in plaintext JSON exports—with strict interactive verification on SSH host key rotation. |

---

## Features

### 1. Terminals, Remote Hosts & Desktop Protocols

| Module | Capabilities |
| :--- | :--- |
| **Multi-Pane Local Terminal** | Open multiple tabs, side-by-side splits, and **2×2 grid layouts** (drag any tab to a corner drop zone); full-text search, OSC 133 command jumping, custom typography, and iTerm2 color-scheme import. Press `⌘T` / `Ctrl+T` to launch an instant local shell. |
| **SSH & 3-Hop Jump Routes** | Authenticate via password, `Ed25519 / ECDSA / RSA-SHA2` private keys, local `SSH Agent` (`SSH_AUTH_SOCK`, 1Password, Secretive, or Windows OpenSSH Pipe), or multi-round keyboard-interactive OTP. Supports up to **3 jump hosts**, host-key rotation prompts, and local `-L`, remote `-R`, and dynamic SOCKS5 `-D` port forwarding. |
| **Dual-Pane SFTP & Remote Editor** | Drag files from Finder / Explorer or across dual local/remote panes with live progress and verified same-session download resume. Includes **automatic terminal CWD path following** and dotfile visibility toggles. Double-click any remote config file to edit in a **multi-tab 14-language syntax editor** supporting lossless `UTF-8`, `UTF-8 BOM`, `UTF-16LE/BE`, `GB18030` (GBK), `Big5`, `Shift_JIS`, and `Windows-1252` round-trips with SHA-256 concurrent-modification protection. |
| **Live Host Telemetry & Docker** | Real-time Linux CPU, memory, disk, uptime, and **per-interface live `↑/↓` network bandwidth**; automatic Docker (system & rootless) discovery with container start/stop, port-mapping inspection, live log streaming, interactive container exec tabs, and one-click jump to Compose files in SFTP. |
| **Embedded RDP / VNC / Mosh / Serial** | Built-in NLA **Windows Remote Desktop (RDP)** with bastion session reactivation, full-screen detach, and clipboard sync; **VNC** (RFB 3.7/3.8 with TLS 1.2+ VeNCrypt verification by default); bundled zero-install **Mosh** on macOS; plus **Telnet** and **Serial (`8N1`, configurable baud rate & flow control)**. |
| **Terminal Tools Drawer** | Contextually available on terminal/SSH tabs: **AI Terminal Troubleshooting Assistant** (with independent command safety review and local audit trail), **Command Snippets**, reviewed multi-host **Broadcast Input**, and offline `1× / 4×` **Session Recording & Replay** (asciicast v2). |

### 2. SQL Databases, Vector Databases & Messaging Workbenches

| Workbench | Engines & Highlights |
| :--- | :--- |
| **SQL Relational & Analytical DBs** | Native support for **PostgreSQL, MySQL, MariaDB, SQLite, SQL Server, Oracle, ClickHouse, Dameng DM8, and KingbaseES**. Fast streaming pagination (decoupled from background row counts so multi-million-row tables open immediately), column metadata & DDL viewer, resizable headers, and multi-rule filter/sort.<br>• **High-Velocity Grid Editing:** Inline cell editing, **multi-cell selection batch edit** (transactional row-snapshot guard + SQL preview), row insert/delete, and **multi-row TSV paste** from other tables, Navicat, or Excel (with header auto-mapping and auto-increment PK skipping).<br>• **Administration & AI:** **Create/Alter/Drop databases**, **visual table designer & maintenance** (rename, truncate, drop), **database user & privilege administration**, live schema autocomplete, and a `610px` **AI Database Assistant** drawer. Every server profile supports custom CA certificates and **one-click automatic SSH tunnel bridging**. |
| **Vector Databases** | Built-in clients for **Milvus, Qdrant, Weaviate, pgvector, and Elasticsearch**. Inspect collection/index schemas, load/release memory, browse entities, run numeric Top-K vector similarity searches, create collections, insert JSON entities, and delete by ID. |
| **Apache Kafka** | Powered by `kafka.fsplugin`: inspect brokers, topics, partitions, and consumer-group lag; seek by earliest, latest, timestamp, or exact offset; inspect keys, JSON/text payloads, and headers; create/delete topics and produce records. **Browsing never joins a consumer group or commits offsets.** |
| **Redis** | Built-in standalone Redis client (with TLS & SSH tunnel support): pattern key scanning, logical DB switching, visual editors for `String / Hash / List / Set / ZSet`, TTL management, server metrics overview, and an interactive command console. |
| **MQTT** | Built-in `MQTT 3.1 / 3.1.1 / 5.0` over `TCP / TLS / WS / WSS`: publish and subscribe at QoS 0–2, configure retained messages and Last Will, and filter live traffic history. |

### 3. API Workbench & Cross-Pane Correlation

- **Request Builder:** Send `HTTP / HTTPS`, `GraphQL` (split Query + JSON Variables), form, and multipart requests with `Basic`, `Bearer`, `API Key`, or **OAuth 2.0 Authorization Code + PKCE**.
- **Lossless 64-Bit JSON Inspector:** Custom lossless JSON formatter & syntax highlighter that preserves large 64-bit Snowflake IDs without IEEE-754 precision loss, featuring code folding, an interactive JSON outline tree (one-click JSONPath or raw value copy), cookie breakdown, and timing metrics.
- **Live Streaming Protocols:** Dedicated modes for bidirectional **WebSocket** messaging and live **SSE (Server-Sent Events)** inspection.
- **Collections, Runner & Importers:** Environment variables, declarative assertions, chained JSON value extraction across sequential runs, plus safe config-only import from browser **cURL**, **PowerShell `Invoke-WebRequest`**, and **Postman Collection v2.1**.
- **Cross-Pane Trace Jump & Profile Migration:** Highlight any ID in a terminal or API response and right-click to **Filter Value in Open SQL Table** or **Locate Key in Open Redis Tab**; migrate existing setups via audited OpenSSH `~/.ssh/config` import and **Navicat `.ncx` import (including automatic saved-password decryption)**.

---

## Quick Start & Verification

### macOS (Apple Silicon `arm64` & Intel `x86_64`, macOS 14.0+)

1. Download the matching DMG (`macos-arm64` for M-series Macs, `macos-x86_64` for Intel Macs) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest).
2. Verify the SHA-256 checksum before opening the image, then drag `FastShell.app` into `/Applications`:

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

3. **First-launch Gatekeeper note:** Public builds are ad-hoc signed without Apple notarization. After confirming `SHA256SUMS.txt` reports `OK`, if macOS blocks first launch, click **Open Anyway** in **System Settings → Privacy & Security**, or clear the download quarantine flag once:

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
```

### Windows (`x64` & `ARM64`, Windows 10 1809+ or Windows 11)

1. Download `FastShell_1.0.0_x64-setup.exe` (or `.msi` / `arm64-setup.exe`) and `SHA256SUMS-windows.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest).
2. Verify the SHA-256 hash in PowerShell and run the installer (`sql.fsplugin`, `kafka.fsplugin`, and `fastshell_rdp.dll` are pre-bundled so every workbench works immediately offline):

```powershell
Get-FileHash .\FastShell_1.0.0_x64-setup.exe -Algorithm SHA256
```

---

## Build from Source

### Prerequisites

- **Shared Toolchains:** Rust `1.100.0` (pinned via [`rust-toolchain.toml`](rust-toolchain.toml)) and Go `1.24+` (`CGO_ENABLED=0` for native `.fsplugin` workers).
- **macOS Host:** macOS 14+, full Xcode `26.2+`, and CMake `3.20+` (used at build time to compile the bundled Mosh client; see [`MOSH-NOTICES.txt`](MOSH-NOTICES.txt)).
- **Windows Host:** Node.js `22+`, Python `3.12+`, and Visual Studio 2022 C++ Build Tools (include `VC.Tools.ARM64` when cross-compiling Windows ARM64).

### 1. Build macOS Packages (`arm64` & Cross-Compiled Intel `x86_64`)

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin --target x86_64-apple-darwin

# Build & package Apple Silicon (arm64)
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release arm64
bash scripts/package-macos.sh build/macos-ssh/Build/Products/Release/FastShell.app dist/FastShell-1.0.0-build100-macos-arm64.dmg

# Cross-compile & package Intel (x86_64)
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release x86_64
bash scripts/package-macos.sh build/macos-ssh-x86_64/Build/Products/Release/FastShell.app dist/FastShell-1.0.0-build100-macos-x86_64.dmg

# Package native plugins for both macOS architectures
bash scripts/build-plugins-macos.sh --package-release dist 1.0.0 all
```

### 2. Build Windows Packages (`x64` & `ARM64`)

```powershell
# Build Windows x64 (.exe + .msi) & native plugin archives
./scripts/build-windows.ps1 -Arch amd64 -Version 1.0.0

# Cross-compile Windows ARM64 (.exe) & native plugin archives
./scripts/build-windows.ps1 -Arch arm64 -Version 1.0.0
```

### Repository Layout

| Path | Contents |
| :--- | :--- |
| [`app/`](app/) | macOS native application (`Swift 6` + `SwiftUI/AppKit`) and local Swift package [`WorkbenchKit`](app/Packages/WorkbenchKit/) |
| [`desktop/`](desktop/) | Windows / cross-platform Tauri v2 host (`desktop/src-tauri`), React + TypeScript workbench UI (`desktop/src`), and IronRDP DLL crate (`desktop/rdp-cdylib`) |
| [`core/`](core/) | Shared Rust core engine (`crates/engine` SSH, PTY/ConPTY, SFTP v3, forwarding, Docker; `crates/rdp` IronRDP session core; `crates/ffi` C ABI bridge) |
| [`plugins/`](plugins/) | Pure-native Go out-of-process data plugins (`cmd/fastshell-plugin-sql` 7-engine relational worker & `cmd/fastshell-plugin-kafka` Kafka worker) |
| [`scripts/`](scripts/) | Four-target build automation, Mosh reproducible source builder, localization tools (`export-web-i18n.py` / `localize-catalog.py`), and update signing |
| [`docs/`](docs/) | Vector diagrams ([`docs/assets/`](docs/assets/)), bilingual release notes ([`docs/release-notes/`](docs/release-notes/)), and security design docs |

---

## Localization & Translations

[`app/FastShell/Localizable.xcstrings`](app/FastShell/Localizable.xcstrings) serves as the single source of truth for UI copy across platforms (`scripts/export-web-i18n.py` exports the bilingual catalog for the desktop frontend). Contribute translations without opening Xcode:

```bash
python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json
python3 scripts/localize-catalog.py import sftp-ja.json --apply
```

---

## Releases, Update Signing & Feedback

- **In-App Update Signing:** Documented in [`UPDATE-SIGNING.md`](UPDATE-SIGNING.md). FastShell authorizes in-app updates strictly through an embedded Ed25519 public key and signed release manifest.
- **Feedback & Issues:** [Published Releases](https://github.com/LYX9527/fast-shell/releases) · [Release Notes Archive](docs/release-notes/) · [Report an Issue](https://github.com/LYX9527/fast-shell/issues) (please redact credentials, tokens, and internal IPs before sharing logs or screenshots).

## License

FastShell is released under the **[MIT License](LICENSE)** (`Copyright (c) 2026 LYX9527`). Commercial use, modification, and redistribution are permitted under the terms of the MIT notice; third-party dependencies retain their respective licenses.
