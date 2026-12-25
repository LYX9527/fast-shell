import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct DatabaseDumpSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let database: String

    @State private var selectedTables: Set<String> = []
    @State private var includeDrop = true
    @State private var includeData = true
    @State private var outputPath = ""
    @State private var dumping = false
    @State private var receipt: JDBCDumpDatabaseResponse?
    @State private var errorMessage: String?

    private var availableTables: [JDBCObject] {
        (session.branches[database]?.items ?? []).filter { !$0.isView }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.badge.arrow.down").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("整库多表流式转储 (Full Database SQL Dump)").font(.system(size: 15, weight: .semibold))
                    Text("将「\(session.databaseLabel(database))」的表结构 DDL 与 INSERT 数据流式转储为标准 .sql 备份文件。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
            }

            HStack(spacing: 12) {
                WorkbenchCheckbox("包含 DROP TABLE IF EXISTS", isOn: $includeDrop, compact: true)
                WorkbenchCheckbox("包含表数据 (INSERT 语句)", isOn: $includeData, compact: true)
                Spacer()
                WorkbenchAction("全选 (\(availableTables.count))", compact: true) {
                    selectedTables = Set(availableTables.map(\.name))
                }
                WorkbenchAction("清空选择", compact: true) {
                    selectedTables.removeAll()
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(availableTables, id: \.id) { tbl in
                        let checked = selectedTables.contains(tbl.name)
                        HStack(spacing: 8) {
                            WorkbenchCheckbox(
                                "",
                                isOn: Binding(
                                    get: { checked },
                                    set: { on in
                                        if on { selectedTables.insert(tbl.name) }
                                        else { selectedTables.remove(tbl.name) }
                                    }
                                ),
                                compact: true
                            )
                            Image(systemName: "tablecells").font(.system(size: 11)).foregroundStyle(PanelPalette.accent)
                            Text(verbatim: tbl.schema.isEmpty ? tbl.name : "\(tbl.schema).\(tbl.name)")
                                .font(.system(size: 11.5, design: .monospaced))
                            Spacer()
                            if !tbl.comment.isEmpty {
                                Text(verbatim: tbl.comment)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PanelPalette.muted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(checked ? PanelPalette.selected.opacity(0.45) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(6)
            }
            .frame(height: 210)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("输出 .sql 路径", locale: locale),
                    text: $outputPath,
                    placeholder: "~/Downloads/\(session.databaseLabel(database))-dump.sql"
                )
                WorkbenchAction("选择保存路径…", compact: true) {
                    chooseDestination()
                }
            }

            if dumping { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }
            if let receipt {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(PanelPalette.good)
                    let sizeText = ByteCountFormatter.string(fromByteCount: receipt.bytesWritten, countStyle: .file)
                    Text("已完成整库转储：\(receipt.tablesDumped) 张表 · \(receipt.rowsDumped) 行记录 · \(sizeText)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(PanelPalette.good)
                    Spacer()
                    WorkbenchAction("在 Finder 中显示", compact: true) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.outputPath)])
                    }
                }
                .padding(8)
                .background(PanelPalette.good.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            WorkbenchFormActions {
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }.disabled(dumping)
                WorkbenchAction(dumping ? "正在流式转储…" : "开始转储 SQL", primary: true, shortcut: .defaultAction) {
                    startDump()
                }
                .disabled(dumping || selectedTables.isEmpty || outputPath.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 620)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            selectedTables = Set(availableTables.map(\.name))
            if outputPath.isEmpty {
                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser
                let cleanDB = session.databaseLabel(database).replacingOccurrences(of: "/", with: "_")
                outputPath = downloads.appendingPathComponent("\(cleanDB)-\(Int(Date().timeIntervalSince1970)).sql").path
            }
        }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let cleanDB = session.databaseLabel(database).replacingOccurrences(of: "/", with: "_")
        panel.nameFieldStringValue = "\(cleanDB)-dump.sql"
        if panel.runModal() == .OK, let url = panel.url {
            outputPath = url.path
        }
    }

    private func startDump() {
        guard !dumping, !selectedTables.isEmpty else { return }
        let expandedPath = (outputPath as NSString).expandingTildeInPath
        let defaultSchema = session.branches[database]?.items.first(where: { !$0.schema.isEmpty })?.schema ?? ""
        dumping = true
        errorMessage = nil
        receipt = nil
        Task {
            defer { dumping = false }
            do {
                let worker = try await session.openDedicatedWorker(for: database)
                defer { Task { await worker.close() } }
                let req = JDBCDumpDatabaseRequest(
                    database: database,
                    schema: defaultSchema,
                    tables: Array(selectedTables).sorted(),
                    includeDrop: includeDrop,
                    includeData: includeData,
                    outputPath: expandedPath
                )
                receipt = try await worker.dumpDatabase(req)
            } catch {
                errorMessage = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
        }
    }
}
