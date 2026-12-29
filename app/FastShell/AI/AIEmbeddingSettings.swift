import Foundation
import SwiftUI

enum AIEmbeddingProvider: String, CaseIterable, Codable, Sendable {
    case openAI
    case ollama
    case siliconFlow
    case dashScope
    case customCompatible

    var iconAssetName: String {
        switch self {
        case .openAI: "AIProvider-openAI"
        case .ollama: "AIProvider-ollama"
        case .siliconFlow: "AIProvider-siliconFlow"
        case .dashScope: "AIProvider-dashScope"
        case .customCompatible: "AIProvider-compatible"
        }
    }

    var displayNameResource: LocalizedStringResource {
        switch self {
        case .openAI: "OpenAI"
        case .ollama: "Ollama（本地）"
        case .siliconFlow: "SiliconFlow（硅基流动）"
        case .dashScope: "阿里云百炼 (DashScope)"
        case .customCompatible: "自定义 OpenAI 兼容"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .ollama: "http://127.0.0.1:11434/v1"
        case .siliconFlow: "https://api.siliconflow.cn/v1"
        case .dashScope: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .customCompatible: ""
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .ollama, .customCompatible: false
        case .openAI, .siliconFlow, .dashScope: true
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .openAI:
            ["text-embedding-3-small", "text-embedding-3-large", "text-embedding-ada-002"]
        case .ollama:
            ["nomic-embed-text", "bge-m3", "mxbai-embed-large", "all-minilm"]
        case .siliconFlow:
            ["BAAI/bge-m3", "BAAI/bge-large-zh-v1.5", "BAAI/bge-large-en-v1.5", "Pro/BAAI/bge-m3"]
        case .dashScope:
            ["text-embedding-v3", "text-embedding-v2"]
        case .customCompatible:
            ["bge-m3", "text-embedding-3-small", "nomic-embed-text"]
        }
    }

    func supportsDynamicDimensions(model: String) -> Bool {
        let lower = model.lowercased()
        return lower.contains("text-embedding-3") || lower.contains("text-embedding-v3")
    }
}

struct AIEmbeddingConfiguration: Codable, Equatable, Sendable {
    var credentialID: UUID = UUID()
    var provider: AIEmbeddingProvider = .openAI
    var endpoint: String = AIEmbeddingProvider.openAI.defaultBaseURL
    var model: String = "text-embedding-3-small"
    var hasKey: Bool = false

    init(
        credentialID: UUID = UUID(),
        provider: AIEmbeddingProvider = .openAI,
        endpoint: String? = nil,
        model: String? = nil,
        hasKey: Bool = false
    ) {
        self.credentialID = credentialID
        self.provider = provider
        self.endpoint = endpoint ?? provider.defaultBaseURL
        self.model = model ?? (provider.suggestedModels.first ?? "text-embedding-3-small")
        self.hasKey = hasKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProvider = try c.decodeIfPresent(AIEmbeddingProvider.self, forKey: .provider) ?? .openAI
        provider = decodedProvider
        credentialID = try c.decodeIfPresent(UUID.self, forKey: .credentialID) ?? UUID()
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? decodedProvider.defaultBaseURL
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? (decodedProvider.suggestedModels.first ?? "text-embedding-3-small")
        hasKey = try c.decodeIfPresent(Bool.self, forKey: .hasKey) ?? false
    }

    var validatedURL: URL? {
        let raw = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return AIEndpoint.validated(raw.isEmpty ? provider.defaultBaseURL : raw)
    }

    var credentialScope: String? {
        validatedURL.map { "embedding.v1\n\(provider.rawValue)\n\($0.absoluteString)" }
    }

    func normalized() throws -> Self {
        var copy = self
        copy.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !copy.model.isEmpty, AIEndpoint.isSafeLabel(copy.model, max: 256) else {
            throw AIServiceError.invalidProfile
        }
        guard let url = copy.validatedURL else {
            throw AIServiceError.invalidEndpoint
        }
        copy.endpoint = url.absoluteString
        return copy
    }
}

@MainActor
final class AIEmbeddingSettingsStore: ObservableObject {
    static let shared = AIEmbeddingSettingsStore()
    static let defaultsKey = "workbench.ai.embedding.v1"

    @Published private(set) var configuration: AIEmbeddingConfiguration
    private let defaults: UserDefaults
    private let vault: any AIServiceVault

