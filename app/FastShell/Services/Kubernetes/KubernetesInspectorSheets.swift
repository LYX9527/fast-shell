import Foundation
import SwiftUI

struct KubePortForwardPrompt: Identifiable {
    let id = UUID()
    let targetKind: String
    let targetName: String
    let defaultPort: UInt16
    var availablePorts: [UInt16] = []
}

struct KubernetesPortForwardSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let prompt: KubePortForwardPrompt
    let session: KubernetesWorkbenchSession

    @State private var remotePortText: String
    @State private var localPortText: String = "0"
    @State private var errorMessage: String?

    init(prompt: KubePortForwardPrompt, session: KubernetesWorkbenchSession) {
        self.prompt = prompt
        self.session = session
        _remotePortText = State(initialValue: String(prompt.defaultPort))
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("建立 Kubernetes 本地端口转发 (127.0.0.1)")
                .font(.system(size: 15, weight: .semibold))
            Text(verbatim: "\(session.selectedNamespace) / \(prompt.targetKind) / \(prompt.targetName)")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PanelPalette.accent)

            HStack(spacing: 8) {
                Text("目标端口").foregroundStyle(PanelPalette.muted).frame(width: 78, alignment: .leading)
                WorkbenchField(label: localized("集群目标端口"), text: $remotePortText, placeholder: "8080")
                if prompt.availablePorts.count > 1 {
                    WorkbenchMenuButton(label: localized("选择 Service 端口"), items: {
                        prompt.availablePorts.map { p in
                            WorkbenchPopupItem(String(p), checked: remotePortText == String(p)) {
                                remotePortText = String(p)
                            }
                        }
                    }) {
                        Text("选择端口")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8).frame(height: 27)
                            .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Text("本地端口").foregroundStyle(PanelPalette.muted).frame(width: 78, alignment: .leading)
                WorkbenchField(
                    label: localized("本机监听端口 (127.0.0.1)"),
                    text: $localPortText,
                    placeholder: localized("0 表示由系统自动分配空闲端口")
                )
            }

            if let errorMessage {
                Text(verbatim: errorMessage).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                WorkbenchAction("启动端口转发", primary: true) {
                    guard let rPort = UInt16(remotePortText.trimmingCharacters(in: .whitespaces)), rPort > 0 else {
                        errorMessage = localized("请输入 1–65535 的目标端口。")
                        return
                    }
                    let lTrim = localPortText.trimmingCharacters(in: .whitespaces)
                    guard let lPort = lTrim.isEmpty ? UInt16(0) : UInt16(lTrim) else {
                        errorMessage = localized("本地端口需为 0（自动分配）或 1–65535。")
                        return
                    }
                    Task {
                        await session.startPortForward(
                            targetKind: prompt.targetKind,
                            targetName: prompt.targetName,
                            remotePort: rPort,
                            localPort: lPort
                        )
                        dismiss()
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 440, alignment: .leading)
        .font(.system(size: 12))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
    }
}

struct KubernetesDiffEditorSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let resource: KubeKeyValueResource
    let session: KubernetesWorkbenchSession

    private struct EditablePair: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    @State private var pairs: [EditablePair]
    @State private var previewingDiff = false
    @State private var saving = false
    @State private var errorMessage: String?

    init(resource: KubeKeyValueResource, session: KubernetesWorkbenchSession) {
        self.resource = resource
        self.session = session
        let sorted = resource.entries.keys.sorted().map { EditablePair(key: $0, value: resource.entries[$0] ?? "") }
        _pairs = State(initialValue: sorted)
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private var proposedDict: [String: String] {
        var out: [String: String] = [:]
        for p in pairs {
            let k = p.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty { out[k] = p.value }
        }
        return out
    }

    private var diffLines: [(sign: String, text: String, color: Color)] {
        let orig = resource.entries
        let next = proposedDict
        let allKeys = Set(orig.keys).union(next.keys).sorted()
        var lines: [(String, String, Color)] = []
        for k in allKeys {
            let oVal = orig[k]
            let nVal = next[k]
            if oVal == nVal {
                lines.append((" ", "\(k): \(oVal ?? "")", PanelPalette.muted))
            } else {
                if let oVal {
                    lines.append(("-", "\(k): \(oVal)", PanelPalette.error))
                }
                if let nVal {
                    lines.append(("+", "\(k): \(nVal)", PanelPalette.good))
                }
            }
        }
        return lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "\(resource.kind.rawValue) Diff 编辑器 · \(resource.namespace)/\(resource.name)")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if !previewingDiff {
                    WorkbenchAction("+ 新增键值", compact: true) {
                        pairs.append(EditablePair(key: "", value: ""))
                    }
                }
            }

            if previewingDiff {
                Text("变更对比预览（红色为移除/旧值，绿色为新增/新值）")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(diffLines.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .top, spacing: 6) {
                                Text(verbatim: row.sign)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(row.color)
                                    .frame(width: 12)
                                Text(verbatim: row.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(row.color)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(row.sign == " " ? .clear : row.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .padding(6)
                }
                .frame(height: 290)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach($pairs) { $pair in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    WorkbenchField(label: localized("键名"), text: $pair.key, placeholder: "KEY_NAME")
                                    Button {
                                        let id = pair.id
                                        pairs.removeAll { $0.id == id }
                                    } label: {
                                        Image(systemName: "trash").foregroundStyle(PanelPalette.error)
                                    }
                                    .buttonStyle(.plain)
                                }
                                TextEditor(text: $pair.value)
                                    .font(.system(size: 11, design: .monospaced))
                                    .scrollContentBackground(.hidden)
                                    .padding(4)
                                    .frame(height: 58)
                                    .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
                                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.track) }
                            }
                            .padding(8)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(4)
                }
                .frame(height: 290)
            }

            if saving { WorkbenchActivityLine() }
            if let errorMessage {
                Text(verbatim: errorMessage).foregroundStyle(PanelPalette.error)
            }

            WorkbenchFormActions {
                if previewingDiff {
                    WorkbenchAction("返回编辑") { previewingDiff = false }.disabled(saving)
                    WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                    WorkbenchAction(saving ? "正在提交…" : "确认提交至集群", primary: true) {
                        commitChanges()
                    }.disabled(saving)
                } else {
                    WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                    WorkbenchAction("预览 Diff 差异", primary: true) {
                        previewingDiff = true
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 580, alignment: .leading)
        .font(.system(size: 11.5))
        .foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
    }

    private func commitChanges() {
        saving = true
        errorMessage = nil
        let payload = proposedDict
        Task { @MainActor in
            defer { saving = false }
            do {
                try await session.saveKeyValueResource(resource, updatedEntries: payload)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
