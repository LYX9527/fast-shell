import AppKit
import SwiftUI

struct MCPGatewaySettingsView: View {
    @ObservedObject var store: MCPGatewayStore = .shared
    @Environment(\.locale) private var locale
    @State private var selectedClient: MCPClientTarget = .claude
    @State private var copiedBanner: String?

    private func local(_ key: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(key, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            bridgeHeaderSection
            PanelRule()
            securityGuardrailsSection
            PanelRule()
            capabilityDomainsSection
            PanelRule()
            mcpClientConfigSection
            PanelRule()
            cliInstallSection
            PanelRule()
            auditLedgerSection
        }
        .accessibilityIdentifier("settings-mcp-gateway-page")
        .onAppear {
            store.refreshStatus()
            store.refreshAudit()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.5))
                store.refreshAudit()
            }
        }
    }

    // MARK: - 1. Bridge Runtime Header

    private var bridgeHeaderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                WorkbenchTogglePill(
                    "启用本机 MCP & CLI 零信任网关",
                    isOn: Binding(
                        get: { store.config.enabled },
                        set: { enabled in
                            var next = store.config
                            next.enabled = enabled
                            store.applyConfiguration(next)
                        }
                    ),
                    compact: false,
                    icon: "shield.lefthalf.filled.badge.checkmark"
                )
                .accessibilityIdentifier("settings-mcp-enabled")

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Circle()
                        .fill(store.bridgeRunning ? PanelPalette.good : PanelPalette.muted)
                        .frame(width: 7, height: 7)
                    if store.bridgeRunning, let port = store.boundPort {
                        Text(verbatim: "127.0.0.1:\(port) · 256-bit Bearer ON")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(PanelPalette.good)
                    } else {
                        Text("网关已停止（离线工具仍可用）")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PanelPalette.muted)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(PanelPalette.listing, in: Capsule())
            }

            PanelNote("让 Claude Code、Cursor、Antigravity 与终端 `fs` CLI 直接复用 FastShell 已打通的 SSH 跳板隧道、K8s Port-Forward 与保险库凭据。外部 AI 全程零接触任何明文密码或私钥。")

            if let err = store.errorNotice {
                PanelNote(LocalizedStringResource(stringLiteral: err), color: PanelPalette.warning)
            } else if let ok = store.statusNotice {
                PanelNote(LocalizedStringResource(stringLiteral: ok), color: PanelPalette.good)
            } else if let copiedBanner {
                PanelNote(LocalizedStringResource(stringLiteral: copiedBanner), color: PanelPalette.good)
            }
        }
    }

    // MARK: - 2. Zero-Trust Guardrails

    private var securityGuardrailsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("零信任安全护栏 (Zero-Trust Guardrails)")
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            guardrailToggleRow(
                title: "PROD 生产环境强制只读锁 (Prod Read-Only Lock)",
                hint: "强制拦截可写 CTE SQL（WITH d AS (DELETE/UPDATE/INSERT/MERGE ...)）、Redis 写命令与阻塞订阅、SSH 危险命令与注入，并禁止对 PROD 环境发送非 GET/HEAD/OPTIONS API 请求。",
                isOn: Binding(
                    get: { store.config.prodReadOnlyLock },
                    set: { val in
                        var next = store.config
                        next.prodReadOnlyLock = val
                        store.applyConfiguration(next)
                    }
                )
            )

            guardrailToggleRow(
                title: "零信任无回溯输出脱敏器 (Zero-Trust Output Redactor)",
                hint: "在结果离开 FastShell 之前自动抹除 PEM/OpenSSH 私钥块、数据库连接串 URI 密码、Bearer/JWT 令牌、sk-/ghp_/AKIA 密钥与内联 password/secret 字段。",
                isOn: Binding(
                    get: { store.config.zeroTrustRedaction },
                    set: { val in
                        var next = store.config
                        next.zeroTrustRedaction = val
                        store.applyConfiguration(next)
                    }
                )
            )
        }
    }

    private func guardrailToggleRow(title: LocalizedStringResource, hint: LocalizedStringResource, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(hint).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer(minLength: 8)
            WorkbenchSwitch("", isOn: isOn)
        }
        .padding(9)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - 3. Capability Domains Matrix

    private var capabilityDomainsSection: some View {
        let domains = store.config.allowedDomains
        return VStack(alignment: .leading, spacing: 8) {
            Text("允许暴露的能力域 (Capability Domains)")
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 175), spacing: 6)], alignment: .leading, spacing: 6) {
                domainCheckCard("连接清单元数据", code: "connections", isOn: domains.connections) {
                    updateDomains { $0.connections = $1 }($0)
                }
                domainCheckCard("SQL 只读查询 & Schema", code: "sql", isOn: domains.sql) {
                    updateDomains { $0.sql = $1 }($0)
                }
                domainCheckCard("FileSQL 跨文件分析", code: "filesql", isOn: domains.filesql) {
                    updateDomains { $0.filesql = $1 }($0)
                }
                domainCheckCard("Redis 键值只读巡检", code: "redis", isOn: domains.redis) {
                    updateDomains { $0.redis = $1 }($0)
                }
                domainCheckCard("Kubernetes 资源 & 日志", code: "k8s", isOn: domains.k8s) {
                    updateDomains { $0.k8s = $1 }($0)
                }
                domainCheckCard("S3 / OSS 桶与对象浏览", code: "s3", isOn: domains.s3) {
                    updateDomains { $0.s3 = $1 }($0)
                }
                domainCheckCard("SSH 受控只读排障命令", code: "ssh", isOn: domains.ssh) {
                    updateDomains { $0.ssh = $1 }($0)
                }
                domainCheckCard("API 请求执行", code: "api", isOn: domains.api) {
                    updateDomains { $0.api = $1 }($0)
                }
                domainCheckCard("NetDiag 端口 & TLS 诊断", code: "netdiag", isOn: domains.netdiag) {
                    updateDomains { $0.netdiag = $1 }($0)
                }
            }
        }
    }

    private func updateDomains(_ mutator: @escaping (inout MCPCapabilityDomains, Bool) -> Void) -> (Bool) -> Void {
        { newValue in
            var next = store.config
            mutator(&next.allowedDomains, newValue)
            store.applyConfiguration(next)
        }
    }

    private func domainCheckCard(_ label: LocalizedStringResource, code: String, isOn: Bool, onToggle: @escaping (Bool) -> Void) -> some View {
        Button {
            onToggle(!isOn)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isOn ? PanelPalette.accent : PanelPalette.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                    Text(verbatim: "fs \(code)").font(.system(size: 10, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: isOn ? PanelPalette.selected.opacity(0.6) : PanelPalette.listing))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isOn ? PanelPalette.accent.opacity(0.5) : PanelPalette.track)
                .allowsHitTesting(false)
        }
    }

    // MARK: - 4. One-Click MCP Client Configuration

    private var mcpClientConfigSection: some View {
        let snippet = store.clientConfigJSON(for: selectedClient)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("一键接入 Claude Code / Cursor / Antigravity")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                ForEach(MCPClientTarget.allCases) { target in
                    WorkbenchAction(
                        LocalizedStringResource(stringLiteral: target.displayTitle),
                        primary: selectedClient == target,
                        compact: true
                    ) {
                        selectedClient = target
                    }
                }
                WorkbenchAction("复制 JSON", compact: true) {
                    copyToPasteboard(snippet, banner: "已复制 \(selectedClient.displayTitle) MCP 配置 JSON 到剪贴板。")
                }
            }

            Text(verbatim: snippet)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
        }
    }

    // MARK: - 5. `fs` CLI Path & Quick Install

    private var cliInstallSection: some View {
        let fsPath = store.bundledFSExecutablePath
        let symlinkCmd = "mkdir -p ~/.local/bin && ln -sf \"\(fsPath)\" ~/.local/bin/fs"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("终端 `fs` CLI 命令行工具")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                WorkbenchAction("一键安装到 ~/.local/bin/fs", primary: true, compact: true) {
                    store.installCLISymlinkToLocalBin()
                }
                WorkbenchAction("复制安装命令", compact: true) {
                    copyToPasteboard(symlinkCmd, banner: "已复制 fs CLI 软链接安装命令。")
                }
            }

            Text(verbatim: "Binary: \(fsPath)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .textSelection(.enabled)

            Text(verbatim: """
            fs status
            fs connections list --env PROD
            fs sql query --profile <name> --sql "SELECT count(*) FROM orders"
            fs netdiag --host github.com --tls
            cat app.log | fs redact
            """)
            .font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    // MARK: - 6. Real-Time MCP & CLI Audit Ledger

    private var auditLedgerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("MCP & CLI 实时调用审计账本 (\(store.auditEntries.count))")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                WorkbenchAction("刷新", compact: true) { store.refreshAudit() }
                WorkbenchAction("清空审计", compact: true) { store.clearAudit() }
                    .disabled(store.auditEntries.isEmpty)
            }

            if store.auditEntries.isEmpty {
                PanelNote("暂无 MCP 或 `fs` CLI 调用记录。外部 AI 或终端发起任何调用后将在此实时展示。")
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(store.auditEntries.prefix(40)) { item in
                        auditRow(item)
                    }
                }
            }
        }
    }

    private func auditRow(_ item: MCPAuditRecord) -> some View {
        let isBlocked = item.status == "blocked"
        let isError = item.status == "error"
        let badgeColor: Color = isBlocked || isError ? PanelPalette.warning : PanelPalette.good

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: item.status.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(badgeColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))

                Text(verbatim: "[\(item.source.uppercased())] \(item.toolName)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))

                if item.targetProfile != "-" && !item.targetProfile.isEmpty {
                    Text(verbatim: "→ \(item.targetProfile)")
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.muted)
                        .lineLimit(1)
                }

                if !item.envTier.isEmpty {
                    Text(verbatim: item.envTier)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(item.envTier == "PROD" ? PanelPalette.warning : PanelPalette.accent)
                }

                if item.redacted {
                    Text(verbatim: "REDACTED(\(item.redactionCount))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                }

                Spacer(minLength: 4)

                Text(verbatim: "\(item.durationMs) ms · \(String(item.timestampIso.suffix(13)))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }

            Text(verbatim: item.blockedReason ?? item.summary)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(isBlocked ? PanelPalette.warning : PanelPalette.muted)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isBlocked ? PanelPalette.warning.opacity(0.45) : PanelPalette.track)
                .allowsHitTesting(false)
        }
    }

    private func copyToPasteboard(_ text: String, banner: String) {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.setString(text, forType: .string)
        copiedBanner = banner
    }
}
