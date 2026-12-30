import AppKit
import SwiftUI
import WorkbenchConnectors

enum DriverCategory: String, CaseIterable, Identifiable {
    case database, messaging

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .database: "数据库"
        case .messaging: "消息服务"
        }
    }
}

struct DriverCenter: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    @EnvironmentObject private var model: DatabaseWorkbenchModel
    @Binding var category: DriverCategory
    let back: @MainActor () -> Void
    private enum Removal { case sql, kafka, mongo, duckdb }
    @State private var removal: Removal?

    var body: some View {
        ScrollView {
            content.frame(maxWidth: 680, alignment: .leading).padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .task { await model.refreshManagedDrivers() }
        .workbenchConfirm(
            item: $removal,
            title: { _ in localized("卸载已安装插件？") },
            message: { component in
                switch component {
                case .sql:
                    localized("卸载关系型数据库插件后，已保存的数据库连接配置和凭据均会保留，之后可随时重新安装。")
                case .kafka:
                    localized("卸载 Kafka 消息插件后，已保存的连接配置会保留，之后可随时重新安装。")
                case .mongo:
                    localized("卸载 MongoDB 插件后，已保存的连接配置和凭据均会保留，之后可随时重新安装。")
                case .duckdb:
                    localized("卸载 DuckDB 跨源联邦 SQL 插件后，联邦 SQL 分析台将不可用，之后可随时重新安装或导入离线包。")
                }
            },
            confirmTitle: { _ in localized("卸载") },
            cancelTitle: localized("取消"),
            destructive: true
        ) { component in
            Task {
                switch component {
                case .sql: await model.uninstallSQLPlugin()
                case .kafka: await model.uninstallKafkaDriver()
                case .mongo: await model.uninstallMongoPlugin()
                case .duckdb: await model.uninstallDuckDBPlugin()
                }
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("插件管理").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                WorkbenchAction("返回", compact: true, action: back)
            }
            Text("按需管理数据库与消息组件插件。内置组件可直接连接，扩展插件安装后立即生效。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
            HStack(spacing: 8) {
                categorySelector
                Spacer(minLength: 8)
                if !model.updatablePlugins.isEmpty {
                    WorkbenchAction("一键更新全部", primary: true, compact: true) {
                        Task { await model.upgradeAllPlugins() }
                    }
                    .disabled(!model.canUpgradeAllPlugins)
                }
                WorkbenchAction("检查插件更新", compact: true) {
                    Task { await model.checkPluginUpdates() }
                }
                .disabled(model.installing != nil || model.checkingPluginUpdates)
            }
            categoryContents
            if let installing = model.installing {
                pluginTransferSection(installing: installing)
            } else if model.checkingPluginUpdates {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("正在检查插件更新…").font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                }
            }
            if let failure = model.driverFailure {
                Text(failure).font(.system(size: 12)).foregroundStyle(PanelPalette.error)
            }
            HStack(spacing: 8) {
                WorkbenchAction("重新检查", compact: true) { Task { await model.refreshManagedDrivers() } }
                    .disabled(model.installing != nil || model.checkingPluginUpdates)
            }
        }
    }

    private func pluginTransferSection(installing: String) -> some View {
        let progress = model.pluginDownloadProgress
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("正在处理 \(installing)…").font(.system(size: 12)).foregroundStyle(PanelPalette.accent)
                Spacer(minLength: 8)
                if let progress {
                    Text(verbatim: SoftwareUpdateView.formatByteProgress(
                        downloaded: progress.downloadedBytes,
                        total: progress.totalBytes
                    ))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PanelPalette.muted)
                }
            }
            if let fraction = progress?.fraction {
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
                WorkbenchActivityLine()
            }
        }
    }

    private var categorySelector: some View {
        HStack(spacing: 2) {
            ForEach(DriverCategory.allCases) { item in
                let selected = category == item
                Button { category = item } label: {
                    Text(item.title).font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 23)
                }
                .buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted,
                                            fill: selected ? PanelPalette.selected : .clear))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).frame(maxWidth: 260)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("插件分类")
    }

    private var categoryContents: some View {
        VStack(spacing: 0) {
            switch category {
            case .database:
                managedPluginRow(
                    plugin: .sql,
                    status: model.sqlPlugin,
                    symbol: "cylinder.split.1x2",
                    canUninstall: model.canUninstallSQLPlugin,
                    inUse: model.sqlInUseNow,
                    inUseLabel: "数据库正在使用",
                    onInstall: { await model.installSQLPlugin() },
                    onRemove: { removal = .sql }
                )
                DatabaseRule()
                managedPluginRow(
                    plugin: .mongo,
                    status: model.mongoPlugin,
                    symbol: "leaf.circle",
                    brandKey: "mongodb",
                    canUninstall: model.canUninstallMongo,
                    inUse: model.mongoInUseNow,
                    inUseLabel: "MongoDB 正在使用",
                    onInstall: { await model.installMongoPlugin() },
                    onRemove: { removal = .mongo }
                )
                DatabaseRule()
                managedPluginRow(
                    plugin: .duckdb,
                    status: model.duckdbPlugin,
                    symbol: "cylinder.split.1x2.fill",
                    brandKey: "duckdb",
                    canUninstall: model.canUninstallDuckDB,
                    inUse: model.duckdbInUseNow,
                    inUseLabel: "DuckDB 会话正在使用",
                    onInstall: { await model.installDuckDBPlugin() },
                    onRemove: { removal = .duckdb }
                )
                DatabaseRule()
                builtInEngineRow(.sqlite, detail: "支持本地 SQLite 数据库文件浏览、DDL 查看，默认只读保护并可按需切换读写编辑。")
                DatabaseRule()
                builtInEngineRow(.clickHouse, detail: "通过 HTTP(S) 接口连接 ClickHouse，支持表浏览、SQL 查询、自定义 CA 与 DDL 查看。")
                DatabaseRule()
                builtInServiceRow(.redis, detail: "支持键值扫描、常见数据类型查看与编辑、TTL 管理及命令控制台。")
            case .messaging:
                managedPluginRow(
                    plugin: .kafka,
                    status: model.kafkaDriver,
                    symbol: ServiceKind.kafka.symbol,
                    brandKey: "kafka",
                    canUninstall: model.canUninstallKafka,
                    inUse: model.kafkaInUseNow,
                    inUseLabel: "Kafka 正在使用",
                    onInstall: { await model.installKafkaDriver() },
                    onRemove: { removal = .kafka }
                )
                DatabaseRule()
                builtInServiceRow(.mqtt, detail: "支持 MQTT 3.1 / 3.1.1 / 5.0 消息订阅、发布与会话筛选。")
            }
        }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
    }

    private func managedPluginRow(
        plugin: NativePluginID,
        status: JDBCDriverStore.Status?,
        symbol: String,
        brandKey: String? = nil,
        canUninstall: Bool,
        inUse: Bool,
        inUseLabel: LocalizedStringResource,
        onInstall: @escaping @MainActor () async -> Void,
        onRemove: @escaping @MainActor () -> Void
    ) -> some View {
        let hasUpdate = model.hasPluginUpdate(plugin)
        let targetVer = model.availablePluginVersions[plugin]
        return driverRow(
            title: plugin.title(locale: locale),
            detail: plugin.summaryDetail,
            symbol: symbol,
            brandKey: brandKey
        ) {
            VStack(alignment: .trailing, spacing: 7) {
                pluginStatusLabel(for: plugin, status: status)
                if status == .missing || status == .invalid {
                    HStack(spacing: 6) {
                        WorkbenchAction("导入离线包…", compact: true) { chooseAndImportPlugin(plugin) }
                            .disabled(model.installing != nil || status == nil || inUse)
                        WorkbenchAction(status == .invalid ? "重新下载" : "下载并安装", primary: true, compact: true) {
                            Task { await onInstall() }
                        }.disabled(model.installing != nil || status == nil || inUse)
                    }
                } else if status == .ready || status == .bundled {
                    HStack(spacing: 6) {
                        if hasUpdate, let targetVer {
                            WorkbenchAction("更新至 v\(targetVer)", primary: true, compact: true) {
                                Task { _ = await model.upgradePlugin(plugin) }
                            }
                            .disabled(!model.canUpgradePlugin(plugin))
                        }
                        WorkbenchAction("导入离线包…", compact: true) { chooseAndImportPlugin(plugin) }
                            .disabled(model.installing != nil || inUse)
                        if status == .ready {
                            WorkbenchAction("卸载…", compact: true, action: onRemove)
                                .disabled(!canUninstall)
                        }
                    }
                    if inUse { statusLabel(inUseLabel, color: PanelPalette.muted) }
                }
            }
        }
    }

    private func chooseAndImportPlugin(_ target: NativePluginID) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = localized("导入")
        panel.message = localized("选择 \(target.title(locale: locale)) 安装包")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            switch target {
            case .sql: await model.importSQLPluginArchive(from: url)
            case .kafka: await model.importKafkaPluginArchive(from: url)
            case .mongo: await model.importMongoPluginArchive(from: url)
            case .duckdb: await model.importDuckDBPluginArchive(from: url)
            }
        }
    }

    private func builtInEngineRow(_ engine: JDBCEngine, detail: LocalizedStringResource) -> some View {
        driverRow(title: engine.title(locale: locale), detail: detail, symbol: engine.symbol, brandKey: engine.brandIconKey) {
            statusLabel("内置", color: PanelPalette.good)
        }
    }

    private func builtInServiceRow(_ kind: ServiceKind, detail: LocalizedStringResource) -> some View {
        driverRow(title: kind.title, detail: detail, symbol: kind.symbol, brandKey: kind.brandIconKey) {
            statusLabel("内置", color: PanelPalette.good)
        }
    }

    private func pluginStatusLabel(for plugin: NativePluginID, status: JDBCDriverStore.Status?) -> some View {
        let installedVer = model.installedPluginVersions[plugin]
        let availableVer = model.availablePluginVersions[plugin]
        let hasUpdate = model.hasPluginUpdate(plugin)

        if (status == .ready || status == .bundled), hasUpdate, let installedVer, let availableVer {
            let text = "v\(installedVer) → v\(availableVer) \(localized("可更新"))"
            return Text(verbatim: text)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(PanelPalette.accent)
                .fixedSize()
        }

        let color: Color = switch status {
        case .builtIn, .bundled, .ready: PanelPalette.good
        case .invalid: PanelPalette.error
        default: PanelPalette.muted
        }
        let statusText = status?.title(locale: locale) ?? localized("检查中")
        let labelText: String = if (status == .ready || status == .bundled), let installedVer {
            "v\(installedVer) · \(statusText)"
        } else {
            statusText
        }
        return Text(verbatim: labelText)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(color)
            .fixedSize()
    }

    private func statusLabel(_ title: LocalizedStringResource, color: Color) -> some View {
        Text(title).font(.system(size: 11)).foregroundStyle(color).fixedSize()
    }

    private func driverRow<Controls: View>(title: String, detail: LocalizedStringResource, symbol: String, brandKey: String? = nil, @ViewBuilder controls: () -> Controls) -> some View {
        let identity = HStack(alignment: .top, spacing: 9) {
            if let brandKey {
                VendorBrandIcon(brandKey, size: 18).frame(width: 20, alignment: .center).padding(.top, 1)
            } else {
                Image(systemName: symbol).foregroundStyle(PanelPalette.accent).frame(width: 20).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        let actions = controls()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { identity; Spacer(minLength: 12); actions }
            VStack(alignment: .leading, spacing: 8) { identity; actions.frame(maxWidth: .infinity, alignment: .trailing) }
        }.padding(.horizontal, 11).padding(.vertical, 9).frame(minHeight: 50)
    }
}
