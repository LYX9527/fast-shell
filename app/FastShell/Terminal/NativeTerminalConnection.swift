import Darwin
import Dispatch
import Foundation
import Network

struct SerialSettings: Codable, Equatable, Sendable {
    enum DataBits: Int, CaseIterable, Codable, Sendable { case five = 5, six, seven, eight }
    enum StopBits: Int, CaseIterable, Codable, Sendable { case one = 1, two }
    enum Parity: String, CaseIterable, Codable, Sendable {
        case none, even, odd

        var title: LocalizedStringResource {
            switch self {
            case .none: "无"
            case .even: "偶校验"
            case .odd: "奇校验"
            }
        }
    }
    enum FlowControl: String, CaseIterable, Codable, Sendable {
        case none, software, hardware

        var title: LocalizedStringResource {
            switch self {
            case .none: "无"
            case .software: "软件 (XON/XOFF)"
            case .hardware: "硬件 (RTS/CTS)"
            }
        }
    }

    var dataBits: DataBits = .eight
    var parity: Parity = .none
    var stopBits: StopBits = .one
    var flowControl: FlowControl = .none

    static func validDevicePath(_ path: String) -> Bool {
        let prefix = "/dev/cu."
        let suffix = path.utf8.dropFirst(prefix.utf8.count)
        return path.hasPrefix(prefix) && (1...252).contains(suffix.count)
            && suffix.allSatisfy { isASCIIAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    func apply(to raw: inout termios) {
        cfmakeraw(&raw)
        raw.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY | INPCK | IGNPAR)
        raw.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTSCTS | CDTR_IFLOW | CDSR_OFLOW | CCAR_OFLOW)
        raw.c_cflag |= tcflag_t(CREAD | CLOCAL)
        let size = switch dataBits {
        case .five: CS5
        case .six: CS6
        case .seven: CS7
        case .eight: CS8
        }
        raw.c_cflag |= tcflag_t(size)
        if parity != .none {
            raw.c_cflag |= tcflag_t(PARENB)
            if parity == .odd { raw.c_cflag |= tcflag_t(PARODD) }
            raw.c_iflag |= tcflag_t(INPCK | IGNPAR)
        }
        if stopBits == .two { raw.c_cflag |= tcflag_t(CSTOPB) }
        switch flowControl {
        case .none: break
        case .software:
            raw.c_iflag |= tcflag_t(IXON | IXOFF)
            withUnsafeMutableBytes(of: &raw.c_cc) { cc in
                cc[Int(VSTART)] = 0x11
                cc[Int(VSTOP)] = 0x13
            }
        case .hardware: raw.c_cflag |= tcflag_t(CRTSCTS)
        }
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }
    }
}

/// A single-use transport. Keep the connection alive while its terminal tab is open.
@MainActor
final class NativeTerminalConnection {
    enum Endpoint {
        case telnet(host: String, port: UInt16)
        case serial(devicePath: String, baudRate: UInt32, settings: SerialSettings)
        case localDockerExec(socketPath: String, containerID: String)
    }

    enum Failure: LocalizedError, Sendable {
        case invalidTelnetEndpoint, telnetConnect, telnetIO
        case invalidSerialDevice, serialOpen, serialConfigure, serialIO
        case dockerExecConnect, dockerExecIO
        case outputBacklog

        var errorDescription: String? {
            let resource: LocalizedStringResource = switch self {
            case .invalidTelnetEndpoint: "请输入有效的 Telnet 主机和端口。"
            case .telnetConnect: "无法连接 Telnet 主机。"
            case .telnetIO: "Telnet 连接读写失败。"
            case .invalidSerialDevice: "请输入已连接的 /dev/cu.* 串口设备路径。"
            case .serialOpen: "无法打开串口设备，请检查设备和访问权限。"
            case .serialConfigure: "无法配置串口设备，请检查设备支持的波特率、帧格式和流控。"
            case .serialIO: "串口连接读写失败。"
            case .dockerExecConnect: "无法在本地 Docker 容器中启动交互式终端 (docker exec -it)。"
            case .dockerExecIO: "本地 Docker 容器终端连接已中断。"
            case .outputBacklog: "终端发送缓冲区已满，连接已关闭。"
            }
            return WorkbenchLocalization.string(resource)
        }
    }

