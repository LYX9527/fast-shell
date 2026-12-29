import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors
import WorkbenchCore
import WorkbenchUI

@MainActor
struct DatabaseFileSQLSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    var workspace: WorkspaceModel? = nil

    @ObservedObject private var coordinator = FederatedFileSQLCoordinator.shared
    @State private var resizedWidths: [Int: CGFloat] = [:]
    @State private var dropTargeted = false
    @State private var showingS3Picker = false
    @State private var showingSFTPPicker = false

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerToolbar
            if coordinator.pluginNeedsInstall {
                pluginGuideCard
            }
            mountedTablesStrip
            sqlToolbar
            sqlEditor

            if let errorMessage = coordinator.errorMessage, !coordinator.pluginNeedsInstall {
                Text(verbatim: errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.error)
            } else if let statusBanner = coordinator.statusBanner {
                Text(verbatim: statusBanner)
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.good)
            }

            resultArea
            footerActions
        }
        .padding(16)
        .frame(width: 980, height: 650)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .task { coordinator.refreshPluginStatus() }
        .sheet(isPresented: $showingS3Picker) {
            FileSQLS3ObjectPickerSheet(store: workspace?.store)
        }
        .sheet(isPresented: $showingSFTPPicker) {
            if let workspace {
                FileSQLSFTPPullSheet(workspace: workspace)
            }
        }
    }

    private var headerToolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "cylinder.split.1x2.fill")
                .font(.system(size: 16))
                .foregroundStyle(PanelPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("联邦 SQL 分析台 (内嵌 DuckDB) · 本地 / SFTP / S3 / API 响应 / 数据库结果跨源 JOIN")
                    .font(.system(size: 14.5, weight: .semibold))
                Text("零行数截断精确聚合 · 原生支持 ZSTD/LZ4 Parquet、Excel (.xlsx/.xls)、CSV/TSV、JSON/NDJSON 与跨工作台同库对账")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
            }
            Spacer()
            WorkbenchAction("添加本地文件…", systemImage: "doc.badge.plus", primary: coordinator.mountedTables.isEmpty, compact: true) {
                pickFiles()
            }
            if workspace != nil {
                WorkbenchAction("从 SFTP 挂载…", systemImage: "server.rack", compact: true) {
                    showingSFTPPicker = true
                }
            }
            WorkbenchAction("从 S3 / OSS 挂载…", systemImage: "externaldrive.fill.badge.icloud", compact: true) {
                showingS3Picker = true
            }
        }
    }

    private var pluginGuideCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: coordinator.pluginStatus == .invalid ? "exclamationmark.shield" : "shippingbox")
                .font(.system(size: 22))
                .foregroundStyle(coordinator.pluginStatus == .invalid ? PanelPalette.error : PanelPalette.accent)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(coordinator.pluginStatus == .invalid ? "DuckDB 插件校验未通过" : "需要先安装 DuckDB 跨源联邦 SQL 插件")
                    .font(.system(size: 13, weight: .semibold))
                Text("联邦 SQL 分析台由按需加载的 duckdb.fsplugin 驱动。可在线下载，也可导入离线 .tar.gz / .fsplugin 包；安装后无需重启即可直接查询。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = coordinator.errorMessage {
                    Text(verbatim: detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(PanelPalette.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    WorkbenchAction("打开插件/驱动中心安装或导入 DuckDB 插件", systemImage: "shippingbox", primary: true, compact: true) {
                        coordinator.requestPluginCenter(from: workspace)
                        dismiss()
                    }
                    WorkbenchAction("重新检查", compact: true) {
                        coordinator.refreshPluginStatus()
                    }
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(coordinator.pluginStatus == .invalid ? PanelPalette.error.opacity(0.5) : PanelPalette.accent.opacity(0.45))
        }
    }

    private var mountedTablesStrip: some View {
        HStack(spacing: 8) {
            if coordinator.mountedTables.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc.fill").foregroundStyle(PanelPalette.accent)
                    Text("拖放 .parquet / .xlsx / .xls / .csv / .tsv / .jsonl / .json 到此处，或从 S3/OSS、API 工作台、数据库工作台一键送入跨源表")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PanelPalette.muted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(coordinator.mountedTables) { tbl in
                            tableChip(tbl)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(dropTargeted ? PanelPalette.selected : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(dropTargeted ? PanelPalette.accent : PanelPalette.track, style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
    }

    @ViewBuilder
    private func tableChip(_ tbl: MountedFileSQLTable) -> some View {
        HStack(spacing: 5) {
            Button {
                coordinator.sql = "SELECT * FROM \"\(tbl.tableName)\" LIMIT 200;"
                coordinator.executeSQL()
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: tbl.sourceBadgeLabel)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(PanelPalette.accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(PanelPalette.accent)
                    Text(verbatim: tbl.tableName)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    Text(verbatim: "(\(tbl.fileAlias)/\(tbl.shortAlias))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                    Text(verbatim: "· \(tbl.formatLabel) · \(tbl.rowCount) rows")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
            }
            .buttonStyle(.plain)
            .help("\(tbl.displaySource)\n列: " + tbl.columnsMeta.map { "\($0.name): \($0.dataType)" }.joined(separator: ", "))

            if tbl.sheets.count > 1 {
                WorkbenchMenuButton(label: localized("切换 Excel 工作表"), items: {
                    tbl.sheets.map { sh in
                        WorkbenchPopupItem(
                            sh,
                            icon: tbl.activeSheet == sh ? "checkmark.circle.fill" : "tablecells"
                        ) {
                            coordinator.switchExcelSheet(for: tbl, to: sh)
                        }
                    }
                }) {
                    Text(verbatim: tbl.activeSheet ?? "Sheet")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
            }

            Button {
                coordinator.unmount(tbl)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
            }
            .buttonStyle(.plain)
            .help("卸载此表")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 6))
    }

    private var sqlToolbar: some View {
        HStack(spacing: 8) {
            Text("DuckDB 联邦 SQL").font(.system(size: 11.5, weight: .semibold))
            Text("支持直接引用表名、file_1 / file_2 或 t1 / t2")
                .font(.system(size: 10.5))
                .foregroundStyle(PanelPalette.muted)
            Spacer()
            if coordinator.mountedTables.count >= 2 {
                WorkbenchAction("跨源 JOIN 模板", systemImage: "arrow.triangle.merge", compact: true) {
                    coordinator.insertCrossJoinTemplate()
                }
            }
            WorkbenchAction("格式化 SQL", compact: true) {
                coordinator.sql = DatabaseSQLFormatter.format(coordinator.sql)
            }
            .disabled(coordinator.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if let res = coordinator.result, !res.columns.isEmpty {
                WorkbenchAction("导出 CSV…", systemImage: "square.and.arrow.up", compact: true) {
                    exportResult(res, asJSON: false)
                }
                WorkbenchAction("导出 JSON…", systemImage: "curlybraces", compact: true) {
                    exportResult(res, asJSON: true)
                }
            }

            WorkbenchAction(
                coordinator.running ? "正在分析…" : "运行查询 (⌘↩)",
                systemImage: "play.fill",
                primary: true,
                compact: true
            ) {
                coordinator.executeSQL()
            }
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(coordinator.running || coordinator.pluginNeedsInstall || coordinator.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var sqlEditor: some View {
        TextEditor(text: $coordinator.sql)
            .font(.system(size: 12.5, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(8)
            .frame(height: 100)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
    }

    @ViewBuilder
    private var resultArea: some View {
        if let result = coordinator.result {
            DatabaseDataGrid(result: result, resizedWidths: $resizedWidths)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
        } else {
            Text("查询结果将显示在此表格中。聚合运算 (COUNT / SUM / AVG / GROUP BY / JOIN) 在 100% 全量数据上零截断执行。")
                .font(.system(size: 12))
                .foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var footerActions: some View {
        HStack {
            if !coordinator.mountedTables.isEmpty {
                WorkbenchAction("结束并释放 DuckDB 会话", destructive: true, compact: true) {
                    coordinator.closeAndReleaseSession()
                    dismiss()
                }
            }
            Spacer()
            WorkbenchAction(
                coordinator.mountedTables.isEmpty ? "关闭" : "隐藏面板（保留已挂载表继续跨源添加）",
                shortcut: .cancelAction
            ) {
                if coordinator.mountedTables.isEmpty {
                    coordinator.closeAndReleaseSession()
                }
                dismiss()
            }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        coordinator.mountLocalURLs(panel.urls)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in coordinator.mountLocalURLs([url]) }
            }
        }
        return !providers.isEmpty
    }

    private func exportResult(_ res: TabularResult, asJSON: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = asJSON ? "federated_result.json" : "federated_result.csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if asJSON {
                let objs: [[String: Any]] = res.rows.map { row in
                    var dict: [String: Any] = [:]
                    for (idx, col) in res.columns.enumerated() where idx < row.count {
                        let cell = row[idx]
                        switch cell.kind {
                        case .null: dict[col] = NSNull()
                        case .number:
                            if let iv = Int64(cell.value) { dict[col] = iv }
                            else if let dv = Double(cell.value) { dict[col] = dv }
                            else { dict[col] = cell.value }
                        default: dict[col] = cell.value
                        }
                    }
                    return dict
                }
                let data = try JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: dest, options: .atomic)
            } else {
                func esc(_ s: String) -> String {
                    if s.contains(",") || s.contains("\"") || s.contains("\n") {
                        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    }
                    return s
                }
                var lines = [res.columns.map(esc).joined(separator: ",")]
                for row in res.rows {
                    let line = res.columns.indices.map { idx -> String in
                        guard idx < row.count, row[idx].kind != .null else { return "" }
                        return esc(row[idx].value)
                    }.joined(separator: ",")
                    lines.append(line)
                }
                try Data(lines.joined(separator: "\n").utf8).write(to: dest, options: .atomic)
            }
            coordinator.statusBanner = "已导出结果至 \(dest.path)"
        } catch {
            coordinator.errorMessage = error.localizedDescription
        }
    }
}
