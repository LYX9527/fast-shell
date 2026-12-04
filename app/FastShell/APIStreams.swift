import Foundation
import SwiftUI

private enum APIStreamKind: CaseIterable, Sendable {
    case webSocket, sse

    var title: LocalizedStringResource { self == .webSocket ? "WebSocket" : "SSE" }
    var placeholder: String { self == .webSocket ? "wss://host/path" : "https://host/events" }

    func allows(_ scheme: String) -> Bool {
        self == .webSocket ? scheme == "ws" || scheme == "wss" : scheme == "http" || scheme == "https"
    }
}

private enum APIStreamLimit {
    static let urlBytes = 8 * 1024
    static let messageBytes = 64 * 1024
    static let metadataBytes = 4 * 1024
    static let historyBytes = 512 * 1024
    static let historyCount = 200
}

private enum APIStreamFailure: Error {
    case invalidURL, wrongScheme(APIStreamKind), userInfo, redirect, httpStatus(Int)
    case unexpectedResponse, wrongContentType, messageLimit, eventLimit, unsupportedMessage

    var message: LocalizedStringResource {
        switch self {
        case .invalidURL: "请输入含主机名的完整地址，不要包含片段（#）。"
        case let .wrongScheme(kind): kind == .webSocket ? "WebSocket 地址须以 ws:// 或 wss:// 开头。"
                                                        : "SSE 地址须以 http:// 或 https:// 开头。"
        case .userInfo: "地址不能包含用户名或密码。"
        case .redirect: "不跟随重定向。请输入最终地址。"
        case let .httpStatus(code): "服务器返回 HTTP \(code)。请检查流地址。"
        case .unexpectedResponse: "服务器未返回有效的 HTTP 响应。"
        case .wrongContentType: "服务器未返回 text/event-stream。请检查 SSE 地址。"
        case .messageLimit: "WebSocket 消息超过 64 KiB，连接已结束。"
        case .eventLimit: "SSE 行、事件数据或元数据超过大小限制，连接已结束。"
        case .unsupportedMessage: "收到不支持的 WebSocket 消息类型。"
        }
    }

    static func safeMessage(for error: any Error) -> LocalizedStringResource {
        if let failure = error as? Self { return failure.message }
        // Foundation descriptions and userInfo may include the full URL, headers or peer-supplied text.
        switch (error as? URLError)?.code {
        case .timedOut: return "连接超时。请检查服务器是否仍在发送数据。"
        case .cannotFindHost, .dnsLookupFailed: return "找不到主机。请检查地址和 DNS。"
        case .cannotConnectToHost: return "无法连接到主机。请检查地址、端口和服务状态。"
        case .notConnectedToInternet, .networkConnectionLost: return "网络连接不可用或已中断。"
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return "TLS 验证或握手失败。请检查服务器证书和 TLS 配置。"
        case .appTransportSecurityRequiresSecureConnection:
            return "系统安全策略阻止了明文连接。请使用 WSS 或 HTTPS。"
        case .httpTooManyRedirects: return Self.redirect.message
        default: return "流连接失败。请检查地址、协议和服务状态。"
        }
    }
}

private enum APIStreamEndpoint {
    static func parse(_ raw: String, as kind: APIStreamKind) throws -> URL {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unsafeCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard raw.utf8.count <= APIStreamLimit.urlBytes,
              input.rangeOfCharacter(from: unsafeCharacters) == nil,
              var parts = URLComponents(string: input, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased() else { throw APIStreamFailure.invalidURL }
        guard kind.allows(scheme) else { throw APIStreamFailure.wrongScheme(kind) }
        guard parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else {
            throw APIStreamFailure.userInfo
        }
        guard let host = parts.host, !host.isEmpty,
              host.rangeOfCharacter(from: unsafeCharacters.union(CharacterSet(charactersIn: "@/?#\\"))) == nil,
              parts.fragment == nil else { throw APIStreamFailure.invalidURL }
        if parts.rangeOfPort != nil, !(1...65_535).contains(parts.port ?? 0) { throw APIStreamFailure.invalidURL }
        parts.scheme = scheme
        guard let url = parts.url else { throw APIStreamFailure.invalidURL }
        return url
    }
}

private final class APIStreamDelegate: NSObject, URLSessionWebSocketDelegate {
    private let webSocketOpened: @Sendable () -> Void

