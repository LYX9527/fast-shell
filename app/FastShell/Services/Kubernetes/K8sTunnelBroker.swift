import Combine
import Darwin
import Foundation
import WorkbenchConnectors

/// Shared Kubernetes local `127.0.0.1:0` TCP port-forward broker so Databases, Redis, Kafka,
/// MongoDB, Object Storage, gRPC, and API Workbench can tunnel directly into K8s ClusterIP Services & Pods.
@MainActor
final class K8sTunnelBroker: ObservableObject {
    static let shared = K8sTunnelBroker()

    struct Lease: Sendable {
        let forwardID: UUID
        let localPort: UInt16
        let resolvedPodName: String
        let remotePort: UInt16
        private let releaseBlock: @Sendable () -> Void

        init(
            forwardID: UUID,
            localPort: UInt16,
            resolvedPodName: String,
            remotePort: UInt16,
            releaseBlock: @escaping @Sendable () -> Void
        ) {
            self.forwardID = forwardID
            self.localPort = localPort
            self.resolvedPodName = resolvedPodName
            self.remotePort = remotePort
            self.releaseBlock = releaseBlock
        }

        func release() {
            releaseBlock()
        }
    }

    private struct ForwardKey: Hashable {
        let clusterServer: String
        let contextName: String
        let namespace: String
        let targetKind: String
        let targetName: String
        let remotePort: UInt16
    }

    private final class ManagedForward {
        let summary: KubeActivePortForward
        let key: ForwardKey?
        let listener: LoopbackPortForwardListener
        var leases: Int
        var pinnedByUser: Bool

        init(summary: KubeActivePortForward, key: ForwardKey?, listener: LoopbackPortForwardListener, leases: Int, pinnedByUser: Bool) {
            self.summary = summary
            self.key = key
            self.listener = listener
            self.leases = leases
            self.pinnedByUser = pinnedByUser
        }
    }

    @Published private(set) var activeForwards: [KubeActivePortForward] = []
    private var managedByID: [UUID: ManagedForward] = [:]
    private var idByKey: [ForwardKey: UUID] = [:]

    private init() {}

    /// Acquires a reference-counted local `127.0.0.1:<port>` tunnel to a K8s Service or Pod using a saved Kubernetes `ServiceProfile`.
    func acquire(target: K8sTunnelTarget, using store: ProfileStore) async throws -> Lease {
        let allProfiles = try await store.serviceProfiles()
        guard let kubeProfile = allProfiles.first(where: { $0.id == target.kubeProfileID && $0.kind == .kubernetes }) else {
            throw APIProblem(localized: "未找到绑定的 Kubernetes 集群连接配置。")
        }
        let secret = try? await store.readServicePassword(for: kubeProfile)
        let kubeDoc = try KubeconfigParser.resolve(for: kubeProfile, secret: secret)
        if let explicitCtx = kubeProfile.kubernetes?.contextName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitCtx.isEmpty,
           !kubeDoc.contexts.contains(where: { $0.name == explicitCtx }) {
            throw KubeconfigError.contextNotFound(explicitCtx)
        }
        guard let ctx = kubeDoc.contexts.first(where: { $0.name == kubeDoc.currentContext }) ?? kubeDoc.contexts.first else {
            throw KubeconfigError.noContexts
        }
        let client = KubernetesClient(context: ctx, sshProfileID: kubeProfile.sshProfileID, ownerID: kubeProfile.id)
        return try await acquire(
            client: client,
            namespace: target.namespace,
            targetKind: target.targetKind,
            targetName: target.targetName,
            remotePort: target.remotePort
        )
    }

    func acquire(
        client: KubernetesClient,
        namespace: String,
        targetKind: String,
        targetName: String,
        remotePort: UInt16
    ) async throws -> Lease {
        let key = ForwardKey(
            clusterServer: client.context.serverURL.absoluteString,
            contextName: client.context.name,
            namespace: namespace,
            targetKind: targetKind.lowercased(),
            targetName: targetName,
            remotePort: remotePort
        )
        if let existingID = idByKey[key], let managed = managedByID[existingID] {
            managed.leases += 1
            return makeLease(for: managed)
        }

        let resolved = try await client.resolvePodAndPort(
            namespace: namespace,
            targetKind: targetKind,
            targetName: targetName,
            remotePort: remotePort
        )
        let listener = try LoopbackPortForwardListener(
            client: client,
            namespace: namespace,
            podName: resolved.podName,
            podPort: resolved.podPort
        )
        let forwardID = UUID()
        let summary = KubeActivePortForward(
            id: forwardID,
            clusterContext: client.context.name,
            namespace: namespace,
            targetKind: targetKind.lowercased(),
            targetName: targetName,
            resolvedPodName: resolved.podName,
            remotePort: remotePort,
            localPort: listener.localPort,
            startedAt: Date()
        )
        let managed = ManagedForward(
            summary: summary,
            key: key,
            listener: listener,
            leases: 1,
            pinnedByUser: false
        )
        managedByID[forwardID] = managed
        idByKey[key] = forwardID
        syncPublishedList()
        return makeLease(for: managed)
    }

