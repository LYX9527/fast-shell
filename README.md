<p align="center">
  <img src="docs/assets/fastshell-hero.svg" alt="FastShell：macOS 原生工作台，集终端、远程连接、数据与 API 于一体" width="100%">
</p>

<p align="center"><strong>从本地命令到远程服务，用一个工作台完成。</strong></p>
<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>下载 FastShell</strong></a>
  · <a href="#功能一览">功能一览</a>
  · <a href="#安装">安装</a>
  · <a href="#源码构建">源码构建</a>
  · <a href="README_US.md">English</a>
</p>

---

FastShell 是为 Apple Silicon 打造的 macOS 原生工作台。你可以在左侧运行本地命令，在右侧通过 SSH 查看服务器并编辑远程文件，也可以在同一窗口切到 SQL 查询、消息调试或 API 请求。

## 功能一览

| 工作台 | 可以做什么 |
| :--- | :--- |
| **终端** | 使用多标签、左右分屏和终端搜索，把本地命令与 SSH 会话并排放置。 |
| **SSH 与 Docker** | 使用跳板机和本地端口转发，查看远端 CPU、内存、磁盘与网络状态。远端 Docker 可访问时，可查看容器及端口映射、启停容器，并在 SFTP 中定位 Compose 文件。 |
| **SFTP** | 在本地与远程双栏之间拖放文件，批量上传或下载，跟踪传输进度，直接编辑远程文本。 |
| **Windows 远程桌面** | 在独立 RDP 窗口操作 Windows，在 Mac 与 Windows 之间复制粘贴文本和文件。 |
| **SQL 数据库** | 连接 MySQL、MariaDB、PostgreSQL，或打开本地 SQLite 文件。浏览表结构，使用 SQL 补全，筛选和编辑数据；SQLite 仅支持只读访问。 |
| **API** | 调试 HTTP(S)、GraphQL、WebSocket 和 SSE。从浏览器复制 cURL / PowerShell 请求，或导入 Postman v2.1 集合；使用本地环境变量、断言和顺序运行，查看可折叠的格式化 JSON 响应。 |

### 数据与消息工作台（预览）

| 工作台 | 当前支持 |
| :--- | :--- |
| **向量数据库** | 连接 Milvus、Qdrant、Weaviate、pgvector 和 Elasticsearch，浏览数据并执行相似度检索，无需额外客户端驱动。 |
| **Redis** | 浏览独立实例的键、切换逻辑库、编辑常用数据类型和 TTL，执行受支持的控制台命令。当前不支持 Cluster 或 Sentinel。 |
| **MQTT** | 支持 MQTT 3.1、3.1.1 和 5.0，通过 TCP、TLS、WS 或 WSS 连接；发布和订阅 QoS 0–2 消息，在本地保存订阅。 |
| **Kafka** | 浏览 Broker、主题、分区和消费组，查看消费 Lag；按起点读取消息，暂停后继续，或发布单条消息。 |

### 连接、迁移与工作区

- **组织连接：** 分组、搜索常用连接；保存和恢复窗口、分屏、标签布局及最近打开的 SFTP 目录，不保存终端输出或运行中的任务。
- **迁移配置：** 预览并导入 OpenSSH 配置或 Navicat `.ncx` 文件；FastShell 自身配置可通过 JSON 导入导出，导出文件不含凭据和主机信任记录。
- **按需安装：** SQL 与 Kafka 所需驱动在应用内通过「驱动管理」显式安装，并共用 Java 运行时。启动时不会下载这些组件；Redis、MQTT 和向量库不需要额外驱动。

## 安装

**系统要求：Apple Silicon Mac，macOS 14 或更高版本。不提供 Intel 安装包。**

1. 在 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载 `FastShell-*-macos-arm64.dmg` 或 `.zip`，以及同一发布页的 `SHA256SUMS.txt`。
2. 在下载文件所在目录运行下方命令，确认所下载的安装包显示 `OK`。校验不通过时，不要打开安装包。
3. 打开 DMG 或解压 ZIP，将 `FastShell.app` 拖入「应用程序」。

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

发布包使用临时签名，未经 Apple 公证。首次启动如果被 macOS 拦截，在确认来源和校验值后，可在「系统设置 → 隐私与安全性」选择「仍要打开」。

安装后，从侧栏的 `+` 添加所需的连接；只想使用本地终端，不需要添加任何远程连接。

## 源码构建

源码构建需要 Apple Silicon Mac、完整版 Xcode 26.2 或更高版本、rustup，以及 ARM64 JDK 21。这里的 JDK 是**构建依赖**，与下载安装包后按需添加的运行时不同。

在仓库根目录安装构建脚本使用的 Rust 工具链：

```bash
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin
```

构建包含 SSH 的 Release 应用：

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

构建产物位于 `build/macos-ssh/Build/Products/Release/FastShell.app`。如果脚本找不到 JDK，可用 `FASTSHELL_JDK_HOME` 指定其安装目录。

| 目录 | 内容 |
| :--- | :--- |
| [`app/`](app/) | SwiftUI / AppKit 界面与各工作台 |
| [`core/`](core/) | Rust 核心：本地 PTY、SSH / SFTP、RDP 和原生桥接 |
| [`database/`](database/) | JDBC 和 Kafka 的 Java 工作进程 |
| [`scripts/`](scripts/) | macOS 构建与打包脚本 |

## 发布记录与反馈

- [版本发布](https://github.com/LYX9527/fast-shell/releases) · [仓库内发布说明](docs/release-notes/)
- [报告问题或提出建议](https://github.com/LYX9527/fast-shell/issues) · [邮件联系](mailto:fp4u5h7k@gmail.com)

提交问题时请附应用版本、macOS 版本、复现步骤和预期结果。贴日志或截图前，请遮盖凭据、令牌及私有地址。

## 许可证

FastShell 采用 [MIT 许可证](LICENSE)，允许商用、修改和再分发。分发 FastShell 的副本或实质性部分时，必须保留 `Copyright (c) 2026 LYX9527` 和 MIT 许可声明。第三方组件遵循各自的许可证。
