<p align="center">
  <img src="docs/assets/fastshell-hero-zh.svg" alt="FastShell v1.0.0 — 跨平台全栈终端、数据库、消息与 API 原生联调工作台" width="100%">
</p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><img src="https://img.shields.io/badge/Release-v1.0.0-9f7aea?style=flat-square" alt="Release v1.0.0"></a>
  <img src="https://img.shields.io/badge/macOS_14+-Apple_Silicon_%7C_Intel-1f2937?style=flat-square&logo=apple" alt="macOS Apple Silicon & Intel">
  <img src="https://img.shields.io/badge/Windows_10%2F11-x64_%7C_ARM64-0f4c81?style=flat-square&logo=windows" alt="Windows x64 & ARM64">
  <img src="https://img.shields.io/badge/Core-Rust_%2B_Swift_6_%2B_Tauri_v2_%2B_Go-2d3748?style=flat-square" alt="Tech Stack">
  <img src="https://img.shields.io/badge/Database_%26_Kafka-Zero_JVM_.fsplugin-0d9488?style=flat-square" alt="Zero JVM">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38a169?style=flat-square" alt="MIT License"></a>
</p>

<p align="center"><strong>一个不止于 Shell 的跨平台全栈同窗联调工作台</strong></p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>下载 v1.0.0 安装包</strong></a>
  · <a href="#四端安装包与原生插件">四端下载矩阵</a>
  · <a href="#核心功能">核心功能</a>
  · <a href="#技术架构与技术栈">技术架构</a>
  · <a href="#快速开始与校验">快速开始</a>
  · <a href="#从源码构建">源码构建</a>
  · <a href="README_US.md"><strong>English</strong></a>
</p>

---

排查线上问题最耗神的，往往不是问题本身，而是在 **终端 / Xshell、Navicat、Redis 客户端、Kafka 工具、Postman 与远程桌面** 之间来回切窗口核对同一个 `Request ID` 或订单号。

**FastShell** 将日常研发与运维高频使用的 **11 类工作台** 凝聚进同一个原生窗口：左侧连着三跳 SSH 跳板机跑日志、右侧分屏直接改 SFTP 远端配置或查 PostgreSQL / MySQL / 达梦 / ClickHouse 表数据，下方核对 Kafka 消费组积压或重放一条 HTTP / SSE 请求；选中终端或接口响应里的任意单号，右键即可直接跳到已打开的 SQL 表筛选或定位 Redis Key。

> **FastShell v1.0.0（Build 100）正式版已发布！**
> 原生支持 **macOS Apple Silicon（M 系列）**、**macOS Intel（`x86_64`）**、**Windows `x64`** 与 **Windows `ARM64`** 四大平台架构；全面弃用沉重的 Java / JDBC 运行时，切换至纯原生引擎与按需 `.fsplugin` 插件体系，并补齐 SQL 框选批量编辑、多行 TSV 粘贴、库表与数据库用户管理及 AI 数据库助手。详见 **[v1.0.0 中英文更新公告](docs/release-notes/1.0.0-build100.md)**。

<p align="center">
  <img src="docs/assets/fastshell-workbench-zh.svg" alt="FastShell 四大核心联调工作台总览" width="100%">
</p>

---

## 四端安装包与原生插件

前往 **[GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest)** 下载对应平台与 CPU 架构的安装包。所有数据库与消息能力均采用 **100% 纯原生二进制（无需安装 JDK / JVM 或手动寻找 JDBC JAR）**：

| 操作系统与芯片架构 | 主程序安装包 | 独立原生插件包（按需下载或离线导入） |
| :--- | :--- | :--- |
| **macOS · Apple Silicon**<br>M1 / M2 / M3 / M4（macOS 14+） | `FastShell-1.0.0-build100-macos-arm64.dmg`<br>`FastShell-1.0.0-build100-macos-arm64.zip` | `FastShell-Plugin-sql-1.0.0-macos-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.0.0-macos-arm64.tar.gz` |
| **macOS · Intel**<br>`x86_64`（macOS 14+） | `FastShell-1.0.0-build100-macos-x86_64.dmg`<br>`FastShell-1.0.0-build100-macos-x86_64.zip` | `FastShell-Plugin-sql-1.0.0-macos-x86_64.tar.gz`<br>`FastShell-Plugin-kafka-1.0.0-macos-x86_64.tar.gz` |
| **Windows · x64**<br>`x86_64`（Win 10 1809+ / Win 11） | `FastShell_1.0.0_x64-setup.exe`（NSIS）<br>`FastShell_1.0.0_x64_en-US.msi`（MSI） | *安装包已内置全部插件，开箱即用*<br>离线包：`FastShell-Plugin-{sql,kafka}-1.0.0-windows-amd64.tar.gz` |
| **Windows · ARM64**<br>Snapdragon / ARM64（Win 11） | `FastShell_1.0.0_arm64-setup.exe`（NSIS） | *安装包已内置全部插件，开箱即用*<br>离线包：`FastShell-Plugin-{sql,kafka}-1.0.0-windows-arm64.tar.gz` |