    private enum Phase { case idle, connecting, ready, closed }
    private static let maximumBacklog = 256 * 1024
    private let endpoint: Endpoint
    private let onData: ([UInt8]) -> Void
    private let onReady: () -> Void
    private let onFailure: (Failure) -> Void
    private let onEnd: () -> Void
    private var phase: Phase = .idle
    private var tcp: NWConnection?
    private var connectDeadline: Task<Void, Never>?
    private var telnet: NativeTelnetCodec
    private var serial: SerialTerminalIO?
    private var dockerExec: LocalDockerExecTerminalIO?
    private var initialSize: TerminalSize
    private var output = Data()
    private var writingBytes = 0

    init(endpoint: Endpoint, initialSize: TerminalSize = .initial,
         onData: @escaping ([UInt8]) -> Void, onReady: @escaping () -> Void,
         onFailure: @escaping (Failure) -> Void, onEnd: @escaping () -> Void) {
        self.endpoint = endpoint
        self.initialSize = initialSize
        self.telnet = NativeTelnetCodec(size: initialSize)
        self.onData = onData
        self.onReady = onReady
        self.onFailure = onFailure
        self.onEnd = onEnd
    }

    deinit {
        connectDeadline?.cancel()
        tcp?.cancel()
        serial?.close()
        dockerExec?.close()
    }

    func start() {
        guard phase == .idle else { return }
        phase = .connecting
        switch endpoint {
        case let .telnet(host, port): startTelnet(host: host, port: port)
        case let .serial(devicePath, baudRate, settings):
            let serial = SerialTerminalIO { [weak self] event in
                Task { @MainActor in self?.handleSerial(event) }
            }
            self.serial = serial
            serial.start(path: devicePath, baudRate: baudRate, settings: settings)
        case let .localDockerExec(socketPath, containerID):
            let execIO = LocalDockerExecTerminalIO { [weak self] event in
                Task { @MainActor in self?.handleDockerExec(event) }
            }
            self.dockerExec = execIO
            execIO.start(socketPath: socketPath, containerID: containerID, initialSize: initialSize)
        }
    }

    /// Input is accepted only after onReady. Neither transport sends stored credentials or echoes local input.
    func send(_ bytes: [UInt8]) {
        guard phase == .ready, !bytes.isEmpty else { return }
        guard bytes.count <= Self.maximumBacklog - writingBytes - output.count else {
            finish(.outputBacklog)
            return
        }
        enqueue(tcp == nil ? Data(bytes) : NativeTelnetCodec.encode(bytes))
    }

    func resize(_ size: TerminalSize) {
        guard phase != .closed else { return }
        switch endpoint {
        case .telnet:
            enqueue(telnet.resize(size))
        case .localDockerExec:
            dockerExec?.resize(size)
        case .serial:
            break
        }
    }

    /// User-initiated close is silent. Remote close calls onEnd; failure calls only onFailure.
    func close() {
        guard phase != .closed else { return }
        phase = .closed
        connectDeadline?.cancel()
        connectDeadline = nil
        tcp?.stateUpdateHandler = nil
        tcp?.cancel()
        tcp = nil
        serial?.close()
        serial = nil
        dockerExec?.close()
        dockerExec = nil
        output = Data()
        writingBytes = 0
    }

    private func finish(_ failure: Failure? = nil) {
        guard phase == .connecting || phase == .ready else { return }
        close()
        if let failure { onFailure(failure) } else { onEnd() }
    }

    private func enqueue(_ data: Data) {
        guard phase == .ready, !data.isEmpty else { return }
        guard data.count <= Self.maximumBacklog - writingBytes - output.count else {
            finish(.outputBacklog)
            return
        }
        output.append(data)
        writeNext()
    }

