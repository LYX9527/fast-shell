import AppKit
import SwiftUI
import WorkbenchUI

struct CloudSyncSettingsView: View {
    @Environment(\.locale) private var locale
    @ObservedObject private var coordinator = CloudSyncCoordinator.shared

    @State private var draft: CloudSyncConfig = CloudSyncCoordinator.shared.config
    @State private var masterPassword: String = CloudSyncCoordinator.shared.loadSavedMasterPassword()
    @State private var remoteSecret: String = CloudSyncCoordinator.shared.loadSavedRemoteSecret()
    @State private var busy = false
    @State private var feedbackMessage: String?
    @State private var isError = false

    private func label(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.icloud.fill")
                        .foregroundStyle(PanelPalette.accent)
                    Text("零知识端到端加密多端云同步 (FSBK1 E2EE)")
                        .font(.system(size: 13, weight: .semibold))
                }
                Text("所有连接、分组、保存的密码、SSH 密钥保险库、命令片段、已存 SQL 与环境等级均在本机使用主密码（Argon2id + AES-256-GCM）加密后传输，与 Windows 端 100% 互通。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 12) {
                Text("同步存储后端")
                    .fontWeight(.medium)
                    .frame(width: 120, alignment: .leading)
                WorkbenchDropdown(
                    label("同步存储后端"),
                    selection: $draft.provider,
                    choices: CloudSyncProviderKind.allCases.map { ($0, label($0.title)) }
                )
            }

            PanelRule()

            switch draft.provider {
            case .folder:
                folderSection
            case .webdav:
                webdavSection
            case .s3:
                s3Section
            }

            PanelRule()

            VStack(alignment: .leading, spacing: 9) {
                Text("端到端加密主密码 (Master Password)")
                    .fontWeight(.semibold)
                HStack(spacing: 10) {
                    WorkbenchField(
                        label: label("加密主密码"),
                        text: $masterPassword,
                        placeholder: label("用于加密与解密 .fsbackup 快照的主密码"),
                        secure: true
                    )
                }
                WorkbenchCheckbox("在 macOS 系统钥匙串中记住主密码与远端访问密钥", isOn: $draft.rememberSecretsInKeychain, compact: true)
                HStack(spacing: 16) {
                    WorkbenchSwitch("启动时自动从云端拉取合并 (Auto-Pull)", isOn: $draft.autoPullOnStartup, compact: true)
                    WorkbenchSwitch("变更后 15 秒防抖自动推送 (Auto-Push)", isOn: $draft.autoPushOnChange, compact: true)
                }
                .padding(.top, 2)
            }

            PanelRule()

            HStack(spacing: 8) {
                WorkbenchAction("保存同步配置", compact: true) {
                    coordinator.saveConfig(draft, masterPassword: masterPassword, remoteSecret: remoteSecret)
                    isError = false
                    feedbackMessage = label("云同步配置已保存。")
                }
                .disabled(busy)

                Spacer(minLength: 8)

                WorkbenchAction(busy ? "正在同步…" : "从云端拉取合并 (Pull)", compact: true) {
                    performPull()
                }
                .disabled(busy)

                WorkbenchAction(busy ? "正在推送…" : "加密推送到云端 (Push)", primary: true, compact: true) {
                    performPush()
                }
                .disabled(busy)
            }

