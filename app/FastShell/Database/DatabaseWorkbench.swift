import SwiftUI
import WorkbenchConnectors

@MainActor final class DatabaseWorkbenchModel: ObservableObject {
    struct PluginDownloadProgress: Equatable, Sendable {
        let plugin: NativePluginID
        let downloadedBytes: Int64
        let totalBytes: Int64?

        var fraction: Double? {
            guard let totalBytes, totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
        }
    }

    private struct TunnelKey: Hashable {
        let sshSession: UInt64
        let remoteHost: String
        let remotePort: UInt16
    }

    private struct SharedTunnel {
        let sshSession: UInt64
        let ruleID: Int32
        let localPort: UInt16
        var leases: Int
    }

    let drivers = JDBCDriverStore()
    private let store = JDBCProfiles()
    private weak var sshWorkspace: WorkspaceModel?
    private var activeTunnels: [TunnelKey: SharedTunnel] = [:]

    @Published private(set) var profiles: [JDBCProfile] = []
    @Published private(set) var sshHosts: [ConnectionProfile] = []
    @Published private(set) var sqlPlugin: JDBCDriverStore.Status?
    @Published private(set) var statuses: [JDBCEngine: JDBCDriverStore.Status] = [:]
    @Published private(set) var kafkaDriver: JDBCDriverStore.Status?
    @Published private(set) var mongoPlugin: JDBCDriverStore.Status?
    @Published private(set) var duckdbPlugin: JDBCDriverStore.Status?
    @Published private(set) var installedPluginVersions: [NativePluginID: String] = [:]
    @Published private(set) var availablePluginVersions: [NativePluginID: String] = [:]
    @Published private(set) var checkingPluginUpdates = false
    @Published private(set) var pluginDownloadProgress: PluginDownloadProgress?
    @Published private(set) var loadingFailure: String?
    @Published private(set) var installing: String?
    @Published private(set) var driverFailure: String?
    @Published private var inUse: Set<UUID> = []
    @Published private var kafkaInUse: Set<UUID> = []
    @Published private var mongoInUse: Set<UUID> = []
    @Published private var testing = 0
    @Published private(set) var isLoaded = false
    private var loaded = false

    func bindSSHWorkspace(_ workspace: WorkspaceModel) {
        self.sshWorkspace = workspace
        Task { await refreshSSHHosts() }
    }

    func refreshSSHHosts() async {
        guard let sshWorkspace else { return }
        if let list = try? await sshWorkspace.store.profiles() {
            sshHosts = list
        }
    }

    func sshHostName(for id: UUID?) -> String? {
        guard let id else { return nil }
        return sshHosts.first(where: { $0.id == id })?.name
    }

    func pluginStatus(for plugin: NativePluginID) -> JDBCDriverStore.Status? {
        switch plugin {
        case .sql: sqlPlugin
        case .kafka: kafkaDriver
        case .mongo: mongoPlugin
        case .duckdb: duckdbPlugin
        }
    }

    func isPluginInUse(_ plugin: NativePluginID) -> Bool {
        switch plugin {
        case .sql: sqlInUseNow
        case .kafka: kafkaInUseNow
        case .mongo: mongoInUseNow
        case .duckdb: duckdbInUseNow
        }
    }

    func hasPluginUpdate(_ plugin: NativePluginID) -> Bool {
        guard pluginStatus(for: plugin)?.isAvailable == true,
              let currentRaw = installedPluginVersions[plugin],
              let latestRaw = availablePluginVersions[plugin],
              let current = UpdateVersion.comparable(currentRaw),
              let latest = UpdateVersion.comparable(latestRaw) else {
            return false
        }
        return latest > current
    }

    var updatablePlugins: [NativePluginID] {
        NativePluginID.allCases.filter { hasPluginUpdate($0) }
    }

    func canUpgradePlugin(_ plugin: NativePluginID) -> Bool {
        hasPluginUpdate(plugin) && installing == nil && !isPluginInUse(plugin)
    }

