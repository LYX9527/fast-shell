import SwiftUI

/// One session per open profile per window. Opening a tab never reads credentials or opens a socket.
@Observable @MainActor
final class ServiceWorkbenchTab {
    enum Client {
        case redis(RedisWorkbenchSession)
        case mqtt(MQTTWorkbenchSession)
        case kafka(KafkaWorkbenchSession)
    }

    private(set) var profile: ServiceProfile
    let client: Client
    private(set) var credentialFailure: String?
    private var opening: Task<Void, Never>?
    private let kafkaDriverLease = UUID()
    private var kafkaDriverUsage: DatabaseWorkbenchModel?

    init(_ profile: ServiceProfile, using store: ProfileStore) {
        self.profile = profile
        client = switch profile.kind {
        case .redis: .redis(RedisWorkbenchSession())
        case .mqtt: .mqtt(MQTTWorkbenchSession(store: store))
        case .kafka: .kafka(KafkaWorkbenchSession())
        }
    }

    var connected: Bool {
        switch client {
        case let .redis(session): session.ready
        case let .mqtt(session): session.phase == .connected
        case let .kafka(session): session.ready
        }
    }
    var connecting: Bool { opening != nil && !connected }

    func connect(_ profile: ServiceProfile, using store: ProfileStore, drivers: DatabaseWorkbenchModel,
                 after preceding: Task<Void, Never>?) {
        guard profile.id == self.profile.id, profile.kind == self.profile.kind, opening == nil, !connected else { return }
        self.profile = profile
        credentialFailure = nil
        if case .kafka = client {
            guard drivers.beginKafkaUse(kafkaDriverLease) else { return }
            kafkaDriverUsage = drivers
        }
        opening = Task { [weak self] in
            await preceding?.value
            guard !Task.isCancelled else { return }
            defer {
                if let self, !Task.isCancelled {
                    if !connected { releaseKafkaDriver() }
                    opening = nil
                }
            }
            do {
                let password = try await store.readServicePassword(for: profile)
                guard !Task.isCancelled, let self else { return }
                switch client {
                case let .redis(session): await session.connect(profile, password: password)
                case let .mqtt(session): await session.connect(profile, password: password)
                case let .kafka(session):
                    await session.connect(profile, password: password)
                    if !session.ready, !Task.isCancelled { await drivers.refreshKafkaComponents() }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                credentialFailure = WorkbenchLocalization.string("无法读取此连接的配置或密码。请检查已保存的连接后重试。")
            }
        }
    }

    private func releaseKafkaDriver() {
        kafkaDriverUsage?.endKafkaUse(kafkaDriverLease)
        kafkaDriverUsage = nil
    }

    func disconnect() -> Task<Void, Never>? {
        opening?.cancel()
        opening = nil
        credentialFailure = nil
        switch client {
        case let .redis(session):
            session.disconnect()
            return nil
        case let .mqtt(session): return session.disconnect()
        case let .kafka(session):
            session.disconnect()
            releaseKafkaDriver()
            return nil
        }
    }
}

@Observable @MainActor
final class ServiceWorkbenchTabs {
    private(set) var tabs: [UUID: ServiceWorkbenchTab] = [:]
    private struct Retirement {
        let token = UUID()
        let completion: Task<Void, Never>
    }
    private var retirements: [UUID: Retirement] = [:]

    func open(_ profile: ServiceProfile, using store: ProfileStore) -> Bool {
        if tabs[profile.id] != nil { return true }
        guard tabs.count < 12 else { return false }
        tabs[profile.id] = ServiceWorkbenchTab(profile, using: store)
        return true
    }

    func connect(_ profile: ServiceProfile, using store: ProfileStore, drivers: DatabaseWorkbenchModel) {
        tabs[profile.id]?.connect(profile, using: store, drivers: drivers, after: retirements[profile.id]?.completion)
    }

    func isDisconnecting(_ id: UUID) -> Bool { retirements[id] != nil }

    func disconnect(_ id: UUID) {
        guard let completion = tabs[id]?.disconnect() else { return }
        let entry = Retirement(completion: completion)
        retirements[id] = entry
        Task { [weak self] in
            await completion.value
            guard self?.retirements[id]?.token == entry.token else { return }
            self?.retirements.removeValue(forKey: id)
        }
    }

    func close(_ id: UUID) {
        disconnect(id)
        tabs.removeValue(forKey: id)
    }

    @discardableResult func closeAll() -> [Task<Void, Never>] {
        for id in Array(tabs.keys) { close(id) }
        return retirements.values.map(\.completion)
    }
}

struct ServiceWorkbenchPage: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    @EnvironmentObject private var drivers: DatabaseWorkbenchModel
    let tab: ServiceWorkbenchTab
    let savedProfile: ServiceProfile?
    let disconnecting: Bool
    let connect: @MainActor @Sendable () -> Void
    let disconnect: @MainActor @Sendable () -> Void
    let showKafkaDrivers: @MainActor () -> Void

    private var profile: ServiceProfile {
        tab.connecting || tab.connected ? tab.profile : (savedProfile ?? tab.profile)
    }

    private struct OfflineSubscriptionLoad: Hashable {
        let scope: Data?
        let offline: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: profile.kind.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: profile.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: profile.address).foregroundStyle(PanelPalette.muted).lineLimit(1)
                        .truncationMode(.middle).help(profile.address).textSelection(.enabled)
                }
                Spacer(minLength: 4)
                status.fixedSize()
                if tab.connected || tab.connecting {
                    WorkbenchAction(tab.connected ? "断开" : "取消连接", compact: true, action: disconnect).fixedSize()
                } else {
                    WorkbenchAction("连接", primary: true, compact: true, action: connect).fixedSize()
                        .disabled(disconnecting || savedProfile == nil || (profile.kind == .kafka && (!drivers.kafkaReady || drivers.kafkaBusy)))
                }
            }.padding(.horizontal, 12).padding(.vertical, 9)
            Divider().overlay(PanelPalette.track)
            if let failure = tab.credentialFailure {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.error)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            switch tab.client {
            case let .redis(session): RedisWorkbench(session: session)
            case let .mqtt(session):
                MQTTWorkbench(session: session)
                    .task(id: OfflineSubscriptionLoad(scope: savedProfile?.mqttSubscriptionBinding,
                                                       offline: session.phase == .disconnected)) {
                        await session.loadSavedSubscriptions(for: savedProfile)
                    }
            case let .kafka(session): KafkaWorkbench(session: session, showDrivers: showKafkaDrivers)
            }
        }.font(.system(size: 11)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }

    private var status: some View {
        Group {
            if tab.connected { Label("已连接", systemImage: "checkmark.circle").foregroundStyle(PanelPalette.good) }
            else if disconnecting { Label("正在断开", systemImage: "ellipsis.circle").foregroundStyle(PanelPalette.warning) }
            else if tab.connecting { Label("正在连接", systemImage: "ellipsis.circle").foregroundStyle(PanelPalette.warning) }
            else { Label("未连接", systemImage: "circle").foregroundStyle(PanelPalette.muted) }
        }
    }
}
