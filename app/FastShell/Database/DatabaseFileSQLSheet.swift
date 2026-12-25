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

    @State private var engine: DatabaseFileSQLEngine? = try? DatabaseFileSQLEngine()
    @State private var mountedTables: [MountedFileSQLTable] = []
    @State private var sql = ""
    @State private var result: TabularResult?
    @State private var resizedWidths: [Int: CGFloat] = [:]
    @State private var dropTargeted = false
    @State private var running = false
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FileSQL · 本地 Parquet / CSV / JSONL 零导入直查分析台").font(.system(size: 15, weight: .semibold))
                    Text("拖入一个或多个本地数据文件即刻挂载为虚拟内存表，直接执行多表 JOIN、GROUP BY 聚合与窗口函数分析。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                WorkbenchAction("添加数据文件…", primary: mountedTables.isEmpty, compact: true) {
                    pickFiles()
                }
            }

            HStack(spacing: 8) {
                if mountedTables.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc.fill").foregroundStyle(PanelPalette.accent)
                        Text("将 .parquet / .csv / .tsv / .jsonl / .json 文件拖放到此处，或点击右上角「添加数据文件…」")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PanelPalette.muted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(mountedTables) { tbl in
                                Button {
                                    sql = "SELECT * FROM \"\(tbl.tableName)\" LIMIT 200;"
                                    executeSQL()
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "tablecells").font(.system(size: 10.5)).foregroundStyle(PanelPalette.accent)
                                        Text(verbatim: tbl.tableName).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        Text(verbatim: "\(tbl.formatLabel) · \(tbl.rowCount) rows")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(PanelPalette.muted)
                                    }
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(.plain)
                                .help(tbl.columns.joined(separator: ", "))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(dropTargeted ? PanelPalette.selected : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(dropTargeted ? PanelPalette.accent : PanelPalette.track, style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                handleDrop(providers)
            }

            HStack(spacing: 8) {
                Text("SQL 查询").font(.system(size: 11.5, weight: .semibold))
                Spacer()
                WorkbenchAction("格式化 SQL", compact: true) {
                    sql = DatabaseSQLFormatter.format(sql)
                }.disabled(sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                WorkbenchAction("运行查询 (⌘↩)", primary: true, compact: true, action: executeSQL)
                    .disabled(running || sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            TextEditor(text: $sql)
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 92)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }

            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            } else if let statusBanner {
                Text(verbatim: statusBanner).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            if let result {
                DatabaseDataGrid(result: result, resizedWidths: $resizedWidths)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            } else {
                Text("查询结果将显示在此表格中。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            }

            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 880, height: 590)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        mountURLs(panel.urls)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in mountURLs([url]) }
            }
        }
        return !providers.isEmpty
    }

    private func mountURLs(_ urls: [URL]) {
        guard let engine else { return }
        errorMessage = nil
        for url in urls {
            do {
                let mounted = try engine.mountFile(at: url)
                mountedTables.removeAll { $0.tableName == mounted.tableName }
                mountedTables.append(mounted)
                statusBanner = WorkbenchLocalization.string("已挂载表「\(mounted.tableName)」（\(mounted.formatLabel)，\(mounted.rowCount) 行，\(mounted.columns.count) 列）。", locale: locale)
                if sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
                    executeSQL()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func executeSQL() {
        guard let engine, !running else { return }
        running = true
        errorMessage = nil
        do {
            let res = try engine.query(sql)
            result = res
            statusBanner = WorkbenchLocalization.string("返回 \(res.rows.count) 行\(res.truncated ? "（前 2,000 行）" : "")。", locale: locale)
        } catch {
            errorMessage = error.localizedDescription
        }
        running = false
    }
}
