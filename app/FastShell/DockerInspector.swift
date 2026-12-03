import FastShellCore
import SwiftUI

@MainActor @Observable
final class DockerInspectorSession {
    private(set) var socket: DockerSocket?
    private(set) var busy = false
    private(set) var rows: [DockerContainer] = []
    private(set) var hasMore = false
    private var cache = DockerDetailCache()
    var selectedID: String? { cache.selectedID }
    var details: DockerDetails? { cache.selected }
    @ObservationIgnored private var queuedRead = false
    private(set) var issue: String?
    private(set) var note: String?
    private var attempted = false
    private var loaded = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var probe: Task<Void, Never>?

    func detect(model: WorkspaceModel, session: UInt64) {
        guard !attempted, model.hasRemoteSession(session) else { return }
        attempted = true
        // Cache with the SSH session so rapid tab changes cannot cancel and lose detection.
        probe = Task {
            await detectOnSession(model: model, session: session)
            probe = nil
        }
    }

    private func detectOnSession(model: WorkspaceModel, session: UInt64) async {
        // Admission failures aren't evidence Docker is missing. Briefly retry read-only detection.
        for _ in 0..<4 {
            do {
                let bytes = try await model.sshTool(session, operation: FS_SSH_DOCKER_PROBE)
                try Task.checkCancellation()
                socket = try DockerSocket(bytes)
                return
            } catch let error as WorkspaceModel.ToolFailure where error.admissionStatus == FS_LIMIT || error.admissionStatus == FS_BUSY {
                guard (try? await Task.sleep(for: .milliseconds(350))) != nil else { break }
            } catch {
                if !Task.isCancelled { return }
                break
            }
        }
        attempted = false
    }

    func appear(model: WorkspaceModel, session: UInt64) {
        if !loaded { refresh(model: model, session: session) }
    }

    func refresh(model: WorkspaceModel, session: UInt64) {
        run(model: model, session: session) { socket in
            try await self.refreshPage(model: model, session: session, socket: socket)
        }
    }

    func more(model: WorkspaceModel, session: UInt64) {
        guard hasMore, rows.count < DockerPage.limit, let last = rows.last?.id else { return }
        run(model: model, session: session) { socket in
            let bytes = try await model.sshTool(session, operation: FS_SSH_DOCKER_LIST, path: String(self.rows.count), other: socket.rawValue)
            try Task.checkCancellation()
            let page = try DockerPage(bytes, after: last)
            let ids = Set(self.rows.map(\.id))
            guard !page.items.isEmpty, !page.items.contains(where: { ids.contains($0.id) }) else {
                throw DockerProblem("容器列表已变化，请刷新后继续。")
            }
            self.rows += page.items
            self.hasMore = page.hasMore
        }
    }

    func toggle(_ id: String, model: WorkspaceModel, session: UInt64) {
        guard rows.contains(where: { $0.id == id }), model.hasRemoteSession(session) else { return }
        cache.toggle(id)
        readSelected(model: model, session: session)
    }

    private func readSelected(model: WorkspaceModel, session: UInt64) {
        guard let id = cache.needsRead else { return }
        if busy { queuedRead = true; return }
        run(model: model, session: session) { socket in
            try await self.inspect(id, model: model, session: session, socket: socket)
        }
    }

    func change(_ change: DockerChange, id: String, model: WorkspaceModel, session: UInt64) {
        guard id == selectedID, details?.state.change == change else { return }
        run(model: model, session: session) { socket in
            self.cache.invalidate(id) // Don't offer the old action after an unconfirmed outcome.
            let result: [UInt8]
            do {
                result = try await model.sshTool(session, operation: change == .start ? FS_SSH_DOCKER_START : FS_SSH_DOCKER_STOP,
                                                 path: id, other: socket.rawValue)
            } catch is CancellationError { throw CancellationError() }
            catch {
                throw DockerProblem("无法确认容器已\(change.title)。请先刷新，核对远端状态后再试。")
            }
            try Task.checkCancellation()
            switch String(decoding: result, as: UTF8.self) {
            case "ok\n": self.note = "已\(change.title)容器。"
            case "stale\n": self.note = "容器状态已变化，没有执行\(change.title)。"
            default: throw DockerProblem("Docker 未返回有效结果。请刷新后核对状态。")
            }
            // Keep the selection even on later pages. A refresh failure must not
            // turn an acknowledged change into an apparent mutation failure.
            try await self.inspect(id, model: model, session: session, socket: socket)
        }
    }