    var canUpgradeAllPlugins: Bool {
        installing == nil && updatablePlugins.contains(where: { !isPluginInUse($0) })
    }

    var kafkaReady: Bool { kafkaDriver?.isAvailable == true }
    var kafkaBusy: Bool { installing == NativePluginID.kafka.title }
    var sqlBusy: Bool { installing == NativePluginID.sql.title }
    var sqlInUseNow: Bool { !inUse.isEmpty || testing > 0 }
    var canUninstallSQLPlugin: Bool {
        (sqlPlugin == .ready || sqlPlugin == .invalid) && installing == nil && !sqlInUseNow
    }

    func beginKafkaUse(_ id: UUID) -> Bool {
        guard !kafkaBusy else { return false }
        kafkaInUse.insert(id)
        return true
    }

    func endKafkaUse(_ id: UUID) { kafkaInUse.remove(id) }

    var kafkaInUseNow: Bool { !kafkaInUse.isEmpty }
    var canUninstallKafka: Bool { (kafkaDriver == .ready || kafkaDriver == .invalid) && installing == nil && !kafkaInUseNow }

    var mongoReady: Bool { mongoPlugin?.isAvailable == true }
    var mongoBusy: Bool { installing == NativePluginID.mongo.title }
    var mongoInUseNow: Bool { !mongoInUse.isEmpty }
    var canUninstallMongo: Bool { (mongoPlugin == .ready || mongoPlugin == .invalid) && installing == nil && !mongoInUseNow }

    func beginMongoUse(_ id: UUID) -> Bool {
        guard !mongoBusy else { return false }
        mongoInUse.insert(id)
        return true
    }

    func endMongoUse(_ id: UUID) { mongoInUse.remove(id) }

    var duckdbReady: Bool { duckdbPlugin?.isAvailable == true }
    var duckdbInUseNow: Bool { FederatedFileSQLCoordinator.shared.activeEngineIfMounted != nil }
    var canUninstallDuckDB: Bool { (duckdbPlugin == .ready || duckdbPlugin == .invalid) && installing == nil && !duckdbInUseNow }

    private func makeProgressHandler(for plugin: NativePluginID) -> NativePluginDownload.ProgressHandler {
        { [weak self] downloaded, total in
            Task { @MainActor [weak self] in
                guard let self, self.installing != nil else { return }
                self.pluginDownloadProgress = PluginDownloadProgress(
                    plugin: plugin,
                    downloadedBytes: downloaded,
                    totalBytes: total
                )
            }
        }
    }

    private func refreshInstalledVersions() {
        installedPluginVersions = drivers.allInstalledPluginVersions()
    }

    func refreshDuckDBPlugin() async {
        duckdbPlugin = (try? await drivers.pluginStatus(.duckdb)) ?? .invalid
        refreshInstalledVersions()
    }

    @discardableResult
    func installDuckDBPlugin() async -> Bool {
        await performPluginDownload(.duckdb, allowOverwrite: false)
    }

    @discardableResult
    func importDuckDBPluginArchive(from url: URL) async -> Bool {
        guard installing == nil else { return false }
        installing = NativePluginID.duckdb.title
        driverFailure = nil
        defer { installing = nil }
        do {
            try await drivers.importPluginArchive(.duckdb, from: url)
        } catch let error as JDBCError {
            driverFailure = error.workbenchDescription()
        } catch {
            driverFailure = WorkbenchLocalization.string("未能导入 DuckDB 插件包。")
        }
        await refreshDuckDBPlugin()
        FederatedFileSQLCoordinator.shared.refreshPluginStatus()
        return duckdbReady
    }

