import SwiftUI

/// Settings content only: background discovery never opens this view or a window.
struct SoftwareUpdateView: View {
    @ObservedObject var updater: AppUpdateCoordinator
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            versionPanel
            automaticChecks
            releaseHistory
        }
        .onAppear(perform: updater.loadSettings)
        .accessibilityIdentifier("software-update")
    }

    private var versionPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                versionColumn("本机运行版本", icon: "desktopcomputer", version: updater.running.version,
                              build: updater.running.number, date: updater.running.builtAt, dateLabel: "编译时间")
                Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                versionColumn("线上最新正式版", icon: "shippingbox", version: updater.latest?.version,
                              build: updater.latest?.reportedBuild, date: updater.latest?.publishedAt, dateLabel: "发布时间",
                              checking: updater.latest == nil && checkingLatest)
            }
            .fixedSize(horizontal: false, vertical: true)
            PanelRule()
            VStack(alignment: .leading, spacing: 10) {
                checkStatus
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }
                    VStack(alignment: .leading, spacing: 8) { actions }
                }
                switch updater.downloadStatus {
                case .saved:
                    status("更新包已保存，尚未安装。", icon: "checkmark.circle.fill", color: PanelPalette.good)
                case .invalid:
                    status("更新包未通过验证，未保存任何文件。", icon: "exclamationmark.shield", color: PanelPalette.error)
                case .failed:
                    status("未能下载或保存更新包。请检查网络及保存位置后重试。", icon: "exclamationmark.circle", color: PanelPalette.error)
                case .installLocation:
                    status("请从可写的「应用程序」文件夹运行 FastShell，或仅保存 DMG。", icon: "exclamationmark.circle", color: PanelPalette.warning)
                case .installFailed:
                    status("未能安装更新，原应用未更改。请重试或前往 GitHub 查看发布。", icon: "exclamationmark.circle", color: PanelPalette.error)
                case .incompatible:
                    status("此更新不支持当前的 Mac 或 macOS 版本，未替换原应用。", icon: "exclamationmark.circle", color: PanelPalette.warning)
                case .systemPolicy:
                    status("macOS 未批准新版运行，原应用未更改。你可以仅保存已验证的 DMG。", icon: "exclamationmark.shield", color: PanelPalette.warning)
                case nil: EmptyView()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.surface)
        }
        .background(PanelPalette.listing)
        .clipShape(.rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
    }

    private func versionColumn(_ title: LocalizedStringResource, icon: String, version: UpdateVersion?,
                               build: Int?, date: Date?, dateLabel: LocalizedStringResource,
                               checking: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(title).fontWeight(.semibold).foregroundStyle(PanelPalette.muted)
            }
            if checking {
                Text("正在检查…").font(.system(size: 18, weight: .medium))
                    .frame(minHeight: 34, alignment: .leading)
            } else {
                Text(verbatim: version?.text ?? "—")
                    .font(.system(size: 30, weight: .medium, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.45)
            }
            VStack(alignment: .leading, spacing: 4) {
                metadata("构建编号", value: build.map { String($0) }, monospaced: true)
                metadata(dateLabel, value: date.map { formatted($0, time: true) })
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private func metadata(_ title: LocalizedStringResource, value: String?, monospaced: Bool = false) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) { metadataContents(title, value: value, monospaced: monospaced) }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 2) { metadataContents(title, value: value, monospaced: monospaced) }
        }
        .font(.system(size: 11))
    }

    @ViewBuilder private func metadataContents(_ title: LocalizedStringResource, value: String?, monospaced: Bool) -> some View {
        Text(title).foregroundStyle(PanelPalette.muted)
        if let value {
            Text(verbatim: value).fontDesign(monospaced ? .monospaced : .default)
        } else {
            Text("不可用").foregroundStyle(PanelPalette.muted)
        }
    }

    private var checkingLatest: Bool { updater.activity == .refresh || updater.activity == .backgroundCheck }

    @ViewBuilder private var checkStatus: some View {
        if checkingLatest {
            progress("正在检查 GitHub 上的正式版本…")
        } else if updater.activity == .download {
            downloadProgressView
        } else if updater.activity == .staging {
            progress("正在检查新版并准备安装…")
        } else if updater.activity == .install {
            progress("正在安装更新…")
        } else if let version = updater.preparedVersion {
            status("FastShell \(version) 已准备安装", icon: "checkmark.circle.fill", color: PanelPalette.good)
            Text("安装将替换应用并自动重启 FastShell，当前活跃连接会先安全断开。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
        } else if updater.checkFailed {
            status(updater.checkedAt == nil ? "无法检查更新。请检查网络后重试。" : "无法刷新最新版本。当前显示上次检查的结果。",
                   icon: "exclamationmark.circle", color: PanelPalette.warning)
        } else if let latest = updater.latest {
            if let installed = updater.running.version {
                if updater.hasNewerRelease {
                    status("FastShell \(latest.version.text) 可用", icon: "arrow.down.circle.fill", color: PanelPalette.accent)
                    if !updater.canDownload {
                        Text("缺少更新签名或本机验证信息。请前往 GitHub 查看发布。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    }
                } else if latest.version < installed {
                    status("本机版本比线上正式版更新", icon: "checkmark.circle", color: PanelPalette.good)
                } else {
                    status("已是最新版本", icon: "checkmark.circle.fill", color: PanelPalette.good)
                }
            } else {
                status("无法识别本机版本，不能比较更新。", icon: "info.circle", color: PanelPalette.muted)
            }
        } else if updater.checkedAt != nil {
            status("GitHub 暂无正式发布。", icon: "info.circle", color: PanelPalette.muted)
        } else {
            status("尚未检查更新", icon: "clock", color: PanelPalette.muted)
        }
    }

    private var downloadProgressView: some View {
        let info = updater.downloadProgress
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("正在下载并验证更新包…")
                Spacer(minLength: 8)
                if let info {
                    Text(verbatim: Self.formatByteProgress(downloaded: info.downloadedBytes, total: info.totalBytes))
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(PanelPalette.muted)
                }
            }
            if let fraction = info?.fraction {
                GeometryReader { geometry in
                    Capsule().fill(PanelPalette.track)
                        .overlay(alignment: .leading) {
                            Capsule().fill(PanelPalette.accent)
                                .frame(width: max(4, geometry.size.width * fraction))
                        }
                }
                .frame(height: 5)
                .accessibilityHidden(true)
            } else {
                WorkbenchActivityLine(height: 4)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func formatByteProgress(downloaded: Int64, total: Int64?) -> String {
        let downloadedMB = Double(max(0, downloaded)) / 1_048_576.0
        if let total, total > 0 {
            let totalMB = Double(total) / 1_048_576.0
            let pct = Int((min(1.0, max(0.0, Double(downloaded) / Double(total))) * 100.0).rounded())
            return String(format: "%.1f MB / %.1f MB (%d%%)", downloadedMB, totalMB, pct)
        }
        return String(format: "%.1f MB", downloadedMB)
    }

    @ViewBuilder private var actions: some View {
        if updater.preparedVersion != nil {
            WorkbenchAction("安装并重启", primary: true, action: updater.installAndRelaunch)
                .disabled(updater.isBusy)
            WorkbenchAction("取消安装", action: updater.cancelInstallation)
                .disabled(updater.isBusy)
        } else {
            if updater.canDownload {
                if updater.offersManualSave {
                    WorkbenchAction("仅保存 DMG…", primary: true, action: updater.saveInstaller)
                        .disabled(updater.isBusy)
                    if updater.downloadStatus == .installFailed {
                        WorkbenchAction("重试安装", action: updater.prepareInstallation)
                            .disabled(updater.isBusy)
                    }
                } else {
                    WorkbenchAction("下载更新", primary: true, action: updater.prepareInstallation)
                        .disabled(updater.isBusy)
                    WorkbenchAction("仅保存 DMG…", action: updater.saveInstaller)
                        .disabled(updater.isBusy)
                }
            }
            WorkbenchAction("检查更新", primary: !updater.canDownload, action: updater.refresh)
                .disabled(updater.isBusy)
                .accessibilityIdentifier("software-update-refresh")
            if let latest = updater.latest {
                WorkbenchAction("查看 GitHub 发布") { openURL(latest.notesURL) }
            }
        }
    }

    private var automaticChecks: some View {
        VStack(alignment: .leading, spacing: 6) {
            WorkbenchSwitch("自动检查更新", isOn: $updater.automaticChecks, compact: true)
            Text("发现新版本时仅提醒，不会自动下载或安装。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
        }
    }

    private var releaseHistory: some View {
        let history = updater.history
        let releases = history?.releases ?? []
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    historyTitle
                    Spacer(minLength: 0)
                    lastCheckedLabel.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { historyTitle; lastCheckedLabel }
            }
            if let history {
                historyPagination(history)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                if showingHistoryProgress || updater.historyFailurePage != nil || releases.isEmpty {
                    historyFeedback.padding(12)
                    if !releases.isEmpty { PanelRule() }
                }
                ForEach(releases) { release in
                    if release.id != releases.first?.id { PanelRule() }
                    releaseRow(release)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.listing)
            .clipShape(.rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        }
    }

    private var historyTitle: some View {
        Text("发布记录").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var lastCheckedLabel: some View {
        if let checkedAt = updater.checkedAt {
            Text("上次成功检查：\(formatted(checkedAt, time: true))")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
        }
    }

    private func releaseRow(_ release: GitHubUpdateRelease) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "tag").foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { releaseTitle(release) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { releaseTitle(release) }
                }
                if let publishedAt = release.publishedAt {
                    Text(verbatim: formatted(publishedAt, time: false))
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
            }
            Spacer(minLength: 0)
            WorkbenchAction("查看发布", compact: true) { openURL(release.notesURL) }
                .accessibilityLabel(Text("查看 \(release.id) 的发布"))
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    @ViewBuilder private func releaseTitle(_ release: GitHubUpdateRelease) -> some View {
        Text(verbatim: release.id).font(.system(size: 12, weight: .semibold, design: .monospaced))
            .lineLimit(1).minimumScaleFactor(0.65)
        if release.version == updater.running.version {
            badge("本机", tint: PanelPalette.good)
        }
        if release.version == updater.latest?.version {
            badge("线上最新", tint: PanelPalette.accent)
        }
    }

    private func badge(_ label: LocalizedStringResource, tint: Color) -> some View {
        Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: .capsule)
    }

    private func historyPagination(_ page: AppUpdateCoordinator.ReleaseHistoryPage) -> some View {
        HStack(spacing: 8) {
            WorkbenchAction("上一页", compact: true, action: updater.previousHistoryPage)
                .disabled(updater.isBusy || page.number == 1)
                .accessibilityIdentifier("software-update-history-previous")
            Text("第 \(page.number) 页")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(PanelPalette.muted)
                .accessibilityIdentifier("software-update-history-page")
            WorkbenchAction("下一页", compact: true, action: updater.nextHistoryPage)
                .disabled(updater.isBusy || !updater.canGoToNextHistoryPage)
                .accessibilityIdentifier("software-update-history-next")
        }
    }

    private var showingHistoryProgress: Bool {
        updater.isLoadingHistory || updater.activity == .history
            || (updater.history == nil && updater.historyFailurePage == nil && checkingLatest)
    }

    @ViewBuilder private var historyFeedback: some View {
        if showingHistoryProgress {
            progress("正在载入发布记录…")
        } else if let failedPage = updater.historyFailurePage {
            let message: LocalizedStringResource = if updater.history == nil {
                "无法载入发布记录。"
            } else if failedPage == 1 {
                "无法刷新发布记录。当前显示上次载入的结果。"
            } else {
                "无法载入第 \(failedPage) 页发布记录。"
            }
            VStack(alignment: .leading, spacing: 8) {
                status(message, icon: "exclamationmark.circle", color: PanelPalette.warning)
                WorkbenchAction("重试", compact: true, action: updater.retryHistory).disabled(updater.isBusy)
            }
        } else {
            let onlyFirstPage = (updater.history?.number ?? 1) == 1 && updater.history?.nextPage == nil
            let message: LocalizedStringResource = onlyFirstPage ? "暂无正式版本记录。" : "已载入的页面没有正式版本。"
            Text(message).foregroundStyle(PanelPalette.muted)
        }
    }

    private func progress(_ text: LocalizedStringResource) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    private func status(_ text: LocalizedStringResource, icon: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            Text(text).fontWeight(.medium)
        }
        .accessibilityElement(children: .combine)
    }

    private func formatted(_ date: Date, time: Bool) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: time ? .shortened : .omitted, locale: locale))
    }
}
