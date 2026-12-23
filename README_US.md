<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell: a macOS workbench for terminals, remote access, data, and APIs" width="100%">
</p>

<p align="center"><strong>Work on a host in the terminal. Inspect its data, messages, and APIs in the same app.</strong></p>
<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>Download FastShell</strong></a>
  · <a href="#features">Features</a>
  · <a href="#quick-start">Quick start</a>
  · <a href="#build-from-source">Build from source</a>
  · <a href="README.md">简体中文</a>
</p>

---

FastShell is a native macOS tool built for Apple Silicon. Put a local shell next to an SSH session, edit remote configuration files over SFTP, then query a database, inspect Kafka consumer lag, or replay an HTTP request without switching apps.

**Version 0.10.15 (Build 61)** adds Light, Dark, and Follow System app appearance, SFTP hidden-file view options, and SSH host key rotation confirmation, and fixes terminal PTY size synchronization and context menu clicks. See the [bilingual release notes](docs/release-notes/0.10.15-build61.md).

## Features

### Terminals and remote hosts

| Feature | What you can do |
| :--- | :--- |
| **Local terminal** | Open multiple tabs and windows, split them side by side or into a 2×2 grid, move tabs between panes, and search terminal content. The two-pane split closes when you close its last right-hand tab. Press `⌘T` to start a local shell without configuring a server. |
| **SSH** | Verify host fingerprints and sign in with a password, an Ed25519/ECDSA/RSA-SHA2 key, a local SSH agent, or keyboard-interactive prompts (including OTP). Use `SSH_AUTH_SOCK` or the socket path supplied by 1Password or Secretive. Agent forwarding is not enabled. Supports up to three jump hosts, live Linux metrics, and loopback forwarding: local `-L`, remote `-R`, and dynamic SOCKS5 `-D` (TCP only). The SSH server configuration can affect the actual bind scope of `-R`. |
| **SFTP** | Drag files or folders between local and remote panes and track them in Transfers. Single-file transfers use pipelined chunks. Up to two independent files can download at once over one SSH session, falling back to serial transfers if the server refuses an additional channel. Uploads and folder jobs still use that session's file lane exclusively. An interrupted single-file download can resume after verification in the original SSH session; uploads, folder transfers, and downloads after reconnection cannot resume. Edit remote text files; when FastShell detects a remote change, it blocks the overwrite and keeps a local draft. |
| **Docker** | When Docker is accessible on the SSH host, inspect containers and port mappings and start or stop containers. Open a separate window to follow logs starting with the last 100 lines, or open an interactive container terminal tab. If a container records a Compose file path, jump to that file in SFTP. |
| **Windows Remote Desktop** | Open a Windows desktop from an RDP host with NLA, and detach it into a full-screen window when needed. Copy and paste plain text and regular files between Mac and Windows when the remote host allows the relevant clipboard redirection. |
| **Telnet and serial** | Save profiles through **New Connection** and open terminal tabs without installing client tools. Telnet defaults to port 23, is unencrypted, and never sends saved passwords automatically. Serial supports readable and writable `/dev/cu.*` devices, common baud rates, and configurable data bits, parity, stop bits, and flow control. Defaults to 8N1 without flow control; no password is required. |
| **VNC** | View and control a desktop in a FastShell tab. Supports RFB 3.7/3.8 and standard VNC password authentication, with port 5900 by default. New profiles require TLS 1.2+ with VeNCrypt X509Vnc or X509None. FastShell verifies the certificate and hostname or IP using macOS trust and never falls back to plaintext in TLS mode. Existing plaintext profiles keep their settings. |
| **Mosh** | Open Mosh in a terminal tab with the bundled client. No local `mosh` installation or system `ssh` is needed. Supports password, SSH agent, and keyboard-interactive authentication. |

Create these profiles through **New Connection** and reopen them from the sidebar. Where supported, passwords are encrypted locally and can be copied explicitly from the profile's context menu.

FastShell verifies the host key and signs in over SSH, then connects over UDP to the same host. The remote host needs `mosh-server` on its `PATH`, a UTF-8 locale, and a reachable UDP port (normally within 60000–61000). An SSH jump route can start Mosh, but UDP bypasses the jumps and your Mac still needs direct access to the target UDP port. When trusting a host once, enter the password manually; FastShell does not send the saved password.

### Terminal tools

