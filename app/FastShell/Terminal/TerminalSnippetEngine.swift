import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import WorkbenchUI

struct TerminalSnippetItem: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var command: String
}

@MainActor
final class TerminalSnippetStore: ObservableObject {
    static let shared = TerminalSnippetStore()
    private static let storageKey = "workbench.terminal.snippets.v1"
    private static let maxItems = 2_000

    @Published private(set) var items: [TerminalSnippetItem] = []

    private init() {
        reload()
    }

    func reload() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              data.count <= 2 * 1024 * 1024,
              let decoded = try? JSONDecoder().decode([TerminalSnippetItem].self, from: data) else {
            items = []
            return
        }
        items = decoded
    }

    func save(_ snippet: TerminalSnippetItem) {
        var next = items
        if let idx = next.firstIndex(where: { $0.id == snippet.id }) {
            next[idx] = snippet
        } else if next.count < Self.maxItems {
            next.append(snippet)
        }
        persist(next)
    }

    func remove(id: UUID) {
        persist(items.filter { $0.id != id })
    }

    private func persist(_ next: [TerminalSnippetItem]) {
        guard let data = try? JSONEncoder().encode(next) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
        items = next
    }
}

enum TerminalSnippetTemplate {
    struct Placeholder: Identifiable, Equatable, Sendable {
        var id: String { name }
        let name: String
        let defaultValue: String
    }

