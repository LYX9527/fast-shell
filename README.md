<p align="center">
  <img src="docs/assets/fastshell-hero-zh.svg" alt="FastShell v1.1.1 (Build 111) — 跨平台全栈终端、数据库、云原生与 AI MCP 原生联调工作台" width="100%">
</p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><img src="https://img.shields.io/badge/Release-v1.1.1_(Build_111)-9f7aea?style=flat-square" alt="Release v1.1.1 (Build 111)"></a>
  <img src="https://img.shields.io/badge/macOS_14+-Apple_Silicon_%7C_Intel-1f2937?style=flat-square&logo=apple" alt="macOS Apple Silicon & Intel">
  <img src="https://img.shields.io/badge/Windows_10%2F11-x64_%7C_ARM64-0f4c81?style=flat-square&logo=windows" alt="Windows x64 & ARM64">
  <img src="https://img.shields.io/badge/Core-Rust_1.100_%2B_Swift_6_%2B_Tauri_v2_%2B_Go_1.26-2d3748?style=flat-square" alt="Tech Stack">
  <img src="https://img.shields.io/badge/Plugins-Zero_JVM_%C2%B7_4_.fsplugin-0d9488?style=flat-square" alt="Zero JVM 4 Plugins">
  <img src="https://img.shields.io/badge/AI_Gateway-MCP_Server_%2B_fs_CLI-4f46e5?style=flat-square" alt="MCP Server & fs CLI">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38a169?style=flat-square" alt="MIT License"></a>
</p>

<p align="center"><strong>一个不止于 Shell 的跨平台全栈同窗联调工作台与零信任 AI 基础设施网关</strong></p>

<p align="center">
  <a href="https://github.com/LYX9527/fast-shell/releases/latest"><strong>下载 v1.1.1 安装包</strong></a>
  · <a href="#四端安装包与原生插件">四端下载矩阵</a>
  · <a href="#v111-核心升级亮点">v1.1.1 亮点</a>
  · <a href="#全栈工作台能力矩阵">全栈工作台</a>
  · <a href="#技术架构与零信任安全">架构与安全</a>
  · <a href="#快速开始与校验">快速开始</a>
  · <a href="#从源码构建">源码构建</a>
  · <a href="README_US.md"><strong>English</strong></a>
</p>

---

排查线上问题最耗神的，往往不是故障本身，而是在 **终端、数据库客户端、K8s / Docker 工具、S3 对象浏览器、Kafka / Redis 客户端、Postman / gRPC 工具与远程桌面** 之间频繁切窗口核对同一个 `Trace ID` 或订单号——或者为了把线上上下文交给 AI 排障而手工复制粘贴、担心泄露明文密钥。

**FastShell** 将研发与 SRE 高频使用的全栈基础设施工作台凝聚进同一个纯原生桌面窗口（macOS 主安装包仅 **~25 MB**，100% 零 JVM）：左侧连着三跳 SSH 跳板机或 K8s Pod 跑实时日志，右侧分屏原位编辑 PostgreSQL / MySQL / 达梦 DM8 / MongoDB 数据或用 **DuckDB 跨源 `JOIN`** 本地 Excel、S3 Parquet 与接口响应，并通过内置 **FastShell MCP Server 与 `fs` CLI 零信任网关** 让 Claude Code、Cursor 与 Antigravity 安全复用已认证隧道进行只读诊断。

> **FastShell v1.1.1（Build 111）正式版已发布！**
> 新增 **双平台应用内软件一键校验自升级（`设置 -> 软件更新`）**（官方 GitHub HTTPS `SHA256SUMS` 与可选 Ed25519 签名校验、实时进度、macOS `RENAME_SWAP` 原子替换重启与 Windows NSIS 校验升级）以及 **四大 `.fsplugin` 原生插件版本发现、SemVer 优先级与一键原位热更新（`插件管理` 单插件更新与「一键更新全部」）**；同时全面集结 `v1.1.x` 核心能力：**FastShell MCP Server & `fs` CLI 零信任基础设施网关**、按需加载 **`duckdb.fsplugin` 跨源即席 SQL 联邦分析引擎**、**数据库表结构与结果网格零弹窗全原位编辑**及独立 **`mongo.fsplugin` / `sql.fsplugin` / `kafka.fsplugin`** 引擎。详见 **[v1.1.1（Build 111）中英文发布公告](docs/release-notes/1.1.1-build111.md)**。

<p align="center">
  <img src="docs/assets/fastshell-workbench-zh.svg" alt="FastShell v1.1.1 全栈同窗联调工作台与零信任 MCP 网关" width="100%">
</p>

---

