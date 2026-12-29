import Darwin
import Foundation
import Security
import WorkbenchConnectors

struct KubeExecEnvVar: Equatable, Hashable, Sendable {
    let name: String
    let value: String
}

struct KubeExecConfig: Equatable, Hashable, Sendable {
    let apiVersion: String
    let command: String
    let args: [String]
    let env: [KubeExecEnvVar]
    let installHint: String?
    let provideClusterInfo: Bool
    let interactiveMode: String?
    let kubeconfigDir: String?
}

struct KubeResolvedContext: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let clusterName: String
    let serverURL: URL
    let caPEM: String?
    let insecureSkipTLSVerify: Bool
    let userName: String
    let bearerToken: String?
    let clientCertPEM: String?
    let clientKeyPEM: String?
    let execConfig: KubeExecConfig?
    let defaultNamespace: String

    init(
        name: String,
        clusterName: String,
        serverURL: URL,
        caPEM: String?,
        insecureSkipTLSVerify: Bool,
        userName: String,
        bearerToken: String?,
        clientCertPEM: String?,
        clientKeyPEM: String?,
        execConfig: KubeExecConfig? = nil,
        defaultNamespace: String
    ) {
        self.name = name
        self.clusterName = clusterName
        self.serverURL = serverURL
        self.caPEM = caPEM
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.userName = userName
        self.bearerToken = bearerToken
        self.clientCertPEM = clientCertPEM
        self.clientKeyPEM = clientKeyPEM
        self.execConfig = execConfig
        self.defaultNamespace = defaultNamespace
    }
}

struct KubeconfigDocument: Equatable, Sendable {
    let currentContext: String
    let contexts: [KubeResolvedContext]
}

enum KubeconfigError: LocalizedError {
    case missingConfig
    case invalidYAML(String)
    case noContexts
    case contextNotFound(String)
    case invalidServerURL(String)
    case execPluginFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig:
            WorkbenchLocalization.string("未找到有效的 kubeconfig 配置或 API Server 地址。")
        case let .invalidYAML(detail):
            WorkbenchLocalization.string("无法解析 kubeconfig YAML：\(detail)")
        case .noContexts:
            WorkbenchLocalization.string("kubeconfig 中未包含可用的集群上下文 (contexts)。")
        case let .contextNotFound(name):
            WorkbenchLocalization.string("kubeconfig 中未找到指定的集群上下文「\(name)」，已阻止默认连接其它集群。")
        case let .invalidServerURL(raw):
            WorkbenchLocalization.string("Kubernetes API Server 地址无效：\(raw)")
        case let .execPluginFailed(detail):
            WorkbenchLocalization.string("Kubernetes 动态认证插件 (user.exec) 执行失败：\(detail)")
        }
    }
}

enum KubeconfigParser {
    static let maxKubeconfigBytes = 2 * 1024 * 1024

    static func resolve(for profile: ServiceProfile, secret: String?) throws -> KubeconfigDocument {
        let opts = profile.kubernetes ?? KubernetesOptions()
        let trimmedYAML = opts.kubeconfigYAML?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedPath = opts.kubeconfigPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedYAML.isEmpty {
            return try parseYAML(
                trimmedYAML,
                baseDir: nil,
                preferredContext: opts.contextName,
                overrideNamespace: opts.defaultNamespace,
                overrideToken: opts.useBearerToken ? secret : nil,
                forceInsecure: opts.insecureSkipTLSVerify
            )
        }

        if !trimmedPath.isEmpty {
            let expanded = (trimmedPath as NSString).expandingTildeInPath
            let fileURL = URL(fileURLWithPath: expanded)
            guard let data = try? Data(contentsOf: fileURL),
                  data.count <= maxKubeconfigBytes,
                  let yamlText = String(data: data, encoding: .utf8) else {
                throw KubeconfigError.missingConfig
            }
            return try parseYAML(
                yamlText,
                baseDir: fileURL.deletingLastPathComponent(),
                preferredContext: opts.contextName,
                overrideNamespace: opts.defaultNamespace,
                overrideToken: opts.useBearerToken ? secret : nil,
                forceInsecure: opts.insecureSkipTLSVerify
            )
        }

        // Direct API Server endpoint + Bearer Token mode (without kubeconfig file)
        let hostText = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostText.isEmpty, hostText != "127.0.0.1" || secret?.isEmpty == false else {
            // Try default ~/.kube/config if available
            let defaultPath = (NSHomeDirectory() as NSString).appendingPathComponent(".kube/config")
            if FileManager.default.isReadableFile(atPath: defaultPath),
               let data = try? Data(contentsOf: URL(fileURLWithPath: defaultPath)),
               data.count <= maxKubeconfigBytes,
               let yamlText = String(data: data, encoding: .utf8) {
                return try parseYAML(
                    yamlText,
                    baseDir: URL(fileURLWithPath: defaultPath).deletingLastPathComponent(),
                    preferredContext: opts.contextName,
                    overrideNamespace: opts.defaultNamespace,
                    overrideToken: opts.useBearerToken ? secret : nil,
                    forceInsecure: opts.insecureSkipTLSVerify
                )
            }
            guard !hostText.isEmpty else { throw KubeconfigError.missingConfig }
            return try buildDirectDocument(profile: profile, opts: opts, token: secret)
        }
        return try buildDirectDocument(profile: profile, opts: opts, token: secret)
    }