    static func placeholders(in template: String) -> [Placeholder] {
        guard template.contains("{{") else { return [] }
        var seen: Set<String> = []
        var list: [Placeholder] = []
        var remaining = template[...]
        while let open = remaining.range(of: "{{") {
            let afterOpen = remaining[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else { break }
            let rawToken = afterOpen[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            remaining = afterOpen[close.upperBound...]
            guard !rawToken.isEmpty, rawToken.count <= 96, !rawToken.contains("\n") else { continue }
            let name: String
            let defVal: String
            if let eq = rawToken.firstIndex(of: "=") {
                name = rawToken[..<eq].trimmingCharacters(in: .whitespaces)
                defVal = String(rawToken[rawToken.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            } else {
                name = rawToken
                defVal = ""
            }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            list.append(Placeholder(name: name, defaultValue: defVal))
        }
        return list
    }

    static func render(_ template: String, values: [String: String]) -> String {
        guard template.contains("{{") else { return template }
        var output = ""
        var remaining = template[...]
        while let open = remaining.range(of: "{{") {
            output.append(contentsOf: remaining[..<open.lowerBound])
            let afterOpen = remaining[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else {
                output.append("{{")
                remaining = afterOpen
                break
            }
            let rawToken = afterOpen[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let name: String
            let defVal: String
            if let eq = rawToken.firstIndex(of: "=") {
                name = rawToken[..<eq].trimmingCharacters(in: .whitespaces)
                defVal = String(rawToken[rawToken.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            } else {
                name = rawToken
                defVal = ""
            }
            if let supplied = values[name] {
                output.append(supplied)
            } else if !defVal.isEmpty {
                output.append(defVal)
            } else {
                output.append("{{\(rawToken)}}")
            }
            remaining = afterOpen[close.upperBound...]
        }
        output.append(contentsOf: remaining)
        return output
    }
}

@MainActor
struct TerminalSnippetParameterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let snippetTitle: String
    let template: String
    let placeholders: [TerminalSnippetTemplate.Placeholder]
    let onConfirm: (String) -> Void

    @State private var values: [String: String]

    init(snippetTitle: String, template: String, placeholders: [TerminalSnippetTemplate.Placeholder],
         onConfirm: @escaping (String) -> Void) {
        self.snippetTitle = snippetTitle
        self.template = template
        self.placeholders = placeholders
        self.onConfirm = onConfirm
        var initial: [String: String] = [:]
        for item in placeholders { initial[item.name] = item.defaultValue }
        _values = State(initialValue: initial)
    }

    private var renderedPreview: String {
        TerminalSnippetTemplate.render(template, values: values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("填写片段参数 · \(snippetTitle)")
                .font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach(Array(placeholders.enumerated()), id: \.element.id) { index, item in
                    GridRow {
                        Text(verbatim: item.name)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                        WorkbenchField(
                            label: item.name,
                            text: Binding(get: { values[item.name] ?? "" }, set: { values[item.name] = $0 }),
                            placeholder: item.defaultValue.isEmpty
                                ? WorkbenchLocalization.string("输入 \(item.name) 的值", locale: locale)
                                : item.defaultValue,
                            autofocus: index == 0
                        )
                    }
                }
            }
            Text("生成命令预览").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
            ScrollView {
                Text(verbatim: renderedPreview)
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 110)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                WorkbenchAction("插入终端", primary: true, shortcut: .defaultAction) {
                    onConfirm(renderedPreview)
                    dismiss()
                }.disabled(!TerminalCommandText.acceptsMultiline(renderedPreview))
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
    }
}

enum TerminalStreamUploader {
    static let maxBytes = 16 * 1024 * 1024

    struct UploadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor
    static func chooseAndStream(sessionID: UInt64, in windowID: UUID, model: WorkspaceModel,
                                toasts: WorkbenchToastCenter?, locale: Locale) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.title = WorkbenchLocalization.string("流式传文件到当前终端目录", locale: locale)
        panel.message = WorkbenchLocalization.string("通过当前 Shell 标准输入流式解码写入 pwd（兼容 sudo su - 提权与容器内目录，上限 16 MiB）。", locale: locale)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task { @MainActor in
            do {
                let name = try await streamFile(url: url, sessionID: sessionID, model: model)
                toasts?.show(.init(
                    text: WorkbenchLocalization.string("已向终端当前目录流式传输「\(name)」", locale: locale),
                    icon: "arrow.up.doc"
                ))
            } catch {
                toasts?.show(.init(text: error.localizedDescription, icon: "exclamationmark.circle"))
            }
        }
    }

    @MainActor
    static func streamFile(url: URL, sessionID: UInt64, model: WorkspaceModel) async throws -> String {
        guard let terminal = model.terminalSessions[sessionID],
              let tab = model.tabs.first(where: { $0.id == sessionID }),
              tab.phase.allowsInput, tab.shellOpened else {
            throw UploadError(message: WorkbenchLocalization.string("当前终端未就绪或不可写入。"))
        }
        guard !tab.surface.isAlternateBuffer else {
            throw UploadError(message: WorkbenchLocalization.string("当前终端正处于全屏交互程序（如 vim / tmux / top），为防止污染输入，请先退回普通 Shell 提示符或使用 SFTP 上传。"))
        }

        let filename = url.lastPathComponent
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("\0"),
              !filename.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw UploadError(message: WorkbenchLocalization.string("文件名包含不受支持的控制字符。"))
        }

        let fileData = try await Task.detached(priority: .userInitiated) { () -> Data in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                throw UploadError(message: WorkbenchLocalization.string("无法打开所选本机文件。"))
            }
            defer { _ = Darwin.close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw UploadError(message: WorkbenchLocalization.string("仅支持流式上传普通文件。"))
            }
            guard st.st_size <= Int64(maxBytes) else {
                throw UploadError(message: WorkbenchLocalization.string("流式终端传文件最大支持 16 MiB，超大文件请使用 SFTP。"))
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            return (try handle.readToEnd()) ?? Data()
        }.value

        let escapedName = "'" + filename.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let marker = "__FS_UPLOAD_\(nonce)__"
        let encoded = fileData.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        var script = " (base64 -d 2>/dev/null || base64 -D) > \(escapedName) << '\(marker)'\n"
        script.append(encoded)
        if !script.hasSuffix("\n") { script.append("\n") }
        script.append("\(marker)\n")

        let allBytes = Array(script.utf8)
        let chunkSize = 8_192
        var offset = 0
        while offset < allBytes.count {
            try Task.checkCancellation()
            let end = min(allBytes.count, offset + chunkSize)
            let slice = Array(allBytes[offset..<end])
            var retries = 0
            while true {
                let rc = (try? terminal.performOperation(.init(bytes: slice))) ?? -1
                if rc == 0 { break }
                retries += 1
                if retries > 120 {
                    throw UploadError(message: WorkbenchLocalization.string("终端缓冲区繁忙，流式传输中断。"))
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            offset = end
            if offset < allBytes.count {
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        return filename
    }
}

struct LiveBroadcastBorderModifier: ViewModifier {
    let active: Bool
    let hasProdTarget: Bool
    @State private var pulse = false

    private var borderColor: Color {
        hasProdTarget ? EnvironmentTier.prod.color : Color(red: 0.98, green: 0.54, blue: 0.12)
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(borderColor.opacity(pulse ? 0.95 : 0.36), lineWidth: 2.2)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if active {
                    HStack(spacing: 4) {
                        Circle().fill(Color.white).frame(width: 5, height: 5)
                        Text(hasProdTarget ? "PROD 实时广播中" : "实时键盘广播中")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(borderColor, in: Capsule())
                    .padding(.top, 6).padding(.trailing, 8)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                if active { startPulse() }
            }
            .onChange(of: active) { _, next in
                if next { startPulse() } else { pulse = false }
            }
    }

    private func startPulse() {
        withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}