    func uninstallDuckDBPlugin() async {
        guard installing == nil else { driverFailure = WorkbenchLocalization.string("请等待正在处理的插件操作完成。"); return }
        guard !duckdbInUseNow else { driverFailure = WorkbenchLocalization.string("请先在联邦 SQL 分析台结束并释放 DuckDB 会话，再卸载插件。"); return }
        installing = NativePluginID.duckdb.title
        driverFailure = nil
        defer { installing = nil }
        do { try await drivers.removePlugin(.duckdb) }
        catch let error as JDBCError { driverFailure = error.workbenchDescription() }
        catch { driverFailure = WorkbenchLocalization.string("未能卸载 DuckDB 插件。请检查本机插件目录和权限后重试。") }
        await refreshDuckDBPlugin()
        FederatedFileSQLCoordinator.shared.refreshPluginStatus()
    }

    func uninstallMongoPlugin() async {
        guard installing == nil else { driverFailure = WorkbenchLocalization.string("请等待正在处理的插件操作完成。"); return }
        guard !mongoInUseNow else { driverFailure = WorkbenchLocalization.string("请先断开活跃的 MongoDB 连接，再卸载插件。"); return }
        installing = NativePluginID.mongo.title
        driverFailure = nil
        defer { installing = nil }
        await MongoDaemonPool.shared.shutdown()
        do { try await drivers.removePlugin(.mongo) }
        catch let error as JDBCError { driverFailure = error.workbenchDescription() }
        catch { driverFailure = WorkbenchLocalization.string("未能卸载 MongoDB 插件。请检查本机插件目录和权限后重试。") }
        await refreshMongoDriver()
    }

    func uninstallKafkaDriver() async {
        guard installing == nil else { driverFailure = WorkbenchLocalization.string("请等待正在处理的插件操作完成。"); return }
        guard !kafkaInUseNow else { driverFailure = WorkbenchLocalization.string("请断开 Kafka 连接并等待连接测试完成，再卸载插件。"); return }
        installing = NativePluginID.kafka.title
        driverFailure = nil
        defer { installing = nil }
        do { try await KafkaDriverStore.shared.uninstall() }
        catch {
            driverFailure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能卸载 Kafka 插件。请检查本机插件目录和权限后重试。")
        }
        await refreshKafkaDriver()
    }

    func uninstallSQLPlugin() async {
        guard installing == nil else { driverFailure = WorkbenchLocalization.string("请等待正在处理的插件操作完成。"); return }
        guard !sqlInUseNow else { driverFailure = WorkbenchLocalization.string("请先断开活跃的数据库连接，再卸载插件。"); return }
        installing = NativePluginID.sql.title
        driverFailure = nil
        defer { installing = nil }
        do { try await drivers.removeSQLPlugin() }
        catch let error as JDBCError { driverFailure = error.workbenchDescription() }
        catch { driverFailure = WorkbenchLocalization.string("未能卸载关系型数据库插件。请检查本机插件目录和权限后重试。") }
        await refreshDrivers()
    }

    func ready(_ engine: JDBCEngine) -> Bool {
        if engine.isBuiltInNative { return true }
        return statuses[engine]?.isAvailable == true && !sqlBusy
    }

    func setInUse(_ id: UUID, _ active: Bool) {
        if active { inUse.insert(id) } else { inUse.remove(id) }
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        do { profiles = try await store.load() }
        catch { loadingFailure = WorkbenchLocalization.string("无法读取已保存的数据库连接，未覆盖本地目录。") }
        isLoaded = true
        await refreshDrivers()
        await refreshSSHHosts()
    }

    func refreshDrivers() async {
        do { (sqlPlugin, statuses) = try await drivers.statuses() }
        catch { driverFailure = WorkbenchLocalization.string("无法检查本地插件目录。") }
        refreshInstalledVersions()
    }

    private func refreshKafkaDriver() async {
        kafkaDriver = (try? await KafkaDriverStore.shared.status()) ?? .invalid
        refreshInstalledVersions()
    }

    func refreshMongoDriver() async {
        mongoPlugin = (try? await drivers.pluginStatus(.mongo)) ?? .invalid
        refreshInstalledVersions()
    }

    func refreshKafkaComponents() async {
        await refreshKafkaDriver()
    }

