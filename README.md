<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell：面向终端、远程连接、数据和 API 的 macOS 工作台" width="100%">
</p>

<p align="center"><strong>一个不止Shell的Shell工具</strong></p>
<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>下载 FastShell</strong></a>
  · <a href="#功能">功能</a>
  · <a href="#快速开始">快速开始</a>
  · <a href="#源码构建">源码构建</a>
  · <a href="README_US.md">English</a>
</p>

---

FastShell 是为 Apple Silicon 打造的 macOS 原生工具。把本地终端和 SSH 放在左右分屏，一边运行命令，一边用 SFTP 编辑远程配置；需要核对应用行为时，用 SQL 查询、查看 Kafka 消费积压，或直接重放一条 HTTP 请求。

**0.10.15（Build 61）**新增浅色／深色／跟随系统界面外观、SFTP 隐藏文件显示选项与 SSH 主机密钥变更确认，并修复终端 PTY 尺寸同步与右键菜单点击响应。详见[中英文更新说明](docs/release-notes/0.10.15-build61.md)。

## 功能

### 终端与远程主机

| 功能 | 可以做什么 |
| :--- | :--- |
| **本地终端** | 打开多个标签和窗口，使用左右或 2×2 网格分屏，跨窗格移动标签，在终端内容中搜索。左右分屏关闭右侧最后一个标签后会自动折叠。用 `⌘T` 新建本地终端，不需要配置服务器。 |
| **SSH** | 核对主机指纹后，可使用密码、Ed25519 / ECDSA / RSA-SHA2 私钥、本机 SSH Agent 或键盘交互登录。键盘交互支持多轮提示（含 OTP）；Agent 可使用 `SSH_AUTH_SOCK` 或 1Password / Secretive 提供的套接字路径，不转发 Agent。支持最多三跳、Linux 主机指标和回环端口转发：本地 `-L`、远端 `-R` 和动态 SOCKS5 `-D`（仅 TCP）。远端 `-R` 的实际监听范围还取决于 SSH 服务器配置。 |
| **SFTP** | 拖放上传或下载文件和目录，在传输中心跟踪进度。单文件传输支持并行分块；同一 SSH 会话最多同时下载两个独立文件，服务器不接受额外通道时退回串行。上传和目录任务仍独占该会话的文件通道。单文件下载中断时，可在原 SSH 会话内校验后续传。上传、目录任务和重连后的下载不支持续传。支持编辑和回传远程文本；检测到远端原文件变化时会阻止覆盖并保留本地草稿。 |
| **Docker** | SSH 主机上的 Docker 可访问时，查看容器和端口映射，启动或停止容器；也可在独立窗口查看最近 100 行并持续跟踪日志，或打开单独的容器终端标签。容器记录了 Compose 文件路径时，可从详情跳到 SFTP 定位该文件。 |
| **Windows 远程桌面** | 通过支持 NLA 的 RDP 主机打开 Windows 桌面，可从工作台分离为全屏窗口。远端允许相应的剪贴板重定向时，可在 Mac 与 Windows 之间复制粘贴纯文本和普通文件。 |
| **Telnet、串口** | 在「新建连接」保存配置，直接打开终端标签，不需要另装客户端。Telnet 默认端口为 23，不加密，FastShell 不会自动发送保存的密码。串口支持可读写的 `/dev/cu.*` 设备、常用波特率，并可配置数据位、校验位、停止位和流控；默认 8N1、无流控，无需密码。 |
| **VNC** | 在 FastShell 标签内查看和控制桌面。支持 RFB 3.7／3.8 和标准 VNC 密码认证，默认端口为 5900。新建连接默认要求通过 VeNCrypt X509Vnc／X509None 使用 TLS 1.2+，并按 macOS 信任配置验证证书和主机名或 IP，不会回退到明文。已有明文连接保留原设置。 |
| **Mosh** | 使用内置客户端在终端标签中打开 Mosh，不需要在 Mac 上安装 `mosh` 或调用系统 `ssh`。支持密码、SSH Agent 和键盘交互登录。 |

这些连接从「新建连接」创建，并保存在左侧连接列表。支持密码的类型可在本机加密保存密码，右键连接可显式复制。

Mosh 会先通过 FastShell 的 SSH 核对主机密钥并登录，再连接至同一主机的 UDP 端口。远端需安装可从 `PATH` 运行的 `mosh-server`，使用 UTF-8 locale，并开放它分配的 UDP 端口（默认在 60000–61000 范围内）。可通过 SSH 跳板启动，但 UDP 不经过跳板，Mac 仍须直接访问目标主机的 UDP 端口。选「仅本次信任」时需手动输入密码，不会自动使用已保存的密码。

### 终端工具