- **内置免插件秒开组件：** 本地终端、SSH / SFTP / Docker 监控、RDP / VNC / Telnet / 串口 / Mosh、`SQLite`、`ClickHouse`、`Redis`、`MQTT`、五大向量数据库（`Milvus` / `Qdrant` / `Weaviate` / `pgvector` / `Elasticsearch`）及 `API 工作台`。
- **按需原生插件（macOS 可在连接页一键下载安装，或通过「插件管理 → 导入离线包…」加载）：**
  - `sql.fsplugin`（约 7.5 MB）：一次安装直连 **PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、达梦 DM8、人大金仓 KingbaseES** 七大关系型数据库。
  - `kafka.fsplugin`（约 3.8 MB）：提供 **Apache Kafka** 集群节点、主题分区、消费组 Lag 诊断与无损消息预览/发布。

---

## 技术架构与技术栈

<p align="center">
  <img src="docs/assets/fastshell-architecture-zh.svg" alt="FastShell v1.0.0 跨平台纯原生技术架构" width="100%">
</p>

FastShell 坚持 **「双端原生宿主 + 共享 Rust 协议内核 + 进程隔离纯原生插件」** 的工程设计，拒绝 Electron 内存膨胀与 JVM 冷启动开销：

| 层级 | 核心技术栈 | 工程设计与职责 |
| :--- | :--- | :--- |
| **macOS 原生桌面层** | `Swift 6` · `SwiftUI` + `AppKit` · `SwiftTerm` · `WorkbenchKit` | 模块化 `WorkbenchCore` / `WorkbenchConnectors` / `WorkbenchUI` 架构；支持跟随系统 / 浅色 / 深色动态重绘；通过 C ABI 静态链接 Rust 核心库并开启 Hardened Runtime。 |
| **Windows 原生桌面层** | `Tauri v2`（Rust 宿主）· `React 18` · `TypeScript` · `WebView2` | 自研无边框系统风格一体化顶栏，1:1 对齐 macOS 视觉规范、分屏拖拽、右键菜单与快捷键体系；直接链接 `fastshell-engine` 原生 Rust 内核与 `fastshell_rdp.dll`。 |
| **跨平台 Rust 核心层 (`core/`)** | `Rust 1.100` · `tokio` · `russh 0.65`（含密钥重协商审计补丁）· `IronRDP` | 统一承载 POSIX `PTY` / Windows `ConPTY`、最多三跳 SSH 跳板、`-L/-R/-D` 端口转发与数据库自动隧道桥接、SFTP v3 并行分块与 `posix-rename` + SHA-256 乐观锁原子保存、以及嵌入式 NLA 远程桌面（`4096×4096` 动态重激活与 `CLIPRDR` 剪贴板通道）。 |
| **原生数据插件层 (`plugins/`)** | `Go 1.24`（`CGO_ENABLED=0` 纯静态编译）· `.fsplugin` JSON-RPC 管道协议 | 将七大关系型数据库驱动（`sql.fsplugin` Protocol v4）与 Kafka 客户端（`kafka.fsplugin` Protocol v1）隔离在按需拉起的轻量工作子进程中；安装与每次启动前强制校验 `manifest.json` 大小、`SHA-256` 摘要及平台代码签名。 |
| **安全与凭据存储** | `macOS Keychain` · `Windows Credential Vault / DPAPI` · `rustls` | 密码、私钥口令、API 认证令牌及 AI 密钥均加密保存在系统级凭据库，绝不明文落盘或随工作区/JSON 导出；SSH 主机指纹变更提供强交互核对拦截。 |

---

## 核心功能

### 1. 终端、远程主机与桌面协议

