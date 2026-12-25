import Foundation
import Observation
import WorkbenchCore

struct MQTTHistoryItem: Identifiable {
    static let maxRetainedPayloadBytes = 65_536

    let id = UUID()
    let time = Date()
    let incoming: Bool
    let topic: String
    let payload: Data
    let byteCount: Int
    let qos: UInt8
    let retain: Bool
    let userProperties: [MQTTUserProperty]

    init(_ message: MQTTMessage, incoming: Bool) {
        self.incoming = incoming
        let topic = message.topic.utf8.prefix(1024)
        self.topic = String(decoding: topic, as: UTF8.self) + (topic.count < message.topic.utf8.count ? "…" : "")
        payload = Data(Array(message.payload.prefix(Self.maxRetainedPayloadBytes)))
        byteCount = message.payload.count
        qos = message.qos
        retain = message.retain
        userProperties = message.userProperties
    }

    var utf8Text: String? {
        guard !payload.isEmpty,
              !payload.contains(where: { ($0 < 0x20 && ![9, 10, 13].contains($0)) || $0 == 0x7F }) else {
            return nil
        }
        return mqttUTF8(payload)
    }

    var formattedJSON: String? {
        guard payload.count == byteCount, let text = utf8Text else { return nil }
        return try? APIJSONFormatting.pretty(text)
    }

