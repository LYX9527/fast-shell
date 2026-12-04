<p align="center">
  <img src="app/FastShell/Assets.xcassets/AppIcon.appiconset/AppIcon-128.png" alt="FastShell icon" width="96" height="96">
</p>

<h1 align="center">FastShell</h1>
<p align="center"><strong>A shell tool that's more than a shell.</strong></p>
<p align="center">Apple Silicon · macOS 14+ · <a href="README.md">简体中文</a></p>

FastShell brings your local terminal, SSH, SFTP, databases, and Windows Remote Desktop into one macOS workspace. Troubleshoot a service, edit a remote configuration file, then query a database without switching apps.

## One workspace, five ways to use it

| What you want to do | What FastShell offers |
| --- | --- |
| **Open a local terminal** | Tabs, split panes, and terminal search. Keep local commands and remote sessions side by side. |
| **Manage SSH servers** | Password or OpenSSH private key sign-in, SSH jump hosts, local port forwarding, and an overview of CPU, memory, disk, and network usage on Linux servers. |
| **Transfer or edit remote files** | Dual-pane SFTP, drag-and-drop and batch transfers, and a dedicated transfer center. Double-click a text file to edit it, even if it has no extension. Open multiple files independently and edit large files in sections. |
| **Query and edit databases** | MySQL, MariaDB, PostgreSQL, and SQLite. Browse databases, tables, and schemas; get dialect-aware SQL completion; filter and sort rows; and open long text or JSON right in a cell. |
| **Use Windows Remote Desktop** | Keyboard and mouse input, common Windows key combinations, and two-way clipboard transfer for plain text and files. Full-screen sessions open in a separate window so the main workspace stays usable. |

## 0.6.x: API workbench

Requests support HTTP and HTTPS. Choose a name, collection, and environment when saving. Edit or temporarily disable individual query and header rows, and select JSON to syntax-highlight or format a request body.

- **Bring a request over from the browser.** In the Chrome or Edge DevTools Network tab, copy a request as cURL or PowerShell. In FastShell, choose **+ → New API Request** in the connection sidebar, then use **Paste Import** (`⌘⇧V`). Review the preview, edit the request, and click Send when ready. Recognized credentials and cookies are removed; review custom fields and raw body text before sending or saving.
- **Organize requests and inspect responses.** Import and export Postman Collection v2.1, organize local requests in nested folders, and use environments and history. Search, copy, or save responses, and inspect JSON formatted, raw, or as a collapsible tree. In the formatted view, click the arrow next to a line number to collapse an object or array and see its field or item count. Postman scripts are not run, and browser Copy as Fetch is not supported.
- **Authenticate and connect.** Use Basic, Bearer, API keys, cookie sessions, client certificates, or OAuth 2.0 PKCE with a provider that accepts `fastshell-api://oauth/callback`. Send GraphQL requests, connect to WebSocket endpoints, or read SSE events. No additional drivers are required.
- **Run collections manually.** Send requests in order, check status codes, headers, JSON values, or elapsed time, and pass extracted JSON values to later requests in the same run. The run stops at the first failed assertion or request error.

## Vector database workbench (preview)

Choose **New Connection → Vector Database** to configure Milvus, Qdrant (1.10+), Weaviate, pgvector, or Elasticsearch. Opening a saved profile does not send a request. Click **Open Connection** in the workbench to browse collections and vector fields, filter records, or run similarity searches. No additional client driver is required.

## 0.5.x preview: Redis, MQTT, and Kafka

- **Redis:** Connect to a standalone TCP or TLS instance with ACL credentials, then select a database. View per-database key counts and refresh server, memory, and connection stats; browse or edit keys and run individual data commands in the selected database.
- **MQTT:** Use MQTT 3.1, 3.1.1, or 5.0 over TCP, TLS, WS, or WSS. Topic filters and QoS are stored locally and restored on your next manual connection. Publishing supports QoS and retain; message history stays in the current tab.
- **Kafka:** Connect using SSL or mTLS, or use SASL PLAIN, SCRAM-SHA-256, or SCRAM-SHA-512. Browse brokers, topics, partitions, configs, and consumer groups. Start receiving by partition, time, or offset, then pause or resume without joining a group or committing offsets. Filter by key or value and inspect automatically formatted JSON. Publish individual records, create or delete topics, and inspect group members and lag.
- Redis and MQTT need no additional drivers. Kafka and database drivers are **downloaded on demand**; no broker is bundled. See the [service workbench guide](docs/service-workbench-0.5.md) for authentication options, limits, and verification.

## Everyday workflows

- **Organize connections.** Put SSH, database, RDP, Redis, MQTT, and Kafka connections into nested groups, and pick icons for individual connections or groups. Hover to see the host and port, or use quick search to find a saved connection.
- **Read the full database value.** Drag table headers to resize columns and scroll horizontally to see more columns. Double-click a cell to open its editor, then scroll inside it to read long values. Press `Enter` to save, `Shift+Enter` for a new line, or `Esc` to cancel. FastShell only writes changes back when it can safely identify and verify the original row. SQLite files open read-only.
- **Move content between Mac and Windows.** Use clipboard commands or the remote desktop toolbar to transfer text and files. The Windows host must allow clipboard redirection.
- **Bring your existing connections.** Preview and import OpenSSH configurations or Navicat NCX files. Importing does not connect to servers or overwrite existing connections. Passwords you choose to save are encrypted locally and only copied when you explicitly ask.

## Get started

1. Open FastShell on an **Apple Silicon Mac running macOS 14 or later**. If you have a `.dmg`, drag `FastShell.app` into Applications.
2. Press `⌘T` for a local terminal, or use `+` in the sidebar to add a connection. Opening a Redis, MQTT, or Kafka profile only opens the tab. Click Connect to go online; Disconnect keeps the tab open. Double-click to open SSH or RDP.
3. Open Driver Management from the sidebar filter menu to check or install components under Databases, Messaging, or Shared Runtime. The Kafka tab opens the Messaging category directly. Redis and MQTT require no installation. For RDP, enable Remote Desktop and Network Level Authentication (NLA) on the Windows host.

<details>
<summary>Build from source</summary>

Install Xcode 26.2 or later, the Rust 1.100.0 toolchain, and an ARM64 JDK 21. Run this from the project root:

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

The built app is at `build/macos-ssh/Build/Products/Release/FastShell.app`. Local builds are not notarized by Apple.

</details>

## Feedback and contact

Share suggestions or report problems in [GitHub Issues](https://github.com/LYX9527/fast-shell/issues), or email [fp4u5h7k@gmail.com](mailto:fp4u5h7k@gmail.com). Please include your FastShell version and steps to reproduce, and remove sensitive details such as server addresses, usernames, and passwords.
