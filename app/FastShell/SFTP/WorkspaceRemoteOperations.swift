import AppKit
import Combine
import FastShellCore
import Foundation
import WorkbenchConnectors

extension WorkspaceModel {
    @discardableResult
    func startForward(_ session: UInt64, ipv6: Bool, localPort: UInt16,
                      remoteHost: String = ForwardPreset.sessionHost, remotePort: UInt16,
                      label: String? = nil, mode: ForwardMode = .local) throws -> LiveForward {
        guard let bridge, hasRemoteSession(session) else { throw ToolFailure(message: WorkbenchLocalization.string("请先连接 SSH。")) }
        guard mode != .local || remotePort > 0 else { throw ToolFailure(message: WorkbenchLocalization.string("请输入 1–65535 之间的远端端口。")) }
        guard mode != .remote || localPort > 0 else { throw ToolFailure(message: WorkbenchLocalization.string("请输入 1–65535 之间的本机目标端口。")) }
        let targetHost: String
        if mode == .local {
            let trimmed = remoteHost.trimmingCharacters(in: .whitespaces)
            let rawHost = trimmed.isEmpty ? ForwardPreset.sessionHost : trimmed
            guard let normalized = ProfileDraft.normalizedHost(rawHost) else {
                throw ToolFailure(message: WorkbenchLocalization.string("请输入有效的转发目标 DNS 名称、IPv4 或 IPv6 地址，不带端口。"))
            }
            targetHost = normalized
        } else {
            targetHost = ForwardPreset.sessionHost
        }
        guard forwardSequence < .max else { throw ToolFailure(message: WorkbenchLocalization.string("本次运行的转发编号已用完。")) }
        forwardSequence += 1
        let id = forwardSequence
        let status: Int32
        let rule: LiveForward
        switch mode {
        case .local, .dynamic:
            let result = mode == .dynamic
                ? bridge.startDynamicForward(session, id: id, ipv6: ipv6, port: localPort)
                : bridge.startForward(session, id: id, ipv6: ipv6, localPort: localPort,
                                      host: targetHost, remotePort: remotePort)
            status = result.status
            rule = LiveForward(id: id, label: label, ipv6: ipv6, localPort: result.port,
                               remoteHost: targetHost, remotePort: remotePort, mode: mode)
        case .remote:
            status = bridge.startRemoteForward(session, id: id, ipv6: ipv6, port: remotePort, target: localPort)
            rule = LiveForward(id: id, label: label, ipv6: ipv6, localPort: localPort,
                               remoteHost: ForwardPreset.sessionHost, remotePort: 0, mode: mode)
        }
        switch status {
        case FS_OK:
            liveForwards[session, default: []].append(rule)
            return rule
        case FS_BUSY: throw ToolFailure(message: mode == .remote
            ? WorkbenchLocalization.string("此远端端口已有转发规则。")
            : WorkbenchLocalization.string("这个本机端口已被占用，请换一个端口或留空自动分配。"))
        case FS_LIMIT: throw ToolFailure(message: WorkbenchLocalization.string("转发规则已达上限，请先停止一条规则。"))
        case FS_INVALID: throw ToolFailure(message: WorkbenchLocalization.string("远端端口无效。"))
        case FS_UNAVAILABLE, FS_CLOSED, FS_NOT_FOUND: throw ToolFailure(message: WorkbenchLocalization.string("当前 SSH 会话无法提供端口转发。"))
        default: throw ToolFailure(message: WorkbenchLocalization.string("无法监听本机回环地址，请检查本机网络设置。"))
        }
    }

    func stopForward(_ session: UInt64, _ id: Int32) throws {
        guard let bridge, hasRemoteSession(session) else { return }
        let result = bridge.stopForward(session, id: id)
        guard result == FS_OK || result == FS_NOT_FOUND else { throw ToolFailure(message: WorkbenchLocalization.string("无法停止这条转发。")) }
        refreshForwards(session)
    }

