<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell v1.1.1 (Build 111) — Cross-Platform Native Terminal, Database, Cloud & AI MCP Workbench" width="100%">
</p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><img src="https://img.shields.io/badge/Release-v1.1.1_(Build_111)-9f7aea?style=flat-square" alt="Release v1.1.1 (Build 111)"></a>
  <img src="https://img.shields.io/badge/macOS_14+-Apple_Silicon_%7C_Intel-1f2937?style=flat-square&logo=apple" alt="macOS Apple Silicon & Intel">
  <img src="https://img.shields.io/badge/Windows_10%2F11-x64_%7C_ARM64-0f4c81?style=flat-square&logo=windows" alt="Windows x64 & ARM64">
  <img src="https://img.shields.io/badge/Core-Rust_1.100_%2B_Swift_6_%2B_Tauri_v2_%2B_Go_1.26-2d3748?style=flat-square" alt="Tech Stack">
  <img src="https://img.shields.io/badge/Plugins-Zero_JVM_%C2%B7_4_.fsplugin-0d9488?style=flat-square" alt="Zero JVM 4 Plugins">
  <img src="https://img.shields.io/badge/AI_Gateway-MCP_Server_%2B_fs_CLI-4f46e5?style=flat-square" alt="MCP Server & fs CLI">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38a169?style=flat-square" alt="MIT License"></a>
</p>

<p align="center"><strong>Work on a host or cluster in the terminal. Query its databases, S3 lakes, streams, and APIs—and bridge AI agents safely—in one native window.</strong></p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>Download FastShell v1.1.1</strong></a>
  · <a href="#downloads--native-plugins">4-Platform Downloads</a>
  · <a href="#whats-new-in-v111">What's New in v1.1.1</a>
  · <a href="#all-in-one-workbench-matrix">Workbenches</a>
  · <a href="#architecture--zero-trust-security">Architecture & Security</a>
  · <a href="#quick-start--verification">Quick Start</a>
  · <a href="#build-from-source">Build from Source</a>
  · <a href="README.md"><strong>简体中文</strong></a>
</p>

---

Debugging a production incident shouldn't force you to context-switch across **seven separate desktop apps**—a terminal client, Navicat, a Kubernetes dashboard, an S3 browser, a Redis/Kafka GUI, Postman/gRPC tools, and Remote Desktop—just to trace a single `Request ID`, nor should letting an AI coding agent inspect live infrastructure require pasting plaintext database URLs or private keys into chat prompts.

**FastShell** unifies your full-stack engineering workbenches into a single ultra-light native desktop window (**~25 MB** core macOS DMG, **100% JVM-free**): tail logs over a 3-hop SSH bastion or Kubernetes Pod on the left, edit PostgreSQL / MySQL / Dameng DM8 / MongoDB tables in place or run a **DuckDB federated SQL `JOIN`** across local Excel files, S3 Parquet partitions, and API responses on the right, and expose policy-guarded read-only diagnostics to **Claude Code, Cursor, and Antigravity** through the built-in **FastShell MCP Server & `fs` CLI Zero-Trust Gateway**.

> **FastShell v1.1.1 (Build 111) Stable Release is Live!**
> Delivering **Dual-Platform Verified In-App Software Self-Upgrade (`Settings -> Software Update`)** (official GitHub HTTPS `SHA256SUMS` + optional Ed25519 manifest verification, live download progress, macOS atomic `RENAME_SWAP` bundle swap & relaunch, and verified Windows NSIS launch) and **Unified 4-Plugin SemVer Discovery & One-Click In-Place Upgrades (`Plugin Center` single-plugin & `Update All`)**—built atop the `v1.1.x` flagship suite: **FastShell MCP Server & `fs` CLI Zero-Trust Infrastructure Gateway**, on-demand **`duckdb.fsplugin` Cross-Source Federated SQL**, **modal-free in-place Table Designer & Data Grid editing**, and all **4 native `.fsplugin` workers (`sql`, `mongo`, `duckdb`, `kafka`)**. Read the **[v1.1.1 (Build 111) Bilingual Release Notes](docs/release-notes/1.1.1-build111.md)**.

<p align="center">
  <img src="docs/assets/fastshell-workbench-en.svg" alt="FastShell v1.1.1 Unified Native Engineering Workbenches & Zero-Trust MCP Gateway" width="100%">
