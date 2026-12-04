<p align="center">
  <img src="app/FastShell/Assets.xcassets/AppIcon.appiconset/AppIcon-128.png" alt="FastShell 图标" width="96" height="96">
</p>

<h1 align="center">FastShell</h1>
<p align="center"><strong>一个不止 Shell 的 Shell 工具</strong></p>
<p align="center">Apple Silicon · macOS 14+ · <a href="https://github.com/LYX9527/fast-shell/releases">下载</a> · <a href="README_US.md">English</a></p>

在同一个 macOS 工作台里打开终端、管理远程连接、编辑文件、查询数据库和调试 API。

## 当前功能

| 功能 | 可以做什么 |
| --- | --- |
| **本地终端** | 使用多个标签、左右分屏和终端搜索，并排查看本地命令和远程会话。 |
| **SSH** | 连接服务器，使用跳板和端口转发，查看 CPU、内存、磁盘与网络状态。 |
| **SFTP** | 在双栏之间拖放文件、批量传输和查看进度，直接打开并编辑远程文本。 |
| **数据库** | 浏览和查询 MySQL、MariaDB、PostgreSQL 与 SQLite；支持 SQL 补全、数据筛选和编辑（SQLite 只读）。 |
| **Windows 远程桌面** | 在独立窗口操作 Windows，在 Mac 和 Windows 之间复制粘贴文本和文件。 |
| **API 工作台** | 从浏览器复制的 cURL 或 PowerShell 导入请求，也可导入 Postman 集合；支持运行请求集合、格式化和折叠 JSON 响应。 |

连接可以分组和搜索，支持导入 OpenSSH 和 Navicat 连接配置，以及保存和恢复工作区。

**预览功能：** 向量数据库、Redis、MQTT 和 Kafka 工作台。

## 下载与安装（macOS Apple Silicon）

1. 前往 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases) 下载最新的 `FastShell-*-macos-arm64.dmg` 或 `.zip`。
2. 打开 DMG 或解压 ZIP，将 `FastShell.app` 拖入「应用程序」。
3. 安装包未经 Apple 公证。若首次打开时提示无法验证开发者，请确认安装包来自官方 Releases，并用同一发布页的 `SHA256SUMS.txt` 核对；然后在「系统设置 → 隐私与安全性」选择「仍要打开」。

   如果没有「仍要打开」，且已确认下载来源和校验值，可以只移除 FastShell 的下载隔离标记。若校验不通过，请重新下载，不要执行此命令。

   ```bash
   xattr -d com.apple.quarantine /Applications/FastShell.app
   ```

## 反馈

通过 [GitHub Issues](https://github.com/LYX9527/fast-shell/issues) 或[邮件](mailto:fp4u5h7k@gmail.com)反馈问题和建议。
