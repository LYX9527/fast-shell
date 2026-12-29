import AppKit
import Foundation
import Security
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

final class APIStreamDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let webSocketOpened: @Sendable () -> Void
    private let insecureSkipTLSVerify: Bool
    private let customCADERs: [Data]?

    init(insecureSkipTLSVerify: Bool = false, customCADERs: [Data]? = nil,
         webSocketOpened: @escaping @Sendable () -> Void) {
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.customCADERs = customCADERs
        self.webSocketOpened = webSocketOpened
    }

    static func configuration(tunnelLocalPort: UInt16? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let tunnelLocalPort, tunnelLocalPort > 0 {
            HTTPTunnelSessionBuilder.configure(config)
        }
        return config
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if insecureSkipTLSVerify {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        if let customCADERs, !customCADERs.isEmpty {
            let certs = customCADERs.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard certs.count == customCADERs.count else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let policy = SecPolicyCreateSSL(true, challenge.protectionSpace.host as CFString)
            SecTrustSetPolicies(trust, policy)
            SecTrustSetAnchorCertificates(trust, certs as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        webSocketOpened()
    }
}

struct APIStreamEvent {
    let name: String
    let id: String
    let data: String
}

/// Splits lines before UTF-8 decoding so chunk boundaries cannot split a field or scalar.
struct APIStreamEventParser {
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
        guard line.count < APIStreamLimit.sseEventBytes else { throw APIStreamFailure.eventLimit }
        line.append(byte)
        return nil
    }

    mutating func finishEOF() throws -> APIStreamEvent? {
        if !line.isEmpty {
            if let ev = try finishLine() { return ev }
        }
        guard !data.isEmpty else { return nil }
        defer { eventName = ""; data.removeAll(keepingCapacity: false) }
        return APIStreamEvent(
            name: eventName.isEmpty ? "message" : eventName,
            id: lastEventID,
            data: String(decoding: data.dropLast(), as: UTF8.self)
        )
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
            guard data.count + value.count + 1 <= APIStreamLimit.sseEventBytes else { throw APIStreamFailure.eventLimit }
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

/// Extracts streaming LLM token deltas (`delta.content`, `delta.reasoning_content`, Anthropic `text_delta`/`thinking_delta`,
/// Gemini `parts[].text`, Ollama, and MCP JSON-RPC notifications) and tracks TTFT & event/token rates.
struct SSELLMStreamExtractor: Sendable {
    struct DeltaChunk: Equatable, Sendable {
        var content: String = ""
        var reasoning: String = ""
        var toolCall: String = ""
        var providerLabel: String?
        var isDoneMarker: Bool = false

        var hasTokenText: Bool {
            !content.isEmpty || !reasoning.isEmpty || !toolCall.isEmpty
        }
    }

    static func extract(eventName: String, rawData: String) -> DeltaChunk {
        let trimmed = rawData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return DeltaChunk() }
        if trimmed == "[DONE]" {
            return DeltaChunk(isDoneMarker: true)
        }
        if eventName == "endpoint" && !trimmed.hasPrefix("{") {
            return DeltaChunk(content: "[MCP Endpoint] \(trimmed)\n", providerLabel: "MCP SSE")
        }
        guard let jsonBytes = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: jsonBytes)) as? [String: Any] else {
            return DeltaChunk()
        }

        var chunk = DeltaChunk()

        // 1. OpenAI / DeepSeek / Moonshot / GLM / Compatible Chat & Legacy Completions
        if let choices = obj["choices"] as? [[String: Any]], !choices.isEmpty {
            chunk.providerLabel = "OpenAI / DeepSeek"
            for choice in choices {
                if let delta = choice["delta"] as? [String: Any] {
                    if let c = delta["content"] as? String, !c.isEmpty {
                        chunk.content += c
                    }
                    if let r = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !r.isEmpty {
                        chunk.reasoning += r
                    }
                    if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                        for tc in toolCalls {
                            if let fn = tc["function"] as? [String: Any] {
                                if let name = fn["name"] as? String, !name.isEmpty {
                                    chunk.toolCall += "\n[tool: \(name)] "
                                }
                                if let args = fn["arguments"] as? String, !args.isEmpty {
                                    chunk.toolCall += args
                                }
                            }
                        }
                    }
                } else if let text = choice["text"] as? String, !text.isEmpty {
                    chunk.content += text
                }
            }
            return chunk
        }

        // 2. Anthropic Messages API (`content_block_delta` / `content_block_start`)
        if let type = obj["type"] as? String {
            if type == "content_block_delta", let delta = obj["delta"] as? [String: Any] {
                chunk.providerLabel = "Anthropic"
                let deltaType = (delta["type"] as? String) ?? ""
                if deltaType == "text_delta", let text = delta["text"] as? String {
                    chunk.content += text
                } else if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String {
                    chunk.reasoning += thinking
                } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                    chunk.toolCall += partial
                } else if let text = delta["text"] as? String {
                    chunk.content += text
                }
                return chunk
            }
            if type == "content_block_start",
               let block = obj["content_block"] as? [String: Any],
               (block["type"] as? String) == "tool_use",
               let name = block["name"] as? String {
                chunk.providerLabel = "Anthropic"
                chunk.toolCall += "\n[tool_use: \(name)] "
                return chunk
            }
            // OpenAI Responses API (`response.output_text.delta` / `response.reasoning_summary_text.delta`)
            if let deltaStr = obj["delta"] as? String, !deltaStr.isEmpty {
                chunk.providerLabel = "OpenAI Responses"
                if type.contains("reasoning") {
                    chunk.reasoning += deltaStr
                } else {
                    chunk.content += deltaStr
                }
                return chunk
            }
        }

        // 3. Google Gemini (`candidates[].content.parts[].text`)
        if let candidates = obj["candidates"] as? [[String: Any]], !candidates.isEmpty {
            chunk.providerLabel = "Gemini"
            for cand in candidates {
                if let contentObj = cand["content"] as? [String: Any],
                   let parts = contentObj["parts"] as? [[String: Any]] {
                    for part in parts {
                        if let text = part["text"] as? String, !text.isEmpty {
                            if (part["thought"] as? Bool) == true {
                                chunk.reasoning += text
                            } else {
                                chunk.content += text
                            }
                        }
                    }
                }
            }
            return chunk
        }

        // 4. Ollama native stream
        if let msg = obj["message"] as? [String: Any], let c = msg["content"] as? String, !c.isEmpty {
            chunk.providerLabel = "Ollama"
            chunk.content += c
            return chunk
        }
        if let resp = obj["response"] as? String, !resp.isEmpty {
            chunk.providerLabel = "Ollama"
            chunk.content += resp
            return chunk
        }

        // 5. MCP JSON-RPC 2.0 over SSE
        if (obj["jsonrpc"] as? String) == "2.0" {
            chunk.providerLabel = "MCP JSON-RPC"
            if let method = obj["method"] as? String {
                chunk.content += "[notification] \(method)\n"
            } else if obj["result"] != nil,
                      let pretty = try? JSONSerialization.data(withJSONObject: obj["result"]!, options: [.sortedKeys]) {
                chunk.content += String(decoding: pretty, as: UTF8.self) + "\n"
            }
            return chunk
        }

        return chunk
    }
}

