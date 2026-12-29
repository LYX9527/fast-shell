import Foundation
import Observation

@Observable @MainActor
final class KubernetesWorkbenchSession {
    private(set) var profile: ServiceProfile?
    private(set) var ready = false
    private(set) var busy = false
    private(set) var error: String?
    private(set) var notice: String?

    private(set) var document: KubeconfigDocument?
    private(set) var selectedContextName = ""
    private(set) var namespaces: [String] = ["default"]
    var selectedNamespace = "default"
    var activeTab: KubeResourceTab = .pods

    private(set) var pods: [KubePodItem] = []
    private(set) var deployments: [KubeDeploymentItem] = []
    private(set) var services: [KubeServiceItem] = []
    private(set) var events: [KubeEventItem] = []
    private(set) var configMaps: [KubeKeyValueResource] = []
    private(set) var secrets: [KubeKeyValueResource] = []

    var selectedPodID: String?
    var selectedDeploymentID: String?
    var selectedServiceID: String?
    var selectedConfigMapID: String?
    var selectedSecretID: String?

    // Pod Logs & Exec state
    var selectedContainer: String = ""
    var showPreviousLogs = false
    private(set) var podLogsText: String = ""
    private(set) var followingLogs = false
    private(set) var execOutput: String = ""
    private(set) var execRunning = false
    var execCommandHistory: [String] = []

    @ObservationIgnored private var activeSecret: String?
    @ObservationIgnored private var logFollowTask: Task<Void, Never>?

    var activeContext: KubeResolvedContext? {
        document?.contexts.first(where: { $0.name == selectedContextName }) ?? document?.contexts.first
    }

    var currentClient: KubernetesClient? {
        guard let ctx = activeContext else { return nil }
        return KubernetesClient(context: ctx, sshProfileID: profile?.sshProfileID, ownerID: profile?.id)
    }

    var selectedPod: KubePodItem? {
        pods.first(where: { $0.id == selectedPodID })
    }

    var selectedDeployment: KubeDeploymentItem? {
        deployments.first(where: { $0.id == selectedDeploymentID })
    }

    var selectedService: KubeServiceItem? {
        services.first(where: { $0.id == selectedServiceID })
    }

    var selectedKeyValueResource: KubeKeyValueResource? {
        switch activeTab {
        case .configMaps: configMaps.first(where: { $0.id == selectedConfigMapID })
        case .secrets: secrets.first(where: { $0.id == selectedSecretID })
        default: nil
        }
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        disconnect()
        self.profile = profile
        self.activeSecret = password
        busy = true
        error = nil
        notice = nil
        defer { busy = false }

        do {
            let doc = try KubeconfigParser.resolve(for: profile, secret: password)
            if let explicitCtx = profile.kubernetes?.contextName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitCtx.isEmpty,
               !doc.contexts.contains(where: { $0.name == explicitCtx }) {
                throw KubeconfigError.contextNotFound(explicitCtx)
            }
            self.document = doc
            self.selectedContextName = doc.currentContext
            if let ctx = activeContext {
                self.selectedNamespace = ctx.defaultNamespace
            }
            guard let client = currentClient else { throw KubeconfigError.noContexts }
            let loadedNS = try await client.listNamespaces()
            self.namespaces = loadedNS
            if !loadedNS.contains(self.selectedNamespace), let first = loadedNS.first {
                self.selectedNamespace = first
            }
            self.ready = true
            await reloadActiveTab()
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            self.error = error.localizedDescription
            self.ready = false
        }
    }

    func disconnect() {
        stopFollowingLogs()
        profile = nil
        activeSecret = nil
        document = nil
        ready = false
        busy = false
        error = nil
        notice = nil
        pods = []
        deployments = []
        services = []
        events = []
        configMaps = []
        secrets = []
        showPreviousLogs = false
        podLogsText = ""
        execOutput = ""
    }

    func switchContext(_ contextName: String) async {
        guard contextName != selectedContextName,
              let doc = document,
              let ctx = doc.contexts.first(where: { $0.name == contextName }) else { return }
        stopFollowingLogs()
        selectedContextName = contextName
        selectedNamespace = ctx.defaultNamespace
        guard let client = currentClient else { return }
        busy = true
        error = nil
        if let nsList = try? await client.listNamespaces(), !nsList.isEmpty {
            namespaces = nsList
            if !nsList.contains(selectedNamespace), let first = nsList.first {
                selectedNamespace = first
            }
        }
        busy = false
        await reloadActiveTab()
    }

