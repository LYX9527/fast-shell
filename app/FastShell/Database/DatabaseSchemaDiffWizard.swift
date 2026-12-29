import AppKit
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct DatabaseSchemaDiffWizard: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var session: DatabaseSessionModel
    @ObservedObject var catalog: DatabaseWorkbenchModel
    let sourceDatabase: String

    @State private var sourceSchema = ""
    @State private var targetProfileID: UUID?
    @State private var targetDatabase = ""
    @State private var targetSchema = ""
    @State private var targetPasswordOverride = ""
    @State private var comparing = false
    @State private var diffResult: JDBCDiffSchemasResponse?
    @State private var errorMessage: String?
    @State private var statusNote: String?

    private enum DiffTab: String, CaseIterable {
        case summary, forwardSQL, rollbackSQL
        var title: LocalizedStringResource {
            switch self {
            case .summary: "结构差异总览"
            case .forwardSQL: "正向迁移 SQL (Forward)"
            case .rollbackSQL: "回滚脚本 (Rollback)"
            }
        }
    }
    @State private var activeTab: DiffTab = .summary

    private var eligibleTargets: [JDBCProfile] {
        catalog.profiles.filter { $0.engine != .sqlite && $0.engine != .clickHouse }
    }

    private var targetChoices: [(UUID?, String)] {
        [(nil, WorkbenchLocalization.string("当前连接同实例其他库 / Schema", locale: locale))]
            + eligibleTargets.map { (Optional($0.id), "\($0.name) (\($0.engine.rawValue) · \($0.address))") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.swap").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("跨环境 Schema 结构对比与迁移脚本向导").font(.system(size: 15, weight: .semibold))
                    Text("对比 DEV / STAGING / PROD 表结构、字段类型、索引与外键差异（支持跨 SSH 跳板自动 SOCKS5 隧道），生成正向同步与回滚 SQL。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                GridRow {
                    Text("源库 (Source)").font(.system(size: 11.5, weight: .semibold))
                    HStack(spacing: 8) {
                        Text(verbatim: "\(session.profile?.name ?? "") › \(sourceDatabase)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(PanelPalette.accent)
                        Spacer()
                        Text("源 Schema").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                        WorkbenchField(label: "Source Schema", text: $sourceSchema, placeholder: "public / dbo / 默认")
                            .frame(width: 150)
                    }
                }
                GridRow {
                    Text("目标连接").font(.system(size: 11.5, weight: .semibold))
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("目标数据库连接", locale: locale),
                        selection: $targetProfileID,
                        choices: targetChoices
                    )
                }
                GridRow {
                    Text("目标库 / Schema").font(.system(size: 11.5, weight: .semibold))
                    HStack(spacing: 8) {
                        WorkbenchField(label: WorkbenchLocalization.string("目标数据库名", locale: locale), text: $targetDatabase, placeholder: "target_database")
                        WorkbenchField(label: WorkbenchLocalization.string("目标 Schema", locale: locale), text: $targetSchema, placeholder: "public / dbo / 默认")
                            .frame(width: 150)
                        if targetProfileID != nil {
                            WorkbenchField(
                                label: WorkbenchLocalization.string("目标密码 (已保存可留空)", locale: locale),
                                text: $targetPasswordOverride,
                                placeholder: WorkbenchLocalization.string("已保存密码可留空", locale: locale),
                                secure: true
                            )
                            .frame(width: 160)
                        }
                        WorkbenchAction(comparing ? "正在对比…" : "开始结构对比", primary: true) {
                            runComparison()
                        }
                        .disabled(comparing || targetDatabase.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }

            if comparing { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            } else if let statusNote {
                Text(verbatim: statusNote).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            if let res = diffResult {
                WorkbenchSegmentedTabs(
                    selection: $activeTab,
                    items: DiffTab.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )

                switch activeTab {
                case .summary:
                    diffSummaryView(res)
                case .forwardSQL:
                    sqlPreviewBox(res.forwardSql, emptyHint: "源库与目标库结构一致，无需生成正向迁移 SQL。")
                case .rollbackSQL:
                    sqlPreviewBox(res.rollbackSql, emptyHint: "无回滚 SQL。")
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "square.split.2x1").font(.system(size: 24)).foregroundStyle(PanelPalette.muted)
                    Text("选择目标环境连接与目标数据库名，点击「开始结构对比」。")
                        .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            }

            WorkbenchFormActions {
                if let res = diffResult, !res.forwardSql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    WorkbenchAction("复制正向迁移 SQL") {
                        NSPasteboard.general.clearContents()
                        _ = NSPasteboard.general.setString(res.forwardSql, forType: .string)
                        statusNote = WorkbenchLocalization.string("已复制正向迁移 SQL 到剪贴板。", locale: locale)
                    }
                    WorkbenchAction("导出迁移脚本 (.sql)…") {
                        exportSQL(res.forwardSql)
                    }
                    if targetProfileID == nil {
                        WorkbenchAction("在目标库查询页打开审阅") {
                            session.openSQLInQueryTab(res.forwardSql, title: "Schema Sync -> \(targetDatabase)", in: targetDatabase, createNew: true)
                            dismiss()
                        }
                    }
                }
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 860, height: 560)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            let defaultSchema = session.branches[sourceDatabase]?.items.first(where: { !$0.schema.isEmpty })?.schema ?? ""
            sourceSchema = defaultSchema
            targetSchema = defaultSchema
            if let otherDB = session.databases.first(where: { $0 != sourceDatabase }) {
                targetDatabase = otherDB
            }
        }
        .onChange(of: targetProfileID) { _, newID in
            if let newID, let p = catalog.profiles.first(where: { $0.id == newID }), !p.database.isEmpty {
                targetDatabase = p.database
            }
        }
    }

    private func diffSummaryView(_ res: JDBCDiffSchemasResponse) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    statPill("仅在源库 (待新建表): \(res.onlyInSource.count)", color: PanelPalette.good)
                    statPill("仅在目标库 (多余表): \(res.onlyInTarget.count)", color: PanelPalette.error)
                    statPill("结构差异表: \(res.modifiedTables.count)", color: PanelPalette.warning)
                }
                if res.onlyInSource.isEmpty && res.onlyInTarget.isEmpty && res.modifiedTables.isEmpty {
                    Label("两个环境的表结构、字段、索引和外键 100% 一致！", systemImage: "checkmark.seal.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PanelPalette.good)
                        .padding(12)
                }
                ForEach(res.onlyInSource, id: \.self) { t in
                    HStack {
                        Text(verbatim: "+ CREATE TABLE \(t)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.good)
                        Spacer()
                    }.padding(7).background(PanelPalette.good.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                }
                ForEach(res.onlyInTarget, id: \.self) { t in
                    HStack {
                        Text(verbatim: "- EXTRA IN TARGET: \(t)").font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(PanelPalette.error)
                        Spacer()
                    }.padding(7).background(PanelPalette.error.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                }
                ForEach(res.modifiedTables) { mod in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "~ TABLE \(mod.table)")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(PanelPalette.warning)
                        ForEach(mod.addedColumns) { col in
                            Text(verbatim: "  + COLUMN \(col.name) \(col.dataType)")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.good)
                        }
                        ForEach(mod.removedColumns) { col in
                            Text(verbatim: "  - COLUMN \(col.name) \(col.dataType)")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.error)
                        }
                        ForEach(mod.modifiedColumns) { col in
                            Text(verbatim: "  Δ COLUMN \(col.name): \(col.targetType) → \(col.sourceType)")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.accent)
                        }
                        ForEach(mod.addedIndexes) { idx in
                            Text(verbatim: "  + INDEX \(idx.name) (\(idx.columns.joined(separator: ", ")))")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.good)
                        }
                        ForEach(mod.removedIndexes) { idx in
                            Text(verbatim: "  - INDEX \(idx.name)")
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.error)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
    }

    private func statPill(_ text: LocalizedStringResource, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func sqlPreviewBox(_ sql: String, emptyHint: LocalizedStringResource) -> some View {
        ScrollView {
            if sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(emptyHint).font(.system(size: 12)).foregroundStyle(PanelPalette.muted).padding(14)
            } else {
                Text(verbatim: sql)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
    }

    private func runComparison() {
        let tgtDB = targetDatabase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comparing, !tgtDB.isEmpty else { return }
        comparing = true
        errorMessage = nil
        statusNote = nil

        Task {
            var socksLease: SSHTunnelBroker.DynamicSOCKS5Lease?
            defer {
                socksLease?.release()
                comparing = false
            }
            do {
                var targetConn: JDBCDiffTargetConn?
                if let targetID = targetProfileID,
                   let targetProfile = catalog.profiles.first(where: { $0.id == targetID }) {
                    let pwd = try await catalog.resolvePassword(targetProfile, entered: targetPasswordOverride)
                    var socksAddr: String?
                    if let sshID = targetProfile.sshProfileID {
                        let lease = try await SSHTunnelBroker.shared.acquireDynamicSOCKS5(
                            sshProfileID: sshID,
                            label: "SchemaDiff · \(targetProfile.name)"
                        )
                        socksLease = lease
                        socksAddr = lease.proxyAddress
                    }
                    let caPEM: String? = targetProfile.trustedCA.map { der in
                        "-----BEGIN CERTIFICATE-----\n"
                            + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
                            + "\n-----END CERTIFICATE-----\n"
                    }
                    targetConn = JDBCDiffTargetConn(
                        dialect: targetProfile.engine.rawValue,
                        host: targetProfile.host,
                        port: targetProfile.port,
                        user: targetProfile.user,
                        password: pwd,
                        database: tgtDB,
                        tlsMode: UInt8(targetProfile.tls.rawValue),
                        caPem: caPEM,
                        tlsServerName: targetProfile.host,
                        socks5Proxy: socksAddr
                    )
                }
                let worker = try await session.openDedicatedWorker(for: sourceDatabase)
                defer { Task { await worker.close() } }
                let req = JDBCDiffSchemasRequest(
                    sourceDatabase: sourceDatabase,
                    sourceSchema: sourceSchema.trimmingCharacters(in: .whitespaces),
                    targetConn: targetConn,
                    targetDatabase: tgtDB,
                    targetSchema: targetSchema.trimmingCharacters(in: .whitespaces)
                )
                diffResult = try await worker.diffSchemas(req)
            } catch {
                guard !isWorkbenchCancellation(error) else { return }
                errorMessage = (error as? JDBCError)?.workbenchDescription(locale: locale) ?? error.localizedDescription
            }
        }
    }

    private func exportSQL(_ sql: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "schema-migration-\(sourceDatabase)-to-\(targetDatabase).sql"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(sql.utf8).write(to: url, options: .atomic)
        statusNote = WorkbenchLocalization.string("已导出迁移脚本：\(url.lastPathComponent)", locale: locale)
    }
}