从右上角打开「终端工具」，在终端下方展开。单窗格、左右分屏和四宫格均可使用；将标签拖到工作区左下或右下，可预览并创建四宫格。

- **终端助手：** 从本地或 SSH 终端的工具栏打开助手，无需重新连接。可续聊、搜索本地历史、按需附加终端片段或开启当前窗格共享。排障命令会经过独立审查，审查结论和执行结果可在本机审计中查看。详见[更新说明](docs/release-notes/0.10.8-build54.md)。
- **命令片段：** 在「终端工具」中保存常用单行命令。插入时只写入当前终端，不替你按回车。片段以文本保存在本机，请勿保存密码和令牌。
- **广播输入：** 在当前窗口勾选已连接的 SSH 会话，核对命令及目标后一次性提交。发送后保留所选会话，可继续核对并发送下一条。不会同步日常键盘输入，也不会重试未接收的会话。提交结果不代表远端执行成功。
- **录制与回放：** 手动录制后续终端输出，最多 8 MiB 或 2 小时；导出后可离线以 1× 或 4× 回放。不会重放输入、连接主机或恢复录制前的屏幕；输出中可能含有回显的敏感信息。
- **Shell 集成：** 如果 Shell 已配置为发送 OSC 133 命令标记，可用「会话」菜单跳到上一条／下一条命令，或选中当前命令的输出。FastShell 不修改 Shell 启动脚本。

### 数据与消息工作台

| 工作台 | 可以做什么 |
| :--- | :--- |
| **SQL** | 连接 PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、ClickHouse、达梦 DM8、人大金仓 KingbaseES，或打开已有的本地 SQLite 文件。浏览表和视图、查看列与 DDL、分页筛选和排序。将鼠标移到表头分隔线附近，出现横向调整光标后即可拖动列宽；点击列名仍可排序。SQL 编辑器支持补全与执行选区或当前语句。服务器连接支持自定义 CA 证书，并可直接复用已保存的 SSH 主机自动建立隧道。符合条件的关系型表可在表浏览器内编辑、插入或删除行；SQLite 默认只读保护，可按需一键切换为读写编辑；ClickHouse 使用 HTTP(S) 端口，表浏览器为只读。 |
| **向量数据库** | 支持 Milvus、Qdrant、Weaviate、pgvector 和 Elasticsearch。查看集合、表或索引及其元数据，分页浏览记录，输入数值向量执行 Top-K 相似度查询。按后端支持的范围创建集合、写入 JSON 或按 ID 删除记录；不会把文本自动转换为向量。 |
| **Redis** | 按模式扫描键或直达指定键，切换逻辑库，检查并编辑常见数据类型和 TTL，查看实例与键空间信息。控制台支持一组常用命令；仅支持独立实例，不支持 Cluster 或 Sentinel。 |
| **MQTT** | 通过 TCP、TLS、WS 或 WSS 使用 MQTT 3.1、3.1.1 或 5.0。发布与订阅 QoS 0–2 消息，配置保留消息或遗嘱，并过滤最近的收发记录。订阅筛选器保存于本地；不会恢复 Broker 上旧会话的订阅或在途 QoS 状态。 |
| **Kafka** | 检查 Broker、主题、分区及消费组 Lag。按最早、最新、时间或偏移量开始读消息，暂停后继续，并查看键、值和消息头。JSON 和文本预览可跨行选择并复制，信息表格可从右键菜单复制单元格。支持主题创建、删除和单条消息发布。浏览消息不会加入消费组或提交偏移量。 |

**纯原生架构，免 JDK 按需安装插件。** SQLite、ClickHouse、Redis、MQTT 和向量库均内置于应用，开箱即用。PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、达梦 DM8 与人大金仓 KingbaseES 共用一份官方 Apple Silicon 原生关系库插件（`sql.fsplugin`），Kafka 使用原生消息插件（`kafka.fsplugin`），无需下载 Java 运行时或手动导入 JAR。可在连接工作台内一键安装并连接，或在「插件管理」按需安装与卸载；启动应用或打开管理页不会触发下载，插件安装与启动前均校验 SHA-256 与 macOS 代码签名。

### API 工作台

- **构建请求：** 发送 HTTP(S) 请求，在请求体中编辑 GraphQL 查询和 JSON 变量，也可发送 JSON、文本或表单。支持 Basic、Bearer、API Key，以及 OAuth 2.0 授权码 + PKCE。
- **检查与复用：** 查看状态码、耗时、响应头及可折叠的 JSON；把请求保存到本地集合和文件夹。用环境变量、声明式断言和 JSON 值提取，将前一个响应的值传给顺序运行中的后续请求。
- **恢复历史：** 在分页历史里打开近期草稿或已保存版本的副本，不会自动发送，也不会覆盖现有草稿。磁盘历史只保留请求摘要；未保存的草稿退出后无法恢复。
- **迁移已有请求：** 粘贴浏览器复制的 cURL、PowerShell `Invoke-WebRequest`，或导入 Postman Collection v2.1。导入只解析配置，不执行命令和脚本，也不会导入 Postman 的认证配置或变量值。cURL 会保留显式请求头；复制脱敏 cURL 与复制原始请求头是不同操作。URLSession 不支持发送传输层管理的请求头或 cURL 的请求头抑制规则。
- **调试事件流：** 在独立模式中收发 WebSocket 文本消息，或查看 SSE 的事件名、ID 和数据。流模式不继承 HTTP 模式的认证、请求头和环境变量。