    private func writeNext() {
        guard phase == .ready, writingBytes == 0, !output.isEmpty else { return }
        let data = output
        output = Data()
        writingBytes = data.count
        if let tcp {
            tcp.send(content: data, completion: .contentProcessed { [weak self] error in
                let failed = error != nil
                Task { @MainActor [weak self] in
                    guard let self, phase == .ready else { return }
                    if failed { finish(.telnetIO) } else { didWrite() }
                }
            })
        } else if let dockerExec {
            dockerExec.send(data)
        } else {
            serial?.send(data)
        }
    }

    private func didWrite() {
        writingBytes = 0
        writeNext()
    }

    private func startTelnet(host: String, port: UInt16) {
        let validHost = host.utf8.count <= 254 && !host.isEmpty && (host.contains(":")
            ? IPv6Address(host) != nil
            : host.utf8.allSatisfy { isASCIIAlphanumeric($0) || $0 == 45 || $0 == 46 })
        guard validHost, port != 0, let port = NWEndpoint.Port(rawValue: port) else {
            finish(.invalidTelnetEndpoint)
            return
        }
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port,
                                      using: NWParameters(tls: nil, tcp: options))
        tcp = connection
        connection.stateUpdateHandler = { [weak self] update in
            switch update {
            case .ready: Task { @MainActor in self?.telnetReady() }
            case .failed: Task { @MainActor in self?.telnetFailed() }
            default: break
            }
        }
        // Network may remain in .waiting (e.g. no viable path) instead of reporting .failed.
        connectDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, phase == .connecting else { return }
            finish(.telnetConnect)
        }
        connection.start(queue: DispatchQueue(label: "com.fastshell.terminal.telnet"))
    }

    private func telnetReady() {
        guard phase == .connecting else { return }
        connectDeadline?.cancel()
        connectDeadline = nil
        phase = .ready
        enqueue(telnet.beginNegotiation())
        onReady()
        receiveTelnet()
    }

    private func telnetFailed() {
        finish(phase == .connecting ? .telnetConnect : .telnetIO)
    }

    private func receiveTelnet() {
        guard phase == .ready, let tcp else { return }
        tcp.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, end, error in
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, phase == .ready else { return }
                if let data, !data.isEmpty {
                    let (display, response) = telnet.receive(data)
                    enqueue(response)
                    if phase == .ready, !display.isEmpty { onData(display) }
                }
                if failed { finish(.telnetIO) }
                else if end { finish() }
                else { receiveTelnet() }
            }
        }
    }

    private func handleSerial(_ event: SerialTerminalIO.Event) {
        switch event {
        case .ready:
            guard phase == .connecting else { return }
            phase = .ready
            onReady()
            serial?.resumeReading()
        case let .data(bytes):
            guard phase == .ready else { return }
            onData(bytes)
            serial?.resumeReading()
        case .written:
            guard phase == .ready else { return }
            didWrite()
        case .end: finish()
        case let .failed(failure): finish(failure)
        }
    }

    private func handleDockerExec(_ event: LocalDockerExecTerminalIO.Event) {
        switch event {
        case let .ready(initialBytes):
            guard phase == .connecting else { return }
            phase = .ready
            onReady()
            if !initialBytes.isEmpty { onData(initialBytes) }
            dockerExec?.resumeReading()
        case let .data(bytes):
            guard phase == .ready else { return }
            onData(bytes)
            dockerExec?.resumeReading()
        case .written:
            guard phase == .ready else { return }
            didWrite()
        case .end:
            finish()
        case let .failed(failure):
            finish(failure)
        }
    }
}

/// Minimal RFC 854/1073/1091 client. Never negotiates local echo, environment or authentication.
struct NativeTelnetCodec {
    private enum Command {
        static let se: UInt8 = 240, sb: UInt8 = 250, will: UInt8 = 251, wont: UInt8 = 252
        static let `do`: UInt8 = 253, dont: UInt8 = 254, iac: UInt8 = 255
    }
    private enum Option {
        static let echo: UInt8 = 1, suppressGoAhead: UInt8 = 3, terminalType: UInt8 = 24, windowSize: UInt8 = 31
    }
    // Options are only proposed once, at startup; there is no local toggle while a reply is pending.
    private enum Negotiation { case offered, enabled }
    private enum Frame { case data, iac, option(UInt8), suboption, subdata, subIAC }
    private var local: [UInt8: Negotiation] = [:]
    private var remote: [UInt8: Negotiation] = [:]
    private var frame: Frame = .data
    private var afterCR = false
    private var suboption: UInt8?
    private var subdata: [UInt8] = []
    private var subDiscarded = false
    private var size: TerminalSize

