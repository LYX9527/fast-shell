import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSettingsView: View {
    var diagnostics: LocalDiagnostics = .shared
    @Environment(\.locale) private var locale
    @State private var status: LocalDiagnostics.Status?
    @State private var preview: LocalDiagnosticPreview?
    @State private var showingPreview = false
    @State private var confirmingClear = false
    @State private var busy = false
    @State private var notice: LocalizedStringResource?
    @State private var issue: LocalizedStringResource?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("日志仅保存在此 Mac 上").font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                PanelNote("FastShell 不会上传诊断日志，也不会记录连接凭据、终端内容、SQL 或 AI 请求与响应。")
            }
            PanelRule()
            VStack(alignment: .leading, spacing: 6) {
                // Swift 6.3 IRGen crashes when Binding converts the isolated Bool method reference.
                Toggle("记录本地诊断日志", isOn: Binding(get: { status?.enabled == true }, set: { setEnabled($0) }))
                    .disabled(busy || status == nil)
                    .accessibilityIdentifier("diagnostics-recording")
                PanelNote("默认关闭。开启后记录部分操作的成功、失败或取消状态；关闭后停止新增自动记录，已有日志保留。")
                if let status, !status.storageFailed {
                    let bytes = status.bytes.formatted(.number.locale(locale))
                    let maxBytes = LocalDiagnostics.limit.formatted(.number.locale(locale))
                    Text("占用空间：\(bytes) / \(maxBytes) 字节").foregroundStyle(PanelPalette.muted)
                }
                PanelNote("所有日志共用 50 MB 上限，达到上限前会清理最旧的日志。")
                if status?.storageFailed == true {
                    PanelNote("无法读取或写入本地日志。没有上传任何内容。", color: PanelPalette.warning)
                }
            }
            PanelRule()
            VStack(alignment: .leading, spacing: 9) {
                WorkbenchAction("导入崩溃报告…", compact: true, action: importReport)
                    .disabled(busy).accessibilityIdentifier("diagnostics-import")
                PanelNote("手动选择 FastShell 的 .ips 报告。只保留构建号、异常类别、信号和按小时取整的时间，不复制原文件。")
            }
            PanelRule()
            VStack(alignment: .leading, spacing: 9) {
                WorkbenchAction("预览诊断文件…", primary: true, compact: true, action: makePreview)
                    .disabled(busy || status == nil)
                    .accessibilityIdentifier("diagnostics-preview")
                PanelNote("预览最近最多 100 条脱敏记录。只有你选择保存位置后，才会生成 JSON 文件。")
            }
            PanelRule()
            VStack(alignment: .leading, spacing: 9) {
                WorkbenchAction("清空本地日志…", compact: true) { confirmingClear = true }
                    .disabled(busy || (status?.bytes == 0 && status?.storageFailed == false))
                    .accessibilityIdentifier("diagnostics-clear")
                PanelNote("不会删除你已经另存的诊断文件。")
            }
            if let notice { PanelNote(notice) }
            if let issue { PanelNote(issue, color: PanelPalette.warning) }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await refresh() }
        }
        .confirmationDialog("清空本地诊断日志？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空日志", role: .destructive, action: clear)
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作无法撤销，不会更改记录开关。")
        }
        .sheet(isPresented: $showingPreview, onDismiss: { preview = nil }) {
            if let preview { previewSheet(preview) }
        }
    }

    private func previewSheet(_ preview: LocalDiagnosticPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("诊断文件预览").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
            PanelNote("下面是将要保存的完整文件。请核对内容，并自行决定是否分享。")
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: preview.text).font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("diagnostics-preview-text")
            .frame(minHeight: 230, idealHeight: 290, maxHeight: 340)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            if let issue { PanelNote(issue, color: PanelPalette.warning) }
            HStack {
                WorkbenchAction("关闭", compact: true) { showingPreview = false }.disabled(busy)
                Spacer(minLength: 8)
                WorkbenchAction("另存 JSON…", primary: true, compact: true) { save(preview) }
                    .disabled(busy).accessibilityIdentifier("diagnostics-save")
            }
        }
        .padding(16).frame(minWidth: 470, idealWidth: 580)
        .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .interactiveDismissDisabled(busy)
    }

    private func refresh() async {
        guard !busy else { return }
        let fresh = await diagnostics.status()
        if !busy { status = fresh }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        notice = nil
        issue = nil
        Task {
            do { try await action() }
            catch LocalDiagnosticsError.invalidCrashReport { issue = "无法导入。请选择不超过 1 MB 的 FastShell .ips 崩溃报告原文件。" }
            catch LocalDiagnosticsError.noRecords { issue = "没有可导出的记录。" }
            catch LocalDiagnosticsError.invalidDestination { issue = "请选择诊断存储目录以外的位置。" }
            catch { issue = "无法完成本地诊断操作。请检查文件权限和可用空间。" }
            status = await diagnostics.status()
            busy = false
        }
    }

    private func setEnabled(_ enabled: Bool) {
        perform { await diagnostics.setEnabled(enabled) }
    }

    private func clear() {
        perform {
            try await diagnostics.clear()
            notice = "已清空本地日志。"
        }
    }

    private func makePreview() {
        perform {
            preview = try await diagnostics.preview()
            showingPreview = true
        }
    }

    private func importReport() {
        perform {
            let panel = NSOpenPanel()
            panel.title = WorkbenchLocalization.string("导入崩溃报告…", locale: locale)
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            panel.allowedContentTypes = [UTType(filenameExtension: "ips") ?? .data]
            guard let url = await choose(panel) else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            try await diagnostics.importCrashReport(url)
            notice = "已保留崩溃摘要，未复制原报告。"
        }
    }

    private func save(_ preview: LocalDiagnosticPreview) {
        perform {
            let panel = NSSavePanel()
            panel.title = WorkbenchLocalization.string("另存 JSON…", locale: locale)
            panel.nameFieldStringValue = "FastShell-Diagnostics.json"
            panel.allowedContentTypes = [.json]
            guard let url = await choose(panel) else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            try await diagnostics.export(preview, to: url)
            showingPreview = false
            notice = "已保存诊断文件，未上传。"
        }
    }

    private func choose(_ panel: NSSavePanel) async -> URL? {
        await withCheckedContinuation { continuation in
            let done: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window = NSApp.keyWindow, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window, completionHandler: done)
            } else { panel.begin(completionHandler: done) }
        }
    }
}