    init(webSocketOpened: @escaping @Sendable () -> Void) {
        self.webSocketOpened = webSocketOpened
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        webSocketOpened()
    }
}

private struct APIStreamEvent {
    let name: String
    let id: String
    let data: String
}

/// Splits lines before UTF-8 decoding so chunk boundaries cannot split a field or scalar.
private struct APIStreamEventParser {
    private var line: [UInt8] = []
    private var data: [UInt8] = []
    private var eventName = ""
    private var lastEventID = ""
    private var firstLine = true
    private var skipLF = false

    mutating func consume(_ byte: UInt8) throws -> APIStreamEvent? {
        if skipLF {
            skipLF = false
            if byte == 0x0a { return nil }
        }
        if byte == 0x0a || byte == 0x0d {
            skipLF = byte == 0x0d
            return try finishLine()
        }
        guard line.count < APIStreamLimit.messageBytes else { throw APIStreamFailure.eventLimit }
        line.append(byte)
        return nil
    }

    private mutating func finishLine() throws -> APIStreamEvent? {
        var fieldLine = line[...]
        line = []
        if firstLine {
            firstLine = false
            if fieldLine.starts(with: [0xef, 0xbb, 0xbf]) { fieldLine = fieldLine.dropFirst(3) }
        }
        if fieldLine.isEmpty {
            defer { eventName = ""; data.removeAll(keepingCapacity: true) }
            guard !data.isEmpty else { return nil }
            return APIStreamEvent(name: eventName.isEmpty ? "message" : eventName, id: lastEventID,
                                  data: String(decoding: data.dropLast(), as: UTF8.self))
        }
        let colon = fieldLine.firstIndex(of: 0x3a) ?? fieldLine.endIndex
        if colon == fieldLine.startIndex { return nil } // SSE comment / heartbeat.
        let field = fieldLine[..<colon]
        var value = fieldLine[colon...].dropFirst()
        if value.first == 0x20 { value = value.dropFirst() }
        if field.elementsEqual("data".utf8) {
            guard data.count + value.count + 1 <= APIStreamLimit.messageBytes else { throw APIStreamFailure.eventLimit }
            data.append(contentsOf: value)
            data.append(0x0a)
        } else if field.elementsEqual("event".utf8) {
            guard value.count <= APIStreamLimit.metadataBytes else { throw APIStreamFailure.eventLimit }
            eventName = String(decoding: value, as: UTF8.self)
        } else if field.elementsEqual("id".utf8), !value.contains(0) {
            guard value.count <= APIStreamLimit.metadataBytes else { throw APIStreamFailure.eventLimit }
            lastEventID = String(decoding: value, as: UTF8.self)
        }
        // No retry/reconnection, and no dispatch at EOF without a blank line.
        return nil
    }
}

private struct APIStreamEntry: Identifiable {
    enum Kind { case received, sent, event }

    let id = UUID()
    let time = Date()
    let kind: Kind
    let text: String
    var eventName = ""
    var eventID = ""
    var binaryByteCount: Int?

    var byteCount: Int { text.utf8.count + eventName.utf8.count + eventID.utf8.count + (binaryByteCount == nil ? 0 : MemoryLayout<Int>.size) }
    func title(locale: Locale) -> String {
        switch kind {
        case .received: WorkbenchLocalization.string("接收", locale: locale)
        case .sent: WorkbenchLocalization.string("已发送", locale: locale)
        case .event: eventName
        }
    }
}

@MainActor @Observable
private final class APIStreamsModel {
    enum Phase: Equatable {
        case idle, connecting, connected, ended, failed(LocalizedStringResource)