    init(size: TerminalSize) { self.size = size }

    mutating func beginNegotiation() -> Data {
        let offers = [Option.terminalType, Option.windowSize, Option.suppressGoAhead]
        let requests = [Option.echo, Option.suppressGoAhead]
        var response = Data()
        for option in offers {
            local[option] = .offered
            response.append(contentsOf: [Command.iac, Command.will, option])
        }
        for option in requests {
            remote[option] = .offered
            response.append(contentsOf: [Command.iac, Command.do, option])
        }
        return response
    }

    mutating func resize(_ size: TerminalSize) -> Data {
        let changed = self.size.cols != size.cols || self.size.rows != size.rows
        self.size = size
        guard changed, local[Option.windowSize] == .enabled else { return Data() }
        return windowSizeFrame()
    }

    static func encode(_ input: [UInt8]) -> Data {
        var output = Data(capacity: input.count)
        var index = 0
        while index < input.count {
            let byte = input[index]
            index += 1
            switch byte {
            case 13: // CR LF is a newline, CR NUL a standalone carriage return.
                output.append(13)
                if index < input.count, input[index] == 10 {
                    output.append(10)
                    index += 1
                } else {
                    output.append(0)
                }
            case 10: output.append(contentsOf: [13, 10])
            default: appendEscaped(byte, to: &output)
            }
        }
        return output
    }

    mutating func receive(_ input: Data) -> ([UInt8], Data) {
        var display: [UInt8] = []
        var response = Data()
        for byte in input {
            switch frame {
            case .data:
                if byte == Command.iac { frame = .iac } else { appendData(byte, to: &display) }
            case .iac:
                frame = .data
                switch byte {
                case Command.iac: appendData(byte, to: &display)
                case Command.will, Command.wont, Command.do, Command.dont: frame = .option(byte)
                case Command.sb:
                    suboption = nil
                    subdata.removeAll(keepingCapacity: true)
                    subDiscarded = false
                    frame = .suboption
                default: break // NOP, GA, and other two-byte commands are not terminal text.
                }
            case let .option(command):
                negotiate(command, option: byte, response: &response)
                frame = .data
            case .suboption:
                if byte == Command.iac {
                    subDiscarded = true
                    frame = .subIAC
                } else {
                    suboption = byte
                    subDiscarded = byte != Option.terminalType
                    frame = .subdata
                }
            case .subdata:
                if byte == Command.iac { frame = .subIAC } else { appendSubdata(byte) }
            case .subIAC:
                if byte == Command.se {
                    if !subDiscarded, suboption == Option.terminalType,
                       local[Option.terminalType] == .enabled, subdata == [1] { // SEND
                        response.append(contentsOf: [Command.iac, Command.sb, Option.terminalType, 0]) // IS
                        response.append(contentsOf: "xterm-256color".utf8)
                        response.append(contentsOf: [Command.iac, Command.se])
                    }
                    frame = .data
                } else {
                    if byte == Command.iac { appendSubdata(byte) } else { subDiscarded = true }
                    frame = .subdata
                }
            }
        }
        return (display, response)
    }

    private mutating func appendData(_ byte: UInt8, to display: inout [UInt8]) {
        if afterCR, byte == 0 {
            afterCR = false
            return
        }
        // Keep CR LF for the terminal; consume only NVT's padding NUL, across receive boundaries.
        display.append(byte)
        afterCR = byte == 13
    }

    private mutating func appendSubdata(_ byte: UInt8) {
        guard !subDiscarded else { return }
        // The only supported inbound subnegotiation carries exactly one byte (TTYPE SEND).
        if subdata.isEmpty { subdata.append(byte) } else { subDiscarded = true }
    }