    var preview: String {
        if payload.isEmpty { return WorkbenchLocalization.string("空负载") }
        if let text = utf8Text { return text }
        return payload.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

struct MQTTSubscriptionRow: Identifiable {
    enum Operation {
        case subscribing, restoring, unsubscribing

        var title: LocalizedStringResource {
            switch self {
            case .subscribing: "正在订阅"
            case .restoring: "正在恢复"
            case .unsubscribing: "正在取消"
            }
        }
    }
    let filter: String
    var savedQoS: UInt8?
    var activeQoS: UInt8?
    var pending: Operation?
    var id: Data { Data(filter.utf8) }
}

struct MQTTConnector: Connector {
    static let id = ConnectorID(rawValue: "mqtt")

    @MainActor func connect(_ profile: ServiceProfile, credential: String?) async throws -> MQTTLiveConnection {
        let packet = try MQTTWire.connect(profile, password: credential)
        let session = MQTTLiveConnection(profile)
        do {
            try await session.handshake(packet, profile: profile)
            return session
        } catch {
            await session.close()
            throw error
        }
    }
}

@MainActor
final class MQTTLiveConnection: OperationSession {
    struct Operation: ConnectorOperation {
        fileprivate let session: UUID
        fileprivate let packet: Data
        var effect: ConnectorOperationEffect { .modifies }
    }

    private let identity = UUID()
    private let transport: MQTTTransport
    var channel: ServiceChannel { transport.channel }
    let version: MQTTVersion
    let clock = ContinuousClock()
    private(set) var info = MQTTCapabilities()
    private var authenticated = false
    private(set) var online = false
    var closed: Bool { stopping || transport.closed }
    private var stopping = false
    private var retirement: Task<Void, Never>?
    private var buffered = (MQTTFramer(), Data())
    var writeStateChanged: (@MainActor () -> Void)?
    static let timeout: Duration = .seconds(8)
    var keepAlive: UInt16 = 0
    var lastWrite: ContinuousClock.Instant
    var writeDeadline: ContinuousClock.Instant?
    var pingQueued = false
    var pingDeadline: ContinuousClock.Instant?
    var nextID: UInt16 = 1
    var pending: MQTTPendingAction?
    var restoreQueue: [MQTTSubscription] = []
    var restoring = false
    var restored = 0
    var restoreFailures = 0
    var firstRestoreError: String?
    var inbox = MQTTQoS2Inbox()

    init(_ profile: ServiceProfile) {
        transport = MQTTTransport(profile)
        version = profile.mqttVersion
        lastWrite = clock.now
    }

    fileprivate func handshake(_ packet: Data, profile: ServiceProfile) async throws {
        let deadline = clock.now.advanced(by: .seconds(12))
        var expired = false
        let timeout = Task {
            do { try await clock.sleep(until: deadline) } catch { return }
            expired = true
            channel.cancel()
        }
        defer { timeout.cancel() }
        do {
            try await channel.connect()
            try Task.checkCancellation()
            try await channel.send(packet)
            try Task.checkCancellation()
            lastWrite = clock.now
            var framer = MQTTFramer(), chunk = Data()
            while true {
                if let frame = try framer.next(from: &chunk) {
                    guard case .connack(let info) = try MQTTWire.decode(frame, version: version) else {
                        throw MQTTClientError.malformed(WorkbenchLocalization.string("连接后的首个报文不是 CONNACK"))
                    }
                    self.info = info
                    if info.sessionPresent && profile.mqttCleanStart {
                        throw MQTTClientError.malformed(WorkbenchLocalization.string("请求清理会话后收到 Session Present"))
                    }
                    authenticated = true
                    if profile.mqttClientID.isEmpty, version == .v5, info.assignedClientID == nil {
                        throw MQTTClientError.malformed(WorkbenchLocalization.string("服务器未返回分配的客户端 ID"))
                    }
                    keepAlive = info.keepAlive ?? profile.mqttKeepAlive
                    try Task.checkCancellation()
                    online = true
                    buffered = (framer, chunk)
                    return
                }
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { throw MQTTClientError.timeout(WorkbenchLocalization.string("等待 CONNACK 超时")) }
                chunk = try await channel.receive(timeout: remaining)
                try Task.checkCancellation()
            }
        } catch {
            if expired { throw MQTTClientError.timeout(WorkbenchLocalization.string("等待 MQTT 连接超时")) }
            throw error
        }
    }

    func takeBuffered() -> (MQTTFramer, Data) {
        defer { buffered = (MQTTFramer(), Data()) }
        return buffered
    }

    func preparePublish(_ message: MQTTMessage, id: UInt16?) throws -> Operation {
        .init(session: identity, packet: try MQTTWire.publish(message, id: id, version: version, limit: info.maxPacketSize))
    }

    func prepareSubscription(_ filter: String, qos: UInt8?, id: UInt16) throws -> Operation {
        .init(session: identity, packet: try MQTTWire.subscription(filter, qos: qos, id: id, version: version, limit: info.maxPacketSize))
    }

    // MQTT acknowledgements (including QoS state) remain in the host reader. Completion here
    // means the packet was sent to the transport, not that the broker accepted the operation.
    func performOperation(_ operation: Operation) async throws {
        guard operation.session == identity else { throw MQTTClientError.input(WorkbenchLocalization.string("MQTT 操作所属连接已变化。")) }
        try await transmit(operation.packet)
    }

    func transmit(_ bytes: Data, ping: Bool = false) async throws {
        guard online, !closed else { throw ConnectorSessionError.closed }
        try Task.checkCancellation()
        let task = transport.enqueueWrite { [weak self] in
            guard let self, self.online, !self.closed else { throw CancellationError() }
            writeDeadline = clock.now.advanced(by: Self.timeout)
            if ping { pingDeadline = clock.now.advanced(by: .seconds(min(Int(keepAlive), 8))) }
            writeStateChanged?()
            defer {
                lastWrite = clock.now
                writeDeadline = nil
                writeStateChanged?()
            }
            try await channel.send(bytes)
        }
        try await task.value
    }

    func close() async {
        beginClose()
        if let retirement { await retirement.value }
    }

    func beginClose() {
        if !stopping {
            stopping = true
            online = false
            if authenticated, info.maxPacketSize >= MQTTWire.disconnect.count { retirement = transport.disconnect() }
            else { transport.close() }
        }
    }

    func abort() {
        stopping = true
        online = false
        transport.close()
    }

    func allocateID() -> UInt16 {
        defer { nextID = nextID == UInt16.max ? 1 : nextID + 1 }
        return nextID
    }
}

@Observable @MainActor
final class MQTTWorkbenchSession {
    enum Phase: Hashable { case disconnected, connecting, connected }
    private(set) var phase = Phase.disconnected
    private(set) var profileID: UUID?
    private(set) var brokerName = ""
    private(set) var connectionDetails: LocalizedStringResource?
    private(set) var connectedClientID = ""
    private(set) var notice = ""
    private(set) var hasError = false
    private(set) var busy = false
    private(set) var maxPublishQoS: UInt8 = 2
    private(set) var canRetain = true
    private(set) var sessionPresent = false
    private(set) var activeVersion: MQTTVersion = .v5
    private(set) var subscriptions: [MQTTSubscription] = [] // Granted on this socket only.
    private(set) var savedSubscriptions: [MQTTSubscription] = []
    private var pendingSubscription: (filter: String, operation: MQTTSubscriptionRow.Operation)?
    private var savingSubscription = false
    private(set) var history: [MQTTHistoryItem] = []
    var publishTopic = ""
    var publishPayload = ""
    var publishQoS: UInt8 = 0
    var retain = false
    var encoding = MQTTPayloadEncoding.utf8
    var publishUserProperties: [MQTTUserProperty] = []
    var periodicIntervalSeconds: Double = 2.0
    private(set) var periodicPublishing = false
    private(set) var periodicSentCount = 0
    var subscribeFilter = ""
    var subscribeQoS: UInt8 = 0

    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var live: MQTTLiveConnection?
    @ObservationIgnored private var connection: Task<MQTTLiveConnection, Error>?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var connectRequest = UUID()
    @ObservationIgnored private var savedRequest = UUID()
    @ObservationIgnored private var subscriptionWrite: Task<[MQTTSubscription], Error>?
    @ObservationIgnored private var subscriptionProfile: ServiceProfile?
    @ObservationIgnored private var lastConnectScope: Data?
    private let store: ProfileStore
    private static let timeout = MQTTLiveConnection.timeout
    private static let historyLimit = 120

    init(store: ProfileStore) { self.store = store }

    var canChangeSubscriptions: Bool { phase != .connecting && !busy && !savingSubscription }

    var subscriptionRows: [MQTTSubscriptionRow] {
        var rows: [Data: MQTTSubscriptionRow] = [:]
        for item in savedSubscriptions { rows[item.id] = MQTTSubscriptionRow(filter: item.filter, savedQoS: item.qos) }
        for item in subscriptions {
            rows[item.id, default: MQTTSubscriptionRow(filter: item.filter)].activeQoS = item.qos
        }
        if let pendingSubscription {
            let filter = pendingSubscription.filter
            rows[Data(filter.utf8), default: MQTTSubscriptionRow(filter: filter)].pending = pendingSubscription.operation
        }
        return rows.values.sorted { $0.filter.utf8.lexicographicallyPrecedes($1.filter.utf8) }
    }

    /// Offline view loading deliberately reads only filter/QoS metadata, never credentials or the broker.
    func loadSavedSubscriptions(for profile: ServiceProfile?) async {
        guard phase == .disconnected else { return }
        if savingSubscription, subscriptionProfile?.mqttSubscriptionBinding == profile?.mqttSubscriptionBinding { return }
        selectSubscriptionProfile(profile)
        guard let profile else { return }
        let request = savedRequest
        do {
            let saved = try await store.mqttSubscriptions(for: profile)
            guard request == savedRequest, !Task.isCancelled else { return }
            savedSubscriptions = saved
        } catch {
            guard request == savedRequest, !Task.isCancelled else { return }
            savedSubscriptions.removeAll()
            if !hasError { report(error) }
        }
    }

    private func selectSubscriptionProfile(_ profile: ServiceProfile?) {
        if subscriptionProfile?.mqttSubscriptionBinding != profile?.mqttSubscriptionBinding { savedSubscriptions.removeAll() }
        subscriptionProfile = profile
        savedRequest = UUID()
    }

    private func changeSavedSubscription(_ filter: String, qos: UInt8?, for profile: ServiceProfile) async throws {
        let request = UUID()
        savedRequest = request
        savingSubscription = true
        let write = Task { [store] in try await store.setMQTTSubscription(filter, qos: qos, for: profile) }
        subscriptionWrite = write
        defer { savingSubscription = false; subscriptionWrite = nil }
        let saved = try await write.value
        if savedRequest == request { savedSubscriptions = saved }
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        let request = UUID()
        connectRequest = request
        let close = stop(gracefully: true)
        phase = .connecting
        notice = ""; hasError = false
        let scope = profile.mqttSubscriptionBinding
        if lastConnectScope != scope {
            history.removeAll()
            publishTopic = ""; publishPayload = ""; publishQoS = 0
            retain = false; encoding = .utf8
            subscribeFilter = ""; subscribeQoS = 0
        }
        lastConnectScope = scope
        selectSubscriptionProfile(profile)
        profileID = profile.id
        brokerName = profile.name.isEmpty ? profile.host : profile.name
        if let close { await close.value }
        guard connectRequest == request else { return }
        closing = nil
        guard !Task.isCancelled else { phase = .disconnected; return }
        do {
            let desired = try await store.mqttSubscriptions(for: profile)
            guard connectRequest == request else { return }
            guard !Task.isCancelled else { phase = .disconnected; return }
            savedSubscriptions = desired
            let task = Task {
                try await WorkbenchConnectorCatalog.require(MQTTConnector.self).connect(profile, credential: password)
            }
            connection = task
            let c = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard connectRequest == request, !Task.isCancelled else {
                await c.close()
                if connectRequest == request { connection = nil; phase = .disconnected }
                return
            }
            connection = nil
            live = c
            c.writeStateChanged = { [weak self, weak c] in
                if let c { self?.armWatchdog(c) }
            }
            let info = c.info
            activeVersion = c.version
            sessionPresent = info.sessionPresent
            maxPublishQoS = info.maxQoS
            publishQoS = min(publishQoS, info.maxQoS)
            canRetain = info.retain
            if !canRetain { retain = false }
            let versionName = c.version == .v31 ? "3.1" : c.version == .v311 ? "3.1.1" : "5.0"
            let clientID = info.assignedClientID ?? profile.mqttClientID
            let transport = profile.transport.rawValue.uppercased()
            let sessionNote = info.sessionPresent ? " · Session Present" : ""
            if c.keepAlive == 0 {
                connectionDetails = LocalizedStringResource("MQTT \(versionName) / \(transport) / 保活关闭\(sessionNote)")
            } else {
                connectionDetails = LocalizedStringResource("MQTT \(versionName) / \(transport) / 保活 \(Int(c.keepAlive)) 秒\(sessionNote)")
            }
            connectedClientID = clientID
            c.restoreQueue = Array(desired.reversed())
            c.restoring = !c.restoreQueue.isEmpty
            busy = c.restoring
            if c.restoring { notice = WorkbenchLocalization.string("正在恢复已保存的订阅…") }
            phase = .connected
            armWatchdog(c)
            let (framer, chunk) = c.takeBuffered()
            startReader(c, framer: framer, chunk: chunk)
            if c.restoring { await restoreNext(on: c) }
        } catch {
            guard connectRequest == request else { return }
            connection = nil
            phase = .disconnected
            if !Task.isCancelled { report(error) }
        }
    }

    @discardableResult
    func disconnect() -> Task<Void, Never>? {
        connectRequest = UUID()
        let close = stop(gracefully: true)
        notice = ""
        hasError = false
        return close
    }

    func clearHistory() { history.removeAll() }

    func publish() async {
        guard let c = ready() else { return }
        do {
            guard publishQoS <= c.info.maxQoS else { throw MQTTClientError.input(WorkbenchLocalization.string("服务器不支持所选发布 QoS")) }
            guard !retain || c.info.retain else { throw MQTTClientError.input(WorkbenchLocalization.string("服务器不支持保留消息")) }
            let activeProps = c.version == .v5
                ? publishUserProperties.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
                : []
            let message = try MQTTMessage(
                topic: publishTopic,
                payload: encoding.decode(publishPayload),
                qos: publishQoS,
                retain: retain,
                userProperties: activeProps
            )
            let id = message.qos == 0 ? nil : c.allocateID()
            let operation = try c.preparePublish(message, id: id)
            begin(.publish(message), id: id, awaiting: message.qos == 0 ? 0 : message.qos == 1 ? 4 : 5, on: c)
            try await c.performOperation(operation)
            if message.qos == 0, live === c { await finish(0, on: c) }
        } catch { actionError(error, on: c) }
    }

    func togglePeriodicPublish() {
        if periodicPublishing {
            stopPeriodicPublish()
            return
        }
        guard phase == .connected, !publishTopic.isEmpty else { return }
        periodicPublishing = true
        periodicSentCount = 0
        let interval = max(0.5, min(3600, periodicIntervalSeconds))
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.phase == .connected, self.periodicPublishing else { break }
                if !self.busy {
                    await self.publish()
                    self.periodicSentCount += 1
                }
                try? await Task.sleep(for: .milliseconds(Int(interval * 1000)))
            }
            await MainActor.run { [weak self] in
                self?.periodicPublishing = false
                self?.periodicTask = nil
            }
        }
    }

