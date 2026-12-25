import FastShellCore
import Foundation
import SwiftUI
import WorkbenchUI

extension ServerDeepOpsDrawer {
    // MARK: - Remote Ops Actions

    func refreshCurrentSection() async {
        guard model.hasRemoteSession(session) else { return }
        journalTask?.cancel()
        errorMessage = nil
        statusNote = nil
        switch section {
        case .processes:
            await loadProcesses()
        case .systemd:
            await loadSystemd()
        case .crontab:
            await loadCrontab()
        case .firewall:
            await loadFirewall()
        }
    }

    func loadProcesses() async {
        guard model.hasRemoteSession(session) else { return }
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            let bytes = try await model.sshTool(
                session,
                operation: Int32(FS_SSH_SERVER_OPS),
                path: "ps",
                other: processSortMem ? "mem" : "cpu"
            )
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            processes = RemoteProcessItem.parse(bytes)
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    func killProcess(_ proc: RemoteProcessItem, signal: String) async {
        guard model.hasRemoteSession(session) else { return }
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        statusNote = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            _ = try await model.sshTool(
                session,
                operation: Int32(FS_SSH_SERVER_OPS),
                path: "kill",
                other: "\(signal):\(proc.pid)"
            )
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            statusNote = WorkbenchLocalization.string("已向 PID \(proc.pid) 发送 SIG\(signal)。", locale: locale)
            await loadProcesses()
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadSystemd() async {
        guard model.hasRemoteSession(session) else { return }
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_SYSTEMD_OPS), other: "list")
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            units = RemoteSystemdUnit.parse(bytes)
            if selectedUnit == nil, let first = units.first?.unit {
                selectedUnit = first
                await loadJournal(for: first)
            } else if let selectedUnit {
                await loadJournal(for: selectedUnit)
            }
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadJournal(for unit: String) async {
        guard model.hasRemoteSession(session) else { return }
        loadingJournal = true
        defer { loadingJournal = false }
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_SYSTEMD_OPS), other: "journal:\(unit)")
            guard !Task.isCancelled, section == .systemd, selectedUnit == unit else { return }
            journalText = RemoteSystemdUnit.parseJournal(bytes)
        } catch {
            guard !isWorkbenchCancellation(error), section == .systemd else { return }
            errorMessage = error.localizedDescription
        }
    }

    func runSystemdControl(action: String, unit: String) async {
        guard model.hasRemoteSession(session) else { return }
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        statusNote = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            _ = try await model.sshTool(session, operation: Int32(FS_SSH_SYSTEMD_OPS), other: "ctl:\(action):\(unit)")
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            statusNote = WorkbenchLocalization.string("已对 \(unit) 执行 systemctl \(action)。", locale: locale)
            await loadSystemd()
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadCrontab() async {
        guard model.hasRemoteSession(session) else { return }
        loadEpoch &+= 1
        let epoch = loadEpoch
        loading = true
        errorMessage = nil
        defer { if loadEpoch == epoch { loading = false } }
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_CRONTAB_OPS), other: "list")
            guard loadEpoch == epoch, !Task.isCancelled else { return }
            let parsed = RemoteCronEntry.parseAll(bytes)
            cronRawText = parsed.raw
            systemCronText = parsed.systemRaw
            cronEntries = parsed.entries
        } catch {
            guard !isWorkbenchCancellation(error), loadEpoch == epoch else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Tab 3: Crontab Visual Editor

    var crontabView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                WorkbenchSwitch("源码文本编辑模式", isOn: $cronRawMode, compact: true)
                    .onChange(of: cronRawMode) { _, isRaw in
                        if isRaw { cronRawText = RemoteCronEntry.serialize(cronEntries) }
                        else { cronEntries = RemoteCronEntry.parseAll(Array(cronRawText.utf8)).entries }
                    }
                if !systemCronText.isEmpty {
                    WorkbenchSwitch("查看系统 /etc/crontab (只读)", isOn: $showingSystemCron, compact: true)
                }
                Spacer()
                WorkbenchAction("写回远端 Crontab", primary: true, compact: true) {
                    Task { await saveCrontab() }
                }.disabled(loading)
            }
            if !cronRawMode {
                HStack(spacing: 6) {
                    WorkbenchField(
                        label: WorkbenchLocalization.string("Cron 表达式", locale: locale),
                        text: $newCronSchedule,
                        placeholder: "*/5 * * * *"
                    )
                    .frame(width: 150)
                    WorkbenchField(
                        label: WorkbenchLocalization.string("执行命令", locale: locale),
                        text: $newCronCommand,
                        placeholder: "/usr/local/bin/backup.sh >> /var/log/backup.log 2>&1"
                    )
                    WorkbenchAction("添加任务", compact: true) {
                        let s = newCronSchedule.trimmingCharacters(in: .whitespaces)
                        let c = newCronCommand.trimmingCharacters(in: .whitespaces)
                        guard !s.isEmpty, !c.isEmpty else { return }
                        cronEntries.append(RemoteCronEntry(enabled: true, schedule: s, command: c))
                        newCronCommand = ""
                    }.disabled(newCronCommand.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        let visibleJobs = cronEntries.filter { !$0.isRawComment }
                        if visibleJobs.isEmpty {
                            Text("当前登录用户暂无 Crontab 定时任务，可在上方输入 Cron 表达式与命令后点击「添加任务」。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PanelPalette.muted)
                                .padding(10)
                        }
                        ForEach($cronEntries) { $entry in
                            if !entry.isRawComment {
                                HStack(spacing: 8) {
                                    WorkbenchCheckbox("", isOn: $entry.enabled, compact: true)
                                    WorkbenchField(label: "Cron", text: $entry.schedule).frame(width: 135)
                                    Text(verbatim: entry.humanReadableSchedule)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(PanelPalette.accent)
                                        .frame(width: 135, alignment: .leading)
                                    WorkbenchField(label: "Command", text: $entry.command)
                                    PanelIconButton("trash", "删除此定时任务") {
                                        let id = entry.id
                                        cronEntries.removeAll { $0.id == id }
                                    }
                                }
                                .padding(6)
                                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
                if showingSystemCron && !systemCronText.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统级 /etc/crontab（只读参考，写回不会修改此文件）")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(PanelPalette.muted)
                        ScrollView {
                            Text(verbatim: systemCronText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 115)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            } else {
                TextEditor(text: $cronRawText)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }
        }
    }

    // MARK: - Tab 4: Firewall <-> Listening Ports Matrix

    var firewallView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let matrix = firewallMatrix {
                HStack(spacing: 8) {
                    Text("检测到的防火墙引擎：").font(.system(size: 11.5)).foregroundStyle(PanelPalette.muted)
                    Text(verbatim: matrix.engine.uppercased())
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(PanelPalette.selected, in: Capsule())
                        .foregroundStyle(PanelPalette.accent)
                    Spacer()
                    WorkbenchAction("固定暴露面证据", compact: true) {
                        let summary = matrix.rows.map {
                            "\($0.portItem.proto.uppercased()) \($0.portItem.localAddr):\($0.portItem.port) (\($0.portItem.process))"
                        }.joined(separator: "\n")
                        IncidentTimelineStore.shared.pin(
                            source: "Firewall Matrix (\(hostName))",
                            title: "Engine=\(matrix.engine) · \(matrix.rows.count) ports",
                            snippet: summary
                        )
                        statusNote = WorkbenchLocalization.string("已固定端口暴露矩阵到事故时间线。", locale: locale)
                    }.disabled(matrix.rows.isEmpty)
                    WorkbenchSwitch("查看原始防火墙规则", isOn: $showingRawFirewallRules, compact: true)
                }
                if showingRawFirewallRules {
                    ScrollView {
                        Text(verbatim: matrix.rawRules.isEmpty ? "No active firewall rules reported." : matrix.rawRules)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 135)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(matrix.rows) { row in
                            HStack(spacing: 10) {
                                Text(verbatim: ":\(row.portItem.port)")
                                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(PanelPalette.accent)
                                    .frame(width: 68, alignment: .leading)
                                Text(verbatim: "\(row.portItem.proto.uppercased()) · \(row.portItem.localAddr)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(width: 170, alignment: .leading)
                                Text(verbatim: "\(row.portItem.process) (PID \(row.portItem.pid))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .lineLimit(1)
                                Spacer()
                                let badgeColor: Color = switch row.status {
                                case .loopbackOnly: PanelPalette.good
                                case .exposedNoFirewall, .firewallAllowed: PanelPalette.warning
                                case .firewallRestricted: PanelPalette.accent
                                }
                                Text(row.status.label)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .foregroundStyle(badgeColor)
                                    .background(badgeColor.opacity(0.14), in: Capsule())
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            } else {
                Text("正在交叉采集远端监听套接字与防火墙策略…")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
            }
        }
    }
}