    private mutating func negotiate(_ command: UInt8, option: UInt8, response: inout Data) {
        switch command {
        case Command.do:
            guard [Option.terminalType, Option.windowSize, Option.suppressGoAhead].contains(option) else {
                response.append(contentsOf: [Command.iac, Command.wont, option])
                return
            }
            guard local[option] != .enabled else { return }
            if local[option] == nil { response.append(contentsOf: [Command.iac, Command.will, option]) }
            local[option] = .enabled
            if option == Option.windowSize { response.append(windowSizeFrame()) }
        case Command.dont:
            if local.removeValue(forKey: option) == .enabled {
                response.append(contentsOf: [Command.iac, Command.wont, option])
            }
        case Command.will:
            guard option == Option.echo || option == Option.suppressGoAhead else {
                response.append(contentsOf: [Command.iac, Command.dont, option])
                return
            }
            guard remote[option] != .enabled else { return }
            if remote[option] == nil { response.append(contentsOf: [Command.iac, Command.do, option]) }
            remote[option] = .enabled
        case Command.wont:
            if remote.removeValue(forKey: option) == .enabled {
                response.append(contentsOf: [Command.iac, Command.dont, option])
            }
        default: break
        }
    }

    private func windowSizeFrame() -> Data {
        var response = Data([Command.iac, Command.sb, Option.windowSize])
        for byte in [UInt8(size.cols >> 8), UInt8(truncatingIfNeeded: size.cols),
                     UInt8(size.rows >> 8), UInt8(truncatingIfNeeded: size.rows)] {
            Self.appendEscaped(byte, to: &response)
        }
        response.append(contentsOf: [Command.iac, Command.se])
        return response
    }

    private static func appendEscaped(_ byte: UInt8, to data: inout Data) {
        data.append(byte)
        if byte == Command.iac { data.append(byte) }
    }
}

private func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
}

/// All descriptor and dispatch-source mutations are confined to queue.
private final class SerialTerminalIO: @unchecked Sendable {
    enum Event: Sendable {
        case ready, data([UInt8]), written, end, failed(NativeTerminalConnection.Failure)
    }

    private let queue = DispatchQueue(label: "com.fastshell.terminal.serial", qos: .userInitiated)
    private let emit: @Sendable (Event) -> Void
    private var file: SerialTerminalFile?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var reading = false
    private var waitingToWrite = false
    private var stopped = false
    private var pending = Data()
    private var written = 0

    init(emit: @escaping @Sendable (Event) -> Void) { self.emit = emit }

    func start(path: String, baudRate: UInt32, settings: SerialSettings) {
        queue.async { [self] in
            guard !stopped else { return }
            let file: SerialTerminalFile
            do throws(NativeTerminalConnection.Failure) {
                file = try SerialTerminalFile.open(path: path, baudRate: baudRate, settings: settings)
            } catch {
                stop(.failed(error))
                return
            }
            self.file = file
            let reader = DispatchSource.makeReadSource(fileDescriptor: file.fd, queue: queue)
            let writer = DispatchSource.makeWriteSource(fileDescriptor: file.fd, queue: queue)
            reader.setEventHandler { [weak self] in self?.readNow() }
            writer.setEventHandler { [weak self] in self?.writeNow() }
            // The fd must not be restored/closed until neither source can see it.
            reader.setCancelHandler { file.releaseSource() }
            writer.setCancelHandler { file.releaseSource() }
            self.reader = reader
            self.writer = writer
            reader.activate()
            writer.activate()
            reader.suspend() // Read only after the UI has handled onReady.
            writer.suspend()
            emit(.ready)
        }
    }

    func resumeReading() {
        queue.async { [self] in
            guard let reader, !reading else { return }
            reading = true
            reader.resume()
        }
    }

    func send(_ data: Data) {
        queue.async { [self] in
            guard !stopped else { return }
            pending = data
            written = 0
            writeNow()
        }
    }

    func close() { queue.async { [self] in stop() } }

