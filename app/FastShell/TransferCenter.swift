import AppKit
import SwiftUI

private enum TransferSection: String, CaseIterable, Identifiable {
    case running, queued, completed, failed, cancelled
    var id: Self { self }

    init(_ state: TransferJob.State) {
        switch state {
        case .running, .cancelling: self = .running
        case .queued: self = .queued
        case .completed: self = .completed
        case .failed, .skipped: self = .failed
        case .cancelled: self = .cancelled
        }
    }

    var title: String {
        switch self {
        case .running: "传输中"
        case .queued: "排队"
        case .completed: "已完成"
        case .failed: "失败／跳过"
        case .cancelled: "已取消"
        }
    }

    var icon: String {
        switch self {
        case .running: "arrow.up.arrow.down"
        case .queued: "clock"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .cancelled: "xmark.circle"
        }
    }

    var accent: Color {
        switch self {
        case .running: PanelPalette.accent
        case .completed: PanelPalette.good
        case .failed: PanelPalette.warning
        default: PanelPalette.muted
        }
    }
}

private struct TransferListItem: Identifiable {
    struct Key: Hashable {
        let job: UUID
        let section: TransferSection
        let cancelling: Bool
    }

    let job: TransferJob
    // A moved or cancelling task must not reuse the old lazy row's controls.
    var id: Key { Key(job: job.id, section: TransferSection(job.state), cancelling: job.state == .cancelling) }
}

@MainActor
struct TransferCenter: View {
    let queue: TransferQueue
    let compact: Bool
    let close: @MainActor () -> Void
    @State private var section: TransferSection?
    @State private var direction: TransferRequest.Direction?
    @State private var profile: UUID?
    @State private var query = ""
    @State private var collapsed: Set<TransferSection> = []
    @State private var confirmingCancel = false
    @State private var confirmingClear = false
    @State private var feedback: String?

    private var hosts: [(UUID?, String)] {
        var names: [UUID: String] = [:]
        for job in queue.jobs { names[job.request.profileID] = job.request.hostName }
        return [(nil, "所有连接")] + names.sorted {
            let order = $0.value.localizedStandardCompare($1.value)
            return order == .orderedSame ? $0.key.uuidString < $1.key.uuidString : order == .orderedAscending
        }.map { (Optional($0.key), $0.value) }
    }