        var active: Bool { self == .connecting || self == .connected }
        var title: LocalizedStringResource {
            switch self {
            case .idle: "未连接"
            case .connecting: "连接中"
            case .connected: "已连接"
            case .ended: "流已结束"
            case .failed: "连接失败"
            }
        }
    }

    private(set) var kind: APIStreamKind = .webSocket
    private(set) var address = ""
    private(set) var draft = ""
    private(set) var phase = Phase.idle
    private(set) var inputError: LocalizedStringResource?
    private(set) var entries: [APIStreamEntry] = []
    private(set) var sending = false
    @ObservationIgnored private var inactiveAddress = ""
    @ObservationIgnored private var historyBytes = 0
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var writer: Task<Void, Never>?

    deinit {
        reader?.cancel()
        writer?.cancel()
        session?.invalidateAndCancel()
    }

    var canSend: Bool { kind == .webSocket && phase == .connected && !sending && !draft.isEmpty }

    func select(_ kind: APIStreamKind) {
        guard !phase.active, self.kind != kind else { return }
        self.kind = kind
        (address, inactiveAddress) = (inactiveAddress, address)
        phase = .idle
        inputError = nil
        draft = ""
        clearHistory()
    }

    func setAddress(_ value: String) {
        guard !phase.active else { return }
        guard value.utf8.count <= APIStreamLimit.urlBytes else {
            inputError = "地址不能超过 8 KiB；未接受这次输入。"
            return
        }
        address = value
        phase = .idle
        inputError = nil
    }

    func setDraft(_ value: String) {
        guard !sending else { return }
        guard value.utf8.count <= APIStreamLimit.messageBytes else {
            inputError = "文本消息不能超过 64 KiB；未接受这次输入。"
            return
        }
        draft = value
        inputError = nil
    }