Open **Terminal Tools** from the top-right toolbar to reveal the drawer below the terminal. It works in single, side-by-side, and 2×2 layouts. Drag a tab into the lower left or lower right to preview and create a 2×2 grid.

- **Terminal Assistant:** Open the assistant from the toolbar of a local or SSH terminal without reconnecting. Continue a conversation, search local history, attach a terminal excerpt, or share the current pane. Troubleshooting commands go through independent review, with decisions and results available in the local audit. See the [release notes](docs/release-notes/0.10.8-build54.md).
- **Command snippets:** Save frequently used single-line commands in **Terminal Tools**. Inserting a snippet writes it to the current terminal without pressing Return. Snippets are stored as local text; do not save passwords or tokens in them.
- **Broadcast input:** Select connected SSH sessions in the current window, then review the command and targets before submitting it once. Keep the target selection to review and send another command. Ordinary keystrokes are not mirrored, and rejected submissions are not retried. A submission does not confirm that the remote command succeeded.
- **Record and replay:** Start recording subsequent terminal output, up to 8 MiB or two hours. Export the recording to play it offline at 1× or 4×. Replay does not send input, connect to a host, or restore the screen from before recording. Echoed secrets may appear in the output.
- **Shell integration:** If your shell is already configured to emit OSC 133 command markers, use the **Session** menu to jump between commands or select the current command's output. FastShell does not edit your shell startup files.

### Data and messaging workbenches

| Workbench | What you can do |
| :--- | :--- |
| **SQL** | Connect to PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, ClickHouse, DM8, or KingbaseES, or open an existing local SQLite file. Browse tables, views, columns, and DDL; page through, filter, and sort rows. Hover near a header divider until the resize cursor appears, then drag to change the column width. Click the column title to sort. Use SQL completion and run a selection or the current statement. Server profiles support custom CA certificates and one-click SSH tunnel bridging via saved FastShell SSH hosts. Edit, insert, or delete rows on eligible relational tables in the table browser; SQLite opens read-only by default with an optional read-write toggle; ClickHouse connects over HTTP(S) with a read-only table browser. |
| **Vector databases** | Connect to Milvus, Qdrant, Weaviate, pgvector, or Elasticsearch. Inspect collection, table, or index metadata, browse records, and supply a numeric vector for top-K similarity search. Create collections, write JSON, or delete records by ID where the backend permits. FastShell does not generate vectors from text. |
| **Redis** | Scan keys by pattern or open a known key, switch logical databases, inspect and edit common data types and TTLs, and view server and keyspace information. A console accepts a set of common commands. Standalone instances only; Cluster and Sentinel are not supported. |
| **MQTT** | Connect with MQTT 3.1, 3.1.1, or 5.0 over TCP, TLS, WS, or WSS. Publish and subscribe at QoS 0–2, set retained messages or a Last Will, and filter recent traffic. Subscription filters are saved locally; prior broker subscriptions and in-flight QoS state are not restored. |
| **Kafka** | Inspect brokers, topics, partitions, and consumer lag. Read from the earliest or latest position, a timestamp, or an offset; pause and resume, and inspect keys, values, and headers. Select and copy across lines in JSON and text previews, or use the context menu to copy a cell in an information table. Create or delete topics and publish individual messages. Browsing does not join a consumer group or commit offsets. |

**Pure native engines and on-demand plugins (no JDK or JARs).** SQLite, ClickHouse, Redis, MQTT, and vector databases are built in and work out of the box. PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, DM8, and KingbaseES share a single Apple Silicon native relational plugin (`sql.fsplugin`), and Kafka uses a native messaging plugin (`kafka.fsplugin`)—no Java runtime download or vendor JAR import is required. Install plugins in one click from a connection tab or manage them in **Plugin Management**. Launching FastShell or opening Plugin Management never starts a download automatically, and every plugin binary is verified against its SHA-256 digest and macOS code signature before installation and launch.

### API workbench

