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

**Version 0.8.3 (Build 28)** adds terminal snippets, SSH broadcast, recording and replay, and a 2×2 terminal grid. It expands remote protocol and JDBC support and lets one SSH session download two independent files at once. Kafka previews support cross-line copying, and closing the last right-hand tab now collapses a side-by-side split. See the [bilingual release notes](docs/release-notes/0.8.3-build28.md).

## Features

### Terminals and remote hosts

| Feature | What you can do |
| :--- | :--- |
| **Local terminal** | Open multiple tabs and windows, split them side by side or into a 2×2 grid, move tabs between panes, and search terminal content. The two-pane split closes when you close its last right-hand tab. Press `⌘T` to start a local shell without configuring a server. |
| **SSH** | Verify host fingerprints and sign in with a password, an Ed25519/ECDSA/RSA-SHA2 key, a local SSH agent, or keyboard-interactive prompts (including OTP). Use `SSH_AUTH_SOCK` or the socket path supplied by 1Password or Secretive. Agent forwarding is not enabled. Supports up to three jump hosts, live Linux metrics, and local loopback port forwarding. |
| **SFTP** | Drag files or folders between local and remote panes and track them in Transfers. Single-file transfers use pipelined chunks. Up to two independent files can download at once over one SSH session, falling back to serial transfers if the server refuses an additional channel. Uploads and folder jobs still use that session's file lane exclusively. An interrupted single-file download can resume after verification in the original SSH session; uploads, folder transfers, and downloads after reconnection cannot resume. Edit remote text files; when FastShell detects a remote change, it blocks the overwrite and keeps a local draft. |
| **Docker** | When Docker is accessible on the SSH host, inspect containers and port mappings and start or stop containers. If a container records a Compose file path, jump to that file in SFTP. |
| **Windows Remote Desktop** | Open a Windows desktop from an RDP host with NLA, and detach it into a full-screen window when needed. Copy and paste plain text and regular files between Mac and Windows when the remote host allows the relevant clipboard redirection. |
| **Telnet, serial, and Mosh** | Explicitly select a trusted local executable to open an interactive terminal tab. FastShell does not bundle or download these tools, or save connection details or credentials for session restoration. |
| **VNC** | Enter a host and port (5900 by default) to open the built-in macOS Screen Sharing app. FastShell does not embed VNC sessions. |

Start a connection from **File → Other Protocols**. External tool requirements:

- **Telnet:** Select an installed client that supports the BSD `telnet` options `-c` and `-E`. The default TCP port is 23. Telnet is unencrypted; do not use it to transmit sensitive information.
- **Serial:** Select a Taylor UUCP-compatible `cu` (typically `/usr/bin/cu` on macOS), a connected `/dev/cu.*` device that your account can read and write, and the baud rate. Close the terminal tab to disconnect.
- **Mosh:** Install `mosh` and `mosh-client` locally; keep the client beside the launcher or in a standard system or Homebrew `bin` directory. The remote host needs `mosh-server` on its `PATH` and must allow access to the UDP port selected for the session (normally within 60000–61000). Initial login uses macOS `/usr/bin/ssh` and its configuration; configure a custom SSH port in `~/.ssh/config`.

### Terminal tools

- **Command snippets:** Save frequently used single-line commands under **Session → Terminal Tools**. Inserting a snippet writes it to the current terminal without pressing Return. Snippets are stored as local text; do not save passwords or tokens in them.
- **Broadcast input:** Select connected SSH sessions in the current window, then review the command and targets before submitting it once. Ordinary keystrokes are not mirrored, and rejected submissions are not retried. A submission does not confirm that the remote command succeeded.
- **Record and replay:** Start recording subsequent terminal output, up to 8 MiB or two hours. Export the recording to play it offline at 1× or 4×. Replay does not send input, connect to a host, or restore the screen from before recording. Echoed secrets may appear in the output.
- **Shell integration:** If your shell is already configured to emit OSC 133 command markers, use the **Session** menu to jump between commands or select the current command's output. FastShell does not edit your shell startup files.

### Data and messaging workbenches