    func stop() {
        probe?.cancel()
        task?.cancel()
    }

    private func run(model: WorkspaceModel, session: UInt64, _ body: @escaping @MainActor (DockerSocket) async throws -> Void) {
        guard !busy, model.hasRemoteSession(session), let socket else { return }
        busy = true
        issue = nil
        note = nil
        task = Task {
            defer {
                busy = false
                task = nil
                if queuedRead {
                    queuedRead = false
                    if !Task.isCancelled { readSelected(model: model, session: session) }
                }
            }
            do {
                try Task.checkCancellation()
                try await body(socket)
            } catch {
                guard !Task.isCancelled, model.hasRemoteSession(session) else { return }
                issue = (error as? DockerProblem)?.message ?? (error as? WorkspaceModel.ToolFailure)?.message ?? DockerProblem.invalid.message
            }
        }
    }

    private func refreshPage(model: WorkspaceModel, session: UInt64, socket: DockerSocket) async throws {
        let bytes = try await model.sshTool(session, operation: FS_SSH_DOCKER_LIST, path: "0", other: socket.rawValue)
        try Task.checkCancellation()
        let page = try DockerPage(bytes, after: nil)
        rows = page.items
        hasMore = page.hasMore
        loaded = true
        cache.refreshed(rows)
        if let id = selectedID { try await inspect(id, model: model, session: session, socket: socket) }
    }

    private func inspect(_ id: String, model: WorkspaceModel, session: UInt64, socket: DockerSocket) async throws {
        let bytes = try await model.sshTool(session, operation: FS_SSH_DOCKER_INSPECT, path: id, other: socket.rawValue)
        try Task.checkCancellation()
        let inspected = try DockerDetails(bytes, id: id)
        cache.store(inspected, for: id)
        if let row = rows.firstIndex(where: { $0.id == id }) { rows[row].updateState(inspected.state) }
    }
}

@MainActor
struct DockerInspector: View {
    let model: WorkspaceModel
    let session: UInt64
    let host: String
    let docker: DockerInspectorSession
    let isCurrent: @MainActor () -> Bool
    let locate: @MainActor (DockerComposePath) -> Void
    @State private var pending: Pending?