### 连接管理与布局

- **查找连接：** 按类型筛选，拖放到多级分组，或用 `⌘⇧K` 按名称、地址或分组查找保存的连接。
- **迁移配置：** 导入受支持的 OpenSSH 主机配置与 Navicat `.ncx` 数据库连接。FastShell JSON 用于迁移 **SSH 连接、分组和端口转发模板**，不包含凭据、主机信任记录或其他类型的连接，不是完整备份。
- **审核 OpenSSH 导入：** 可显式选择 `Include` 引用的文件；只展开无条件的字面绝对路径，支持 `Match all` 和静态 `Match originalhost`。预览会标记不支持的规则，不会执行 `Match exec` 或 `ProxyCommand`。若确认原代理只是经过 SSH 跳板，可在 FastShell 手动建立并核对 `ProxyJump` 路线；不要用直连替代无法确认的代理。
- **保存布局：** 保留本地与 SSH 终端的窗口、分屏、标签顺序及最近的 SFTP 目录。恢复后按需启动或连接；不会恢复终端输出、运行中的进程或数据库/API 等工作台标签。

### 工作台设置

按 `⌘,` 打开独立「设置」窗口。在「常规」选择界面语言（跟随系统、简体中文或 English）和默认本地 Shell；在「快捷键」点击按键区后直接按下组合键，或用菜单恢复默认和停用。保存后，已翻译的界面即时更新，不会断开会话；macOS 标准菜单可能需要重启应用。Shell 只影响新建的本地终端，不改变系统或远程主机的登录 Shell。

通过「打开 JSON」可以编辑同一份设置文件。版本 `2` 使用 `workbench.language`（`system`、`zh-Hans` 或 `en`）、`terminal.integrated.shell.osx`（`system` 或 `/etc/shells` 中的路径）和 `workbench.keybindings`（例如 `{"newLocalTerminal":"cmd+shift+t","findInTerminal":"none"}`）。版本 `1` 仍可读取；无效文件不会覆盖上次有效的设置。JSON 不包含连接密码或私钥。

## 快速开始

**系统要求：搭载 Apple Silicon 的 Mac，macOS 14 或更新版本。**

1. 在 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载 arm64 DMG 或 ZIP，并下载同一版本的 `SHA256SUMS.txt`。
2. 在下载目录运行校验命令。确认你下载的文件显示 `OK` 后，打开 DMG 或解压 ZIP，将 `FastShell.app` 拖入「应用程序」。如果校验失败，不要打开安装包。

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

### 首次启动被 macOS 拦截

发布包使用 Ad-hoc 签名，未经 Apple 公证。如果首次打开提示「无法验证开发者」或「已损坏」，先确认安装包来自官方 GitHub Releases，并且 SHA-256 校验通过。如果校验失败，请重新下载，不要继续打开。