    @discardableResult
    func startInteractiveForward(
        client: KubernetesClient,
        namespace: String,
        targetKind: String,
        targetName: String,
        remotePort: UInt16,
        preferredLocalPort: UInt16 = 0
    ) async throws -> KubeActivePortForward {
        let resolved = try await client.resolvePodAndPort(
            namespace: namespace,
            targetKind: targetKind,
            targetName: targetName,
            remotePort: remotePort
        )
        let listener = try LoopbackPortForwardListener(
            client: client,
            namespace: namespace,
            podName: resolved.podName,
            podPort: resolved.podPort,
            preferredLocalPort: preferredLocalPort
        )
        let forwardID = UUID()
        let summary = KubeActivePortForward(
            id: forwardID,
            clusterContext: client.context.name,
            namespace: namespace,
            targetKind: targetKind.lowercased(),
            targetName: targetName,
            resolvedPodName: resolved.podName,
            remotePort: remotePort,
            localPort: listener.localPort,
            startedAt: Date()
        )
        let managed = ManagedForward(
            summary: summary,
            key: nil,
            listener: listener,
            leases: 0,
            pinnedByUser: true
        )
        managedByID[forwardID] = managed
        syncPublishedList()
        return summary
    }

    func stopForward(_ id: UUID) {
        guard let managed = managedByID.removeValue(forKey: id) else { return }
        if let key = managed.key {
            idByKey.removeValue(forKey: key)
        }
        managed.listener.stop()
        syncPublishedList()
    }

    private func makeLease(for managed: ManagedForward) -> Lease {
        let fid = managed.summary.id
        return Lease(
            forwardID: fid,
            localPort: managed.summary.localPort,
            resolvedPodName: managed.summary.resolvedPodName,
            remotePort: managed.summary.remotePort,
            releaseBlock: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.releaseForwardLease(fid)
                }
            }
        )
    }

    private func releaseForwardLease(_ id: UUID) {
        guard let managed = managedByID[id] else { return }
        managed.leases = max(0, managed.leases - 1)
        if managed.leases == 0 && !managed.pinnedByUser {
            stopForward(id)
        }
    }

    private func syncPublishedList() {
        activeForwards = managedByID.values.map(\.summary).sorted { $0.startedAt > $1.startedAt }
    }
}

// MARK: - Loopback TCP -> K8s `/portforward` WebSocket Relay

private final class LoopbackPortForwardListener: @unchecked Sendable {
    let localPort: UInt16
    private let listenFD: Int32
    private var acceptTask: Task<Void, Never>?
    private let lock = NSLock()
    private var stopped = false

    init(
        client: KubernetesClient,
        namespace: String,
        podName: String,
        podPort: UInt16,
        preferredLocalPort: UInt16 = 0
    ) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw APIProblem(localized: "无法创建本地端口转发监听套接字。")
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = preferredLocalPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw APIProblem(localized: "无法在 127.0.0.1 绑定端口转发地址（端口可能已被占用）。")
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &boundLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            throw APIProblem(localized: "无法读取分配的本地转发端口。")
        }

        self.listenFD = fd
        self.localPort = UInt16(bigEndian: boundAddr.sin_port)

        self.acceptTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                var noSigPipe: Int32 = 1
                _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                if self?.isStopped == true {
                    Darwin.close(clientFD)
                    break
                }
                Task.detached(priority: .userInitiated) {
                    await Self.bridgeClientSocket(
                        clientFD: clientFD,
                        kubeClient: client,
                        namespace: namespace,
                        podName: podName,
                        podPort: podPort
                    )
                }
            }
        }
    }

    deinit { stop() }

    private var isStopped: Bool {
        lock.withLock { stopped }
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            return true
        }
        guard shouldClose else { return }
        acceptTask?.cancel()
        acceptTask = nil
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private static func bridgeClientSocket(
        clientFD: Int32,
        kubeClient: KubernetesClient,
        namespace: String,
        podName: String,
        podPort: UInt16
    ) async {
        let nsEnc = namespace.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? namespace
        let podEnc = podName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? podName
        guard let ws = try? await KubeChannelWebSocket.connect(
            context: kubeClient.context,
            sshProfileID: kubeClient.sshProfileID,
            ownerID: kubeClient.ownerID,
            path: "/api/v1/namespaces/\(nsEnc)/pods/\(podEnc)/portforward",
            queryItems: [URLQueryItem(name: "ports", value: String(podPort))]
        ) else {
            Darwin.close(clientFD)
            return
        }

        // Upload task: read local TCP socket -> send on K8s channel 0
        let uploadTask = Task.detached(priority: .userInitiated) {
            var buf = [UInt8](repeating: 0, count: 32_768)
            while !Task.isCancelled {
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n > 0 {
                    do {
                        try await ws.sendChannelData(channel: 0, payload: Data(buf[0..<n]))
                    } catch {
                        break
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            await ws.sendCloseFrame()
        }

        // Download task: read K8s WebSocket channel 0 (stripping initial 2-byte port header on channels 0 & 1)
        var strippedHeaderCh0 = false
        var strippedHeaderCh1 = false
        while let (ch, payload) = try? await ws.receiveChannelMessage() {
            if ch == 0 {
                var slice = payload
                if !strippedHeaderCh0 {
                    strippedHeaderCh0 = true
                    if slice.count >= 2 { slice = Data(slice.dropFirst(2)) }
                }
                if !slice.isEmpty {
                    let ok = slice.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> Bool in
                        guard let base = ptr.baseAddress else { return true }
                        var offset = 0
                        while offset < slice.count {
                            let w = Darwin.write(clientFD, base.advanced(by: offset), slice.count - offset)
                            if w > 0 { offset += w }
                            else if w < 0 && errno == EINTR { continue }
                            else { return false }
                        }
                        return true
                    }
                    if !ok { break }
                }
            } else if ch == 1 {
                if !strippedHeaderCh1 {
                    strippedHeaderCh1 = true
                } else if !payload.isEmpty {
                    // Remote port-forward error message on channel 1
                    break
                }
            }
        }

        uploadTask.cancel()
        ws.close()
        _ = Darwin.shutdown(clientFD, SHUT_RDWR)
        Darwin.close(clientFD)
    }
}