</p>

---

## Downloads & Native Plugins

Download the installer for your OS and CPU architecture from **[GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest)** (existing installations can also upgrade directly inside **Settings → Software Update** and **Plugin Center**). Every database, messaging, and analytical worker runs as **100% pure native machine code—no JDK, no JVM heap bloat, and no vendor JDBC JARs**:

| OS & CPU Architecture | Application Installer | 4 On-Demand Native `.fsplugin` Archives (1-Click Upgrade or Offline Import) |
| :--- | :--- | :--- |
| **macOS · Apple Silicon**<br>M1 / M2 / M3 / M4 (macOS 14+) | `FastShell-1.1.1-build111-macos-arm64.dmg`<br>`FastShell-1.1.1-build111-macos-arm64.zip`<br>*(~25 MB core bundle with built-in `Contents/Helpers/fs` & `mosh-client`)* | `FastShell-Plugin-sql-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-macos-arm64.tar.gz` |
| **macOS · Intel**<br>`x86_64` (macOS 14+) | `FastShell-1.1.1-build111-macos-x86_64.dmg`<br>`FastShell-1.1.1-build111-macos-x86_64.zip`<br>*(~25 MB core bundle with built-in `Contents/Helpers/fs` & `mosh-client`)* | `FastShell-Plugin-sql-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-macos-x86_64.tar.gz` |
| **Windows · x64**<br>`x86_64` (Win 10 1809+ / Win 11) | `FastShell_1.1.1_x64-setup.exe` (NSIS)<br>`FastShell_1.1.1_x64_en-US.msi` (MSI)<br>*(Pre-bundles `sql`, `kafka`, `mongo`, `fastshell_rdp.dll` & `Plugins/fs.exe`)* | *`duckdb` on-demand; standalone offline archives for all 4 plugins:*<br>`FastShell-Plugin-sql-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-windows-amd64.tar.gz` |
| **Windows · ARM64**<br>Snapdragon / ARM64 (Win 11) | `FastShell_1.1.1_arm64-setup.exe` (NSIS)<br>*(Pre-bundles `sql`, `kafka`, `mongo`, `fastshell_rdp.dll` & `Plugins/fs.exe`)* | *`duckdb` on-demand; standalone offline archives for all 4 plugins:*<br>`FastShell-Plugin-sql-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-windows-arm64.tar.gz` |

- **Built-In Instant Workbenches (Zero Plugin Download Required):** Local PTY Terminal, SSH / Zmodem / SFTP, Local & Remote Docker, Kubernetes (`K8s`) & `k8s://` tunnels, S3 / OSS / MinIO / R2 Object Storage, RDP / VNC / Telnet / Serial / Mosh, `SQLite`, `ClickHouse`, `Redis / Valkey` (Standalone & Cluster), `MQTT 3.1.1 / 5.0`, five Vector Databases (`Milvus`, `Qdrant`, `Weaviate`, `pgvector`, `Elasticsearch`), `HTTP / GraphQL / SSE / WebSocket / gRPC` API Workbench, `LiveLogStream`, Dual-Perspective `NetDiag` & X.509 Inspector, and the `fs` CLI / MCP Gateway.
- **Four Process-Isolated `.fsplugin` Native Workers (SemVer discovery, 1-click in-place upgrades, or offline `.tar.gz` import in Plugin Center):**
  - `sql.fsplugin` (Go `CGO_ENABLED=0`, Protocol v4): Connects directly to **PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, Dameng DM8 (hardened TLS upgrade), and KingbaseES**.
  - `kafka.fsplugin` (Go `CGO_ENABLED=0`, Protocol v1): **Apache Kafka** broker, partition, and consumer-group lag inspection, zero-commit offset/timestamp seek, and safe DLQ record replay.
  - `mongo.fsplugin` (Go `CGO_ENABLED=0`, Protocol v1): Native **MongoDB** driver with `mongodb+srv://` DNS SRV/TXT discovery, BSON document CRUD, aggregation pipelines, index management, and lossless `getMore` cursor pagination.
  - `duckdb.fsplugin` (Rust + bundled DuckDB 1.2 daemon, Protocol v1): Out-of-process federated SQL engine over Excel (`.xlsx/.xls/.xlsb/.ods`), ZSTD/LZ4/DataPageV2 Parquet, CSV/JSON, S3/SFTP files, API payloads, and live database results—reclaiming 100% of daemon memory on session close.