/// Mount inside the API workbench. Only an explicit connection action opens a network request.
struct APIStreamsPage: View {
    private enum SSEOutputTab: String, CaseIterable {
        case llmPreview
        case rawEvents

        var title: LocalizedStringResource {
            switch self {
            case .llmPreview: "LLM 流式聚合预览"
            case .rawEvents: "原始事件流"
            }
        }
    }

    @APIViewLocalization private var localized
    var apiSession: APISession? = nil
    var library: APILibrary? = nil
    @State private var model = APIStreamsModel()
    @State private var showSSEBodyEditor = true
    @State private var sseOutputTab: SSEOutputTab = .rawEvents

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                // Explicit setters avoid a Swift 6.3 IR generation crash for actor-isolated method references.
                WorkbenchDropdown(localized("流协议"), selection: Binding(get: { model.kind }, set: { model.select($0) }),
                                  choices: APIStreamKind.allCases.map { ($0, localized($0.title)) })
                    .frame(width: 106).disabled(model.phase.active)
                if model.kind == .sse {
                    WorkbenchDropdown(
                        localized("SSE HTTP 方法"),
                        selection: $model.sseMethod,
                        choices: ["GET", "POST", "PUT", "PATCH", "DELETE"].map { ($0, $0) }
                    )
                    .frame(width: 82)
                    .disabled(model.phase.active)
                }
                WorkbenchField(label: localized("流地址"), text: Binding(get: { model.address }, set: { model.setAddress($0) }),
                               placeholder: model.kind.placeholder, icon: "link",
                               onSubmit: { model.connect(apiSession: apiSession, library: library) })
                    .disabled(model.phase.active)
                if model.kind == .sse, let req = apiSession?.request {
                    WorkbenchAction("带入 HTTP 请求", compact: true) {
                        model.importFromHTTPRequest(req)
                    }
                    .disabled(model.phase.active)
                    .help("一键将当前 HTTP 标签的方法、地址与 JSON 请求体带入 SSE 调试器")
                }
                WorkbenchAction("连接", primary: true) { model.connect(apiSession: apiSession, library: library) }
                    .disabled(model.phase.active || model.address.isEmpty)
                WorkbenchAction("断开", action: model.disconnect).disabled(!model.phase.active)
            }
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(model.phase.title).fontWeight(.semibold).foregroundStyle(statusColor)
                    .accessibilityLabel("连接状态：\(localized(model.phase.title))")
                WorkbenchTogglePill(title: "继承当前环境变量、请求头、认证与 SSH/K8s 隧道", isOn: $model.inheritContext)
                    .disabled(model.phase.active)
                    .padding(.leading, 8)
                if model.kind == .sse && model.sseMethod != "GET" {
                    WorkbenchTogglePill(title: showSSEBodyEditor ? "收起请求体" : "编辑请求体", isOn: $showSSEBodyEditor)
                }
                Spacer(minLength: 4)
                if model.kind == .sse {
                    sseTelemetryStrip
                } else {
                    Text("记录仅保留在内存，不自动重连").foregroundStyle(PanelPalette.muted)
                }
            }.font(.system(size: 11))

            if let rawErr = model.rawErrorText {
                Text(verbatim: rawErr)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.error)
                    .textSelection(.enabled)
            } else if let error = model.inputError {
                errorLabel(error)
            } else if case let .failed(error) = model.phase {
                errorLabel(error)
            }

            if model.kind == .sse && model.sseMethod != "GET" && showSSEBodyEditor {
                sseRequestBodySection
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
        .onChange(of: model.hasAggregatedLLMOutput) { _, hasLLM in
            if hasLLM { sseOutputTab = .llmPreview }
        }
        .onDisappear { model.disconnect() }
    }

    @ViewBuilder
    private var sseTelemetryStrip: some View {
        HStack(spacing: 10) {
            if let format = model.detectedLLMFormat {
                Text(verbatim: format)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(PanelPalette.selected, in: Capsule())
            }
            if let ttft = model.ttftMs ?? model.firstEventMs {
                let label = model.ttftMs != nil ? "TTFT" : "首事件"
                Text(verbatim: String(format: "%@ %.0f ms", label, ttft))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.good)
            }
            if model.totalEventsReceived > 0 {
                Text(verbatim: String(format: "%.1f ev/s · %d 条 · %.2fs",
                                      model.eventsPerSecond,
                                      model.totalEventsReceived,
                                      model.latestElapsedSec))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }
        }
    }

    private var sseRequestBodySection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("SSE 请求体 (JSON / Raw，支持 {{变量}})")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchMenuButton(label: localized("填入大模型流式模板"), items: {
                    [
                        WorkbenchPopupItem("OpenAI / 兼容 Chat Stream (POST)") { model.applyLLMPreset("openai") },
                        WorkbenchPopupItem("DeepSeek Reasoner (含 reasoning_content)") { model.applyLLMPreset("deepseek") },
                        WorkbenchPopupItem("Anthropic Messages Stream") { model.applyLLMPreset("anthropic") }
                    ]
                }) {
                    HStack(spacing: 4) {
                        Text("LLM 模板")
                        WorkbenchSVGIcon("chevron-down", size: 10)
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(model.phase.active)

                WorkbenchAction("格式化 JSON", compact: true) {
                    if let pretty = try? APIJSONFormatting.pretty(model.sseBody) {
                        model.sseBody = pretty
                    }
                }
                .disabled(model.phase.active || model.sseBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            APICodeEditor(text: $model.sseBody, syntax: .json, label: "SSE JSON 请求体", readOnly: model.phase.active)
                .frame(minHeight: 86, idealHeight: 116, maxHeight: 165)
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        }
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
                if model.kind == .sse {
                    WorkbenchSegmentedTabs(
                        selection: $sseOutputTab,
                        items: SSEOutputTab.allCases.map { ($0, localized($0.title)) },
                        expand: false
                    )
                } else {
                    Text("消息记录")
                        .font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                Text("\(model.entries.count) 条").foregroundStyle(PanelPalette.muted).font(.system(size: 11))
                Spacer(minLength: 4)
                if model.kind == .sse && sseOutputTab == .llmPreview && model.hasAggregatedLLMOutput {
                    WorkbenchAction("复制拼接全文", compact: true) {
                        var combined = ""
                        if !model.aggregatedReasoning.isEmpty {
                            combined += "<think>\n\(model.aggregatedReasoning)\n</think>\n\n"
                        }
                        combined += model.aggregatedContent
                        if !model.aggregatedToolCalls.isEmpty {
                            combined += "\n" + model.aggregatedToolCalls
                        }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(combined, forType: .string)
                    }
                }
                WorkbenchAction("清空记录", compact: true, action: model.clearHistory).disabled(model.entries.isEmpty && !model.hasAggregatedLLMOutput)
            }.padding(8)
            Divider().overlay(PanelPalette.track).accessibilityHidden(true)
            if model.kind == .sse && sseOutputTab == .llmPreview {
                llmAggregatedPreviewPane
            } else if model.entries.isEmpty {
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

    @ViewBuilder
    private var llmAggregatedPreviewPane: some View {
        if !model.hasAggregatedLLMOutput {
            Text(model.phase == .connected
                 ? "正在等待大模型 delta.content / reasoning_content 流式输出…"
                 : "发送 OpenAI / Anthropic / DeepSeek / Gemini / MCP 流式请求后，这里将实时拼接展示思考过程与完整回复，并统计 TTFT 与速率。")
                .font(.system(size: 12))
                .foregroundStyle(PanelPalette.muted)
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.aggregatedReasoning.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("思考推理链 (reasoning_content / thinking)", systemImage: "brain")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                            Text(verbatim: model.aggregatedReasoning)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                    if !model.aggregatedContent.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("流式输出正文 (delta.content)", systemImage: "text.bubble")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.good)
                            Text(verbatim: model.aggregatedContent)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(PanelPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                    if !model.aggregatedToolCalls.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("工具调用参数流 (tool_calls)", systemImage: "wrench.and.screwdriver")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PanelPalette.warning)
                            Text(verbatim: model.aggregatedToolCalls)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(PanelPalette.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(9)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                    }
                }
                .padding(10)
            }
        }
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
