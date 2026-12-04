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

## Features

### Terminals and remote hosts

| Feature | What you can do |
| :--- | :--- |
| **Local terminal** | Open multiple tabs and windows, split them side by side, move tabs between panes, and search terminal content. Press `⌘T` to start a local shell without configuring a server. |
| **SSH** | Sign in with a password or an Ed25519 or ECDSA key, use up to three jump hosts, and verify host fingerprints. Check live CPU, memory, disk, and network metrics on Linux hosts. Forward a local loopback port to `localhost` on the target host or save the settings as a template. |
| **SFTP** | Drag files between local and remote panes and track uploads and downloads in the transfer center. Recursive directory transfers are not supported. Open a remote text file and save edits back to the server; if FastShell detects a change to the remote original, it blocks the overwrite and keeps a local draft. |
| **Docker** | When Docker is accessible on the SSH host, inspect containers and port mappings and start or stop containers. If a container records a Compose file path, jump to that file in SFTP. |
| **Windows Remote Desktop** | Open a Windows desktop from an RDP host with NLA, and detach it into a full-screen window when needed. Copy and paste plain text and regular files between Mac and Windows when the remote host allows the relevant clipboard redirection. |

### Data and messaging workbenches

| Workbench | What you can do |
| :--- | :--- |
| **SQL** | Connect to PostgreSQL, MySQL, or MariaDB, or open an existing local SQLite file. Browse tables, views, columns, and DDL; page through, filter, and sort rows. Use SQL completion and run a selection or the current statement. Edit, insert, or delete rows on eligible server tables in the table browser. SQLite is read-only. |
| **Vector databases** | Connect to Milvus, Qdrant, Weaviate, pgvector, or Elasticsearch. Inspect collection, table, or index metadata, browse records, and supply a numeric vector for top-K similarity search. Create collections, write JSON, or delete records by ID where the backend permits. FastShell does not generate vectors from text. |
| **Redis** | Scan keys by pattern or open a known key, switch logical databases, inspect and edit common data types and TTLs, and view server and keyspace information. A console accepts a set of common commands. Standalone instances only; Cluster and Sentinel are not supported. |
| **MQTT** | Connect with MQTT 3.1, 3.1.1, or 5.0 over TCP, TLS, WS, or WSS. Publish and subscribe at QoS 0–2, set retained messages or a Last Will, and filter recent traffic. Subscription filters are saved locally; prior broker subscriptions and in-flight QoS state are not restored. |
| **Kafka** | Inspect brokers, topics, partitions, and consumer lag. Read from the earliest or latest position, a timestamp, or an offset; pause and resume, and inspect keys, values, and headers. Create or delete topics and publish individual messages. Browsing does not join a consumer group or commit offsets. |

**Drivers are installed on demand.** Install the required JDBC driver or Kafka client through Driver Management. Both use a shared app-managed Temurin 21 runtime. Launching FastShell or opening Driver Management does not start a download. Redis, MQTT, and vector databases need no additional drivers.

### API workbench

- **Build requests:** Send HTTP(S) requests with GraphQL queries and JSON variables in the body, or use JSON, text, or form bodies. Use Basic, Bearer, API key, or OAuth 2.0 authorization code with PKCE.
- **Inspect and reuse:** See status, elapsed time, headers, and collapsible JSON. Save requests in local collections and folders. Use environments, declarative checks, and JSON value extraction to pass data from a response to a later request in a sequential run.
- **Bring existing requests:** Paste browser-copied cURL or PowerShell `Invoke-WebRequest`, or import a Postman Collection v2.1. Imports parse configuration; they do not execute commands or scripts or carry over Postman authentication settings or variable values.
- **Debug event streams:** Send and receive WebSocket text messages, or inspect SSE event names, IDs, and data. Stream mode does not inherit HTTP-mode authentication, headers, or environment variables.

### Connections and layouts

- **Find connections:** Filter by type, drag entries into nested groups, or press `⌘⇧K` to search saved connections by name, address, or group.
- **Migrate settings:** Import supported OpenSSH host entries and Navicat `.ncx` database profiles. FastShell JSON transfers **SSH profiles, groups, and port-forwarding templates**. It leaves out credentials, host trust records, and other connection types, so it is not a complete backup.
- **Save layouts:** Preserve local and SSH terminal windows, splits, tab order, and the last SFTP directory. Start or reconnect sessions when you reopen a layout. Terminal output, running processes, and other workbench tabs such as SQL and API are not restored.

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
| [`DatabaseWorkbench.swift`](app/FastShell/DatabaseWorkbench.swift) · [`VectorDBWorkspaceViews.swift`](app/FastShell/VectorDBWorkspaceViews.swift) · [`ServiceWorkbenchTab.swift`](app/FastShell/ServiceWorkbenchTab.swift) | SQL, vector databases, and messaging workbenches |
| [`APIWorkbench.swift`](app/FastShell/APIWorkbench.swift) | Request editing, response inspection, and stream mode |
| [`core/`](core/) · [`database/`](database/) | Rust terminal and remote-protocol code, plus JDBC and Kafka Java workers |

## Releases and feedback

[Published releases](https://github.com/LYX9527/fast-shell/releases) · [Past release notes](docs/release-notes/) · [Report a bug or suggest a feature](https://github.com/LYX9527/fast-shell/issues)

When reporting a problem, include the app version, macOS version, steps to reproduce, and expected results. Remove credentials, tokens, and private addresses before sharing logs or screenshots.

## License

FastShell uses the [MIT License](LICENSE), which permits commercial use, modification, and redistribution. When distributing copies or substantial portions of the software, keep `Copyright (c) 2026 LYX9527` and the MIT permission notice. Third-party components have their own licenses.