## 四端安装包与原生插件

前往 **[GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest)** 下载对应操作系统与芯片架构的安装包（已安装用户亦可直接在应用内「设置 → 软件更新」与「插件管理」一键校验升级）。全系数据库、消息队列与联邦分析引擎均为 **100% 纯原生机器码（无需安装 JDK / JVM 或寻找第三方 JDBC JAR）**：

| 操作系统与芯片架构 | 主程序安装包 | 四大按需原生插件包（`.fsplugin` 在线一键安装/热更新或离线导入） |
| :--- | :--- | :--- |
| **macOS · Apple Silicon**<br>M1 / M2 / M3 / M4（macOS 14+） | `FastShell-1.1.1-build111-macos-arm64.dmg`<br>`FastShell-1.1.1-build111-macos-arm64.zip`<br>*（~25 MB 超轻量主包，内置 `Contents/Helpers/fs` 与 `mosh-client`）* | `FastShell-Plugin-sql-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-macos-arm64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-macos-arm64.tar.gz` |
| **macOS · Intel**<br>`x86_64`（macOS 14+） | `FastShell-1.1.1-build111-macos-x86_64.dmg`<br>`FastShell-1.1.1-build111-macos-x86_64.zip`<br>*（~25 MB 超轻量主包，内置 `Contents/Helpers/fs` 与 `mosh-client`）* | `FastShell-Plugin-sql-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-macos-x86_64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-macos-x86_64.tar.gz` |
| **Windows · x64**<br>`x86_64`（Win 10 1809+ / Win 11） | `FastShell_1.1.1_x64-setup.exe`（NSIS）<br>`FastShell_1.1.1_x64_en-US.msi`（MSI）<br>*（已预置 `sql` / `kafka` / `mongo`、`fastshell_rdp.dll` 与 `Plugins/fs.exe`）* | *`duckdb` 按需安装；提供全套独立离线归档包：*<br>`FastShell-Plugin-sql-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-windows-amd64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-windows-amd64.tar.gz` |
| **Windows · ARM64**<br>Snapdragon / ARM64（Win 11） | `FastShell_1.1.1_arm64-setup.exe`（NSIS）<br>*（已预置 `sql` / `kafka` / `mongo`、`fastshell_rdp.dll` 与 `Plugins/fs.exe`）* | *`duckdb` 按需安装；提供全套独立离线归档包：*<br>`FastShell-Plugin-sql-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-kafka-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-mongo-1.1.1-windows-arm64.tar.gz`<br>`FastShell-Plugin-duckdb-1.1.1-windows-arm64.tar.gz` |

- **主包内置免下载即开引擎：** 本地终端、SSH / Zmodem / SFTP、本机与远端 Docker、Kubernetes（`K8s`）工作台与 `k8s://` 隧道、S3 / OSS / MinIO / R2 对象存储、RDP / VNC / Telnet / 串口 / Mosh、`SQLite`、`ClickHouse`、`Redis / Valkey`（单机与 Cluster）、`MQTT 3.1.1 / 5.0`、五大向量数据库（`Milvus` / `Qdrant` / `Weaviate` / `pgvector` / `Elasticsearch`）、`HTTP / GraphQL / SSE / WebSocket / gRPC` API 工作台、`LiveLogStream`、`NetDiag` 双视角网络/X.509 诊断以及 `fs` CLI / MCP 网关。
- **四大进程隔离 `.fsplugin` 原生插件（支持版本自动发现、SemVer 优先级与在线一键热更新，主程序维持 ~25 MB 超轻量）：**
  - `sql.fsplugin`（Go `CGO_ENABLED=0`，Protocol v4）：单二进制直连 **PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、达梦 DM8（强化 TLS 握手防降级）、人大金仓 KingbaseES** 七大关系型数据库。
  - `kafka.fsplugin`（Go `CGO_ENABLED=0`，Protocol v1）：提供 **Apache Kafka** 集群 Broker、主题分区、Consumer Group Lag 诊断、零提交位点/时间戳消费预览及安全死信编辑重放。
  - `mongo.fsplugin`（Go `CGO_ENABLED=0`，Protocol v1）：原生支持 **MongoDB** `mongodb+srv://` DNS SRV/TXT 集群发现、BSON 文档增删改查、聚合管道（Aggregation Pipeline）、索引管理与 `getMore` 游标无损分页。
  - `duckdb.fsplugin`（Rust + DuckDB 1.2 独立守护进程，Protocol v1）：提供 Excel（`.xlsx/.xls/.xlsb/.ods`）、ZSTD/LZ4/DataPageV2 Parquet、CSV/JSON 与多数据源跨源联邦 SQL `JOIN` 分析，关闭会话后子进程自动退出并 100% 归还内存。