    func switchNamespace(_ namespace: String) async {
        guard namespace != selectedNamespace else { return }
        stopFollowingLogs()
        selectedNamespace = namespace
        selectedPodID = nil
        selectedDeploymentID = nil
        selectedServiceID = nil
        selectedConfigMapID = nil
        selectedSecretID = nil
        await reloadActiveTab()
    }

    func switchTab(_ tab: KubeResourceTab) async {
        activeTab = tab
        if tab != .pods { stopFollowingLogs() }
        await reloadActiveTab()
    }

    func reloadActiveTab() async {
        guard ready, let client = currentClient else { return }
        if activeTab == .portForwards { return }
        let targetTab = activeTab
        let targetNS = selectedNamespace
        busy = true
        error = nil
        defer { if activeTab == targetTab && selectedNamespace == targetNS { busy = false } }

        do {
            switch targetTab {
            case .pods:
                let list = try await client.listPods(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                pods = list
                if let sel = selectedPod, !sel.containers.contains(selectedContainer) {
                    selectedContainer = sel.containers.first ?? ""
                }
            case .deployments:
                let list = try await client.listDeployments(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                deployments = list
            case .services:
                let list = try await client.listServices(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                services = list
            case .events:
                let list = try await client.listEvents(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                events = list
            case .configMaps:
                let list = try await client.listConfigMaps(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                configMaps = list
            case .secrets:
                let list = try await client.listSecrets(namespace: targetNS)
                guard activeTab == targetTab, selectedNamespace == targetNS else { return }
                secrets = list
            case .portForwards:
                break
            }
        } catch {
            guard !isWorkbenchCancellation(error), activeTab == targetTab, selectedNamespace == targetNS else { return }
            self.error = error.localizedDescription
        }
    }

    // MARK: - Pod Logs & Streaming Follow

    private static let maxRetainedLogUTF8Bytes = 512 * 1024

    func setShowPreviousLogs(_ previous: Bool, tailLines: Int = 300) async {
        guard showPreviousLogs != previous else { return }
        if previous { stopFollowingLogs() }
        showPreviousLogs = previous
        await loadPodLogs(tailLines: tailLines)
    }

    func jumpToPodLogs(podName: String, preferPrevious: Bool = false) async {
        stopFollowingLogs()
        if pods.isEmpty, let client = currentClient {
            pods = (try? await client.listPods(namespace: selectedNamespace)) ?? []
        }
        if let hit = pods.first(where: { $0.name == podName }) {
            activeTab = .pods
            selectedPodID = hit.id
            selectedContainer = hit.containers.first ?? ""
            showPreviousLogs = preferPrevious && hit.restarts > 0
            await loadPodLogs()
        }
    }

    func loadPodLogs(tailLines: Int = 300) async {
        guard let pod = selectedPod, let client = currentClient else { return }
        let container = selectedContainer.isEmpty ? pod.containers.first : selectedContainer
        let wantPrevious = showPreviousLogs
        do {
            let text = try await client.fetchPodLogs(
                namespace: pod.namespace,
                pod: pod.name,
                container: container,
                tailLines: tailLines,
                previous: wantPrevious
            )
            guard selectedPod?.id == pod.id, showPreviousLogs == wantPrevious else { return }
            podLogsText = text
            error = nil
        } catch {
            guard !isWorkbenchCancellation(error), selectedPod?.id == pod.id, showPreviousLogs == wantPrevious else { return }
            let desc = error.localizedDescription
            if wantPrevious && (desc.localizedCaseInsensitiveContains("previous terminated container") || desc.contains("HTTP 400")) {
                podLogsText = WorkbenchLocalization.string("该容器尚无前一次崩溃/终止实例日志 (previous=true)。")
                self.error = nil
            } else {
                self.error = desc
            }
        }
    }

    func toggleFollowLogs(tailLines: Int = 300) {
        if followingLogs {
            stopFollowingLogs()
            return
        }
        guard let pod = selectedPod, let client = currentClient else { return }
        if showPreviousLogs {
            showPreviousLogs = false
        }
        let targetPodID = pod.id
        let container = selectedContainer.isEmpty ? pod.containers.first : selectedContainer
        followingLogs = true
        podLogsText = ""
        error = nil
        logFollowTask = Task { [weak self] in
            do {
                let stream = client.streamPodLogs(
                    namespace: pod.namespace,
                    pod: pod.name,
                    container: container,
                    tailLines: tailLines,
                    previous: false
                )
                for try await chunk in stream {
                    guard !Task.isCancelled else { break }
                    guard let self, self.followingLogs, self.selectedPod?.id == targetPodID else { break }
                    self.appendStreamedLogChunk(chunk)
                }
            } catch {
                if !Task.isCancelled && !isWorkbenchCancellation(error) {
                    if let self, self.selectedPod?.id == targetPodID {
                        self.error = error.localizedDescription
                    }
                }
            }
            if let self {
                self.followingLogs = false
                self.logFollowTask = nil
            }
        }
    }

    private func appendStreamedLogChunk(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        podLogsText.append(chunk)
        let utf8Count = podLogsText.utf8.count
        if utf8Count > Self.maxRetainedLogUTF8Bytes {
            let dropTarget = utf8Count - (Self.maxRetainedLogUTF8Bytes * 3 / 4)
            var dropped = 0
            var cutIdx = podLogsText.startIndex
            while cutIdx < podLogsText.endIndex && dropped < dropTarget {
                let next = podLogsText.index(after: cutIdx)
                dropped += podLogsText[cutIdx..<next].utf8.count
                cutIdx = next
            }
            if let nl = podLogsText[cutIdx...].firstIndex(of: "\n") {
                cutIdx = podLogsText.index(after: nl)
            }
            podLogsText.removeSubrange(podLogsText.startIndex..<cutIdx)
        }
    }

    func stopFollowingLogs() {
        logFollowTask?.cancel()
        logFollowTask = nil
        followingLogs = false
    }

    // MARK: - Pod `/exec` Runner

    func runPodExecCommand(_ commandLine: String) async {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let pod = selectedPod, let client = currentClient, !execRunning else { return }
        if execCommandHistory.last != trimmed {
            execCommandHistory.append(trimmed)
        }
        execRunning = true
        error = nil
        defer { execRunning = false }

        let container = selectedContainer.isEmpty ? pod.containers.first : selectedContainer
        let argv = ["/bin/sh", "-c", trimmed]
        do {
            let res = try await client.execCommand(
                namespace: pod.namespace,
                pod: pod.name,
                container: container,
                commandTokens: argv
            )
            var out = "$ \(trimmed)\n"
            if !res.stdout.isEmpty { out += res.stdout }
            if !res.stderr.isEmpty { out += (out.hasSuffix("\n") ? "" : "\n") + "[stderr]\n" + res.stderr }
            out += (out.hasSuffix("\n") ? "" : "\n") + "(\(res.statusSummary))\n\n"
            execOutput += out
        } catch {
            self.error = error.localizedDescription
        }
    }

    func clearExecOutput() {
        execOutput = ""
    }

    // MARK: - Deployment Rollout Restart, ConfigMap/Secret Save & Port-Forward

    func rolloutRestart(_ deployment: KubeDeploymentItem) async {
        guard let client = currentClient else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await client.rolloutRestartDeployment(namespace: deployment.namespace, name: deployment.name)
            notice = WorkbenchLocalization.string("已触发 Deployment「\(deployment.name)」滚动重启 (Rollout Restart)。")
            deployments = (try? await client.listDeployments(namespace: selectedNamespace)) ?? deployments
        } catch {
            self.error = error.localizedDescription
        }
    }

    func saveKeyValueResource(_ resource: KubeKeyValueResource, updatedEntries: [String: String]) async throws {
        guard let client = currentClient else { throw KubeconfigError.noContexts }
        try await client.updateKeyValueResource(resource, updatedEntries: updatedEntries)
        notice = WorkbenchLocalization.string("已保存 \(resource.kind.rawValue)「\(resource.name)」。")
        await reloadActiveTab()
    }

    func startPortForward(targetKind: String, targetName: String, remotePort: UInt16, localPort: UInt16 = 0) async {
        guard let client = currentClient else { return }
        error = nil
        do {
            let started = try await K8sTunnelBroker.shared.startInteractiveForward(
                client: client,
                namespace: selectedNamespace,
                targetKind: targetKind,
                targetName: targetName,
                remotePort: remotePort,
                preferredLocalPort: localPort
            )
            notice = WorkbenchLocalization.string("已建立本地端口转发：\(started.localEndpoint) → \(started.targetSummary)（Pod: \(started.resolvedPodName)）")
        } catch {
            self.error = error.localizedDescription
        }
    }
}