---

## What's New in v1.1.1

### 1. Verified In-App Software Self-Upgrade & 1-Click `.fsplugin` Updates

- **Dual-Platform In-App Self-Upgrade (`Settings -> Software Update`):** Verifies official GitHub HTTPS `SHA256SUMS` digests alongside optional compile-time Ed25519 signed manifests across macOS (`arm64` & `x86_64`) and Windows (`x64` & `ARM64`), displaying live determinate progress (`X.X MB / Y.Y MB (Z%)`) with standalone verified installer export (`Save Installer…`); performs atomic `RENAME_SWAP` `.app` bundle replacement and detached relaunch (`Install & Relaunch`) on macOS, and launches the verified NSIS installer with clean host exit on Windows.
- **Unified 4-Plugin SemVer Discovery & In-Place Upgrade (`Plugin Center`):** Automatically discovers remote updates for `sql.fsplugin`, `mongo.fsplugin`, `duckdb.fsplugin`, and `kafka.fsplugin` with live version badges (`v1.1.1 · Loaded` / `vX.Y.Z → v1.1.1 Update Available`), single-plugin `Update to vX.Y.Z` and batch `Update All`, graceful idle daemon shutdown before atomic swap, and strict SemVer precedence between user-installed and bundled plugin directories.

### 2. FastShell MCP Server & `fs` CLI Zero-Trust Infrastructure Gateway

FastShell embeds a standard **Model Context Protocol (`stdio` JSON-RPC 2.0)** server alongside **14 `fs` CLI subcommands** (`/Applications/FastShell.app/Contents/Helpers/fs` on macOS and `Plugins/fs.exe` on Windows):

- **Zero-Secret-Exposure Loopback Bridge:** `fs` authenticates to the running FastShell desktop app over a `0600` owner-only local Bearer loopback channel (`mcp-bridge.json`), reusing live 3-hop SSH jump tunnels, `k8s://` port-forwards, and OS-vault-unlocked sessions so **Claude Code, Cursor, and Antigravity never touch plaintext passwords, database credentials, or SSH private keys** (with graceful standalone offline fallback when the desktop app is closed).
- **Four-Layer Zero-Trust Guardrails:**
  1. **`O(N)` Zero-Backtracking Secret Redactor:** Linear-time streaming scrubber redacts PEM private keys, JWTs, Bearer headers, credentialed connection URIs, and cloud/LLM API keys before output ever leaves the gateway.
  2. **Writable-CTE PROD Read-Only Policy Guard:** Enforces strict read-only execution on `PROD` profiles, including AST/token-level blocking of writable CTE bypasses (`WITH ... AS (DELETE / UPDATE / INSERT / MERGE ...)`).
  3. **9 Per-Domain Capability Switches:** Independently toggle `connections`, `sql`, `filesql`, `redis`, `k8s`, `s3`, `ssh`, `api`, and `netdiag` access in Gateway Settings.
  4. **Real-Time JSONL Audit Ledger:** Every MCP and CLI tool call is recorded atomically to a `0600` local `mcp-audit.jsonl` ledger with latency, profile tier, and policy decisions.

```bash
# Generate ready-to-paste MCP client snippets for Claude Code, Cursor, or Antigravity (invokes `fs mcp serve`)
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client claude
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client cursor
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client antigravity

# 14 `fs` CLI subcommands spanning live connections, SQL, Federated FileSQL, K8s, Redis, S3, SSH, API, NetDiag & Audit
fs status
fs connections list --env prod
fs sql query --profile orders_pg16 --sql "SELECT id, status, amount FROM orders LIMIT 20"
fs sql schema --profile orders_pg16 --table orders
fs filesql query --file ./settlement.xlsx --file ./refunds.parquet --sql "SELECT s.id, r.reason FROM f1 s JOIN f2 r USING(id)"
fs k8s inspect --profile prod_eks -n payment --resource pods
fs redis inspect --profile redis_cluster --pattern "session:*"
fs s3 ls --profile oss_datalake --bucket prod-lake --prefix "2026/12/"
fs ssh exec --profile prod-gw-01 -- uptime
fs api run --request "Verify Order Settlement"
fs netdiag --host api.example.com --port 443 --tls
fs redact --file ./incident-raw.log
fs audit --limit 50
```

