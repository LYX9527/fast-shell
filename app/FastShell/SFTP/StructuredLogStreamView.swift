import AppKit
import FastShellCore
import Foundation
import SwiftUI
import WorkbenchUI

struct StructuredLogRecord: Identifiable, Equatable, Sendable {
    enum Level: String, CaseIterable, Sendable {
        case all = "ALL", error = "ERROR", warn = "WARN", info = "INFO", debug = "DEBUG"

        var badgeColor: Color {
            switch self {
            case .all: PanelPalette.accent; case .error: PanelPalette.error
            case .warn: PanelPalette.warning; case .info: PanelPalette.good; case .debug: PanelPalette.muted
            }
        }
    }

    let id: UInt64
    let rawLine: String
    let timestamp: String?
    let level: Level
    let message: String
    let traceID: String?
    let flattenedPairs: [(String, String)]

    static func == (lhs: StructuredLogRecord, rhs: StructuredLogRecord) -> Bool {
        lhs.id == rhs.id && lhs.rawLine == rhs.rawLine && lhs.timestamp == rhs.timestamp
            && lhs.level == rhs.level && lhs.message == rhs.message && lhs.traceID == rhs.traceID
            && lhs.flattenedPairs.count == rhs.flattenedPairs.count
            && zip(lhs.flattenedPairs, rhs.flattenedPairs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    private static let traceRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:x-request-id|request[_-]?id|trace[_-]?id|correlation[_-]?id)[":=\s]+([A-Za-z0-9\-_]{8,64})|\b(req-[A-Za-z0-9\-_]{8,48}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b"#
    )

    static func parse(id: UInt64, line: String) -> StructuredLogRecord {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.first == "{", trimmed.last == "}",
           let data = trimmed.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let ts = firstString(in: obj, keys: ["timestamp", "time", "ts", "@timestamp", "datetime"])
            let lvlRaw = firstString(in: obj, keys: ["level", "severity", "lvl", "log.level"]) ?? ""
            let msg = firstString(in: obj, keys: ["msg", "message", "error", "event"]) ?? trimmed
            let trace = firstString(in: obj, keys: ["trace_id", "traceId", "request_id", "requestId", "x_request_id", "x-request-id", "correlation_id"])
                ?? extractTraceID(from: trimmed)
            var pairs: [(String, String)] = []
            flattenJSON(obj, prefix: "", into: &pairs)
            return StructuredLogRecord(
                id: id,
                rawLine: line,
                timestamp: ts,
                level: classifyLevel(lvlRaw.isEmpty ? trimmed : lvlRaw),
                message: msg,
                traceID: trace,
                flattenedPairs: Array(pairs.prefix(24))
            )
        }
        return StructuredLogRecord(
            id: id,
            rawLine: line,
            timestamp: nil,
            level: classifyLevel(trimmed),
            message: line,
            traceID: extractTraceID(from: trimmed),
            flattenedPairs: []
        )
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for k in keys {
            if let v = dict[k] {
                return "\(v)"
            }
        }
        return nil
    }

    private static func flattenJSON(_ dict: [String: Any], prefix: String, into out: inout [(String, String)]) {
        for key in dict.keys.sorted() {
            guard out.count < 24 else { return }
            let fullKey = prefix.isEmpty ? key : "\(prefix).\(key)"
            let val = dict[key]
            if let sub = val as? [String: Any] {
                flattenJSON(sub, prefix: fullKey, into: &out)
            } else if let val, !(val is NSNull) {
                out.append((fullKey, String("\(val)".prefix(160))))
            }
        }
    }

    private static func classifyLevel(_ text: String) -> Level {
        let u = text.uppercased()
        if u.contains("ERROR") || u.contains("FATAL") || u.contains("PANIC") || u.contains("CRIT") { return .error }
        if u.contains("WARN") { return .warn }
        if u.contains("DEBUG") || u.contains("TRACE") { return .debug }
        if u.contains("INFO") { return .info }
        return .info
    }

    private static func extractTraceID(from text: String) -> String? {
        guard let traceRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = traceRegex.firstMatch(in: text, range: range) else { return nil }
        for g in [1, 2] {
            let r = match.range(at: g)
            if r.location != NSNotFound, let sr = Range(r, in: text) {
                return String(text[sr])
            }
        }
        return nil
    }
}