    func refreshManagedDrivers() async {
        async let sqlCheck: Void = refreshDrivers()
        async let kafkaCheck: Void = refreshKafkaDriver()
        async let mongoCheck: Void = refreshMongoDriver()
        async let duckdbCheck: Void = refreshDuckDBPlugin()
        _ = await (sqlCheck, kafkaCheck, mongoCheck, duckdbCheck)
        refreshInstalledVersions()
        if availablePluginVersions.isEmpty {
            await checkPluginUpdates(silent: true)
        }
    }

    func checkPluginUpdates(silent: Bool = false) async {
        guard !checkingPluginUpdates else { return }
        checkingPluginUpdates = true
        if !silent { driverFailure = nil }
        defer { checkingPluginUpdates = false }
        let discovery = await NativePluginDownload.discoverAvailableVersions(forceRefresh: !silent)
        availablePluginVersions = discovery.versions
        refreshInstalledVersions()
        if !silent && !discovery.onlineConfirmed {
            driverFailure = WorkbenchLocalization.string("暂时无法连接 GitHub 检查最新插件版本，请检查网络后重试。")
        }
    }

    @discardableResult
    func upgradePlugin(_ plugin: NativePluginID) async -> Bool {
        await performPluginDownload(plugin, allowOverwrite: true)
    }

    func upgradeAllPlugins() async {
        let targets = updatablePlugins.filter { !isPluginInUse($0) }
        guard !targets.isEmpty, installing == nil else { return }
        for plugin in targets {
            let ok = await performPluginDownload(plugin, allowOverwrite: true)
            if !ok { break }
        }
    }

    @discardableResult
    private func performPluginDownload(_ plugin: NativePluginID, allowOverwrite: Bool) async -> Bool {
        guard installing == nil else { return false }
        if isPluginInUse(plugin) {
            driverFailure = WorkbenchLocalization.string("该插件当前正在使用中，请先断开相关连接后再更新。")
            return false
        }
        installing = plugin.title
        driverFailure = nil
        pluginDownloadProgress = PluginDownloadProgress(plugin: plugin, downloadedBytes: 0, totalBytes: nil)
        defer {
            installing = nil
            pluginDownloadProgress = nil
        }
        do {
            if plugin == .kafka {
                await KafkaDaemonPool.shared.shutdown()
            } else if plugin == .mongo {
                await MongoDaemonPool.shared.shutdown()
            }
            try await drivers.installPlugin(
                plugin,
                allowOverwrite: allowOverwrite,
                onProgress: makeProgressHandler(for: plugin)
            )
        } catch let error as JDBCError {
            driverFailure = error.workbenchDescription()
        } catch {
            switch plugin {
            case .sql:
                driverFailure = WorkbenchLocalization.string("未能安装关系型数据库插件。请检查网络、本机权限或空间。")
            case .kafka:
                driverFailure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能安装 Kafka 插件。请检查网络、本机权限或空间。")
            case .mongo:
                driverFailure = WorkbenchLocalization.string("未能安装 MongoDB 插件。请检查网络、本机权限或空间。")
            case .duckdb:
                driverFailure = WorkbenchLocalization.string("未能安装 DuckDB 插件。请检查网络、本机权限或空间，或使用离线包导入。")
            }
        }
        switch plugin {
        case .sql:
            await refreshDrivers()
            return sqlPlugin?.isAvailable == true && driverFailure == nil
        case .kafka:
            await refreshManagedDrivers()
            return kafkaReady && driverFailure == nil
        case .mongo:
            await refreshMongoDriver()
            return mongoReady && driverFailure == nil
        case .duckdb:
            await refreshDuckDBPlugin()
            FederatedFileSQLCoordinator.shared.refreshPluginStatus()
            return duckdbReady && driverFailure == nil
        }
    }

    @discardableResult
    func installKafkaDriver() async -> Bool {
        await performPluginDownload(.kafka, allowOverwrite: false)
    }

    @discardableResult
    func installSQLPlugin() async -> Bool {
        await performPluginDownload(.sql, allowOverwrite: false)
    }