    func stopPeriodicPublish() {
        periodicTask?.cancel()
        periodicTask = nil
        periodicPublishing = false
    }

    func subscribe() async {
        guard let c = ready(), let profile = subscriptionProfile else { return }
        let filter = subscribeFilter, qos = subscribeQoS
        do {
            _ = try MQTTWire.filterFeatures(filter, version: c.version)
            guard qos <= 2 else { throw MQTTClientError.input(WorkbenchLocalization.string("无效的订阅 QoS")) }
            busy = true
            pendingSubscription = (filter, .subscribing)
            notice = WorkbenchLocalization.string("正在保存订阅…")
            hasError = false
            // User intent is committed first, even if the broker later refuses it.
            try await changeSavedSubscription(filter, qos: qos, for: profile)
            guard live === c else { return }
            try await sendSubscription(filter, qos: qos, on: c)
        } catch {
            guard live === c else { return }
            if c.pending != nil { fail(error, on: c) }
            else { busy = false; pendingSubscription = nil; report(error) }
        }
    }

    func unsubscribe(_ filter: String) async {
        guard canChangeSubscriptions, let profile = subscriptionProfile else { return }
        let key = Data(filter.utf8)
        if let c = ready(), subscriptions.contains(where: { $0.id == key }) {
            do {
                let id = c.allocateID()
                let operation = try c.prepareSubscription(filter, qos: nil, id: id)
                pendingSubscription = (filter, .unsubscribing)
                begin(.unsubscribe(filter), id: id, awaiting: 11, on: c)
                try await c.performOperation(operation)
            } catch { actionError(error, on: c) }
        } else if savedSubscriptions.contains(where: { $0.id == key }) {
            // Offline or not active on this socket: there is nothing to cancel at the broker.
            await removeSavedSubscription(filter, for: profile, success: WorkbenchLocalization.string("已移除保存的订阅"))
        }
    }