| Workbench | What you can do |
| :--- | :--- |
| **SQL** | Connect to PostgreSQL, MySQL, or MariaDB, or open an existing local SQLite file. Browse tables, views, columns, and DDL; page through, filter, and sort rows. Hover near a header divider until the resize cursor appears, then drag to change the column width. Click the column title to sort. Use SQL completion and run a selection or the current statement. Edit, insert, or delete rows on eligible server tables in the table browser. SQLite is read-only. |
| **Vector databases** | Connect to Milvus, Qdrant, Weaviate, pgvector, or Elasticsearch. Inspect collection, table, or index metadata, browse records, and supply a numeric vector for top-K similarity search. Create collections, write JSON, or delete records by ID where the backend permits. FastShell does not generate vectors from text. |
| **Redis** | Scan keys by pattern or open a known key, switch logical databases, inspect and edit common data types and TTLs, and view server and keyspace information. A console accepts a set of common commands. Standalone instances only; Cluster and Sentinel are not supported. |
| **MQTT** | Connect with MQTT 3.1, 3.1.1, or 5.0 over TCP, TLS, WS, or WSS. Publish and subscribe at QoS 0–2, set retained messages or a Last Will, and filter recent traffic. Subscription filters are saved locally; prior broker subscriptions and in-flight QoS state are not restored. |
| **Kafka** | Inspect brokers, topics, partitions, and consumer lag. Read from the earliest or latest position, a timestamp, or an offset; pause and resume, and inspect keys, values, and headers. Select and copy across lines in JSON and text previews, or use the context menu to copy a cell in an information table. Create or delete topics and publish individual messages. Browsing does not join a consumer group or commit offsets. |

**Drivers are installed on demand.** Install the required JDBC driver or Kafka client through Driver Management. Both use a shared app-managed Temurin 21 runtime. Launching FastShell or opening Driver Management does not start a download. Redis, MQTT, and vector databases need no additional drivers.

**Additional JDBC databases.** SQL Server, Oracle, ClickHouse, DM8, and KingbaseES support connecting, browsing tables and columns, paging, and running SQL. Install the Java runtime first, then use Driver Management to import a Java 21-compatible JAR you obtained from the vendor and verified yourself. For ClickHouse, use the JDBC v2 `all` JAR, which includes its dependencies. A driver runs with your user permissions; FastShell records its hash to detect file changes, not to verify the publisher. These engines do not support grid edits, DDL display, or custom CAs. Direct SQL still runs with the database account's permissions. Oracle Thin uses a service name and shows only the current schema. ClickHouse uses its HTTP(S) port. DM8 and KingbaseES are limited to loopback addresses and can be used with a separate SSH tunnel.

### API workbench

- **Build requests:** Send HTTP(S) requests with GraphQL queries and JSON variables in the body, or use JSON, text, or form bodies. Use Basic, Bearer, API key, or OAuth 2.0 authorization code with PKCE.
- **Inspect and reuse:** See status, elapsed time, headers, and collapsible JSON. Save requests in local collections and folders. Use environments, declarative checks, and JSON value extraction to pass data from a response to a later request in a sequential run.
- **Bring existing requests:** Paste browser-copied cURL or PowerShell `Invoke-WebRequest`, or import a Postman Collection v2.1. Imports parse configuration; they do not execute commands or scripts or carry over Postman authentication settings or variable values.
- **Debug event streams:** Send and receive WebSocket text messages, or inspect SSE event names, IDs, and data. Stream mode does not inherit HTTP-mode authentication, headers, or environment variables.

### Connections and layouts

- **Find connections:** Filter by type, drag entries into nested groups, or press `⌘⇧K` to search saved connections by name, address, or group.
- **Migrate settings:** Import supported OpenSSH host entries and Navicat `.ncx` database profiles. FastShell JSON transfers **SSH profiles, groups, and port-forwarding templates**. It leaves out credentials, host trust records, and other connection types, so it is not a complete backup.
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

## Build from source

Builds require Apple Silicon, a full installation of Xcode 26.2 or later, rustup, and an ARM64 JDK 21. The JDK compiles the Java workers; it is separate from the optional runtime that the app installs on demand.

From the repository root, run:

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

The build creates `build/macos-ssh/Build/Products/Release/FastShell.app`. Set `FASTSHELL_JDK_HOME` if you need to specify the JDK path. The command uses the same SSH build flag as the [release workflow](.github/workflows/release-macos.yml).

| Source entry point | What's inside |
| :--- | :--- |
| [`WorkbenchView.swift`](app/FastShell/WorkbenchView.swift) | Connection sidebar, tabs, panes, and workbench routes |
| [`WorkbenchKit`](app/Packages/WorkbenchKit/) · [`WorkbenchConnectorCatalog.swift`](app/FastShell/WorkbenchConnectorCatalog.swift) | `WorkbenchCore` defines connector protocols, `WorkbenchConnectors` supplies connection and transport implementations, and `WorkbenchUI` supplies shared UI components. The app registers 11 built-in workbenches and does not load third-party plugins. |
| [`DatabaseWorkbench.swift`](app/FastShell/DatabaseWorkbench.swift) · [`VectorDBWorkspaceViews.swift`](app/FastShell/VectorDBWorkspaceViews.swift) · [`ServiceWorkbenchTab.swift`](app/FastShell/ServiceWorkbenchTab.swift) | SQL, vector databases, and messaging workbenches |
| [`APIWorkbench.swift`](app/FastShell/APIWorkbench.swift) | Request editing, response inspection, and stream mode |
| [`core/`](core/) · [`database/`](database/) | Rust terminal and remote-protocol code, plus JDBC and Kafka Java workers |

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
