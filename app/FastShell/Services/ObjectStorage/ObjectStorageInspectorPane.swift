import AppKit
import SwiftUI
import WorkbenchUI

struct ObjectStorageInspectorPane: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var workspace: WorkspaceModel
    @Bindable var session: ObjectStorageWorkbenchSession
    let onDownload: (ObjectStorageEntry) -> Void

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let entry = session.selectedEntry {
                HStack {
                    Text(verbatim: entry.displayName)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                    Spacer()
                    if entry.isFederatedSQLQueryable {
                        WorkbenchAction("用联邦 SQL (DuckDB) 查询", systemImage: "cylinder.split.1x2", primary: true, compact: true) {
                            Task { await session.mountEntryInFederatedSQL(entry) }
                        }
                        .disabled(session.busy)
                    }
                    WorkbenchAction("下载", systemImage: "arrow.down.circle", compact: true) {
                        onDownload(entry)
                    }
                    WorkbenchAction("关闭", compact: true) {
                        session.selectedEntry = nil
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider().overlay(PanelPalette.track)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        presignedURLCard
                        previewCard
                    }
                    .padding(12)
                }
            }
        }
        .background(PanelPalette.raised)
    }

    private var presignedURLCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("一键预签名 URL (SigV4)").font(.system(size: 11.5, weight: .semibold))
            HStack(spacing: 8) {
                WorkbenchDropdown(
                    localized("方法"),
                    selection: $session.presignedMethod,
                    choices: [("GET", "GET"), ("PUT", "PUT"), ("HEAD", "HEAD")]
                )
                .frame(width: 84)
                .onChange(of: session.presignedMethod) { _, _ in session.regeneratePresignedURL() }

                WorkbenchDropdown(
                    localized("有效期"),
                    selection: $session.presignedExpiresSeconds,
                    choices: [
                        (900, localized("15 分钟")),
                        (3600, localized("1 小时")),
                        (86_400, localized("24 小时")),
                        (604_800, localized("7 天"))
                    ]
                )
                .onChange(of: session.presignedExpiresSeconds) { _, _ in session.regeneratePresignedURL() }
            }

            if let urlStr = session.generatedPresignedURL {
                Text(verbatim: urlStr)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .lineLimit(3)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    WorkbenchAction("复制链接", systemImage: "doc.on.doc", compact: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(urlStr, forType: .string)
                    }
                    WorkbenchAction("送入 API 工作台", systemImage: "bolt.horizontal.circle.fill", primary: true, compact: true) {
                        sendPresignedURLToAPIWorkbench(urlStr)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(PanelPalette.surface)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(PanelPalette.border, lineWidth: 1))
        )
    }

    @ViewBuilder
    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("对象内联预览").font(.system(size: 11.5, weight: .semibold))
            if session.loadingPreview {
                ProgressView().controlSize(.small).padding(.vertical, 12)
            } else if let preview = session.preview {
                Text(verbatim: "\(preview.contentType) · \(MongoJSONHelper.formatBytes(preview.size))\(preview.truncated ? " (前 2 MiB)" : "")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)

                switch preview.kind {
                case let .json(text), let .text(text):
                    Text(verbatim: text)
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(PanelPalette.surface))
                case let .image(data):
                    if let nsImage = NSImage(data: data) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 280)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(PanelPalette.surface))
                    }
                case let .binary(hex):
                    Text(verbatim: hex)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(PanelPalette.muted)
                        .textSelection(.enabled)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(PanelPalette.surface))
                }
            }
        }
    }

    private func sendPresignedURLToAPIWorkbench(_ urlString: String) {
        let entryName = session.selectedEntry?.displayName ?? "Object"
        var req = APIRequest(
            name: "S3 \(session.presignedMethod) \(entryName)",
            method: session.presignedMethod,
            url: urlString
        )
        req.sshProfileID = session.profile?.sshProfileID

        let targetWindowID: UUID = workspace.windowRouters.first(where: { winID, weakRouter in
            if weakRouter.value?.services.tabs.values.contains(where: {
                if case let .objectStorage(s) = $0.client { return s === session }
                return false
            }) == true { return true }
            if workspace.windowConnections[winID]?.secondaryServices.values.contains(where: {
                if case let .objectStorage(s) = $0.client { return s === session }
                return false
            }) == true { return true }
            return false
        })?.key ?? WorkspaceModel.primaryWindowID

        if let router = workspace.windowRouters[targetWindowID]?.value,
           router.apiTabs.open(req) {
            workspace.showContent(.api(req.id), in: targetWindowID)
            workspace.focusWorkbenchPane(in: targetWindowID)
            router.toasts.show(.init(
                text: WorkbenchLocalization.string("已将预签名 URL 送入 API 工作台", locale: locale),
                icon: "bolt.horizontal.circle"
            ))
        }
    }
}
