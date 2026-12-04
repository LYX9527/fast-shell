import AppKit
import Darwin
import FastShellCore
import SwiftUI
import UniformTypeIdentifiers

enum ExternalConnectionKind: String, CaseIterable, Identifiable {
    case telnet, serial, mosh, vnc

    var id: Self { self }

    var title: String {
        switch self {
        case .telnet: "Telnet"
        case .serial: WorkbenchLocalization.string("串口")
        case .mosh: "Mosh"
        case .vnc: "VNC"
        }
    }

    fileprivate var requirements: LocalizedStringResource {
        switch self {
        case .telnet: "选择已安装、兼容 BSD 的 telnet。Telnet 不加密，请勿用于传输敏感信息。"
        case .serial: "选择兼容 Taylor UUCP 的 cu（通常为 /usr/bin/cu）。需要已连接且可读写的 /dev/cu.* 设备。"
        case .mosh: "选择已安装的 mosh。远端需有 mosh-server；连接使用系统 SSH 设置和 UDP。"
        case .vnc: "使用 macOS 屏幕共享打开此 VNC 地址，不在 FastShell 中嵌入。"
        }
    }

    fileprivate var utilityKey: String { "externalConnection.\(rawValue).executable" }
}

struct ExternalTerminalLaunch {
    enum Endpoint {
        case telnet(host: String, port: UInt16)
        case serial(device: String, baud: UInt32)
        case mosh(host: String, user: String)
    }

    let executable: String
    let endpoint: Endpoint

    fileprivate init(executable: String, endpoint: Endpoint) {
        self.executable = executable
        self.endpoint = endpoint
    }

    var title: String {
        let kind: ExternalConnectionKind = switch endpoint {
        case .telnet: .telnet
        case .serial: .serial
        case .mosh: .mosh
        }
        return "\(kind.title) · \(address)"
    }

    var address: String {
        switch endpoint {
        case let .telnet(host, port): "\(ExternalConnectionValidation.hostForURL(host)):\(port)"
        case let .serial(device, _): device
        case let .mosh(host, user): "\(user)@\(ExternalConnectionValidation.hostForURL(host))"
        }
    }
}

private enum ExternalConnectionValidation: LocalizedError {
    case host, port, user, executable, device, screenSharing, launch

    var errorDescription: String? {
        let resource: LocalizedStringResource = switch self {
        case .host: "请输入有效的主机名或 IP 地址，不要包含协议、端口或路径。"
        case .port: "请输入 1 到 65535 之间的端口。"
        case .user: "请输入有效的 SSH 用户名（字母、数字、点、下划线或连字符）。"
        case .executable: "请选择可信的本地实用程序可执行文件（绝对路径）。"
        case .device: "请输入已连接的 /dev/cu.* 串口设备路径。"
        case .screenSharing: "无法打开 macOS 屏幕共享。"
        case .launch: "无法启动本地实用程序，请检查路径和连接参数。"
        }
        return WorkbenchLocalization.string(resource)
    }

