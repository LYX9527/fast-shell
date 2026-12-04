<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell: a native macOS workbench for terminals, remote access, data, and APIs" width="100%">
</p>

<p align="center"><strong>From your local shell to remote services, in one workspace.</strong></p>
<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>Download FastShell</strong></a>
  · <a href="#features">Features</a>
  · <a href="#install">Install</a>
  · <a href="#build-from-source">Build from source</a>
  · <a href="README.md">简体中文</a>
</p>

---

FastShell is a native macOS workbench built for Apple Silicon. Run local commands on the left, inspect an SSH host and edit remote files on the right, then switch to a SQL query, a message stream, or an API request without leaving the window.

## Features

| Workbench | What you can do |
| :--- | :--- |
| **Terminal** | Use tabs, side-by-side panes, and terminal search. Keep local commands and SSH sessions in view together. |
| **SSH and Docker** | Connect through jump hosts, set up local port forwarding, and inspect remote CPU, memory, disk, and network usage. When remote Docker is available, inspect containers and port mappings, start or stop containers, and locate Compose files in SFTP. |
| **SFTP** | Drag files between local and remote panes, upload or download in batches, track transfers, and edit remote text files in place. |
| **Windows Remote Desktop** | Open Windows in a separate RDP window and copy and paste text and files between Mac and Windows. |
| **SQL databases** | Connect to MySQL, MariaDB, or PostgreSQL, or open a local SQLite file. Browse table schemas, use SQL completion, and filter or edit rows. SQLite is read-only. |
| **API** | Test HTTP(S), GraphQL, WebSocket, and SSE. Import browser requests as cURL or PowerShell, or import a Postman v2.1 collection. Use local environment variables, assertions, sequential runs, and formatted, collapsible JSON responses. |

### Data and messaging workbenches (preview)

| Workbench | Current support |
| :--- | :--- |
| **Vector databases** | Connect to Milvus, Qdrant, Weaviate, pgvector, and Elasticsearch. Browse data and run similarity searches without extra client drivers. |
| **Redis** | Browse keys on a standalone instance, switch logical databases, edit common data types and TTLs, and run supported console commands. Cluster and Sentinel are not supported. |
| **MQTT** | Connect over TCP, TLS, WS, or WSS with MQTT 3.1, 3.1.1, or 5.0. Publish and subscribe at QoS 0–2 and save subscriptions locally. |
| **Kafka** | Browse brokers, topics, partitions, and consumer groups. Inspect consumer lag, start reading from a chosen position, pause and resume, or publish a single message. |

### Connections, migration, and workspaces

- **Organize connections:** Group and search saved connections. Save and restore windows, splits, tabs, and recently opened SFTP directories without saving terminal output or running tasks.
- **Migrate settings:** Preview and import OpenSSH configurations or Navicat `.ncx` files. Import and export FastShell configurations as JSON; exports omit credentials and host trust records.
- **Install only what you need:** Install SQL and Kafka drivers explicitly in Driver Management. They share a Java runtime. These components are not downloaded at launch; Redis, MQTT, and vector databases need no extra drivers.

## Install

**Requirements: An Apple Silicon Mac running macOS 14 or later. No Intel build is available.**

1. Download `FastShell-*-macos-arm64.dmg` or `.zip` and the matching `SHA256SUMS.txt` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest).
2. Run the command below in the download directory and confirm the package you downloaded reports `OK`. Do not open it if verification fails.
3. Open the DMG or extract the ZIP, then drag `FastShell.app` into Applications.

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

Release packages are ad-hoc signed and are not notarized by Apple. If macOS blocks the first launch, verify the source and checksum before choosing **Open Anyway** in **System Settings → Privacy & Security**.

Once installed, use `+` in the sidebar to add a connection. You do not need a remote connection to use the local terminal.

## Build from source

Building requires an Apple Silicon Mac, a full installation of Xcode 26.2 or later, rustup, and an ARM64 JDK 21. The JDK is a **build dependency**, separate from the optional runtime installed by the app.

From the repository root, install the Rust toolchain used by the build scripts:

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

Build the Release app with SSH enabled:

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

The app is built at `build/macos-ssh/Build/Products/Release/FastShell.app`. If the script cannot find the JDK, set `FASTSHELL_JDK_HOME` to its installation directory.

| Directory | What's inside |
| :--- | :--- |
| [`app/`](app/) | SwiftUI / AppKit interface and workbenches |
| [`core/`](core/) | Rust core for local PTYs, SSH / SFTP, RDP, and native bridging |
| [`database/`](database/) | Java workers for JDBC and Kafka |
| [`scripts/`](scripts/) | macOS build and packaging scripts |

## Releases and feedback

- [Published releases](https://github.com/LYX9527/fast-shell/releases) · [Release notes in the repository](docs/release-notes/)
- [Report a bug or suggest a feature](https://github.com/LYX9527/fast-shell/issues) · [Email](mailto:fp4u5h7k@gmail.com)

When reporting a problem, include the app version, macOS version, steps to reproduce, and expected results. Remove credentials, tokens, and private addresses from logs and screenshots before sharing them.

## License

FastShell is released under the [MIT License](LICENSE), which permits commercial use, modification, and redistribution. When distributing copies or substantial portions of FastShell, retain `Copyright (c) 2026 LYX9527` and the MIT permission notice. Third-party components are subject to their own licenses.
