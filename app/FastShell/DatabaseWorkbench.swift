import SwiftUI
import WorkbenchConnectors

@MainActor final class DatabaseWorkbenchModel: ObservableObject {
    let drivers = JDBCDriverStore()
    private let store = JDBCProfiles()
    @Published private(set) var profiles: [JDBCProfile] = []
    @Published private(set) var runtime: JDBCDriverStore.Status?
    @Published private(set) var statuses: [JDBCEngine: JDBCDriverStore.Status] = [:]
    @Published private(set) var kafkaDriver: JDBCDriverStore.Status?
    @Published private(set) var loadingFailure: String?
    @Published private(set) var installing: String?
    @Published private(set) var driverFailure: String?
    @Published private var inUse: Set<UUID> = []
    @Published private var kafkaInUse: Set<UUID> = []
    @Published private var testing = 0
    private var loaded = false

    var kafkaReady: Bool { kafkaDriver == .ready && runtime == .ready }
    var kafkaBusy: Bool { installing == KafkaDriverStore.title || installing == JDBCDriverStore.runtimeName }

    func canRemoveDriver(_ engine: JDBCEngine?) -> Bool {
        inUse.isEmpty && testing == 0 && installing == nil && (engine != nil || kafkaInUse.isEmpty)
    }

    func beginKafkaUse(_ id: UUID) -> Bool {
        guard !kafkaBusy else { return false }
        kafkaInUse.insert(id)
        return true
    }

    func endKafkaUse(_ id: UUID) { kafkaInUse.remove(id) }

    var kafkaInUseNow: Bool { !kafkaInUse.isEmpty }
    var canUninstallKafka: Bool { (kafkaDriver == .ready || kafkaDriver == .invalid) && installing == nil && !kafkaInUseNow }

    func uninstallKafkaDriver() async {
        guard installing == nil else { driverFailure = WorkbenchLocalization.string("请等待正在处理的驱动操作完成。"); return }
        guard !kafkaInUseNow else { driverFailure = WorkbenchLocalization.string("请断开 Kafka 连接并等待连接测试完成，再卸载驱动。"); return }
        installing = KafkaDriverStore.title
        driverFailure = nil
        defer { installing = nil }
        do { try await KafkaDriverStore.shared.uninstall() }
        catch {
            driverFailure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能卸载 Kafka 驱动。请检查本机驱动目录和权限后重试。")
        }
        await refreshKafkaDriver()
    }

    func ready(_ engine: JDBCEngine) -> Bool { runtime == .ready && statuses[engine] == .ready && installing == nil }
    func setInUse(_ id: UUID, _ active: Bool) {
        if active { inUse.insert(id) } else { inUse.remove(id) }
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        do { profiles = try await store.load() }
        catch { loadingFailure = WorkbenchLocalization.string("无法读取已保存的数据库连接，未覆盖本地目录。") }
        await refreshDrivers()
    }

    func refreshDrivers() async {
        do { (runtime, statuses) = try await drivers.statuses() }
        catch { driverFailure = WorkbenchLocalization.string("无法检查本地驱动目录。") }
    }

    private func refreshKafkaDriver() async {
        kafkaDriver = (try? await KafkaDriverStore.shared.status()) ?? .invalid
    }

    func refreshKafkaComponents() async {
        runtime = (try? await drivers.status(nil)) ?? .invalid
        await refreshKafkaDriver()
    }

    func refreshManagedDrivers() async {
        await refreshDrivers()
        await refreshKafkaDriver()
    }

    func installKafkaDriver() async {
        guard installing == nil else { return }
        installing = KafkaDriverStore.title
        driverFailure = nil
        defer { installing = nil }
        do { try await KafkaDriverStore.shared.install() }
        catch { driverFailure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能安装 Kafka 驱动。请检查网络、本机权限或空间。") }
        await refreshManagedDrivers()
    }

    func changeDriver(_ engine: JDBCEngine?, remove: Bool = false) async {
        guard installing == nil, !remove || canRemoveDriver(engine) else { return }
        installing = engine?.title ?? JDBCDriverStore.runtimeName
        driverFailure = nil
        defer { installing = nil }
        do {
            if remove { try await drivers.remove(engine) }
            else { try await drivers.install(engine) }
        } catch let error as JDBCError { driverFailure = error.workbenchDescription() }
        catch { driverFailure = WorkbenchLocalization.string("未能完成操作。请检查网络、本机权限或空间。") }
        await refreshDrivers()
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

    func openWorker(for profile: JDBCProfile, password: String) async throws -> JDBCSession {
        let launch = try await drivers.executable(for: profile.engine)
        let connector = try WorkbenchConnectorCatalog.require(JDBCConnector.self)
        return try await connector.connect(profile.connectorConfiguration(using: launch), credential: password)
    }
}

struct DatabaseRule: View {
    var body: some View { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
}