---

## v1.1.1 核心升级亮点

### 1. 双端应用内一键校验自升级与四大 `.fsplugin` 原位热更新

- **软件一键校验自升级（`设置 -> 软件更新`）：** 双平台支持官方 GitHub HTTPS `SHA256SUMS` 哈希清单与可选编译期 Ed25519 签名清单校验，提供实时确定性下载进度（`X.X MB / Y.Y MB (Z%)`）及已校验安装包另存功能；macOS 支持任意可写目录下的 `RENAME_SWAP` 原子替换与脱离会话自动重启（`安装并重启`），Windows 支持校验后一键拉起 NSIS 安装程序并平滑退出宿主。
- **四大插件 SemVer 发现与一键热更新（`插件管理`）：** 自动探测远端 `sql.fsplugin`、`mongo.fsplugin`、`duckdb.fsplugin` 与 `kafka.fsplugin` 最新版本并展示实时状态徽标（`v1.1.1 · 插件已加载` / `vX.Y.Z → v1.1.1 可更新`）；支持单插件原位升级与「一键更新全部」，升级前自动优雅停止空闲守护进程释放文件锁，并在用户目录与内置目录间严格按 SemVer 择优加载。

### 2. FastShell MCP Server & `fs` CLI 零信任基础设施网关

FastShell 内置标准 **Model Context Protocol（MCP JSON-RPC 2.0 over `stdio`）** 服务端与 **14 个 `fs` 命令行子命令**（macOS 位于 `/Applications/FastShell.app/Contents/Helpers/fs`，Windows 位于安装目录 `Plugins/fs.exe`）：

- **零明文凭据暴露的回环桥接：** `fs` 通过 `0600` 仅属主可读的本地 Bearer 令牌通道（`mcp-bridge.json`）连接运行中的 FastShell 桌面宿主，直接复用已认证的三跳 SSH 跳板隧道、`k8s://` 端口转发与系统凭据保险库——**Claude Code、Cursor 与 Antigravity 全程零接触任何明文密码、数据库口令或 SSH 私钥**（宿主未启动时亦支持离线独立诊断模式）。
- **四重零信任护栏：**
  1. **`O(N)` 零回溯输出密钥脱敏器：** 流式擦除响应与日志中的 PEM 私钥、JWT、Bearer Token、带凭据连接 URI 与各类云厂商 API Key，杜绝正则回溯卡死。
  2. **可写 CTE 生产只读锁：** 对 `PROD` 环境强制拦截写操作与 DDL，并深度解析语法阻止可写公用表表达式（`WITH ... AS (DELETE / UPDATE / INSERT / MERGE ...)`）绕过只读策略。
  3. **9 大能力域细粒度开关：** 可在设置页独立启停 `connections`、`sql`、`filesql`、`redis`、`k8s`、`s3`、`ssh`、`api`、`netdiag` 九大工具域。
  4. **实时 JSONL 审计账本：** 每一次外部 AI 或 CLI 调用均实时落盘至 `0600` 权限的 `mcp-audit.jsonl`，耗时、目标环境与拦截原因一目了然。

```bash
# 一键生成 Claude Code / Cursor / Antigravity 的 MCP Server 接入配置（亦可直接启动 fs mcp serve）
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client claude
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client cursor
/Applications/FastShell.app/Contents/Helpers/fs mcp config --client antigravity

# 14 个 fs CLI 能力入口覆盖连接检索、只读 SQL、跨文件分析、K8s / Redis / S3 / SSH / API / 网络诊断与审计
fs status
fs connections list --env prod
fs sql query --profile orders_pg16 --sql "SELECT id, status, amount FROM orders LIMIT 20"
fs sql schema --profile orders_pg16 --table orders
fs filesql query --file ./settlement.xlsx --file ./refunds.parquet --sql "SELECT s.id, r.reason FROM f1 s JOIN f2 r USING(id)"
fs k8s inspect --profile prod_eks -n payment --resource pods
fs redis inspect --profile redis_cluster --pattern "session:*"
fs s3 ls --profile oss_datalake --bucket prod-lake --prefix "2026/12/"
fs ssh exec --profile prod-gw-01 -- uptime
fs api run --request "Verify Order Settlement"
fs netdiag --host api.example.com --port 443 --tls
fs redact --file ./incident-raw.log
fs audit --limit 50
```

### 3. 按需加载 `duckdb.fsplugin` 跨源即席 SQL 联邦分析引擎

无需搭建重型 ETL 管道，即可在同一分析标签页内用标准 DuckDB 1.2 SQL 打通异构数据源：