    private func stop(_ event: Event? = nil) {
        guard !stopped else { return }
        stopped = true
        reader?.cancel()
        writer?.cancel()
        if !reading { reader?.resume() }
        if !waitingToWrite { writer?.resume() }
        reader = nil
        writer = nil
        file = nil
        pending = Data()
        if let event { emit(event) }
    }

    private func readNow() {
        guard let file, let reader, reading else { return }
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        let count = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int in
            var result: Int
            repeat { result = Darwin.read(file.fd, buffer.baseAddress!, buffer.count) } while result < 0 && errno == EINTR
            return result
        }
        if count > 0 {
            reading = false
            reader.suspend() // Allow one undelivered chunk so a fast device cannot flood the main actor.
            bytes.removeLast(bytes.count - count)
            emit(.data(bytes))
        } else if count == 0 {
            stop(.end)
        } else if errno != EAGAIN && errno != EWOULDBLOCK {
            stop(.failed(.serialIO))
        }
    }

    private func writeNow() {
        guard let file, let writer, !pending.isEmpty else { return }
        while written < pending.count {
            let result = pending.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                Darwin.write(file.fd, buffer.baseAddress!.advanced(by: written), buffer.count - written)
            }
            if result > 0 {
                written += result
            } else if result < 0 && errno == EINTR {
                continue
            } else if result == 0 || errno == EAGAIN || errno == EWOULDBLOCK {
                if !waitingToWrite {
                    waitingToWrite = true
                    writer.resume()
                }
                return
            } else {
                stop(.failed(.serialIO))
                return
            }
        }
        pending = Data()
        if waitingToWrite {
            waitingToWrite = false
            writer.suspend()
        }
        emit(.written)
    }
}

/// Shared by the two cancellation handlers, both of which run on the serial queue.
private final class SerialTerminalFile: @unchecked Sendable {
    let fd: Int32
    private var original: termios
    private var remainingSources = 2

    private init(fd: Int32, original: termios) {
        self.fd = fd
        self.original = original
    }

    static func open(path: String, baudRate: UInt32, settings: SerialSettings) throws(NativeTerminalConnection.Failure) -> SerialTerminalFile {
        guard SerialSettings.validDevicePath(path) else { throw .invalidSerialDevice }
        var before = stat()
        guard lstat(path, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFCHR) else {
            throw .invalidSerialDevice
        }
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw .serialOpen }
        var opened = false
        var exclusive = false
        defer {
            if !opened {
                if exclusive { _ = ioctl(fd, TIOCNXCL) }
                _ = Darwin.close(fd)
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_mode & mode_t(S_IFMT) == mode_t(S_IFCHR),
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              ioctl(fd, TIOCEXCL) == 0 else { throw .serialOpen }
        exclusive = true
        let original = try configure(fd, baudRate: baudRate, settings: settings)
        opened = true
        return SerialTerminalFile(fd: fd, original: original)
    }

    static func configure(_ fd: Int32, baudRate: UInt32, settings: SerialSettings) throws(NativeTerminalConnection.Failure) -> termios {
        var original = termios()
        guard baudRate > 0, tcgetattr(fd, &original) == 0 else { throw .serialConfigure }
        var raw = original
        settings.apply(to: &raw)
        guard cfsetspeed(&raw, speed_t(baudRate)) == 0 else { throw .serialConfigure }
        guard tcsetattr(fd, TCSANOW, &raw) == 0 else {
            _ = tcsetattr(fd, TCSANOW, &original)
            throw .serialConfigure
        }
        return original
    }

    func releaseSource() {
        remainingSources -= 1
        guard remainingSources == 0 else { return }
        _ = tcsetattr(fd, TCSANOW, &original)
        _ = ioctl(fd, TIOCNXCL)
        _ = Darwin.close(fd)
    }
}

/// Interactive container PTY (`docker exec -it`) attached directly over a local Unix Domain Socket
/// via Docker Engine's `/containers/{id}/exec` + `/exec/{id}/start` `Connection: Upgrade` protocol.
private final class LocalDockerExecTerminalIO: @unchecked Sendable {
    enum Event: Sendable {
        case ready([UInt8])
        case data([UInt8])
        case written
        case end
        case failed(NativeTerminalConnection.Failure)
    }