    private func removeSavedSubscription(_ filter: String, for profile: ServiceProfile, success: String) async {
        let connection = connectRequest
        do {
            try await changeSavedSubscription(filter, qos: nil, for: profile)
            guard connectRequest == connection, subscriptionProfile?.mqttSubscriptionBinding == profile.mqttSubscriptionBinding else { return }
            notice = success
            hasError = false
        } catch {
            guard connectRequest == connection, subscriptionProfile?.mqttSubscriptionBinding == profile.mqttSubscriptionBinding else { return }
            report(error)
        }
    }

    private func sendSubscription(_ filter: String, qos: UInt8, on c: MQTTLiveConnection) async throws {
        let features = try MQTTWire.filterFeatures(filter, version: c.version)
        guard c.info.wildcard || !features.wildcard else { throw MQTTClientError.input(WorkbenchLocalization.string("服务器不支持通配符订阅")) }
        guard c.info.shared || !features.shared else { throw MQTTClientError.input(WorkbenchLocalization.string("服务器不支持共享订阅")) }
        guard subscriptions.count < MQTTSubscription.limit || subscriptions.contains(where: { $0.id == Data(filter.utf8) }) else {
            throw MQTTClientError.input(WorkbenchLocalization.string("已生效的订阅达到本地上限（\(MQTTSubscription.limit) 条）"))
        }
        let id = c.allocateID()
        let operation = try c.prepareSubscription(filter, qos: qos, id: id)
        pendingSubscription = (filter, c.restoring ? .restoring : .subscribing)
        begin(.subscribe(filter, qos), id: id, awaiting: 9, on: c)
        try await c.performOperation(operation)
    }