    private struct Pending {
        let container: DockerContainer
        let change: DockerChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("容器").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if !docker.rows.isEmpty {
                    Text("\(docker.rows.count) 项").monospacedDigit().foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 4)
                WorkbenchAction("刷新", compact: true) { docker.refresh(model: model, session: session) }
                    .disabled(docker.busy)
            }
            Text(docker.socket == .rootless ? "当前 SSH 用户的 rootless Docker" : "SSH 主机的系统 Docker")
                .foregroundStyle(PanelPalette.muted)
            if docker.busy && docker.rows.isEmpty { WorkbenchActivityLine().accessibilityLabel("正在读取 Docker 容器") }
            if let note = docker.note { Text(note).foregroundStyle(PanelPalette.ink) }
            if let issue = docker.issue { Text(issue).foregroundStyle(PanelPalette.error) }
            if docker.rows.isEmpty {
                if !docker.busy && docker.issue == nil { Text("没有运行中或已停止的容器。").foregroundStyle(PanelPalette.muted) }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(docker.rows) { container in
                        row(container)
                        if docker.selectedID == container.id {
                            if let details = docker.details {
                                detail(details, container: container).padding(.horizontal, 8).padding(.vertical, 8)
                            } else if docker.busy {
                                Text("正在读取容器详情…").foregroundStyle(PanelPalette.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                            }
                        }
                        Rectangle().fill(PanelPalette.track).frame(height: 1)
                    }
                }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                if docker.hasMore {
                    if docker.rows.count < DockerPage.limit {
                        WorkbenchAction("加载更多", compact: true) { docker.more(model: model, session: session) }.disabled(docker.busy)
                    } else {
                        Text("只显示最近创建的 \(DockerPage.limit) 个容器。").foregroundStyle(PanelPalette.warning)
                    }
                }
            }
        }
        .onAppear { docker.appear(model: model, session: session) }
        .alert("更改容器状态？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { request in
            Button(request.change.title, role: request.change == .stop ? .destructive : nil) {
                guard isCurrent() else { return }
                docker.change(request.change, id: request.container.id, model: model, session: session)
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("在「\(host)」上\(request.change.title)容器「\(request.container.name)」（\(request.container.id.prefix(12))）？" +
                 (request.change == .stop ? " Docker 将按此容器的配置等待退出，超时后可能强制停止。" : ""))
        }
    }

    private func row(_ container: DockerContainer) -> some View {
        let selected = docker.selectedID == container.id
        let status = container.status.isEmpty ? container.state.caption : container.status
        return Button { docker.toggle(container.id, model: model, session: session) } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: selected ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent).frame(width: 9, height: 14).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: container.name).fontWeight(selected ? .semibold : .medium).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 8) {
                        if !container.createdAge.isEmpty {
                            Text("创建：\(container.createdAge)").foregroundStyle(PanelPalette.muted).layoutPriority(1)
                        }
                        Spacer(minLength: 0)
                        Text(verbatim: status)
                            .foregroundStyle(container.state == .running ? PanelPalette.good : PanelPalette.muted)
                    }.font(.system(size: 10)).lineLimit(1)
                }
            }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
        .help("\(container.name)\n创建：\(container.createdAge)\n状态：\(status)")
        .accessibilityHint(selected ? "收起容器详情" : "展开容器详情")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func detail(_ details: DockerDetails, container: DockerContainer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: String(container.id.prefix(12))).monospaced().foregroundStyle(PanelPalette.muted)
                    .help(container.id).textSelection(.enabled)
                Spacer()
                if let change = details.state.change {
                    WorkbenchAction(change.title + "…", compact: true) { pending = Pending(container: container, change: change) }
                        .disabled(docker.busy)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(details.configOnly ? "端口映射（未运行，显示配置）" : "端口映射").fontWeight(.semibold)
                if details.ports.isEmpty { Text("没有端口映射。").foregroundStyle(PanelPalette.muted) }
                else {
                    Text("SSH 主机端口:容器端口").font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    Text(verbatim: details.ports.flatMap(\.displayLines).joined(separator: "\n"))
                        .monospaced().textSelection(.enabled)
                }
            }
            Text("Compose 配置文件").fontWeight(.semibold)
            switch details.compose {
            case .unavailable:
                Text("容器未记录 Compose 配置文件路径。").foregroundStyle(PanelPalette.muted)
            case .missingWorkingDirectory:
                Text("Compose 只记录了相对路径，没有可用的工作目录，无法在 SFTP 定位。")
                    .foregroundStyle(PanelPalette.warning)
            case .invalid:
                Text("Compose 标记包含不支持的文件路径，无法在 SFTP 定位。")
                    .foregroundStyle(PanelPalette.warning)
            case let .paths(paths):
                ForEach(paths) { path in
                    HStack(spacing: 5) {
                        Text(verbatim: path.path).lineLimit(2).truncationMode(.middle).help(path.path)
                            .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                        Spacer(minLength: 3)
                        WorkbenchAction("在 SFTP 定位", compact: true) { locate(path) }.fixedSize()
                    }.foregroundStyle(PanelPalette.muted)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