| 模块 | 功能亮点 |
| :--- | :--- |
| **多窗格本地终端** | 支持多标签、左右双栏分屏与 **2×2 四宫格分屏**（拖拽标签至四角实时预览热区）；支持终端全文检索、OSC 133 命令块跳转、自定义字体与 iTerm2 配色导入。快捷键 `⌘T` / `Ctrl+T` 秒开本地 Shell。 |
| **SSH 与三跳跳板** | 支持密码、`Ed25519 / ECDSA / RSA-SHA2` 私钥、本机 `SSH Agent`（兼容 `SSH_AUTH_SOCK`、1Password Agent、Secretive 及 Windows OpenSSH Pipe）与多轮键盘交互（OTP）。支持最多 **3 跳跳板链路**、主机密钥变更核对、以及本地 `-L`、远端 `-R`、动态 SOCKS5 `-D` 端口转发。 |
| **SFTP 双栏管理与远端编辑** | 支持从系统资源管理器直接拖入上传、本地/远端双栏拖拽互传、传输中心进度跟踪与同会话断点校验续传；支持 **自动跟随终端当前目录（CWD）** 与 `.` 隐藏文件显隐切换。双击远端配置文件即可在 **多标签 14 语言语法高亮编辑器** 中打开，原生支持 `UTF-8`、`UTF-8 BOM`、`UTF-16LE/BE`、`GB18030`（GBK）、`Big5`、`Shift_JIS`、`Windows-1252` 无损往返保存，并在上传前自动比对远端 `SHA-256` 防止覆盖他人并发修改。 |
| **主机实时监控与 Docker** | 右侧检查器实时采集 Linux CPU、内存、磁盘、运行时长及 **多网卡实时上下行带宽（`↑/↓`）**；自动探测远端 Docker（含 Rootless），支持查看容器状态与端口映射、启停容器、流式追踪实时日志或一键进入容器交互终端，并可从 Compose 路径一键跳至 SFTP 对应目录。 |
| **嵌入式 RDP / VNC / Mosh / 串口** | 内置支持 NLA 与堡垒机二次会话切换的 **Windows 远程桌面（RDP）**（可独立全屏、支持剪贴板同步）、默认强制 TLS 1.2+ VeNCrypt 校验的 **VNC**、免装客户端的 **内置 Mosh**（macOS），以及 **Telnet** 与 **串口（Serial 8N1 / 波特率与流控可配）**。 |
| **终端工具抽屉** | 仅在终端/SSH 标签下按需唤起：包含带独立安全审查与本地命令审计的 **AI 终端排障助手**、**单行命令片段库**、多机勾选核对的 **广播输入**，以及支持 `1× / 4×` 离线回放的 **终端录制（asciicast v2）**。 |

### 2. SQL 数据库、向量数据库与消息/缓存工作台

| 工作台 | 支持引擎与核心能力 |
| :--- | :--- |
| **SQL 关系型与分析型数据库** | 原生覆盖 **PostgreSQL、MySQL、MariaDB、SQLite、SQL Server、Oracle、ClickHouse、达梦 DM8、人大金仓 KingbaseES** 九大引擎。支持多库/Schema 树浏览、表与视图流式秒开分页（大表行数异步统计不阻塞首屏）、列结构与 DDL 查看、表头拖拽列宽与多条件筛选排序。<br>• **表格高效编辑：** 单格内联编辑、**框选多格统一批量修改（带原始行快照事务保护与 SQL 预览）**、新增/删除行、以及 **从其他表 / Navicat / Excel 复制多行 TSV 一键粘贴插入**（支持表头自动映射与跳过自增主键）。<br>• **运维与 AI：** 支持 **数据库新建/修改/删除**、**可视化建表设计器与表维护（重命名/清空/删除）**、**数据库用户与权限管理**、库表列名实时补全，以及 `610px` 抽屉式 **AI 数据库助手**。所有服务端数据库均可自定义 CA 证书并**一键勾选复用已保存的 SSH 主机自动建立隧道**。 |
| **向量数据库（Vector DB）** | 内置支持 **Milvus、Qdrant、Weaviate、pgvector、Elasticsearch**。查看集合/索引 Schema 与分片元数据、加载/释放集合内存、分页浏览记录、输入向量执行 Top-K 相似度检索，以及按后端能力新建集合、写入 JSON 实体或按 ID 删除。 |
| **Apache Kafka** | 通过 `kafka.fsplugin` 查看 Broker 节点、Topic 分区详情与 Consumer Group 消费积压（Lag）。支持从最早、最新、指定时间戳或精确 Offset 拉取消息，查看 Key / Value / Headers，创建/删除 Topic 及发送测试消息。**浏览消息全程不加入消费组、绝不提交或污染线上 Offset。** |
| **Redis** | 内置直连单机 Redis（支持 TLS 与 SSH 隧道），提供通配符渐进式 Key 扫描、逻辑库切换、`String / Hash / List / Set / ZSet` 可视化查看与增删改、TTL 管理、实例指标概览及常用命令控制台。 |
| **MQTT** | 内置支持 `MQTT 3.1 / 3.1.1 / 5.0`（覆盖 `TCP / TLS / WS / WSS`），支持 QoS 0–2 消息发布与多主题订阅、Retained 保留消息、Last Will 遗嘱配置及收发历史实时过滤。 |