    private static func buildDirectDocument(
        profile: ServiceProfile,
        opts: KubernetesOptions,
        token: String?
    ) throws -> KubeconfigDocument {
        let hostBracketed = profile.host.contains(":") ? "[\(profile.host)]" : profile.host
        let rawURL = "https://\(hostBracketed):\(profile.port)"
        guard let url = URL(string: rawURL) else {
            throw KubeconfigError.invalidServerURL(rawURL)
        }
        let ctxName = (opts.contextName?.isEmpty == false) ? opts.contextName! : profile.name
        let ns = opts.defaultNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctx = KubeResolvedContext(
            name: ctxName.isEmpty ? "default" : ctxName,
            clusterName: profile.host,
            serverURL: url,
            caPEM: profile.caPEM,
            insecureSkipTLSVerify: opts.insecureSkipTLSVerify,
            userName: profile.user.isEmpty ? "token-user" : profile.user,
            bearerToken: token,
            clientCertPEM: nil,
            clientKeyPEM: nil,
            defaultNamespace: ns.isEmpty ? "default" : ns
        )
        return KubeconfigDocument(currentContext: ctx.name, contexts: [ctx])
    }

    static func parseYAML(
        _ yamlText: String,
        baseDir: URL?,
        preferredContext: String? = nil,
        overrideNamespace: String? = nil,
        overrideToken: String? = nil,
        forceInsecure: Bool = false
    ) throws -> KubeconfigDocument {
        let parsedAny: Any
        do {
            parsedAny = try PureSwiftYAMLParser.parse(yamlText)
        } catch {
            throw KubeconfigError.invalidYAML(error.localizedDescription)
        }
        guard let root = parsedAny as? [String: Any] else {
            throw KubeconfigError.invalidYAML("Root is not a mapping")
        }

        var clustersByName: [String: [String: Any]] = [:]
        if let clusters = root["clusters"] as? [Any] {
            for item in clusters {
                if let dict = item as? [String: Any],
                   let name = dict["name"] as? String,
                   let spec = dict["cluster"] as? [String: Any] {
                    clustersByName[name] = spec
                }
            }
        }

        var usersByName: [String: [String: Any]] = [:]
        if let users = root["users"] as? [Any] {
            for item in users {
                if let dict = item as? [String: Any],
                   let name = dict["name"] as? String,
                   let spec = dict["user"] as? [String: Any] {
                    usersByName[name] = spec
                }
            }
        }

        var resolvedContexts: [KubeResolvedContext] = []
        if let contexts = root["contexts"] as? [Any] {
            for item in contexts {
                guard let dict = item as? [String: Any],
                      let ctxName = dict["name"] as? String,
                      let ctxSpec = dict["context"] as? [String: Any],
                      let clusterName = ctxSpec["cluster"] as? String,
                      let clusterSpec = clustersByName[clusterName] else {
                    continue
                }
                let rawServer = (clusterSpec["server"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard let serverURL = URL(string: rawServer), serverURL.host != nil else { continue }

                let caPEM = decodePEMField(
                    base64Value: clusterSpec["certificate-authority-data"] as? String,
                    filePath: clusterSpec["certificate-authority"] as? String,
                    baseDir: baseDir
                )
                let skipVerify = forceInsecure || ((clusterSpec["insecure-skip-tls-verify"] as? Bool) == true)

                let userName = (ctxSpec["user"] as? String) ?? ""
                let userSpec = usersByName[userName] ?? [:]

                let certPEM = decodePEMField(
                    base64Value: userSpec["client-certificate-data"] as? String,
                    filePath: userSpec["client-certificate"] as? String,
                    baseDir: baseDir
                )
                let keyPEM = decodePEMField(
                    base64Value: userSpec["client-key-data"] as? String,
                    filePath: userSpec["client-key"] as? String,
                    baseDir: baseDir
                )

                var token = overrideToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                if token == nil || token?.isEmpty == true {
                    token = (userSpec["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if (token == nil || token?.isEmpty == true),
                   let tokenFile = userSpec["tokenFile"] as? String,
                   let fileText = readRelativeFile(tokenFile, baseDir: baseDir) {
                    token = fileText.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                // Legacy GKE / OIDC auth-provider fallback when static access-token / id-token is present
                var execCfg = parseExecConfig(userSpec["exec"], baseDir: baseDir)
                if let authProvider = userSpec["auth-provider"] as? [String: Any],
                   let apCfg = authProvider["config"] as? [String: Any] {
                    if (token == nil || token?.isEmpty == true) {
                        if let accessTok = (apCfg["access-token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !accessTok.isEmpty {
                            token = accessTok
                        } else if let idTok = (apCfg["id-token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !idTok.isEmpty {
                            token = idTok
                        }
                    }
                    if execCfg == nil,
                       let cmdPath = (apCfg["cmd-path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !cmdPath.isEmpty {
                        let rawArgs = (apCfg["cmd-args"] as? String) ?? ""
                        let splitArgs = rawArgs.split(whereSeparator: \.isWhitespace).map(String.init)
                        execCfg = KubeExecConfig(
                            apiVersion: "client.authentication.k8s.io/v1",
                            command: cmdPath,
                            args: splitArgs,
                            env: [],
                            installHint: nil,
                            provideClusterInfo: false,
                            interactiveMode: "Never",
                            kubeconfigDir: baseDir?.path
                        )
                    }
                }

                let ctxNS = (ctxSpec["namespace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let overrideNS = overrideNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let finalNS = !ctxNS.isEmpty ? ctxNS : (!overrideNS.isEmpty ? overrideNS : "default")

                resolvedContexts.append(KubeResolvedContext(
                    name: ctxName,
                    clusterName: clusterName,
                    serverURL: serverURL,
                    caPEM: caPEM,
                    insecureSkipTLSVerify: skipVerify,
                    userName: userName,
                    bearerToken: (token?.isEmpty == false) ? token : nil,
                    clientCertPEM: certPEM,
                    clientKeyPEM: keyPEM,
                    execConfig: execCfg,
                    defaultNamespace: finalNS
                ))
            }
        }

        guard !resolvedContexts.isEmpty else {
            throw KubeconfigError.noContexts
        }

        let yamlCurrent = (root["current-context"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preferred = preferredContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chosen: String
        if !preferred.isEmpty, resolvedContexts.contains(where: { $0.name == preferred }) {
            chosen = preferred
        } else if !yamlCurrent.isEmpty, resolvedContexts.contains(where: { $0.name == yamlCurrent }) {
            chosen = yamlCurrent
        } else {
            chosen = resolvedContexts[0].name
        }

        return KubeconfigDocument(currentContext: chosen, contexts: resolvedContexts)
    }

    private static func parseExecConfig(_ rawExec: Any?, baseDir: URL?) -> KubeExecConfig? {
        guard let execDict = rawExec as? [String: Any],
              let rawCommand = (execDict["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty else {
            return nil
        }
        let apiVersion = (execDict["apiVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "client.authentication.k8s.io/v1"
        let args: [String] = (execDict["args"] as? [Any])?.compactMap { item in
            if let s = item as? String { return s }
            if let n = item as? NSNumber { return n.stringValue }
            return nil
        } ?? []
        var envVars: [KubeExecEnvVar] = []
        if let rawEnv = execDict["env"] as? [Any] {
            for entry in rawEnv {
                guard let map = entry as? [String: Any],
                      let name = (map["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                let val: String = if let s = map["value"] as? String { s }
                else if let n = map["value"] as? NSNumber { n.stringValue }
                else { "" }
                envVars.append(KubeExecEnvVar(name: name, value: val))
            }
        }
        let installHint = (execDict["installHint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let provideClusterInfo = (execDict["provideClusterInfo"] as? Bool) == true
        let interactiveMode = (execDict["interactiveMode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return KubeExecConfig(
            apiVersion: apiVersion.isEmpty ? "client.authentication.k8s.io/v1" : apiVersion,
            command: rawCommand,
            args: args,
            env: envVars,
            installHint: (installHint?.isEmpty == false) ? installHint : nil,
            provideClusterInfo: provideClusterInfo,
            interactiveMode: interactiveMode,
            kubeconfigDir: baseDir?.path
        )
    }

    private static func decodePEMField(base64Value: String?, filePath: String?, baseDir: URL?) -> String? {
        if let b64 = base64Value?.trimmingCharacters(in: .whitespacesAndNewlines), !b64.isEmpty {
            let clean = b64.filter { !$0.isWhitespace }
            if let decoded = Data(base64Encoded: clean),
               let pem = String(data: decoded, encoding: .utf8),
               pem.contains("-----BEGIN") {
                return pem
            }
            if b64.contains("-----BEGIN") { return b64 }
        }
        if let filePath, let text = readRelativeFile(filePath, baseDir: baseDir), text.contains("-----BEGIN") {
            return text
        }
        return nil
    }

    private static func readRelativeFile(_ path: String, baseDir: URL?) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        let url: URL = if expanded.hasPrefix("/") {
            URL(fileURLWithPath: expanded)
        } else if let baseDir {
            baseDir.appendingPathComponent(expanded)
        } else {
            URL(fileURLWithPath: expanded)
        }
        guard let data = try? Data(contentsOf: url), data.count <= 256 * 1024 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum KubeClientIdentityLoader {
    /// Converts PEM client certificate + private key from `kubeconfig` into an in-memory `SecIdentity`
    /// without persisting items into the user's login Keychain.
    static func loadSecIdentity(certPEM: String, keyPEM: String) -> SecIdentity? {
        guard let scratch = try? JDBCScratch(prefix: "fastshell-k8s-mtls") else { return nil }
        let pemFile = scratch.url.appendingPathComponent("client.pem")
        let pass = UUID().uuidString + UUID().uuidString
        var combined = Data((certPEM + "\n" + keyPEM).utf8)
        defer {
            combined.resetBytes(in: 0..<combined.count)
            if var zero = try? Data(repeating: 0, count: combined.count) {
                try? zero.write(to: pemFile)
                zero.resetBytes(in: 0..<zero.count)
            }
            try? FileManager.default.removeItem(at: pemFile)
        }
        let fd = Darwin.open(pemFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let writtenOk = combined.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return Darwin.write(fd, base, combined.count) == combined.count
        }
        Darwin.close(fd)
        guard writtenOk else { return nil }

        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = ["pkcs12", "-export", "-in", pemFile.path, "-passout", "env:FS_K8S_P12_PASS"]
        proc.environment = ["PATH": "/usr/bin:/bin", "FS_K8S_P12_PASS": pass, "HOME": scratch.url.path]
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let p12Data = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, !p12Data.isEmpty else { return nil }

        var imported: CFArray?
        let importOpts: [String: Any] = [kSecImportExportPassphrase as String: pass]
        guard SecPKCS12Import(p12Data as CFData, importOpts as CFDictionary, &imported) == errSecSuccess,
              let items = imported as? [[String: Any]],
              let first = items.first,
              let rawIdentity = first[kSecImportItemIdentity as String] else {
            return nil
        }
        return (rawIdentity as! SecIdentity)
    }
}

struct KubeExecResolvedCredential: Equatable, Sendable {
    let token: String?
    let clientCertificatePEM: String?
    let clientKeyPEM: String?
    let expiresAt: Date
}

/// Thread-safe in-memory TTL cache + in-flight deduplicator for kubeconfig `user.exec` plugins
/// (`aws eks get-token`, `gke-gcloud-auth-plugin`, `gcloud`, `kubelogin`, Aliyun ACK OIDC, etc.).
actor KubeExecCredentialCache {
    static let shared = KubeExecCredentialCache()
    static let defaultTTLSeconds: TimeInterval = 60

    private struct CacheKey: Hashable, Sendable {
        let exec: KubeExecConfig
        let serverURL: String
        let clusterName: String
    }

    private var entries: [CacheKey: KubeExecResolvedCredential] = [:]
    private var inFlight: [CacheKey: Task<KubeExecResolvedCredential, Error>] = [:]

    func credential(for context: KubeResolvedContext, now: Date = Date()) async throws -> KubeExecResolvedCredential? {
        guard let exec = context.execConfig else { return nil }
        let key = CacheKey(exec: exec, serverURL: context.serverURL.absoluteString, clusterName: context.clusterName)
        if let cached = entries[key], cached.expiresAt > now {
            return cached
        }
        if let existingTask = inFlight[key] {
            return try await existingTask.value
        }

        let task = Task<KubeExecResolvedCredential, Error> {
            try await Self.executePlugin(exec: exec, context: context)
        }
        inFlight[key] = task
        do {
            let resolved = try await task.value
            inFlight.removeValue(forKey: key)
            entries[key] = resolved
            return resolved
        } catch {
            inFlight.removeValue(forKey: key)
            throw error
        }
    }

    func invalidate(for context: KubeResolvedContext) {
        guard let exec = context.execConfig else { return }
        let key = CacheKey(exec: exec, serverURL: context.serverURL.absoluteString, clusterName: context.clusterName)
        entries.removeValue(forKey: key)
    }

    func clearAll() {
        entries.removeAll()
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    static func parseExecCredentialOutput(_ data: Data, now: Date = Date()) throws -> KubeExecResolvedCredential {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let preview = String(decoding: data.prefix(240), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw KubeconfigError.execPluginFailed(preview.isEmpty ? "插件未输出有效的 ExecCredential JSON" : preview)
        }
        let status = (root["status"] as? [String: Any]) ?? root
        var token = (status["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if token == nil || token?.isEmpty == true,
           let cred = root["credential"] as? [String: Any],
           let accessTok = (cred["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            token = accessTok
        }
        let certPEM = (status["clientCertificateData"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyPEM = (status["clientKeyData"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let hasToken = (token?.isEmpty == false)
        let hasClientCert = (certPEM?.isEmpty == false && keyPEM?.isEmpty == false)
        guard hasToken || hasClientCert else {
            throw KubeconfigError.execPluginFailed("ExecCredential 响应缺少 status.token 或客户端证书")
        }

        let rawExp = (status["expirationTimestamp"] as? String)
            ?? ((root["credential"] as? [String: Any])?["token_expiry"] as? String)
        let expiresAt: Date
        if let parsedExp = KubeAgeFormatter.parseTimestamp(rawExp) {
            let remaining = parsedExp.timeIntervalSince(now)
            if remaining > 5 {
                let safetySkew = min(30.0, max(2.0, remaining * 0.1))
                expiresAt = now.addingTimeInterval(max(1.0, remaining - safetySkew))
            } else {
                expiresAt = max(now, parsedExp)
            }
        } else {
            expiresAt = now.addingTimeInterval(Self.defaultTTLSeconds)
        }

        return KubeExecResolvedCredential(
            token: hasToken ? token : nil,
            clientCertificatePEM: hasClientCert ? certPEM : nil,
            clientKeyPEM: hasClientCert ? keyPEM : nil,
            expiresAt: expiresAt
        )
    }

    private static func executePlugin(exec: KubeExecConfig, context: KubeResolvedContext) async throws -> KubeExecResolvedCredential {
        try await Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            var env = ProcessInfo.processInfo.environment
            let extraPaths = [
                "/opt/homebrew/bin",
                "/opt/homebrew/sbin",
                "/usr/local/bin",
                "/usr/local/sbin",
                "/usr/local/google-cloud-sdk/bin",
                "\(home)/google-cloud-sdk/bin",
                "\(home)/.rd/bin",
                "\(home)/.orbstack/bin",
                "\(home)/.local/bin",
                "\(home)/.krew/bin",
                "/usr/bin",
                "/bin",
                "/usr/sbin",
                "/sbin"
            ]
            var pathItems = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
            for p in extraPaths where !pathItems.contains(p) {
                pathItems.append(p)
            }
            let enrichedPath = pathItems.joined(separator: ":")
            env["PATH"] = enrichedPath
            if env["HOME"] == nil { env["HOME"] = home }
            for pair in exec.env {
                env[pair.name] = pair.value
            }

            if exec.provideClusterInfo {
                var clusterObj: [String: Any] = [
                    "server": context.serverURL.absoluteString,
                    "insecure-skip-tls-verify": context.insecureSkipTLSVerify
                ]
                if let ca = context.caPEM, !ca.isEmpty {
                    clusterObj["certificate-authority-data"] = Data(ca.utf8).base64EncodedString()
                }
                let execInfo: [String: Any] = [
                    "apiVersion": exec.apiVersion,
                    "kind": "ExecCredential",
                    "spec": ["cluster": clusterObj]
                ]
                if let jsonBytes = try? JSONSerialization.data(withJSONObject: execInfo) {
                    env["KUBERNETES_EXEC_INFO"] = String(decoding: jsonBytes, as: UTF8.self)
                }
            }

            let resolvedExecutable = resolveExecutable(exec.command, kubeconfigDir: exec.kubeconfigDir, searchPath: enrichedPath)
            let proc = Process()
            if let resolvedExecutable {
                proc.executableURL = URL(fileURLWithPath: resolvedExecutable)
                proc.arguments = exec.args
            } else {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = [exec.command] + exec.args
            }
            if let dir = exec.kubeconfigDir, FileManager.default.fileExists(atPath: dir) {
                proc.currentDirectoryURL = URL(fileURLWithPath: dir, isDirectory: true)
            }
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let outFD = outPipe.fileHandleForReading.fileDescriptor
            let errFD = errPipe.fileHandleForReading.fileDescriptor
            _ = Darwin.fcntl(outFD, F_SETFL, O_NONBLOCK)
            _ = Darwin.fcntl(errFD, F_SETFL, O_NONBLOCK)

            do {
                try proc.run()
            } catch {
                let hint = exec.installHint.map { " (\($0))" } ?? ""
                throw KubeconfigError.execPluginFailed("无法启动命令「\(exec.command)」：\(error.localizedDescription)\(hint)")
            }
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()

            var fds = [
                pollfd(fd: outFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)
            ]
            var stdoutData = Data()
            var stderrData = Data()
            var buf = [UInt8](repeating: 0, count: 8_192)
            let deadline = Date().addingTimeInterval(25)

            while fds.contains(where: { $0.fd >= 0 }) || proc.isRunning {
                if Task.isCancelled {
                    if proc.isRunning { proc.terminate() }
                    throw CancellationError()
                }
                if Date() >= deadline {
                    if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL) }
                    throw KubeconfigError.execPluginFailed("命令「\(exec.command)」超时（25 秒）")
                }
                let rc = Darwin.poll(&fds, nfds_t(fds.count), 50)
                if rc < 0 && errno == EINTR { continue }
                for idx in fds.indices where fds[idx].fd >= 0 && fds[idx].revents != 0 {
                    let n = Darwin.read(fds[idx].fd, &buf, buf.count)
                    if n > 0 {
                        if idx == 0 {
                            if stdoutData.count < 1024 * 1024 { stdoutData.append(buf, count: n) }
                        } else {
                            if stderrData.count < 64 * 1024 { stderrData.append(buf, count: n) }
                        }
                    } else if n == 0 {
                        fds[idx].fd = -1
                    } else if errno != EINTR && errno != EAGAIN {
                        fds[idx].fd = -1
                    }
                }
                if !proc.isRunning && fds.allSatisfy({ $0.fd < 0 || ($0.revents & Int16(POLLIN)) == 0 }) {
                    // Drain any final buffered bytes
                    for idx in fds.indices where fds[idx].fd >= 0 {
                        while true {
                            let n = Darwin.read(fds[idx].fd, &buf, buf.count)
                            if n > 0 {
                                if idx == 0 { stdoutData.append(buf, count: n) }
                                else { stderrData.append(buf, count: n) }
                            } else {
                                break
                            }
                        }
                        fds[idx].fd = -1
                    }
                    break
                }
            }
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                let errText = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let hint = exec.installHint.map { "\n提示：\($0)" } ?? ""
                let detail = errText.isEmpty ? "退出码 \(proc.terminationStatus)" : errText
                throw KubeconfigError.execPluginFailed("\(exec.command): \(detail)\(hint)")
            }

            return try parseExecCredentialOutput(stdoutData)
        }.value
    }

    private static func resolveExecutable(_ command: String, kubeconfigDir: String?, searchPath: String) -> String? {
        let expanded = (command as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        if expanded.contains("/") {
            if let kubeconfigDir {
                let candidate = URL(fileURLWithPath: kubeconfigDir).appendingPathComponent(expanded).standardizedFileURL.path
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
            return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        for dir in searchPath.split(separator: ":") {
            let candidate = "\(dir)/\(expanded)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
