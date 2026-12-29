import FastShellCore
import SwiftUI
import WorkbenchCore

@MainActor @Observable
final class DockerInspectorSession {
    private var connection: DockerConnectorSession?
    private var cursor: DockerConnectorSession.Cursor?
    private(set) var availableLocalSockets: [DockerSocket] = []
    var socket: DockerSocket? { connection?.socket }
    private(set) var busy = false
    private(set) var rows: [DockerContainer] = []
    private(set) var statsByID: [String: DockerContainerStats] = [:]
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
        guard !attempted else { return }
        if model.hasRemoteSession(session) {
            attempted = true
            // Cache with the SSH session so rapid tab changes cannot cancel and lose detection.
            probe = Task {
                await detectOnSession(model: model, session: session)
                probe = nil
            }
        } else if model.hasLocalShellSession(session) {
            attempted = true
            probe = Task {
                await detectLocalSockets(model: model, session: session)
                probe = nil
            }
        }
    }

    func switchLocalSocket(_ targetSocket: DockerSocket, model: WorkspaceModel, session: UInt64) {
        guard targetSocket.isLocal, targetSocket != connection?.socket else { return }
        task?.cancel()
        busy = false
        rows = []
        statsByID = [:]
        cursor = nil
        hasMore = false
        loaded = false
        connection?.close()
        connection = DockerConnectorSession(model: model, session: session, socket: targetSocket)
        refresh(model: model, session: session)
    }

    private func detectLocalSockets(model: WorkspaceModel, session: UInt64) async {
        let discovered = await LocalDockerUnixClient.probeAvailableSockets()
        guard !Task.isCancelled else { return }
        self.availableLocalSockets = discovered
        if let first = discovered.first {
            self.connection = DockerConnectorSession(model: model, session: session, socket: first)
        } else {
            attempted = false
        }
    }

    private func detectOnSession(model: WorkspaceModel, session: UInt64) async {
        // Admission failures aren't evidence Docker is missing. Briefly retry read-only detection.
        for _ in 0..<4 {
            do {
                let connector = try WorkbenchConnectorCatalog.require(DockerConnector.self)
                let connection = try await connector.connect((model, session), credential: ())
                guard !Task.isCancelled else { connection.close(); throw CancellationError() }
                self.connection = connection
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
        run(model: model, session: session) { connection in
            try await self.refreshPage(connection)
        }
    }

    func more(model: WorkspaceModel, session: UInt64) {
        guard let cursor else { return }
        run(model: model, session: session) { connection in
            let page = try await connection.listObjects((), after: cursor)
            let ids = Set(self.rows.map(\.id))
            guard !page.items.isEmpty, !page.items.contains(where: { ids.contains($0.id) }) else {
                throw DockerProblem("容器列表已变化，请刷新后继续。")
            }
            self.rows += page.items
            self.cursor = page.next
            self.hasMore = page.next != nil || page.limited
        }
    }

    func toggle(_ id: String, model: WorkspaceModel, session: UInt64) {
        guard rows.contains(where: { $0.id == id }), isSessionAlive(model: model, session: session) else { return }
        cache.toggle(id)
        readSelected(model: model, session: session)
    }

    private func readSelected(model: WorkspaceModel, session: UInt64) {
        guard let id = cache.needsRead else { return }
        if busy { queuedRead = true; return }
        run(model: model, session: session) { connection in
            try await self.inspect(id, connection: connection)
        }
    }

    func change(_ change: DockerChange, id: String, model: WorkspaceModel, session: UInt64) {
        guard id == selectedID, change == .restart || details?.state.change == change else { return }
        run(model: model, session: session) { connection in
            self.cache.invalidate(id) // Don't offer the old action after an unconfirmed outcome.
            let result: DockerConnectorSession.ChangeResult
            do {
                result = try await connection.performOperation(.init(change: change, id: id))
            } catch is CancellationError { throw CancellationError() }
            catch {
                let errMsg: LocalizedStringResource = switch change {
                case .start: "无法确认容器已启动。请先刷新，核对远端状态后再试。"
                case .stop: "无法确认容器已停止。请先刷新，核对远端状态后再试。"
                case .restart: "无法确认容器已重启。请先刷新，核对远端状态后再试。"
                }
                throw DockerProblem(errMsg)
            }
            try Task.checkCancellation()
            switch result {
            case .applied:
                let okMsg: LocalizedStringResource = switch change {
                case .start: "已启动容器。"
                case .stop: "已停止容器。"
                case .restart: "已重启容器。"
                }
                self.note = WorkbenchLocalization.string(okMsg)
            case .stale:
                let staleMsg: LocalizedStringResource = switch change {
                case .start: "容器状态已变化，没有执行启动。"
                case .stop: "容器状态已变化，没有执行停止。"
                case .restart: "容器状态已变化，没有执行重启。"
                }
                self.note = WorkbenchLocalization.string(staleMsg)
            case .invalidReply: throw DockerProblem("Docker 未返回有效结果。请刷新后核对状态。")
            }
            // Keep the selection even on later pages. A refresh failure must not
            // turn an acknowledged change into an apparent mutation failure.
            try await self.inspect(id, connection: connection)
        }
    }

    func stop() {
        probe?.cancel()
        task?.cancel()
        connection?.close()
        connection = nil
        cursor = nil
    }

    private func isSessionAlive(model: WorkspaceModel, session: UInt64) -> Bool {
        if connection?.socket.isLocal == true {
            return model.hasLocalShellSession(session)
        }
        return model.hasRemoteSession(session)
    }

    private func run(model: WorkspaceModel, session: UInt64, _ body: @escaping @MainActor (DockerConnectorSession) async throws -> Void) {
        guard !busy, isSessionAlive(model: model, session: session), let connection else { return }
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
                try await body(connection)
            } catch {
                guard !Task.isCancelled, isSessionAlive(model: model, session: session) else { return }
                issue = (error as? DockerProblem)?.message ?? (error as? WorkspaceModel.ToolFailure)?.message ?? DockerProblem.invalid.message
            }
        }
    }

    private func refreshPage(_ connection: DockerConnectorSession) async throws {
        let page = try await connection.listObjects((), after: nil)
        rows = page.items
        cursor = page.next
        hasMore = page.next != nil || page.limited
        loaded = true
        cache.refreshed(rows)
        if rows.contains(where: { $0.state == .running }),
           let stats = try? await connection.readStats() {
            statsByID = stats
        } else if !rows.contains(where: { $0.state == .running }) {
            statsByID = [:]
        }
        if let id = selectedID { try await inspect(id, connection: connection) }
    }

    private func inspect(_ id: String, connection: DockerConnectorSession) async throws {
        let inspected = try await connection.readDetail(id)
        cache.store(inspected, for: id)
        if let row = rows.firstIndex(where: { $0.id == id }) { rows[row].updateState(inspected.state) }
    }
}