    func connect() {
        guard !phase.active else { return }
        inputError = nil
        let url: URL
        do { url = try APIStreamEndpoint.parse(address, as: kind) } catch {
            inputError = APIStreamFailure.safeMessage(for: error)
            return
        }
        clearHistory()
        phase = .connecting
        let id = UUID()
        attemptID = id
        let delegate = APIStreamDelegate { [weak self] in
            Task { @MainActor [weak self] in self?.opened(id) }
        }
        let session = URLSession(configuration: APIStreamDelegate.configuration(), delegate: delegate, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        switch kind {
        case .webSocket:
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = APIStreamLimit.messageBytes
            self.socket = socket
            socket.resume()
            reader = Task.detached { [weak self] in
                do {
                    while !Task.isCancelled {
                        let entry: APIStreamEntry
                        switch try await socket.receive() {
                        case let .string(text):
                            guard text.utf8.count <= APIStreamLimit.messageBytes else { throw APIStreamFailure.messageLimit }
                            entry = APIStreamEntry(kind: .received, text: text)
                        case let .data(bytes):
                            guard bytes.count <= APIStreamLimit.messageBytes else { throw APIStreamFailure.messageLimit }
                            entry = APIStreamEntry(kind: .received, text: "", binaryByteCount: bytes.count)
                        @unknown default:
                            throw APIStreamFailure.unsupportedMessage
                        }
                        await self?.received(entry, id: id)
                    }
                } catch {
                    let result: Phase
                    if let response = socket.response as? HTTPURLResponse, (300...399).contains(response.statusCode) {
                        result = .failed(APIStreamFailure.redirect.message)
                    } else if socket.closeCode == .normalClosure || socket.closeCode == .goingAway {
                        result = .ended
                    } else if socket.closeCode == .messageTooBig || (error as? URLError)?.code == .dataLengthExceedsMaximum {
                        result = .failed(APIStreamFailure.messageLimit.message)
                    } else {
                        result = .failed(APIStreamFailure.safeMessage(for: error))
                    }
                    await self?.finish(id, as: result)
                }
            }
        case .sse:
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            reader = Task.detached { [weak self, request] in
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw APIStreamFailure.unexpectedResponse }
                    guard !(300...399).contains(http.statusCode) else { throw APIStreamFailure.redirect }
                    guard http.statusCode == 200 else { throw APIStreamFailure.httpStatus(http.statusCode) }
                    guard http.mimeType?.lowercased() == "text/event-stream" else { throw APIStreamFailure.wrongContentType }
                    await self?.opened(id)
                    var parser = APIStreamEventParser()
                    var untilCancellationCheck = 4096
                    for try await byte in bytes {
                        untilCancellationCheck -= 1
                        if untilCancellationCheck == 0 {
                            try Task.checkCancellation()
                            untilCancellationCheck = 4096
                        }
                        guard let event = try parser.consume(byte) else { continue }
                        // Await delivery before reading again; there is no queue of pending UI events.
                        await self?.received(APIStreamEntry(kind: .event, text: event.data,
                                                           eventName: event.name, eventID: event.id), id: id)
                    }
                    await self?.finish(id, as: .ended)
                } catch {
                    await self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: error)))
                }
            }
        }
    }

    func send() {
        guard canSend, let socket, let id = attemptID else { return }
        let text = draft
        sending = true
        inputError = nil
        writer = Task { [weak self] in
            do {
                try await socket.send(.string(text))
                guard let self, self.attemptID == id else { return }
                self.append(APIStreamEntry(kind: .sent, text: text))
                self.draft = ""
                self.sending = false
                self.writer = nil
            } catch {
                self?.finish(id, as: .failed(APIStreamFailure.safeMessage(for: error)))
            }
        }
    }

    func disconnect() {
        guard let id = attemptID else { return }
        socket?.cancel(with: .goingAway, reason: nil)
        finish(id, as: .idle)
    }

    func clearHistory() {
        entries.removeAll()
        historyBytes = 0
    }

    private func opened(_ id: UUID) {
        guard attemptID == id, phase == .connecting else { return }
        phase = .connected
    }

    private func received(_ entry: APIStreamEntry, id: UUID) {
        guard attemptID == id else { return }
        opened(id) // A received message can arrive before the delegate's main-actor hop.
        append(entry)
    }

    private func append(_ entry: APIStreamEntry) {
        entries.append(entry)
        historyBytes += entry.byteCount
        while entries.count > APIStreamLimit.historyCount || historyBytes > APIStreamLimit.historyBytes {
            historyBytes -= entries.removeFirst().byteCount
        }
    }

    private func finish(_ id: UUID, as phase: Phase) {
        guard attemptID == id else { return }
        attemptID = nil
        reader?.cancel()
        writer?.cancel()
        session?.invalidateAndCancel()
        reader = nil
        writer = nil
        socket = nil
        session = nil
        sending = false
        inputError = nil
        self.phase = phase
    }
}

