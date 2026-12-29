import CryptoKit
import Darwin
import Foundation
import Security

enum NetworkDiagVantage: Equatable, Hashable, Sendable {
    case localMac
    case sshSession(UInt64, String)

    var title: String {
        switch self {
        case .localMac:
            return WorkbenchLocalization.string("本机 Mac 直连视角")
        case let .sshSession(_, name):
            return WorkbenchLocalization.string("SSH 跳板内网视角 · \(name)")
        }
    }
}

enum NetworkDiagToolKind: String, CaseIterable, Sendable {
    case tcp
    case trace
    case dns
    case tls

    var title: LocalizedStringResource {
        switch self {
        case .tcp: "TCP 握手延迟"
        case .trace: "路由追踪 (MTR/Trace)"
        case .dns: "DNS 解析诊断"
        case .tls: "X.509 证书链与根 CA"
        }
    }
}

struct ParsedX509CertificateItem: Identifiable, Equatable, Sendable {
    let id: Int
    /// Canonical chain role: `"leaf"`, `"intermediate"`, or `"root"` (`"root"` ONLY when self-signed `subject == issuer`).
    let role: String
    let roleLabel: String
    let subjectSummary: String
    let issuerSummary: String
    let isSelfSigned: Bool
    let sha256Fingerprint: String
    let notBefore: String?
    let notAfter: String?
    let pem: String
}

struct ParsedX509ChainDiagnosis: Equatable, Sendable {
    let certs: [ParsedX509CertificateItem]
    let verifyStatus: String
    let systemTrusted: Bool
    let systemTrustDetail: String
}

enum LocalNetworkDiagnosticsRunner {
    static func probeTCP(host: String, port: UInt16, count: Int = 4) async -> String {
        await Task.detached(priority: .userInitiated) {
            var lines: [String] = []
            var samples: [Double] = []
            for seq in 1...max(1, count) {
                if let rtt = await ConnectionLatencyProber.measureTCPConnectMs(host: host, port: port, timeoutMs: 3_000) {
                    samples.append(Double(rtt))
                    lines.append("[\(seq)] Connected to \(host):\(port) — RTT = \(rtt) ms")
                } else {
                    lines.append("[\(seq)] Failed / Timeout connecting to \(host):\(port) (3000 ms)")
                }
            }
            if !samples.isEmpty {
                let minV = samples.min() ?? 0
                let maxV = samples.max() ?? 0
                let avgV = samples.reduce(0, +) / Double(samples.count)
                lines.append("")
                lines.append(String(format: "Summary: %d/%d succeeded · min=%.0f ms · avg=%.1f ms · max=%.0f ms",
                                    samples.count, count, minV, avgV, maxV))
            }
            return lines.joined(separator: "\n")
        }.value
    }