- **全格式原生直读：** 原生读写 Excel 多工作表（`.xlsx` / `.xls` / `.xlsb` / `.ods`）、ZSTD / LZ4 / DataPageV2 Parquet、CSV / TSV 与 JSON / NDJSON，全程零行数静默截断。
- **一键跨源挂载与联邦 `JOIN`：** SFTP 远端文件、S3 / OSS 对象、API 工作台响应 JSON 以及 SQL / ClickHouse / MongoDB 查询结果集均可一键挂载为联邦内存表，在同一会话内执行跨源关联聚合；分析标签关闭后 `fastshell-plugin-duckdb` 守护进程自动回收内存。

```sql
-- 在同一联邦分析会话内直接关联 PostgreSQL 查询结果、S3 Parquet 分区与 SFTP 下载的财务对账 Excel
SELECT
    pg.order_id,
    pg.merchant_id,
    s3.gateway_latency_ms,
    xlsx.settlement_batch
FROM pg_orders_result AS pg
JOIN s3_payment_events_parquet AS s3 ON pg.order_id = s3.order_id
LEFT JOIN sftp_finance_reconcile_xlsx AS xlsx ON pg.order_id = xlsx.order_id
WHERE s3.gateway_latency_ms > 300
ORDER BY s3.gateway_latency_ms DESC;
```

### 4. 数据库全表格零弹窗原位编辑、多行变更暂存与原生 `mongo.fsplugin`

- **表结构与数据网格全原位工作流：** 彻底告别表单弹窗打断——**可视化表结构设计器**（新建表、字段名、数据类型、主键/自增属性、可空、默认值、注释、索引）与 **数据浏览 / SQL 结果网格** 全部升级为零跳动原位编辑；支持表内直接插入草稿行、`Tab` / `Shift+Tab` 键盘流切换、框选批量改值、多行 TSV 粘贴、**多行 DDL / DML 变更暂存栏（带生成 SQL 预览）** 及 `Cmd+S`（Windows `Ctrl+S`）原子事务提交。
- **手动事务同连接一致性与超宽表渲染：** SQL 编辑器手动开启事务（`BEGIN`）与网格原位编辑共享同一底层会话连接，彻底消除双连接事务脑裂；支持最高 **2,048 列** 超宽表流畅虚拟化滚动。
- **独立 `mongo.fsplugin`：** 原生支持 `mongodb+srv://` DNS SRV / TXT 自动拓扑解析、集合文档 BSON CRUD、多阶段聚合管道调试、索引维护与 `getMore` 游标无损翻页。

---

## 全栈工作台能力矩阵