- **Build requests:** Send HTTP(S) requests with GraphQL queries and JSON variables in the body, or use JSON, text, or form bodies. Use Basic, Bearer, API key, or OAuth 2.0 authorization code with PKCE.
- **Inspect and reuse:** See status, elapsed time, headers, and collapsible JSON. Save requests in local collections and folders. Use environments, declarative checks, and JSON value extraction to pass data from a response to a later request in a sequential run.
- **Restore from history:** Open a recent draft or a copy of the saved version from paginated history. Opening an entry does not send it or overwrite an existing draft. Only the summary is kept on disk; unsaved drafts cannot be recovered after quitting.
- **Bring existing requests:** Paste browser-copied cURL or PowerShell `Invoke-WebRequest`, or import a Postman Collection v2.1. Imports parse configuration; they do not execute commands or scripts or carry over Postman authentication settings or variable values. cURL imports retain explicit request headers; copying redacted cURL and copying raw headers are separate actions. URLSession cannot send transport-managed headers or honor cURL header suppression.
- **Debug event streams:** Send and receive WebSocket text messages, or inspect SSE event names, IDs, and data. Stream mode does not inherit HTTP-mode authentication, headers, or environment variables.

### Connections and layouts

- **Find connections:** Filter by type, drag entries into nested groups, or press `⌘⇧K` to search saved connections by name, address, or group.
- **Migrate settings:** Import supported OpenSSH host entries and Navicat `.ncx` database profiles. FastShell JSON transfers **SSH profiles, groups, and port-forwarding templates**. It leaves out credentials, host trust records, and other connection types, so it is not a complete backup.
- **Review OpenSSH imports:** Select `Include` files explicitly. FastShell expands only unconditional literal absolute paths and supports `Match all` and static `Match originalhost`. The preview flags unsupported rules and never executes `Match exec` or `ProxyCommand`. If you verify that the proxy only goes through SSH jumps, recreate and review the `ProxyJump` route in FastShell. Don’t replace an unverified proxy with a direct connection.
- **Save layouts:** Preserve local and SSH terminal windows, splits, tab order, and the last SFTP directory. Start or reconnect sessions when you reopen a layout. Terminal output, running processes, and other workbench tabs such as SQL and API are not restored.

### Workbench settings

Press `⌘,` to open the dedicated **Settings** window. Under **General**, choose an interface language (Follow System, 简体中文, or English) and a default local shell. Under **Shortcuts**, click the keycaps and press a shortcut to record it, or use the menu to reset or disable it. Saving updates translated interface text without disconnecting sessions. Standard macOS menus may require a restart. The shell setting affects only new local terminals, not your system or remote login shell.

Use **Open JSON** to edit the same settings file. Version `2` uses `workbench.language` (`system`, `zh-Hans`, or `en`), `terminal.integrated.shell.osx` (`system` or a path in `/etc/shells`), and `workbench.keybindings` (for example, `{"newLocalTerminal":"cmd+shift+t","findInTerminal":"none"}`). FastShell can still read version `1` and keeps the last valid settings if the file is invalid. This JSON contains no connection passwords or private keys.

## Quick start

**Requirements: An Apple Silicon Mac running macOS 14 or later.**

1. Download the arm64 DMG or ZIP and its matching `SHA256SUMS.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest).
2. Run the checksum command in the download folder. If the downloaded package reports `OK`, open the DMG or extract the ZIP, then drag `FastShell.app` into Applications. Do not open a package that fails verification.

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

### If macOS blocks the first launch

Packages are ad-hoc signed and not notarized by Apple. If macOS says the developer cannot be verified or the app is damaged, confirm that the package came from the official GitHub Releases page and passed the SHA-256 check. If verification fails, download it again and do not open it.

Once verified, try **Open Anyway** in **System Settings → Privacy & Security**. If that option is unavailable, make sure `FastShell.app` is in Applications, run the following command once in Terminal, then reopen FastShell:

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
```

This removes only FastShell’s download quarantine attribute. It does not clear unrelated extended attributes or change system security settings. If macOS still reports that the app is damaged, download it again and verify its checksum.

Once FastShell is open, press `⌘T` for a local shell, or use `+` in the sidebar to create a connection or API request. After opening a saved Redis, MQTT, or Kafka tab, use the Connect button in the workbench to access the service.

### Software Update

Open **Settings → Software Update** to see the running version, build number and time, latest stable GitHub release, and release history. **FastShell → Check for Updates…** opens the same page. While running, FastShell checks for stable releases once a day by default. It ignores drafts and prereleases, does not upload connection data, and does not track who upgrades.

In-app installation requires an embedded update public key, a verified release manifest and matching DMG, and macOS approval to run the new app. After downloading, choose **Install and Quit** to continue. The existing tag workflow does not configure in-app update signing or Apple notarization. Download this release from GitHub and install it manually. See the [update-signing guide](UPDATE-SIGNING.md).

### Keys for saved connections