    @discardableResult
    func importSQLPluginArchive(from url: URL) async -> Bool {
        guard installing == nil else { return false }
        installing = NativePluginID.sql.title
        driverFailure = nil
        defer { installing = nil }
        do {
            try await drivers.importPluginArchive(.sql, from: url)
            await refreshDrivers()
            return sqlPlugin?.isAvailable == true
        } catch let error as JDBCError {
            driverFailure = error.workbenchDescription()
            await refreshDrivers()
            return false
        } catch {
            driverFailure = WorkbenchLocalization.string("未能导入关系型数据库插件包。")
            await refreshDrivers()
            return false
        }
    }

    @discardableResult
    func importKafkaPluginArchive(from url: URL) async -> Bool {
        guard installing == nil else { return false }
        installing = NativePluginID.kafka.title
        driverFailure = nil
        defer { installing = nil }
        do {
            try await KafkaDriverStore.shared.importArchive(from: url)
            await refreshManagedDrivers()
            return kafkaReady
        } catch {
            driverFailure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能导入 Kafka 插件包。")
            await refreshManagedDrivers()
            return false
        }
    }

    @discardableResult
    func installMongoPlugin() async -> Bool {
        await performPluginDownload(.mongo, allowOverwrite: false)
    }

    @discardableResult
    func importMongoPluginArchive(from url: URL) async -> Bool {
        guard installing == nil else { return false }
        installing = NativePluginID.mongo.title
        driverFailure = nil
        defer { installing = nil }
        await MongoDaemonPool.shared.shutdown()
        do {
            try await drivers.importPluginArchive(.mongo, from: url)
            await refreshMongoDriver()
            return mongoReady
        } catch let error as JDBCError {
            driverFailure = error.workbenchDescription()
            await refreshMongoDriver()
            return false
        } catch {
            driverFailure = WorkbenchLocalization.string("未能导入 MongoDB 插件包。")
            await refreshMongoDriver()
            return false
        }
    }

    func test(_ profile: JDBCProfile, enteredPassword: String, savedProfile: JDBCProfile? = nil,
              resettingToDefault: Bool = false) async throws {
        testing += 1
        defer { testing -= 1 }
        let source = savedProfile.flatMap { profile.canReusePassword(from: $0, resettingToDefault: resettingToDefault) ? $0 : nil } ?? profile
        let password = try await resolvePassword(source, entered: enteredPassword)
        let worker = try await openWorker(for: profile, password: password)
        do {
            if profile.isServer { _ = try await worker.listObjects(.catalogs, after: nil) }
            await worker.close()
        } catch {
            await worker.close()
            throw error
        }
    }

