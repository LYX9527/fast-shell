import AppKit
import FastShellCore
import Foundation
import SwiftUI
import WorkbenchUI

@MainActor
struct ServerDeepOpsDrawer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) var locale
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let isProd: Bool

    @State var section: ServerDeepOpsSection = .processes
    @State var loading = false
    @State var loadEpoch: UInt64 = 0
    @State var statusNote: String?
    @State var errorMessage: String?

    // Processes
    @State var processes: [RemoteProcessItem] = []
    @State private var processSearch = ""
    @State var processSortMem = false
    @State private var pendingKill: (proc: RemoteProcessItem, sig: String)?

    // Systemd
    @State var units: [RemoteSystemdUnit] = []
    @State private var unitFilter: UnitFilter = .all
    @State private var unitSearch = ""
    @State var selectedUnit: String?
    @State var journalText = ""
    @State var loadingJournal = false
    @State var journalTask: Task<Void, Never>?
    @State private var pendingSystemdCtl: (action: String, unit: String)?

    // Crontab
    @State var cronEntries: [RemoteCronEntry] = []
    @State var systemCronText = ""
    @State var showingSystemCron = false
    @State var cronRawMode = false
    @State var cronRawText = ""
    @State var newCronSchedule = "*/5 * * * *"
    @State var newCronCommand = ""

    // Firewall Matrix
    @State var firewallMatrix: FirewallExposureMatrix?
    @State var showingRawFirewallRules = false

    private enum UnitFilter: String, CaseIterable {
        case all, running, failed
        var title: LocalizedStringResource {
            switch self { case .all: "全部单元"; case .running: "运行中"; case .failed: "异常 Failed" }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            WorkbenchSegmentedTabs(
                selection: $section,
                items: ServerDeepOpsSection.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
            )
            if loading { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            } else if let statusNote {
                Text(verbatim: statusNote).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            Group {
                switch section {
                case .processes: processesView
                case .systemd: systemdView
                case .crontab: crontabView
                case .firewall: firewallView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            PanelRule()
            HStack {
                Text(verbatim: hostName).font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 880, height: 590)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .task(id: section) { await refreshCurrentSection() }
        .workbenchConfirm(
            item: $pendingKill,
            title: { _ in WorkbenchLocalization.string(isProd ? "PROD 生产主机进程终止确认" : "终止远端进程？", locale: locale) },
            message: { req in WorkbenchLocalization.string("向 PID \(req.proc.pid) (\(req.proc.command)) 发送 SIG\(req.sig)。\n完整命令行：\(req.proc.args)", locale: locale) },
            confirmTitle: { req in WorkbenchLocalization.string("发送 SIG\(req.sig)", locale: locale) },
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true
        ) { req in
            Task { await killProcess(req.proc, signal: req.sig) }
        }
        .workbenchConfirm(
            item: $pendingSystemdCtl,
            title: { _ in WorkbenchLocalization.string(isProd ? "PROD 生产服务控制确认" : "确认执行 Systemd 服务操作？", locale: locale) },
            message: { req in WorkbenchLocalization.string("即将对远端服务「\(req.unit)」执行 systemctl \(req.action)。", locale: locale) },
            confirmTitle: { req in WorkbenchLocalization.string("执行 \(req.action)", locale: locale) },
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true
        ) { req in
            Task { await runSystemdControl(action: req.action, unit: req.unit) }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("主机深度运维中心").font(.system(size: 15, weight: .semibold))
                    if isProd { EnvironmentBadge(tier: .prod, compact: true) }
                }
                Text("通过独立 SSH 控制通道执行 512B 进程审计、Systemd 生命周期与 Journalctl、Crontab 编排及防火墙暴露面矩阵。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer()
            WorkbenchAction("刷新", compact: true) { Task { await refreshCurrentSection() } }
                .disabled(loading)
        }
    }

    // MARK: - Tab 1: Full 512B Processes

    private var processesView: some View {
        let filtered = processes.filter {
            processSearch.isEmpty
                || String($0.pid).contains(processSearch)
                || $0.user.localizedStandardContains(processSearch)
                || $0.command.localizedStandardContains(processSearch)
                || $0.args.localizedStandardContains(processSearch)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("搜索进程与完整参数", locale: locale),
                    text: $processSearch,
                    placeholder: WorkbenchLocalization.string("搜索 PID、用户名、进程名或 512B 启动参数…", locale: locale),
                    icon: "magnifyingglass"
                )
                WorkbenchSwitch("按内存 RSS 排序", isOn: $processSortMem, compact: true)
                    .onChange(of: processSortMem) { _, _ in Task { await loadProcesses() } }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(filtered) { proc in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: proc.command).font(.system(size: 12, weight: .bold, design: .monospaced))
                                    Text(verbatim: "PID \(proc.pid) · \(proc.user)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                                    Text(verbatim: String(format: "CPU %.1f%% · MEM %.1f%% (%@)",
                                                          proc.cpuPercent, proc.memPercent,
                                                          ByteCountFormatter.string(fromByteCount: Int64(proc.rssKB) * 1024, countStyle: .memory)))
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(proc.cpuPercent >= 50 ? PanelPalette.warning : PanelPalette.accent)
                                }
                                Text(verbatim: proc.args)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 6)
                            WorkbenchAction("固定证据", compact: true) {
                                IncidentTimelineStore.shared.pin(
                                    source: "SSH Process (\(hostName))",
                                    title: "PID \(proc.pid) · \(proc.command)",
                                    snippet: "USER=\(proc.user) CPU=\(proc.cpuPercent)% MEM=\(proc.memPercent)%\nCMD=\(proc.args)"
                                )
                                statusNote = WorkbenchLocalization.string("已固定进程快照到事故时间线。", locale: locale)
                            }
                            WorkbenchAction("SIGTERM", compact: true) { pendingKill = (proc, "TERM") }
                            WorkbenchAction("SIGKILL", compact: true) { pendingKill = (proc, "KILL") }
                        }
                        .padding(8)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Systemd Service Manager

    private var systemdView: some View {
        let filtered = units.filter { u in
            let passKind = switch unitFilter {
            case .all: true
            case .running: u.isRunning
            case .failed: u.isFailed
            }
            guard passKind else { return false }
            return unitSearch.isEmpty || u.unit.localizedStandardContains(unitSearch) || u.summary.localizedStandardContains(unitSearch)
        }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("筛选 Systemd 服务", locale: locale),
                    text: $unitSearch,
                    placeholder: WorkbenchLocalization.string("搜索 nginx / docker / mysql…", locale: locale),
                    icon: "magnifyingglass"
                )
                WorkbenchSegmentedTabs(
                    selection: $unitFilter,
                    items: UnitFilter.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(filtered, id: \.unit) { item in
                            let selected = selectedUnit == item.unit
                            Button {
                                selectedUnit = item.unit
                                journalTask?.cancel()
                                journalTask = Task { await loadJournal(for: item.unit) }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(item.isFailed ? PanelPalette.error : (item.isRunning ? PanelPalette.good : PanelPalette.muted))
                                        .frame(width: 7, height: 7)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: item.unit).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).lineLimit(1)
                                        Text(verbatim: "\(item.active)/\(item.sub) · \(item.summary)").font(.system(size: 10)).foregroundStyle(PanelPalette.muted).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(6)
                                .background(selected ? PanelPalette.selected : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(width: 320)

            VStack(alignment: .leading, spacing: 8) {
                if let unit = selectedUnit {
                    HStack(spacing: 6) {
                        Text(verbatim: unit).font(.system(size: 13, weight: .bold, design: .monospaced)).lineLimit(1)
                        Spacer()
                        ForEach(["start", "restart", "reload", "stop", "enable", "disable"], id: \.self) { act in
                            WorkbenchAction(LocalizedStringResource(stringLiteral: act), compact: true) {
                                if isProd || act == "stop" || act == "restart" || act == "disable" {
                                    pendingSystemdCtl = (act, unit)
                                } else {
                                    Task { await runSystemdControl(action: act, unit: unit) }
                                }
                            }
                        }
                    }
                    HStack {
                        Text("Journalctl 最近 120 行日志").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                        Spacer()
                        WorkbenchAction("固定日志证据", compact: true) {
                            IncidentTimelineStore.shared.pin(
                                source: "Systemd (\(hostName))",
                                title: "journalctl -u \(unit)",
                                snippet: String(journalText.suffix(6_000))
                            )
                            statusNote = WorkbenchLocalization.string("已固定 \(unit) 日志到事故时间线。", locale: locale)
                        }.disabled(journalText.isEmpty)
                        WorkbenchAction("刷新日志", compact: true) {
                            journalTask?.cancel()
                            journalTask = Task { await loadJournal(for: unit) }
                        }
                            .disabled(loadingJournal)
                    }
                    ScrollView {
                        Text(verbatim: journalText.isEmpty ? WorkbenchLocalization.string("暂无 journalctl 日志输出。", locale: locale) : journalText)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                } else {
                    Text("从左侧选择一个 Systemd 服务单元以管理状态并查看 journalctl 日志。")
                        .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    func saveCrontab() async {
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        defer { if loadEpoch == epoch { loading = false } }
        let payload = cronRawMode ? cronRawText : RemoteCronEntry.serialize(cronEntries)
        let b64 = Data(payload.utf8).base64EncodedString()
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_CRONTAB_OPS), other: "set:\(b64)")
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            let reply = String(decoding: bytes, as: UTF8.self)
            if reply.contains("\nok") {
                statusNote = WorkbenchLocalization.string("已原子更新远端 Crontab 定时任务表。", locale: locale)
                await loadCrontab()
            } else {
                errorMessage = reply
            }
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadFirewall() async {
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_FIREWALL_MATRIX), other: "matrix")
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            firewallMatrix = FirewallExposureMatrix.parse(bytes)
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }
}