@MainActor
struct StructuredLogStreamView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let initialPath: String

    @State private var targetPath: String
    @State private var sourceMode: SourceMode = .sftpFile
    @State private var dockerContainer: String = ""
    @State private var records: [StructuredLogRecord] = []
    @State private var pausedBuffer: [StructuredLogRecord] = []
    @State private var isPaused = false
    @State private var flattenJSONEnabled = true
    @State private var levelFilter: StructuredLogRecord.Level = .all
    @State private var searchQuery = ""
    @State private var activeTraceFilter: String?
    @State private var selectedRecordID: UInt64?
    @State private var lastOffset: UInt64 = 0
    @State private var remoteTotalBytes: UInt64 = 0
    @State private var nextLineID: UInt64 = 1
    @State private var carryPartialLine = ""
    @State private var errorText: String?
    @State private var statusBanner: String?

    private enum SourceMode: String, CaseIterable {
        case sftpFile, docker
        var title: LocalizedStringResource { self == .sftpFile ? "SFTP 远端大文件 (Tail -f)" : "Docker 容器日志流" }
    }

    init(model: WorkspaceModel, session: UInt64, hostName: String, initialPath: String) {
        self.model = model
        self.session = session
        self.hostName = hostName
        self.initialPath = initialPath
        _targetPath = State(initialValue: initialPath.isEmpty ? "/var/log/syslog" : initialPath)
    }

    private var filteredRecords: [StructuredLogRecord] {
        records.filter { rec in
            if levelFilter != .all && rec.level != levelFilter { return false }
            if let trace = activeTraceFilter, rec.traceID != trace && !rec.rawLine.contains(trace) { return false }
            if !searchQuery.isEmpty {
                return rec.rawLine.localizedStandardContains(searchQuery) || rec.message.localizedStandardContains(searchQuery)
            }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "text.line.last.and.arrowtriangle.forward").foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("结构化实时日志流分析器 (Live Tail -f)").font(.system(size: 15, weight: .semibold))
                    Text("基于增量字节切片的无阻塞远端流式追踪，自动展平 JSON 字段并高亮 X-Request-Id / Trace ID。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: remoteTotalBytes), countStyle: .file))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
            }

            HStack(spacing: 8) {
                WorkbenchSegmentedTabs(
                    selection: $sourceMode,
                    items: SourceMode.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
                .frame(width: 320)
                if sourceMode == .sftpFile {
                    WorkbenchField(
                        label: WorkbenchLocalization.string("远端日志路径", locale: locale),
                        text: $targetPath,
                        placeholder: "/var/log/nginx/access.log",
                        onSubmit: restartStream
                    )
                } else {
                    WorkbenchField(
                        label: WorkbenchLocalization.string("Docker 容器名或 ID", locale: locale),
                        text: $dockerContainer,
                        placeholder: "api-gateway / redis-prod",
                        onSubmit: restartStream
                    )
                }
                WorkbenchAction("重新加载", compact: true, action: restartStream)
            }

            HStack(spacing: 6) {
                ForEach(StructuredLogRecord.Level.allCases, id: \.self) { lvl in
                    let selected = levelFilter == lvl
                    Button { levelFilter = lvl } label: {
                        Text(verbatim: lvl.rawValue)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 8).frame(height: 23)
                            .foregroundStyle(selected ? PanelPalette.ink : lvl.badgeColor)
                            .background(selected ? lvl.badgeColor.opacity(0.24) : PanelPalette.listing, in: Capsule())
                    }.buttonStyle(.plain)
                }
                if let trace = activeTraceFilter {
                    Button { activeTraceFilter = nil } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "link")
                            Text(verbatim: "Trace: \(String(trace.prefix(18)))")
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 8).frame(height: 23)
                        .foregroundStyle(PanelPalette.copper)
                        .background(PanelPalette.copper.opacity(0.16), in: Capsule())
                    }.buttonStyle(.plain)
                }
                WorkbenchField(
                    label: WorkbenchLocalization.string("搜索日志", locale: locale),
                    text: $searchQuery,
                    placeholder: WorkbenchLocalization.string("关键字 / Request-ID / 状态码…", locale: locale),
                    icon: "magnifyingglass"
                )
                WorkbenchSwitch("JSON 自动展平", isOn: $flattenJSONEnabled, compact: true)
                WorkbenchAction(isPaused ? "恢复追尾 (+\(pausedBuffer.count))" : "暂停滚动", primary: isPaused, compact: true) {
                    togglePause()
                }
                WorkbenchAction("清空屏幕", compact: true) {
                    records.removeAll()
                    pausedBuffer.removeAll()
                }
            }

            if let errorText {
                Text(verbatim: errorText).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            } else if let statusBanner {
                Text(verbatim: statusBanner).font(.system(size: 11)).foregroundStyle(PanelPalette.good)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredRecords) { rec in
                            logRow(rec)
                                .id(rec.id)
                        }
                    }
                    .padding(6)
                }
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
                .onChange(of: records.last?.id) { _, lastID in
                    if !isPaused, let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                Text("共缓存 \(records.count) 行 · 当前匹配 \(filteredRecords.count) 行（上限 4,000 行环形缓冲）")
                    .font(.system(size: 10.5)).foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("固定当前筛选结果到时间线", compact: true) {
                    let sample = filteredRecords.suffix(40).map(\.rawLine).joined(separator: "\n")
                    IncidentTimelineStore.shared.pin(
                        source: "Live Log (\(hostName))",
                        title: sourceMode == .sftpFile ? targetPath : "docker logs \(dockerContainer)",
                        snippet: sample
                    )
                    statusBanner = WorkbenchLocalization.string("已固定最近 40 行匹配日志到事故时间线。", locale: locale)
                }.disabled(filteredRecords.isEmpty)
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 900, height: 590)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .task(id: "\(sourceMode.rawValue):\(targetPath):\(dockerContainer)") {
            await streamLoop()
        }
    }

    private func logRow(_ rec: StructuredLogRecord) -> some View {
        let expanded = selectedRecordID == rec.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: rec.level.rawValue)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(rec.level.badgeColor)
                    .frame(width: 42, alignment: .leading)
                if let ts = rec.timestamp {
                    Text(verbatim: String(ts.suffix(19)))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                }
                if let trace = rec.traceID {
                    Button {
                        activeTraceFilter = activeTraceFilter == trace ? nil : trace
                    } label: {
                        Text(verbatim: String(trace.prefix(16)))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .foregroundStyle(PanelPalette.copper)
                            .background(PanelPalette.copper.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                    }.buttonStyle(.plain)
                    .help("点击按此 X-Request-Id / Trace ID 串联筛选整条调用链")
                }
                Text(verbatim: flattenJSONEnabled ? rec.message : rec.rawLine)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(rec.level == .error ? PanelPalette.error : PanelPalette.ink)
                    .lineLimit(expanded ? 12 : 2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if flattenJSONEnabled && !rec.flattenedPairs.isEmpty && (expanded || rec.flattenedPairs.count <= 6) {
                Text(verbatim: rec.flattenedPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "  "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .lineLimit(expanded ? 8 : 1)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(expanded ? PanelPalette.selected : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture { selectedRecordID = expanded ? nil : rec.id }
    }

    private func togglePause() {
        isPaused.toggle()
        if !isPaused && !pausedBuffer.isEmpty {
            appendRecords(pausedBuffer)
            pausedBuffer.removeAll()
        }
    }

    private func restartStream() {
        records.removeAll()
        pausedBuffer.removeAll()
        lastOffset = 0
        carryPartialLine = ""
        errorText = nil
    }

    private func streamLoop() async {
        restartStream()
        while !Task.isCancelled && model.hasRemoteSession(session) {
            if sourceMode == .sftpFile {
                await pollSFTPSlice()
            } else if !dockerContainer.trimmingCharacters(in: .whitespaces).isEmpty {
                await pollDockerTail()
            }
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
        }
    }

    private func pollSFTPSlice() async {
        let path = targetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return }
        let arg = lastOffset == 0 ? "tail:28672" : "slice:\(lastOffset):28672"
        do {
            let bytes = try await model.sshTool(session, operation: Int32(FS_SSH_FILE_TAIL_SLICE), path: path, other: arg)
            guard let nl1 = bytes.firstIndex(of: 0x0a) else { return }
            let rest1 = bytes[bytes.index(after: nl1)...]
            guard let nl2 = rest1.firstIndex(of: 0x0a) else { return }
            let header = String(decoding: rest1[..<nl2], as: UTF8.self)
            let cols = header.split(separator: "\t")
            guard cols.count >= 3,
                  let total = UInt64(cols[0]),
                  let end = UInt64(cols[2]) else { return }
            remoteTotalBytes = total
            if lastOffset > 0 && total < lastOffset {
                // Log rotated on remote server — reset tail offset.
                lastOffset = 0
                carryPartialLine = ""
                return
            }
            let payloadBytes = rest1[rest1.index(after: nl2)...]
            lastOffset = end
            guard !payloadBytes.isEmpty else { return }
            ingestChunk(String(decoding: payloadBytes, as: UTF8.self))
            errorText = nil
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorText = error.localizedDescription
        }
    }

    private func pollDockerTail() async {
        let name = dockerContainer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) else { return }
        do {
            let bytes = try await model.sshTool(session, operation: 12, path: "/var/run/docker.sock", other: "logs:\(name):120")
            let text = String(decoding: bytes, as: UTF8.self)
            let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
            var fresh: [StructuredLogRecord] = []
            for line in lines.suffix(120) {
                fresh.append(StructuredLogRecord.parse(id: nextLineID, line: line))
                nextLineID &+= 1
            }
            if !isPaused { records = fresh }
            errorText = nil
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorText = error.localizedDescription
        }
    }

    private func ingestChunk(_ text: String) {
        let combined = carryPartialLine + text.replacingOccurrences(of: "\r\n", with: "\n")
        var parts = combined.components(separatedBy: "\n")
        carryPartialLine = parts.removeLast()
        guard !parts.isEmpty else { return }
        let parsed = parts.filter { !$0.isEmpty }.map { line -> StructuredLogRecord in
            defer { nextLineID &+= 1 }
            return StructuredLogRecord.parse(id: nextLineID, line: line)
        }
        if isPaused {
            pausedBuffer.append(contentsOf: parsed)
            if pausedBuffer.count > 4_000 { pausedBuffer.removeFirst(pausedBuffer.count - 4_000) }
        } else {
            appendRecords(parsed)
        }
    }

    private func appendRecords(_ incoming: [StructuredLogRecord]) {
        records.append(contentsOf: incoming)
        if records.count > 4_000 {
            records.removeFirst(records.count - 4_000)
        }
    }
}
