import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchConnectors
import WorkbenchUI

@MainActor
struct APIOpenAPIMergeSheet: View {
    @APIViewLocalization private var localized
    @Environment(\.dismiss) private var dismiss

    enum SourceTab: String, CaseIterable, Identifiable {
        case fileOrPaste, remoteURL
        var id: String { rawValue }
        var titleResource: LocalizedStringResource {
            switch self {
            case .fileOrPaste: "本地 YAML / JSON"
            case .remoteURL: "远程 URL（支持 SSH 隧道）"
            }
        }
    }

    enum MergeMode: String, CaseIterable, Identifiable {
        case incrementalMerge, newCollection
        var id: String { rawValue }
        var titleResource: LocalizedStringResource {
            switch self {
            case .incrementalMerge: "增量合并更新现有集合"
            case .newCollection: "新建独立集合"
            }
        }
    }

    let library: APILibrary
    @Binding var activeEnvironmentID: UUID?
    let onImported: (String) -> Void

    @State private var sourceTab: SourceTab = .fileOrPaste
    @State private var mergeMode: MergeMode = .incrementalMerge
    @State private var targetCollectionID: UUID?
    @State private var autoCreateEnvironment = true
    @State private var rawText = ""
    @State private var remoteURL = ""
    @State private var remoteSSHProfileID: UUID?
    @State private var remoteSkipTLS = false
    @State private var fetching = false
    @State private var bundle: APIOpenAPIAdapter.ImportBundle?
    @State private var failure: String?
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared

