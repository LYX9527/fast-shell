import React, { createContext, useContext } from "react";
import catalogData from "./catalog.json";
import { phase1Translations } from "./phase1Translations";
import { phase2Translations } from "./phase2Translations";
import { phase3DatabaseOpsTranslations } from "./phase3DatabaseOpsTranslations";
import { phase3WorkbenchesTranslations } from "./phase3WorkbenchesTranslations";
import { phase3WorkbenchTranslations } from "./phase3WorkbenchTranslations";

export type AppLanguage = "zh-Hans" | "en";

interface ExportedXcCatalog {
  sourceLanguage: string;
  en: Record<string, string>;
}
type OverrideMap = Record<string, { "zh-Hans": string; en: string }>;
const xcCatalog = catalogData as unknown as ExportedXcCatalog;

/**
 * Bilingual overrides & cross-platform desktop adaptations backed by the
 * 4,416-key macOS Localizable.xcstrings catalog.
 */
const desktopOverrides: OverrideMap = {
  "wb.thisPc": { "zh-Hans": "此电脑", en: "This PC" },
  "wb.thisMac": { "zh-Hans": "此 Mac", en: "This Mac" },
  "win.minimize": { "zh-Hans": "最小化", en: "Minimize" },
  "win.maximize": { "zh-Hans": "最大化", en: "Maximize" },
  "win.restore": { "zh-Hans": "向下还原", en: "Restore Down" },
  "win.close": { "zh-Hans": "关闭", en: "Close" },
  "wb.welcomeSubWin": {
    "zh-Hans": "打开数据库或 SSH 连接，或在此电脑上启动 Shell。",
    en: "Open a database or SSH connection, or start a shell on this PC.",
  },
  "wb.welcomeSubMac": {
    "zh-Hans": "打开数据库或 SSH 连接，或在此 Mac 上启动 Shell。",
    en: "Open a database or SSH connection, or start a shell on this Mac.",
  },
  "wb.welcomeShortcutsWin": {
    "zh-Hans": "Ctrl+Shift+K  快速连接     Ctrl+Shift+T  本地终端",
    en: "Ctrl+Shift+K  Quick Connect     Ctrl+Shift+T  Local Terminal",
  },
  "wb.welcomeShortcutsMac": {
    "zh-Hans": "⌘⇧K  快速连接     ⌘T  本地终端",
    en: "⌘⇧K  Quick Connect     ⌘T  Local Terminal",
  },
  "wb.saveLocalNoteWin": {
    "zh-Hans": "连接配置和加密凭据仅保存在本机。保存时不会连接服务器。",
    en: "Profiles and encrypted credentials stay on this device. Saving does not connect.",
  },
  "wb.saveDbNoteWin": {
    "zh-Hans": "保存仅更新本机上的配置，不会立即连接数据库。",
    en: "Saving only updates local configuration without connecting immediately.",
  },
  "wb.saveApiNoteWin": {
    "zh-Hans": "请求保存在本机。直接填写的值以明文保存，认证凭据保存在系统凭据库。",
    en: "Requests are saved on this device. Auth secrets are stored in the OS credential vault.",
  },
  "wb.subtitle": { "zh-Hans": "连接工作台", en: "Connection Workbench" },
  "wb.connections": { "zh-Hans": "连接", en: "Connections" },
  "wb.newConnection": { "zh-Hans": "新建连接", en: "New Connection" },
  "wb.editConnection": { "zh-Hans": "编辑连接", en: "Edit Connection" },
  "wb.newGroup": { "zh-Hans": "新建分组", en: "New Group" },
  "wb.newSubGroup": { "zh-Hans": "新建子分组", en: "New Subgroup" },
  "wb.editGroup": { "zh-Hans": "编辑分组", en: "Edit Group" },
  "wb.deleteGroup": { "zh-Hans": "删除分组…", en: "Delete Group…" },
  "wb.newConnInGroup": { "zh-Hans": "在此组新建连接", en: "New Connection in Group" },
  "wb.importExport": { "zh-Hans": "配置导入与导出", en: "Import & Export Configurations" },
  "wb.filterConnections": { "zh-Hans": "筛选连接", en: "Filter Connections" },
  "wb.allConnections": { "zh-Hans": "全部连接", en: "All Connections" },
  "wb.newApiRequest": { "zh-Hans": "新建 API 请求", en: "New API Request" },
  "wb.quickConnect": { "zh-Hans": "连接…", en: "Connect…" },
  "wb.quickConnectFull": { "zh-Hans": "快速连接", en: "Quick Connect" },
  "wb.terminalTools": { "zh-Hans": "终端工具", en: "Terminal Tools" },
  "wb.transferCenter": { "zh-Hans": "传输中心", en: "Transfer Center" },
  "wb.workspaces": { "zh-Hans": "工作区", en: "Workspaces" },
  "wb.splitHorizontal": { "zh-Hans": "左右分屏", en: "Split Left & Right" },
  "wb.splitVertical": { "zh-Hans": "上下分屏", en: "Split Top & Bottom" },
  "wb.splitGrid": { "zh-Hans": "网格分屏", en: "2×2 Grid Split" },
  "wb.toggleSidebar": { "zh-Hans": "显示或隐藏连接列表", en: "Toggle Connection Sidebar" },
  "wb.toggleInspector": { "zh-Hans": "显示或隐藏右栏", en: "Toggle Inspector" },
  "wb.inspectorTools": { "zh-Hans": "连接工具", en: "Connection Tools" },
  "wb.inspectorSftp": { "zh-Hans": "SFTP 文件区", en: "SFTP Files Pane" },
  "wb.resetLayout": { "zh-Hans": "恢复默认布局", en: "Reset Default Layout" },
  "wb.preferences": { "zh-Hans": "偏好设置", en: "Preferences" },
  "wb.pluginManager": { "zh-Hans": "插件管理", en: "Plugin Manager" },
  "wb.localTerminal": { "zh-Hans": "本地终端", en: "Local Terminal" },
  "wb.newLocalTerminal": { "zh-Hans": "新建本地终端", en: "New Local Terminal" },
  "wb.savedConnectionsCount": { "zh-Hans": "%lld 个已保存连接", en: "%lld saved connections" },
  "wb.collapseTop": { "zh-Hans": "顶层", en: "Top" },
  "wb.ungrouped": { "zh-Hans": "未分组", en: "Ungrouped" },
  "wb.pane.left": { "zh-Hans": "左栏", en: "Left Pane" },
  "wb.pane.right": { "zh-Hans": "右栏", en: "Right Pane" },
  "wb.pane.top": { "zh-Hans": "上栏", en: "Top Pane" },
  "wb.pane.bottom": { "zh-Hans": "下栏", en: "Bottom Pane" },
  "wb.pane.topLeft": { "zh-Hans": "左上", en: "Top Left" },
  "wb.pane.topRight": { "zh-Hans": "右上", en: "Top Right" },
  "wb.pane.bottomLeft": { "zh-Hans": "左下", en: "Bottom Left" },
  "wb.pane.bottomRight": { "zh-Hans": "右下", en: "Bottom Right" },
  "wb.paneEmptyTitle": { "zh-Hans": "%@还没有会话", en: "No session in %@" },
  "wb.paneEmptyHint": {
    "zh-Hans": "把标签移到这里，或打开新会话。",
    en: "Move a tab here or open a new session.",
  },
  "wb.moveToPane": { "zh-Hans": "移到%@", en: "Move to %@" },
  "wb.reopenRecent": { "zh-Hans": "重新打开：%@", en: "Reopen: %@" },
  "wb.plugin.ready": { "zh-Hans": "插件已加载", en: "Plugin loaded" },
  "wb.plugin.notInstalled": { "zh-Hans": "未安装", en: "Not installed" },
  "wb.plugin.builtin": { "zh-Hans": "内置", en: "Built-in" },
  "wb.plugin.downloadInstall": { "zh-Hans": "下载并安装", en: "Download & Install" },
  "wb.plugin.installing": { "zh-Hans": "正在处理 %@…", en: "Processing %@…" },
  "wb.plugin.importOffline": { "zh-Hans": "导入离线包…", en: "Import Package…" },
  "wb.plugin.uninstall": { "zh-Hans": "卸载…", en: "Uninstall…" },
  "wb.plugin.recheck": { "zh-Hans": "重新检查", en: "Check Again" },
  "wb.plugin.sqlTitle": { "zh-Hans": "关系型数据库插件", en: "Relational Database Plugin" },
  "wb.plugin.sqlDesc": {
    "zh-Hans": "一次安装即可直连 PostgreSQL、MySQL、MariaDB、SQL Server、Oracle、达梦 DM8 与人大金仓 KingbaseES。",
    en: "Connect directly to PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, Dameng DM8, and KingbaseES.",
  },
  "wb.plugin.kafkaTitle": { "zh-Hans": "Kafka 消息插件", en: "Kafka Messaging Plugin" },
  "wb.plugin.kafkaDesc": {
    "zh-Hans": "提供集群节点浏览、主题与分区管理、消费组位点分析及无损消息预览与写入。",
    en: "Browse cluster brokers, manage topics and partitions, inspect consumer lag, and read or produce messages.",
  },
  "wb.plugin.sqliteDesc": {
    "zh-Hans": "支持本地 SQLite 数据库文件浏览、DDL 查看，默认只读保护并可按需切换读写编辑。",
    en: "Browse local SQLite files and DDL with default read-only protection and instant read-write unlock.",
  },
  "wb.plugin.clickhouseDesc": {
    "zh-Hans": "通过 HTTP(S) 接口连接 ClickHouse，支持表浏览、SQL 查询、自定义 CA 与 DDL 查看。",
    en: "Connect to ClickHouse over HTTP(S) with table browsing, SQL queries, custom CA, and DDL inspection.",
  },
  "wb.plugin.redisDesc": {
    "zh-Hans": "支持键值扫描、常见数据类型查看与编辑、TTL 管理及命令控制台。",
    en: "Scan keys, inspect and edit Redis data types, manage TTL, and run console commands.",
  },
  "wb.plugin.mqttDesc": {
    "zh-Hans": "支持 MQTT 3.1 / 3.1.1 / 5.0 消息订阅、发布与会话筛选。",
    en: "Subscribe, publish, and filter messages across MQTT brokers.",
  },
  "wb.plugin.duckdbTitle": {
    "zh-Hans": "DuckDB 跨源联邦 SQL 插件",
    en: "DuckDB Federated SQL Plugin",
  },
  "wb.plugin.duckdbDesc": {
    "zh-Hans": "为 FileSQL 分析台提供 DuckDB 引擎：直接查询 Parquet / CSV / JSON / Excel，并与 S3 / API / 数据库结果跨源 JOIN。",
    en: "Powers the FileSQL workbench with DuckDB: query Parquet / CSV / JSON / Excel directly and JOIN across S3, API, and database results.",
  },
  "wb.plugin.duckdbRemoveConfirm": {
    "zh-Hans": "卸载 DuckDB 插件后，FileSQL 分析台将无法执行查询，已挂载的数据文件不会被删除，之后可随时重新安装。",
    en: "After uninstalling the DuckDB plugin, the FileSQL workbench cannot run queries. Your data files are untouched, and you can reinstall anytime.",
  },
  "filesql.pluginMissingTitle": {
    "zh-Hans": "需要安装 DuckDB 插件",
    en: "DuckDB plugin required",
  },
  "filesql.pluginMissingDesc": {
    "zh-Hans": "FileSQL 分析台的 Parquet / CSV / JSON / Excel 查询及 S3 / API / 数据库跨源 JOIN 由按需安装的 DuckDB 插件提供。安装或导入离线包后即可直接使用，无需重启。",
    en: "Parquet / CSV / JSON / Excel queries and cross-source JOINs over S3, API, and databases are provided by the on-demand DuckDB plugin. Install it or import the offline package — no restart required.",
  },
  "filesql.pluginInvalidDesc": {
    "zh-Hans": "已检测到 DuckDB 插件，但校验失败（版本不兼容或文件损坏）。请在插件中心重新安装或导入新的离线包。",
    en: "A DuckDB plugin was found but failed verification (incompatible version or corrupted files). Reinstall it or import a new offline package from the Plugin Center.",
  },
  "filesql.openPluginCenterBtn": {
    "zh-Hans": "打开插件中心安装或导入 DuckDB 插件",
    en: "Open Plugin Center to install or import DuckDB",
  },
  "filesql.pluginRecheckBtn": { "zh-Hans": "重新检测", en: "Check Again" },
  "filesql.pluginCrashedHint": {
    "zh-Hans": "DuckDB 插件进程意外退出，已挂载的数据表可能已失效，请重新挂载数据文件后再试。",
    en: "The DuckDB plugin process exited unexpectedly. Mounted tables may be lost — please re-mount your data files and retry.",
  },
  "db.newQuery": { "zh-Hans": "新建查询", en: "New Query" },
  "db.newTable": { "zh-Hans": "新建表", en: "New Table" },
  "db.newTableModalBtn": { "zh-Hans": "新建数据表…", en: "New Table…" },
  "db.newDatabase": { "zh-Hans": "新建数据库", en: "New Database" },
  "db.editDatabase": { "zh-Hans": "编辑数据库…", en: "Edit Database…" },
  "db.dropDatabase": { "zh-Hans": "删除数据库…", en: "Drop Database…" },
  "db.userManagement": { "zh-Hans": "用户管理", en: "Users" },
  "db.disconnect": { "zh-Hans": "断开", en: "Disconnect" },
  "db.readOnlyLocked": { "zh-Hans": "只读保护 · 解锁读写", en: "Read-Only · Unlock Read-Write" },
  "db.readWriteUnlocked": { "zh-Hans": "读写模式 · 切回只读", en: "Read-Write · Switch to Read-Only" },
  "db.tablesFolder": { "zh-Hans": "表", en: "Tables" },
  "db.viewsFolder": { "zh-Hans": "视图", en: "Views" },
  "db.filterAndSort": { "zh-Hans": "筛选与排序", en: "Filter & Sort" },
  "db.refresh": { "zh-Hans": "刷新", en: "Refresh" },
  "db.batchEditCells": { "zh-Hans": "统一编辑 %lld 格…", en: "Edit %lld Cells…" },
  "db.copySelectedTsv": { "zh-Hans": "复制选中内容", en: "Copy Selection" },
  "db.pasteRows": { "zh-Hans": "粘贴多行数据…", en: "Paste Rows…" },
  "db.insertRow": { "zh-Hans": "新增记录", en: "Add Record" },
  "db.deleteRows": { "zh-Hans": "删除所选记录", en: "Delete Selected Records" },
  "db.saveChanges": { "zh-Hans": "保存修改", en: "Apply Changes" },
  "db.discardChanges": { "zh-Hans": "放弃修改", en: "Discard Changes" },
  "db.setDefault": { "zh-Hans": "设为默认值 (Default)", en: "Set to Default" },
  "db.zeroRowsHint": {
    "zh-Hans": "当前表共 0 条记录（点击左下角 + 新增记录）",
    en: "0 records in table (click + below to add a record)",
  },
  "db.zeroRecords": { "zh-Hans": "共 0 条", en: "0 records" },
  "db.confirmDeleteTitle": {
    "zh-Hans": "确定要删除所选 %lld 条记录吗？",
    en: "Delete %lld selected record(s)?",
  },
  "db.confirmDeleteDesc": {
    "zh-Hans": "删除操作将立即在数据库中提交，无法撤销。",
    en: "This will immediately delete the selected record(s) from the database and cannot be undone.",
  },
  "db.connLostOrFailed": {
    "zh-Hans": "连接已断开或连接失败",
    en: "Connection Lost or Failed",
  },
  "db.reconnect": { "zh-Hans": "重新连接", en: "Reconnect" },
  "db.fieldNotNullable": {
    "zh-Hans": "所选字段不允许为 NULL。",
    en: "Selected column(s) do not allow NULL.",
  },
  "db.savedCellsCount": {
    "zh-Hans": "已保存 %lld 个单元格修改。",
    en: "Saved %lld cell change(s).",
  },
  "db.insertedOneRow": {
    "zh-Hans": "已新增 1 条记录。",
    en: "Added 1 record.",
  },
  "db.deletedRowsCount": {
    "zh-Hans": "已删除 %lld 条记录。",
    en: "Deleted %lld record(s).",
  },
  "db.pastedRowsCount": {
    "zh-Hans": "已批量粘贴新增 %lld 行。",
    en: "Pasted %lld new record(s).",
  },
  "db.executedSql": { "zh-Hans": "已执行 SQL", en: "Executed SQL" },
  "db.perPage": { "zh-Hans": "每页", en: "Per page" },
  "db.rowsRange": { "zh-Hans": "第 %lld–%lld 行", en: "Rows %lld–%lld" },
  "db.noRows": { "zh-Hans": "没有可显示的数据。可刷新后重试。", en: "No rows to display. Refresh to retry." },
  "db.objectDetails": { "zh-Hans": "对象详情", en: "Object Details" },
  "db.connectionInfo": { "zh-Hans": "连接信息", en: "Connection Info" },
  "db.columnsTab": { "zh-Hans": "列结构", en: "Columns" },
  "db.ddlTab": { "zh-Hans": "DDL", en: "DDL" },
  "db.selectObjectHint": {
    "zh-Hans": "选择表或视图，查看列结构和 DDL。",
    en: "Select a table or view to inspect columns and DDL.",
  },
  "db.batchEditTitle": { "zh-Hans": "统一编辑选中单元格", en: "Batch Edit Selected Cells" },
  "db.batchEditHint": {
    "zh-Hans": "已选中 %lld 个可编辑单元格，将在同一事务中核对原始快照并统一更新。",
    en: "%lld editable cells selected. Updates run atomically with snapshot verification.",
  },
  "db.setNull": { "zh-Hans": "设为 NULL", en: "Set to NULL" },
  "db.newValue": { "zh-Hans": "统一新值", en: "New Value" },
  "db.previewSql": { "zh-Hans": "预览 SQL", en: "Preview SQL" },
  "db.applyChanges": { "zh-Hans": "执行修改", en: "Apply Changes" },
  "db.pasteTitle": { "zh-Hans": "粘贴多行数据", en: "Paste Multi-Row Data" },
  "db.pastePlaceholder": {
    "zh-Hans": "在此粘贴从其他数据表、Navicat 或 Excel 复制的多行 TSV 内容…",
    en: "Paste multi-row TSV data copied from another table, Navicat, or Excel…",
  },
  "db.pasteHasHeader": { "zh-Hans": "首行为列名表头（自动按列名映射）", en: "First row contains column headers" },
  "db.pasteOmitAutoPk": { "zh-Hans": "自动跳过自增主键列", en: "Skip auto-increment primary key columns" },
  "db.pasteInsertCount": { "zh-Hans": "确认插入 %lld 行", en: "Insert %lld Rows" },
  "db.runSql": { "zh-Hans": "运行 SQL", en: "Run SQL" },
  "db.aiAssistant": { "zh-Hans": "AI 生成 SQL", en: "AI SQL" },
  "db.aiPromptPlaceholder": { "zh-Hans": "用自然语言描述查询需求…", en: "Describe the SQL query you need…" },
  "term.snippets": { "zh-Hans": "命令片段", en: "Snippets" },
  "term.broadcast": { "zh-Hans": "广播输入", en: "Broadcast" },
  "term.recording": { "zh-Hans": "录制与回放", en: "Recording" },
  "term.insertToTerminal": { "zh-Hans": "插入终端", en: "Insert to Terminal" },
  "term.filterInSql": { "zh-Hans": "在当前打开的 SQL 表中筛选此值", en: "Filter Value in Open SQL Table" },
  "term.locateInRedis": { "zh-Hans": "在当前 Redis 连接中定位此 Key", en: "Locate Key in Open Redis Tab" },
  "common.save": { "zh-Hans": "保存", en: "Save" },
  "common.cancel": { "zh-Hans": "取消", en: "Cancel" },
  "common.delete": { "zh-Hans": "删除", en: "Delete" },
  "common.create": { "zh-Hans": "新建", en: "Create" },
  "common.close": { "zh-Hans": "关闭", en: "Close" },
  "common.connect": { "zh-Hans": "连接", en: "Connect" },
  "common.connected": { "zh-Hans": "已连接", en: "Connected" },
  "common.disconnected": { "zh-Hans": "未连接", en: "Disconnected" },
  "common.copy": { "zh-Hans": "复制", en: "Copy" },
  "common.copied": { "zh-Hans": "已复制", en: "Copied" },
  "common.execute": { "zh-Hans": "执行", en: "Execute" },
  "common.back": { "zh-Hans": "返回", en: "Back" },
  "common.edit": { "zh-Hans": "编辑", en: "Edit" },
  "common.done": { "zh-Hans": "完成", en: "Done" },
  "达梦 DM8": { "zh-Hans": "达梦 DM8", en: "DM" },
  "人大金仓 KingbaseES": { "zh-Hans": "人大金仓 KingbaseES", en: "KingbaseES" },
  "AI 模型": { "zh-Hans": "AI 模型", en: "AI Model" },
  "SSH / 数据库 / 消息 / 远程桌面": {
    "zh-Hans": "SSH / 数据库 / 消息 / 远程桌面",
    en: "SSH / Database / Messaging / Remote Desktop",
  },
  "VNC 密码": { "zh-Hans": "VNC 密码", en: "VNC Password" },
  "上传文件": { "zh-Hans": "上传文件", en: "Upload File" },
  "不为空": { "zh-Hans": "不为空", en: "IS NOT NULL" },
  "中继": { "zh-Hans": "中继", en: "Relay" },
  "串口 / 专线": { "zh-Hans": "串口 / 专线", en: "Serial / Dedicated Line" },
  "为空 (NULL)": { "zh-Hans": "为空 (NULL)", en: "IS NULL" },
  "主机 / 类型": { "zh-Hans": "主机 / 类型", en: "Host / Kind" },
  "仅加密（不校验证书）": {
    "zh-Hans": "仅加密（不校验证书）",
    en: "Encrypted Only (Skip Certificate Verification)",
  },
  "从现在开始录制终端输出流，仅在停止时手动导出为本地文件。": {
    "zh-Hans": "从现在开始录制终端输出流，仅在停止时手动导出为本地文件。",
    en: "Records terminal output starting now and exports to a local file only when stopped.",
  },
  "会话已结束": { "zh-Hans": "会话已结束", en: "Session ended" },
  "保存在系统加密凭据库中，不随集合或请求历史明文导出。": {
    "zh-Hans": "保存在系统加密凭据库中，不随集合或请求历史明文导出。",
    en: "Stored in the OS encrypted credential vault and never exported in plaintext.",
  },
  "保存窗口、分栏、标签顺序。不保存终端输出、凭据或运行中的任务。": {
    "zh-Hans": "保存窗口、分栏、标签顺序。不保存终端输出、凭据或运行中的任务。",
    en: "Saves pane layout and tab order. Does not save terminal scrollback, secrets, or running tasks.",
  },
  "修改密码": { "zh-Hans": "修改密码", en: "Change Password" },
  "停止并导出录制…": { "zh-Hans": "停止并导出录制…", en: "Stop & Export Recording…" },
  "允许": { "zh-Hans": "允许", en: "Allow" },
  "分值": { "zh-Hans": "分值", en: "Score" },
  "发布与订阅主题消息": {
    "zh-Hans": "发布与订阅主题消息",
    en: "Publish and subscribe to topic messages",
  },
  "发送消息": { "zh-Hans": "发送消息", en: "Produce Message" },
  "发送消息…": { "zh-Hans": "发送消息…", en: "Produce Message…" },
  "向所选 SSH 会话广播输入命令…": {
    "zh-Hans": "向所选 SSH 会话广播输入命令…",
    en: "Broadcast command to selected SSH sessions…",
  },
  "在左侧选择一个键以查看或编辑内容。": {
    "zh-Hans": "在左侧选择一个键以查看或编辑内容。",
    en: "Select a key on the left to inspect or edit its value.",
  },
  "在浏览器网络面板复制为 cURL，或粘贴 Postman Collection v2.1 JSON。导入不会执行命令或发送请求。": {
    "zh-Hans":
      "在浏览器网络面板复制为 cURL，或粘贴 Postman Collection v2.1 JSON。导入不会执行命令或发送请求。",
    en: "Copy as cURL from browser DevTools, or paste a Postman Collection v2.1 JSON. Importing does not run commands or send requests.",
  },
  "多部分表单": { "zh-Hans": "多部分表单", en: "Multipart Form" },
  "堡垒机": { "zh-Hans": "堡垒机", en: "Bastion" },
  "字段 / 序号": { "zh-Hans": "字段 / 序号", en: "Field / Index" },
  "字段定义": { "zh-Hans": "字段定义", en: "Columns" },
  "存储": { "zh-Hans": "存储", en: "Storage" },
  "安全节点": { "zh-Hans": "安全节点", en: "Security Node" },
  "密钥主机": { "zh-Hans": "密钥主机", en: "Key Host" },
  "已保存凭据": { "zh-Hans": "已保存凭据", en: "Credential saved" },
  "已保存响应文件": { "zh-Hans": "已保存响应文件", en: "Response saved to file" },
  "已保存终端录制文件": {
    "zh-Hans": "已保存终端录制文件",
    en: "Terminal recording saved",
  },
  "已保存键值": { "zh-Hans": "已保存键值", en: "Key saved" },
  "已启动远程桌面会话": {
    "zh-Hans": "已启动远程桌面会话",
    en: "Remote desktop session launched",
  },
  "已导入 API 集合": { "zh-Hans": "已导入 API 集合", en: "API collection imported" },
  "已导入连接配置": { "zh-Hans": "已导入连接配置", en: "Connections imported" },
  "已导出 FastShell 配置": {
    "zh-Hans": "已导出 FastShell 配置",
    en: "FastShell configuration exported",
  },
  "已导出 Postman 集合": {
    "zh-Hans": "已导出 Postman 集合",
    en: "Postman collection exported",
  },
  "已提交位点": { "zh-Hans": "已提交位点", en: "Committed Offset" },
  "已选": { "zh-Hans": "已选", en: "selected" },
  "开发环境": { "zh-Hans": "开发环境", en: "Dev Environment" },
  "开头为": { "zh-Hans": "开头为", en: "Starts with" },
  "必填": { "zh-Hans": "必填", en: "Required" },
  "打开数据表": { "zh-Hans": "打开数据表", en: "Open Table" },
  "搜索已保存连接或操作…": {
    "zh-Hans": "搜索已保存连接或操作…",
    en: "Search saved connections or actions…",
  },
  "搜索文件名…": { "zh-Hans": "搜索文件名…", en: "Search file name…" },
  "操作": { "zh-Hans": "操作", en: "Actions" },
  "数据库与消息服务": {
    "zh-Hans": "数据库与消息服务",
    en: "Databases & Messaging",
  },
  "文件上传完成": { "zh-Hans": "文件上传完成", en: "Upload complete" },
  "文件下载完成": { "zh-Hans": "文件下载完成", en: "Download complete" },
  "明文连接": { "zh-Hans": "明文连接", en: "Plaintext" },
  "显示自动请求头": { "zh-Hans": "显示自动请求头", en: "Show Auto Headers" },
  "最新位点": { "zh-Hans": "最新位点", en: "End Offset" },
  "最新消息": { "zh-Hans": "最新消息", en: "Latest" },
  "最早消息": { "zh-Hans": "最早消息", en: "Earliest" },
  "期望值": { "zh-Hans": "期望值", en: "Expected Value" },
  "未安装 Kafka 插件": {
    "zh-Hans": "未安装 Kafka 插件",
    en: "Kafka Plugin Not Installed",
  },
  "未安装关系型数据库插件，安装后即可连接。": {
    "zh-Hans": "未安装关系型数据库插件，安装后即可连接。",
    en: "Relational Database Plugin is not installed. Install it to connect.",
  },
  "权限": { "zh-Hans": "权限", en: "Privileges" },
  "权限配置": { "zh-Hans": "权限配置", en: "Privileges" },
  "查询向量 JSON（如 [0.12, -0.34, …]），留空浏览记录": {
    "zh-Hans": "查询向量 JSON（如 [0.12, -0.34, …]），留空浏览记录",
    en: "Query vector JSON (e.g. [0.12, -0.34, …]); leave empty to browse points",
  },
  "标签": { "zh-Hans": "标签", en: "Tabs" },
  "核对主机指纹": { "zh-Hans": "核对主机指纹", en: "Verify Host Fingerprint" },
  "正在传输文件…": { "zh-Hans": "正在传输文件…", en: "Transferring file…" },
  "正在建立 SSH 连接…": {
    "zh-Hans": "正在建立 SSH 连接…",
    en: "Establishing SSH connection…",
  },
  "正在连接…": { "zh-Hans": "正在连接…", en: "Connecting…" },
  "正文包含": { "zh-Hans": "正文包含", en: "Body Contains" },
  "没有传输记录。": { "zh-Hans": "没有传输记录。", en: "No transfers yet." },
  "流水线": { "zh-Hans": "流水线", en: "Pipeline" },
  "浏览节点、主题、分区与消费组": {
    "zh-Hans": "浏览节点、主题、分区与消费组",
    en: "Browse brokers, topics, partitions, and consumer groups",
  },
  "浏览键值、TTL 与执行命令": {
    "zh-Hans": "浏览键值、TTL 与执行命令",
    en: "Browse keys, manage TTL, and run commands",
  },
  "消息内容": { "zh-Hans": "消息内容", en: "Payload" },
  "添加断言": { "zh-Hans": "添加断言", en: "Add Assertion" },
  "状态码": { "zh-Hans": "状态码", en: "Status Code" },
  "环境名称，例如 本机": {
    "zh-Hans": "环境名称，例如 本机",
    en: "Environment name, e.g. Local",
  },
  "用 {{变量}} 引用值。": {
    "zh-Hans": "用 {{变量}} 引用值。",
    en: "Reference values with {{variable}}.",
  },
  "用户 / 角色": { "zh-Hans": "用户 / 角色", en: "User / Role" },
  "用户名 / 角色": { "zh-Hans": "用户名 / 角色", en: "Username / Role" },
  "用自然语言生成 Shell 命令（插入终端，不自动回车）…": {
    "zh-Hans": "用自然语言生成 Shell 命令（插入终端，不自动回车）…",
    en: "Generate a shell command from natural language (inserts without pressing Enter)…",
  },
  "由数据库默认填充": { "zh-Hans": "由数据库默认填充", en: "Database Default" },
  "留空保持不变": { "zh-Hans": "留空保持不变", en: "Leave blank to keep unchanged" },
  "登录权限": { "zh-Hans": "登录权限", en: "Login" },
  "监听中": { "zh-Hans": "监听中", en: "Listening" },
  "目标主机": { "zh-Hans": "目标主机", en: "Target Host" },
  "相似度": { "zh-Hans": "相似度", en: "Score" },
  "私钥口令（无口令可留空）": {
    "zh-Hans": "私钥口令（无口令可留空）",
    en: "Private key passphrase (optional)",
  },
  "秒": { "zh-Hans": "秒", en: "s" },
  "积压 (Lag)": { "zh-Hans": "积压 (Lag)", en: "Lag" },
  "等待核对": { "zh-Hans": "等待核对", en: "Awaiting Verification" },
  "筛选…": { "zh-Hans": "筛选…", en: "Filter…" },
  "终端字号": { "zh-Hans": "终端字号", en: "Terminal Font Size" },
  "终端录制中…": { "zh-Hans": "终端录制中…", en: "Recording terminal…" },
  "结尾为": { "zh-Hans": "结尾为", en: "Ends with" },
  "结束值": { "zh-Hans": "结束值", en: "Upper Bound" },
  "网关": { "zh-Hans": "网关", en: "Gateway" },
  "表注释": { "zh-Hans": "表注释", en: "Table Comment" },
  "计算节点": { "zh-Hans": "计算节点", en: "Compute Node" },
  "解析并打开": { "zh-Hans": "解析并打开", en: "Parse & Open" },
  "认证值仅保存在系统凭据库，不会以明文导出。": {
    "zh-Hans": "认证值仅保存在系统凭据库，不会以明文导出。",
    en: "Auth values stay in the OS credential vault and are never exported in plaintext.",
  },
  "请使用其他分组名称。": {
    "zh-Hans": "请使用其他分组名称。",
    en: "Please choose a different group name.",
  },
  "请先打开一个 Redis 连接标签页": {
    "zh-Hans": "请先打开一个 Redis 连接标签页",
    en: "Open a Redis connection tab first",
  },
  "请先打开一个数据库表标签页": {
    "zh-Hans": "请先打开一个数据库表标签页",
    en: "Open a database table tab first",
  },
  "读取消息": { "zh-Hans": "读取消息", en: "Fetch Messages" },
  "起始位点": { "zh-Hans": "起始位点", en: "Start Offset" },
  "超级用户": { "zh-Hans": "超级用户", en: "Superuser" },
  "输入 API Key 或密码（可留空）": {
    "zh-Hans": "输入 API Key 或密码（可留空）",
    en: "API key or password (optional)",
  },
  "输入 Redis 命令（例如 INFO server、GET key）": {
    "zh-Hans": "输入 Redis 命令（例如 INFO server、GET key）",
    en: "Enter Redis command (e.g. INFO server, GET key)",
  },
  "输入 ws://、wss:// 或 SSE 流式端点建立长连接会话。": {
    "zh-Hans": "输入 ws://、wss:// 或 SSE 流式端点建立长连接会话。",
    en: "Enter a ws://, wss://, or SSE endpoint to open a streaming session.",
  },
  "边缘节点": { "zh-Hans": "边缘节点", en: "Edge Node" },
  "过滤条件 JSON（选填）": {
    "zh-Hans": "过滤条件 JSON（选填）",
    en: "Filter JSON (optional)",
  },
  "远端文件已保存": { "zh-Hans": "远端文件已保存", en: "Remote file saved" },
  "连接 Milvus / Qdrant / Weaviate / Elasticsearch，浏览并检索向量": {
    "zh-Hans": "连接 Milvus / Qdrant / Weaviate / Elasticsearch，浏览并检索向量",
    en: "Connect to Milvus, Qdrant, Weaviate, or Elasticsearch to browse and search vectors",
  },
  "连接成功": { "zh-Hans": "连接成功", en: "Connection succeeded" },
  "连接未完成": { "zh-Hans": "连接未完成", en: "Connection Incomplete" },
  "连接远程图形桌面会话": {
    "zh-Hans": "连接远程图形桌面会话",
    en: "Connect to a remote graphical desktop session",
  },
  "选填": { "zh-Hans": "选填", en: "Optional" },
  "重新启动": { "zh-Hans": "重新启动", en: "Restart" },
  "锁定": { "zh-Hans": "锁定", en: "Locked" },
  "隧道": { "zh-Hans": "隧道", en: "Tunnel" },
  "集群": { "zh-Hans": "集群", en: "Cluster" },
  "-- 请填写有效的表名与字段名": {
    "zh-Hans": "-- 请填写有效的表名与字段名",
    en: "-- Enter a valid table name and column definitions",
  },
  "FastShell 配置": { "zh-Hans": "FastShell 配置", en: "FastShell Config" },
  "HTTPS（跳过证书校验）": {
    "zh-Hans": "HTTPS（跳过证书校验）",
    en: "HTTPS (Skip Certificate Verification)",
  },
  "PostgreSQL TLS（跳过证书校验）": {
    "zh-Hans": "PostgreSQL TLS（跳过证书校验）",
    en: "PostgreSQL TLS (Skip Certificate Verification)",
  },
  "PostgreSQL 明文": { "zh-Hans": "PostgreSQL 明文", en: "PostgreSQL Plaintext" },
  "SSH 跳板仅用于启动 Mosh。UDP 不经过跳板；本机必须能直接访问目标主机上 mosh-server 分配的端口（通常为 60000–61000）。": {
    "zh-Hans":
      "SSH 跳板仅用于启动 Mosh。UDP 不经过跳板；本机必须能直接访问目标主机上 mosh-server 分配的端口（通常为 60000–61000）。",
    en: "SSH jump host is only used to launch Mosh. UDP traffic does not traverse the jump host; this machine must directly reach UDP ports 60000–61000 on the target host.",
  },
  "上次成功检查": { "zh-Hans": "上次成功检查", en: "Last checked" },
  "个分区": { "zh-Hans": "个分区", en: "partitions" },
  "个分组": { "zh-Hans": "个分组", en: "groups" },
  "个匹配连接": { "zh-Hans": "个匹配连接", en: "matching connections" },
  "个可编辑单元格": { "zh-Hans": "个可编辑单元格", en: "editable cells" },
  "个目标字段映射": { "zh-Hans": "个目标字段映射", en: "mapped columns" },
  "个请求": { "zh-Hans": "个请求", en: "requests" },
  "个连接": { "zh-Hans": "个连接", en: "connections" },
  "个键": { "zh-Hans": "个键", en: "keys" },
  "仅支持无条件的字面绝对路径。现有连接不会被覆盖。": {
    "zh-Hans": "仅支持无条件的字面绝对路径。现有连接不会被覆盖。",
    en: "Only unconditional literal absolute paths are imported. Existing connections are not overwritten.",
  },
  "以确认删除": { "zh-Hans": "以确认删除", en: "to confirm deletion" },
  "保存前会自动校验远端文件 SHA-256 摘要，防止覆盖他人并发修改。": {
    "zh-Hans": "保存前会自动校验远端文件 SHA-256 摘要，防止覆盖他人并发修改。",
    en: "Verifies the remote file SHA-256 digest before saving to prevent overwriting concurrent edits.",
  },
  "修改表备注": { "zh-Hans": "修改表备注", en: "Edit Table Comment" },
  "值为 null": { "zh-Hans": "值为 null", en: "Value is null" },
  "分布": { "zh-Hans": "分布", en: "Distribution" },
  "删除保存的工作区？": { "zh-Hans": "删除保存的工作区？", en: "Delete Saved Workspace?" },
  "删除后无法恢复，当前已打开的标签不会关闭。": {
    "zh-Hans": "删除后无法恢复，当前已打开的标签不会关闭。",
    en: "This cannot be undone. Currently open tabs remain open.",
  },
  "删除后该用户将立即失去所有登录与访问权限。": {
    "zh-Hans": "删除后该用户将立即失去所有登录与访问权限。",
    en: "The user will immediately lose all login and database access privileges.",
  },
  "删除所选": { "zh-Hans": "删除所选", en: "Delete selected" },
  "删除数据库": { "zh-Hans": "删除数据库", en: "Drop Database" },
  "删除数据库用户": { "zh-Hans": "删除数据库用户", en: "Drop Database User" },
  "删除数据表": { "zh-Hans": "删除数据表", en: "Drop Table" },
  "删除数据表将永久清除该表结构及其全部业务数据，不可撤销。": {
    "zh-Hans": "删除数据表将永久清除该表结构及其全部业务数据，不可撤销。",
    en: "Dropping a table permanently removes its schema and all rows. This cannot be undone.",
  },
  "删除模式": { "zh-Hans": "删除模式", en: "Drop Mode" },
  "删除连接": { "zh-Hans": "删除连接", en: "Delete Connection" },
  "匹配": { "zh-Hans": "匹配", en: "Matched" },
  "占用空间": { "zh-Hans": "占用空间", en: "Storage Size" },
  "原字段名": { "zh-Hans": "原字段名", en: "Current Column" },
  "受支持的请求头、参数和正文会保留原值。导入后将在本机保存，其中可能含有凭据。": {
    "zh-Hans": "受支持的请求头、参数和正文会保留原值。导入后将在本机保存，其中可能含有凭据。",
    en: "Supported headers, parameters, and bodies retain their values on this device and may contain credentials.",
  },
  "只在当前标签保留最近消息（最多 8 MiB），不加入消费组或提交偏移量。": {
    "zh-Hans": "只在当前标签保留最近消息（最多 8 MiB），不加入消费组或提交偏移量。",
    en: "Retains recent messages in this tab only (up to 8 MiB) without joining a consumer group or committing offsets.",
  },
  "只影响新建的本地终端，不会更改系统登录 Shell 或远端 Shell。": {
    "zh-Hans": "只影响新建的本地终端，不会更改系统登录 Shell 或远端 Shell。",
    en: "Affects newly opened local terminals only; does not change your OS login shell or remote shells.",
  },
  "可留空，使用系统信任库。私有 CA 支持单张 PEM 或 DER 证书。": {
    "zh-Hans": "可留空，使用系统信任库。私有 CA 支持单张 PEM 或 DER 证书。",
    en: "Leave empty to use the system trust store. Private CA supports a single PEM or DER certificate.",
  },
  "同时复制表内现有数据": {
    "zh-Hans": "同时复制表内现有数据",
    en: "Copy existing table rows as well",
  },
  "向量库": { "zh-Hans": "向量库", en: "Vector DB" },
  "向量预览": { "zh-Hans": "向量预览", en: "Vector Preview" },
  "在 DB %@ 执行一条数据或诊断命令。带空格的参数用双引号；写入需确认。": {
    "zh-Hans": "在 DB %@ 执行一条数据或诊断命令。带空格的参数用双引号；写入需确认。",
    en: "Execute a data or diagnostic command on DB %@. Quote arguments containing spaces; writes require confirmation.",
  },
  "填入随机 %@D 模板": {
    "zh-Hans": "填入随机 %@D 模板",
    en: "Fill Random %@D Template",
  },
  "复制数据表": { "zh-Hans": "复制数据表", en: "Duplicate Table" },
  "复制数据表…": { "zh-Hans": "复制数据表…", en: "Duplicate Table…" },
  "字段操作": { "zh-Hans": "字段操作", en: "Column Actions" },
  "字段映射与前": { "zh-Hans": "字段映射与前", en: "Column Mapping & First" },
  "字节": { "zh-Hans": "字节", en: "bytes" },
  "导入的请求": { "zh-Hans": "导入的请求", en: "Imported Request" },
  '将文本 "NULL" 或 \\N 识别为数据库空值 (NULL)': {
    "zh-Hans": '将文本 "NULL" 或 \\N 识别为数据库空值 (NULL)',
    en: 'Treat literal "NULL" or \\N as database NULL',
  },
  "将永久清除该列的所有数据，请核对 SQL 后确认。": {
    "zh-Hans": "将永久清除该列的所有数据，请核对 SQL 后确认。",
    en: "Permanently drops all data in this column. Review the SQL before confirming.",
  },
  "将移除此连接配置及其保存在本机的凭据。": {
    "zh-Hans": "将移除此连接配置及其保存在本机的凭据。",
    en: "Removes this connection profile and any credentials stored on this device.",
  },
  "将选中的": { "zh-Hans": "将选中的", en: "Update" },
  "已从剪贴板识别": { "zh-Hans": "已从剪贴板识别", en: "Detected from clipboard:" },
  "已保存模型": { "zh-Hans": "已保存模型", en: "Saved model" },
  "已创建主题": { "zh-Hans": "已创建主题", en: "Created topic" },
  "已创建数据表": { "zh-Hans": "已创建数据表", en: "Table created" },
  "已发布消息到": { "zh-Hans": "已发布消息到", en: "Published message to" },
  "已复制路径": { "zh-Hans": "已复制路径", en: "Path copied" },
  "已插入向量数据": { "zh-Hans": "已插入向量数据", en: "Vector entities inserted" },
  "已生效": { "zh-Hans": "已生效", en: "Active" },
  "已移除已保存的密码": {
    "zh-Hans": "已移除已保存的密码",
    en: "Saved password removed",
  },
  "已翻译的界面随设置立即更新。": {
    "zh-Hans": "已翻译的界面随设置立即更新。",
    en: "Interface language updates immediately.",
  },
  "已通过 Broker 配置检查，未保存草稿。": {
    "zh-Hans": "已通过 Broker 配置检查，未保存草稿。",
    en: "Broker configuration check passed (draft not saved).",
  },
  "应用到": { "zh-Hans": "应用到", en: "Apply to" },
  "当前保留": { "zh-Hans": "当前保留", en: "Retaining" },
  "当前页行号": { "zh-Hans": "当前页行号", en: "Rows on current page" },
  "影响": { "zh-Hans": "影响", en: "affected" },
  "指定偏移量": { "zh-Hans": "指定偏移量", en: "From Offset" },
  "按下快捷键…": { "zh-Hans": "按下快捷键…", en: "Press shortcut…" },
  "按分区统计当前保留的 %@ 条消息；不是主题的全部消息。": {
    "zh-Hans": "按分区统计当前保留的 %@ 条消息；不是主题的全部消息。",
    en: "Counts across the %@ retained messages by partition, not the entire topic.",
  },
  "排序": { "zh-Hans": "排序", en: "Sort" },
  "插入数据…": { "zh-Hans": "插入数据…", en: "Insert Data…" },
  "操作完成，影响": { "zh-Hans": "操作完成，影响", en: "Statement executed," },
  "支持本地与远程 Windows 桌面双向复制粘贴": {
    "zh-Hans": "支持本地与远程 Windows 桌面双向复制粘贴",
    en: "Bidirectional clipboard sync between local device and remote desktop",
  },
  "收起原文本": { "zh-Hans": "收起原文本", en: "Hide Raw Text" },
  "数据库默认": { "zh-Hans": "数据库默认", en: "Database Default" },
  "整批操作将在同一数据库事务中执行，任一行失败会自动全部回滚。": {
    "zh-Hans": "整批操作将在同一数据库事务中执行，任一行失败会自动全部回滚。",
    en: "All rows execute in a single database transaction and roll back automatically on any error.",
  },
  "整组？": { "zh-Hans": "整组？", en: "collection?" },
  "显示 %@ 条请求头的原始值": {
    "zh-Hans": "显示 %@ 条请求头的原始值",
    en: "Reveal raw values for %@ headers",
  },
  "暂无可显示的权限明细，可点击右上角「权限授权…」配置权限。": {
    "zh-Hans": "暂无可显示的权限明细，可点击右上角「权限授权…」配置权限。",
    en: "No privilege entries to display. Click “Grant / Revoke…” to manage grants.",
  },
  "更多操作": { "zh-Hans": "更多操作", en: "More Actions" },
  "服务端需启用 VeNCrypt 证书认证。证书须受系统信任，且与连接的主机名或 IP 匹配。": {
    "zh-Hans":
      "服务端需启用 VeNCrypt 证书认证。证书须受系统信任，且与连接的主机名或 IP 匹配。",
    en: "Server must enable VeNCrypt TLS authentication with a system-trusted certificate matching the host or IP.",
  },
  "条": { "zh-Hans": "条", en: "items" },
  "核对远程桌面证书": {
    "zh-Hans": "核对远程桌面证书",
    en: "Verify Remote Desktop Certificate",
  },
  "格": { "zh-Hans": "格", en: "cells" },
  "正在传输…": { "zh-Hans": "正在传输…", en: "Transferring…" },
  "此凭据不在系统凭据库中。": {
    "zh-Hans": "此凭据不在系统凭据库中。",
    en: "This credential was not found in the OS credential vault.",
  },
  "此命令会更改数据，执行后不会自动撤销或重试。": {
    "zh-Hans": "此命令会更改数据，执行后不会自动撤销或重试。",
    en: "This command modifies data and cannot be automatically undone or retried.",
  },
  "此操作将永久删除该 Collection 及其全部向量与索引。": {
    "zh-Hans": "此操作将永久删除该 Collection 及其全部向量与索引。",
    en: "This permanently drops the collection along with all vectors and indexes.",
  },
  "没有可显示的数据。": { "zh-Hans": "没有可显示的数据。", en: "No data to display." },
  "活跃成员": { "zh-Hans": "活跃成员", en: "Active Members" },
  "涉及字段": { "zh-Hans": "涉及字段", en: "Columns" },
  "清空操作将永久移除表内全部数据行，表结构与索引保留。": {
    "zh-Hans": "清空操作将永久移除表内全部数据行，表结构与索引保留。",
    en: "Truncating permanently deletes all rows while preserving table schema and indexes.",
  },
  "清空数据表": { "zh-Hans": "清空数据表", en: "Truncate Table" },
  "游标": { "zh-Hans": "游标", en: "cursor" },
  "游标归零": { "zh-Hans": "游标归零", en: "cursor 0" },
  "点": { "zh-Hans": "点", en: "pt" },
  "版本": { "zh-Hans": "版本", en: "Version" },
  "生成配置已就绪": { "zh-Hans": "生成配置已就绪", en: "AI configuration ready" },
  "用 {{变量}} 引用值。勾选密钥后，值只写入系统凭据库；留空保留已有密钥。": {
    "zh-Hans":
      "用 {{变量}} 引用值。勾选密钥后，值只写入系统凭据库；留空保留已有密钥。",
    en: "Reference values with {{variable}}. Secret variables stay in the OS credential vault; leave blank to keep existing secrets.",
  },
  "用户名、域\\用户名或用户名@域": {
    "zh-Hans": "用户名、域\\用户名或用户名@域",
    en: "user, DOMAIN\\user, or user@domain",
  },
  "留空列出全部数据库，或指定如": {
    "zh-Hans": "留空列出全部数据库，或指定如",
    en: "Leave empty to list all databases, or specify e.g.",
  },
  "留空无默认值": { "zh-Hans": "留空无默认值", en: "No default" },
  "目标键": { "zh-Hans": "目标键", en: "Target Key" },
  "目标集群": { "zh-Hans": "目标集群", en: "Target Cluster" },
  "确认": { "zh-Hans": "确认", en: "Confirm " },
  "确认删除": { "zh-Hans": "确认删除", en: "Confirm Delete" },
  "确认后仅执行一次操作，不会自动重试。": {
    "zh-Hans": "确认后仅执行一次操作，不会自动重试。",
    en: "Executes once upon confirmation and will not automatically retry.",
  },
  "筛选远端文件名…": {
    "zh-Hans": "筛选远端文件名…",
    en: "Filter remote filenames…",
  },
  "粘贴数据到": { "zh-Hans": "粘贴数据到", en: "Paste Rows into" },
  "索引类型": { "zh-Hans": "索引类型", en: "Index Type" },
  "组内连接将移至上层或未分组，不会删除连接配置。": {
    "zh-Hans": "组内连接将移至上层或未分组，不会删除连接配置。",
    en: "Connections inside this group will move up without deleting any profiles.",
  },
  "终端 / SSH + 数据库 / 消息 + API 联调同窗工作台": {
    "zh-Hans": "终端 / SSH + 数据库 / 消息 + API 联调同窗工作台",
    en: "Unified Terminal / SSH + Database / Messaging + API Workbench",
  },
  "终端助手的命令、送审信息和输出会按已标注的捕获范围保存在本机。普通诊断日志的开关和清理不影响命令审计。": {
    "zh-Hans":
      "终端助手的命令、送审信息和输出会按已标注的捕获范围保存在本机。普通诊断日志的开关和清理不影响命令审计。",
    en: "Terminal assistant commands and audit records stay on this device independent of diagnostic log settings.",
  },
  "统一修改为同一值。": {
    "zh-Hans": "统一修改为同一值。",
    en: "to a single value.",
  },
  "编辑原文本": { "zh-Hans": "编辑原文本", en: "Edit Raw TSV" },
  "行": { "zh-Hans": "行", en: "rows" },
  "行数据": { "zh-Hans": "行数据", en: "rows" },
  "行预览": { "zh-Hans": "行预览", en: "rows preview" },
  "表结构与维护": { "zh-Hans": "表结构与维护", en: "Table Maintenance" },
  "表维护": { "zh-Hans": "表维护", en: "Table Maintenance" },
  "视图样式": { "zh-Hans": "视图样式", en: "Preview Style" },
  "请输入数据库名称": { "zh-Hans": "请输入数据库名称", en: "Enter database name" },
  "请输入新键名。": { "zh-Hans": "请输入新键名。", en: "Enter a new key name." },
  "请输入键名。": { "zh-Hans": "请输入键名。", en: "Enter a key name." },
  "远端文件删除后不会进入回收站，请确认后再执行。": {
    "zh-Hans": "远端文件删除后不会进入回收站，请确认后再执行。",
    en: "Remote deletions bypass any trash bin and cannot be undone.",
  },
  "连接时可选择 SSH_AUTH_SOCK 或指定受信任的本机代理（如 1Password）。不会转发 Agent 或导出私钥。": {
    "zh-Hans":
      "连接时可选择 SSH_AUTH_SOCK 或指定受信任的本机代理（如 1Password）。不会转发 Agent 或导出私钥。",
    en: "Uses SSH_AUTH_SOCK or a trusted local agent (e.g. 1Password). Never forwards your agent or exports private keys.",
  },
  "连接配置格式有效": {
    "zh-Hans": "连接配置格式有效",
    en: "Connection configuration format is valid",
  },
  "重命名数据表": { "zh-Hans": "重命名数据表", en: "Rename Table" },
  "键为 null": { "zh-Hans": "键为 null", en: "Key is null" },
  "项": { "zh-Hans": "项", en: "items" },
  "项传输中": { "zh-Hans": "项传输中", en: "active" },
  "项排队": { "zh-Hans": "项排队", en: "queued" },
  "Binary file detected; cannot open in remote text editor": {
    "zh-Hans": "检测到二进制文件，无法在文本编辑器中打开。",
    en: "Binary file detected; cannot open in text editor.",
  },
  "Remote file exceeds 10 MB; please download to edit locally": {
    "zh-Hans": "远端文件超过 10 MB，请下载到本地后编辑。",
    en: "Remote file exceeds 10 MB; please download to edit locally.",
  },
  "Invalid remote file path": {
    "zh-Hans": "远端文件路径无效，无法安全打开。",
    en: "Invalid remote file path.",
  },
  "Edited text contains characters incompatible with original file encoding": {
    "zh-Hans": "编辑内容包含原文件编码无法表示的字符，未覆盖远端文件。",
    en: "Edited text contains characters incompatible with the original file encoding.",
  },
  "SFTP subsystem unavailable": {
    "zh-Hans": "该服务器未开启或不支持 SFTP 子系统。",
    en: "SFTP subsystem is unavailable on this server.",
  },
  "Remote SFTP operation timed out": {
    "zh-Hans": "远端 SFTP 请求超时，请刷新后确认。",
    en: "Remote SFTP operation timed out.",
  },
  "Permission denied on remote server": {
    "zh-Hans": "服务器拒绝请求或文件权限不足。",
    en: "Permission denied on remote server.",
  },
  "Destination path already exists": {
    "zh-Hans": "目标路径已存在，未覆盖。",
    en: "Destination path already exists; not overwritten.",
  },
  "Invalid SFTP path or response": {
    "zh-Hans": "服务器响应无效或超出大小上限。",
    en: "Invalid SFTP path or server response.",
  },
  "Remote file or directory does not exist": {
    "zh-Hans": "远端文件或目录不存在。",
    en: "Remote file or directory does not exist.",
  },
  "Local file I/O error": {
    "zh-Hans": "无法读取或写入本机临时文件。",
    en: "Unable to read or write local file.",
  },
  "Operation refused by remote SFTP server": {
    "zh-Hans": "此操作在当前服务器上不可安全执行（可能缺少扩展或目录写权限）。",
    en: "Operation refused by remote SFTP server.",
  },
  "Operation cancelled": {
    "zh-Hans": "操作已取消。",
    en: "Operation cancelled.",
  },
  "Remote file was modified concurrently (conflict detected)": {
    "zh-Hans": "远端文件在编辑期间已发生变化，未覆盖。请重新载入后合并修改。",
    en: "Remote file changed while editing; not overwritten. Reload to merge changes.",
  },
  "Source file changed during transfer": {
    "zh-Hans": "源文件在传输期间发生变化，请重试。",
    en: "Source file changed during transfer; please retry.",
  },
  "Channel is busy": {
    "zh-Hans": "文件通道繁忙，请稍后重试。",
    en: "File channel is busy; please retry shortly.",
  },
  "Session is closed": {
    "zh-Hans": "SSH 会话已断开。",
    en: "SSH session is closed.",
  },
  "Session not found": {
    "zh-Hans": "未找到对应的 SSH 会话。",
    en: "SSH session not found.",
  },
  "Feature unavailable on this session": {
    "zh-Hans": "当前会话不支持此功能。",
    en: "Feature unavailable on this session.",
  },
  "SSH tool channel dropped": {
    "zh-Hans": "SSH 辅助通道已断开。",
    en: "SSH tool channel dropped.",
  },
  "wb.openInRightOrNewSplit": {
    "zh-Hans": "在右侧/新分屏打开",
    en: "Open in Right / New Split",
  },
  "wb.splitToTopPane": {
    "zh-Hans": "拆分到上栏",
    en: "Split to Top Pane",
  },
  "wb.splitToBottomPane": {
    "zh-Hans": "拆分到下栏",
    en: "Split to Bottom Pane",
  },
  "wb.searchConnectionsPlaceholder": {
    "zh-Hans": "搜索名称、主机、库名或分组…",
    en: "Search name, host, DB, or group…",
  },
  "wb.clearSearch": {
    "zh-Hans": "清空搜索",
    en: "Clear Search",
  },
  "wb.recentConnections": {
    "zh-Hans": "最近使用的连接",
    en: "Recent Connections",
  },
  "wb.savedConnections": {
    "zh-Hans": "已保存的连接",
    en: "Saved Connections",
  },
  "term.findShortcutTitle": {
    "zh-Hans": "在当前终端查找",
    en: "Find in Active Terminal",
  },
  "shortcut.hintWin": {
    "zh-Hans": "点击快捷键按钮后按下组合键（如 Ctrl+Shift+K、Ctrl+Shift+T、Ctrl+Shift+D / Ctrl+\\）。终端内保留 Ctrl+C/D/W/B 等原生 Shell 控制键。",
    en: "Click a shortcut button and press a key combination (e.g. Ctrl+Shift+K, Ctrl+Shift+T, Ctrl+Shift+D / Ctrl+\\). Native Ctrl+C/D/W/B keys pass directly to the terminal shell.",
  },
  "shortcut.hintMac": {
    "zh-Hans": "点击快捷键按钮后按下组合键（如 ⌘⇧K、⌘T、⌘\\）。",
    en: "Click a shortcut button and press a key combination (e.g. ⌘⇧K, ⌘T, ⌘\\).",
  },
  "serial.selectDetectedPort": {
    "zh-Hans": "选择检测到的串口设备",
    en: "Select Detected Serial Port",
  },
  "serial.refreshPorts": {
    "zh-Hans": "刷新可用串口列表",
    en: "Refresh Serial Ports",
  },
  "serial.noPortsFound": {
    "zh-Hans": "未检测到串口（可直接手动输入设备路径）",
    en: "No serial ports detected (you can still type a device path manually)",
  },
  "term.retryConnect": {
    "zh-Hans": "重试连接",
    en: "Retry Connection",
  },
  "term.connectingMosh": {
    "zh-Hans": "正在建立 Mosh 会话…",
    en: "Establishing Mosh session…",
  },
  "term.connectingTelnet": {
    "zh-Hans": "正在连接 Telnet 主机…",
    en: "Connecting to Telnet host…",
  },
  "term.connectingSerial": {
    "zh-Hans": "正在打开串口设备…",
    en: "Opening serial device…",
  },
  "term.missingProfile": {
    "zh-Hans": "找不到对应的连接配置。",
    en: "Connection profile not found.",
  },
  "term.sessionDetails": {
    "zh-Hans": "会话详情",
    en: "Session Details",
  },
  "conn.sshTunnelLabel": {
    "zh-Hans": "SSH 隧道",
    en: "SSH Tunnel",
  },
  "conn.sshTunnelHint": {
    "zh-Hans": "连接时将通过所选 SSH 主机自动建立本地安全转发隧道。",
    en: "Automatically routes traffic through a local forwarding tunnel via the selected SSH host.",
  },
  "conn.kafkaP12Password": {
    "zh-Hans": "证书密码",
    en: "Certificate Password",
  },
  "conn.kafkaP12PasswordPlaceholder": {
    "zh-Hans": "PKCS#12 证书密码（无密码可留空）",
    en: "PKCS#12 password (leave blank if none)",
  },
  "conn.clearSelectedFile": {
    "zh-Hans": "清除已选文件",
    en: "Clear Selected File",
  },
  "db.loopbackPlainWarn": {
    "zh-Hans": "非本机回环地址且未启用 SSH 隧道时，数据库插件安全策略禁止强制明文（TLSLoopbackPlain）。建议使用「自动（默认）」兼容明文与 TLS 自动协商。",
    en: "Plaintext mode is restricted to loopback hosts or SSH tunnels (TLSLoopbackPlain). Switch to “Automatic” for seamless TLS/plaintext negotiation.",
  },
  "db.switchToAutomaticTls": {
    "zh-Hans": "切换为自动（默认）",
    en: "Switch to Automatic",
  },
  "fwd.targetHostPlaceholder": {
    "zh-Hans": "127.0.0.1 或内网地址（如 10.0.0.15 / rds.internal）",
    en: "127.0.0.1 or internal host (e.g. 10.0.0.15 / rds.internal)",
  },
  "sftp.overwriteConfirmTitle": {
    "zh-Hans": "覆盖目标目录中的同名文件？",
    en: "Overwrite Existing File(s)?",
  },
  "sftp.overwriteConfirmSingle": {
    "zh-Hans": "目标目录中已存在「%@」，继续传输将覆盖原有内容。",
    en: "“%@” already exists in the destination directory and will be overwritten.",
  },
  "sftp.overwriteConfirmMulti": {
    "zh-Hans": "目标目录中已存在「%@」等 %lld 个同名项，继续传输将覆盖原有内容。",
    en: "%lld item(s) including “%@” already exist in the destination directory and will be overwritten.",
  },
  "sftp.overwriteConfirmBtn": {
    "zh-Hans": "继续并覆盖",
    en: "Overwrite",
  },
  "api.routeViaSsh": {
    "zh-Hans": "通过 SSH 主机路由",
    en: "Route via SSH Host",
  },
  "api.routeViaSshHint": {
    "zh-Hans": "启用后将通过所选 SSH 主机建立隧道发起请求，适合访问内网微服务。",
    en: "Routes this HTTP request through the selected SSH host to reach private internal endpoints.",
  },
  "api.insecureSkipVerify": {
    "zh-Hans": "跳过 TLS 证书校验（仅开发联调）",
    en: "Skip TLS Certificate Verification (Dev Only)",
  },
  "api.insecureSkipVerifyWarn": {
    "zh-Hans": "已关闭服务端证书校验，请勿在生产公网环境发送敏感凭据。",
    en: "Server TLS certificate verification is disabled. Do not send production secrets over untrusted networks.",
  },
  "api.customCaPem": {
    "zh-Hans": "自定义 CA 证书 PEM",
    en: "Custom CA Certificate (PEM)",
  },
  "api.customCaPemPlaceholder": {
    "zh-Hans": "粘贴 -----BEGIN CERTIFICATE----- 格式的私有根证书，或从本地文件导入…",
    en: "Paste a PEM certificate (-----BEGIN CERTIFICATE-----) or load from file…",
  },
  "api.importPemFile": {
    "zh-Hans": "导入 PEM 文件…",
    en: "Load PEM File…",
  },
  "db.cancelQuery": {
    "zh-Hans": "停止查询",
    en: "Cancel Query",
  },
  "db.queryCancelled": {
    "zh-Hans": "已发送停止查询请求",
    en: "Cancellation requested",
  },
  "db.opNotLike": {
    "zh-Hans": "不包含 (NOT LIKE)",
    en: "Does not contain",
  },
  "db.newDbName": {
    "zh-Hans": "数据库名称（重命名）",
    en: "Database Name (Rename)",
  },
  "kafka.groupDeleted": {
    "zh-Hans": "已删除消费组 %@",
    en: "Deleted consumer group %@",
  },
  "ai.localKeyOptional": {
    "zh-Hans": "本地端点可留空 API 密钥",
    en: "API key optional for local endpoint",
  },
  "lens.probeInSql": {
    "zh-Hans": "在 SQL 中检索",
    en: "Search in SQL",
  },
  "lens.probeInSqlTarget": {
    "zh-Hans": "在 SQL 中检索 → %@",
    en: "Search in SQL → %@",
  },
  "lens.locateInRedis": {
    "zh-Hans": "在 Redis 中定位 Key",
    en: "Locate Key in Redis",
  },
  "lens.locateInRedisTarget": {
    "zh-Hans": "在 Redis 中定位 Key → %@",
    en: "Locate Key in Redis → %@",
  },
  "lens.filterInKafka": {
    "zh-Hans": "在 Kafka 消息中过滤",
    en: "Filter in Kafka Messages",
  },
  "lens.filterInKafkaTarget": {
    "zh-Hans": "在 Kafka 消息中过滤 → %@",
    en: "Filter in Kafka → %@",
  },
  "lens.copyToApiEnv": {
    "zh-Hans": "复制到活跃 API 环境变量",
    en: "Save to Active API Env Variable",
  },
  "lens.copyToApiEnvNamed": {
    "zh-Hans": "写入 API 环境变量 {{%@}} (%@)",
    en: "Save to API Env {{%@}} (%@)",
  },
  "lens.savedApiEnvToast": {
    "zh-Hans": "已写入 API 环境变量 {{%@}}",
    en: "Saved to API environment variable {{%@}}",
  },
  "lens.noOpenKafkaTab": {
    "zh-Hans": "请先打开一个 Kafka 连接标签页",
    en: "Open a Kafka connection tab first",
  },
  "lens.noOpenDbTab": {
    "zh-Hans": "请先打开一个数据库连接标签页",
    en: "Open a database connection tab first",
  },
  "lens.matchedTableToast": {
    "zh-Hans": "已在表「%@」中检索「%@」",
    en: "Filtered “%@” in table “%@”",
  },
  "lens.openedQueryTemplateToast": {
    "zh-Hans": "已新建检索 SQL 模板，请选择目标表后运行",
    en: "Prepared SQL search template; pick a target table and run",
  },
  "lens.sqlTemplateHeader": {
    "zh-Hans": "-- 跨栈探针检索值：%@",
    en: "-- Smart Entity Lens search value: %@",
  },
  "lens.sqlTemplateFieldHint": {
    "zh-Hans": "-- 来源字段提示：%@",
    en: "-- Source field hint: %@",
  },
  "lens.sqlTemplatePickTable": {
    "zh-Hans": "-- 请在左侧选择数据表，或将下方表名与列名替换为实际目标后运行：",
    en: "-- Open a table from the left sidebar, or adjust the table/column names below and run:",
  },
  "全选": { "zh-Hans": "全选", en: "Select All" },
  "关闭当前标签": { "zh-Hans": "关闭当前标签", en: "Close Current Tab" },
  "聚焦上一分栏": { "zh-Hans": "聚焦上一分栏", en: "Focus Previous Pane" },
  "聚焦下一分栏": { "zh-Hans": "聚焦下一分栏", en: "Focus Next Pane" },
  "复制为 JSON": { "zh-Hans": "复制为 JSON", en: "Copy as JSON" },
  "编辑单元格…": { "zh-Hans": "编辑单元格…", en: "Edit Cell…" },
  "复制选中内容 (TSV)": {
    "zh-Hans": "复制选中内容 (TSV)",
    en: "Copy Selection (TSV)",
  },
  "复制选中内容（含表头）": {
    "zh-Hans": "复制选中内容（含表头）",
    en: "Copy Selection (with Headers)",
  },
  "资源监控": { "zh-Hans": "资源监控", en: "Resource Monitor" },
  ...phase1Translations,
  ...phase2Translations,
  ...phase3WorkbenchTranslations,
  ...phase3DatabaseOpsTranslations,
  ...phase3WorkbenchesTranslations,
};

