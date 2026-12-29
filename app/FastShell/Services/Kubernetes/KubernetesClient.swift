import Foundation
import Security
import WorkbenchConnectors

/// Pure-Swift Kubernetes REST API client supporting mTLS (`SecIdentity`), Cluster CA, Bearer Token,
/// and automatic SSH tunnel routing via `SSHTunnelBroker`.
struct KubernetesClient: Sendable {
    let context: KubeResolvedContext
    let sshProfileID: UUID?
    let ownerID: UUID?
    private let clientIdentity: HTTPTransport.ClientIdentity?

    init(context: KubeResolvedContext, sshProfileID: UUID? = nil, ownerID: UUID? = nil) {
        self.context = context
        self.sshProfileID = sshProfileID
        self.ownerID = ownerID
        if let cert = context.clientCertPEM, let key = context.clientKeyPEM,
           let secId = KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key) {
            self.clientIdentity = HTTPTransport.ClientIdentity(secId)
        } else {
            self.clientIdentity = nil
        }
    }

    var secIdentityForWebSocket: SecIdentity? {
        guard let cert = context.clientCertPEM, let key = context.clientKeyPEM else { return nil }
        return KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key)
    }

    func resolveEffectiveAuth() async throws -> (bearerToken: String?, clientIdentity: HTTPTransport.ClientIdentity?, secIdentity: SecIdentity?) {
        if let token = context.bearerToken, !token.isEmpty {
            return (token, clientIdentity, secIdentityForWebSocket)
        }
        if clientIdentity != nil {
            return (nil, clientIdentity, secIdentityForWebSocket)
        }
        if let dynamic = try await KubeExecCredentialCache.shared.credential(for: context) {
            var dynIdentity: HTTPTransport.ClientIdentity?
            var dynSec: SecIdentity?
            if let cert = dynamic.clientCertificatePEM, let key = dynamic.clientKeyPEM,
               let loaded = KubeClientIdentityLoader.loadSecIdentity(certPEM: cert, keyPEM: key) {
                dynSec = loaded
                dynIdentity = HTTPTransport.ClientIdentity(loaded)
            }
            return (dynamic.token, dynIdentity, dynSec)
        }
        return (nil, nil, nil)
    }

    // MARK: - Discovery & Resource Listings

    func listNamespaces() async throws -> [String] {
        do {
            let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces")
            let items = (root["items"] as? [[String: Any]]) ?? []
            let names = items.compactMap { ($0["metadata"] as? [String: Any])?["name"] as? String }.sorted()
            return names.isEmpty ? [context.defaultNamespace] : names
        } catch {
            // Restricted RBAC users often lack cluster-wide namespaces list permission
            return [context.defaultNamespace]
        }
    }

    func listPods(namespace: String) async throws -> [KubePodItem] {
        let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces/\(encodeSeg(namespace))/pods")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap(Self.parsePod)
    }

    func listDeployments(namespace: String) async throws -> [KubeDeploymentItem] {
        let root = try await requestJSON(method: "GET", path: "/apis/apps/v1/namespaces/\(encodeSeg(namespace))/deployments")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap { item -> KubeDeploymentItem? in
            guard let meta = item["metadata"] as? [String: Any],
                  let name = meta["name"] as? String else { return nil }
            let ns = (meta["namespace"] as? String) ?? namespace
            let spec = (item["spec"] as? [String: Any]) ?? [:]
            let status = (item["status"] as? [String: Any]) ?? [:]
            let desired = (spec["replicas"] as? NSNumber)?.intValue ?? 1
            let ready = (status["readyReplicas"] as? NSNumber)?.intValue ?? 0
            let updated = (status["updatedReplicas"] as? NSNumber)?.intValue ?? 0
            let available = (status["availableReplicas"] as? NSNumber)?.intValue ?? 0
            let tplMeta = ((spec["template"] as? [String: Any])?["metadata"] as? [String: Any])
            let restartedAt = (tplMeta?["annotations"] as? [String: Any])?["kubectl.kubernetes.io/restartedAt"] as? String
            let tplSpec = ((spec["template"] as? [String: Any])?["spec"] as? [String: Any]) ?? [:]
            let containers = (tplSpec["containers"] as? [[String: Any]]) ?? []
            let images = containers.compactMap { $0["image"] as? String }
            return KubeDeploymentItem(
                name: name,
                namespace: ns,
                desiredReplicas: desired,
                readyReplicas: ready,
                updatedReplicas: updated,
                availableReplicas: available,
                images: images,
                createdAt: KubeAgeFormatter.parseTimestamp(meta["creationTimestamp"] as? String),
                restartedAtAnnotation: restartedAt
            )
        }
    }

    func listServices(namespace: String) async throws -> [KubeServiceItem] {
        let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces/\(encodeSeg(namespace))/services")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap(Self.parseService)
    }

    func listConfigMaps(namespace: String) async throws -> [KubeKeyValueResource] {
        let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces/\(encodeSeg(namespace))/configmaps")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap { Self.parseKeyValueResource($0, kind: .configMap, fallbackNamespace: namespace) }
    }

    func listSecrets(namespace: String) async throws -> [KubeKeyValueResource] {
        let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces/\(encodeSeg(namespace))/secrets")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap { Self.parseKeyValueResource($0, kind: .secret, fallbackNamespace: namespace) }
    }

    func listEvents(namespace: String) async throws -> [KubeEventItem] {
        let root = try await requestJSON(method: "GET", path: "/api/v1/namespaces/\(encodeSeg(namespace))/events")
        let items = (root["items"] as? [[String: Any]]) ?? []
        return items.compactMap { Self.parseEvent($0, fallbackNamespace: namespace) }
            .sorted { a, b in
                let da = a.effectiveDate ?? .distantPast
                let db = b.effectiveDate ?? .distantPast
                if da != db { return da > db }
                if a.isWarning != b.isWarning { return a.isWarning && !b.isWarning }
                return a.name > b.name
            }
    }

    // MARK: - Pod Logs, Rollout Restart, ConfigMap / Secret Update & Service Target Resolution

    func fetchPodLogs(
        namespace: String,
        pod: String,
        container: String?,
        tailLines: Int = 300,
        sinceSeconds: Int? = nil,
        previous: Bool = false
    ) async throws -> String {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "tailLines", value: String(max(10, min(5_000, tailLines)))),
            URLQueryItem(name: "timestamps", value: "true")
        ]
        if let container, !container.isEmpty {
            query.append(URLQueryItem(name: "container", value: container))
        }
        if let sinceSeconds, sinceSeconds > 0 {
            query.append(URLQueryItem(name: "sinceSeconds", value: String(sinceSeconds)))
        }
        if previous {
            query.append(URLQueryItem(name: "previous", value: "true"))
        }
        let resp = try await sendRaw(
            method: "GET",
            path: "/api/v1/namespaces/\(encodeSeg(namespace))/pods/\(encodeSeg(pod))/log",
            query: query,
            contentType: nil,
            body: nil
        )
        return String(decoding: resp.body, as: UTF8.self)
    }

    func streamPodLogs(
        namespace: String,
        pod: String,
        container: String?,
        tailLines: Int = 300,
        previous: Bool = false
    ) -> AsyncThrowingStream<String, Error> {
        let copy = self
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                if previous {
                    do {
                        let full = try await copy.fetchPodLogs(
                            namespace: namespace,
                            pod: pod,
                            container: container,
                            tailLines: tailLines,
                            previous: true
                        )
                        if !full.isEmpty { continuation.yield(full) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    return
                }

                var lease: SSHTunnelBroker.Lease?
                var sessionToClose: URLSession?
                defer {
                    sessionToClose?.invalidateAndCancel()
                    lease?.release()
                }
                do {
                    guard var comps = URLComponents(url: copy.context.serverURL, resolvingAgainstBaseURL: false) else {
                        throw KubeconfigError.invalidServerURL(copy.context.serverURL.absoluteString)
                    }
                    let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
                    comps.path = basePath + "/api/v1/namespaces/\(copy.encodeSeg(namespace))/pods/\(copy.encodeSeg(pod))/log"
                    var query: [URLQueryItem] = [
                        URLQueryItem(name: "follow", value: "true"),
                        URLQueryItem(name: "timestamps", value: "true"),
                        URLQueryItem(name: "tailLines", value: String(max(10, min(5_000, tailLines))))
                    ]
                    if let container, !container.isEmpty {
                        query.append(URLQueryItem(name: "container", value: container))
                    }
                    comps.queryItems = query
                    guard let url = comps.url else {
                        throw KubeconfigError.invalidServerURL(comps.path)
                    }

                    let auth = try await copy.resolveEffectiveAuth()
                    if let sshID = copy.sshProfileID, let host = url.host {
                        let remotePort = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)) ?? 6443
                        let oid = copy.ownerID
                        lease = try await MainActor.run {
                            Task { @MainActor in
                                try await SSHTunnelBroker.shared.acquire(
                                    sshProfileID: sshID,
                                    remoteHost: host,
                                    remotePort: remotePort,
                                    label: "K8s Logs · \(host):\(remotePort)",
                                    ownerID: oid
                                )
                            }
                        }.value
                    }

                    let customCADERs: [Data]? = if !copy.context.insecureSkipTLSVerify,
                                                    let ca = copy.context.caPEM?.trimmingCharacters(in: .whitespacesAndNewlines),
                                                    !ca.isEmpty {
                        try HTTPTransport.decodeCAPEMToDERCertificates(ca)
                    } else {
                        nil
                    }

                    let config = URLSessionConfiguration.ephemeral
                    config.tlsMinimumSupportedProtocolVersion = .TLSv12
                    config.httpShouldSetCookies = false
                    config.urlCredentialStorage = nil
                    config.urlCache = nil
                    config.requestCachePolicy = .reloadIgnoringLocalCacheData
                    config.timeoutIntervalForRequest = 300
                    config.timeoutIntervalForResource = 86_400
                    if let localPort = lease?.localPort, localPort > 0 {
                        HTTPTunnelSessionBuilder.configure(config)
                    }

                    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
                    req.httpMethod = "GET"
                    req.setValue("text/plain, */*", forHTTPHeaderField: "Accept")
                    if let token = auth.bearerToken, !token.isEmpty {
                        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    }
                    if let localPort = lease?.localPort, localPort > 0 {
                        req = HTTPTunnelSessionBuilder.decorate(
                            req,
                            tunnelLocalPort: localPort,
                            insecureSkipTLSVerify: copy.context.insecureSkipTLSVerify,
                            customCADERs: customCADERs,
                            clientIdentity: auth.clientIdentity
                        )
                    }

                    let delegate = KubeStreamingTLSDelegate(
                        insecureSkipTLSVerify: copy.context.insecureSkipTLSVerify,
                        customCADERs: customCADERs,
                        secIdentity: auth.secIdentity
                    )
                    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                    sessionToClose = session

                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw APIProblem(localized: "Kubernetes 日志流未返回有效的 HTTP 响应。")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var errBytes = Data()
                        for try await b in bytes {
                            errBytes.append(b)
                            if errBytes.count >= 1024 { break }
                        }
                        if let errObj = (try? JSONSerialization.jsonObject(with: errBytes)) as? [String: Any],
                           let msg = errObj["message"] as? String {
                            throw APIProblem("K8s HTTP \(http.statusCode): \(msg)")
                        }
                        let snippet = String(decoding: errBytes, as: UTF8.self)
                        throw APIProblem("K8s HTTP \(http.statusCode): \(snippet)")
                    }

                    var lineBuffer: [UInt8] = []
                    lineBuffer.reserveCapacity(512)
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        lineBuffer.append(byte)
                        if byte == 0x0A || lineBuffer.count >= 8_192 {
                            let chunk = String(decoding: lineBuffer, as: UTF8.self)
                            lineBuffer.removeAll(keepingCapacity: true)
                            continuation.yield(chunk)
                        }
                    }
                    if !lineBuffer.isEmpty && !Task.isCancelled {
                        continuation.yield(String(decoding: lineBuffer, as: UTF8.self))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func rolloutRestartDeployment(namespace: String, name: String) async throws {
        let iso = ISO8601DateFormatter().string(from: Date())
        let patch: [String: Any] = [
            "spec": [
                "template": [
                    "metadata": [
                        "annotations": [
                            "kubectl.kubernetes.io/restartedAt": iso
                        ]
                    ]
                ]
            ]
        ]
        let body = try JSONSerialization.data(withJSONObject: patch)
        _ = try await sendRaw(
            method: "PATCH",
            path: "/apis/apps/v1/namespaces/\(encodeSeg(namespace))/deployments/\(encodeSeg(name))",
            query: [],
            contentType: "application/strategic-merge-patch+json",
            body: body
        )
    }

    func updateKeyValueResource(_ resource: KubeKeyValueResource, updatedEntries: [String: String]) async throws {
        guard var rawObj = try JSONSerialization.jsonObject(with: Data(resource.rawResourceJSON.utf8)) as? [String: Any] else {
            throw APIProblem(localized: "无法解析原始 Kubernetes 资源定义。")
        }
        switch resource.kind {
        case .configMap:
            rawObj["data"] = updatedEntries
        case .secret:
            var encodedData: [String: String] = [:]
            for (k, v) in updatedEntries {
                if v.hasPrefix("base64:") {
                    encodedData[k] = String(v.dropFirst(7))
                } else {
                    encodedData[k] = Data(v.utf8).base64EncodedString()
                }
            }
            rawObj["data"] = encodedData
            rawObj.removeValue(forKey: "stringData")
        }
        let body = try JSONSerialization.data(withJSONObject: rawObj)
        let collection = resource.kind == .configMap ? "configmaps" : "secrets"
        _ = try await sendRaw(
            method: "PUT",
            path: "/api/v1/namespaces/\(encodeSeg(resource.namespace))/\(collection)/\(encodeSeg(resource.name))",
            query: [],
            contentType: "application/json",
            body: body
        )
    }

    func resolvePodAndPort(namespace: String, targetKind: String, targetName: String, remotePort: UInt16) async throws -> (podName: String, podPort: UInt16) {
        if targetKind.lowercased() == "pod" {
            return (targetName, remotePort)
        }
        let svcRoot = try await requestJSON(
            method: "GET",
            path: "/api/v1/namespaces/\(encodeSeg(namespace))/services/\(encodeSeg(targetName))"
        )
        guard let svc = Self.parseService(svcRoot), !svc.selector.isEmpty else {
            throw APIProblem(localized: "Service「\(targetName)」没有配置 Pod Selector，无法定位后端 Pod。")
        }
        let labelSelector = svc.selector.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        let podsRoot = try await requestJSON(
            method: "GET",
            path: "/api/v1/namespaces/\(encodeSeg(namespace))/pods",
            query: [URLQueryItem(name: "labelSelector", value: labelSelector)]
        )
        let rawPodItems = (podsRoot["items"] as? [[String: Any]]) ?? []
        let parsedPods = rawPodItems.compactMap(Self.parsePod)
        guard let chosenPod = parsedPods.first(where: \.isHealthy) ?? parsedPods.first(where: { $0.phase == "Running" }) ?? parsedPods.first else {
            throw APIProblem(localized: "Service「\(targetName)」当前没有运行中的后端 Pod。")
        }

        // Resolve named targetPort if Service port maps to a container port name
        var resolvedPort = remotePort
        if let matchedPort = svc.ports.first(where: { $0.port == remotePort }) {
            if let numeric = UInt16(matchedPort.targetPortString), numeric > 0 {
                resolvedPort = numeric
            } else if let rawPod = rawPodItems.first(where: { (($0["metadata"] as? [String: Any])?["name"] as? String) == chosenPod.name }),
                      let containers = ((rawPod["spec"] as? [String: Any])?["containers"] as? [[String: Any]]) {
                for c in containers {
                    if let cPorts = c["ports"] as? [[String: Any]],
                       let found = cPorts.first(where: { ($0["name"] as? String) == matchedPort.targetPortString }),
                       let cp = (found["containerPort"] as? NSNumber)?.uint16Value, cp > 0 {
                        resolvedPort = cp
                        break
                    }
                }
            }
        }
        return (chosenPod.name, resolvedPort)
    }

    // MARK: - Transport & Parsers

    private func encodeSeg(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s
    }

    private func requestJSON(method: String, path: String, query: [URLQueryItem] = []) async throws -> [String: Any] {
        let resp = try await sendRaw(method: method, path: path, query: query, contentType: nil, body: nil)
        guard let obj = try JSONSerialization.jsonObject(with: resp.body) as? [String: Any] else {
            throw APIProblem(localized: "Kubernetes API 返回了非 JSON 响应。")
        }
        return obj
    }

    private func sendRaw(
        method: String,
        path: String,
        query: [URLQueryItem],
        contentType: String?,
        body: Data?,
        allowExecRetry: Bool = true
    ) async throws -> HTTPTransport.Response {
        guard var comps = URLComponents(url: context.serverURL, resolvingAgainstBaseURL: false) else {
            throw KubeconfigError.invalidServerURL(context.serverURL.absoluteString)
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + path
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else {
            throw KubeconfigError.invalidServerURL(path)
        }

        let auth = try await resolveEffectiveAuth()
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let token = auth.bearerToken, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        var lease: SSHTunnelBroker.Lease?
        defer { lease?.release() }
        if let sshID = sshProfileID, let host = url.host {
            let remotePort = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)) ?? 6443
            let oid = ownerID
            let acquired = try await MainActor.run {
                Task { @MainActor in
                    try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: host,
                        remotePort: remotePort,
                        label: "K8s API · \(host):\(remotePort)",
                        ownerID: oid
                    )
                }
            }.value
            lease = acquired
        }

        let connector = try WorkbenchConnectorCatalog.require(HTTPConnector.self)
        let session = try await connector.connect(nil, credential: auth.clientIdentity)
        let response: HTTPTransport.Response
        do {
            response = try await session.performOperation(HTTPOperation(
                urlRequest: req,
                followsRedirects: false,
                tunnelLocalPort: lease?.localPort,
                insecureSkipTLSVerify: context.insecureSkipTLSVerify,
                customCAPEM: context.insecureSkipTLSVerify ? nil : context.caPEM
            ))
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        if response.statusCode == 401, allowExecRetry, context.execConfig != nil, context.bearerToken == nil {
            await KubeExecCredentialCache.shared.invalidate(for: context)
            return try await sendRaw(
                method: method,
                path: path,
                query: query,
                contentType: contentType,
                body: body,
                allowExecRetry: false
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            if let errObj = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
               let msg = errObj["message"] as? String {
                throw APIProblem("K8s HTTP \(response.statusCode): \(msg)")
            }
            let snippet = String(decoding: response.body.prefix(300), as: UTF8.self)
            throw APIProblem("K8s HTTP \(response.statusCode): \(snippet)")
        }
        return response
    }

    private static func parsePod(_ item: [String: Any]) -> KubePodItem? {
        guard let meta = item["metadata"] as? [String: Any],
              let name = meta["name"] as? String else { return nil }
        let ns = (meta["namespace"] as? String) ?? "default"
        let labels = (meta["labels"] as? [String: String]) ?? [:]
        let spec = (item["spec"] as? [String: Any]) ?? [:]
        let status = (item["status"] as? [String: Any]) ?? [:]
        let phase = (status["phase"] as? String) ?? "Unknown"
        let podIP = (status["podIP"] as? String) ?? "—"
        let nodeName = (spec["nodeName"] as? String) ?? "—"
        let specContainers = ((spec["containers"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        let statuses = (status["containerStatuses"] as? [[String: Any]]) ?? []
        let readyCount = statuses.filter { ($0["ready"] as? Bool) == true }.count
        let restarts = statuses.reduce(0) { $0 + ((($1["restartCount"] as? NSNumber)?.intValue) ?? 0) }
        return KubePodItem(
            name: name,
            namespace: ns,
            phase: phase,
            readyContainers: readyCount,
            totalContainers: max(specContainers.count, statuses.count),
            restarts: restarts,
            podIP: podIP,
            nodeName: nodeName,
            createdAt: KubeAgeFormatter.parseTimestamp(meta["creationTimestamp"] as? String),
            containers: specContainers,
            labels: labels
        )
    }

    private static func parseService(_ item: [String: Any]) -> KubeServiceItem? {
        guard let meta = item["metadata"] as? [String: Any],
              let name = meta["name"] as? String else { return nil }
        let ns = (meta["namespace"] as? String) ?? "default"
        let spec = (item["spec"] as? [String: Any]) ?? [:]
        let svcType = (spec["type"] as? String) ?? "ClusterIP"
        let clusterIP = (spec["clusterIP"] as? String) ?? "—"
        let selector = (spec["selector"] as? [String: String]) ?? [:]
        let extIPs = (spec["externalIPs"] as? [String]) ?? []
        let rawPorts = (spec["ports"] as? [[String: Any]]) ?? []
        let ports: [KubeServicePort] = rawPorts.compactMap { p in
            guard let portNum = (p["port"] as? NSNumber)?.uint16Value, portNum > 0 else { return nil }
            let pName = (p["name"] as? String) ?? ""
            let proto = (p["protocol"] as? String) ?? "TCP"
            let targetStr: String = if let s = p["targetPort"] as? String { s }
            else if let n = p["targetPort"] as? NSNumber { n.stringValue }
            else { String(portNum) }
            let nodePort = (p["nodePort"] as? NSNumber)?.uint16Value
            return KubeServicePort(name: pName, port: portNum, targetPortString: targetStr, nodePort: nodePort, proto: proto)
        }
        return KubeServiceItem(
            name: name,
            namespace: ns,
            serviceType: svcType,
            clusterIP: clusterIP,
            externalIPs: extIPs,
            ports: ports,
            selector: selector,
            createdAt: KubeAgeFormatter.parseTimestamp(meta["creationTimestamp"] as? String)
        )
    }

    private static func parseKeyValueResource(_ item: [String: Any], kind: KubeKeyValueResource.Kind, fallbackNamespace: String) -> KubeKeyValueResource? {
        guard let meta = item["metadata"] as? [String: Any],
              let name = meta["name"] as? String else { return nil }
        let ns = (meta["namespace"] as? String) ?? fallbackNamespace
        let secretType = item["type"] as? String
        var entries: [String: String] = [:]
        if let dataMap = item["data"] as? [String: Any] {
            for (k, rawVal) in dataMap {
                guard let str = rawVal as? String else { continue }
                if kind == .secret {
                    if let decoded = Data(base64Encoded: str) {
                        if let utf8 = String(data: decoded, encoding: .utf8) {
                            entries[k] = utf8
                        } else {
                            entries[k] = "base64:" + str
                        }
                    } else {
                        entries[k] = str
                    }
                } else {
                    entries[k] = str
                }
            }
        }
        var sanitized = item
        if var m = sanitized["metadata"] as? [String: Any] {
            m.removeValue(forKey: "managedFields")
            sanitized["metadata"] = m
        }
        let rawJSONData = (try? JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        return KubeKeyValueResource(
            kind: kind,
            name: name,
            namespace: ns,
            secretType: secretType,
            entries: entries,
            rawResourceJSON: String(decoding: rawJSONData, as: UTF8.self),
            createdAt: KubeAgeFormatter.parseTimestamp(meta["creationTimestamp"] as? String)
        )
    }

    private static func parseEvent(_ item: [String: Any], fallbackNamespace: String) -> KubeEventItem? {
        guard let meta = item["metadata"] as? [String: Any],
              let name = meta["name"] as? String else { return nil }
        let ns = (meta["namespace"] as? String) ?? fallbackNamespace
        let type = (item["type"] as? String) ?? "Normal"
        let reason = (item["reason"] as? String) ?? "—"
        let message = ((item["message"] as? String) ?? (item["note"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let involved = (item["involvedObject"] as? [String: Any]) ?? (item["regarding"] as? [String: Any]) ?? [:]
        let involvedKind = (involved["kind"] as? String) ?? ""
        let involvedName = (involved["name"] as? String) ?? ""
        let seriesCount = ((item["series"] as? [String: Any])?["count"] as? NSNumber)?.intValue
        let count = (item["count"] as? NSNumber)?.intValue
            ?? (item["deprecatedCount"] as? NSNumber)?.intValue
            ?? seriesCount
            ?? 1
        let sourceObj = (item["source"] as? [String: Any]) ?? (item["deprecatedSource"] as? [String: Any]) ?? [:]
        let sourceComponent = (sourceObj["component"] as? String)
            ?? (item["reportingController"] as? String)
            ?? ""
        let firstTS = KubeAgeFormatter.parseTimestamp(
            (item["firstTimestamp"] as? String)
                ?? (item["deprecatedFirstTimestamp"] as? String)
                ?? (meta["creationTimestamp"] as? String)
        )
        let lastTS = KubeAgeFormatter.parseTimestamp(
            (item["lastTimestamp"] as? String)
                ?? (item["eventTime"] as? String)
                ?? (item["deprecatedLastTimestamp"] as? String)
                ?? (meta["creationTimestamp"] as? String)
        )
        return KubeEventItem(
            name: name,
            namespace: ns,
            type: type,
            reason: reason,
            involvedKind: involvedKind,
            involvedName: involvedName,
            message: message,
            count: max(1, count),
            sourceComponent: sourceComponent,
            firstTimestamp: firstTS,
            lastTimestamp: lastTS
        )
    }
}

private final class KubeStreamingTLSDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let insecureSkipTLSVerify: Bool
    private let customCADERs: [Data]?
    private let clientCredential: URLCredential?

    init(insecureSkipTLSVerify: Bool, customCADERs: [Data]?, secIdentity: SecIdentity?) {
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.customCADERs = customCADERs
        self.clientCredential = secIdentity.map { URLCredential(identity: $0, certificates: nil, persistence: .none) }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            if insecureSkipTLSVerify {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            if let customCADERs, !customCADERs.isEmpty {
                let certs = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                guard certs.count == customCADERs.count else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                let policy = SecPolicyCreateSSL(true, space.host as CFString)
                SecTrustSetPolicies(trust, policy)
                SecTrustSetAnchorCertificates(trust, certs as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                if SecTrustEvaluateWithError(trust, nil) {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
                return
            }
            completionHandler(.performDefaultHandling, nil)
        case NSURLAuthenticationMethodClientCertificate:
            if let clientCredential, challenge.previousFailureCount == 0 {
                completionHandler(.useCredential, clientCredential)
            } else {
                completionHandler(.rejectProtectionSpace, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
