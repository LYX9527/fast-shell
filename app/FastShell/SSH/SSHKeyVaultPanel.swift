import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

@MainActor
struct SSHKeyVaultPanel: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject private var vault = SSHKeyVault.shared
    var workspace: WorkspaceModel? = nil
    var defaultDeploySessionID: UInt64? = nil
    var onSelectEntry: ((SSHKeyVault.Entry) -> Void)? = nil

    @State private var showingGenerate = false
    @State private var showingImport = false
    @State private var selectedID: UUID?
    @State private var targetSessionID: UInt64?
    @State private var deploying = false
    @State private var pendingDelete: SSHKeyVault.Entry?
    @State private var statusMessage: String?
    @State private var isError = false

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private var connectedSSHTabs: [SessionTab] {
        guard let workspace else { return [] }
        return workspace.tabs.filter { $0.profile != nil && $0.phase == .active && workspace.hasRemoteSession($0.id) }
    }

    private var selectedEntry: SSHKeyVault.Entry? {
        vault.entries.first { $0.id == selectedID } ?? vault.entries.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "key.radiowaves.forward.fill").foregroundStyle(PanelPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SSH 密钥保险库").font(.system(size: 15, weight: .semibold))
                    Text("本机 AES-256-GCM 加密存储私钥，支持生成 Ed25519 / RSA 密钥对、导入 .ppk / PEM 及一键部署公钥。")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                WorkbenchAction("生成密钥对…", primary: vault.entries.isEmpty, compact: true) { showingGenerate = true }
                WorkbenchAction("导入私钥…", compact: true) { showingImport = true }
            }

            Divider()

            HStack(spacing: 10) {
                keyList
                    .frame(width: 210)
                if let entry = selectedEntry {
                    keyDetail(entry)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "key.fill").font(.system(size: 24)).foregroundStyle(PanelPalette.muted)
                        Text("密钥保险库为空").font(.system(size: 13, weight: .semibold))
                        Text("点击右上角「生成密钥对…」创建 Ed25519 / RSA 密钥，或导入已有 OpenSSH / PEM / .ppk 私钥。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 295)

            if let statusMessage {
                Label(statusMessage, systemImage: isError ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(isError ? PanelPalette.error : PanelPalette.good)
            }

            Divider()
            HStack {
                Spacer()
                if let onSelectEntry, let entry = selectedEntry {
                    WorkbenchAction("选用此密钥", primary: true) {
                        onSelectEntry(entry)
                        dismiss()
                    }
                }
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 630)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear {
            if selectedID == nil { selectedID = vault.entries.first?.id }
            targetSessionID = defaultDeploySessionID ?? connectedSSHTabs.first?.id
        }
        .sheet(isPresented: $showingGenerate) {
            SSHKeyGenerateSheet { created in
                selectedID = created.id
                isError = false
                statusMessage = localized("已生成并加密保存密钥「\(created.name)」。")
            }
        }
        .sheet(isPresented: $showingImport) {
            SSHKeyImportSheet { imported in
                selectedID = imported.id
                isError = false
                statusMessage = localized("已导入并加密保存密钥「\(imported.name)」。")
            }
        }
        .workbenchConfirm(
            item: $pendingDelete,
            title: { _ in localized("从保险库删除此密钥？") },
            message: { entry in localized("删除「\(entry.name)」不会影响已单独复制进 SSH 连接配置的私钥副本，但此保险库条目无法恢复。") },
            confirmTitle: { _ in localized("永久删除") },
            cancelTitle: localized("取消"),
            destructive: true
        ) { entry in
            do {
                try vault.remove(id: entry.id)
                if selectedID == entry.id { selectedID = vault.entries.first?.id }
                isError = false
                statusMessage = localized("已从保险库删除「\(entry.name)」。")
            } catch {
                isError = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private var keyList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(vault.entries) { entry in
                    let active = selectedEntry?.id == entry.id
                    Button { selectedID = entry.id } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(verbatim: entry.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(verbatim: entry.algorithm)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 4.5).padding(.vertical, 1)
                                    .foregroundStyle(PanelPalette.accent)
                                    .background(PanelPalette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                            }
                            Text(verbatim: entry.fingerprint)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }.padding(4)
        }
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
    }

    private func keyDetail(_ entry: SSHKeyVault.Entry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: entry.name).font(.system(size: 14, weight: .semibold))
                    Text("创建于 \(entry.createdAt.formatted(.dateTime.year().month().day().hour().minute()))")
                        .font(.system(size: 10.5)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                WorkbenchAction("删除…", compact: true) { pendingDelete = entry }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("SHA-256 指纹").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                HStack(spacing: 6) {
                    Text(verbatim: entry.fingerprint)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    WorkbenchAction("复制指纹", compact: true) {
                        copyToClipboard(entry.fingerprint, toast: localized("已复制密钥指纹"))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("OpenSSH 公钥 (.pub)").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                    Spacer()
                    WorkbenchAction("复制公钥", compact: true) {
                        copyToClipboard(entry.publicKey, toast: localized("已复制 OpenSSH 公钥"))
                    }
                }
                ScrollView {
                    Text(verbatim: entry.publicKey)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(7)
                }
                .frame(height: 82)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
            }

            if workspace != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("一键部署公钥到已连接服务器").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                    if connectedSSHTabs.isEmpty {
                        Text("当前没有已连接的 SSH 服务器会话。请先连接目标服务器，即可一键免密部署公钥。")
                            .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    } else {
                        HStack(spacing: 7) {
                            WorkbenchDropdown(
                                localized("目标 SSH 会话"),
                                selection: $targetSessionID,
                                choices: connectedSSHTabs.map { (Optional($0.id), "\($0.title) (\($0.profile?.address ?? ""))") }
                            )
                            WorkbenchAction(deploying ? "正在部署…" : "一键部署公钥", primary: true, compact: true) {
                                deploy(entry)
                            }
                            .disabled(deploying || targetSessionID == nil)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(PanelPalette.listing.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }
    }

    private func copyToClipboard(_ value: String, toast: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            isError = false
            statusMessage = toast
        }
    }

    private func deploy(_ entry: SSHKeyVault.Entry) {
        guard !deploying, let workspace, let sessionID = targetSessionID ?? connectedSSHTabs.first?.id else { return }
        deploying = true
        statusMessage = nil
        Task {
            defer { deploying = false }
            do {
                let msg = try await vault.deployPublicKey(entry, to: sessionID, in: workspace)
                isError = false
                statusMessage = msg
            } catch {
                isError = true
                statusMessage = error.localizedDescription
            }
        }
    }
}

@MainActor
private struct SSHKeyGenerateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let onCreated: (SSHKeyVault.Entry) -> Void
    @State private var name = ""
    @State private var algorithm: SSHKeyVault.KeyAlgorithm = .ed25519
    @State private var comment = "\(NSUserName())@\(Host.current().localizedName ?? "mac")"
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("生成 SSH 密钥对").font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("密钥名称")
                    WorkbenchField(label: WorkbenchLocalization.string("密钥名称", locale: locale), text: $name,
                                   placeholder: WorkbenchLocalization.string("例如：生产跳板机密钥", locale: locale), autofocus: true)
                }
                GridRow {
                    Text("算法类型")
                    WorkbenchDropdown(
                        WorkbenchLocalization.string("密钥算法", locale: locale),
                        selection: $algorithm,
                        choices: SSHKeyVault.KeyAlgorithm.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                    )
                }
                GridRow {
                    Text("公钥备注")
                    WorkbenchField(label: WorkbenchLocalization.string("公钥备注", locale: locale), text: $comment, placeholder: "user@mac")
                }
            }.font(.system(size: 12)).disabled(working)
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
                WorkbenchAction(working ? "正在生成…" : "生成并存入保险库", primary: true, shortcut: .defaultAction) {
                    working = true
                    error = nil
                    Task {
                        defer { working = false }
                        do {
                            let created = try await SSHKeyVault.shared.generateKeyPair(name: name, algorithm: algorithm, comment: comment)
                            onCreated(created)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }.disabled(working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16).frame(width: 420)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
    }
}

@MainActor
private struct SSHKeyImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let onImported: (SSHKeyVault.Entry) -> Void
    @State private var name = ""
    @State private var selectedURL: URL?
    @State private var passphrase = ""
    @State private var picking = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("导入 SSH 私钥").font(.system(size: 15, weight: .semibold))
            Text("支持导入 OpenSSH、PEM (RSA/ECDSA/PKCS#8) 以及 PuTTY (.ppk · Ed25519/RSA/ECDSA，含口令解密) 私钥。导入后将以 AES-256-GCM 加密保存在保险库。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("私钥文件")
                    HStack(spacing: 7) {
                        WorkbenchAction(selectedURL == nil ? "选择私钥文件…" : "更换文件…", compact: true) { picking = true }
                        Text(verbatim: selectedURL?.lastPathComponent ?? WorkbenchLocalization.string("未选择", locale: locale))
                            .foregroundStyle(selectedURL == nil ? PanelPalette.muted : PanelPalette.ink)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                GridRow {
                    Text("密钥名称")
                    WorkbenchField(label: WorkbenchLocalization.string("密钥名称", locale: locale), text: $name,
                                   placeholder: WorkbenchLocalization.string("选填，默认使用文件名", locale: locale))
                }
                GridRow {
                    Text("原私钥口令")
                    WorkbenchField(label: WorkbenchLocalization.string("私钥口令", locale: locale), text: $passphrase,
                                   placeholder: WorkbenchLocalization.string("无口令请留空", locale: locale), secure: true)
                }
            }.font(.system(size: 12)).disabled(working)
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(PanelPalette.error)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(working)
                WorkbenchAction(working ? "正在导入…" : "导入保险库", primary: true, shortcut: .defaultAction) {
                    guard let url = selectedURL else { return }
                    working = true
                    error = nil
                    Task {
                        defer { working = false }
                        do {
                            let imported = try await SSHKeyVault.shared.importPrivateKey(name: name, fileURL: url, passphrase: passphrase)
                            onImported(imported)
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }.disabled(working || selectedURL == nil)
            }
        }
        .padding(16).frame(width: 430)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            if case let .success(url) = result {
                selectedURL = url
                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    name = url.deletingPathExtension().lastPathComponent
                }
                error = nil
            }
        }
    }
}
