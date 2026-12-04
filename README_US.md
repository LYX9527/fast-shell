<p align="center">
  <img src="app/FastShell/Assets.xcassets/AppIcon.appiconset/AppIcon-128.png" alt="FastShell icon" width="96" height="96">
</p>

<h1 align="center">FastShell</h1>
<p align="center"><strong>A shell tool that's more than a shell.</strong></p>
<p align="center">Apple Silicon · macOS 14+ · <a href="https://github.com/LYX9527/fast-shell/releases">Download</a> · <a href="README.md">简体中文</a></p>

Open a terminal, manage remote connections, edit files, query databases, and test APIs in one macOS workspace.

## Features

| Feature | What you can do |
| --- | --- |
| **Local terminal** | Use tabs, split panes, and terminal search. Keep local commands and remote sessions side by side. |
| **SSH** | Connect to servers, use jump hosts and port forwarding, and view CPU, memory, disk, and network usage. |
| **SFTP** | Drag files between panes, transfer them in batches, and track progress. Open and edit remote text files directly. |
| **Databases** | Browse and query MySQL, MariaDB, PostgreSQL, and SQLite. Use SQL completion, filter rows, and edit data (SQLite is read-only). |
| **Windows Remote Desktop** | Use Windows in a separate window and copy and paste text or files between Mac and Windows. |
| **API workbench** | Import requests copied from the browser as cURL or PowerShell, or import Postman collections. Run request collections and format or collapse JSON responses. |

Group and search connections, import OpenSSH and Navicat configurations, and save or restore workspaces.

**In preview:** Vector database, Redis, MQTT, and Kafka workbenches.

## Download and install (macOS on Apple Silicon)

1. Download the latest `FastShell-*-macos-arm64.dmg` or `.zip` from [GitHub Releases](https://github.com/LYX9527/fast-shell/releases).
2. Open the DMG or extract the ZIP, then drag `FastShell.app` into Applications.
3. The app is not notarized by Apple. If macOS can’t verify the developer on first launch, confirm you downloaded it from the official Releases page and check it against that release’s `SHA256SUMS.txt`. Then choose **Open Anyway** in **System Settings → Privacy & Security**.

   If **Open Anyway** is unavailable and you’ve verified the download and checksum, you can remove the quarantine attribute from FastShell only. If the checksum doesn’t match, download the app again instead.

   ```bash
   xattr -d com.apple.quarantine /Applications/FastShell.app
   ```

## Feedback

Share suggestions or report problems through [GitHub Issues](https://github.com/LYX9527/fast-shell/issues) or [email](mailto:fp4u5h7k@gmail.com).
