import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct MongoProfileFieldsSection: View {
    @Environment(\.locale) private var locale
    @Binding var options: MongoConnectionOptions
    @Binding var host: String
    @Binding var port: String
    @Binding var transport: ServiceTransport
    @Binding var user: String
    @Binding var password: String
    let hasPassword: Bool

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        GridRow {
            Text("连接 URI")
            WorkbenchField(
                label: localized("MongoDB URI"),
                text: Binding(get: { options.uri ?? "" }, set: { options.uri = $0.isEmpty ? nil : $0 }),
                placeholder: localized("可选 mongodb:// 或 mongodb+srv://（留空使用下方主机端口）")
            )
        }
        if (options.uri ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            GridRow { Text("主机"); WorkbenchField(label: localized("主机"), text: $host, placeholder: "127.0.0.1") }
            GridRow { Text("端口"); WorkbenchField(label: localized("端口"), text: $port, placeholder: "27017") }
            GridRow {
                Text("传输")
                WorkbenchDropdown(localized("传输"), selection: $transport, choices: [ServiceTransport.tcp, .tls].map { ($0, $0.title) })
            }
        }
        GridRow {
            Text("默认库")
            WorkbenchField(label: localized("默认数据库"), text: $options.database, placeholder: "admin")
        }
        GridRow {
            Text("认证库")
            WorkbenchField(label: localized("authSource"), text: $options.authSource, placeholder: "admin")
        }
        GridRow {
            Text("认证机制")
            WorkbenchDropdown(
                localized("认证机制"),
                selection: $options.authMechanism,
                choices: [
                    ("", localized("自动协商 (SCRAM)")),
                    ("SCRAM-SHA-256", "SCRAM-SHA-256"),
                    ("SCRAM-SHA-1", "SCRAM-SHA-1")
                ]
            )
        }
        GridRow { Text("用户名"); WorkbenchField(label: localized("用户名"), text: $user, placeholder: localized("可选")) }
        GridRow {
            Text("密码")
            WorkbenchField(
                label: localized("密码"),
                text: $password,
                placeholder: hasPassword ? localized("留空保留旧密码") : localized("可选 · 加密保存"),
                secure: true
            )
        }
        GridRow {
            Text("连接选项")
            HStack(spacing: 8) {
                WorkbenchTogglePill(title: "直连节点 (directConnection)", isOn: $options.directConnection)
                if transport.encrypted || (options.uri ?? "").hasPrefix("mongodb+srv://") {
                    WorkbenchTogglePill(title: "跳过证书主机名校验", isOn: $options.insecureSkipVerify)
                }
            }
        }
    }
}

struct KubernetesProfileFieldsSection: View {
    @Environment(\.locale) private var locale
    @Binding var options: KubernetesOptions
    @Binding var host: String
    @Binding var port: String
    @Binding var password: String
    let hasPassword: Bool

    @State private var availableContexts: [String] = []

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        GridRow {
            Text("kubeconfig")
            HStack(spacing: 6) {
                WorkbenchAction("选择文件…", compact: true) { pickKubeconfigFile() }
                WorkbenchAction("默认 ~/.kube/config", compact: true) {
                    let defaultPath = (NSHomeDirectory() as NSString).appendingPathComponent(".kube/config")
                    options.kubeconfigPath = defaultPath
                    reloadContextNames()
                }
                if let path = options.kubeconfigPath, !path.isEmpty {
                    Text(verbatim: URL(fileURLWithPath: path).lastPathComponent)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .help(path)
                }
            }
        }
        if !availableContexts.isEmpty {
            GridRow {
                Text("Context")
                WorkbenchDropdown(
                    localized("K8s Context"),
                    selection: Binding(
                        get: { options.contextName ?? availableContexts.first ?? "" },
                        set: { options.contextName = $0.isEmpty ? nil : $0 }
                    ),
                    choices: availableContexts.map { ($0, $0) }
                )
            }
        } else {
            GridRow {
                Text("Context")
                WorkbenchField(
                    label: localized("Context 名称"),
                    text: Binding(get: { options.contextName ?? "" }, set: { options.contextName = $0.isEmpty ? nil : $0 }),
                    placeholder: localized("留空使用 current-context")
                )
            }
        }
        GridRow {
            Text("默认命名空间")
            WorkbenchField(label: localized("默认 Namespace"), text: $options.defaultNamespace, placeholder: "default")
        }
        GridRow {
            Text("认证与校验")
            HStack(spacing: 8) {
                WorkbenchTogglePill(title: "附加 Bearer Token", isOn: $options.useBearerToken)
                WorkbenchTogglePill(title: "跳过 TLS 校验", isOn: $options.insecureSkipTLSVerify)
            }
        }
        if options.useBearerToken {
            GridRow {
                Text("API 主机")
                WorkbenchField(label: localized("API Server 主机"), text: $host, placeholder: "127.0.0.1 或 K8s API 域名")
            }
            GridRow {
                Text("API 端口")
                WorkbenchField(label: localized("API Server 端口"), text: $port, placeholder: "6443")
            }
            GridRow {
                Text("Bearer Token")
                WorkbenchField(
                    label: localized("ServiceAccount / Bearer Token"),
                    text: $password,
                    placeholder: hasPassword ? localized("留空保留已保存 Token") : localized("加密保存至本地密钥库"),
                    secure: true
                )
            }
        }
    }

    private func pickKubeconfigFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            options.kubeconfigPath = url.path
            reloadContextNames()
        }
    }

    private func reloadContextNames() {
        var temp = ServiceProfile(kind: .kubernetes)
        temp.kubernetes = options
        if let doc = try? KubeconfigParser.resolve(for: temp, secret: nil) {
            availableContexts = doc.contexts.map(\.name)
            if options.contextName == nil || !(availableContexts.contains(options.contextName ?? "")) {
                options.contextName = doc.currentContext.isEmpty ? availableContexts.first : doc.currentContext
            }
        }
    }
}