校验通过后，优先在「系统设置 → 隐私与安全性」选择「仍要打开」。如果该选项未出现，请确认已将 `FastShell.app` 拖入「应用程序」，然后在终端运行一次以下命令，再重新打开 FastShell：

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
```

此命令仅移除 FastShell 的下载隔离标记，不会清除其他扩展属性或更改系统安全设置。如果仍提示损坏，请重新下载并核对校验值。

启动后，用 `⌘T` 打开本地终端；从左侧「连接」栏的 `+` 选择「新建连接」或「新建 API 请求」。打开已保存的 Redis、MQTT 或 Kafka 标签后，点击工作台内的「连接」才会访问服务。

### 软件更新

在「设置 → 软件更新」查看本机版本、Build、编译时间、GitHub 最新正式版和发布记录。菜单栏「FastShell → 检查更新…」打开同一页面。FastShell 运行时默认每天检查一次正式版，不检查草稿或预发布版本，不上传连接数据或统计升级情况。

安装应用内更新需要本机嵌有发布公钥、新版发布清单和 DMG 通过验签，以及新版应用通过 macOS 的运行检查。下载后须手动确认「安装并退出」。现有 tag 发布流程不配置应用内更新签名，也不运行 Apple 公证；请从 GitHub 下载本版安装包并手动安装。详见[更新签名说明](UPDATE-SIGNING.md)。

### 已保存连接的密钥

连接凭据仍以加密形式保存在本地目录，主密钥保存在本机的 macOS 登录钥匙串，不随 iCloud 同步。已有 `.password-key` 文件只有在钥匙串写入并读回核对成功后才会移除；钥匙串锁定或拒绝访问时会保留旧文件并重试。Ad-hoc 签名的应用升级后，macOS 可能在使用已保存凭据时重新要求授权。请先确认应用来源。只复制数据库到另一台 Mac 不会转移钥匙串密钥。

## 源码构建

需要 Apple Silicon、完整版 Xcode 26.2 或更高版本、rustup、Go 1.24 或更高版本（arm64）和 CMake 3.20 或更高版本。Go 用于编译 SQL 与 Kafka 原生插件（`CGO_ENABLED=0`）；CMake 用于构建内置 Mosh 客户端，运行应用时不需要 Go 或 CMake。首次构建会下载并校验 Mosh 与 Protobuf 源码，后续可使用缓存离线构建。详见 [Mosh 第三方许可与构建说明](MOSH-NOTICES.txt)。

在仓库根目录运行：

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

生成的应用位于 `build/macos-ssh/Build/Products/Release/FastShell.app`（`Debug` 构建会自动将原生插件嵌入 `Contents/Resources/Plugins/` 以便本地免下载联调；`Release` 构建可通过 `bash scripts/build-plugins-macos.sh --package-release dist <version>` 生成按需下载的独立插件包）。上面的构建开关与[发布工作流](.github/workflows/release-macos.yml)一致，用于启用 SSH。

| 源码入口 | 内容 |
| :--- | :--- |
| [`WorkbenchView.swift`](app/FastShell/Workbench/WorkbenchView.swift) | 连接侧栏、标签、窗格与工作台入口 |
| [`WorkbenchKit`](app/Packages/WorkbenchKit/) · [`WorkbenchConnectorCatalog.swift`](app/FastShell/Workbench/WorkbenchConnectorCatalog.swift) | `WorkbenchCore` 定义连接器协议，`WorkbenchConnectors` 提供连接与传输实现（含内置 SQLite 与 ClickHouse 原生后端），`WorkbenchUI` 提供共用界面组件；应用内注册 11 类工作台，仅加载受控验签的官方原生数据插件 |
| [`DatabaseWorkbench.swift`](app/FastShell/Database/DatabaseWorkbench.swift) · [`VectorDBWorkspaceViews.swift`](app/FastShell/VectorDB/VectorDBWorkspaceViews.swift) · [`ServiceWorkbenchTab.swift`](app/FastShell/Services/ServiceWorkbenchTab.swift) | SQL、向量库和消息服务的工作台 |
| [`APIWorkbench.swift`](app/FastShell/API/APIWorkbench.swift) | 请求编辑器、响应查看和流模式 |
| [`core/`](core/) · [`plugins/`](plugins/) | Rust 终端和远程协议核心、SQL 与 Kafka 纯原生工作进程插件（`.fsplugin`） |

## 贡献翻译

[字符串目录](app/FastShell/Localizable.xcstrings)是界面译文的唯一来源。无需打开 Xcode 就能导出某个功能区的一份 JSON；例如为 SFTP 翻译日语（省略 `--area` 则导出整个应用）：

```bash
python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json
```

只改 `strings` 中的值，保留键和 `%@`、`%lld` 等占位符。贡献时提交这一份 JSON 即可。维护者导入时会校验占位符；去掉 `--apply` 可预检，不写文件：

```bash
python3 scripts/localize-catalog.py import sftp-ja.json --apply
```

编译入应用的语言会出现在设置中，未翻译的词条回退到源文案。新增界面时用 SwiftUI 可抽取的字面量或 `LocalizedStringResource`；模型和 AppKit 文案用 `WorkbenchLocalization.string`（内部调用 `String(localized:)`），不要翻译协议值和用户数据。构建后可用 `localize-catalog.py index --build-dir` 指向编译器的 `.stringsdata` 目录，刷新功能区索引。

## 发布与反馈

[发布列表](https://github.com/LYX9527/fast-shell/releases) · [历史发布说明](docs/release-notes/) · [提交问题或建议](https://github.com/LYX9527/fast-shell/issues)

报告问题时请附应用版本、macOS 版本、复现步骤和预期结果；分享日志或截图前请遮盖凭据、令牌和私有地址。

## 许可证

FastShell 采用 [MIT 许可证](LICENSE)，允许商用、修改和再分发。分发软件的副本或实质性部分时，须保留 `Copyright (c) 2026 LYX9527` 和 MIT 许可声明。第三方组件遵循各自的许可证。

友情链接：[LINUXDO社区](https://linux.do/)