### 3. API 联调工作台与跨窗格协同

- **全协议请求构建：** 支持 `HTTP / HTTPS`、`GraphQL`（Query + Variables 分栏）、表单与 Multipart 请求；内置 `Basic`、`Bearer`、`API Key` 与 **OAuth 2.0 授权码 + PKCE** 认证流程。
- **64 位无损 JSON 与响应分析：** 自研无损 JSON 格式化与语法高亮引擎，完整保留后端雪花算法（Snowflake `int64`）精度不丢失，支持代码折叠、交互式 JSON 大纲树（一键复制 JSONPath 或节点原值）、Cookie 解析与耗时明细。
- **实时流式接口调试：** 独立支持 **WebSocket** 双向消息收发与 **SSE（Server-Sent Events）** 事件流实时监听。
- **自动化集合与无缝导入：** 支持多套环境变量、声明式响应断言、JSON 变量提取串联运行（Collection Runner）；支持直接粘贴浏览器复制的 **cURL**、Windows **PowerShell `Invoke-WebRequest`** 或导入 **Postman Collection v2.1**。
- **同窗最后一公里联动 & 连接迁移：** 在终端日志或 API 响应中选中任意字符串，右键即可一键 **「在当前打开的 SQL 表中筛选此值」** 或 **「在当前 Redis 连接中定位此 Key」**；支持安全审核导入 OpenSSH `~/.ssh/config` 及一键导入 **Navicat `.ncx` 连接配置（含保存密码自动解密）**。

---

## 快速开始与校验

### macOS（Apple Silicon `arm64` & Intel `x86_64`，需 macOS 14.0+）

1. 从 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载对应芯片架构的 DMG（M 系列选 `macos-arm64`，Intel 选 `macos-x86_64`）以及 `SHA256SUMS.txt`。
2. 校验安装包完整性，确认输出 `OK` 后挂载 DMG 并将 `FastShell.app` 拖入 `/Applications`：

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

3. **首次启动 Gatekeeper 提示说明：** 开源发布包采用 Ad-hoc 签名（未配置 Apple 付费公证）。若首次启动提示「无法验证开发者」或「已损坏」，在确认上方 SHA-256 校验通过后，可在「系统设置 → 隐私与安全性」点击「仍要打开」，或在终端执行一次隔离属性清理：

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
```

### Windows（`x64` & `ARM64`，需 Windows 10 1809+ 或 Windows 11）

1. 从 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载 `FastShell_1.0.0_x64-setup.exe`（或 `.msi` / `arm64-setup.exe`）与 `SHA256SUMS-windows.txt`。
2. 在 PowerShell 中核对 SHA-256 摘要无误后运行安装程序（Windows 10/11 自带 WebView2 运行时，安装包已内置 `sql.fsplugin`、`kafka.fsplugin` 与 `fastshell_rdp.dll`，安装后所有数据库与远程桌面立即可用）：

```powershell
Get-FileHash .\FastShell_1.0.0_x64-setup.exe -Algorithm SHA256
```

---

## 从源码构建

### 环境要求

- **公共工具链：** Rust `1.100.0`（仓库已通过 [`rust-toolchain.toml`](rust-toolchain.toml) 锁定）、Go `1.24+`（`CGO_ENABLED=0` 编译原生 `.fsplugin`）。
- **macOS 构建额外要求：** macOS 14+、完整版 Xcode `26.2+`、CMake `3.20+`（仅首次构建内置 Mosh 客户端时使用，详见 [`MOSH-NOTICES.txt`](MOSH-NOTICES.txt)）。
- **Windows 构建额外要求：** Node.js `22+`、Python `3.12+`、Visual Studio 2022 C++ Build Tools（构建 ARM64 需勾选 `VC.Tools.ARM64`）。

### 1. 构建 macOS 版本（支持 Apple Silicon 本机构建与 Intel 交叉编译）

```bash
# 安装双架构 Rust 标准库
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin --target x86_64-apple-darwin

