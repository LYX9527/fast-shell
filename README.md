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

**0.8.3（Build 28）**新增终端命令片段、SSH 广播、录制回放与 2×2 网格分屏；扩展远程协议与 JDBC 数据库支持，同一 SSH 会话可并行下载两个独立文件。修复了 Kafka 预览无法跨行复制和关闭右侧最后一个标签后分屏不折叠的问题。详见[中英文更新说明](docs/release-notes/0.8.3-build28.md)。

## 功能

### 终端与远程主机

| 功能 | 可以做什么 |
| :--- | :--- |
| **本地终端** | 打开多个标签和窗口，使用左右或 2×2 网格分屏，跨窗格移动标签，在终端内容中搜索。左右分屏关闭右侧最后一个标签后会自动折叠。用 `⌘T` 新建本地终端，不需要配置服务器。 |
| **SSH** | 核对主机指纹后，可使用密码、Ed25519 / ECDSA / RSA-SHA2 私钥、本机 SSH Agent 或键盘交互登录。键盘交互支持多轮提示（含 OTP）；Agent 可使用 `SSH_AUTH_SOCK` 或 1Password / Secretive 提供的套接字路径，不转发 Agent。支持最多三跳、Linux 主机指标和本机回环端口转发。 |
| **SFTP** | 拖放上传或下载文件和目录，在传输中心跟踪进度。单文件传输支持并行分块；同一 SSH 会话最多同时下载两个独立文件，服务器不接受额外通道时退回串行。上传和目录任务仍独占该会话的文件通道。单文件下载中断时，可在原 SSH 会话内校验后续传。上传、目录任务和重连后的下载不支持续传。支持编辑和回传远程文本；检测到远端原文件变化时会阻止覆盖并保留本地草稿。 |
| **Docker** | SSH 主机上的 Docker 可访问时，查看容器和端口映射，启动或停止容器。容器记录了 Compose 文件路径时，可从详情跳到 SFTP 定位该文件。 |
| **Windows 远程桌面** | 通过支持 NLA 的 RDP 主机打开 Windows 桌面，可从工作台分离为全屏窗口。远端允许相应的剪贴板重定向时，可在 Mac 与 Windows 之间复制粘贴纯文本和普通文件。 |
| **Telnet、串口、Mosh** | 显式选择本机可信的可执行文件，再打开交互式终端标签。不内置或自动下载工具，不保存这些会话的连接参数或凭据用于恢复。 |
| **VNC** | 输入主机和端口后，用 macOS 自带的屏幕共享打开，默认端口为 5900。不在 FastShell 内嵌入 VNC 会话。 |

从「文件 → 其他协议」发起连接。外部工具要求：

- **Telnet：** 选择已安装、支持 BSD `telnet` 的 `-c` 和 `-E` 选项的客户端。默认 TCP 端口为 23。Telnet 不加密，不要用它传输敏感信息。
- **串口：** 选择兼容 Taylor UUCP 的 `cu`（macOS 通常提供 `/usr/bin/cu`），并指定已连接、对当前用户可读写的 `/dev/cu.*` 设备和波特率。关闭终端标签即可断开。
- **Mosh：** 本机需要 `mosh` 和 `mosh-client`（客户端应与 `mosh` 同目录，或位于系统或 Homebrew 的标准 `bin` 目录）。远端需要在其 `PATH` 中安装 `mosh-server`，并允许访问会话选择的 UDP 端口（默认在 60000–61000 范围内）。初始登录使用 macOS 的 `/usr/bin/ssh` 及其配置；如需自定义 SSH 端口，可在 `~/.ssh/config` 中设置。

### 终端工具

- **命令片段：** 在「会话 → 终端工具」保存常用单行命令。插入时只写入当前终端，不替你按回车。片段以文本保存在本机，请勿保存密码和令牌。
- **广播输入：** 在当前窗口勾选已连接的 SSH 会话，核对命令及目标后一次性提交。不会同步日常键盘输入，也不会重试未接收的会话。提交结果不代表远端执行成功。
- **录制与回放：** 手动录制后续终端输出，最多 8 MiB 或 2 小时；导出后可离线以 1× 或 4× 回放。不会重放输入、连接主机或恢复录制前的屏幕；输出中可能含有回显的敏感信息。
- **Shell 集成：** 如果 Shell 已配置为发送 OSC 133 命令标记，可用「会话」菜单跳到上一条／下一条命令，或选中当前命令的输出。FastShell 不修改 Shell 启动脚本。

### 数据与消息工作台