    func ensureSSHTunnelSession(sshProfileID: UUID, sshName: String?, forDatabaseID: UUID? = nil) async throws -> UInt64 {
        if let activeTab = tabs.first(where: {
            $0.phase == .active && $0.profile?.id == sshProfileID && hasRemoteSession($0.id)
        }) {
            return activeTab.id
        }
        guard controlsEnabled, sshAvailable else {
            throw JDBCError(localizing: "SSH 引擎未就绪，无法建立数据库隧道。")
        }
        let targetWindow: UUID = if let dbID = forDatabaseID,
                                    let win = windows.first(where: { $0.value.pane(for: .database(dbID)) != nil })?.key {
            win
        } else {
            windows.keys.first(where: { shownWindows.contains($0) }) ?? windows.keys.first ?? Self.primaryWindowID
        }

        let sessionID: UInt64
        if let inProgress = tabs.first(where: { $0.profile?.id == sshProfileID && $0.phase.canStop }) {
            sessionID = inProgress.id
        } else {
            guard let route = try await store.savedConnectionPlan(id: sshProfileID),
                  let sshProfile = route.last else {
                let display = sshName ?? sshProfileID.uuidString
                throw JDBCError(localizing: "绑定的 SSH 主机「\(display)」已不存在，请重新选择隧道连接。")
            }
            try Task.checkCancellation()
            if let activeNow = tabs.first(where: {
                $0.phase == .active && $0.profile?.id == sshProfileID && hasRemoteSession($0.id)
            }) {
                return activeNow.id
            } else if let inProgressNow = tabs.first(where: { $0.profile?.id == sshProfileID && $0.phase.canStop }) {
                sessionID = inProgressNow.id
            } else {
                sessionID = try startSSHRouteForTunnel(route, title: sshProfile.name, in: targetWindow)
            }
        }

        var switchedFrom: (window: UUID, pane: SessionPane, page: WorkbenchContent)?
        defer {
            if let switchedFrom,
               let tab = tabs.first(where: { $0.id == sessionID }),
               tab.phase == .active,
               windows[switchedFrom.window]?.pane(for: switchedFrom.page) == switchedFrom.pane {
                showContent(switchedFrom.page, in: switchedFrom.window)
            }
        }

        let deadline = ContinuousClock.now + .seconds(90)
        while true {
            try Task.checkCancellation()
            guard let current = tabs.first(where: { $0.id == sessionID }) else {
                throw JDBCError(localizing: "SSH 隧道会话已关闭。")
            }
            if current.phase == .active && hasRemoteSession(sessionID) {
                return sessionID
            }
            let needsUserPrompt: Bool = switch current.phase {
            case .awaitingHost, .awaitingHostReplacement, .awaitingPassword, .awaitingKeyboard, .awaitingAgent:
                true
            default:
                false
            }
            if needsUserPrompt, switchedFrom == nil {
                let win = current.windowID
                let currentLayout = layout(in: win)
                if let pane = currentLayout.pane(containing: sessionID) {
                    let page = currentLayout.content(in: pane)
                    if page != .terminal {
                        switchedFrom = (win, pane, page)
                    }
                }
                select(sessionID)
                focusWorkbenchPane(in: win)
            }
            if !current.phase.canStop {
                if current.phase == .savedPasswordRejected {
                    switchedFrom = nil
                    select(sessionID)
                    focusWorkbenchPane(in: current.windowID)
                }
                throw JDBCError(WorkbenchLocalization.string("未能建立 SSH 隧道：\(current.phase.caption)"))
            }
            guard ContinuousClock.now < deadline else {
                throw JDBCError(localizing: "等待 SSH 隧道连接就绪超时，请完成 SSH 认证或检查网络后重试。")
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    func startDatabaseTunnelForward(sshSessionID: UInt64, remoteHost: String, remotePort: UInt16,
                                    label: String) throws -> (session: UInt64, ruleID: Int32, localPort: UInt16) {
        guard let bridge, hasRemoteSession(sshSessionID) else {
            throw JDBCError(localizing: "SSH 隧道会话未就绪，无法建立数据库隧道。")
        }
        guard forwardSequence < .max else {
            throw JDBCError(localizing: "本次运行的 SSH 转发编号已用完。")
        }
        forwardSequence += 1
        let ruleID = forwardSequence
        let result = bridge.startForward(sshSessionID, id: ruleID, ipv6: false, localPort: 0,
                                         host: remoteHost, remotePort: remotePort)
        guard result.status == FS_OK, result.port > 0 else {
            throw JDBCError(localizing: "无法通过 SSH 主机建立本地回环转发通道。")
        }
        let rule = LiveForward(id: ruleID, label: "DB · \(label)", ipv6: false,
                               localPort: result.port, remoteHost: remoteHost, remotePort: remotePort, mode: .local)
        liveForwards[sshSessionID, default: []].append(rule)
        return (sshSessionID, ruleID, result.port)
    }

    func refreshForwards(_ session: UInt64) {
        guard let bridge, hasRemoteSession(session), let rules = liveForwards[session] else { return }
        let refreshed: [LiveForward] = rules.compactMap { rule in
            let result = bridge.forwardStatus(session, id: rule.id)
            if result.status == FS_NOT_FOUND { return nil }
            guard result.status == FS_OK else { return rule }
            var updated = rule
            updated.stopping = result.info.stopping != 0
            updated.connections = result.info.connections
            updated.lastError = result.info.last_error
            if updated.mode == .remote { updated.remotePort = result.port }
            return updated
        }
        if refreshed != rules { liveForwards[session] = refreshed }
    }

    func hasRemoteSession(_ session: UInt64) -> Bool {
        controlsEnabled && tabs.contains { $0.id == session && $0.profile != nil && $0.phase == .active }
    }

    func metricsEnabled(for session: UInt64) -> Bool {
        hasRemoteSession(session) && !pausedMetrics.contains(session)
    }

    func setMetrics(_ enabled: Bool, for session: UInt64) {
        guard hasRemoteSession(session) else { return }
        if enabled { pausedMetrics.remove(session) } else { pausedMetrics.insert(session) }
    }

    struct ToolFailure: LocalizedError {
        let message: String
        var admissionStatus: Int32? = nil
        var resultStatus: Int32? = nil
        var targetExists = false
        var errorDescription: String? { message }
    }

    func sshTool(_ session: UInt64, operation: Int32, path: String = "", other: String = "", fd: Int32 = -1,
                 progress: (@MainActor (SSHTransferProgress) -> Void)? = nil) async throws -> [UInt8] {
        let waitForLane = operation != 0 && operation != 8 && operation != Int32(FS_SSH_CWD_PROBE) && fd < 0
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            try Task.checkCancellation()
            guard controlsEnabled, let bridge, tabs.contains(where: { $0.id == session && $0.profile != nil && $0.phase == .active }),
                  toolSequence < .max else { throw ToolFailure(message: WorkbenchLocalization.string("SSH 会话未连接。")) }
            toolSequence += 1
            let id = toolSequence
            do {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { reply in
                        let result = bridge.sshTool(session, id: id, operation: operation, path: path, other: other, fd: fd)
                        if result == FS_OK { tools[id] = PendingTool(session: session, reply: reply, progress: progress) }
                        else {
                            let message: LocalizedStringResource = result == FS_BUSY || result == FS_LIMIT
                                ? "请求过于频繁或已有任务，请稍后重试。" : "无法启动 SSH 辅助请求。"
                            reply.resume(throwing: ToolFailure(message: WorkbenchLocalization.string(message), admissionStatus: result))
                        }
                    }
                } onCancel: { [weak self] in
                    Task { @MainActor in self?.bridge?.cancelSSHTool(session, id: id) }
                }
            } catch let err as ToolFailure where waitForLane && (err.admissionStatus == FS_BUSY || err.admissionStatus == FS_LIMIT) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    func sftpDirectoryService(for session: UInt64, queued: Bool = false) -> SFTPDirectoryService {
        SFTPDirectoryService(readBytes: { request in
            func read(path: String = "", other: String = "") async throws -> [UInt8] {
                let operation: @MainActor @Sendable () async throws -> [UInt8] = {
                    try await self.sshTool(session, operation: 9, path: path, other: other)
                }
                return try await (queued ? self.waitForFileLane(operation) : operation())
            }
            switch request {
            case let .directory(path): return try await read(path: path, other: "perm-v1")
            case let .continuation(cursor): return try await read(other: cursor)
            }
        }, applyMutation: { request, progress in
            switch request {
            case let .createDirectory(path):
                if queued {
                    do { _ = try await self.waitForFileLane { try await self.sshTool(session, operation: 2, path: path) } }
                    catch let error as ToolFailure where error.targetExists { throw SFTPDownload.Collision() }
                } else { _ = try await self.sshTool(session, operation: 2, path: path) }
            case let .rename(source, destination): _ = try await self.sshTool(session, operation: 3, path: source, other: destination)
            case let .copy(source, destination): _ = try await self.sshTool(session, operation: 7, path: source, other: destination, progress: progress)
            case let .remove(path): _ = try await self.sshTool(session, operation: 6, path: path)
            case let .chmod(path, modeOctal):
                _ = try await self.sshTool(session, operation: Int32(FS_SSH_SFTP_CHMOD), path: path, other: modeOctal)
            }
        })
    }

    func openSFTPConnector(for session: UInt64, queued: Bool = false) throws -> SFTPConnectorSession {
        try WorkbenchConnectorCatalog.require(SFTPConnector.self).connect((self, session, queued), credential: ())
    }

    func runTransfer(_ request: TransferRequest, report: @escaping TransferQueue.Report) async throws -> URL? {
        guard request.hasSafeRemotePath else { throw TransferIssue(WorkbenchLocalization.string("文件名或路径不能安全地用于传输。")) }
        let connector = try openSFTPConnector(for: request.session, queued: true)
        defer { connector.close() }
        let conflict: SFTPDirectoryTransfer.ConflictResolver = { [self] conflict in
            if let resolveDownloadConflict { return try await resolveDownloadConflict(conflict) }
            return try await downloadConflicts.resolve(conflict) {
                guard let window = tabs.first(where: { $0.id == request.session })?.windowID else { return nil }
                return transferWindows.object(forKey: window as NSUUID)
            }
        }
        let copy: SFTPDirectoryTransfer.CopyFile = { [self] path, fd, report in
            let command: SFTPConnectorSession.FileCommand = request.direction == .download
                ? .download(.stream) : .upload(pipelined: request.kind == .file)
            do {
                try await connector.performOperation(.init(command, path: path, descriptor: fd, progress: report))
            } catch let error as ToolFailure where request.direction == .upload && error.targetExists {
                throw SFTPDownload.Collision()
            }
            if request.direction == .download, !hasRemoteSession(request.session) { throw CancellationError() }
        }
        switch (request.direction, request.kind) {
        case (.download, .file):
            return try await downloadFile(request, connector: connector, onConflict: conflict, report: report)
        case (.upload, .file):
            try await uploadFile(request, connector: connector, onConflict: conflict, report: report)
            return nil
        case (.download, .directory):
            return try await SFTPDirectoryTransfer.download(request, service: connector.directoryAccess,
                                                            onConflict: conflict, copy: copy, report: report)
        case (.upload, .directory):
            try await SFTPDirectoryTransfer.upload(request, service: connector.directoryAccess, copy: copy, report: report)
            return nil
        }
    }

    private func uploadFile(_ request: TransferRequest, connector: SFTPConnectorSession,
                            onConflict: SFTPDirectoryTransfer.ConflictResolver,
                            report: @escaping TransferQueue.Report) async throws {
        let checkpoint = request.uploadCheckpoint
        let trackedReport: TransferQueue.Report = { progress in
            checkpoint?.copiedBytes = max(checkpoint?.copiedBytes ?? 0, progress.copied)
            report(progress)
        }
        do {
            try await SFTPUpload.read(request.localURL) { fd in
                let stageToken = checkpoint?.stageToken
                let effectivePath = checkpoint?.targetRemotePath ?? request.remotePath
                let initialOverwrite = request.resumesUpload && (checkpoint?.overwriteConfirmed == true)
                do {
                    try await connector.performOperation(.init(
                        .upload(pipelined: true, overwrite: initialOverwrite, resume: request.resumesUpload, stageToken: stageToken),
                        path: effectivePath, descriptor: fd, progress: trackedReport
                    ))
                    checkpoint?.discard()
                    return
                } catch let error as ToolFailure where error.targetExists {
                    // Fall through to conflict prompt below.
                }
                let decision = try await onConflict(.init(
                    destination: URL(fileURLWithPath: effectivePath),
                    canOverwrite: true,
                    isDirectory: false,
                    isRemote: true,
                    remotePath: effectivePath
                ))
                try Task.checkCancellation()
                switch decision {
                case .cancel:
                    throw CancellationError()
                case .overwrite:
                    checkpoint?.overwriteConfirmed = true
                    guard Darwin.lseek(fd, 0, SEEK_SET) == 0 else {
                        throw TransferIssue(WorkbenchLocalization.string("无法重新读取本机源文件。"))
                    }
                    do {
                        try await connector.performOperation(.init(
                            .upload(pipelined: true, overwrite: true, resume: request.resumesUpload, stageToken: stageToken),
                            path: effectivePath, descriptor: fd, progress: trackedReport
                        ))
                        checkpoint?.discard()
                    } catch let error as ToolFailure where error.targetExists {
                        throw TransferIssue(WorkbenchLocalization.string("远端同名目标不是可覆盖的普通文件。"))
                    }
                case .keepBoth:
                    let name = request.name
                    let dot = name.lastIndex(of: ".").flatMap {
                        $0 != name.startIndex && name.index(after: $0) != name.endIndex ? $0 : nil
                    }
                    let stem = dot.map { String(name[..<$0]) } ?? name
                    let suffix = dot.map { String(name[$0...]) } ?? ""
                    for number in 1...1_024 {
                        try Task.checkCancellation()
                        let candidate = "\(stem) (\(number))\(suffix)"
                        guard SFTPPathSafety.isSafeName(candidate) else { break }
                        let candidatePath = RemoteDirectory.child(candidate, in: request.remoteDirectory)
                        guard SFTPPathSafety.isSafeAbsolutePath(candidatePath) else { break }
                        guard Darwin.lseek(fd, 0, SEEK_SET) == 0 else {
                            throw TransferIssue(WorkbenchLocalization.string("无法重新读取本机源文件。"))
                        }
                        checkpoint?.targetRemotePath = candidatePath
                        do {
                            try await connector.performOperation(.init(
                                .upload(pipelined: true, overwrite: false, resume: false, stageToken: stageToken),
                                path: candidatePath, descriptor: fd, progress: trackedReport
                            ))
                            checkpoint?.discard()
                            return
                        } catch let error as ToolFailure where error.targetExists {
                            continue
                        }
                    }
                    throw TransferIssue(WorkbenchLocalization.string("无法为上传文件找到可用的名称。"))
                }
            }
        } catch {
            let status = (error as? ToolFailure)?.resultStatus
            if hasRemoteSession(request.session), error is CancellationError || status == 1 || status == 2 || status == 7 {
                checkpoint?.retainIfUseful()
            } else {
                checkpoint?.discard()
            }
            throw error
        }
    }

    private func downloadFile(_ request: TransferRequest, connector: SFTPConnectorSession,
                              onConflict: SFTPDirectoryTransfer.ConflictResolver,
                              report: @escaping TransferQueue.Report) async throws -> URL {
        let checkpoint = request.downloadCheckpoint
        do {
            let saved = try await SFTPDownload.save(named: request.name, to: request.localURL, onConflict: onConflict,
                                                    checkpoint: checkpoint, resume: request.resumesDownload) { fd in
                let mode: SFTPConnectorSession.Download
                if request.resumesDownload {
                    guard let identity = checkpoint?.sourceIdentity else {
                        throw TransferIssue(WorkbenchLocalization.string("没有可验证的续传来源，请从头重试。"))
                    }
                    mode = .resume(identity)
                } else if let checkpoint {
                    let receipt = try await connector.performOperation(.init(.download(.snapshot), path: request.remotePath, descriptor: fd))
                    guard case let .snapshot(identity) = receipt else { throw TransferIssue(WorkbenchLocalization.string("服务器返回了无效的下载标识。")) }
                    checkpoint.sourceIdentity = identity
                    mode = identity.map(SFTPConnectorSession.Download.checked) ?? .fresh
                } else {
                    mode = .stream
                }
                try await connector.performOperation(.init(.download(mode), path: request.remotePath, descriptor: fd, progress: report))
                guard hasRemoteSession(request.session) else { throw CancellationError() }
            }
            checkpoint?.discard()
            return saved
        } catch {
            let status = (error as? ToolFailure)?.resultStatus
            if hasRemoteSession(request.session), error is CancellationError || status == 1 || status == 2 || status == 7 {
                checkpoint?.retainIfUseful()
            } else {
                checkpoint?.discard()
            }
            throw error
        }
    }

    func waitForFileLane(_ operation: @MainActor () async throws -> [UInt8]) async throws -> [UInt8] {
        let deadline = ContinuousClock.now + .seconds(45)
        while true {
            do { return try await operation() }
            catch let error as ToolFailure where error.admissionStatus == FS_BUSY || error.admissionStatus == FS_LIMIT {
                // Rejected admission did not move bytes or mutate any path.
                guard ContinuousClock.now < deadline else { throw TransferIssue(WorkbenchLocalization.string("文件通道仍在使用，请稍后重试。")) }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func attachTransferWindow(_ window: NSWindow, id: UUID) {
        transferWindows.setObject(window, forKey: id as NSUUID)
    }

    func finishTool(_ event: CoreEvent) {
        guard let entry = tools[event.value], entry.session == event.session else { return }
        tools.removeValue(forKey: event.value)
        let messages: [Int32: LocalizedStringResource] = [1: "该服务器未提供此功能。", 2: "请求超时，远端操作结果可能需要刷新确认。",
            3: "服务器拒绝请求或权限不足。", 4: "目标已存在，未覆盖。", 5: "服务器响应无效或超出大小上限。",
            6: "远端路径不存在。", 7: "无法读取或写入本地文件。", 8: "此操作在当前服务器上不可安全执行。",
            10: "远端文件在编辑期间已发生变化，未覆盖。请重新打开远端文件并合并修改。",
            11: "源文件已变化或无法验证，未保存传输。请检查源文件后从头重试。"]
        if event.signal == 0 { entry.reply.resume(returning: event.bytes) }
        else if event.signal == 9 { entry.reply.resume(throwing: CancellationError()) }
        else {
            entry.reply.resume(throwing: ToolFailure(message: WorkbenchLocalization.string(messages[event.signal] ?? "SSH 辅助请求失败。"),
                                                     resultStatus: event.signal, targetExists: event.signal == 4))
        }
    }

    func reportToolProgress(_ event: CoreEvent) {
        guard let entry = tools[event.value], entry.session == event.session, let progress = event.transferProgress else { return }
        entry.progress?(progress)
    }

    func clearTools(_ session: UInt64) {
        transfers.endSession(session)
        pausedMetrics.remove(session)
        liveForwards.removeValue(forKey: session)
        for id in tools.keys.filter({ tools[$0]?.session == session }) {
            tools.removeValue(forKey: id)?.reply.resume(throwing: ToolFailure(message: WorkbenchLocalization.string("SSH 会话已关闭。")))
        }
    }
}
