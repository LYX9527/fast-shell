import FastShellCore
import Foundation

enum LocalPhase: Equatable {
    case starting, connecting, checkingHost, awaitingHost, checkingPassword, awaitingPassword, checkingKey, authenticating
    case awaitingKeyboard, awaitingAgent, awaitingHostReplacement, awaitingHostRemoval
    case restored, active, closing, exited(Int32, Int32), failed(Int32), savedPasswordRejected, privateKeyFailed(String), blocked(String), cancelled

    var caption: String {
        switch self {
        case .starting: WorkbenchLocalization.string("正在启动")
        case .connecting: WorkbenchLocalization.string("正在建立 SSH 连接")
        case .checkingHost: WorkbenchLocalization.string("正在核对主机密钥")
        case .awaitingHost: WorkbenchLocalization.string("等待确认主机身份")
        case .awaitingHostReplacement: WorkbenchLocalization.string("主机密钥已变更，是否继续信任？")
        case .awaitingHostRemoval: WorkbenchLocalization.string("连接已取消，是否删除本机保存的连接？")
        case .checkingPassword: WorkbenchLocalization.string("正在读取本机密码")
        case .awaitingPassword: WorkbenchLocalization.string("等待输入密码")
        case .checkingKey: WorkbenchLocalization.string("正在读取本机私钥")
        case .awaitingKeyboard: WorkbenchLocalization.string("SSH 键盘交互")
        case .awaitingAgent: WorkbenchLocalization.string("选择本机 SSH Agent")
        case .authenticating: WorkbenchLocalization.string("正在准备 SSH 会话")
        case .restored: WorkbenchLocalization.string("待打开")
        case .active: WorkbenchLocalization.string("运行中")
        case .closing: WorkbenchLocalization.string("正在关闭")
        case let .exited(_, signal) where signal != 0: WorkbenchLocalization.string("被信号 \(signal) 终止")
        case let .exited(code, _) where code >= 0: WorkbenchLocalization.string("已退出（\(code)）")
        case .exited: WorkbenchLocalization.string("已退出")
        case .failed(FS_FAILURE_START): WorkbenchLocalization.string("无法启动账户的本地 Shell")
        case .failed(FS_FAILURE_RESIZE): WorkbenchLocalization.string("无法应用终端尺寸")
        case .failed(FS_FAILURE_STALLED): WorkbenchLocalization.string("输出处理超时，已结束会话")
        case .failed(FS_FAILURE_DRAIN): WorkbenchLocalization.string("远端或本地终端未及时关闭")
        case .failed(FS_FAILURE_SSH_CONNECT): WorkbenchLocalization.string("无法完成 SSH 握手，请检查地址、端口和网络")
        case .failed(FS_FAILURE_SSH_HOST_REJECTED): WorkbenchLocalization.string("未验证主机密钥，已阻止连接")
        case .failed(FS_FAILURE_SSH_PROMPT_EXPIRED): WorkbenchLocalization.string("确认超时，请重新连接")
        case .failed(FS_FAILURE_SSH_AGENT_UNAVAILABLE): WorkbenchLocalization.string("无法使用此本机 SSH Agent。请确认它已启动，且套接字由当前用户拥有。")
        case .savedPasswordRejected: WorkbenchLocalization.string("服务器拒绝了已保存的密码")
        case .failed(FS_FAILURE_SSH_AUTH_REJECTED): WorkbenchLocalization.string("SSH 认证未成功，请检查服务器设置或凭据")
        case .failed(FS_FAILURE_SSH_SHELL_REJECTED): WorkbenchLocalization.string("未能打开远端 PTY 或 Shell")
        case .failed(FS_FAILURE_SSH_LOST): WorkbenchLocalization.string("SSH 连接已断开")
        case .failed(FS_FAILURE_SSH_HOST_CHANGED): WorkbenchLocalization.string("主机密钥变化，已阻止连接")
        case .failed(FS_FAILURE_SSH_ALGORITHM): WorkbenchLocalization.string("无法协商支持的 SSH 算法")
        case .failed(FS_FAILURE_MOSH_BOOTSTRAP): WorkbenchLocalization.string("无法启动远端 Mosh。请确认 mosh-server 已安装，且可从远端 PATH 运行。")
        case .failed(FS_FAILURE_MOSH_CLIENT): WorkbenchLocalization.string("Mosh 客户端未能继续。请检查服务器分配的 UDP 端口和防火墙。")
        case .failed: WorkbenchLocalization.string("终端发生 I/O 错误")
        case let .blocked(reason), let .privateKeyFailed(reason): reason
        case .cancelled: WorkbenchLocalization.string("已结束")
        }
    }