    static func runLocalCommand(_ executable: String, args: [String], timeoutSecs: Double = 15) async -> String {
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return "Failed to launch \(executable): \(error.localizedDescription)"
            }
            let deadline = Date().addingTimeInterval(timeoutSecs)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            if proc.isRunning { proc.terminate() }
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let combined = (out + (err.isEmpty ? "" : "\n" + err)).trimmingCharacters(in: .whitespacesAndNewlines)
            return combined.isEmpty ? "(No output)" : combined
        }.value
    }

    static func parseCertificateChain(from rawOutput: String, targetHost: String? = nil) -> ParsedX509ChainDiagnosis {
        let beginTag = "-----BEGIN CERTIFICATE-----"
        let endTag = "-----END CERTIFICATE-----"
        var pems: [String] = []
        var cursor = rawOutput[...]
        while let start = cursor.range(of: beginTag) {
            let afterStart = cursor[start.lowerBound...]
            guard let end = afterStart.range(of: endTag) else { break }
            let pem = String(afterStart[..<end.upperBound])
            pems.append(pem)
            cursor = afterStart[end.upperBound...]
        }

        // Extract optional openssl subject/issuer/dates metadata printed alongside certificates
        let lines = rawOutput.components(separatedBy: "\n")
        let verifyLine = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Verify return code:") })?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let openSSLSubjects = extractOpenSSLChainField(lines: lines, prefixes: ["s:", "subject="])
        let openSSLIssuers = extractOpenSSLChainField(lines: lines, prefixes: ["i:", "issuer="])

        var items: [ParsedX509CertificateItem] = []
        var secCertChain: [SecCertificate] = []

        for (idx, pem) in pems.enumerated() {
            let b64 = pem
                .replacingOccurrences(of: beginTag, with: "")
                .replacingOccurrences(of: endTag, with: "")
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            guard let der = Data(base64Encoded: b64) else { continue }
            let sha = Data(SHA256.hash(data: der)).map { String(format: "%02X", $0) }.joined(separator: ":")
            let secCert = SecCertificateCreateWithData(nil, der as CFData)
            if let secCert { secCertChain.append(secCert) }

            let meta = secCert.map(inspectSecCertificateMetadata)
            let subjectSummary = (secCert.flatMap { SecCertificateCopySubjectSummary($0) as String? })
                ?? (openSSLSubjects.indices.contains(idx) ? openSSLSubjects[idx] : nil)
                ?? "Certificate #\(idx + 1)"
            let issuerSummary = meta?.issuerSummary
                ?? (openSSLIssuers.indices.contains(idx) ? openSSLIssuers[idx] : nil)
                ?? "—"

            let isSelfSigned: Bool = if let meta {
                meta.isSelfIssued
            } else if openSSLSubjects.indices.contains(idx) && openSSLIssuers.indices.contains(idx) {
                normalizeDN(openSSLSubjects[idx]) == normalizeDN(openSSLIssuers[idx])
            } else {
                false
            }

            // Strictly mark as "root" ONLY when self-signed (`subject == issuer`); otherwise "intermediate" (or "leaf" at depth 0).
            let role: String
            let roleLabel: String
            if idx == 0 {
                if pems.count == 1 && isSelfSigned {
                    role = "root"
                    roleLabel = WorkbenchLocalization.string("自签名终端证书 (root · Self-Signed)")
                } else {
                    role = "leaf"
                    roleLabel = WorkbenchLocalization.string("服务器终端证书 (leaf)")
                }
            } else if idx == pems.count - 1 {
                if isSelfSigned {
                    role = "root"
                    roleLabel = WorkbenchLocalization.string("根 CA 证书 (root · 自签发)")
                } else {
                    role = "intermediate"
                    roleLabel = WorkbenchLocalization.string("中间 CA 证书 #\(idx) (intermediate · 链尾非自签根)")
                }
            } else {
                role = "intermediate"
                roleLabel = WorkbenchLocalization.string("中间 CA 证书 #\(idx) (intermediate)")
            }

            items.append(ParsedX509CertificateItem(
                id: idx,
                role: role,
                roleLabel: roleLabel,
                subjectSummary: subjectSummary,
                issuerSummary: issuerSummary,
                isSelfSigned: isSelfSigned,
                sha256Fingerprint: sha,
                notBefore: extractOpenSSLDate(in: rawOutput, key: "notBefore=", index: idx) ?? meta?.notBefore,
                notAfter: extractOpenSSLDate(in: rawOutput, key: "notAfter=", index: idx) ?? meta?.notAfter,
                pem: pem + "\n"
            ))
        }

        let trustEval = evaluateSystemTrust(certificates: secCertChain, targetHost: targetHost, openSSLVerifyLine: verifyLine)
        return ParsedX509ChainDiagnosis(
            certs: items,
            verifyStatus: verifyLine,
            systemTrusted: trustEval.trusted,
            systemTrustDetail: trustEval.detail
        )
    }

    private struct CertMetadata {
        let isSelfIssued: Bool
        let issuerSummary: String?
        let notBefore: String?
        let notAfter: String?
    }

    private static func inspectSecCertificateMetadata(_ cert: SecCertificate) -> CertMetadata {
        let subjData = SecCertificateCopyNormalizedSubjectSequence(cert) as Data?
        let issData = SecCertificateCopyNormalizedIssuerSequence(cert) as Data?
        let isSelfIssued = if let subjData, let issData, !subjData.isEmpty {
            subjData == issData
        } else {
            false
        }

        var issuerSummary: String?
        var notBeforeStr: String?
        var notAfterStr: String?

        let keys: [CFString] = [
            kSecOIDX509V1IssuerName,
            kSecOIDX509V1ValidityNotBefore,
            kSecOIDX509V1ValidityNotAfter
        ]
        if let dict = SecCertificateCopyValues(cert, keys as CFArray, nil) as? [String: [String: Any]] {
            if let issuerEntry = dict[kSecOIDX509V1IssuerName as String],
               let rdns = issuerEntry[kSecPropertyKeyValue as String] as? [[String: Any]] {
                var cn: String?
                var org: String?
                for rdn in rdns {
                    let label = (rdn[kSecPropertyKeyLabel as String] as? String) ?? ""
                    let val = (rdn[kSecPropertyKeyValue as String] as? String) ?? ""
                    if label == (kSecOIDCommonName as String) || label.uppercased() == "CN" || label.contains("2.5.4.3") {
                        cn = val
                    } else if label == (kSecOIDOrganizationName as String) || label.uppercased() == "O" || label.contains("2.5.4.10") {
                        org = val
                    }
                }
                issuerSummary = cn ?? org
            }
            let fmt = ISO8601DateFormatter()
            if let nbEntry = dict[kSecOIDX509V1ValidityNotBefore as String],
               let refInterval = (nbEntry[kSecPropertyKeyValue as String] as? NSNumber)?.doubleValue {
                notBeforeStr = fmt.string(from: Date(timeIntervalSinceReferenceDate: refInterval))
            }
            if let naEntry = dict[kSecOIDX509V1ValidityNotAfter as String],
               let refInterval = (naEntry[kSecPropertyKeyValue as String] as? NSNumber)?.doubleValue {
                notAfterStr = fmt.string(from: Date(timeIntervalSinceReferenceDate: refInterval))
            }
        }
        return CertMetadata(
            isSelfIssued: isSelfIssued,
            issuerSummary: issuerSummary,
            notBefore: notBeforeStr,
            notAfter: notAfterStr
        )
    }

    private static func evaluateSystemTrust(
        certificates: [SecCertificate],
        targetHost: String?,
        openSSLVerifyLine: String
    ) -> (trusted: Bool, detail: String) {
        guard !certificates.isEmpty else {
            return (false, WorkbenchLocalization.string("未提取到任何服务端 X.509 证书。"))
        }
        let cleanHost = targetHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let policy: SecPolicy = if let cleanHost, !cleanHost.isEmpty {
            SecPolicyCreateSSL(true, cleanHost as CFString)
        } else {
            SecPolicyCreateBasicX509()
        }
        var trustRef: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, policy, &trustRef) == errSecSuccess,
              let trust = trustRef else {
            return (false, WorkbenchLocalization.string("无法初始化系统 X.509 信任评估器。"))
        }
        var cfError: CFError?
        let trusted = SecTrustEvaluateWithError(trust, &cfError)
        if trusted {
            return (true, WorkbenchLocalization.string("macOS 系统根证书库与主机名信任校验通过 (SecTrust Verified)"))
        }
        let reason = (cfError as Error?)?.localizedDescription
            ?? (openSSLVerifyLine.isEmpty ? WorkbenchLocalization.string("证书链未通过系统信任校验") : openSSLVerifyLine)
        return (false, WorkbenchLocalization.string("未通过系统信任校验：\(reason)"))
    }

    private static func extractOpenSSLChainField(lines: [String], prefixes: [String]) -> [String] {
        var values: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            for prefix in prefixes where trimmed.hasPrefix(prefix) {
                values.append(String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
                break
            }
        }
        return values
    }

    private static func normalizeDN(_ raw: String) -> String {
        raw.lowercased().filter { !$0.isWhitespace }
    }

    private static func extractOpenSSLDate(in text: String, key: String, index: Int) -> String? {
        let matches = text.components(separatedBy: "\n").compactMap { line -> String? in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix(key) else { return nil }
            return String(t.dropFirst(key.count))
        }
        return matches.indices.contains(index) ? matches[index] : nil
    }
}