export function formatLocalized(
  lang: AppLanguage,
  key: string,
  ...args: Array<string | number>
): string {
  const override = desktopOverrides[key];
  let template = override
    ? override[lang] || override["zh-Hans"]
    : lang === "en"
    ? xcCatalog.en[key] || key
    : key;
  if (args.length === 0) {
    return template;
  }
  template = template.replace(/%(\d+)\$(?:lld|llu|d|@|s)/g, (_m, posStr) => {
    const idx = Number(posStr) - 1;
    return idx >= 0 && idx < args.length ? String(args[idx]) : "";
  });
  let cursor = 0;
  template = template.replace(/%(?:lld|llu|d|@|s)/g, () => {
    const val = cursor < args.length ? String(args[cursor]) : "";
    cursor += 1;
    return val;
  });
  return template;
}

export interface I18nContextValue {
  lang: AppLanguage;
  platform: "windows" | "macos" | "linux";
  t: (key: string, ...args: Array<string | number>) => string;
  hostLabel: string;
}

export const I18nContext = createContext<I18nContextValue>({
  lang: "zh-Hans",
  platform: "windows",
  t: (k, ...args) => formatLocalized("zh-Hans", k, ...args),
  hostLabel: "此电脑",
});

export function useI18n(): I18nContextValue {
  return useContext(I18nContext);
}