    init(defaults: UserDefaults = .standard, vault: any AIServiceVault = AIServiceKeychain()) {
        self.defaults = defaults
        self.vault = vault
        if let data = defaults.data(forKey: Self.defaultsKey),
           data.count <= 32 * 1024,
           let decoded = try? JSONDecoder().decode(AIEmbeddingConfiguration.self, from: data),
           let normalized = try? decoded.normalized() {
            self.configuration = normalized
        } else {
            self.configuration = AIEmbeddingConfiguration()
        }
    }

    var isConfigured: Bool {
        guard configuration.validatedURL != nil,
              !configuration.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if configuration.provider.requiresAPIKey && !configuration.hasKey {
            return false
        }
        return true
    }

    @discardableResult
    func save(_ draft: AIEmbeddingConfiguration, proposedKey: String) throws -> AIEmbeddingConfiguration {
        var normalized = try draft.normalized()
        guard let scope = normalized.credentialScope else { throw AIServiceError.invalidEndpoint }
        let oldScope = configuration.credentialScope
        let scopeChanged = oldScope != scope
        let replacingKey = !proposedKey.isEmpty
        if replacingKey && !AIEndpoint.acceptsKey(proposedKey) {
            throw AIServiceError.invalidKey
        }
        normalized.hasKey = replacingKey || (!scopeChanged && configuration.hasKey)
        let encoded = try JSONEncoder().encode(normalized)
        if replacingKey {
            try vault.save(proposedKey, id: normalized.credentialID, scope: scope)
        } else if scopeChanged && configuration.hasKey {
            try vault.remove(id: normalized.credentialID)
        }
        defaults.set(encoded, forKey: Self.defaultsKey)
        configuration = normalized
        return normalized
    }

    @discardableResult
    func clearKey() throws -> AIEmbeddingConfiguration {
        var next = configuration
        next.hasKey = false
        let encoded = try JSONEncoder().encode(next)
        try vault.remove(id: next.credentialID)
        defaults.set(encoded, forKey: Self.defaultsKey)
        configuration = next
        return next
    }

    func resolvedCredentials() async throws -> (config: AIEmbeddingConfiguration, baseURL: URL, apiKey: String?) {
        let cfg = try configuration.normalized()
        guard let baseURL = cfg.validatedURL, let scope = cfg.credentialScope else {
            throw AIServiceError.invalidEndpoint
        }
        var apiKey: String?
        if cfg.hasKey {
            let vault = self.vault
            let credID = cfg.credentialID
            apiKey = try await Task.detached(priority: .userInitiated) {
                try vault.read(id: credID, scope: scope)
            }.value
            if apiKey == nil && cfg.provider.requiresAPIKey {
                throw AIServiceError.noKey
            }
        } else if cfg.provider.requiresAPIKey {
            throw AIServiceError.noKey
        }
        return (cfg, baseURL, apiKey)
    }
}

struct AIEmbeddingSettingsSection: View {
    @Environment(\.locale) private var locale
    @ObservedObject var embeddingStore: AIEmbeddingSettingsStore = .shared
    @State private var draft: AIEmbeddingConfiguration = AIEmbeddingSettingsStore.shared.configuration
    @State private var apiKey = ""
    @State private var statusNote: String?
    @State private var isError = false
    @State private var probing = false
    @State private var confirmClearKey = false

    private func local(_ key: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(key, locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .foregroundStyle(PanelPalette.accent)
                Text("向量 Embedding 独立模型配置（VectorDB 语义检索专用）")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if embeddingStore.isConfigured {
                    Label("已就绪", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PanelPalette.good)
                }
            }
            PanelNote("独立管理向量数据库语义检索的 Embedding 供应商、地址与钥匙串密钥，绝不混用 Anthropic Claude 等对话模型密钥。")

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("供应商").font(.system(size: 11)).foregroundStyle(PanelPalette.muted).frame(width: 68, alignment: .leading)
                    WorkbenchDropdown(
                        label: local("Embedding 供应商"),
                        selection: Binding(
                            get: { draft.provider },
                            set: { next in
                                draft.provider = next
                                if !next.defaultBaseURL.isEmpty {
                                    draft.endpoint = next.defaultBaseURL
                                }
                                draft.model = next.suggestedModels.first ?? ""
                                apiKey = ""
                                statusNote = nil
                            }
                        ),
                        choices: AIEmbeddingProvider.allCases.map { ($0, local($0.displayNameResource)) }
                    ) {
                        Image(draft.provider.iconAssetName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 17, height: 17)
                            .accessibilityHidden(true)
                    }
                }