| 工作台领域 | 核心协议与工程能力 |
| :--- | :--- |
| **SSH / SFTP / Mosh / 本地终端** | 多标签、双栏与 **2×2 四宫格拖拽分屏**、OSC 133 命令块导航、最高 **3 跳 SSH 跳板链路**、`-L / -R / -D` 端口转发。<br>• **零依赖纯 Rust Zmodem（`rz` / `sz`）：** 无需安装外部 `lrzsz` 客户端即可直接在远端终端收发文件。<br>• **企业级密钥与主机认证：** 支持 OpenSSH `@cert-authority` 主机证书校验、Argon2id 加密 `.ppk` v3 私钥、`Ed25519 / ECDSA / RSA-SHA2`、本机 `SSH Agent`（`SSH_AUTH_SOCK`、1Password、Secretive、Windows OpenSSH Pipe）、OTP 键盘交互及后台无头隧道全局 TOFU 指纹/2FA 核验弹窗。<br>• **SFTP v3 与 14 语言远端编辑：** `O(1)` 尾部哈希校验极速断点续传、同主机多标签独立隔离的 `CWD_PROBE` 目录自动跟随、`SHA-256` 乐观锁 + `posix-rename` 原子保存（无损支持 `UTF-8`、`UTF-8 BOM`、`UTF-16LE/BE`、`GB18030`、`Big5`、`Shift_JIS`、`Windows-1252`）；另含内置 Mosh（macOS）、Telnet、串口（`8N1`）、asciicast v2 录制回放与多机审核广播输入。 |
| **Kubernetes（`K8s`）工作台与 `k8s://` 隧道** | 解析 `kubeconfig` 并支持 `user.exec` OIDC 令牌缓存与上下文强校验；可视化浏览 Namespace、Pods、Deployments、Services 与 YAML 清单；实时追踪 **Pod `Events` 事件流**、容器实时日志与 **崩溃前容器日志（`--previous`）**，一键打开容器交互式 PTY `exec` 终端；支持通过 **`k8s://namespace/pod:port`** 将集群私有数据库、Redis 或内部微服务直接隧道桥接至对应工作台标签。 |
| **Docker 与容器运维** | 同时支持 **远端 SSH 主机 Docker（含 Rootless）** 与 **macOS 本机 Unix Socket 容器直连（自动适配 `OrbStack`、`Colima`、`Docker Desktop`）**；支持容器启停重启、Compose 编排操作、CPU / 内存 / 网络实时指标监控、流式日志追踪、本地/远端 PTY `exec` 交互终端以及一键定位 SFTP Compose 目录。 |
| **SQL（九大引擎）、MongoDB、DuckDB 与五大向量库** | • **九大 SQL 引擎：** `PostgreSQL`、`MySQL`、`MariaDB`、`SQLite`、`SQL Server`、`Oracle`、`ClickHouse`、`达梦 DM8`（防明文降级 TLS 升级）、`人大金仓 KingbaseES`；流式秒开分页、全原位表结构/网格编辑、多行 DDL/DML 暂存、库与用户权限管理、实时 Schema 补全。<br>• **文档与联邦分析：** `mongo.fsplugin`（SRV、BSON CRUD、聚合管道、索引）+ `duckdb.fsplugin`（Excel / Parquet / S3 / SFTP / API / 数据库结果跨源联邦 SQL）。<br>• **五大向量数据库：** 内置 `Milvus`、`Qdrant`、`Weaviate`、`pgvector`、`Elasticsearch` 集合 Schema 管理、内存加载与 Top-K 相似度检索。 |
| **S3 / OSS / MinIO / R2 对象存储** | 多区域标准 AWS SigV4 签名适配 Amazon S3、阿里云 OSS、MinIO 与 Cloudflare R2；支持大文件流式 **Multipart 分片上传**、游标无损翻页、预签名下载链接生成、对象内容预览，以及一键将远端 Parquet / CSV / Excel / JSON 对象拉取挂载至 DuckDB 联邦分析工作台。 |
| **HTTP / GraphQL / SSE / WebSocket & gRPC 工作台** | • **HTTP 与大模型流式调试：** 支持 **`POST` SSE 大模型流式 Token 聚合预览与实时 TTFT（首字延迟）指标统计**、URL 查询参数与表格双向实时同步、`GET` 请求携带 JSON 请求体、`GraphQL` 分栏、`OAuth 2.0 + PKCE` 及 **256 MiB 无截断后台异步 64 位无损 JSON 大纲树**（完整保留雪花 ID `int64` 精度）。<br>• **原生 HTTP/2 gRPC 客户端：** 支持 gRPC Server Reflection 反射发现与本地 `.proto` 导入、HTTP/2 发送窗口流控与 Well-Known Types 编解码。<br>• **自动化与联动：** 跨栈断言与环境变量提取、cURL / PowerShell / Postman v2.1 导入，以及响应正文一键挂载 DuckDB SQL 分析。 |
| **Redis / Valkey 集群、Kafka 与 MQTT** | • **Redis / Valkey：** 支持单机与 **Cluster 集群拓扑自动路由**（含 TLS、SSH 跳板与 `k8s://` 隧道），渐进式 Key 扫描、`String / Hash / List / Set / ZSet` 可视化编辑、TTL 管理与交互控制台。<br>• **Apache Kafka：** Broker / 分区 / Consumer Group Lag 诊断、按时间戳或精确 Offset 零提交预览消息（绝不污染线上消费位点）、死信消息安全编辑重放。<br>• **MQTT 3.1.1 / 5.0：** 覆盖 `TCP / TLS / WS / WSS`，支持 QoS 0–2 订阅发布、Retained 保留消息与 Last Will 遗嘱配置。 |
| **嵌入式 RDP 与 VNC 远程桌面** | • **IronRDP 远程桌面：** 支持 NLA 认证及非 NLA 服务端（`xrdp` / Pure TLS）自动握手回退、`4096×4096` 动态分辨率重激活、`CLIPRDR` 剪贴板同步，并深度适配 **中日韩输入法（CJK IME）合成输入**。<br>• **VNC 远程桌面：** 支持 RFB 3.7 / 3.8 与高效 **ZRLE** 帧编码，默认启用 TLS 1.2+ VeNCrypt 加密校验。 |
| **LiveLogStream、零信任事故报告与双视角 NetDiag** | • **LiveLogStream & 事故时间线：** 多源结构化日志实时聚合流与过滤高亮；排障关键节点可一键钉入事故看板（Incident Pinboard），经 `O(N)` 密钥自动脱敏后导出零信任复盘报告。<br>• **双视角 NetDiag & X.509 检查器：** 同屏并排对比 **本机视角 vs SSH 跳板机视角** 的 DNS 解析、TCP 连通延迟、TLS 握手协商与完整 X.509 证书链有效期。<br>• **同窗右键联动 & 无缝迁移：** 选中任意单号右键一键跳转打开的 SQL 表筛选或定位 Redis Key；支持 OpenSSH `~/.ssh/config`、**Navicat `.ncx`（含保存密码解密）**、Xshell、FinalShell、Termius、SecureCRT、DBeaver 与 ARDM 连接导入。 |
| **多供应商 AI 排障与数据库助手** | 终端 AI 排障抽屉（带命令安全分级审查与本地执行审计）与 `610px` AI 数据库 SQL 助手原生支持 **DeepSeek、Kimi（Moonshot）、智谱 GLM、Anthropic Claude、OpenAI、Google Gemini、本地 Ollama 及自定义 OpenAI 兼容端点**。 |