struct ObjectStorageProfileFieldsSection: View {
    @Environment(\.locale) private var locale
    @Binding var options: ObjectStorageOptions
    @Binding var user: String
    @Binding var password: String
    let hasPassword: Bool

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        GridRow {
            Text("服务厂商")
            WorkbenchDropdown(
                label: localized("对象存储厂商"),
                selection: $options.provider,
                choices: ObjectStorageProviderKind.allCases.map { ($0, localized($0.titleResource)) }
            ) {
                if let brand = options.provider.brandIconKey {
                    VendorBrandIcon(brand, size: 15)
                } else {
                    Image(systemName: "externaldrive.fill.badge.icloud").foregroundStyle(PanelPalette.accent)
                }
            }
            .onChange(of: options.provider) { _, newProvider in
                options.region = newProvider.defaultRegion
                options.forcePathStyle = newProvider.defaultForcePathStyle
                options.endpointURL = newProvider.suggestedEndpoint(region: newProvider.defaultRegion)
            }
        }
        GridRow {
            Text("Endpoint")
            WorkbenchField(
                label: localized("Endpoint URL"),
                text: $options.endpointURL,
                placeholder: "https://s3.us-east-1.amazonaws.com"
            )
        }
        GridRow {
            Text("Region")
            WorkbenchField(label: localized("Region"), text: $options.region, placeholder: "us-east-1")
        }
        GridRow {
            Text("默认 Bucket")
            WorkbenchField(label: localized("默认 Bucket"), text: $options.defaultBucket, placeholder: localized("可选（限权 AK 必填）"))
        }
        GridRow {
            Text("Access Key")
            WorkbenchField(label: localized("Access Key ID"), text: $user, placeholder: "AKIA...")
        }
        GridRow {
            Text("Secret Key")
            WorkbenchField(
                label: localized("Secret Access Key"),
                text: $password,
                placeholder: hasPassword ? localized("留空保留已保存 Secret Key") : localized("加密保存"),
                secure: true
            )
        }
        GridRow {
            Text("寻址与安全")
            HStack(spacing: 8) {
                WorkbenchTogglePill(title: "Path-Style 路径寻址", isOn: $options.forcePathStyle)
                WorkbenchTogglePill(title: "跳过自签 TLS 校验", isOn: $options.insecureSkipTLSVerify)
            }
        }
    }
}

struct K8sTunnelProfileSection: View {
    @Environment(\.locale) private var locale
    let kubeProfiles: [ServiceProfile]
    @Binding var target: K8sTunnelTarget?

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        if !kubeProfiles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    WorkbenchTogglePill(
                        title: "通过 K8s ClusterIP 端口转发连接",
                        isOn: Binding(
                            get: { target != nil },
                            set: { enabled in
                                if enabled {
                                    if let first = kubeProfiles.first {
                                        target = K8sTunnelTarget(kubeProfileID: first.id, namespace: first.kubernetes?.defaultNamespace ?? "default")
                                    }
                                } else {
                                    target = nil
                                }
                            }
                        )
                    )
                }
                if let current = target {
                    HStack(spacing: 6) {
                        WorkbenchDropdown(
                            localized("K8s 集群"),
                            selection: Binding(
                                get: { current.kubeProfileID },
                                set: { target?.kubeProfileID = $0 }
                            ),
                            choices: kubeProfiles.map { ($0.id, $0.name) }
                        )
                        WorkbenchField(
                            label: localized("Namespace"),
                            text: Binding(get: { current.namespace }, set: { target?.namespace = $0 }),
                            placeholder: "default"
                        )
                    }
                    HStack(spacing: 6) {
                        WorkbenchDropdown(
                            localized("目标类型"),
                            selection: Binding(get: { current.targetKind }, set: { target?.targetKind = $0 }),
                            choices: [("service", "Service"), ("pod", "Pod")]
                        )
                        .frame(width: 96)
                        WorkbenchField(
                            label: localized("Service / Pod 名称"),
                            text: Binding(get: { current.targetName }, set: { target?.targetName = $0 }),
                            placeholder: "redis-master"
                        )
                        WorkbenchField(
                            label: localized("集群端口"),
                            text: Binding(
                                get: { String(current.remotePort) },
                                set: { if let p = UInt16($0), p > 0 { target?.remotePort = p } }
                            ),
                            placeholder: "6379"
                        )
                        .frame(width: 74)
                    }
                }
            }
        }
    }
}