    private func restoreNext(on c: MQTTLiveConnection) async {
        guard live === c, let profile = subscriptionProfile else { return }
        while let entry = c.restoreQueue.popLast() {
            let desired: MQTTSubscription?
            do {
                // Another window may have canceled or changed this filter since Connect.
                desired = try await store.mqttSubscriptions(for: profile, filter: entry.id).first
            } catch {
                guard live === c else { return }
                c.restoring = false
                busy = false
                report(error)
                return
            }
            guard live === c else { return }
            if desired?.qos != entry.qos {
                savedSubscriptions.removeAll { $0.id == entry.id }
                if let desired { savedSubscriptions.append(desired) }
            }
            guard let desired else { continue }
            do {
                try await sendSubscription(desired.filter, qos: desired.qos, on: c)
                return // Only this filter's SUBACK can advance the queue.
            } catch {
                guard live === c else { return }
                if c.pending != nil { fail(error, on: c); return }
                recordRestoreFailure(error, on: c)
            }
        }
        c.restoring = false
        busy = false
        if c.restoreFailures > 0 { hasError = true }
        notice = c.restoreFailures == 0
            ? WorkbenchLocalization.string("已恢复 \(c.restored) 个订阅")
            : WorkbenchLocalization.string("已恢复 \(c.restored) 个订阅；\(c.restoreFailures) 个仅保存在本地：\(c.firstRestoreError ?? "")")
    }