---

## 技术架构与零信任安全

<p align="center">
  <img src="docs/assets/fastshell-architecture-zh.svg" alt="FastShell v1.1.1 跨平台纯原生与零信任 MCP 技术架构图" width="100%">
</p>

FastShell 坚持 **「双平台原生宿主 + 共享 Rust 1.100 协议与零信任网关内核 + 进程隔离按需 `.fsplugin` 守护进程」** 的分层架构，彻底告别 Electron 内存膨胀与 JVM 冷启动开销：

```mermaid
flowchart TB
    subgraph Agents["外部 AI 编程助手与自动化脚本"]
        AI["Claude Code / Cursor / Antigravity / 终端 Shell"]
    end

    subgraph Gateway["零信任基础设施网关 (core/crates/mcp · fs / fs.exe)"]
        CLI["MCP stdio JSON-RPC 2.0 (fs mcp serve) + 14 个 fs CLI 子命令"]
        Guard["9 大能力域开关 · PROD 可写 CTE 只读锁 · O(N) 零回溯脱敏 · mcp-audit.jsonl"]
        CLI --> Guard
    end

    subgraph Hosts["双端纯原生桌面宿主 (~25 MB macOS 主包)"]
        Mac["macOS 14+ 宿主 (Swift 6 + SwiftUI/AppKit + SwiftTerm + WorkbenchKit)"]
        Win["Windows 10/11 宿主 (Tauri v2 Rust + React 18 / TypeScript + WebView2)"]
    end

    subgraph Core["共享 Rust 1.100 核心层 (core/crates/{engine, rdp, ffi, filesql-client})"]
        Trans["russh 0.65 三跳 SSH · 纯 Rust Zmodem · SFTP O(1) 续传 · K8s / Unix Socket Docker"]
        Desk["IronRDP (NLA + Pure-TLS 回退 + CJK IME) · VNC ZRLE · 双视角 NetDiag / X.509"]
        Vault["macOS Keychain · Windows 单主密钥 + AES-256-GCM (AAD) 加密凭据保险库"]
    end

    subgraph Plugins["四大进程隔离按需原生插件 (.fsplugin · lstat + SHA-256 + 签名校验)"]
        P1["sql.fsplugin (Go CGO=0, Proto v4): PG / MySQL / MariaDB / MSSQL / Oracle / 达梦 DM8 / 金仓"]
        P2["mongo.fsplugin (Go CGO=0, Proto v1): mongodb+srv · BSON CRUD · 聚合管道 · getMore"]
        P3["kafka.fsplugin (Go CGO=0, Proto v1): Broker / Lag 诊断 · 零提交消费预览 · 死信重放"]
        P4["duckdb.fsplugin (Rust + DuckDB 1.2, crates/filesql): Excel / Parquet / S3 / API / DB 跨源 JOIN"]
    end

    AI <-->|"stdio / CLI"| CLI
    Guard <-->|"0600 本地 Bearer 回环桥接 (零明文密钥暴露)"| Hosts
    Mac --> Core
    Win --> Core
    Hosts <-->|"JSON-RPC 管道 IPC"| Plugins
```

### 安全与隐私保护机制

