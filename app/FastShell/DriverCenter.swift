import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors

enum DriverCategory: String, CaseIterable, Identifiable {
    case database, messaging, runtime

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .database: "数据库"
        case .messaging: "消息服务"
        case .runtime: "共享运行时"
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
    private enum Removal { case jdbc(JDBCEngine?), kafka }
    @State private var removal: Removal?
    @State private var pendingImport: JDBCEngine?
    @State private var pickerEngine: JDBCEngine?
    @State private var pickingJar = false
    @State private var importing: JDBCEngine?
    @State private var importFailure: String?

    var body: some View {
        ScrollView {
            content.frame(maxWidth: 680, alignment: .leading).padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .task { await model.refreshManagedDrivers() }
        .alert("卸载已安装组件？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { component in
            Button("卸载", role: .destructive) {
                Task {
                    switch component {
                    case .kafka: await model.uninstallKafkaDriver()
                    case let .jdbc(engine): await model.changeDriver(engine, remove: true)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { component in
            switch component {
            case .kafka: Text("只卸载 FastShell 下载的 Kafka 驱动。共享 Java、数据库驱动和已保存的连接均会保留。之后可按需重新安装。")
            case let .jdbc(engine?): Text("移除 \(engine.title) 不会删除连接配置或数据库文件。")
            case .jdbc(nil): Text("数据库和 Kafka 共用 Java 运行时。移除后需重新安装才能连接，不会删除连接配置或数据。")
            }
        }
        .alert("信任此 JDBC 驱动？", isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
               presenting: pendingImport) { engine in
            Button("选择 JAR…") { pickerEngine = engine; pickingJar = true }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("JDBC 驱动是可执行代码。连接时它会以你的用户权限运行，可以读取你能访问的文件、接触数据库凭据，并访问网络。请只选择从数据库厂商获取且已自行核验的 JAR。FastShell 记录文件大小和 SHA-256 来检测后续修改，不验证发布者身份。")
        }
        .fileImporter(isPresented: $pickingJar, allowedContentTypes: [UTType(filenameExtension: "jar") ?? .data]) { result in
            guard let engine = pickerEngine else { return }
            pickerEngine = nil
            guard case let .success(file) = result else { return }
            importJar(file, for: engine)
        }
    }

    private func importJar(_ file: URL, for engine: JDBCEngine) {
        guard importing == nil, model.canRemoveDriver(engine) else {
            importFailure = localized("请先断开数据库连接并等待驱动操作完成，再导入 JAR。")
            return
        }
        importing = engine
        importFailure = nil
        Task {
            defer { importing = nil }
            do { try await model.drivers.importDriver(engine, from: file) }
            catch let error as JDBCError { importFailure = error.workbenchDescription(locale: locale) }
            catch { importFailure = localized("无法导入 JDBC 驱动。请检查文件权限和本机存储空间。") }
            await model.refreshDrivers()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("驱动管理").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                WorkbenchAction("返回", compact: true, action: back)
            }
            Text("打开此页只检查本机。仅在点击安装时下载，安装前会校验完整性。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
            categorySelector
            if let importing {
                Text("正在导入 \(importing.title)…").font(.system(size: 12)).foregroundStyle(PanelPalette.accent)
                WorkbenchActivityLine()
            }
            if let importFailure { Text(importFailure).font(.system(size: 12)).foregroundStyle(PanelPalette.error) }
            if category == .database {
                Text("JDBC 驱动需要「共享运行时」中的 Java；Redis 无需安装。")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            categoryContents
            if let installing = model.installing {
                Text("正在处理 \(installing)…").font(.system(size: 12)).foregroundStyle(PanelPalette.accent)
                WorkbenchActivityLine()
            }
            if let failure = model.driverFailure { Text(failure).font(.system(size: 12)).foregroundStyle(PanelPalette.error) }
            WorkbenchAction("重新检查", compact: true) { Task { await model.refreshManagedDrivers() } }
                .disabled(model.installing != nil)
        }
    }

    private var categorySelector: some View {
        HStack(spacing: 2) {
            ForEach(DriverCategory.allCases) { item in
                let selected = category == item
                Button { category = item } label: {
                    Text(item.title).font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: 23)
                }
                .buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted,
                                            fill: selected ? PanelPalette.selected : .clear))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).frame(maxWidth: 360)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("驱动分类")
    }

    private var categoryContents: some View {
        VStack(spacing: 0) {
            switch category {
            case .database:
                ForEach(JDBCEngine.allCases) { engine in
                    if engine.requiresLocalDriver { localJdbcRow(engine) }
                    else { jdbcRow(engine, title: engine.title, detail: "\(engine.version) · Maven Central · \(engine.license)", status: model.statuses[engine]) }
                    DatabaseRule()
                }
                builtInRow(.redis, detail: "使用 macOS 网络框架，无需额外安装。")
            case .messaging:
                kafkaRow
                DatabaseRule()
                builtInRow(.mqtt, detail: "使用 macOS 网络框架，无需额外安装。")
            case .runtime:
                jdbcRow(nil, title: JDBCDriverStore.runtimeName, detail: "数据库 JDBC 与 Kafka 共用 · Eclipse Foundation · Apple Silicon", status: model.runtime)
            }
        }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 7))
    }

    private var kafkaRow: some View {
        driverRow(title: KafkaDriverStore.title, detail: "\(KafkaDriverStore.version) · Maven Central · Apache 2.0\n缺少共享 Java 运行时时，会随 Kafka 一起按需安装。", symbol: ServiceKind.kafka.symbol) {
            VStack(alignment: .trailing, spacing: 7) {
                if model.kafkaDriver == .ready, let runtime = model.runtime, runtime != .ready {
                    statusLabel("缺少可用的 Java 运行时", color: PanelPalette.warning)
                } else { driverStatus(model.kafkaDriver) }
                if !model.kafkaReady {
                    WorkbenchAction(model.kafkaDriver == .invalid ? "重新下载" : model.kafkaDriver == .ready ? "安装运行时" : "下载并安装",
                                    primary: true, compact: true) { Task { await model.installKafkaDriver() } }
                        .disabled(model.installing != nil || model.kafkaDriver == nil || model.runtime == nil || model.kafkaInUseNow)
                }
                if model.kafkaDriver == .ready || model.kafkaDriver == .invalid {
                    WorkbenchAction("卸载…", compact: true) { removal = .kafka }.disabled(!model.canUninstallKafka)
                    if model.kafkaInUseNow { statusLabel("Kafka 正在使用", color: PanelPalette.muted) }
                }
            }
        }
    }

    private func builtInRow(_ kind: ServiceKind, detail: LocalizedStringResource) -> some View {
        driverRow(title: kind.title, detail: detail, symbol: kind.symbol) {
            statusLabel("内置 · 无需下载", color: PanelPalette.good)
        }
    }

    private func localJdbcRow(_ engine: JDBCEngine) -> some View {
        let status = model.statuses[engine]
        return driverRow(title: engine.title, detail: engine.localDriverDetail, symbol: engine.symbol) {
            VStack(alignment: .trailing, spacing: 7) {
                driverStatus(status)
                if status == .missing {
                    WorkbenchAction("导入 JAR…", primary: true, compact: true) { pendingImport = engine }
                        .disabled(importing != nil || model.runtime != .ready || !model.canRemoveDriver(engine))
                    if model.runtime != .ready { statusLabel("请先安装共享 Java 运行时", color: PanelPalette.muted) }
                } else if status == .ready || status == .invalid {
                    WorkbenchAction("移除…", compact: true) { removal = .jdbc(engine) }
                        .disabled(importing != nil || !model.canRemoveDriver(engine))
                }
            }
        }
    }

    private func jdbcRow(_ engine: JDBCEngine?, title: String, detail: LocalizedStringResource, status: JDBCDriverStore.Status?) -> some View {
        driverRow(title: title, detail: detail, symbol: engine?.symbol ?? "cpu") {
            VStack(alignment: .trailing, spacing: 7) {
                driverStatus(status)
                if status == .ready {
                    WorkbenchAction("移除…", compact: true) { removal = .jdbc(engine) }.disabled(!model.canRemoveDriver(engine))
                } else {
                    WorkbenchAction(status == .invalid ? "重新下载" : "下载并安装", primary: status == .missing, compact: true) {
                        Task { await model.changeDriver(engine) }
                    }.disabled(model.installing != nil || status == nil)
                }
            }
        }
    }

    private func driverStatus(_ status: JDBCDriverStore.Status?) -> some View {
        Text(verbatim: status?.title ?? localized("检查中"))
            .font(.system(size: 11))
            .foregroundStyle(status == .ready ? PanelPalette.good : status == .invalid ? PanelPalette.error : PanelPalette.muted)
            .fixedSize()
    }

    private func statusLabel(_ title: LocalizedStringResource, color: Color) -> some View {
        Text(title).font(.system(size: 11)).foregroundStyle(color).fixedSize()
    }

    private func driverRow<Controls: View>(title: String, detail: LocalizedStringResource, symbol: String, @ViewBuilder controls: () -> Controls) -> some View {
        let identity = HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).foregroundStyle(PanelPalette.accent).frame(width: 20).accessibilityHidden(true)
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