    private func recordRestoreFailure(_ error: Error, on c: MQTTLiveConnection) {
        c.restoreFailures += 1
        if c.firstRestoreError == nil { c.firstRestoreError = error.localizedDescription }
    }

    private func ready() -> MQTTLiveConnection? {
        guard let live, live.online, live.pending == nil, !busy, !savingSubscription else { return nil }
        return live
    }

    private func begin(_ kind: MQTTPendingAction.Kind, id: UInt16?, awaiting: UInt8, on c: MQTTLiveConnection) {
        c.pending = MQTTPendingAction(kind: kind, id: id, awaiting: awaiting, deadline: c.clock.now.advanced(by: Self.timeout))
        busy = true
        notice = awaiting == 0 ? WorkbenchLocalization.string("正在发送…") : WorkbenchLocalization.string("正在等待服务器确认…")
        hasError = false
        armWatchdog(c)
    }

    private func finish(_ reason: UInt8, on c: MQTTLiveConnection) async {
        guard let action = c.pending else { return }
        c.pending = nil
        armWatchdog(c)
        switch action.kind {
        case .publish(let message):
            if reason >= 0x80 {
                report(MQTTClientError.reason(action.awaiting == 7 ? "PUBCOMP" : action.awaiting == 5 ? "PUBREC" : "PUBACK", reason))
            } else {
                record(message, incoming: false)
                notice = reason == 0x10 ? WorkbenchLocalization.string("服务器已确认：没有匹配的订阅者") : message.qos == 0 ? WorkbenchLocalization.string("已发送（QoS 0 无服务器确认）") : WorkbenchLocalization.string("发布已确认")
            }
        case .subscribe(let filter, _):
            if reason >= 0x80 {
                let error = MQTTClientError.reason("SUBACK", reason)
                if c.restoring { recordRestoreFailure(error, on: c) }
                else { report(error) }
            } else {
                subscriptions.removeAll { $0.filter.utf8.elementsEqual(filter.utf8) }
                subscriptions.append(MQTTSubscription(filter: filter, qos: reason))
                if c.restoring { c.restored += 1 }
                else { notice = WorkbenchLocalization.string("已订阅（QoS \(reason)）") }
            }
            if c.restoring {
                pendingSubscription = nil
                await restoreNext(on: c)
                return
            }
        case .unsubscribe(let filter):
            if reason >= 0x80 { report(MQTTClientError.reason("UNSUBACK", reason)) }
            else if let profile = subscriptionProfile {
                subscriptions.removeAll { $0.filter.utf8.elementsEqual(filter.utf8) }
                // Once confirmed, commit the removal even if the tab closes during this await.
                await removeSavedSubscription(filter, for: profile,
                                              success: reason == 0x11 ? WorkbenchLocalization.string("服务器没有此订阅；已从本地移除") : WorkbenchLocalization.string("已取消订阅"))
            }
        }
        guard live === c else { return }
        pendingSubscription = nil
        busy = false
    }