| 工作台 | 可以做什么 |
| :--- | :--- |
| **SQL** | 连接 PostgreSQL、MySQL、MariaDB，或打开已有的本地 SQLite 文件。浏览表和视图、查看列与 DDL、分页筛选和排序。将鼠标移到表头分隔线附近，出现横向调整光标后即可拖动列宽；点击列名仍可排序。SQL 编辑器支持补全与执行选区或当前语句。符合条件的服务器表可在表浏览器内编辑、插入或删除行；SQLite 始终只读。 |
| **向量数据库** | 支持 Milvus、Qdrant、Weaviate、pgvector 和 Elasticsearch。查看集合、表或索引及其元数据，分页浏览记录，输入数值向量执行 Top-K 相似度查询。按后端支持的范围创建集合、写入 JSON 或按 ID 删除记录；不会把文本自动转换为向量。 |
| **Redis** | 按模式扫描键或直达指定键，切换逻辑库，检查并编辑常见数据类型和 TTL，查看实例与键空间信息。控制台支持一组常用命令；仅支持独立实例，不支持 Cluster 或 Sentinel。 |
| **MQTT** | 通过 TCP、TLS、WS 或 WSS 使用 MQTT 3.1、3.1.1 或 5.0。发布与订阅 QoS 0–2 消息，配置保留消息或遗嘱，并过滤最近的收发记录。订阅筛选器保存于本地；不会恢复 Broker 上旧会话的订阅或在途 QoS 状态。 |
| **Kafka** | 检查 Broker、主题、分区及消费组 Lag。按最早、最新、时间或偏移量开始读消息，暂停后继续，并查看键、值和消息头。JSON 和文本预览可跨行选择并复制，信息表格可从右键菜单复制单元格。支持主题创建、删除和单条消息发布。浏览消息不会加入消费组或提交偏移量。 |

**驱动按需安装。** 在应用的「驱动管理」中安装相应 JDBC 驱动或 Kafka 客户端，它们共用应用管理的 Temurin 21 运行时。启动应用、打开管理页不会触发下载。Redis、MQTT 和向量库无需额外驱动。

**扩展 JDBC 数据库。** SQL Server、Oracle、ClickHouse、达梦 DM8 和人大金仓 KingbaseES 支持连接、浏览表及列、分页和运行 SQL。先安装 Java 运行时，再在「驱动管理」导入自己从厂商获取并核验的 Java 21 兼容 JAR；ClickHouse 需要包含依赖的 JDBC v2 `all` JAR。驱动以当前用户权限运行，FastShell 记录哈希来检测文件变化，不验证发布者。上述数据库暂不支持表格写入、DDL 查看或自定义 CA；直接执行 SQL 仍按数据库账号权限运行。Oracle Thin 使用服务名且仅浏览当前模式；ClickHouse 使用 HTTP(S) 端口；达梦和人大金仓暂限回环地址，可配合独立的 SSH 隧道。

### API 工作台

- **构建请求：** 发送 HTTP(S) 请求，在请求体中编辑 GraphQL 查询和 JSON 变量，也可发送 JSON、文本或表单。支持 Basic、Bearer、API Key，以及 OAuth 2.0 授权码 + PKCE。
- **检查与复用：** 查看状态码、耗时、响应头及可折叠的 JSON；把请求保存到本地集合和文件夹。用环境变量、声明式断言和 JSON 值提取，将前一个响应的值传给顺序运行中的后续请求。
- **迁移已有请求：** 粘贴浏览器复制的 cURL、PowerShell `Invoke-WebRequest`，或导入 Postman Collection v2.1。导入只解析配置，不执行命令和脚本，也不会导入 Postman 的认证配置或变量值。
- **调试事件流：** 在独立模式中收发 WebSocket 文本消息，或查看 SSE 的事件名、ID 和数据。流模式不继承 HTTP 模式的认证、请求头和环境变量。

### 连接管理与布局

- **查找连接：** 按类型筛选，拖放到多级分组，或用 `⌘⇧K` 按名称、地址或分组查找保存的连接。
- **迁移配置：** 导入受支持的 OpenSSH 主机配置与 Navicat `.ncx` 数据库连接。FastShell JSON 用于迁移 **SSH 连接、分组和端口转发模板**，不包含凭据、主机信任记录或其他类型的连接，不是完整备份。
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

## 源码构建

需要 Apple Silicon、完整版 Xcode 26.2 或更高版本、rustup 和 ARM64 JDK 21。JDK 用于编译 Java 工作进程，与应用安装后按需下载的运行时是两回事。

在仓库根目录运行：

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

生成的应用位于 `build/macos-ssh/Build/Products/Release/FastShell.app`。如需指定 JDK 路径，设置 `FASTSHELL_JDK_HOME`。上面的构建开关与[发布工作流](.github/workflows/release-macos.yml)一致，用于启用 SSH。

| 源码入口 | 内容 |
| :--- | :--- |
| [`WorkbenchView.swift`](app/FastShell/WorkbenchView.swift) | 连接侧栏、标签、窗格与工作台入口 |
| [`WorkbenchKit`](app/Packages/WorkbenchKit/) · [`WorkbenchConnectorCatalog.swift`](app/FastShell/WorkbenchConnectorCatalog.swift) | `WorkbenchCore` 定义连接器协议，`WorkbenchConnectors` 提供连接与传输实现，`WorkbenchUI` 提供共用界面组件；应用内注册 11 类工作台，暂不加载第三方插件 |
| [`DatabaseWorkbench.swift`](app/FastShell/DatabaseWorkbench.swift) · [`VectorDBWorkspaceViews.swift`](app/FastShell/VectorDBWorkspaceViews.swift) · [`ServiceWorkbenchTab.swift`](app/FastShell/ServiceWorkbenchTab.swift) | SQL、向量库和消息服务的工作台 |
| [`APIWorkbench.swift`](app/FastShell/APIWorkbench.swift) | 请求编辑器、响应查看和流模式 |
| [`core/`](core/) · [`database/`](database/) | Rust 终端和远程协议核心、JDBC 与 Kafka Java 工作进程 |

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
