import AppKit
import FastShellCore
import Foundation
import SwiftUI
import WorkbenchUI

enum ServerOpsTab: String, CaseIterable, Sendable {
    case overview
    case processes
    case ports

    var title: LocalizedStringResource {
        switch self {
        case .overview: "概览"
        case .processes: "进程 Top"
        case .ports: "监听端口"
        }
    }
}

struct RemoteProcessItem: Identifiable, Equatable, Sendable {
    var id: Int { pid }
    let pid: Int
    let user: String
    let cpuPercent: Double
    let memPercent: Double
    let rssKB: UInt64
    let command: String
    let args: String

    static func parse(_ bytes: [UInt8]) -> [RemoteProcessItem] {
        let text = String(decoding: bytes, as: UTF8.self)
        var result: [RemoteProcessItem] = []
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 6, omittingEmptySubsequences: false)
            guard cols.count >= 6, let pid = Int(cols[0]), pid > 0 else { continue }
            let user = String(cols[1])
            let cpu = Double(cols[2]) ?? 0
            let mem = Double(cols[3]) ?? 0
            let rss = UInt64(cols[4]) ?? 0
            let comm = String(cols[5])
            let args = cols.count >= 7 ? String(cols[6]) : comm
            result.append(RemoteProcessItem(pid: pid, user: user, cpuPercent: cpu,
                                            memPercent: mem, rssKB: rss, command: comm, args: args))
        }
        return result
    }
}

struct RemoteListeningPortItem: Identifiable, Equatable, Sendable {
    var id: String { "\(proto)-\(localAddr)-\(port)-\(pid)" }
    let proto: String
    let localAddr: String
    let port: UInt16
    let pid: String
    let process: String

    static func parse(_ bytes: [UInt8]) -> [RemoteListeningPortItem] {
        let text = String(decoding: bytes, as: UTF8.self)
        var result: [RemoteListeningPortItem] = []
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard cols.count >= 5, let port = UInt16(cols[2]), port > 0 else { continue }
            result.append(RemoteListeningPortItem(
                proto: String(cols[0]),
                localAddr: String(cols[1]),
                port: port,
                pid: String(cols[3]),
                process: String(cols[4])
            ))
        }
        return result
    }
}

@MainActor
struct ServerProcessesPanel: View {
    @Environment(\.locale) private var locale
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let isProd: Bool

    enum SortKey: CaseIterable {
        case cpu, memory
        var title: LocalizedStringResource { self == .cpu ? "按 CPU" : "按内存" }
    }

    @State private var processes: [RemoteProcessItem] = []
    @State private var search = ""
    @State private var sortKey: SortKey = .cpu
    @State private var loading = false
    @State private var error: String?
    @State private var statusNote: String?
    @State private var killConfirm: (item: RemoteProcessItem, signal: String)?

    private var filtered: [RemoteProcessItem] {
        let sorted = processes.sorted { a, b in
            switch sortKey {
            case .cpu: a.cpuPercent == b.cpuPercent ? a.rssKB > b.rssKB : a.cpuPercent > b.cpuPercent
            case .memory: a.rssKB == b.rssKB ? a.cpuPercent > b.cpuPercent : a.rssKB > b.rssKB
            }
        }
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return sorted }
        return sorted.filter {
            String($0.pid).contains(search) ||
                $0.user.localizedStandardContains(search) ||
                $0.command.localizedStandardContains(search) ||
                $0.args.localizedStandardContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("搜索进程", locale: locale),
                    text: $search,
                    placeholder: WorkbenchLocalization.string("PID / 进程名 / 用户", locale: locale),
                    icon: "magnifyingglass"
                )
                WorkbenchDropdown(
                    WorkbenchLocalization.string("排序方式", locale: locale),
                    selection: $sortKey,
                    choices: SortKey.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
                .frame(width: 82)
                PanelIconButton("arrow.clockwise", "刷新进程列表") { Task { await refresh() } }
                    .disabled(loading)
            }

            if let error {
                Text(error).font(.system(size: 10.5)).foregroundStyle(PanelPalette.error)
            } else if let statusNote {
                Text(statusNote).font(.system(size: 10.5)).foregroundStyle(PanelPalette.good)
            }