    private func startReader(_ c: MQTTLiveConnection, framer initial: MQTTFramer, chunk first: Data) {
        reader = Task { [weak self, weak c, channel = c.channel] in
            var framer = initial, chunk = first
            var packets = 0
            do {
                while !Task.isCancelled {
                    if let frame = try framer.next(from: &chunk) {
                        guard let self, let c, self.live === c else { return }
                        try await self.handle(MQTTWire.decode(frame, version: c.version), on: c)
                        packets += 1
                        if packets.isMultiple(of: 32) { await Task.yield() }
                    } else {
                        guard self != nil, c != nil else { return }
                        chunk = try await channel.receive(timeout: nil)
                    }
                }
            } catch {
                if let self, let c, self.live === c { self.fail(error, on: c) }
            }
        }
    }

    private func handle(_ packet: MQTTServerPacket, on c: MQTTLiveConnection) async throws {
        switch packet {
        case .connack:
            throw MQTTClientError.malformed(WorkbenchLocalization.string("收到重复的 CONNACK"))
        case .disconnect(let reason):
            throw MQTTClientError.reason("DISCONNECT", reason)
        case .pingresp:
            guard c.pingDeadline != nil else { throw MQTTClientError.malformed(WorkbenchLocalization.string("收到未请求的 PINGRESP")) }
            c.pingDeadline = nil
            c.pingQueued = false
            armWatchdog(c)
        case .publish(let message, let id, let duplicate):
            if let id, message.qos == 2 {
                try c.inbox.store(message, id: id, duplicate: duplicate)
                try await reply(5, id: id, on: c)
            } else {
                if let id, c.inbox.contains(id) { throw MQTTClientError.malformed(WorkbenchLocalization.string("PUBLISH 重用了正在处理的 QoS 2 标识符")) }
                record(message, incoming: true)
                if let id { try await reply(4, id: id, on: c) }
            }
        case .ack(let type, let id, let reason):
            if type == 6 {
                let message = c.inbox.release(id)
                if reason == 0, let message { record(message, incoming: true) }
                try await reply(7, id: id, reason: message == nil ? 0x92 : 0, on: c)
                return
            }
            guard var pending = c.pending, pending.id == id else {
                if type == 5, reason < 0x80, c.version == .v5 {
                    try await reply(6, id: id, reason: 0x92, on: c)
                    return
                }
                throw MQTTClientError.malformed(WorkbenchLocalization.string("确认报文的标识符与当前操作不符"))
            }
            let previousStage = pending.awaiting
            switch try pending.acknowledge(type: type, reason: reason) {
            case .release:
                if pending.awaiting != previousStage { pending.deadline = c.clock.now.advanced(by: Self.timeout) }
                c.pending = pending
                armWatchdog(c)
                try await reply(6, id: id, on: c)
            case .finish(let code): await finish(code, on: c)
            }
        }
    }