### 3. On-Demand `duckdb.fsplugin` Cross-Source Federated SQL Analytics

Run zero-ETL ad-hoc analytical queries across heterogeneous files and live services while keeping the core FastShell installer at ~25 MB:

- **Native Multi-Format Vectorized Engine:** Queries multi-sheet Excel workbooks (`.xlsx` / `.xls` / `.xlsb` / `.ods`), ZSTD / LZ4 / DataPageV2 Parquet, CSV / TSV, and JSON / NDJSON in an isolated DuckDB 1.2 daemon with zero silent row truncation.
- **Single-Session Cross-Source `JOIN`s:** Mount local or SFTP remote files, S3 / OSS objects, API response JSON payloads, and SQL / ClickHouse / MongoDB query results into one federated workspace, then automatically reclaim all worker memory when the tab closes.

```sql
-- Join a live PostgreSQL result set, an S3 Parquet partition, and an SFTP reconciliation Excel sheet in one query
SELECT
    pg.order_id,
    pg.merchant_id,
    s3.gateway_latency_ms,
    xlsx.settlement_batch
FROM pg_orders_result AS pg
JOIN s3_payment_events_parquet AS s3 ON pg.order_id = s3.order_id
LEFT JOIN sftp_finance_reconcile_xlsx AS xlsx ON pg.order_id = xlsx.order_id
WHERE s3.gateway_latency_ms > 300
ORDER BY s3.gateway_latency_ms DESC;
```

### 4. Modal-Free In-Place Database Grid & Schema Editing + Native `mongo.fsplugin`

- **Zero-Popup In-Place Designer & Result Grid:** Both the **Table Structure Designer** (new tables, columns, data types, PK/auto-increment, nullability, defaults, comments, indexes) and the **Data Browser / SQL Result Grid** operate 100% in place—featuring inline draft row insertion, `Tab` / `Shift+Tab` keyboard flow, multi-cell selection batch edits, multi-row TSV paste, a **multi-row DDL/DML change staging bar with SQL preview**, and atomic `Cmd+S` (`Ctrl+S` on Windows) commits.
- **Unified Transaction Session & Wide-Table Rendering:** Manual SQL editor transactions (`BEGIN`) and grid edits share the same underlying database session to prevent split-brain locks, with virtualized rendering up to **2,048 columns**.
- **Standalone `mongo.fsplugin`:** Full `mongodb+srv://` DNS SRV/TXT cluster discovery, BSON document CRUD, multi-stage aggregation pipeline runner, index management, and `getMore` cursor pagination.

---

## All-in-One Workbench Matrix

