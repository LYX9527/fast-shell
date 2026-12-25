import Darwin
import Foundation
import Security
import WorkbenchConnectors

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
    let defaultNamespace: String
}

struct KubeconfigDocument: Equatable, Sendable {
    let currentContext: String
    let contexts: [KubeResolvedContext]
}

enum KubeconfigError: LocalizedError {
    case missingConfig
    case invalidYAML(String)
    case noContexts
    case invalidServerURL(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig:
            WorkbenchLocalization.string("未找到有效的 kubeconfig 配置或 API Server 地址。")
        case let .invalidYAML(detail):
            WorkbenchLocalization.string("无法解析 kubeconfig YAML：\(detail)")
        case .noContexts:
            WorkbenchLocalization.string("kubeconfig 中未包含可用的集群上下文 (contexts)。")
        case let .invalidServerURL(raw):
            WorkbenchLocalization.string("Kubernetes API Server 地址无效：\(raw)")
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