    private func reply(_ type: UInt8, id: UInt16, reason: UInt8 = 0, on c: MQTTLiveConnection) async throws {
        let bytes = try MQTTWire.acknowledgement(type: type, id: id, version: c.version, reason: reason, limit: c.info.maxPacketSize)
        try await c.transmit(bytes)
    }

    private func armWatchdog(_ c: MQTTLiveConnection) {
        guard live === c, c.online else { return }
        watchdog?.cancel()
        watchdog = nil
        let interval = Duration.milliseconds(Int(c.keepAlive) * 750)
        let nextPing = c.keepAlive > 0 && !c.pingQueued && c.writeDeadline == nil ? c.lastWrite.advanced(by: interval) : nil
        guard let deadline = [nextPing, c.pingDeadline, c.pending?.deadline, c.writeDeadline].compactMap({ $0 }).min() else { return }
        watchdog = Task { [weak self, weak c] in
            do { try await ContinuousClock().sleep(until: deadline); try Task.checkCancellation() } catch { return }
            guard let self, let c, self.live === c else { return }
            self.watchdog = nil
            let now = c.clock.now
            if let ping = c.pingDeadline, ping <= now {
                self.fail(MQTTClientError.timeout(WorkbenchLocalization.string("服务器未返回 PINGRESP，连接已关闭")), on: c)
            } else if let pending = c.pending, pending.deadline <= now {
                self.fail(MQTTClientError.timeout(WorkbenchLocalization.string("MQTT 操作超时，结果未知；连接已关闭")), on: c)
            } else if let write = c.writeDeadline, write <= now {
                self.fail(MQTTClientError.timeout(WorkbenchLocalization.string("MQTT 发送超时，连接已关闭")), on: c)
            } else if let nextPing, nextPing <= now {
                c.pingQueued = true
                self.armWatchdog(c)
                do {
                    guard c.info.maxPacketSize >= MQTTWire.ping.count else { throw MQTTClientError.unsupported(WorkbenchLocalization.string("服务器报文大小上限无法容纳 PINGREQ")) }
                    try await c.transmit(MQTTWire.ping, ping: true)
                } catch { self.fail(error, on: c) }
            } else { self.armWatchdog(c) }
        }
    }

    private func record(_ message: MQTTMessage, incoming: Bool) {
        history.insert(MQTTHistoryItem(message, incoming: incoming), at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }

    private func report(_ error: Error) {
        notice = error.localizedDescription
        hasError = true
    }

    private func actionError(_ error: Error, on c: MQTTLiveConnection) {
        guard live === c else { return }
        if c.pending != nil { fail(error, on: c) }
        else if let clientError = error as? MQTTClientError, case .input = clientError { report(error) }
        else { fail(error, on: c) }
    }

    private func fail(_ error: Error, on c: MQTTLiveConnection) {
        guard live === c else { return }
        stop(gracefully: false)
        report(error)
    }

    @discardableResult
    private func stop(gracefully: Bool) -> Task<Void, Never>? {
        stopPeriodicPublish()
        let old = live
        live = nil
        phase = .disconnected
        sessionPresent = false
        busy = false
        connectionDetails = nil
        connectedClientID = ""
        subscriptions.removeAll()
        pendingSubscription = nil
        watchdog?.cancel()
        watchdog = nil
        if let old, gracefully {
            old.beginClose()
            closing = Task { await old.close() }
        } else {
            old?.abort()
            reader?.cancel()
        }
        if let startup = connection {
            connection = nil
            startup.cancel()
            let transportClose = closing
            closing = Task {
                await transportClose?.value
                if let session = try? await startup.value { await session.close() }
            }
        }
        reader = nil
        if let write = subscriptionWrite {
            // Tab/window retirement and app shutdown already await this barrier.
            let transportClose = closing
            closing = Task { await transportClose?.value; _ = try? await write.value }
        }
        return closing
    }
}