| Workbench Domain | Protocols & Production Capabilities |
| :--- | :--- |
| **SSH / SFTP / Mosh / Local PTY** | Multi-tab, side-by-side, and **2×2 grid splits**, OSC 133 command block jumping, up to **3-hop SSH jump routes**, and `-L / -R / -D` port forwarding.<br>• **Pure-Rust Zero-Dependency Zmodem (`rz` / `sz`):** Transfer files directly inside terminal sessions without installing external `lrzsz` helpers.<br>• **Enterprise PKI & Authentication:** OpenSSH `@cert-authority` host certificate verification, Argon2id-encrypted `.ppk` v3 private keys, `Ed25519 / ECDSA / RSA-SHA2`, local `SSH Agent` (`SSH_AUTH_SOCK`, 1Password, Secretive, Windows OpenSSH Pipe), multi-round OTP, and interactive TOFU / 2FA prompts for headless background tunnels.<br>• **SFTP v3 & 14-Language Remote Editor:** `O(1)` tail-hash verified download resume, per-tab isolated `CWD_PROBE` directory following, and `SHA-256` compare-and-swap + `posix-rename` atomic saves across `UTF-8`, `UTF-8 BOM`, `UTF-16LE/BE`, `GB18030`, `Big5`, `Shift_JIS`, and `Windows-1252`; plus bundled Mosh (macOS), Telnet, Serial (`8N1`), asciicast v2 replay, and reviewed multi-host broadcast input. |
| **Kubernetes (`K8s`) Workbench & `k8s://` Tunnel** | Native `kubeconfig` loader with `user.exec` OIDC token caching and strict context validation; inspect Namespaces, Pods, Deployments, Services, and YAML manifests; stream **Pod `Events`**, live container logs, and **`--previous` crash container logs**; open interactive container PTY `exec` terminals; and bridge cluster-private databases, Redis, or services into any workbench tab via **`k8s://namespace/pod:port`**. |
| **Docker & Container Ops** | Manage both **remote SSH Docker hosts (system & rootless)** and **macOS local Unix Socket runtimes (`OrbStack`, `Colima`, `Docker Desktop`)**; run container start/stop/restart and Compose actions, monitor live CPU/memory/network telemetry, stream logs, open local or remote PTY `exec` shells, and jump straight to Compose directories in SFTP. |
| **SQL (9 Engines), MongoDB, DuckDB & 5 Vector DBs** | • **9 SQL Engines:** `PostgreSQL`, `MySQL`, `MariaDB`, `SQLite`, `SQL Server`, `Oracle`, `ClickHouse`, `Dameng DM8` (hardened against plaintext TLS downgrade), and `KingbaseES`—with streaming pagination, modal-free in-place schema/grid editing, multi-row DDL/DML staging, DB & user privilege admin, and live autocomplete.<br>• **Document & Federated SQL:** `mongo.fsplugin` (SRV, BSON CRUD, Aggregation, Indexes) + `duckdb.fsplugin` (cross-source SQL `JOIN`s across Excel, Parquet, S3, SFTP, APIs, and DB results).<br>• **5 Vector Databases:** Built-in `Milvus`, `Qdrant`, `Weaviate`, `pgvector`, and `Elasticsearch` schema inspection, memory load/release, and Top-K vector search. |
| **S3 / OSS / MinIO / R2 Object Storage** | Multi-region AWS SigV4 signing across Amazon S3, Alibaba Cloud OSS, MinIO, and Cloudflare R2; large-file streaming **Multipart uploads**, lossless cursor pagination, presigned URL generation, inline preview, and 1-click mounting of Parquet / CSV / Excel / JSON objects into DuckDB Federated SQL. |
| **HTTP / GraphQL / SSE / WebSocket & gRPC Workbench** | • **HTTP & LLM Streaming Inspector:** **`POST` SSE LLM streaming token aggregation preview with live TTFT (Time-To-First-Token) metrics**, bidirectional URL query sync, `GET` with JSON request bodies, split `GraphQL` editor, `OAuth 2.0 + PKCE`, and an untruncated **256 MiB async lossless 64-bit JSON outline tree** (preserving full `int64` Snowflake precision).<br>• **HTTP/2 Flow-Controlled gRPC Client:** Server Reflection + `.proto` file import, HTTP/2 send-window flow control, and Well-Known Types encoding/decoding.<br>• **Automation & Correlation:** Cross-stack assertions, chained variable extraction, cURL / PowerShell / Postman v2.1 import, and 1-click DuckDB response mounting. |
| **Redis / Valkey Cluster, Kafka & MQTT** | • **Redis / Valkey:** Standalone and **Cluster topology routing** (with TLS, SSH jump, and `k8s://` tunnel support), progressive pattern scan, visual editors for `String / Hash / List / Set / ZSet`, TTL management, and live console.<br>• **Apache Kafka:** Broker, topic/partition, and consumer-group lag diagnostics, zero-commit seek by timestamp or exact offset (never polluting production consumer offsets), and safe DLQ record editing & replay.<br>• **MQTT 3.1.1 / 5.0:** `TCP / TLS / WS / WSS` transport, QoS 0–2 pub/sub, retained messages, and Last Will configuration. |
| **Embedded RDP & VNC Remote Desktop** | • **IronRDP Client:** NLA authentication plus automatic **Pure-TLS / `xrdp` handshake fallback**, `4096×4096` dynamic session reactivation, `CLIPRDR` clipboard sync, and full **CJK IME composition input forwarding**.<br>• **VNC Client:** RFB 3.7 / 3.8 with high-efficiency **ZRLE** encoding and default TLS 1.2+ VeNCrypt verification. |
| **LiveLogStream, Incident Reports & Dual-View NetDiag** | • **LiveLogStream & Zero-Trust Incident Report:** Real-time multi-source structured log tailing and filtering; pin evidence to the Incident Pinboard and export timeline reports scrubbed by the `O(N)` secret redactor.<br>• **Dual-Perspective NetDiag & X.509 Inspector:** Side-by-side probe comparing **Local Host vs SSH Jump Host** DNS resolution, TCP latency, TLS handshake parameters, and full X.509 certificate chains.<br>• **Cross-Pane Trace Jump & Migration:** Right-click any selected ID to filter an open SQL table or locate a Redis key; import profiles from OpenSSH `~/.ssh/config`, **Navicat `.ncx` (with saved-password decryption)**, Xshell, FinalShell, Termius, SecureCRT, DBeaver, and ARDM. |
| **Multi-Provider AI Assistant** | Contextual Terminal Troubleshooting Assistant (with command safety review & local execution audit) and `610px` AI Database Assistant supporting **DeepSeek, Kimi (Moonshot), Zhipu GLM, Anthropic Claude, OpenAI, Google Gemini, local Ollama, and Custom OpenAI-compatible endpoints**. |

