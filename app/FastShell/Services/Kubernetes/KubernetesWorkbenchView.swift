import AppKit
import SwiftUI

@MainActor
struct KubernetesWorkbenchView: View {
    @Environment(\.locale) private var locale
    let session: KubernetesWorkbenchSession
    @ObservedObject private var tunnelBroker = K8sTunnelBroker.shared

    @State private var filterText = ""
    @State private var podInspectorMode: PodInspectorTab = .logs
    @State private var logSearchText = ""
    @State private var execInput = ""
    @State private var revealSecrets = false
    @State private var diffEditingResource: KubeKeyValueResource?
    @State private var portForwardTarget: KubePortForwardPrompt?
    @State private var confirmingRestart: KubeDeploymentItem?

    private enum PodInspectorTab: String, CaseIterable {
        case logs, exec
        var titleResource: LocalizedStringResource {
            switch self {
            case .logs: "容器日志流"
            case .exec: "容器命令 (Exec)"
            }
        }
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !session.ready {
                offlineView
            } else {
                topBar
                Divider().overlay(PanelPalette.track)
                statusBanner
                mainWorkspace
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 11.5))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .sheet(item: $diffEditingResource) { res in
            KubernetesDiffEditorSheet(resource: res, session: session)
        }
        .sheet(item: $portForwardTarget) { target in
            KubernetesPortForwardSheet(prompt: target, session: session)
        }
        .sheet(item: $confirmingRestart) { dep in
            WorkbenchConfirmSheet(
                title: localized("滚动重启 Deployment「\(dep.name)」？"),
                message: localized("将向 \(dep.namespace)/\(dep.name) 注入 kubectl.kubernetes.io/restartedAt 注解，触发优雅滚动更新。"),
                confirmTitle: localized("确认滚动重启"),
                destructive: true,
                onConfirm: {
                    let target = dep
                    confirmingRestart = nil
                    Task { await session.rolloutRestart(target) }
                },
                onCancel: { confirmingRestart = nil }
            )
        }
    }

    private var offlineView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Kubernetes 工作台")
                .font(.system(size: 14, weight: .semibold))
            Text("连接后可切换集群 Context 与 Namespace，实时跟踪 Pod 日志、执行容器内命令、查看/对比编辑 ConfigMap 与 Secret、触发 Deployment 滚动重启，并将任意 K8s ClusterIP 转发至本机 127.0.0.1。")
                .foregroundStyle(PanelPalette.muted)
            if let err = session.error {
                Label(err, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.error)
            }
            if session.busy {
                WorkbenchActivityLine()
            }
        }
        .padding(16)
        .frame(maxWidth: 640, alignment: .leading)
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let doc = session.document {
                    Text("Context").foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(
                        localized("Kubernetes Context"),
                        selection: Binding(
                            get: { session.selectedContextName },
                            set: { next in _ = Task<Void, Never> { await session.switchContext(next) } }
                        ),
                        choices: doc.contexts.map { ($0.name, $0.name) }
                    )
                    .frame(width: 175)
                }

                Text("Namespace").foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(
                    localized("Namespace"),
                    selection: Binding(
                        get: { session.selectedNamespace },
                        set: { ns in _ = Task<Void, Never> { await session.switchNamespace(ns) } }
                    ),
                    choices: session.namespaces.map { ($0, $0) }
                )
                .frame(width: 150)

                WorkbenchField(
                    label: localized("筛选资源"),
                    text: $filterText,
                    placeholder: localized("按名称、IP 或状态筛选…"),
                    icon: "magnifyingglass"
                )
                .frame(maxWidth: 240)

                Spacer(minLength: 4)

                if !tunnelBroker.activeForwards.isEmpty {
                    WorkbenchAction("活跃转发 (\(tunnelBroker.activeForwards.count))", compact: true) {
                        Task { await session.switchTab(.portForwards) }
                    }
                }
                WorkbenchAction("刷新", compact: true) {
                    Task { await session.reloadActiveTab() }
                }
                .disabled(session.busy)
            }

            WorkbenchSegmentedTabs(
                selection: Binding(
                    get: { session.activeTab },
                    set: { tab in _ = Task<Void, Never> { await session.switchTab(tab) } }
                ),
                items: KubeResourceTab.allCases.map { ($0, localized($0.titleResource)) }
            )
            if session.busy { WorkbenchActivityLine(height: 2) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PanelPalette.surface)
    }

    @ViewBuilder
    private var statusBanner: some View {
        if let err = session.error {
            Label { Text(verbatim: err).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.circle") }
                .foregroundStyle(PanelPalette.error)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing)
        } else if let note = session.notice {
            Label { Text(verbatim: note).textSelection(.enabled) } icon: { Image(systemName: "checkmark.circle") }
                .foregroundStyle(PanelPalette.good)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing)
        }
    }

    @ViewBuilder
    private var mainWorkspace: some View {
        switch session.activeTab {
        case .pods:
            HSplitView {
                podsList.frame(minWidth: 280, idealWidth: 360)
                podDetailPane.frame(minWidth: 340, maxWidth: .infinity)
            }
        case .deployments:
            KubernetesDeploymentsListView(
                deployments: session.deployments,
                filterText: filterText,
                onRequestRestart: { confirmingRestart = $0 }
            )
        case .services:
            KubernetesServicesListView(
                services: session.services,
                filterText: filterText,
                onRequestPortForward: { portForwardTarget = $0 }
            )
        case .events:
            KubernetesEventsListView(
                events: session.events,
                filterText: filterText,
                onSelectPod: { podName, preferPrevious in
                    podInspectorMode = .logs
                    Task { await session.jumpToPodLogs(podName: podName, preferPrevious: preferPrevious) }
                }
            )
        case .configMaps, .secrets:
            KubernetesKeyValueSplitView(
                session: session,
                filterText: filterText,
                revealSecrets: $revealSecrets,
                onRequestDiffEdit: { diffEditingResource = $0 }
            )
        case .portForwards:
            KubernetesPortForwardsView(tunnelBroker: tunnelBroker)
        }
    }

    // MARK: - Pods View + Logs & Exec

    private var podsList: some View {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = session.pods.filter {
            q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) || $0.podIP.contains(q) || $0.phase.localizedCaseInsensitiveContains(q)
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { pod in
                    let selected = session.selectedPodID == pod.id
                    Button {
                        session.stopFollowingLogs()
                        session.selectedPodID = pod.id
                        session.selectedContainer = pod.containers.first ?? ""
                        session.showPreviousLogs = false
                        Task { await session.loadPodLogs() }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Circle()
                                    .fill(pod.isHealthy ? PanelPalette.good : (pod.phase == "Pending" ? PanelPalette.warning : PanelPalette.error))
                                    .frame(width: 7, height: 7)
                                Text(verbatim: pod.name)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(verbatim: pod.readySummary)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                            HStack(spacing: 8) {
                                Text(verbatim: pod.phase)
                                    .foregroundStyle(pod.isHealthy ? PanelPalette.good : PanelPalette.warning)
                                Text("重启 \(pod.restarts)")
                                Text(verbatim: pod.podIP)
                                Spacer()
                                Text(verbatim: KubeAgeFormatter.shortAge(since: pod.createdAt))
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
                }
            }
            .padding(6)
        }
        .background(PanelPalette.listing)
    }

    @ViewBuilder
    private var podDetailPane: some View {
        if let pod = session.selectedPod {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: pod.name)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                    if pod.containers.count > 1 {
                        WorkbenchDropdown(
                            localized("容器"),
                            selection: Binding(
                                get: { session.selectedContainer },
                                set: { c in
                                    session.stopFollowingLogs()
                                    session.selectedContainer = c
                                    _ = Task<Void, Never> { await session.loadPodLogs() }
                                }
                            ),
                            choices: pod.containers.map { ($0, $0) }
                        )
                        .frame(width: 140)
                    }
                    Spacer()
                    WorkbenchAction("端口转发…", compact: true) {
                        portForwardTarget = KubePortForwardPrompt(targetKind: "pod", targetName: pod.name, defaultPort: 8080)
                    }
                }

                WorkbenchSegmentedTabs(
                    selection: $podInspectorMode,
                    items: PodInspectorTab.allCases.map { ($0, localized($0.titleResource)) },
                    expand: false
                )

                if podInspectorMode == .logs {
                    HStack(spacing: 8) {
                        WorkbenchField(label: localized("过滤日志"), text: $logSearchText, placeholder: localized("筛选当前日志行…"), icon: "magnifyingglass")
                        WorkbenchTogglePill(
                            "前一次崩溃日志 (previous)",
                            isOn: Binding(
                                get: { session.showPreviousLogs },
                                set: { next in _ = Task<Void, Never> { await session.setShowPreviousLogs(next) } }
                            )
                        )
                        .help(pod.restarts > 0
                              ? localized("查看该容器上一次退出/崩溃前的日志 (previous=true，已重启 \(pod.restarts) 次)")
                              : localized("切换查看前一次终止容器实例日志 (previous=true)"))
                        WorkbenchTogglePill(
                            session.followingLogs ? "正在流式追加 (follow)" : "实时跟随 (follow)",
                            isOn: Binding(
                                get: { session.followingLogs },
                                set: { _ in session.toggleFollowLogs() }
                            )
                        )
                        .disabled(session.showPreviousLogs)
                        WorkbenchAction("刷新日志", compact: true) { Task { await session.loadPodLogs() } }
                            .disabled(session.followingLogs)
                        WorkbenchAction("复制", compact: true) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(session.podLogsText, forType: .string)
                        }
                    }
                    let displayedLogs = logSearchText.isEmpty
                        ? session.podLogsText
                        : session.podLogsText.components(separatedBy: "\n").filter { $0.localizedCaseInsensitiveContains(logSearchText) }.joined(separator: "\n")
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: displayedLogs.isEmpty ? localized("暂无容器日志输出。") : displayedLogs)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                } else {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "terminal").foregroundStyle(PanelPalette.muted)
                            RedisHistoryCommandField(
                                text: $execInput,
                                placeholder: localized("输入在容器内执行的命令（如 env / ps aux / ls -la，支持 ↑/↓ 历史）"),
                                history: session.execCommandHistory,
                                onSubmit: runExec
                            )
                        }
                        .modifier(WorkbenchControlChrome(focused: false))
                        WorkbenchAction(session.execRunning ? "执行中…" : "执行", primary: true, compact: true, action: runExec)
                            .disabled(session.execRunning || execInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        WorkbenchAction("清空", compact: true) { session.clearExecOutput() }
                    }
                    ScrollView([.vertical, .horizontal]) {
                        Text(verbatim: session.execOutput.isEmpty ? localized("通过 WebSocket v4.channel.k8s.io 在 Pod 容器内运行诊断命令。") : session.execOutput)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(10)
        } else {
            Text("从左侧选择一个 Pod 查看实时日志流、执行容器命令或建立本地端口转发。")
                .foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func runExec() {
        let cmd = execInput
        execInput = ""
        Task { await session.runPodExecCommand(cmd) }
    }
}