Saved credentials remain encrypted in the local catalogs. Their master keys are stored in the local macOS login keychain and do not sync via iCloud. An existing `.password-key` file is removed only after the matching key has been written to the keychain and read back successfully. If the keychain is locked or denies access, FastShell keeps the old file and retries. After an ad-hoc signed upgrade, macOS may request permission again when you use saved credentials. Verify the build’s origin before granting access. Copying a catalog to another Mac does not transfer its keychain key.

## Build from source

Builds require Apple Silicon, a full installation of Xcode 26.2 or later, rustup, Go 1.24 or later (arm64), and CMake 3.20 or later. Go compiles the pure-native SQL and Kafka plugins (`CGO_ENABLED=0`). CMake builds the bundled Mosh client and neither Go nor CMake is needed at runtime. The first build downloads and verifies the Mosh and Protobuf sources; later builds can use the cache offline. See the [Mosh notices and build instructions](MOSH-NOTICES.txt).

From the repository root, run:

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

The build creates `build/macos-ssh/Build/Products/Release/FastShell.app` (`Debug` builds automatically embed the native `.fsplugin` bundles inside `Contents/Resources/Plugins/` for local testing, while `Release` builds package standalone on-demand plugin archives via `bash scripts/build-plugins-macos.sh --package-release dist <version>`). The command uses the same SSH build flag as the [release workflow](.github/workflows/release-macos.yml).

| Source entry point | What's inside |
| :--- | :--- |
| [`WorkbenchView.swift`](app/FastShell/Workbench/WorkbenchView.swift) | Connection sidebar, tabs, panes, and workbench routes |
| [`WorkbenchKit`](app/Packages/WorkbenchKit/) · [`WorkbenchConnectorCatalog.swift`](app/FastShell/Workbench/WorkbenchConnectorCatalog.swift) | `WorkbenchCore` defines connector protocols, `WorkbenchConnectors` supplies connection and transport implementations (including built-in native SQLite and ClickHouse backends), and `WorkbenchUI` supplies shared UI components. The app registers 11 built-in workbenches and loads only hash- and signature-verified first-party native data plugins. |
| [`DatabaseWorkbench.swift`](app/FastShell/Database/DatabaseWorkbench.swift) · [`VectorDBWorkspaceViews.swift`](app/FastShell/VectorDB/VectorDBWorkspaceViews.swift) · [`ServiceWorkbenchTab.swift`](app/FastShell/Services/ServiceWorkbenchTab.swift) | SQL, vector databases, and messaging workbenches |
| [`APIWorkbench.swift`](app/FastShell/API/APIWorkbench.swift) | Request editing, response inspection, and stream mode |
| [`core/`](core/) · [`plugins/`](plugins/) | Rust terminal and remote-protocol code, plus pure-native SQL and Kafka out-of-process plugins (`.fsplugin`) |

## Contribute a translation

The [String Catalog](app/FastShell/Localizable.xcstrings) is the source of truth for UI translations. No Xcode installation is needed to export a single editable JSON file. For example, export SFTP strings for Japanese (omit `--area` to export the entire app):

```bash
python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json
```

Edit the values under `strings`, preserving keys and placeholders such as `%@` and `%lld`. Share that one JSON file to contribute. The import checks placeholders; omit `--apply` to validate without writing:

```bash
python3 scripts/localize-catalog.py import sftp-ja.json --apply
```

Languages bundled into the app appear in Settings. Untranslated entries fall back to the source text. For new UI, use extractable SwiftUI literals or `LocalizedStringResource`. Use `WorkbenchLocalization.string` (backed by `String(localized:)`) for model and AppKit copy. Keep protocol values and user data verbatim. After building, maintainers can refresh feature annotations with `localize-catalog.py index --build-dir` pointing to the compiler’s `.stringsdata` directory.

## Releases and feedback

[Published releases](https://github.com/LYX9527/fast-shell/releases) · [Past release notes](docs/release-notes/) · [Report a bug or suggest a feature](https://github.com/LYX9527/fast-shell/issues)

When reporting a problem, include the app version, macOS version, steps to reproduce, and expected results. Remove credentials, tokens, and private addresses before sharing logs or screenshots.

## License

FastShell uses the [MIT License](LICENSE), which permits commercial use, modification, and redistribution. When distributing copies or substantial portions of the software, keep `Copyright (c) 2026 LYX9527` and the MIT permission notice. Third-party components have their own licenses.
