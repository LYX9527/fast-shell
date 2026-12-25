export const phase3WorkbenchTranslations: Record<
  string,
  { "zh-Hans": string; en: string }
> = {
  // Layout Gallery & Recursive Binary-Tree Splits
  "layout.galleryTitle": { "zh-Hans": "分屏拓扑画廊", en: "Split Layout Gallery" },
  "layout.single": { "zh-Hans": "1×1 单屏", en: "1×1 Single Pane" },
  "layout.splitLr": { "zh-Hans": "2×1 左右分屏", en: "2×1 Left / Right" },
  "layout.splitTb": { "zh-Hans": "1×2 上下分屏", en: "1×2 Top / Bottom" },
  "layout.left1Right2": { "zh-Hans": "左1右2 品字形三分屏", en: "1 Left + 2 Right" },
  "layout.left2Right1": { "zh-Hans": "左2右1 三分屏", en: "2 Left + 1 Right" },
  "layout.grid2x2": { "zh-Hans": "2×2 四宫格", en: "2×2 Quad Grid" },
  "layout.splitRight": { "zh-Hans": "向右拆分", en: "Split Right" },
  "layout.splitDown": { "zh-Hans": "向下拆分", en: "Split Down" },
  "layout.closePane": { "zh-Hans": "关闭分屏", en: "Close Split Pane" },
  "layout.customSplit": { "zh-Hans": "自定义树形分屏", en: "Custom Split Tree" },
  "layout.paneIndex": { "zh-Hans": "窗格 #%lld", en: "Pane #%lld" },

  // Multi-Window & Tear-off
  "win.newWindow": { "zh-Hans": "新建独立窗口", en: "New Detached Window" },
  "tab.moveToNewWindow": { "zh-Hans": "移到新窗口", en: "Move Tab to New Window" },
  "tab.openParallelSshInPane": {
    "zh-Hans": "在当前窗格新开 SSH 会话",
    en: "Open Parallel SSH Session Here",
  },
  "tab.detachedToast": { "zh-Hans": "已将标签移至独立新窗口", en: "Moved tab to a new window" },

  // Topbar Global ENV Switcher & Project Environment Matrix
  "env.globalAll": { "zh-Hans": "全部环境", en: "All Envs" },
  "env.globalFilterTitle": {
    "zh-Hans": "全局环境视角（筛选左栏并联动项目矩阵）",
    en: "Global Environment View (Filters Sidebar & Syncs Project Matrix)",
  },
  "env.projectGroupToggle": {
    "zh-Hans": "设为「项目环境矩阵」分组（支持一键跨环境切换）",
    en: "Enable Project Environment Matrix Group (1-Click Env Switch)",
  },
  "env.projectRoleLabel": {
    "zh-Hans": "项目实例角色标识 (Project Role)",
    en: "Project Role Key",
  },
  "env.projectRolePlaceholder": {
    "zh-Hans": "例如：order-db / cache-redis / app-ssh（同角色实例可跨环境原位切换）",
    en: "e.g. order-db / cache-redis / app-ssh (matches counterparts across ENVs)",
  },
  "env.matrixSwitchBanner": {
    "zh-Hans": "检测到当前打开了 %lld 个 [%@] 实例，是否原位一键切换至 %@ 对应实例？",
    en: "%lld open [%@] instance(s) have %@ counterparts. Switch them in-place?",
  },
  "env.matrixSwitchNow": { "zh-Hans": "一键切换", en: "Switch Now" },
  "env.matrixKeepCurrent": { "zh-Hans": "保持当前", en: "Keep Current" },
  "env.matrixSwitchedToast": {
    "zh-Hans": "已原位切换 %lld 个实例至 %@",
    en: "Switched %lld instance(s) in-place to %@",
  },

  // Sidebar 2.0: Pinned, Recents, Tags, Latency & Multi-Select Batch Bar
  "sb.pinnedSection": { "zh-Hans": "收藏置顶", en: "Pinned" },
  "sb.recentsSection": { "zh-Hans": "最近连接", en: "Recent (Top 5)" },
  "sb.pinConn": { "zh-Hans": "置顶收藏", en: "Pin Connection" },
  "sb.unpinConn": { "zh-Hans": "取消收藏", en: "Unpin Connection" },
  "sb.probeLatency": { "zh-Hans": "测速 TCP 延迟", en: "Probe TCP Latency" },
  "sb.tagsLabel": { "zh-Hans": "标签 (#tag，逗号分隔)", en: "Tags (#tag, comma-separated)" },
  "sb.tagsPlaceholder": { "zh-Hans": "core, payment, bastion", en: "core, payment, bastion" },
  "sb.batchSelected": { "zh-Hans": "已选 %lld 项", en: "%lld selected" },
  "sb.batchMoveGroup": { "zh-Hans": "移至分组", en: "Move Group" },
  "sb.batchSetEnv": { "zh-Hans": "设环境", en: "Set ENV" },
  "sb.batchDelete": { "zh-Hans": "批量删除", en: "Delete" },
  "sb.batchClear": { "zh-Hans": "取消多选", en: "Clear" },
  "sb.batchConfirmDeleteTitle": {
    "zh-Hans": "确定批量删除所选 %lld 个连接吗？",
    en: "Delete %lld selected connection(s)?",
  },
  "sb.searchHintTag": {
    "zh-Hans": "搜索名称、主机或输入 #标签…",
    en: "Search name, host, or #tag…",
  },

  // Ctrl+K Super Command Palette 2.0
  "palette.directConnectBadge": { "zh-Hans": "直连 / 命令", en: "Direct / Cmd" },
  "palette.directSshTitle": { "zh-Hans": "立即直连 SSH：%@", en: "Direct SSH Connect: %@" },
  "palette.directUriTitle": { "zh-Hans": "解析并打开 %@ 连接：%@", en: "Quick Open %@ URI: %@" },
  "palette.cmdEnvSwitch": { "zh-Hans": "切换全局环境视角 → %@", en: "Switch Global ENV → %@" },
  "palette.cmdSplit": { "zh-Hans": "切换分屏拓扑 → %@", en: "Apply Split Topology → %@" },
  "palette.cmdNetDiag": {
    "zh-Hans": "打开双视角网络与 TLS 证书链诊断",
    en: "Open Dual-Vantage Network & TLS Diagnostics",
  },
  "palette.cmdIncident": {
    "zh-Hans": "打开故障时间线看板与脱敏复盘导出",
    en: "Open Incident Timeline Pinboard & Postmortem Exporter",
  },
  "palette.cmdFileSql": {
    "zh-Hans": "打开 FileSQL 本地/远端文件 SQL 分析台",
    en: "Open FileSQL Analytical Workbench (.parquet/.csv/.jsonl)",
  },
  "palette.placeholderV2": {
    "zh-Hans": "模糊/拼音首字母搜索 (如 ddk)，或输入 ssh user@host / mysql:// / > env prod / > diag…",
    en: "Fuzzy / Pinyin search, or type ssh user@host / mysql:// / > env prod / > diag…",
  },

  // Drag-Drop Auto-Sniffing Migration & Cloud Sync Capsule
  "mig.dropZoneTitle": {
    "zh-Hans": "拖拽配置文件或整个目录到此处自动嗅探",
    en: "Drag & Drop Config Files or Folders Here to Auto-Detect",
  },
  "mig.dropZoneSub": {
    "zh-Hans": "自动识别 OpenSSH / Navicat (.ncx) / Xshell (.xsh) / FinalShell / Termius / SecureCRT / DBeaver / AnotherRedis / FastShell (.fsbackup)",
    en: "Auto-detects OpenSSH, Navicat (.ncx), Xshell, FinalShell, Termius, SecureCRT, DBeaver, ARDM, and FastShell",
  },
  "mig.pickFilesBtn": { "zh-Hans": "选择文件…", en: "Select Files…" },
  "mig.pickFolderBtn": { "zh-Hans": "选择文件夹…", en: "Select Folder…" },
  "mig.destGroupLabel": { "zh-Hans": "导入到目标分组", en: "Target Destination Group" },
  "mig.keepSourceGroups": { "zh-Hans": "保留原分组层级", en: "Preserve Source Groups" },
  "mig.commitSelectedBtn": {
    "zh-Hans": "确认导入已勾选的 %lld 项",
    en: "Import %lld Checked Item(s)",
  },
  "sync.capsuleSynced": { "zh-Hans": "云同步已就绪", en: "Cloud Synced" },
  "sync.capsuleSyncing": { "zh-Hans": "云同步中…", en: "Syncing…" },
  "sync.capsuleIdle": { "zh-Hans": "云同步未开启", en: "Cloud Sync Off" },
  "sync.capsuleError": { "zh-Hans": "同步异常", en: "Sync Error" },
};