    var body: some View {
        APISheetFrame(
            title: "OpenAPI 3.0/3.1 & Swagger (YAML / JSON) 增量导入",
            note: "支持无外部依赖解析 YAML 与 JSON 契约，支持通过 SSH 隧道拉取内网微服务 /v3/api-docs，并按 Method + Path 增量合并更新接口（100% 保留已有 HTTP 与跨栈断言）。",
            width: 610
        ) {
            WorkbenchSegmentedTabs(selection: $sourceTab, items: SourceTab.allCases) { tab in
                localized(tab.titleResource)
            }

            if sourceTab == .fileOrPaste {
                HStack(spacing: 8) {
                    WorkbenchAction("选择 .yaml / .yml / .json 文件…", systemImage: "doc.badge.plus", compact: true) {
                        pickOpenAPIFile()
                    }
                    WorkbenchAction("解析下方文本", compact: true) {
                        parseRawText()
                    }
                    .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }
                APITextInput(text: $rawText, label: "OpenAPI YAML 或 JSON 内容")
                    .frame(height: 120)
            } else {
                WorkbenchField(
                    label: localized("OpenAPI 文档 URL"),
                    text: $remoteURL,
                    placeholder: "http://127.0.0.1:8080/v3/api-docs 或 https://internal.svc/openapi.yaml"
                )
                HStack(spacing: 8) {
                    Text("SSH 隧道").foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(
                        localized("SSH 隧道"),
                        selection: $remoteSSHProfileID,
                        choices: tunnelBroker.sshChoices(
                            noneLabel: localized("直连（不使用隧道）"),
                            currentID: remoteSSHProfileID,
                            missingLabel: localized("绑定的 SSH 主机不存在")
                        )
                    )
                    WorkbenchTogglePill(title: "跳过自签 TLS", isOn: $remoteSkipTLS)
                    WorkbenchAction(fetching ? "拉取中…" : "拉取并解析", primary: true, compact: true) {
                        Task { await fetchFromRemoteURL() }
                    }
                    .disabled(fetching || remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if let bundle {
                Divider()
                let totalEndpoints = bundle.preview.collection.flattened().count
                HStack {
                    Label("\(bundle.preview.collection.name) · 共解析出 \(totalEndpoints) 个接口", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(PanelPalette.good)
                        .fontWeight(.semibold)
                    Spacer()
                    if let server = bundle.serverBaseURL {
                        Text(verbatim: "baseUrl: \(server)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 8) {
                    WorkbenchSegmentedTabs(selection: $mergeMode, items: MergeMode.allCases) { mode in
                        localized(mode.titleResource)
                    }
                    if mergeMode == .incrementalMerge, !library.collections.isEmpty {
                        WorkbenchDropdown(
                            localized("目标集合"),
                            selection: $targetCollectionID,
                            choices: library.collections.map { (Optional($0.id), $0.name) }
                        )
                    }
                }

                WorkbenchTogglePill(
                    title: "自动创建/更新默认环境 (注入 baseUrl 变量)",
                    isOn: $autoCreateEnvironment
                )
            }

            if let failure {
                Text(failure).foregroundStyle(PanelPalette.error)
            }
        } actions: {
            WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
            WorkbenchAction("确认导入", primary: true) {
                commitImport()
            }
            .disabled(bundle == nil || fetching)
        }
        .task {
            await tunnelBroker.refreshSSHProfiles()
            if targetCollectionID == nil {
                targetCollectionID = library.collections.first?.id
            }
        }
    }

    private func pickOpenAPIFile() {
        let panel = NSOpenPanel()
        var types: [UTType] = [.json, .yaml, .plainText]
        if let yml = UTType(filenameExtension: "yml") { types.append(yml) }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let parsed = try APIOpenAPIAdapter.previewBundleFile(url)
            bundle = parsed
            if let match = library.collections.first(where: { $0.name == parsed.preview.collection.name }) {
                targetCollectionID = match.id
            }
            failure = nil
        } catch {
            failure = APISession.message(error, locale: localized.locale)
        }
    }

    private func parseRawText() {
        do {
            let parsed = try APIOpenAPIAdapter.importBundle(Data(rawText.utf8))
            bundle = parsed
            if let match = library.collections.first(where: { $0.name == parsed.preview.collection.name }) {
                targetCollectionID = match.id
            }
            failure = nil
        } catch {
            failure = APISession.message(error, locale: localized.locale)
        }
    }

    private func fetchFromRemoteURL() async {
        fetching = true
        failure = nil
        defer { fetching = false }
        do {
            let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
                  let host = url.host, !host.isEmpty else {
                throw APIProblem(localized: "请输入有效的 HTTP / HTTPS OpenAPI 文档地址。")
            }

            var tunnelLease: SSHTunnelBroker.Lease?
            defer { tunnelLease?.release() }
            var localTunnelPort: UInt16?
            if let sshID = remoteSSHProfileID {
                let port = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)) ?? 80
                let lease = try await SSHTunnelBroker.shared.acquire(
                    sshProfileID: sshID,
                    remoteHost: host,
                    remotePort: port,
                    label: "OpenAPI · \(host):\(port)"
                )
                tunnelLease = lease
                localTunnelPort = lease.localPort
            }

            var urlReq = URLRequest(url: url, timeoutInterval: 25)
            urlReq.setValue("application/json, application/yaml, text/yaml, */*", forHTTPHeaderField: "Accept")
            let connector = HTTPConnector()
            let httpSession = try await connector.connect(nil, credential: nil)
            defer { Task { await httpSession.close() } }
            let resp = try await httpSession.performOperation(
                HTTPOperation(
                    urlRequest: urlReq,
                    followsRedirects: true,
                    tunnelLocalPort: localTunnelPort,
                    insecureSkipTLSVerify: remoteSkipTLS,
                    customCAPEM: nil
                )
            )
            guard (200..<300).contains(resp.statusCode) else {
                throw APIProblem(localized: "拉取 OpenAPI 文档失败：HTTP \(resp.statusCode)。")
            }
            let parsed = try APIOpenAPIAdapter.importBundle(resp.body)
            bundle = parsed
            if let match = library.collections.first(where: { $0.name == parsed.preview.collection.name }) {
                targetCollectionID = match.id
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func commitImport() {
        guard let bundle else { return }
        do {
            var createdEnvID: UUID?
            if autoCreateEnvironment, let baseURL = bundle.serverBaseURL, !baseURL.isEmpty {
                let envName = "\(bundle.preview.collection.name) Env"
                var env = library.environments.first(where: { $0.name == envName }) ?? APIEnvironment(name: envName)
                if let idx = env.variables.firstIndex(where: { $0.key == "baseUrl" }) {
                    env.variables[idx].value = baseURL
                    env.variables[idx].enabled = true
                } else {
                    env.variables.insert(APIField(enabled: true, key: "baseUrl", value: baseURL), at: 0)
                }
                if remoteSSHProfileID != nil && env.sshProfileID == nil {
                    env.sshProfileID = remoteSSHProfileID
                }
                try library.saveEnvironment(env)
                activeEnvironmentID = env.id
                createdEnvID = env.id
            }

            var incomingCollection = bundle.preview.collection
            if let createdEnvID {
                applyEnvironment(createdEnvID, to: &incomingCollection)
            }

            if mergeMode == .incrementalMerge,
               let targetID = targetCollectionID,
               let existing = library.collections.first(where: { $0.id == targetID }) {
                let stats = try library.mergeCollectionIncrementally(existingID: existing.id, incoming: incomingCollection)
                onImported(localized("OpenAPI 增量合并完成：新增 \(stats.added) 个接口，更新 \(stats.updated) 个接口（已保留所有自定义断言）。"))
            } else {
                try library.importCollection(incomingCollection)
                let count = incomingCollection.flattened().count
                onImported(localized("已导入 OpenAPI 集合「\(incomingCollection.name)」（\(count) 个接口）。"))
            }
            dismiss()
        } catch {
            failure = APISession.message(error, locale: localized.locale)
        }
    }

    private func applyEnvironment(_ envID: UUID, to collection: inout APICollection) {
        for i in collection.requests.indices {
            collection.requests[i].environmentID = envID
        }
        for i in collection.folders.indices {
            applyEnvironment(envID, to: &collection.folders[i])
        }
    }
}
