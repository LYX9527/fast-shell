<p align="center">
  <img src="app/FastShell/Assets.xcassets/AppIcon.appiconset/AppIcon-128.png" alt="FastShell 图标" width="96" height="96">
</p>

<h1 align="center">FastShell</h1>
<p align="center"><strong>一个不止 Shell 的 Shell 工具</strong></p>
<p align="center">Apple Silicon · macOS 14+ · <a href="README_US.md">English</a></p>

把本地终端、SSH、SFTP、数据库和 Windows 远程桌面放进同一个 macOS 工作台。从终端排查服务，到编辑远端配置、查询数据库，不必来回切换应用。

## 同一个工作台，五种用法

| 你要做的事 | FastShell 提供什么 |
| --- | --- |
| **打开本地终端** | 多标签、左右分屏和终端查找。把本地命令与远端会话并排放在手边。 |
| **管理 SSH 服务器** | 密码或 OpenSSH 私钥登录、SSH 跳板、本地端口转发，以及 Linux 服务器的 CPU、内存、磁盘和网络概况。 |
| **传输或编辑远端文件** | 双栏 SFTP、拖放与批量传输、独立传输中心。双击文本可直接编辑，无后缀文本也能识别；可同时打开多个文件，较大的文件按段编辑。 |
| **查询和编辑数据库** | 支持 MySQL、MariaDB、PostgreSQL 和 SQLite。浏览库表与结构，按数据库方言补全 SQL，筛选和排序数据，直接在格内打开长文本或 JSON。 |
| **操作 Windows 远程桌面** | 支持键鼠输入和常用 Windows 组合键，Mac 与 Windows 之间可双向复制粘贴纯文本和文件。全屏桌面在独立窗口打开，主窗口仍可操作。 |

## 0.6.x：API 工作台

请求地址支持 HTTP 和 HTTPS。保存时再选择名称、集合和环境；参数与请求头可在表格内编辑，取消勾选即可暂时停用。点选正文类型后，JSON 可高亮和格式化。

- **从浏览器带入请求**：在 Chrome / Edge 开发者工具的「网络」面板右键复制为 cURL 或 PowerShell。回到 FastShell，点连接侧栏「+ → 新建 API 请求」，再点「粘贴导入」（`⌘⇧V`）。确认预览后可编辑参数、请求头和正文，只有点「发送」才发出请求。识别到的凭据和 Cookie 会移除；请在发送或保存前检查自定义字段和原始正文。
- **管理和检查请求**：支持 Postman Collection v2.1 导入导出、本地多级集合、环境变量和历史。响应可按原文、格式化 JSON 或折叠树查看，也可搜索、复制或另存。格式化视图中点击行号旁的箭头可折叠对象或数组，收起后显示字段数或元素数。Postman 脚本不会执行；不支持浏览器「复制为 Fetch」。
- **认证与协议**：支持 Basic、Bearer、API Key、Cookie 会话、客户端证书，以及接受 `fastshell-api://oauth/callback` 的 OAuth 2.0 PKCE 服务。可发送 GraphQL 请求、连接 WebSocket 或读取 SSE，无需额外驱动。
- **手动运行集合**：按顺序发送请求，用状态码、响应头、JSON 或耗时做断言。可把 JSON 中的值提取为本次运行的变量供后续请求使用；断言失败或请求出错即停止。

## 向量数据库工作台（预览）

在侧栏选择「新建连接 → 向量数据库」，可连接 Milvus、Qdrant（1.10+）、Weaviate、pgvector 或 Elasticsearch。打开已保存的配置不会发送请求；在工作台点击「打开连接」后，可浏览集合和向量字段、按条件查询或进行相似度检索。不需要额外客户端驱动。

## 0.5.x 预览：Redis、MQTT 与 Kafka

- **Redis**：以 TCP 或 TLS 连接独立实例（支持 ACL），连上后再选库。查看各库键数、服务器版本、内存和连接统计，浏览或编辑键和值，也可在当前库运行单条数据命令。
- **MQTT**：通过 TCP、TLS、WS 或 WSS 使用 MQTT 3.1、3.1.1 或 5.0。订阅主题和 QoS 保存在本地，下次手动连接时恢复；发布支持 QoS 和 Retain，消息记录仅保留在当前标签。
- **Kafka**：支持 SSL / mTLS、SASL PLAIN、SCRAM-SHA-256 和 SCRAM-SHA-512。浏览 Broker、主题、分区、配置和消费组；按分区、日期时间或偏移量开始接收，可暂停、续读、按键和值筛选，并自动格式化 JSON；不加入消费组也不提交偏移量。支持单条发布、创建或删除主题，以及查看消费组成员和 Lag。
- Redis / MQTT 无需额外驱动；Kafka 与数据库的驱动均**按需下载**，不捆绑 Broker。功能范围、认证组合和验证方法见[服务工作台说明](docs/service-workbench-0.5.md)。

## 几个常用操作

- **整理连接**：把 SSH、数据库、RDP、Redis、MQTT 和 Kafka 放入多级分组，给连接和分组选择图标。悬停可预览主机和端口，也可用快速搜索找到已保存的连接。
- **看完整的数据库值**：拖动表头调整各列宽度，横向滚动查看更多列。双击单元格后在格内滚动长文本；`Enter` 保存、`Shift+Enter` 换行、`Esc` 取消。只有能安全定位和核对原行时才会写回数据库；SQLite 文件以只读模式打开。
- **在 Mac 和 Windows 之间移动内容**：在远程会话中使用剪贴板操作或工具栏菜单传递文字和文件。Windows 端需允许剪贴板重定向。
- **迁移已有连接**：通过「配置导入与迁移」预览并导入 OpenSSH 配置或 Navicat NCX。导入不会连接服务器，也不会覆盖现有连接。选择保存的密码在本机加密，复制密码需要主动操作。

## 快速开始

1. 在 **Apple Silicon Mac（macOS 14 或更新版本）** 上打开 FastShell。若使用 `.dmg`，将 `FastShell.app` 拖入「应用程序」。
2. 按 `⌘T` 打开本地终端，或用连接侧栏的 `+` 新建连接。打开 Redis、MQTT 或 Kafka 配置时只显示标签，点击标签内的「连接」才上线；「断开」不关闭标签。SSH / RDP 可双击打开。
3. 在侧栏筛选菜单打开「驱动管理」，按「数据库」「消息服务」「共享运行时」查看并按需安装组件；也可以从 Kafka 标签直接进入「消息服务」。Redis 和 MQTT 无需安装。连接 RDP 前，请确认 Windows 已启用远程桌面与网络级别身份验证（NLA）。

<details>
<summary>从源码构建</summary>

准备 Xcode 26.2+、Rust 1.100.0 工具链和 ARM64 JDK 21，在项目根目录运行：

```bash
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release
```

构建结果位于 `build/macos-ssh/Build/Products/Release/FastShell.app`。本地构建未经过 Apple 公证。

</details>

## 反馈与联系

欢迎在 [GitHub Issues](https://github.com/LYX9527/fast-shell/issues) 提交建议或问题，也可邮件联系 [fp4u5h7k@gmail.com](mailto:fp4u5h7k@gmail.com)。反馈时请附上 FastShell 版本和复现步骤，并移除服务器地址、账号、密码等敏感信息。