# 构建 Apple Silicon (arm64) Release 应用与 DMG
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release arm64
bash scripts/package-macos.sh build/macos-ssh/Build/Products/Release/FastShell.app dist/FastShell-1.0.0-build100-macos-arm64.dmg

# 交叉编译 Intel (x86_64) Release 应用与 DMG
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release x86_64
bash scripts/package-macos.sh build/macos-ssh-x86_64/Build/Products/Release/FastShell.app dist/FastShell-1.0.0-build100-macos-x86_64.dmg

# 打包双架构按需原生插件 (sql.fsplugin & kafka.fsplugin)
bash scripts/build-plugins-macos.sh --package-release dist 1.0.0 all
```

### 2. 构建 Windows 版本（支持 `x64` 与 `ARM64`）

```powershell
# 构建 Windows x64 安装包 (.exe + .msi) 与原生插件包
./scripts/build-windows.ps1 -Arch amd64 -Version 1.0.0

# 交叉构建 Windows ARM64 安装包 (.exe) 与原生插件包
./scripts/build-windows.ps1 -Arch arm64 -Version 1.0.0
```

### 仓库目录结构

| 目录 / 文件 | 说明 |
| :--- | :--- |
| [`app/`](app/) | macOS 原生客户端（Swift 6 + SwiftUI/AppKit）与本地 Swift Package [`WorkbenchKit`](app/Packages/WorkbenchKit/) |
| [`desktop/`](desktop/) | Windows / 跨平台桌面客户端（`desktop/src` React + TypeScript 前端工作台，`desktop/src-tauri` Tauri v2 Rust 宿主，`desktop/rdp-cdylib` 远程桌面动态库封装） |
| [`core/`](core/) | 跨平台共享 Rust 核心引擎（`crates/engine` SSH/PTY/ConPTY/SFTP/端口转发/Docker，`crates/rdp` IronRDP 核心，`crates/ffi` C ABI 桥接层） |
| [`plugins/`](plugins/) | 零 CGO 纯原生数据库与消息插件（`cmd/fastshell-plugin-sql` 七合一关系库引擎、`cmd/fastshell-plugin-kafka` Kafka 引擎） |
| [`scripts/`](scripts/) | 四端自动化构建、Mosh 源码校验编译、多语言词条导出（`export-web-i18n.py` / `localize-catalog.py`）与更新签名脚本 |
| [`docs/`](docs/) | 架构图示资源（[`docs/assets/`](docs/assets/)）、双语版本发布公告（[`docs/release-notes/`](docs/release-notes/)）与终端助手安全设计文档 |

---

## 国际化与翻译贡献

[`app/FastShell/Localizable.xcstrings`](app/FastShell/Localizable.xcstrings) 是双端共享的主词条目录（Windows 端通过 `python3 scripts/export-web-i18n.py` 自动同步生成双语词典）。无需安装 Xcode 即可按模块导出或校验翻译 JSON：

```bash
# 导出指定模块词条（省略 --area 则导出全量词条）
python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json

# 校验占位符并导入翻译
python3 scripts/localize-catalog.py import sftp-ja.json --apply
```

---

## 发布、更新签名与反馈

- **应用内更新签名机制：** 详见 [`UPDATE-SIGNING.md`](UPDATE-SIGNING.md)。FastShell 仅在编译期嵌入 Ed25519 公钥且更新清单验签通过时才允许应用内覆盖安装，绝不执行未经签名校验的在线包。
- **问题反馈：** [GitHub Releases](https://github.com/LYX9527/fast-shell/releases) · [历史更新说明](docs/release-notes/) · [提交 Issue 或功能建议](https://github.com/LYX9527/fast-shell/issues)（提交截图或日志前请务必隐去私钥、密码、Token 与内网敏感地址）。

## 开源许可证

FastShell 基于 **[MIT License](LICENSE)** 开源发布，允许自由使用、修改、商用与再分发（分发副本时请保留 `Copyright (c) 2026 LYX9527` 与 MIT 许可声明；第三方开源组件遵循其各自许可证）。

友情链接：[LINUXDO 社区](https://linux.do/)