                HStack(spacing: 8) {
                    Text("接口基地址").font(.system(size: 11)).foregroundStyle(PanelPalette.muted).frame(width: 68, alignment: .leading)
                    WorkbenchField(
                        label: local("Embedding API 基地址"),
                        text: $draft.endpoint,
                        placeholder: draft.provider.defaultBaseURL.isEmpty ? "https://api.example.com/v1" : draft.provider.defaultBaseURL,
                        icon: "link"
                    )
                }

                HStack(spacing: 8) {
                    Text("模型名称").font(.system(size: 11)).foregroundStyle(PanelPalette.muted).frame(width: 68, alignment: .leading)
                    WorkbenchField(
                        label: local("Embedding 模型名称"),
                        text: $draft.model,
                        placeholder: "text-embedding-3-small / bge-m3 / nomic-embed-text"
                    )
                    WorkbenchMenuButton(label: local("常用模型预设"), items: {
                        draft.provider.suggestedModels.map { preset in
                            WorkbenchPopupItem(preset, checked: draft.model == preset) {
                                draft.model = preset
                            }
                        }
                    }) {
                        HStack(spacing: 4) {
                            Text("常用模型").font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(PanelPalette.accent)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 27)
                        .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 5))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    Text("API 密钥").font(.system(size: 11)).foregroundStyle(PanelPalette.muted).frame(width: 68, alignment: .leading)
                    WorkbenchField(
                        label: local("Embedding API 密钥"),
                        text: $apiKey,
                        placeholder: draft.hasKey && draft.credentialScope == embeddingStore.configuration.credentialScope
                            ? local("已存入本机钥匙串；留空保留")
                            : (draft.provider.requiresAPIKey ? local("输入独立 Embedding API 密钥") : local("本地无鉴权服务可留空")),
                        secure: true,
                        icon: "key"
                    )
                }

                HStack(spacing: 8) {
                    WorkbenchAction("保存 Embedding 配置", primary: true, compact: true) {
                        saveConfiguration()
                    }
                    .disabled(probing || draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    WorkbenchAction(probing ? "正在验证向量…" : "测试向量生成", compact: true) {
                        probeEmbedding()
                    }
                    .disabled(probing || !embeddingStore.isConfigured)

                    if embeddingStore.configuration.hasKey {
                        WorkbenchAction("清除密钥", destructive: true, compact: true) {
                            confirmClearKey = true
                        }
                        .disabled(probing)
                    }
                }

                if let statusNote {
                    Text(verbatim: statusNote)
                        .font(.system(size: 11))
                        .foregroundStyle(isError ? PanelPalette.warning : PanelPalette.good)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
        }
        .onAppear {
            draft = embeddingStore.configuration
        }
        .sheet(isPresented: $confirmClearKey) {
            WorkbenchConfirmSheet(
                title: local("移除独立 Embedding API 密钥？"),
                message: local("密钥会从本机系统钥匙串中移除，Embedding 供应商和模型名称将保留。"),
                confirmTitle: local("移除密钥"),
                destructive: true,
                onConfirm: {
                    confirmClearKey = false
                    do {
                        draft = try embeddingStore.clearKey()
                        apiKey = ""
                        isError = false
                        statusNote = local("已移除独立 Embedding 密钥。")
                    } catch {
                        isError = true
                        statusNote = local("无法访问钥匙串移除密钥。")
                    }
                },
                onCancel: { confirmClearKey = false }
            )
        }
    }

    private func saveConfiguration() {
        do {
            draft = try embeddingStore.save(draft, proposedKey: apiKey)
            apiKey = ""
            isError = false
            statusNote = local("已保存 Embedding 配置：\(draft.provider.rawValue) · \(draft.model)")
        } catch let err as AIServiceError {
            isError = true
            statusNote = WorkbenchLocalization.string(err.label, locale: locale)
        } catch {
            isError = true
            statusNote = error.localizedDescription
        }
    }

    private func probeEmbedding() {
        guard !probing else { return }
        probing = true
        statusNote = nil
        Task { @MainActor in
            defer { probing = false }
            do {
                let vec = try await VectorEmbeddingService.embedWithDedicatedConfig(
                    "FastShell embedding probe",
                    targetDimensions: nil
                )
                isError = false
                statusNote = local("测试成功：返回 \(vec.count) 维浮点向量（首项 \(String(format: "%.4f", vec.first ?? 0))）。")
            } catch {
                isError = true
                statusNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}
