import AppKit
import SwiftUI
import WorkbenchUI

struct KubernetesDeploymentsListView: View {
    let deployments: [KubeDeploymentItem]
    let filterText: String
    let onRequestRestart: (KubeDeploymentItem) -> Void

    var body: some View {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = deployments.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { dep in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: dep.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Text(verbatim: dep.images.joined(separator: ", "))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted).lineLimit(1)
                        }
                        Spacer()
                        Text("Ready \(dep.replicaSummary) · Updated \(dep.updatedReplicas) · Avail \(dep.availableReplicas)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(dep.readyReplicas == dep.desiredReplicas ? PanelPalette.good : PanelPalette.warning)
                        WorkbenchAction("滚动重启 (Rollout Restart)", destructive: true, compact: true) {
                            onRequestRestart(dep)
                        }
                    }
                    .padding(10)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(12)
        }
    }
}

struct KubernetesServicesListView: View {
    let services: [KubeServiceItem]
    let filterText: String
    let onRequestPortForward: (KubePortForwardPrompt) -> Void

    var body: some View {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = services.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) || $0.clusterIP.contains(q) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { svc in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: svc.name).font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Text(verbatim: svc.serviceType)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(PanelPalette.accent)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(PanelPalette.selected, in: Capsule())
                            }
                            Text(verbatim: "ClusterIP: \(svc.clusterIP)  ·  Ports: \(svc.portsSummary)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                        }
                        Spacer()
                        if let firstPort = svc.ports.first {
                            WorkbenchAction("转发至本机 (Port-Forward)…", primary: true, compact: true) {
                                onRequestPortForward(KubePortForwardPrompt(
                                    targetKind: "service",
                                    targetName: svc.name,
                                    defaultPort: firstPort.port,
                                    availablePorts: svc.ports.map(\.port)
                                ))
                            }
                        }
                    }
                    .padding(10)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(12)
        }
    }
}

struct KubernetesKeyValueSplitView: View {
    @Bindable var session: KubernetesWorkbenchSession
    let filterText: String
    @Binding var revealSecrets: Bool
    let onRequestDiffEdit: (KubeKeyValueResource) -> Void

    var body: some View {
        HSplitView {
            keyValueResourceList.frame(minWidth: 220, idealWidth: 260, maxWidth: 360)
            keyValueDetailPane.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var keyValueResourceList: some View {
        let source = session.activeTab == .configMaps ? session.configMaps : session.secrets
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = source.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { item in
                    let isSelected = (session.activeTab == .configMaps ? session.selectedConfigMapID : session.selectedSecretID) == item.id
                    Button {
                        if session.activeTab == .configMaps { session.selectedConfigMapID = item.id }
                        else { session.selectedSecretID = item.id }
                    } label: {
                        HStack {
                            Text(verbatim: item.name)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Text("\(item.entries.count) 项")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: isSelected ? PanelPalette.selected : .clear))
                }
            }
            .padding(6)
        }
        .background(PanelPalette.listing)
    }

    @ViewBuilder
    private var keyValueDetailPane: some View {
        if let res = session.selectedKeyValueResource {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: "\(res.kind.rawValue) · \(res.name)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Spacer()
                    if res.kind == .secret {
                        WorkbenchTogglePill("显示明文", isOn: $revealSecrets)
                    }
                    WorkbenchAction("Diff 对比编辑…", primary: true, compact: true) {
                        onRequestDiffEdit(res)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(res.entries.keys.sorted(), id: \.self) { key in
                            let val = res.entries[key] ?? ""
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(verbatim: key)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                    Spacer()
                                    WorkbenchAction("复制", compact: true) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(val, forType: .string)
                                    }
                                }
                                Text(verbatim: (res.kind == .secret && !revealSecrets) ? "•••••••••••• (\(val.utf8.count) B)" : val)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }
            .padding(10)
        } else {
            Text("选择左侧 ConfigMap 或 Secret 查看键值并启动 Diff 对比编辑器。")
                .foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct KubernetesPortForwardsView: View {
    @ObservedObject var tunnelBroker: K8sTunnelBroker

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("K8sTunnelBroker 本地 ClusterIP 端口转发会话")
                    .font(.system(size: 13, weight: .semibold))
                Text("所有活跃转发均监听在 127.0.0.1，可直接供数据库、Redis、Kafka、MongoDB、gRPC 与 API 工作台直连内网微服务。")
                    .foregroundStyle(PanelPalette.muted)
                if tunnelBroker.activeForwards.isEmpty {
                    Text("当前没有运行中的端口转发。可在 Pods 或 Services 页点击「转发至本机」一键开启。")
                        .foregroundStyle(PanelPalette.muted)
                        .padding(.vertical, 16)
                } else {
                    ForEach(tunnelBroker.activeForwards) { fwd in
                        HStack(spacing: 10) {
                            Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(PanelPalette.good)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "\(fwd.localEndpoint)  →  \(fwd.targetSummary)")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Text(verbatim: "Context: \(fwd.clusterContext) · Pod: \(fwd.resolvedPodName)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                            Spacer()
                            WorkbenchAction("复制地址", compact: true) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fwd.localEndpoint, forType: .string)
                            }
                            WorkbenchAction("停止转发", destructive: true, compact: true) {
                                tunnelBroker.stopForward(fwd.id)
                            }
                        }
                        .padding(10)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .padding(12)
        }
    }
}
