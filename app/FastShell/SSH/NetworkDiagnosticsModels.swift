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
    let roleLabel: String
    let subjectSummary: String
    let sha256Fingerprint: String
    let notBefore: String?
    let notAfter: String?
    let pem: String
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

    static func parseCertificateChain(from rawOutput: String) -> (certs: [ParsedX509CertificateItem], verifyStatus: String) {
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

        var items: [ParsedX509CertificateItem] = []
        for (idx, pem) in pems.enumerated() {
            let b64 = pem
                .replacingOccurrences(of: beginTag, with: "")
                .replacingOccurrences(of: endTag, with: "")
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            guard let der = Data(base64Encoded: b64) else { continue }
            let sha = Data(SHA256.hash(data: der)).map { String(format: "%02X", $0) }.joined(separator: ":")
            let secCert = SecCertificateCreateWithData(nil, der as CFData)
            let summary = (secCert.flatMap { SecCertificateCopySubjectSummary($0) as String? }) ?? "Certificate #\(idx + 1)"
            let role: String
            if pems.count == 1 {
                role = WorkbenchLocalization.string("终端/自签名证书 (Leaf / Self-Signed)")
            } else if idx == 0 {
                role = WorkbenchLocalization.string("服务器终端证书 (Leaf)")
            } else if idx == pems.count - 1 {
                role = WorkbenchLocalization.string("根 CA / 顶层颁发机构 (Root CA)")
            } else {
                role = WorkbenchLocalization.string("中间 CA 证书 #\(idx) (Intermediate)")
            }
            items.append(ParsedX509CertificateItem(
                id: idx,
                roleLabel: role,
                subjectSummary: summary,
                sha256Fingerprint: sha,
                notBefore: extractOpenSSLDate(in: rawOutput, key: "notBefore=", index: idx),
                notAfter: extractOpenSSLDate(in: rawOutput, key: "notAfter=", index: idx),
                pem: pem + "\n"
            ))
        }
        return (items, verifyLine)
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