            if let feedbackMessage {
                Text(verbatim: feedbackMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(isError ? PanelPalette.warning : PanelPalette.good)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !coordinator.lastSyncSummary.isEmpty {
                Text(verbatim: coordinator.lastSyncSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                    .textSelection(.enabled)
            }
        }
        .onAppear {
            draft = coordinator.config
            if masterPassword.isEmpty { masterPassword = coordinator.loadSavedMasterPassword() }
            if remoteSecret.isEmpty { remoteSecret = coordinator.loadSavedRemoteSecret() }
        }
    }

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                WorkbenchField(
                    label: label("同步目录路径"),
                    text: $draft.folderPath,
                    placeholder: "~/Library/Mobile Documents/com~apple~CloudDocs/FastShellSync"
                )
                WorkbenchAction("选择目录…", compact: true) {
                    pickFolder()
                }
                WorkbenchAction("iCloud Drive", compact: true) {
                    let icloud = NSString(string: "~/Library/Mobile Documents/com~apple~CloudDocs/FastShellSync").expandingTildeInPath
                    draft.folderPath = icloud
                }
            }
            HStack(spacing: 12) {
                Text("快照文件名")
                    .foregroundStyle(PanelPalette.muted)
                    .frame(width: 110, alignment: .leading)
                WorkbenchField(
                    label: label("快照文件名"),
                    text: $draft.fileName,
                    placeholder: EncryptedBackupArchive.defaultSyncFileName
                )
            }
        }
    }

    private var webdavSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            WorkbenchField(
                label: label("WebDAV 地址"),
                text: $draft.webdavURL,
                placeholder: "https://dav.example.com/dav/fastshell-sync.fsbackup"
            )
            HStack(spacing: 8) {
                WorkbenchField(
                    label: label("用户名（Bearer 留空）"),
                    text: $draft.webdavUsername,
                    placeholder: label("WebDAV 用户名")
                )
                WorkbenchField(
                    label: label("应用密码或 Bearer Token"),
                    text: $remoteSecret,
                    placeholder: label("应用密码 / Token"),
                    secure: true
                )
            }
            WorkbenchCheckbox("跳过自签名 TLS 证书校验（仅限内网自建 WebDAV）", isOn: $draft.insecureSkipVerify, compact: true)
        }
    }

    private var s3Section: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                WorkbenchField(
                    label: label("Endpoint URL（AWS 可留空）"),
                    text: $draft.s3Endpoint,
                    placeholder: "https://<account>.r2.cloudflarestorage.com"
                )
                WorkbenchField(
                    label: label("Region"),
                    text: $draft.s3Region,
                    placeholder: "us-east-1 / auto"
                )
                .frame(width: 140)
            }
            HStack(spacing: 8) {
                WorkbenchField(
                    label: label("Bucket 名称"),
                    text: $draft.s3Bucket,
                    placeholder: "my-fastshell-vault"
                )
                WorkbenchField(
                    label: label("Object Key"),
                    text: $draft.s3ObjectKey,
                    placeholder: EncryptedBackupArchive.defaultSyncFileName
                )
            }
            HStack(spacing: 8) {
                WorkbenchField(
                    label: label("Access Key ID"),
                    text: $draft.s3AccessKeyID,
                    placeholder: "AKIA..."
                )
                WorkbenchField(
                    label: label("Secret Access Key"),
                    text: $remoteSecret,
                    placeholder: "Secret Access Key",
                    secure: true
                )
            }
            HStack(spacing: 16) {
                WorkbenchCheckbox("强制 Path-Style 寻址 (MinIO / 私有对象存储)", isOn: $draft.s3ForcePathStyle, compact: true)
                WorkbenchCheckbox("跳过自签名 TLS 证书校验", isOn: $draft.insecureSkipVerify, compact: true)
            }
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            draft.folderPath = url.path
        }
    }

    private func performPush() {
        coordinator.saveConfig(draft, masterPassword: masterPassword, remoteSecret: remoteSecret)
        busy = true
        feedbackMessage = nil
        Task {
            defer { busy = false }
            do {
                let msg = try await coordinator.pushSnapshot(masterPassword: masterPassword, remoteSecret: remoteSecret)
                isError = false
                feedbackMessage = msg
            } catch {
                isError = true
                feedbackMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func performPull() {
        coordinator.saveConfig(draft, masterPassword: masterPassword, remoteSecret: remoteSecret)
        busy = true
        feedbackMessage = nil
        Task {
            defer { busy = false }
            do {
                let msg = try await coordinator.pullAndMergeSnapshot(masterPassword: masterPassword, remoteSecret: remoteSecret)
                isError = false
                feedbackMessage = msg
            } catch {
                isError = true
                feedbackMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}