    static func validatedHost(_ input: String) throws -> String {
        guard input.utf8.count <= 254, input.utf8.allSatisfy({ (0x21..<0x7f).contains($0) }) else { throw Self.host }
        let bracketed = input.hasPrefix("[") && input.hasSuffix("]")
        let value = bracketed ? String(input.dropFirst().dropLast()) : input
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 { return value }
        guard !bracketed else { throw Self.host }
        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 { return value }

        let name = value.hasSuffix(".") ? value.dropLast() : value[...]
        guard !name.isEmpty, name.utf8.count <= 253,
              !(name.contains(".") && name.utf8.allSatisfy({ isDigit($0) || $0 == 46 })),
              name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  let bytes = label.utf8
                  return bytes.count <= 63 && bytes.first.map(isAlphanumeric) == true
                      && bytes.last.map(isAlphanumeric) == true && bytes.allSatisfy({ isAlphanumeric($0) || $0 == 45 })
              }) else { throw Self.host }
        return value
    }

    static func hostForURL(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }

    static func validatedPort(_ value: String) throws -> UInt16 {
        guard value.utf8.count <= 5, value.utf8.allSatisfy(isDigit), let port = UInt16(value), port > 0 else { throw Self.port }
        return port
    }

    static func validatedUser(_ value: String) throws -> String {
        let bytes = value.utf8
        guard bytes.count <= 64, let first = bytes.first, isAlphanumeric(first) || first == 95,
              bytes.allSatisfy({ isAlphanumeric($0) || [45, 46, 95].contains($0) }) else { throw Self.user }
        return value
    }

    static func validatedExecutable(_ path: String, kind: ExternalConnectionKind) throws -> String {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, path.rangeOfCharacter(from: .controlCharacters) == nil,
              kind != .mosh || !path.contains(":"), FileManager.default.isExecutableFile(atPath: path) else {
            throw Self.executable
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw Self.executable }
        return path
    }

    static func validatedDevice(_ value: String) throws -> String {
        let prefix = "/dev/cu."
        let suffix = value.dropFirst(prefix.count).utf8
        var info = stat()
        guard value.hasPrefix(prefix), (1...255).contains(suffix.count),
              suffix.allSatisfy({ isAlphanumeric($0) || [45, 46, 95].contains($0) }),
              lstat(value, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFCHR),
              access(value, R_OK | W_OK) == 0 else { throw Self.device }
        return value
    }

    static func screenSharingURL(host input: String, port inputPort: String) throws -> URL {
        var components = URLComponents()
        components.scheme = "vnc"
        components.host = hostForURL(try validatedHost(input))
        components.port = Int(try validatedPort(inputPort))
        guard let url = components.url else { throw Self.host }
        return url
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isDigit(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

@MainActor
struct ExternalConnectionSheet: View {
    let kind: ExternalConnectionKind
    let launchTerminal: (ExternalTerminalLaunch) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var executable: String
    @State private var host = ""
    @State private var port: String
    @State private var user = ""
    @State private var device = ""
    @State private var baud: UInt32 = 115200
    @State private var choosingExecutable = false
    @State private var opening = false
    @State private var error: String?

    init(kind: ExternalConnectionKind, launchTerminal: @escaping (ExternalTerminalLaunch) throws -> Void) {
        self.kind = kind
        self.launchTerminal = launchTerminal
        _executable = State(initialValue: UserDefaults.standard.string(forKey: kind.utilityKey) ?? (kind == .serial ? "/usr/bin/cu" : ""))
        _port = State(initialValue: kind == .vnc ? "5900" : "23")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(kind.title).font(.headline)
            Text(WorkbenchLocalization.string(kind.requirements)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                if kind != .vnc {
                    GridRow {
                        Text("本地可执行文件")
                        HStack {
                            TextField("本地可执行文件", text: $executable, prompt: Text(verbatim: executableExample))
                                .labelsHidden().font(.system(.body, design: .monospaced))
                            Button("选择文件…") { choosingExecutable = true }
                        }
                    }
                }
                if kind == .serial {
                    GridRow {
                        Text("串口设备")
                        TextField("串口设备", text: $device, prompt: Text(verbatim: "/dev/cu.usbserial-…"))
                            .labelsHidden().font(.system(.body, design: .monospaced))
                    }
                    GridRow {
                        Text("波特率")
                        Picker("波特率", selection: $baud) {
                            ForEach([1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400] as [UInt32], id: \.self) { rate in
                                Text(verbatim: String(rate)).tag(rate)
                            }
                        }.labelsHidden()
                    }
                } else {
                    GridRow {
                        Text("主机")
                        TextField("主机", text: $host).labelsHidden()
                    }
                    if kind == .mosh {
                        GridRow {
                            Text("用户名")
                            TextField("用户名", text: $user).labelsHidden()
                        }
                    } else {
                        GridRow {
                            Text("端口")
                            TextField("端口", text: $port).labelsHidden()
                        }
                    }
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(opening)
                Button {
                    connect()
                } label: {
                    if kind == .vnc { Text("打开屏幕共享") } else { Text("连接") }
                }.keyboardShortcut(.defaultAction).disabled(opening)
            }
        }
        .padding(20)
        .frame(width: 490)
        .interactiveDismissDisabled(opening)
        .fileImporter(isPresented: $choosingExecutable, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): executable = url.path; error = nil
            case .failure: error = ExternalConnectionValidation.executable.localizedDescription
            }
        }
    }

    private var executableExample: String {
        switch kind {
        case .telnet: "/opt/homebrew/bin/telnet"
        case .serial: "/usr/bin/cu"
        case .mosh: "/opt/homebrew/bin/mosh"
        case .vnc: ""
        }
    }

    private func connect() {
        error = nil
        do {
            if kind == .vnc {
                try openScreenSharing(ExternalConnectionValidation.screenSharingURL(host: host, port: port))
                return
            }
            let path = try ExternalConnectionValidation.validatedExecutable(executable, kind: kind)
            let endpoint: ExternalTerminalLaunch.Endpoint = switch kind {
            case .telnet:
                try .telnet(host: ExternalConnectionValidation.validatedHost(host), port: ExternalConnectionValidation.validatedPort(port))
            case .serial:
                try .serial(device: ExternalConnectionValidation.validatedDevice(device), baud: baud)
            case .mosh:
                try .mosh(host: ExternalConnectionValidation.validatedHost(host), user: ExternalConnectionValidation.validatedUser(user))
            case .vnc:
                throw ExternalConnectionValidation.launch
            }
            try launchTerminal(ExternalTerminalLaunch(executable: path, endpoint: endpoint))
            UserDefaults.standard.set(path, forKey: kind.utilityKey)
            dismiss()
        } catch let failure {
            if (failure as? TerminalAdmissionError)?.status == FS_LIMIT {
                error = WorkbenchLocalization.string("会话已达上限，关闭一个标签后重试。")
            } else {
                error = (failure as? ExternalConnectionValidation)?.localizedDescription ?? ExternalConnectionValidation.launch.localizedDescription
            }
        }
    }

    private func openScreenSharing(_ url: URL) throws {
        // Target Apple's application, not an arbitrary registered VNC scheme handler.
        let locations = ["/System/Applications/Utilities/Screen Sharing.app",
                         "/System/Library/CoreServices/Applications/Screen Sharing.app",
                         "/System/Library/CoreServices/Screen Sharing.app"]
        guard let app = locations.lazy.map({ URL(fileURLWithPath: $0, isDirectory: true) }).first(where: {
            Bundle(url: $0)?.bundleIdentifier == "com.apple.ScreenSharing"
        }) else { throw ExternalConnectionValidation.screenSharing }
        opening = true
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, failure in
            let failed = failure != nil
            Task { @MainActor in
                opening = false
                if failed { error = ExternalConnectionValidation.screenSharing.localizedDescription }
                else { dismiss() }
            }
        }
    }
}