            if loading && processes.isEmpty {
                WorkbenchActivityLine()
            } else if filtered.isEmpty {
                Text("未找到匹配的远端进程。").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            } else {
                LazyVStack(spacing: 3) {
                    ForEach(filtered.prefix(40)) { proc in
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(verbatim: proc.command)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .lineLimit(1)
                                    Text(verbatim: "PID \(proc.pid) · \(proc.user)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(PanelPalette.muted)
                                        .lineLimit(1)
                                }
                                Text(verbatim: String(format: "CPU %.1f%% · MEM %.1f%% (%@)",
                                                      proc.cpuPercent, proc.memPercent,
                                                      ByteCountFormatter.string(fromByteCount: Int64(proc.rssKB) * 1024, countStyle: .memory)))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(proc.cpuPercent >= 50 ? PanelPalette.warning : PanelPalette.muted)
                            }
                            Spacer(minLength: 2)
                            WorkbenchMenuButton(label: WorkbenchLocalization.string("终止远端进程？", locale: locale), items: {
                                [
                                    WorkbenchPopupItem(WorkbenchLocalization.string("发送 SIGTERM (优雅终止)", locale: locale), icon: "stop.circle") {
                                        killConfirm = (proc, "TERM")
                                    },
                                    WorkbenchPopupItem(WorkbenchLocalization.string("发送 SIGKILL (强制结束)", locale: locale), icon: "xmark.octagon", destructive: true) {
                                        killConfirm = (proc, "KILL")
                                    }
                                ]
                            }) {
                                Image(systemName: "xmark.octagon")
                                    .font(.system(size: 11))
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(WorkbenchButton(ink: PanelPalette.accent))
                            .help(proc.args)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
        .task(id: sortKey) { await refresh() }
        .workbenchConfirm(
            item: $killConfirm,
            title: { _ in WorkbenchLocalization.string(isProd ? "生产主机高危进程终止确认" : "终止远端进程？", locale: locale) },
            message: { req in WorkbenchLocalization.string("向进程「\(req.item.command)」（PID \(req.item.pid)，用户 \(req.item.user)）发送 SIG\(req.signal) 信号。", locale: locale) },
            confirmTitle: { req in WorkbenchLocalization.string("发送 SIG\(req.signal) 到 PID \(req.item.pid)", locale: locale) },
            cancelTitle: WorkbenchLocalization.string("取消", locale: locale),
            destructive: true
        ) { req in
            Task { await sendSignal(req.signal, pid: req.item.pid) }
        }
    }

    private func refresh() async {
        guard model.hasRemoteSession(session) else { return }
        loading = true
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let bytes = try await model.sshTool(
                session,
                operation: Int32(FS_SSH_SERVER_OPS),
                path: "ps",
                other: sortKey == .memory ? "mem" : "cpu"
            )
            guard !Task.isCancelled else { return }
            processes = RemoteProcessItem.parse(bytes)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }

    private func sendSignal(_ sig: String, pid: Int) async {
        guard model.hasRemoteSession(session) else { return }
        error = nil
        statusNote = nil
        do {
            _ = try await model.sshTool(session, operation: Int32(FS_SSH_SERVER_OPS), path: "kill", other: "\(sig):\(pid)")
            statusNote = WorkbenchLocalization.string("已向 PID \(pid) 发送 SIG\(sig)。", locale: locale)
            await refresh()
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }
}

@MainActor
struct ServerListeningPortsPanel: View {
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    @ObservedObject var model: WorkspaceModel
    let session: UInt64

    @State private var ports: [RemoteListeningPortItem] = []
    @State private var search = ""
    @State private var loading = false
    @State private var error: String?
    @State private var forwardNote: String?

    private var filtered: [RemoteListeningPortItem] {
        let sorted = ports.sorted { $0.port == $1.port ? $0.proto < $1.proto : $0.port < $1.port }
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return sorted }
        return sorted.filter {
            String($0.port).contains(search) ||
                $0.process.localizedStandardContains(search) ||
                $0.localAddr.localizedStandardContains(search) ||
                $0.proto.localizedStandardContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("筛选监听端口", locale: locale),
                    text: $search,
                    placeholder: WorkbenchLocalization.string("端口号 / 进程名", locale: locale),
                    icon: "magnifyingglass"
                )
                PanelIconButton("arrow.clockwise", "刷新监听端口") { Task { await refresh() } }
                    .disabled(loading)
            }

            if let error {
                Text(error).font(.system(size: 10.5)).foregroundStyle(PanelPalette.error)
            } else if let forwardNote {
                Text(forwardNote).font(.system(size: 10.5)).foregroundStyle(PanelPalette.good)
            }

            if loading && ports.isEmpty {
                WorkbenchActivityLine()
            } else if filtered.isEmpty {
                Text("未检测到监听中的端口。").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            } else {
                LazyVStack(spacing: 3) {
                    ForEach(filtered) { item in
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(verbatim: ":\(item.port)")
                                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                    Text(verbatim: item.proto.uppercased())
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.muted)
                                    if !item.process.isEmpty && item.process != "-" {
                                        Text(verbatim: item.process)
                                            .font(.system(size: 10.5, weight: .medium))
                                            .lineLimit(1)
                                    }
                                }
                                Text(verbatim: "\(item.localAddr):\(item.port)" + (item.pid != "-" && !item.pid.isEmpty ? " · PID \(item.pid)" : ""))
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 3)
                            if item.proto.lowercased().hasPrefix("tcp") {
                                WorkbenchAction("本地转发", compact: true) {
                                    forwardPortToLocal(item)
                                }
                                .help("一键创建 -L 本地随机端口转发并复制本机地址")
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        guard model.hasRemoteSession(session) else { return }
        loading = true
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_SERVER_OPS), path: "ports")
            guard !Task.isCancelled else { return }
            ports = RemoteListeningPortItem.parse(bytes)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }

    private func forwardPortToLocal(_ item: RemoteListeningPortItem) {
        error = nil
        do {
            let label = item.process != "-" && !item.process.isEmpty ? "\(item.process):\(item.port)" : "Port \(item.port)"
            let preferredLocal: UInt16 = item.port >= 1024 ? item.port : 0
            let rule: LiveForward
            if preferredLocal > 0, let exact = try? model.startForward(
                session, ipv6: false, localPort: preferredLocal,
                remoteHost: "127.0.0.1", remotePort: item.port, label: label, mode: .local
            ) {
                rule = exact
            } else {
                rule = try model.startForward(
                    session, ipv6: false, localPort: 0,
                    remoteHost: "127.0.0.1", remotePort: item.port, label: label, mode: .local
                )
            }
            let localEndpoint = rule.localAddress
            NSPasteboard.general.clearContents()
            _ = NSPasteboard.general.setString(localEndpoint, forType: .string)
            let msg = WorkbenchLocalization.string("已转发到 \(localEndpoint)（已复制）", locale: locale)
            forwardNote = msg
            toasts?.show(.init(text: msg, icon: "arrow.left.arrow.right"))
        } catch {
            self.error = error.localizedDescription
        }
    }
}