---

## Architecture & Zero-Trust Security

<p align="center">
  <img src="docs/assets/fastshell-architecture-en.svg" alt="FastShell v1.1.1 Cross-Platform Native & Zero-Trust MCP Architecture" width="100%">
</p>

FastShell combines **native OS desktop hosts + a shared memory-safe Rust 1.100 transport & MCP core + process-isolated `.fsplugin` workers**, eliminating Electron RAM bloat and JVM cold-start overhead:

```mermaid
flowchart TB
    subgraph Agents["External AI Coding Agents & CLI Automation"]
        AI["Claude Code / Cursor / Antigravity / Shell Scripts"]
    end

    subgraph Gateway["Zero-Trust Infrastructure Gateway (core/crates/mcp · fs / fs.exe)"]
        CLI["MCP stdio JSON-RPC 2.0 (fs mcp serve) + 14 fs CLI Subcommands"]
        Guard["9 Domain Toggles · PROD Writable-CTE Guard · O(N) Secret Redactor · mcp-audit.jsonl"]
        CLI --> Guard
    end

    subgraph Hosts["Dual Native Desktop Hosts (~25 MB Core macOS Bundle)"]
        Mac["macOS 14+ Host (Swift 6 + SwiftUI/AppKit + SwiftTerm + WorkbenchKit)"]
        Win["Windows 10/11 Host (Tauri v2 Rust + React 18 / TypeScript + WebView2)"]
    end

    subgraph Core["Shared Rust 1.100 Core (core/crates/{engine, rdp, ffi, filesql-client})"]
        Trans["russh 0.65 3-Hop SSH · Pure-Rust Zmodem · SFTP O(1) Resume · K8s / Unix Socket Docker"]
        Desk["IronRDP (NLA + Pure-TLS Fallback + CJK IME) · VNC ZRLE · Dual-View NetDiag / X.509"]
        Vault["macOS Keychain · Windows Master-Key + AES-256-GCM (AAD-Bound) Encrypted Vault"]
    end

    subgraph Plugins["4 Out-of-Process Native Plugins (.fsplugin · lstat + SHA-256 + Signature Verified)"]
        P1["sql.fsplugin (Go CGO=0, Proto v4): PG / MySQL / MariaDB / MSSQL / Oracle / DM8 / KingbaseES"]
        P2["mongo.fsplugin (Go CGO=0, Proto v1): mongodb+srv · BSON CRUD · Aggregation · getMore"]
        P3["kafka.fsplugin (Go CGO=0, Proto v1): Brokers / Lag · Zero-Commit Seek · Safe DLQ Replay"]
        P4["duckdb.fsplugin (Rust + DuckDB 1.2, crates/filesql): Excel / Parquet / S3 / API / DB JOINs"]
    end

    AI <-->|"stdio / CLI"| CLI
    Guard <-->|"0600 Local Bearer Loopback Bridge (Zero Plaintext Secrets)"| Hosts
    Mac --> Core
    Win --> Core
    Hosts <-->|"JSON-RPC Pipe IPC"| Plugins
```