/// Mount inside the API workbench. Only an explicit connection action opens a network request.
struct APIStreamsPage: View {
    @APIViewLocalization private var localized
    @State private var model = APIStreamsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                // Explicit setters avoid a Swift 6.3 IR generation crash for actor-isolated method references.
                WorkbenchDropdown(localized("流协议"), selection: Binding(get: { model.kind }, set: { model.select($0) }),
                                  choices: APIStreamKind.allCases.map { ($0, localized($0.title)) })
                    .frame(width: 112).disabled(model.phase.active)
                WorkbenchField(label: localized("流地址"), text: Binding(get: { model.address }, set: { model.setAddress($0) }),
                               placeholder: model.kind.placeholder, icon: "link", onSubmit: model.connect)
                    .disabled(model.phase.active)
                WorkbenchAction("连接", primary: true, action: model.connect)
                    .disabled(model.phase.active || model.address.isEmpty)
                WorkbenchAction("断开", action: model.disconnect).disabled(!model.phase.active)
            }
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(model.phase.title).fontWeight(.semibold).foregroundStyle(statusColor)
                    .accessibilityLabel("连接状态：\(localized(model.phase.title))")
                Spacer(minLength: 4)
                Text("记录仅保留在内存，不自动重连").foregroundStyle(PanelPalette.muted)
            }.font(.system(size: 11))
            if let error = model.inputError {
                errorLabel(error)
            } else if case let .failed(error) = model.phase {
                errorLabel(error)
            }
            if model.kind == .webSocket {
                HStack(spacing: 7) {
                    WorkbenchField(label: localized("WebSocket 文本消息"), text: Binding(get: { model.draft }, set: { model.setDraft($0) }),
                                   placeholder: localized("输入文本消息"), onSubmit: model.send)
                        .disabled(model.phase != .connected || model.sending)
                    WorkbenchAction(model.sending ? "发送中…" : "发送", action: model.send).disabled(!model.canSend)
                }
            }
            transcript
        }
        .padding(12).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .onDisappear { model.disconnect() }
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle, .ended: PanelPalette.muted
        case .connecting: PanelPalette.warning
        case .connected: PanelPalette.good
        case .failed: PanelPalette.error
        }
    }

    private func errorLabel(_ error: LocalizedStringResource) -> some View {
        Text(error).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var transcript: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(model.kind == .webSocket ? "消息记录" : "事件记录")
                    .font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("\(model.entries.count) 条").foregroundStyle(PanelPalette.muted).font(.system(size: 11))
                Spacer(minLength: 4)
                WorkbenchAction("清空记录", compact: true, action: model.clearHistory).disabled(model.entries.isEmpty)
            }.padding(8)
            Divider().overlay(PanelPalette.track).accessibilityHidden(true)
            if model.entries.isEmpty {
                Text(model.phase == .connected ? "等待消息或事件…" : "连接后，消息或事件将显示在这里。")
                    .font(.system(size: 12)).foregroundStyle(PanelPalette.muted)
                    .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.entries.reversed()) { entry in APIStreamEntryRow(entry: entry) }
                    }
                }.accessibilityLabel("流记录，最新在前")
            }
        }
        .frame(minHeight: 100, maxHeight: .infinity)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
    }
}

private struct APIStreamEntryRow: View {
    @APIViewLocalization private var localized
    let entry: APIStreamEntry
    @State private var expanded = false

    private var expandable: Bool {
        entry.text.utf8.count > 240 || entry.text.utf8.lazy.filter { $0 == 0x0a || $0 == 0x0d }.prefix(3).count == 3
    }

    private var text: String {
        if let count = entry.binaryByteCount { return localized("二进制消息（\(count) 字节）") }
        if entry.text.isEmpty { return localized("（空文本）") }
        if !expanded, entry.text.utf8.count > 240 {
            return String(decoding: entry.text.utf8.prefix(240), as: UTF8.self) + "…"
        }
        return entry.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Text(entry.time, format: .dateTime.hour().minute().second()).foregroundStyle(PanelPalette.muted)
                Text(verbatim: entry.title(locale: localized.locale)).fontWeight(.semibold)
                    .foregroundStyle(entry.kind == .sent ? PanelPalette.accent : PanelPalette.good).lineLimit(1)
                if !entry.eventID.isEmpty {
                    Text("ID: \(entry.eventID)").foregroundStyle(PanelPalette.muted).lineLimit(1)
                }
                Spacer(minLength: 4)
                if expandable {
                    WorkbenchAction(expanded ? "收起" : "展开", compact: true) { expanded.toggle() }
                        .accessibilityLabel(expanded ? "收起正文" : "展开正文")
                }
            }.font(.system(size: 11))
            Text(verbatim: text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .lineLimit(expandable && !expanded ? 3 : nil).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .overlay(alignment: .bottom) { Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true) }
    }
}
