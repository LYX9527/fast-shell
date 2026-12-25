import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors
import WorkbenchUI

enum DatabaseTransferModal: Identifiable {
    case exportTable(database: String, schema: String, table: String)
    case exportSQL(database: String, sql: String)
    case importTable(database: String, schema: String, table: String)
    case runSQLFile(database: String)

    var id: String {
        switch self {
        case let .exportTable(db, s, t): "exportTable:\(db).\(s).\(t)"
        case let .exportSQL(db, sql): "exportSQL:\(db):\(sql.hashValue)"
        case let .importTable(db, s, t): "importTable:\(db).\(s).\(t)"
        case let .runSQLFile(db): "runSQLFile:\(db)"
        }
    }
}

struct DatabaseTransferSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    let modal: DatabaseTransferModal

    @State private var exportFormat: JDBCExportFormat = .csv
    @State private var maxRowsText = ""
    @State private var destPath = ""

    @State private var importFormat: JDBCImportFormat = .csv
    @State private var sourcePath = ""
    @State private var hasHeader = true
    @State private var nullTokensText = "NULL,\\N"

    @State private var continueOnError = false

    @State private var running = false
    @State private var errorMessage: String?
    @State private var summaryMessage: String?
    @State private var scriptSummary: JDBCRunSQLFileResponse?
    @State private var exportedFileURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(sheetTitle, systemImage: sheetIcon)
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                WorkbenchAction("关闭", compact: true) { dismiss() }
                    .disabled(running)
            }

            DatabaseRule()

            switch modal {
            case let .exportTable(database, schema, table):
                exportForm(database: database, subtitle: schema.isEmpty ? table : "\(schema).\(table)", defaultBaseName: table)
            case let .exportSQL(database, sql):
                exportForm(database: database, subtitle: String(sql.prefix(120)), defaultBaseName: "query_export")
            case let .importTable(database, schema, table):
                importForm(database: database, schema: schema, table: table)
            case let .runSQLFile(database):
                runSQLFileForm(database: database)
            }

            if running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在流式处理，请稍候…").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                }
            }

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(PanelPalette.error)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.error.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            if let summaryMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(PanelPalette.good)
                    Text(verbatim: summaryMessage).font(.system(size: 12))
                    Spacer()
                    if let exportedFileURL {
                        WorkbenchAction("在访达中显示", compact: true) {
                            NSWorkspace.shared.activateFileViewerSelecting([exportedFileURL])
                        }
                    }
                }
                .padding(8)
                .background(PanelPalette.good.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            if let scriptSummary {
                VStack(alignment: .leading, spacing: 6) {
                    Text("执行完成：总计 \(scriptSummary.totalStatements) 条 · 成功 \(scriptSummary.succeeded) 条 · 失败 \(scriptSummary.failed) 条 · 耗时 \(scriptSummary.durationMs) ms")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(scriptSummary.failed == 0 ? PanelPalette.good : PanelPalette.warning)
                    if !scriptSummary.errors.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(scriptSummary.errors.prefix(50).enumerated()), id: \.offset) { _, err in
                                    Text(verbatim: err)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(PanelPalette.error)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                        }
                        .frame(maxHeight: 130)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            DatabaseRule()

            HStack {
                Spacer()
                WorkbenchAction("取消", compact: true) { dismiss() }
                    .disabled(running)
                WorkbenchAction(primaryActionTitle, primary: true, compact: true, shortcut: .defaultAction) {
                    execute()
                }
                .disabled(running || !canExecute)
            }
        }
        .padding(16)
        .frame(width: 520)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }

    private var sheetTitle: LocalizedStringResource {
        switch modal {
        case .exportTable: "流式导出整表数据"
        case .exportSQL: "流式导出查询结果"
        case .importTable: "流式导入数据向导"
        case .runSQLFile: "运行 .sql 脚本文件"
        }
    }

    private var sheetIcon: String {
        switch modal {
        case .exportTable, .exportSQL: "square.and.arrow.up"
        case .importTable: "square.and.arrow.down"
        case .runSQLFile: "doc.badge.gearshape"
        }
    }

    private var primaryActionTitle: LocalizedStringResource {
        switch modal {
        case .exportTable, .exportSQL: "开始导出"
        case .importTable: "开始导入"
        case .runSQLFile: "执行脚本"
        }
    }

    private var canExecute: Bool {
        switch modal {
        case .exportTable, .exportSQL:
            return !destPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .importTable, .runSQLFile:
            return !sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !session.isClientReadOnlyLocked
        }
    }

    private func formatTitle(_ format: JDBCExportFormat) -> String {
        switch format {
        case .csv: "CSV (.csv)"
        case .xlsx: "Excel (.xlsx)"
        case .json: "JSON (.json)"
        case .ndjson: "NDJSON (.ndjson)"
        case .sql: "SQL INSERT (.sql)"
        }
    }

    @ViewBuilder
    private func exportForm(database: String, subtitle: String, defaultBaseName: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(session.databaseLabel(database)) · \(subtitle)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .lineLimit(2)

            HStack(spacing: 10) {
                Text("导出格式").font(.system(size: 12, weight: .medium)).frame(width: 80, alignment: .leading)
                WorkbenchDropdown(
                    WorkbenchLocalization.string("导出格式", locale: locale),
                    selection: $exportFormat,
                    choices: JDBCExportFormat.allCases.map { ($0, formatTitle($0)) }
                )
                .onChange(of: exportFormat) { _, next in
                    guard !destPath.isEmpty else { return }
                    let url = URL(fileURLWithPath: destPath).deletingPathExtension().appendingPathExtension(next.fileExtension)
                    destPath = url.path
                }
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("保存路径", locale: locale),
                    text: $destPath,
                    placeholder: WorkbenchLocalization.string("选择导出文件路径…", locale: locale)
                )
                WorkbenchAction("选择路径…", compact: true) {
                    chooseSavePath(defaultBaseName: defaultBaseName)
                }
            }

            WorkbenchField(
                label: WorkbenchLocalization.string("最大行数上限（留空表示不限行流式全量导出）", locale: locale),
                text: $maxRowsText,
                placeholder: WorkbenchLocalization.string("留空全量导出", locale: locale)
            )
        }
    }

    @ViewBuilder
    private func importForm(database: String, schema: String, table: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(session.databaseLabel(database)) → \(schema.isEmpty ? table : "\(schema).\(table)")")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PanelPalette.accent)

            if session.isClientReadOnlyLocked {
                Text("当前连接处于只读安全锁状态，请先在顶部工具栏解锁只读锁后再导入。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.warning)
            }

            HStack(spacing: 10) {
                Text("源文件格式").font(.system(size: 12, weight: .medium)).frame(width: 80, alignment: .leading)
                WorkbenchDropdown(
                    WorkbenchLocalization.string("源文件格式", locale: locale),
                    selection: $importFormat,
                    choices: [(.csv, "CSV (.csv)"), (.json, "JSON 数组 / NDJSON (.json)")]
                )
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("数据文件", locale: locale),
                    text: $sourcePath,
                    placeholder: WorkbenchLocalization.string("选择本地 CSV 或 JSON 文件…", locale: locale)
                )
                WorkbenchAction("浏览…", compact: true) {
                    chooseOpenPath(extensions: ["csv", "tsv", "json", "ndjson"])
                }
            }

            if importFormat == .csv {
                WorkbenchCheckbox("CSV 首行包含字段名表头", isOn: $hasHeader)
                WorkbenchField(
                    label: WorkbenchLocalization.string("NULL 文本标记（逗号分隔）", locale: locale),
                    text: $nullTokensText,
                    placeholder: "NULL,\\N"
                )
            }
        }
    }

    @ViewBuilder
    private func runSQLFileForm(database: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(WorkbenchLocalization.string("目标数据库：", locale: locale))\(session.databaseLabel(database))")
                .font(.system(size: 12, weight: .medium))

            if session.isClientReadOnlyLocked {
                Text("当前连接处于只读安全锁状态，请先在顶部工具栏解锁只读锁后再运行脚本文件。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.warning)
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("SQL 脚本文件", locale: locale),
                    text: $sourcePath,
                    placeholder: WorkbenchLocalization.string("选择本地 .sql 文件…", locale: locale)
                )
                WorkbenchAction("浏览…", compact: true) {
                    chooseOpenPath(extensions: ["sql"])
                }
            }

            WorkbenchCheckbox("单条语句报错时继续执行后续语句", isOn: $continueOnError)
        }
    }

    private func chooseSavePath(defaultBaseName: String) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(defaultBaseName).\(exportFormat.fileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            destPath = url.path
        }
    }

    private func chooseOpenPath(extensions: [String]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            sourcePath = url.path
            let ext = url.pathExtension.lowercased()
            if ext == "json" || ext == "ndjson" {
                importFormat = .json
            } else if ext == "csv" || ext == "tsv" {
                importFormat = .csv
            }
        }
    }

    private func execute() {
        errorMessage = nil
        summaryMessage = nil
        scriptSummary = nil
        exportedFileURL = nil

        if case .importTable = modal, !session.confirmProdMutationIfNeeded(actionDescription: WorkbenchLocalization.string("批量导入数据到生产环境表", locale: locale)) {
            return
        }
        if case .runSQLFile = modal, !session.confirmProdMutationIfNeeded(actionDescription: WorkbenchLocalization.string("在生产环境执行 SQL 脚本文件", locale: locale)) {
            return
        }

        running = true
        Task { @MainActor in
            defer { running = false }
            do {
                switch modal {
                case let .exportTable(database, schema, table):
                    let worker = try await session.openDedicatedWorker(for: database)
                    defer { Task { await worker.close() } }
                    let maxRows = UInt64(maxRowsText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let req = JDBCExportRequest(
                        destPath: destPath,
                        format: exportFormat,
                        tableSchema: schema,
                        tableName: table,
                        sql: nil,
                        maxRows: (maxRows ?? 0) > 0 ? maxRows : nil
                    )
                    let res = try await worker.exportData(req)
                    exportedFileURL = URL(fileURLWithPath: destPath)
                    let kb = ByteCountFormatter.string(fromByteCount: res.bytesWritten, countStyle: .file)
                    summaryMessage = WorkbenchLocalization.string("已成功导出 \(res.rowsExported) 行（\(kb)）。", locale: locale)

                case let .exportSQL(database, sql):
                    let worker = try await session.openDedicatedWorker(for: database)
                    defer { Task { await worker.close() } }
                    let maxRows = UInt64(maxRowsText.trimmingCharacters(in: .whitespacesAndNewlines))
                    let req = JDBCExportRequest(
                        destPath: destPath,
                        format: exportFormat,
                        tableSchema: nil,
                        tableName: nil,
                        sql: sql,
                        maxRows: (maxRows ?? 0) > 0 ? maxRows : nil
                    )
                    let res = try await worker.exportData(req)
                    exportedFileURL = URL(fileURLWithPath: destPath)
                    let kb = ByteCountFormatter.string(fromByteCount: res.bytesWritten, countStyle: .file)
                    summaryMessage = WorkbenchLocalization.string("已成功导出 \(res.rowsExported) 行（\(kb)）。", locale: locale)

                case let .importTable(database, schema, table):
                    let worker = try await session.openDedicatedWorker(for: database)
                    defer { Task { await worker.close() } }
                    let tokens = nullTokensText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let req = JDBCImportRequest(
                        filePath: sourcePath,
                        format: importFormat,
                        schema: schema,
                        table: table,
                        hasHeader: hasHeader,
                        nullTokens: tokens
                    )
                    let res = try await worker.importData(req)
                    summaryMessage = WorkbenchLocalization.string("已成功导入 \(res.rowsImported) 行记录。", locale: locale)
                    try? await session.reloadDatabaseBranchSynchronously(in: database)

                case let .runSQLFile(database):
                    let worker = try await session.openDedicatedWorker(for: database)
                    defer { Task { await worker.close() } }
                    let res = try await worker.runSQLFile(path: sourcePath, continueOnError: continueOnError)
                    scriptSummary = res
                    try? await session.reloadDatabaseBranchSynchronously(in: database)
                }
            } catch {
                errorMessage = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription
            }
        }
    }
}