### Security & Privacy Guarantees

- **Hardened OS Secret Vaults:** macOS stores passwords, key passphrases, database/API tokens, and AI keys in **macOS Keychain**; Windows uses a **single OS master key unlocking a local `AES-256-GCM` (AAD-bound) encrypted vault** paired with auto-expiring privacy clipboard clearing and `FSBK1` (Argon2id) encrypted backup archives. Workspace JSON exports never contain plaintext secrets.
- **MCP Zero-Trust Redactor & PROD Writable-CTE Guard:** Loopback bridge credentials and audit logs are written atomically with `0600` owner-only permissions. External AI agents never receive raw credentials; all outputs pass through an `O(N)` zero-backtracking secret redactor, and `PROD` read-only locks block mutating SQL, DDL, and writable CTE bypasses (`WITH ... AS (DELETE/UPDATE/INSERT/MERGE ...)`).
- **Transport, Plugin & In-App Update Integrity:** Strict SSH TOFU host-key rotation alerts and OpenSSH `@cert-authority` host certificate verification; hardened Dameng DM8 TLS negotiation preventing plaintext downgrade; `lstat`-cached `SHA-256` digest and platform code-signature verification before every `.fsplugin` launch; and official GitHub HTTPS `SHA256SUMS` + optional compile-time Ed25519 manifest & deep code-seal verification (`SecStaticCodeCheckValidity`) for all in-app software and plugin upgrades (see [`UPDATE-SIGNING.md`](UPDATE-SIGNING.md)).

---

## Quick Start & Verification

### macOS (Apple Silicon `arm64` & Intel `x86_64`, macOS 14.0+)

1. Download `FastShell-1.1.1-build111-macos-{arm64,x86_64}.dmg` and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) (existing users can upgrade directly via **Settings → Software Update**).
2. Verify the SHA-256 checksum before mounting the disk image, then drag `FastShell.app` to `/Applications`:

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

3. **First-launch Gatekeeper note:** Open-source builds are ad-hoc signed without Apple notarization. After confirming `SHA256SUMS.txt` reports `OK`, if macOS prompts on first launch, click **Open Anyway** in **System Settings → Privacy & Security**, or clear the quarantine attribute once (optionally symlinking the bundled `fs` CLI into your `PATH`):

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
ln -sf /Applications/FastShell.app/Contents/Helpers/fs /usr/local/bin/fs
```

### Windows (`x64` & `ARM64`, Windows 10 1809+ or Windows 11)

1. Download `FastShell_1.1.1_x64-setup.exe` (or `FastShell_1.1.1_x64_en-US.msi` / `FastShell_1.1.1_arm64-setup.exe`) and `SHA256SUMS-windows.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) (existing installations can also check and launch verified updates via **Settings → Software Update**).
2. Verify the SHA-256 hash in PowerShell and run the installer (`sql.fsplugin`, `kafka.fsplugin`, `mongo.fsplugin`, `fastshell_rdp.dll`, and `Plugins\fs.exe` are pre-bundled out of the box; `duckdb.fsplugin` and future plugin updates can be installed in one click inside **Plugin Center**):

```powershell
Get-FileHash .\FastShell_1.1.1_x64-setup.exe -Algorithm SHA256
```

---

## Build from Source

### Prerequisites

- **Shared Toolchains:** Rust `1.100.0` (pinned via [`rust-toolchain.toml`](rust-toolchain.toml)) and Go `1.26+` (`CGO_ENABLED=0` for static Go `.fsplugin` workers; see [`plugins/go.mod`](plugins/go.mod)).
- **macOS Host:** macOS 14.0+, full Xcode `26.2+` (compatible with Xcode 26.6), and CMake `3.20+` (used to build the bundled Mosh client; see [`MOSH-NOTICES.txt`](MOSH-NOTICES.txt)).
- **Windows Host:** Node.js `22+`, Python `3.12+`, and Visual Studio 2022 C++ Build Tools (include `VC.Tools.ARM64` when cross-compiling Windows ARM64).

### 1. Build macOS Packages & All 4 Native Plugins (`arm64` & `x86_64`)

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin --target x86_64-apple-darwin
mkdir -p dist