    func save(_ profile: JDBCProfile, password: String?, removePassword: Bool = false, resettingToDefault: Bool = false) async throws {
        do {
            profiles = try await store.save(profile, password: password, removePassword: removePassword, resettingToDefault: resettingToDefault)
            loadingFailure = nil
        }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError(localizing: "无法保存连接。请检查本地连接目录是否可写。") }
    }

    func importConnections(_ additions: [NewJDBCConnection]) async throws {
        do { profiles = try await store.append(additions); loadingFailure = nil }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError(localizing: "未能写入本机数据库连接。没有导入任何条目。") }
    }

    func hasPassword(for profile: JDBCProfile) async throws -> Bool {
        try await store.hasPassword(for: profile)
    }

    func savedPassword(for profile: JDBCProfile) async throws -> String? {
        try await store.password(for: profile)
    }

    func remove(_ profile: JDBCProfile) async {
        do { profiles = try await store.remove(profile); loadingFailure = nil }
        catch { loadingFailure = WorkbenchLocalization.string("未能删除数据库连接或其加密凭据。") }
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) async throws {
        do { profiles = try await store.moveConnection(id, to: groupID); loadingFailure = nil }
        catch let error as JDBCError { throw error }
        catch { throw JDBCError(localizing: "未能移动数据库连接。请检查本地连接目录是否可写。") }
    }

    func ungroup(_ id: UUID) async {
        do { profiles = try await store.ungroup(id) }
        catch { loadingFailure = WorkbenchLocalization.string("未能更新数据库连接的分组。连接仍显示在「未分组」。") }
    }

    func resolvePassword(_ profile: JDBCProfile, entered: String) async throws -> String {
        if profile.engine == .sqlite { return "" }
        if !entered.isEmpty { return entered }
        return try await savedPassword(for: profile) ?? ""
    }

    func openWorker(for profile: JDBCProfile, password: String, sqliteWritableOverride: Bool? = nil) async throws -> JDBCSession {
        let launch = try await drivers.executable(for: profile.engine)
        let connector = try WorkbenchConnectorCatalog.require(JDBCConnector.self)

        if let sshID = profile.sshProfileID, profile.engine != .sqlite {
            let (localPort, release) = try await acquireSSHTunnel(
                sshProfileID: sshID,
                remoteHost: profile.host,
                remotePort: profile.port,
                label: profile.name,
                databaseID: profile.id
            )
            let config = profile.connectorConfiguration(
                using: launch,
                hostOverride: "127.0.0.1",
                portOverride: localPort,
                tlsServerName: profile.host,
                readWriteOverride: sqliteWritableOverride,
                onClose: release
            )
            return try await connector.connect(config, credential: password)
        }

        let config = profile.connectorConfiguration(using: launch, readWriteOverride: sqliteWritableOverride)
        return try await connector.connect(config, credential: password)
    }

    private func acquireSSHTunnel(sshProfileID: UUID, remoteHost: String, remotePort: UInt16,
                                  label: String, databaseID: UUID? = nil) async throws -> (UInt16, @Sendable () -> Void) {
        guard let workspace = sshWorkspace else {
            throw JDBCError(localizing: "SSH 工作区不可用，无法建立数据库隧道。")
        }
        if let activeTab = workspace.tabs.first(where: {
            $0.phase == .active && $0.profile?.id == sshProfileID && workspace.hasRemoteSession($0.id)
        }) {
            let key = TunnelKey(sshSession: activeTab.id, remoteHost: remoteHost, remotePort: remotePort)
            if var existing = activeTunnels[key] {
                existing.leases += 1
                activeTunnels[key] = existing
                return (existing.localPort, makeTunnelRelease(for: key))
            }
        }

        let hostTitle = sshHostName(for: sshProfileID)
        let sessionID = try await workspace.ensureSSHTunnelSession(
            sshProfileID: sshProfileID,
            sshName: hostTitle,
            forDatabaseID: databaseID
        )
        let key = TunnelKey(sshSession: sessionID, remoteHost: remoteHost, remotePort: remotePort)
        if var existing = activeTunnels[key] {
            existing.leases += 1
            activeTunnels[key] = existing
            return (existing.localPort, makeTunnelRelease(for: key))
        }
        let opened = try workspace.startDatabaseTunnelForward(
            sshSessionID: sessionID,
            remoteHost: remoteHost,
            remotePort: remotePort,
            label: label
        )
        activeTunnels[key] = SharedTunnel(sshSession: opened.session, ruleID: opened.ruleID,
                                          localPort: opened.localPort, leases: 1)
        return (opened.localPort, makeTunnelRelease(for: key))
    }

    private func makeTunnelRelease(for key: TunnelKey) -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor [weak self] in
                self?.releaseSSHTunnel(key)
            }
        }
    }

    private func releaseSSHTunnel(_ key: TunnelKey) {
        guard var entry = activeTunnels[key] else { return }
        entry.leases -= 1
        if entry.leases <= 0 {
            activeTunnels.removeValue(forKey: key)
            try? sshWorkspace?.stopForward(entry.sshSession, entry.ruleID)
        } else {
            activeTunnels[key] = entry
        }
    }
}

struct DatabaseRule: View {
    var body: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
}