@MainActor
struct DockerInspector: View {
    @Environment(\.locale) private var locale

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    let model: WorkspaceModel
    let session: UInt64
    let windowID: UUID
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
            Text(docker.socket?.captionText ?? localized("Docker"))
                .foregroundStyle(PanelPalette.muted)
            if docker.availableLocalSockets.count > 1, let activeSock = docker.socket {
                WorkbenchDropdown(
                    localized("本机 Docker 运行时"),
                    selection: Binding(
                        get: { activeSock.sshWireValue },
                        set: { nextPath in
                            if let chosen = docker.availableLocalSockets.first(where: { $0.sshWireValue == nextPath }) {
                                docker.switchLocalSocket(chosen, model: model, session: session)
                            }
                        }
                    ),
                    choices: docker.availableLocalSockets.map { ($0.sshWireValue, $0.captionText) }
                )
            }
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
        .workbenchConfirm(
            item: $pending,
            title: { _ in localized("更改容器状态？") },
            message: { request in
                let name = request.container.name
                let id = String(request.container.id.prefix(12))
                switch request.change {
                case .start:
                    return localized("在「\(host)」上启动容器「\(name)」（\(id)）？")
                case .stop:
                    return localized("在「\(host)」上停止容器「\(name)」（\(id)）？Docker 将按此容器的配置等待退出，超时后可能强制停止。")
                case .restart:
                    return localized("在「\(host)」上重启容器「\(name)」（\(id)）？正在处理的容器内连接将短暂中断。")
                }
            },
            confirmTitle: { request in localized(request.change.title) },
            destructive: pending?.change == .stop,
            onConfirm: { request in
                guard isCurrent() else { return }
                docker.change(request.change, id: request.container.id, model: model, session: session)
            }
        )
    }

    private func row(_ container: DockerContainer) -> some View {
        let selected = docker.selectedID == container.id
        let status = container.status.isEmpty ? localized(container.state.caption) : container.status
        let liveStats = docker.statsByID[container.id] ?? docker.statsByID.first(where: { container.id.hasPrefix($0.key) })?.value
        return HStack(spacing: 2) {
            Button { docker.toggle(container.id, model: model, session: session) } label: {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: selected ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(PanelPalette.accent).frame(width: 9, height: 14).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: container.name).fontWeight(selected ? .semibold : .medium).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 8) {
                            if let liveStats, container.state == .running {
                                Text(verbatim: String(format: "CPU %.1f%% · %@", liveStats.cpuPercent, liveStats.memSummary))
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.accent)
                            } else if !container.createdAge.isEmpty {
                                Text("创建：\(container.createdAge)").foregroundStyle(PanelPalette.muted).layoutPriority(1)
                            }
                            Spacer(minLength: 0)
                            Text(verbatim: status)
                                .foregroundStyle(container.state == .running ? PanelPalette.good : PanelPalette.muted)
                        }.font(.system(size: 10)).lineLimit(1)
                    }
                }.padding(.leading, 8).padding(.trailing, 3).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
            .help("\(container.name)\n创建：\(container.createdAge)\n状态：\(status)")
            .accessibilityHint(selected ? "收起容器详情" : "展开容器详情")
            .accessibilityAddTraits(selected ? .isSelected : [])
            rowAction(.logs, title: "查看 Docker 日志", container: container)
            rowAction(.exec, title: "打开容器终端", container: container)
                .disabled(container.state != .running)
        }.padding(.trailing, 5).background(selected ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private func rowAction(_ kind: DockerActionIcon.Kind, title: LocalizedStringResource, container: DockerContainer) -> some View {
        Button {
            guard isCurrent(), let socket = docker.socket,
                  let current = docker.rows.first(where: { $0.id == container.id }) else { return }
            let target = DockerChannelTarget(container: current, host: host, socket: socket)
            switch kind {
            case .logs: model.openDockerLogs(target, parent: session, in: windowID)
            case .exec:
                guard current.state == .running else { return }
                model.openDockerExec(target, parent: session, in: windowID)
            }
        } label: {
            DockerActionIcon(kind: kind).frame(width: 24, height: 26).contentShape(Rectangle())
        }.buttonStyle(WorkbenchButton(ink: DockerUI.ink))
            .disabled(!model.controlsEnabled)
            .help(localized(title))
            .accessibilityLabel(Text(title))
    }

    private func detail(_ details: DockerDetails, container: DockerContainer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: String(container.id.prefix(12))).monospaced().foregroundStyle(PanelPalette.muted)
                    .help(container.id).textSelection(.enabled)
                Spacer()
                if details.state == .running || details.state == .paused || details.state == .exited {
                    WorkbenchAction("重启…", compact: true) {
                        pending = Pending(container: container, change: .restart)
                    }.disabled(docker.busy)
                }
                if let change = details.state.change {
                    WorkbenchAction(change == .start ? "启动…" : "停止…", compact: true) { pending = Pending(container: container, change: change) }
                        .disabled(docker.busy)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(details.configOnly ? "端口映射（未运行，显示配置）" : "端口映射").fontWeight(.semibold)
                if details.ports.isEmpty { Text("没有端口映射。").foregroundStyle(PanelPalette.muted) }
                else {
                    Text(docker.socket?.isLocal == true ? "本机端口:容器端口" : "SSH 主机端口:容器端口")
                        .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                    Text(verbatim: details.ports.flatMap { $0.displayLines(locale: locale) }.joined(separator: "\n"))
                        .monospaced().textSelection(.enabled)
                }
            }
            Text("Compose 配置文件").fontWeight(.semibold)
            switch details.compose {
            case .unavailable:
                Text("容器未记录 Compose 配置文件路径。").foregroundStyle(PanelPalette.muted)
            case .missingWorkingDirectory:
                Text("Compose 只记录了相对路径，没有可用的工作目录，无法定位。")
                    .foregroundStyle(PanelPalette.warning)
            case .invalid:
                Text("Compose 标记包含不支持的文件路径，无法定位。")
                    .foregroundStyle(PanelPalette.warning)
            case let .paths(paths):
                ForEach(paths) { path in
                    HStack(spacing: 5) {
                        Text(verbatim: path.path).lineLimit(2).truncationMode(.middle).help(path.path)
                            .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                        Spacer(minLength: 3)
                        WorkbenchAction(docker.socket?.isLocal == true ? "在访达中显示" : "在 SFTP 定位", compact: true) {
                            locate(path)
                        }.fixedSize()
                    }.foregroundStyle(PanelPalette.muted)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}


struct DockerConnector: Connector {
    static let id = ConnectorID(rawValue: "docker.ssh")
    typealias Configuration = (model: WorkspaceModel, sshSession: UInt64)

    @MainActor func connect(_ configuration: Configuration, credential: Void) async throws -> DockerConnectorSession {
        let bytes = try await configuration.model.sshTool(configuration.sshSession, operation: FS_SSH_DOCKER_PROBE)
        try Task.checkCancellation()
        return DockerConnectorSession(model: configuration.model, session: configuration.sshSession, socket: try DockerSocket(bytes))
    }
}

@MainActor final class DockerConnectorSession: ObjectTreeSession, ObjectDetailSession, OperationSession {
    struct Cursor: Sendable {
        fileprivate let scope: UUID
        fileprivate let offset: Int
        fileprivate let previous: String
    }
    struct Operation: ConnectorOperation {
        let change: DockerChange
        let id: String
        var effect: ConnectorOperationEffect { .modifies }
    }

    enum ChangeResult: Sendable { case applied, stale, invalidReply }

    private let scope = UUID()
    private weak var model: WorkspaceModel?
    private let session: UInt64
    let socket: DockerSocket

    init(model: WorkspaceModel, session: UInt64, socket: DockerSocket) {
        self.model = model
        self.session = session
        self.socket = socket
    }

    func close() { model = nil } // Borrowed SSH transport; do not close the terminal.

    func listObjects(_: Void, after cursor: Cursor?) async throws -> ConnectorPage<DockerContainer, Cursor> {
        if let cursor, cursor.scope != scope { throw DockerProblem("容器列表已变化，请刷新后继续。") }
        let offset = cursor?.offset ?? 0
        if case let .local(socketPath, _) = socket {
            let page = try await LocalDockerUnixClient.listContainers(socketPath: socketPath, offset: offset)
            let nextOffset = offset + page.items.count
            let limited = page.hasMore && nextOffset >= DockerPage.limit
            let next = page.hasMore && !limited ? page.items.last.map {
                Cursor(scope: scope, offset: nextOffset, previous: $0.id)
            } : nil
            return .init(items: page.items, next: next, limited: limited)
        }
        let bytes = try await request(FS_SSH_DOCKER_LIST, path: String(offset))
        let page = try DockerPage(bytes, after: cursor?.previous)
        let nextOffset = offset + page.items.count
        let limited = page.hasMore && nextOffset >= DockerPage.limit
        let next = page.hasMore && !limited ? page.items.last.map {
            Cursor(scope: scope, offset: nextOffset, previous: $0.id)
        } : nil
        return .init(items: page.items, next: next, limited: limited)
    }

    func readDetail(_ id: String) async throws -> DockerDetails {
        if case let .local(socketPath, _) = socket {
            return try await LocalDockerUnixClient.inspectContainer(socketPath: socketPath, id: id).details
        }
        let bytes = try await request(FS_SSH_DOCKER_INSPECT, path: id)
        return try DockerDetails(bytes, id: id)
    }

    func readStats() async throws -> [String: DockerContainerStats] {
        if case let .local(socketPath, _) = socket {
            let page = try await LocalDockerUnixClient.listContainers(socketPath: socketPath, offset: 0)
            let running = page.items.filter { $0.state == .running }.map(\.id)
            return await LocalDockerUnixClient.readStats(socketPath: socketPath, runningIDs: running)
        }
        let bytes = try await request(FS_SSH_DOCKER_STATS, path: "")
        return DockerContainerStats.parseNDJSON(bytes)
    }

    func performOperation(_ operation: Operation) async throws -> ChangeResult {
        if case let .local(socketPath, _) = socket {
            let reply = try await LocalDockerUnixClient.changeContainer(
                socketPath: socketPath,
                change: operation.change,
                id: operation.id
            )
            return switch reply {
            case "ok": .applied
            case "stale": .stale
            default: .invalidReply
            }
        }
        let opCode: Int32 = switch operation.change {
        case .start: FS_SSH_DOCKER_START
        case .stop: FS_SSH_DOCKER_STOP
        case .restart: FS_SSH_DOCKER_RESTART
        }
        let bytes = try await request(opCode, path: operation.id)
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return switch text {
        case "ok": .applied
        case "stale": .stale
        default: .invalidReply
        }
    }

    private func request(_ operation: Int32, path: String) async throws -> [UInt8] {
        guard let model else { throw ConnectorSessionError.closed }
        let bytes = try await model.sshTool(session, operation: operation, path: path, other: socket.sshWireValue)
        try Task.checkCancellation()
        guard self.model != nil else { throw ConnectorSessionError.closed }
        return bytes
    }
}