    private var filtered: [TransferJob] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.jobs.filter { job in
            (section == nil || section == TransferSection(job.state)) &&
            (direction == nil || direction == job.request.direction) &&
            (profile == nil || profile == job.request.profileID) &&
            (term.isEmpty || job.request.name.localizedStandardContains(term))
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = ContinuousClock.now
            VStack(alignment: .leading, spacing: 0) {
                heading
                summary(now).padding(.horizontal, 18).padding(.bottom, 14)
                statusTabs.padding(.horizontal, 18).padding(.bottom, 8)
                divider
                filters.padding(.horizontal, 18).padding(.vertical, 10)
                if let feedback {
                    Label(feedback, systemImage: "exclamationmark.circle")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.warning)
                        .padding(.horizontal, 18).padding(.bottom, 8)
                }
                listing(now)
                divider
                Text("关闭面板不影响传输 · 记录仅保留在本次运行中")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    .padding(.horizontal, 18).frame(height: 34, alignment: .leading)
            }
        }
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .preferredColorScheme(.dark)
        .onChange(of: hosts.map(\.0)) { _, ids in if !ids.contains(profile) { profile = nil } }
        .alert("取消所有未完成的传输？", isPresented: $confirmingCancel) {
            Button("保留任务", role: .cancel) {}
            Button("取消全部", role: .destructive) { queue.cancelAll() }
        } message: {
            Text("将取消所有连接的进行中和排队任务。已完成的文件不会删除。")
        }
        .alert("清除传输历史？", isPresented: $confirmingClear) {
            Button("保留历史", role: .cancel) {}
            Button("清除历史", role: .destructive) { queue.clearHistory(); feedback = nil }
        } message: {
            Text("只移除已结束的记录，不会删除文件，也不会停止传输。")
        }
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(PanelPalette.accent).frame(width: 34, height: 34)
                .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("传输中心").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("所有 SSH 连接的文件上传与下载").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer()
            WorkbenchAction("关闭", shortcut: .cancelAction, action: close)
        }.padding(.horizontal, 18).padding(.vertical, 14)
    }

    private func summary(_ now: ContinuousClock.Instant) -> some View {
        let running = queue.jobs.filter { TransferSection($0.state) == .running }
        let waiting = queue.jobs.filter { $0.state == .queued }.count
        let rates = running.compactMap { $0.rate(at: now) }
        let acknowledged = running.reduce(0.0) { $0 + Double($1.progress?.copied ?? 0) }
        let known = !running.isEmpty && running.allSatisfy { $0.progress?.total != nil }
        let total = running.reduce(0.0) { $0 + Double($1.progress?.total ?? 0) }
        let fraction = known && total > 0 ? min(1, acknowledged / total) : nil
        let amount = running.isEmpty ? (queue.paused ? "排队已暂停，当前没有运行的任务" : "没有正在传输的任务")
            : known ? "\(bytes(acknowledged)) / \(bytes(total))" : "已传输 \(bytes(acknowledged)) · 总量未确定"
        return HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(running.count) 项传输中 · \(waiting) 项排队")
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                Text(verbatim: amount).font(.system(size: 11)).monospacedDigit().foregroundStyle(PanelPalette.muted)
            }.frame(width: 197, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(fraction.map(percent) ?? "—").monospacedDigit()
                    Spacer(minLength: 0)
                    Text(rates.isEmpty ? "—" : "\(bytes(rates.reduce(0, +)))/s").monospacedDigit()
                }.font(.system(size: 11, weight: .medium))
                FileTransferMeter(fraction: fraction).accessibilityHidden(true)
            }.frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine).accessibilityLabel("进行中的任务总进度及速率")
                .accessibilityValue("\(fraction.map(percent) ?? "未知")，\(rates.isEmpty ? "速率未知" : "\(bytes(rates.reduce(0, +)))/s")")
                .help("仅汇总进行中的任务。总量未知时不显示百分比。")
            HStack(spacing: 7) {
                WorkbenchAction(queue.paused ? "继续排队" : "暂停排队", compact: true) { queue.setPaused(!queue.paused) }
                    .help("只暂停启动新任务，不中断正在传输的文件。")
                WorkbenchAction("取消全部", compact: true) { confirmingCancel = true }.disabled(queue.pendingCount == 0)
            }.fixedSize()
        }.padding(12)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
    }

    private var statusTabs: some View {
        let counts = Dictionary(grouping: queue.jobs, by: { TransferSection($0.state) }).mapValues(\.count)
        return HStack(spacing: 5) {
            tab("全部", count: queue.jobs.count, phase: nil)
            ForEach(TransferSection.allCases) { phase in tab(phase.title, count: counts[phase] ?? 0, phase: phase) }
            Spacer(minLength: 0)
        }.accessibilityElement(children: .contain).accessibilityLabel("传输状态筛选")
    }

    private func tab(_ title: String, count: Int, phase: TransferSection?) -> some View {
        let selected = section == phase
        return Button {
            section = phase
            if let phase { collapsed.remove(phase) }
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11, weight: selected ? .semibold : .medium))
                Text(count, format: .number).font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.white.opacity(0.07), in: Capsule())
            }.padding(.horizontal, 8).frame(height: 28)
                .foregroundStyle(selected ? PanelPalette.ink : PanelPalette.muted)
                .background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var filters: some View {
        HStack(spacing: 8) {
            WorkbenchDropdown("连接", selection: $profile, choices: hosts).frame(width: compact ? 125 : 152)
            WorkbenchDropdown("传输方向", selection: $direction, choices: [(nil, "所有方向")] +
                              TransferRequest.Direction.allCases.map { (Optional($0), $0.title) }).frame(width: compact ? 94 : 110)
            WorkbenchField(label: "搜索文件名", text: $query, placeholder: "搜索文件名", icon: "magnifyingglass")
                .frame(maxWidth: 290)
            Spacer(minLength: 0)
            WorkbenchAction("清除历史", compact: true) { confirmingClear = true }
                .disabled(!queue.jobs.contains { $0.state.terminal })
        }
    }

    @ViewBuilder private func listing(_ now: ContinuousClock.Instant) -> some View {
        let groups = Dictionary(grouping: filtered, by: { TransferSection($0.state) })
        if groups.isEmpty {
            VStack(spacing: 7) {
                Image(systemName: queue.jobs.isEmpty ? "tray" : "magnifyingglass")
                    .font(.system(size: 22, weight: .light)).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(queue.jobs.isEmpty ? "还没有传输任务" : "没有匹配的任务").font(.system(size: 14, weight: .semibold))
                Text(queue.jobs.isEmpty ? "在 SFTP 选择文件上传或下载，即可在这里查看。" : "试试调整筛选条件或更换文件名关键词。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelPalette.listing)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(TransferSection.allCases) { phase in
                        if let jobs = groups[phase] {
                            groupHeading(phase, count: jobs.count)
                            if !collapsed.contains(phase) {
                                let ordered = phase == .running || phase == .queued ? jobs : Array(jobs.reversed())
                                ForEach(ordered.map { TransferListItem(job: $0) }) { item in
                                    row(item.job, now: now)
                                }
                            }
                        }
                    }
                }.padding(.horizontal, 18).padding(.bottom, 9)
            }.background(PanelPalette.listing).accessibilityLabel("文件传输任务列表")
        }
    }

    private func groupHeading(_ phase: TransferSection, count: Int) -> some View {
        Button {
            if collapsed.contains(phase) { collapsed.remove(phase) } else { collapsed.insert(phase) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: collapsed.contains(phase) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold)).foregroundStyle(PanelPalette.muted).frame(width: 12)
                Image(systemName: phase.icon).foregroundStyle(phase.accent).frame(width: 15)
                Text(phase.title).font(.system(size: 12, weight: .semibold))
                Text(count, format: .number).font(.system(size: 11)).monospacedDigit().foregroundStyle(PanelPalette.muted)
                Spacer(minLength: 0)
            }.padding(.horizontal, 6).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("\(phase.title)，\(count) 项")
            .accessibilityValue(collapsed.contains(phase) ? "已折叠" : "已展开")
    }

    private func row(_ job: TransferJob, now: ContinuousClock.Instant) -> some View {
        let request = job.request
        let direction = Label(request.direction.title, systemImage: request.direction.symbol)
            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).frame(width: 51, alignment: .leading)
        return Group {
            if compact {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 11) { fileIdentity(request); direction; timing(job, now: now) }
                    HStack(spacing: 11) {
                        details(job).frame(maxWidth: .infinity, alignment: .leading)
                        actions(job)
                    }.padding(.leading, 26)
                }
            } else {
                HStack(spacing: 11) {
                    fileIdentity(request)
                    direction
                    details(job).frame(width: 184, alignment: .leading)
                    timing(job, now: now)
                    actions(job).frame(width: 123, alignment: .trailing)
                }
            }
        }.padding(.horizontal, 6).padding(.vertical, 6).frame(minHeight: 48)
            .overlay(alignment: .bottom) { divider }
            .accessibilityElement(children: .contain)
    }

    private func fileIdentity(_ request: TransferRequest) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc").font(.system(size: 13)).foregroundStyle(PanelPalette.accent)
                .frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: request.name).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).help(request.name)
                Label(request.hostName, systemImage: "server.rack").font(.system(size: 10))
                    .foregroundStyle(PanelPalette.muted).lineLimit(1).help(request.hostName)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minWidth: 155, maxWidth: .infinity, alignment: .leading)
    }

    private func timing(_ job: TransferJob, now: ContinuousClock.Instant) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let rate = job.rate(at: now) {
                Text("\(bytes(rate))/s").font(.system(size: 11))
                if let total = job.progress?.total, let copied = job.progress?.copied, total > copied {
                    let seconds = Double(total - copied) / rate
                    if seconds.isFinite, seconds <= 86_400 {
                        Text("约 \(time(Int(ceil(seconds))))").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    }
                }
            } else if let elapsed = job.elapsed, job.state == .completed {
                Text("用时 \(time(max(1, Int(elapsed.components.seconds))))").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
        }.monospacedDigit().frame(width: 88, alignment: .leading)
    }

    @ViewBuilder private func details(_ job: TransferJob) -> some View {
        let size = job.progress?.total ?? (job.progress == nil ? job.request.sizeHint : nil)
        switch job.state {
        case .running, .cancelling:
            let copied = job.progress.map { bytes(Double($0.copied)) }
            let amount = if job.state == .cancelling { "正在取消…" }
                else if let copied, let size { "\(copied) / \(bytes(Double(size)))" }
                else if let copied { "已传输 \(copied)" }
                else { "正在准备…" }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(verbatim: amount).lineLimit(1)
                    Spacer(minLength: 0)
                    if let fraction = job.fraction, job.state == .running { Text(percent(fraction)).fixedSize() }
                }.font(.system(size: 11)).monospacedDigit()
                FileTransferMeter(fraction: job.fraction).accessibilityHidden(true)
            }.accessibilityElement(children: .combine)
                .help("字节进度。传输是否成功以最终结果为准。")
        case .queued:
            stateLabel(queue.paused ? "排队已暂停" : "等待传输", icon: queue.paused ? "pause.circle" : "clock", tint: PanelPalette.muted,
                       note: size.map { bytes(Double($0)) })
        case .completed:
            let savedName = job.savedDownloadURL?.lastPathComponent
            let renamed = savedName.flatMap { $0.utf8.elementsEqual(job.request.name.utf8) ? nil : "另存为 \($0)" }
            stateLabel("已完成", icon: "checkmark.circle", tint: PanelPalette.good,
                       note: renamed ?? (job.progress?.copied ?? job.progress?.total).map { bytes(Double($0)) })
        case let .failed(reason):
            stateLabel("失败", icon: "exclamationmark.circle", tint: PanelPalette.error,
                       note: reason + (job.request.direction == .upload && job.started != nil ? " 请核对远端文件。" : ""))
        case .skipped:
            stateLabel("同名跳过", icon: "arrow.turn.down.right", tint: PanelPalette.warning, note: "没有覆盖目标文件")
        case .cancelled:
            stateLabel("已取消", icon: "xmark.circle", tint: PanelPalette.muted,
                       note: job.request.direction == .upload && job.started != nil ? "请核对远端文件。" : nil)
        }
    }

    private func stateLabel(_ title: String, icon: String, tint: Color, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
                Text(title)
            }.font(.system(size: 11))
            if let note {
                Text(verbatim: note).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    .lineLimit(1).help(note)
            }
        }.accessibilityElement(children: .combine)
    }

    private func actions(_ job: TransferJob) -> some View {
        HStack(spacing: 5) {
            if !job.state.terminal {
                WorkbenchAction("取消", compact: true) { queue.cancel(job.id) }.disabled(job.state == .cancelling)
                    .accessibilityLabel("取消 \(job.request.name)")
            } else {
                if job.state == .completed, let url = job.savedDownloadURL {
                    WorkbenchAction("在访达显示", compact: true) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .accessibilityLabel("在访达显示 \(job.request.name)")
                } else if job.state != .completed {
                    let canRetry = queue.canRetry(job)
                    WorkbenchAction("重试", compact: true) {
                        do { try queue.retry(job.id); feedback = nil } catch { feedback = error.localizedDescription }
                    }.disabled(!canRetry).help(!canRetry ? "原 SSH 会话已结束，请重新选择文件。" :
                        job.request.direction == .download ? "从头重试，遇到同名会重新询问。" : "从头重试，不覆盖同名文件。")
                        .accessibilityLabel("重试 \(job.request.name)")
                }
                WorkbenchAction("移除", compact: true) { queue.remove(job.id) }
                    .help("仅移除记录，不删除文件").accessibilityLabel("移除 \(job.request.name) 的传输记录")
            }
        }.fixedSize()
    }

    private var divider: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }

    private func bytes(_ count: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(Double(Int64.max).nextDown, max(0, count))), countStyle: .file)
    }

    private func percent(_ ratio: Double) -> String {
        (ratio == 1 ? 1 : min(ratio, 0.999)).formatted(.percent.precision(.fractionLength(0...1)))
    }

    private func time(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分" }
        if seconds >= 60 { return "\(seconds / 60) 分 \(seconds % 60) 秒" }
        return "\(seconds) 秒"
    }
}