    var canStop: Bool {
        switch self {
        case .starting, .connecting, .checkingHost, .awaitingHost, .awaitingHostReplacement, .checkingPassword, .awaitingPassword,
             .checkingKey, .awaitingKeyboard, .awaitingAgent, .authenticating, .active: true
        default: false
        }
    }
    var allowsInput: Bool { self == .active }
}

struct SSHChallenge: Equatable, Identifiable {
    enum Request: Equatable {
        case host(SSHHostKey), password, privateKey, keyboard(SSHKeyboardRound), agent
    }
    let session: UInt64
    let sequence: Int32
    let hop: Int
    let request: Request
    var id: String { "\(session)/\(sequence)" }
}

struct SSHKeyboardRound: Equatable {
    struct Prompt: Equatable {
        let text: String
        let echo: Bool
    }
    let name: String
    let instructions: String
    let prompts: [Prompt]

    init?(payload: [UInt8]) {
        guard let count = payload.first, count <= 16 else { return nil }
        var offset = 1
        func readText() -> String? {
            guard payload.count - offset >= 2 else { return nil }
            let length = Int(payload[offset]) * 256 + Int(payload[offset + 1])
            offset += 2
            guard payload.count - offset >= length,
                  let text = String(bytes: payload[offset..<(offset + length)], encoding: .utf8) else { return nil }
            offset += length
            // Server text is plain text, not terminal output. Drop control and bidi formatting
            // characters so it cannot redraw or reorder the surrounding trusted UI.
            return String(text.unicodeScalars.filter {
                $0 == "\n" || $0 == "\t" ||
                    (!CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format)
            })
        }
        guard let name = readText(), let instructions = readText() else { return nil }
        var prompts: [Prompt] = []
        for _ in 0..<Int(count) {
            guard offset < payload.count, payload[offset] <= 1 else { return nil }
            let echo = payload[offset] == 1
            offset += 1
            guard let text = readText() else { return nil }
            prompts.append(Prompt(text: text, echo: echo))
        }
        guard offset == payload.count else { return nil }
        self.name = name
        self.instructions = instructions
        self.prompts = prompts
    }
}

struct SessionTab: Identifiable {
    let id: UInt64
    var windowID: UUID
    let title: String
    let surface: TerminalSurface
    var profile: ConnectionProfile? = nil
    var phase = LocalPhase.starting
    var challenge: SSHChallenge?
    var route: [ConnectionProfile] = []
    var hop = 0
    var submittedHop: Int?
    var hopKeys: [Int: SSHHostKey] = [:]
    var verifiedKey: SSHHostKey? { route.indices.last.flatMap { hopKeys[$0] } }
    var expectedKey: SSHHostKey?
    var rejectedKey: SSHHostKey?
    var shellOpened = false
    var canReconnectFromInput = false
    var skipSavedPasswordHop: Int?
    var usedSavedPassword = false
    var passwordMessage: String?
    var restoredEntry: SavedWorkspace.Entry?
    var lastRemoteDirectory: String?
    var previousTerminal: TerminalSurface?
    var failure: SSHFailureDetails?
    var externalProfile: ExternalConnectionProfile?
    var nativeConnection: NativeTerminalConnection?
    var dockerTarget: DockerChannelTarget?
    var isExternalTerminal: Bool { externalProfile != nil || dockerTarget != nil }
    var isMosh: Bool { externalProfile?.kind == .mosh }
    var supportsCommandInsertion: Bool { !isExternalTerminal || isMosh }
    var isConnectedRemoteTerminal: Bool {
        (profile != nil || externalProfile != nil || dockerTarget != nil) && phase == .active && shellOpened
    }
}

struct SSHFailureDetails {
    let hop: String
    let stage: String
    let reason: String
}

enum ForwardMode: Hashable {
    case local, remote, dynamic
}

struct LiveForward: Identifiable, Equatable {
    let id: Int32
    let label: String?
    let ipv6: Bool
    let localPort: UInt16
    var remoteHost: String = ForwardPreset.sessionHost
    var remotePort: UInt16
    var mode: ForwardMode = .local
    var connections: UInt32 = 0
    var lastError: Int32 = 0
    var stopping = false

    var localAddress: String { loopbackAddress(localPort) }
    var remoteAddress: String { loopbackAddress(remotePort) }
    var targetAddress: String {
        let formattedHost = remoteHost.contains(":") && !remoteHost.hasPrefix("[") ? "[\(remoteHost)]" : remoteHost
        return "\(formattedHost):\(remotePort)"
    }
    private func loopbackAddress(_ port: UInt16) -> String { ipv6 ? "[::1]:\(port)" : "127.0.0.1:\(port)" }
    var browserURL: URL? {
        guard mode == .local, !stopping, localPort > 0 else { return nil }
        return URL(string: "http://\(localAddress)")
    }
}
