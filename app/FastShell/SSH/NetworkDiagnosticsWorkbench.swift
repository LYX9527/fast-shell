import AppKit
import FastShellCore
import Foundation
import SwiftUI
import WorkbenchUI

@MainActor
struct NetworkDiagnosticsWorkbench: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var databases: DatabaseWorkbenchModel
    let rdpProfiles: [RDPProfile]
    let saveRDP: (RDPProfile) async throws -> Void

    @State private var vantage: NetworkDiagVantage = .localMac
    @State private var tool: NetworkDiagToolKind = .tcp
    @State private var targetHost = ""
    @State private var targetPort = "443"
    @State private var tlsSNI = ""
    @State private var running = false
    @State private var rawOutput = ""
    @State private var parsedCerts: [ParsedX509CertificateItem] = []
    @State private var verifyStatus = ""
    @State private var systemTrusted = false
    @State private var systemTrustDetail = ""
    @State private var selectedBindConnectionID: UUID?
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    private var activeSSHSessions: [(UInt64, String)] {
        model.tabs.compactMap { tab in
            guard tab.profile != nil, tab.phase == .active, model.hasRemoteSession(tab.id) else { return nil }
            return (tab.id, tab.title)
        }
    }

    private var vantageChoices: [(NetworkDiagVantage, String)] {
        var list: [(NetworkDiagVantage, String)] = [(.localMac, NetworkDiagVantage.localMac.title)]
        for (sid, name) in activeSSHSessions {
            let v = NetworkDiagVantage.sshSession(sid, name)
            list.append((v, v.title))
        }
        return list
    }

    private var bindableConnections: [(UUID?, String)] {
        var list: [(UUID?, String)] = [(nil, WorkbenchLocalization.string("选择要绑定根 CA 的连接…", locale: locale))]
        for db in databases.profiles where db.engine.acceptsCustomCA {
            list.append((Optional(db.id), "DB · \(db.name) (\(db.engine.rawValue))"))
        }
        for rdp in rdpProfiles {
            list.append((Optional(rdp.id), "RDP · \(rdp.name) (\(rdp.address))"))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "network.badge.shield.half.filled").font(.system(size: 16)).foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("双视角网络与 X.509 证书链诊断工作台").font(.system(size: 15, weight: .semibold))
                    Text("一键切换「本机 Mac」与「已连接 SSH 跳板内网」视角，执行 TCP 握手、路由追踪、DNS 解析与证书链根 CA 提取。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Text("探测视角").font(.system(size: 11.5, weight: .medium))
                WorkbenchDropdown(
                    WorkbenchLocalization.string("探测视角", locale: locale),
                    selection: $vantage,
                    choices: vantageChoices
                )
                .frame(width: 260)

                WorkbenchSegmentedTabs(
                    selection: $tool,
                    items: NetworkDiagToolKind.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("目标主机或域名", locale: locale),
                    text: $targetHost,
                    placeholder: "db-internal.prod.local / 10.0.0.12 / github.com",
                    autofocus: true,
                    onSubmit: startProbe
                )
                if tool == .tcp || tool == .tls {
                    WorkbenchField(
                        label: WorkbenchLocalization.string("端口", locale: locale),
                        text: $targetPort,
                        placeholder: tool == .tls ? "443" : "5432",
                        onSubmit: startProbe
                    )
                    .frame(width: 84)
                }
                if tool == .tls {
                    WorkbenchField(
                        label: WorkbenchLocalization.string("SNI 域名 (选填)", locale: locale),
                        text: $tlsSNI,
                        placeholder: WorkbenchLocalization.string("默认同主机名", locale: locale),
                        onSubmit: startProbe
                    )
                    .frame(width: 160)
                }
                WorkbenchAction(running ? "正在诊断…" : "开始探测", primary: true, action: startProbe)
                    .disabled(running || targetHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if running { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            } else if let statusBanner {
                Text(verbatim: statusBanner).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            if tool == .tls && !parsedCerts.isEmpty {
                certificateChainSection
            } else {
                ScrollView {
                    Text(verbatim: rawOutput.isEmpty ? WorkbenchLocalization.string("输入目标主机后点击「开始探测」。", locale: locale) : rawOutput)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
            }

            HStack {
                WorkbenchAction("固定诊断输出到事故时间线", compact: true) {
                    IncidentTimelineStore.shared.pin(
                        source: "NetDiag (\(vantage.title))",
                        title: "\(tool.rawValue.uppercased()) \(targetHost):\(targetPort)",
                        snippet: String(rawOutput.prefix(6_000))
                    )
                    statusBanner = WorkbenchLocalization.string("已固定本次网络诊断结果到事故时间线。", locale: locale)
                }.disabled(rawOutput.isEmpty)
                Spacer()
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 840, height: 560)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if let firstSSH = activeSSHSessions.first {
                vantage = .sshSession(firstSSH.0, firstSSH.1)
            }
        }
    }

    private var certificateChainSection: some View {
        let tailCert = parsedCerts.last
        let openSSLVerified = verifyStatus.contains(" 0 ") || verifyStatus.hasSuffix(" 0 (ok)")
        let effectiveTrusted = (vantage == .localMac) ? systemTrusted : (systemTrusted || openSSLVerified)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: effectiveTrusted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(effectiveTrusted ? PanelPalette.good : PanelPalette.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: systemTrustDetail)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(effectiveTrusted ? PanelPalette.good : PanelPalette.warning)
                    if !verifyStatus.isEmpty {
                        Text(verbatim: verifyStatus)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                (effectiveTrusted ? PanelPalette.good : PanelPalette.warning).opacity(0.10),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder((effectiveTrusted ? PanelPalette.good : PanelPalette.warning).opacity(0.35), lineWidth: 1)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(parsedCerts) { cert in
                        let isRoot = cert.role == "root"
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: isRoot ? "checkmark.shield.fill" : (cert.role == "intermediate" ? "link.circle.fill" : "doc.text.magnifyingglass"))
                                    .foregroundStyle(isRoot ? PanelPalette.good : PanelPalette.accent)
                                Text(verbatim: cert.role.uppercased())
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .foregroundStyle(isRoot ? PanelPalette.good : PanelPalette.accent)
                                    .background((isRoot ? PanelPalette.good : PanelPalette.accent).opacity(0.14), in: Capsule())
                                Text(verbatim: cert.roleLabel).font(.system(size: 11.5, weight: .bold))
                                Text(verbatim: "· \(cert.subjectSummary)").font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                WorkbenchAction("复制 PEM", compact: true) {
                                    NSPasteboard.general.clearContents()
                                    _ = NSPasteboard.general.setString(cert.pem, forType: .string)
                                    statusBanner = WorkbenchLocalization.string("已复制证书 #\(cert.id + 1) PEM。", locale: locale)
                                }
                            }
                            Text(verbatim: "Issuer: \(cert.issuerSummary)\(cert.isSelfSigned ? " (subject == issuer 自签发)" : "")")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                            Text(verbatim: "SHA-256: \(cert.sha256Fingerprint)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .textSelection(.enabled)
                            if cert.notBefore != nil || cert.notAfter != nil {
                                Text(verbatim: "Validity: \(cert.notBefore ?? "—")  →  \(cert.notAfter ?? "—")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                        }
                        .padding(9)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let tailCert {
                let tailIsRoot = tailCert.role == "root"
                HStack(spacing: 8) {
                    Image(systemName: "key.viewfinder").foregroundStyle(PanelPalette.copper)
                    Text(tailIsRoot ? "根 CA 一键落库：" : "链尾中间 CA 绑定（服务端未下发自签根）：")
                        .font(.system(size: 11.5, weight: .semibold))
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("目标连接", locale: locale),
                        selection: $selectedBindConnectionID,
                        choices: bindableConnections
                    )
                    .frame(width: 250)
                    WorkbenchAction(tailIsRoot ? "提取根 CA 绑定到连接" : "绑定该 CA 到连接", primary: true, compact: true) {
                        bindRootCA(tailCert.pem)
                    }
                    .disabled(selectedBindConnectionID == nil)
                    WorkbenchAction(tailIsRoot ? "导出根 CA (.pem)…" : "导出链尾 CA (.pem)…", compact: true) {
                        exportRootCAPEM(tailCert.pem)
                    }
                }
                .padding(8)
                .background(PanelPalette.selected.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func startProbe() {
        let host = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !running else { return }
        let port = UInt16(targetPort.trimmingCharacters(in: .whitespaces)) ?? 443
        let sni = tlsSNI.trimmingCharacters(in: .whitespacesAndNewlines)
        running = true
        errorMessage = nil
        statusBanner = nil
        parsedCerts = []
        verifyStatus = ""
        systemTrusted = false
        systemTrustDetail = ""

        Task {
            defer { running = false }
            switch vantage {
            case .localMac:
                await runLocalProbe(host: host, port: port, sni: sni)
            case let .sshSession(sessionID, _):
                await runRemoteSSHProbe(sessionID: sessionID, host: host, port: port, sni: sni)
            }
        }
    }

    private func runLocalProbe(host: String, port: UInt16, sni: String) async {
        switch tool {
        case .tcp:
            rawOutput = await LocalNetworkDiagnosticsRunner.probeTCP(host: host, port: port)
        case .trace:
            rawOutput = await LocalNetworkDiagnosticsRunner.runLocalCommand("/usr/sbin/traceroute", args: ["-n", "-q", "1", "-w", "2", "-m", "20", host], timeoutSecs: 22)
        case .dns:
            rawOutput = await LocalNetworkDiagnosticsRunner.runLocalCommand("/usr/bin/dig", args: ["+short", "ANY", host], timeoutSecs: 10)
            if rawOutput == "(No output)" || rawOutput.contains("Failed to launch") {
                rawOutput = await LocalNetworkDiagnosticsRunner.runLocalCommand("/usr/bin/dscacheutil", args: ["-q", "host", "-a", "name", host], timeoutSecs: 10)
            }
        case .tls:
            let effectiveSNI = sni.isEmpty ? host : sni
            rawOutput = await LocalNetworkDiagnosticsRunner.runLocalCommand(
                "/usr/bin/openssl",
                args: ["s_client", "-showcerts", "-servername", effectiveSNI, "-connect", "\(host):\(port)"],
                timeoutSecs: 12
            )
            let parsed = LocalNetworkDiagnosticsRunner.parseCertificateChain(from: rawOutput, targetHost: effectiveSNI)
            parsedCerts = parsed.certs
            verifyStatus = parsed.verifyStatus
            systemTrusted = parsed.systemTrusted
            systemTrustDetail = parsed.systemTrustDetail
        }
    }

    private func runRemoteSSHProbe(sessionID: UInt64, host: String, port: UInt16, sni: String) async {
        guard model.hasRemoteSession(sessionID) else {
            errorMessage = WorkbenchLocalization.string("所选 SSH 跳板机会话已断开。", locale: locale)
            return
        }
        let arg: String = switch tool {
        case .tcp: "tcp:\(host):\(port)"
        case .trace: "trace:\(host)"
        case .dns: "dns:\(host)"
        case .tls: sni.isEmpty ? "tls:\(host):\(port)" : "tls:\(host):\(port):\(sni)"
        }
        do {
            let bytes = try await model.sshTool(sessionID, operation: Int32(FS_SSH_NET_DIAG), other: arg)
            var text = String(decoding: bytes, as: UTF8.self)
            for prefix in ["fastshell-net-tcp-v1\n", "fastshell-net-trace-v1\n", "fastshell-net-dns-v1\n", "fastshell-net-tls-v1\n"] where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
            }
            rawOutput = text
            if tool == .tls {
                let effectiveSNI = sni.isEmpty ? host : sni
                let parsed = LocalNetworkDiagnosticsRunner.parseCertificateChain(from: text, targetHost: effectiveSNI)
                parsedCerts = parsed.certs
                verifyStatus = parsed.verifyStatus
                systemTrusted = parsed.systemTrusted
                systemTrustDetail = parsed.systemTrustDetail
            }
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func bindRootCA(_ pem: String) {
        guard let targetID = selectedBindConnectionID else { return }
        Task {
            do {
                if let db = databases.profiles.first(where: { $0.id == targetID }) {
                    let der = try JDBCCertificate.read(Data(pem.utf8))
                    let updated = JDBCProfile(
                        id: db.id, name: db.name, engine: db.engine, host: db.host, port: db.port,
                        database: db.database, user: db.user, tls: .verify, groupID: db.groupID,
                        trustedCA: der, icon: db.icon, sshProfileID: db.sshProfileID, sqliteWritable: db.sqliteWritable
                    )
                    try await databases.save(updated, password: nil)
                    statusBanner = WorkbenchLocalization.string("已将提取的根 CA 绑定到数据库连接「\(db.name)」并开启严格 CA 校验。", locale: locale)
                } else if let rdp = rdpProfiles.first(where: { $0.id == targetID }) {
                    let updated = RDPProfile(
                        id: rdp.id, name: rdp.name, host: rdp.host, port: rdp.port, user: rdp.user,
                        domain: rdp.domain, groupID: rdp.groupID, caPEM: pem, trustMode: .strictCA,
                        icon: rdp.icon, sshProfileID: rdp.sshProfileID
                    )
                    try await saveRDP(updated)
                    statusBanner = WorkbenchLocalization.string("已将提取的根 CA 绑定到远程桌面连接「\(rdp.name)」并开启严格 CA 校验。", locale: locale)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func exportRootCAPEM(_ pem: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(targetHost.isEmpty ? "server" : targetHost)-root-ca.pem"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(pem.utf8).write(to: url, options: .atomic)
        statusBanner = WorkbenchLocalization.string("已保存根 CA PEM：\(url.lastPathComponent)", locale: locale)
    }
}