# Build & package Apple Silicon (arm64) Release app & DMG (bundles & verifies Helpers/fs and mosh-client)
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release arm64
bash scripts/package-macos.sh build/macos-ssh/Build/Products/Release/FastShell.app dist/FastShell-1.1.1-build111-macos-arm64.dmg

# Cross-compile & package Intel (x86_64) Release app & DMG
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release x86_64
bash scripts/package-macos.sh build/macos-ssh-x86_64/Build/Products/Release/FastShell.app dist/FastShell-1.1.1-build111-macos-x86_64.dmg

# Package all 4 native plugins (sql, kafka, mongo, duckdb) for both macOS architectures
bash scripts/build-plugins-macos.sh --package-release dist 1.1.1 all
```

### 2. Build Windows Packages & All 4 Native Plugins (`x64` & `ARM64`)

```powershell
# Build Windows x64 installers (.exe + .msi), fs.exe, and all 4 .fsplugin archives (sql, kafka, mongo, duckdb)
./scripts/build-windows.ps1 -Arch amd64 -Version 1.1.1

# Cross-compile Windows ARM64 installer (.exe), fs.exe, and all 4 .fsplugin archives
./scripts/build-windows.ps1 -Arch arm64 -Version 1.1.1
```

### Repository Layout

| Path | Contents |
| :--- | :--- |
| [`app/`](app/) | macOS native application (`Swift 6` + `SwiftUI/AppKit`) and modular local Swift package [`WorkbenchKit`](app/Packages/WorkbenchKit/) (`WorkbenchCore`, `WorkbenchConnectors`, `WorkbenchUI`) |
| [`desktop/`](desktop/) | Windows / cross-platform Tauri v2 host (`desktop/src-tauri` with `AES-256-GCM` vault), React 18 + TypeScript workbench UI (`desktop/src`), and IronRDP DLL crate (`desktop/rdp-cdylib`) |
| [`core/`](core/) | Shared Rust core crates: `core/crates/engine` (SSH, pure-Rust Zmodem, PTY/ConPTY, SFTP v3, K8s, Docker), `core/crates/rdp` (IronRDP core), `core/crates/ffi` (C ABI bridge), `core/crates/mcp` (MCP `stdio` server, `fs` CLI, loopback bridge, `O(N)` redactor & policy audit), `core/crates/filesql` (isolated workspace building `duckdb.fsplugin`), and `core/crates/filesql-client` (lightweight Federated SQL IPC client) |
| [`plugins/`](plugins/) | Pure-native `CGO_ENABLED=0` Go out-of-process workers: `plugins/cmd/fastshell-plugin-sql` (7-engine relational worker), `plugins/cmd/fastshell-plugin-kafka` (Kafka worker), and `plugins/cmd/fastshell-plugin-mongo` (MongoDB worker) |
| [`scripts/`](scripts/) | Four-architecture build & packaging scripts, Mosh reproducible source builder, localization tools (`export-web-i18n.py` / `localize-catalog.py`), and Ed25519 update signing |
| [`docs/`](docs/) | Vector SVG diagrams ([`docs/assets/`](docs/assets/)), bilingual release notes ([`docs/release-notes/`](docs/release-notes/)), and security architecture docs |

---

## Localization, Update Signing & Feedback

- **Localization Catalog:** [`app/FastShell/Localizable.xcstrings`](app/FastShell/Localizable.xcstrings) serves as the shared UI string catalog across platforms (`python3 scripts/export-web-i18n.py` syncs the desktop frontend dictionary). Export or validate translations without Xcode:
  ```bash
  python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json
  python3 scripts/localize-catalog.py import sftp-ja.json --apply
  ```
- **Releases & Feedback:** [Published Releases](https://github.com/LYX9527/fast-shell/releases) · [Release Notes Archive](docs/release-notes/) · [Update Signing Spec](UPDATE-SIGNING.md) · [Report an Issue](https://github.com/LYX9527/fast-shell/issues) (run `fs redact` or strip credentials and internal addresses before attaching logs or screenshots).

## License

FastShell is released under the **[MIT License](LICENSE)** (`Copyright (c) 2026 LYX9527`). Commercial use, modification, and redistribution are permitted under the terms of the MIT notice; third-party dependencies retain their respective licenses.