- **系统级硬件/主密钥加密保险库：** macOS 端将密码、私钥口令、数据库/API 令牌与 AI 密钥加密存储于系统 **Keychain**；Windows 端采用 **单一系统主密钥解锁本地 `AES-256-GCM`（带 AAD 上下文绑定）加密保险库**，并配备防窥剪贴板自动定时清理与 `FSBK1`（Argon2id）全量加密备份归档，任何工作区 JSON 导出绝不包含明文凭据。
- **MCP & `fs` CLI 零信任边界：** 本地回环桥接凭据与审计账本严格以 `0600` 属主权限原子写盘；外部 AI 工具仅能通过受策略管控的结构化动作调用已认证会话，搭配 `O(N)` 零回溯输出脱敏器与 `WITH ... AS (DELETE/UPDATE/INSERT/MERGE ...)` 可写 CTE 语法级拦截，严防生产库误写与敏感信息外泄。
- **传输层与插件/自升级完整性校验：** SSH 严格执行 TOFU 主机指纹变更强交互拦截与 `@cert-authority` 主机证书验签；达梦 DM8 等数据库加固 TLS 握手升级防止明文降级；所有 `.fsplugin` 在加载前均经 `lstat` 元数据指纹缓存、`SHA-256` 摘要与平台代码签名校验；应用内软件自升级与插件在线热更新均强制校验官方 GitHub HTTPS `SHA256SUMS` 清单（及可选编译期嵌入的 Ed25519 签名清单）与平台深层代码封章（详见 [`UPDATE-SIGNING.md`](UPDATE-SIGNING.md)）。

---

## 快速开始与校验

### macOS（Apple Silicon `arm64` & Intel `x86_64`，需 macOS 14.0+）

1. 从 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载对应架构的 `FastShell-1.1.1-build111-macos-{arm64,x86_64}.dmg` 以及 `SHA256SUMS.txt`（已安装旧版可直接前往「设置 → 软件更新」一键校验并原子替换升级）。
2. 终端校验安装包 SHA-256 摘要，确认输出 `OK` 后挂载 DMG 并将 `FastShell.app` 拖入 `/Applications`：

```bash
shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

3. **首次启动 Gatekeeper 提示说明：** 开源构建包采用 Ad-hoc 签名（未配置付费 Apple 公证）。确认上方 `SHA256SUMS.txt` 校验无误后，若首次打开遇到系统拦截，可在「系统设置 → 隐私与安全性」点击「仍要打开」，或执行一次隔离属性清理（可选将内置 `fs` 软链至 `PATH`）：

```bash
xattr -d com.apple.quarantine /Applications/FastShell.app
ln -sf /Applications/FastShell.app/Contents/Helpers/fs /usr/local/bin/fs
```

### Windows（`x64` & `ARM64`，需 Windows 10 1809+ 或 Windows 11）

1. 从 [GitHub Releases](https://github.com/LYX9527/fast-shell/releases/latest) 下载 `FastShell_1.1.1_x64-setup.exe`（或 `FastShell_1.1.1_x64_en-US.msi` / `FastShell_1.1.1_arm64-setup.exe`）及 `SHA256SUMS-windows.txt`（已安装用户亦可在「设置 → 软件更新」内一键校验升级）。
2. 在 PowerShell 中核对 SHA-256 哈希后运行安装程序（安装包已预置 `sql.fsplugin`、`kafka.fsplugin`、`mongo.fsplugin`、`fastshell_rdp.dll` 与 `Plugins\fs.exe`，开箱即用；`duckdb.fsplugin` 及四大插件后续更新可在「插件管理」中一键安装或离线导入）：

```powershell
Get-FileHash .\FastShell_1.1.1_x64-setup.exe -Algorithm SHA256
```

---

## 从源码构建

### 环境要求

- **公共工具链：** Rust `1.100.0`（已由 [`rust-toolchain.toml`](rust-toolchain.toml) 锁定）、Go `1.26+`（`CGO_ENABLED=0` 纯静态编译 `sql` / `kafka` / `mongo` 插件，详见 [`plugins/go.mod`](plugins/go.mod)）。
- **macOS 宿主：** macOS 14.0+、完整版 Xcode `26.2+`（兼容 Xcode 26.6）、CMake `3.20+`（首次编译内置 Mosh 客户端时使用，详见 [`MOSH-NOTICES.txt`](MOSH-NOTICES.txt)）。
- **Windows 宿主：** Node.js `22+`、Python `3.12+`、Visual Studio 2022 C++ Build Tools（交叉编译 ARM64 时勾选 `VC.Tools.ARM64`）。

### 1. 构建 macOS 安装包与四大插件（`arm64` & `x86_64`）

```bash
# 安装双架构 Rust 1.100.0 标准库
rustup toolchain install 1.100.0 --profile minimal --target aarch64-apple-darwin --target x86_64-apple-darwin
mkdir -p dist

# 构建并打包 Apple Silicon (arm64) Release 应用与 DMG（自动构建并校验 Contents/Helpers/fs 与 mosh-client）
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release arm64
bash scripts/package-macos.sh build/macos-ssh/Build/Products/Release/FastShell.app dist/FastShell-1.1.1-build111-macos-arm64.dmg