    private final class SocketHandle: @unchecked Sendable {
        let fd: Int32
        private var remainingSources = 2
        init(fd: Int32) { self.fd = fd }
        func releaseSource() {
            remainingSources -= 1
            if remainingSources == 0 {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                _ = Darwin.close(fd)
            }
        }
    }

    private let queue = DispatchQueue(label: "com.fastshell.terminal.docker-exec", qos: .userInitiated)
    private let emit: @Sendable (Event) -> Void
    private var socketPath: String = ""
    private var execID: String = ""
    private var handle: SocketHandle?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var reading = false
    private var waitingToWrite = false
    private var stopped = false
    private var pending = Data()
    private var written = 0

    init(emit: @escaping @Sendable (Event) -> Void) {
        self.emit = emit
    }

    func start(socketPath: String, containerID: String, initialSize: TerminalSize) {
        queue.async { [self] in
            guard !stopped, DockerContainer.validID(containerID) else {
                stop(.failed(.dockerExecConnect))
                return
            }
            self.socketPath = socketPath

            // 1. Create interactive TTY exec instance on local Docker Engine
            let createSpec: [String: Any] = [
                "AttachStdin": true,
                "AttachStdout": true,
                "AttachStderr": true,
                "Tty": true,
                "Env": ["TERM=xterm-256color", "LANG=en_US.UTF-8"],
                "Cmd": ["/bin/sh", "-c", "if [ -x /bin/bash ]; then exec /bin/bash -i; else exec /bin/sh -i; fi"]
            ]
            guard let createBody = try? JSONSerialization.data(withJSONObject: createSpec),
                  let createResp = try? LocalDockerUnixClient.performHTTPSync(
                      socketPath: socketPath,
                      method: "POST",
                      path: "/containers/\(containerID)/exec",
                      body: createBody,
                      contentType: "application/json",
                      timeoutSecs: 10
                  ),
                  (200..<300).contains(createResp.statusCode),
                  let createJSON = (try? JSONSerialization.jsonObject(with: createResp.body)) as? [String: Any],
                  let id = createJSON["Id"] as? String, !id.isEmpty else {
                stop(.failed(.dockerExecConnect))
                return
            }
            self.execID = id

            // 2. Open dedicated Unix socket and upgrade to raw full-duplex PTY stream
            guard let streamFD = try? LocalDockerUnixClient.connectUnixSocket(path: socketPath) else {
                stop(.failed(.dockerExecConnect))
                return
            }
            let startBody = Data(#"{"Detach":false,"Tty":true}"#.utf8)
            let upgradeReq = "POST /exec/\(id)/start HTTP/1.1\r\n"
                + "Host: localhost\r\n"
                + "Connection: Upgrade\r\n"
                + "Upgrade: tcp\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(startBody.count)\r\n\r\n"
            var reqWire = Data(upgradeReq.utf8)
            reqWire.append(startBody)

            do {
                try LocalDockerUnixClient.writeAllSync(fd: streamFD, data: reqWire)
            } catch {
                Darwin.close(streamFD)
                stop(.failed(.dockerExecConnect))
                return
            }

            var headerBuf = Data()
            let sep = Data([13, 10, 13, 10])
            var readBuf = [UInt8](repeating: 0, count: 4096)
            while headerBuf.range(of: sep) == nil {
                let n = Darwin.read(streamFD, &readBuf, readBuf.count)
                if n > 0 {
                    headerBuf.append(readBuf, count: n)
                    if headerBuf.count > 65_536 {
                        Darwin.close(streamFD)
                        stop(.failed(.dockerExecConnect))
                        return
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    Darwin.close(streamFD)
                    stop(.failed(.dockerExecConnect))
                    return
                }
            }
            let endRange = headerBuf.range(of: sep)!
            let statusLine = (String(data: headerBuf[..<endRange.lowerBound], encoding: .isoLatin1) ?? "")
                .components(separatedBy: "\r\n").first ?? ""
            guard statusLine.contains(" 101 ") || statusLine.contains(" 200 ") else {
                Darwin.close(streamFD)
                stop(.failed(.dockerExecConnect))
                return
            }
            let initialOutput = Array(headerBuf[endRange.upperBound...])

            // 3. Switch fd to nonblocking and bind DispatchSourceRead & DispatchSourceWrite
            let flags = Darwin.fcntl(streamFD, F_GETFL)
            _ = Darwin.fcntl(streamFD, F_SETFL, flags | O_NONBLOCK)

            let sockHandle = SocketHandle(fd: streamFD)
            self.handle = sockHandle
            let reader = DispatchSource.makeReadSource(fileDescriptor: streamFD, queue: queue)
            let writer = DispatchSource.makeWriteSource(fileDescriptor: streamFD, queue: queue)
            reader.setEventHandler { [weak self] in self?.readNow() }
            writer.setEventHandler { [weak self] in self?.writeNow() }
            reader.setCancelHandler { sockHandle.releaseSource() }
            writer.setCancelHandler { sockHandle.releaseSource() }
            self.reader = reader
            self.writer = writer
            reader.activate()
            writer.activate()
            reader.suspend()
            writer.suspend()

            sendResizeSync(size: initialSize)
            emit(.ready(initialOutput))
        }
    }

    func resumeReading() {
        queue.async { [self] in
            guard let reader, !reading else { return }
            reading = true
            reader.resume()
        }
    }

    func send(_ data: Data) {
        queue.async { [self] in
            guard !stopped else { return }
            pending = data
            written = 0
            writeNow()
        }
    }

    func resize(_ size: TerminalSize) {
        let sp = socketPath
        let eid = execID
        guard !sp.isEmpty, !eid.isEmpty, size.rows > 0, size.cols > 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? LocalDockerUnixClient.performHTTPSync(
                socketPath: sp,
                method: "POST",
                path: "/exec/\(eid)/resize?h=\(size.rows)&w=\(size.cols)",
                body: Data(),
                timeoutSecs: 3
            )
        }
    }

    private func sendResizeSync(size: TerminalSize) {
        guard !socketPath.isEmpty, !execID.isEmpty, size.rows > 0, size.cols > 0 else { return }
        _ = try? LocalDockerUnixClient.performHTTPSync(
            socketPath: socketPath,
            method: "POST",
            path: "/exec/\(execID)/resize?h=\(size.rows)&w=\(size.cols)",
            body: Data(),
            timeoutSecs: 3
        )
    }

    func close() {
        queue.async { [self] in stop() }
    }

    private func stop(_ event: Event? = nil) {
        guard !stopped else { return }
        stopped = true
        reader?.cancel()
        writer?.cancel()
        if !reading { reader?.resume() }
        if !waitingToWrite { writer?.resume() }
        reader = nil
        writer = nil
        handle = nil
        pending = Data()
        if let event { emit(event) }
    }

    private func readNow() {
        guard let handle, let reader, reading else { return }
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        let count = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int in
            var result: Int
            repeat { result = Darwin.read(handle.fd, buffer.baseAddress!, buffer.count) } while result < 0 && errno == EINTR
            return result
        }
        if count > 0 {
            reading = false
            reader.suspend()
            bytes.removeLast(bytes.count - count)
            emit(.data(bytes))
        } else if count == 0 {
            stop(.end)
        } else if errno != EAGAIN && errno != EWOULDBLOCK {
            stop(.failed(.dockerExecIO))
        }
    }

    private func writeNow() {
        guard let handle, let writer, !pending.isEmpty else { return }
        while written < pending.count {
            let result = pending.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                Darwin.write(handle.fd, buffer.baseAddress!.advanced(by: written), buffer.count - written)
            }
            if result > 0 {
                written += result
            } else if result < 0 && errno == EINTR {
                continue
            } else if result == 0 || errno == EAGAIN || errno == EWOULDBLOCK {
                if !waitingToWrite {
                    waitingToWrite = true
                    writer.resume()
                }
                return
            } else {
                stop(.failed(.dockerExecIO))
                return
            }
        }
        pending = Data()
        if waitingToWrite {
            waitingToWrite = false
            writer.suspend()
        }
        emit(.written)
    }
}