# 交叉编译并打包 Intel (x86_64) Release 应用与 DMG
FASTSHELL_EXPERIMENTAL_SSH=1 bash scripts/build-macos.sh Release x86_64
bash scripts/package-macos.sh build/macos-ssh-x86_64/Build/Products/Release/FastShell.app dist/FastShell-1.1.1-build111-macos-x86_64.dmg

# 构建并打包双架构四大按需原生插件 (sql / kafka / mongo / duckdb)
bash scripts/build-plugins-macos.sh --package-release dist 1.1.1 all
```

### 2. 构建 Windows 安装包与四大插件（`x64` & `ARM64`）

```powershell
# 构建 Windows x64 安装包 (.exe + .msi)、fs.exe 与四大 .fsplugin 归档包 (sql / kafka / mongo / duckdb)
./scripts/build-windows.ps1 -Arch amd64 -Version 1.1.1

# 交叉构建 Windows ARM64 安装包 (.exe)、fs.exe 与四大 .fsplugin 归档包
./scripts/build-windows.ps1 -Arch arm64 -Version 1.1.1
```

### 仓库目录结构

| 目录 / 路径 | 职责说明 |
| :--- | :--- |
| [`app/`](app/) | macOS 纯原生客户端（`Swift 6` + `SwiftUI / AppKit`）与模块化本地包 [`WorkbenchKit`](app/Packages/WorkbenchKit/)（`WorkbenchCore` / `WorkbenchConnectors` / `WorkbenchUI`） |
| [`desktop/`](desktop/) | Windows / 跨平台桌面端（`desktop/src` React 18 + TypeScript 全栈工作台，`desktop/src-tauri` Tauri v2 Rust 宿主与 `AES-256-GCM` 凭据库，`desktop/rdp-cdylib` `fastshell_rdp.dll` 封装） |
| [`core/`](core/) | 跨平台共享 Rust 核心工作区：`core/crates/engine`（SSH / 纯 Rust Zmodem / PTY / ConPTY / SFTP / K8s / Docker）、`core/crates/rdp`（IronRDP 核心）、`core/crates/ffi`（C ABI 静态桥接）、`core/crates/mcp`（MCP `stdio` 服务端、`fs` CLI、回环桥接、零回溯脱敏器与策略审计）、`core/crates/filesql`（独立工作区构建 `duckdb.fsplugin` 守护进程）、`core/crates/filesql-client`（轻量联邦 SQL IPC 客户端） |
| [`plugins/`](plugins/) | 零 CGO 纯原生 Go 数据插件源码：`plugins/cmd/fastshell-plugin-sql`（七合一关系库引擎）、`plugins/cmd/fastshell-plugin-kafka`（Kafka 引擎）、`plugins/cmd/fastshell-plugin-mongo`（MongoDB 原生引擎） |
| [`scripts/`](scripts/) | 四端自动化构建与打包、Mosh 可复现源码校验构建、双端词条同步（`export-web-i18n.py` / `localize-catalog.py`）与 Ed25519 更新签名工具 |
| [`docs/`](docs/) | 矢量架构图示（[`docs/assets/`](docs/assets/)）、双语版本发布公告（[`docs/release-notes/`](docs/release-notes/)）与安全设计文档 |

---

## 国际化、更新签名与反馈

- **多语言词条贡献：** [`app/FastShell/Localizable.xcstrings`](app/FastShell/Localizable.xcstrings) 为双端统一主词库（Windows 端由 `python3 scripts/export-web-i18n.py` 自动导出同步），无需安装 Xcode 即可导出或校验翻译 JSON：
  ```bash
  python3 scripts/localize-catalog.py export --area sftp --language ja > sftp-ja.json
  python3 scripts/localize-catalog.py import sftp-ja.json --apply
  ```
- **发布与问题反馈：** [GitHub Releases](https://github.com/LYX9527/fast-shell/releases) · [版本更新公告归档](docs/release-notes/) · [应用内更新签名规范](UPDATE-SIGNING.md) · [提交 Issue 或功能建议](https://github.com/LYX9527/fast-shell/issues)（提交日志或截图前请使用 `fs redact` 或手动隐去敏感凭据与内网地址）。

## 开源许可证

FastShell 基于 **[MIT License](LICENSE)** 开源发布（`Copyright (c) 2026 LYX9527`），允许自由使用、修改、商用与再分发；第三方开源依赖遵循其各自许可证声明。

友情链接：[LINUXDO 社区](https://linux.do/)
