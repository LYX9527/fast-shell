import Foundation

/// Converts natural language search text into float embedding vectors via the dedicated
/// `AIEmbeddingSettingsStore` (OpenAI, Ollama, SiliconFlow, DashScope, Custom OpenAI-Compatible),
/// NEVER leaking Anthropic Claude keys to OpenAI endpoints, and validating target Collection dimensions.
enum VectorEmbeddingService {
    static let defaultModelKey = "workbench.vectordb.embeddingModel"

    @MainActor
    static func embedWithDedicatedConfig(
        _ queryText: String,
        modelOverride: String? = nil,
        targetDimensions: Int? = nil
    ) async throws -> [Double] {
        let cleanQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请输入自然语言检索内容。"))
        }
        let resolved = try await AIEmbeddingSettingsStore.shared.resolvedCredentials()
        let trimmedOverride = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelName = trimmedOverride.isEmpty ? resolved.config.model : trimmedOverride

        let vector = try await callOpenAICompatibleEmbeddings(
            baseURL: resolved.baseURL,
            apiKey: resolved.apiKey,
            modelName: modelName,
            query: cleanQuery,
            requestDimensions: resolved.config.provider.supportsDynamicDimensions(model: modelName) ? targetDimensions : nil
        )
        try validateDimensionAlignment(vector: vector, expectedDimension: targetDimensions, modelName: modelName)
        return vector
    }

    @MainActor
    static func embedText(
        _ queryText: String,
        serviceProfileID: UUID? = nil,
        embeddingModel: String = "",
        targetDimensions: Int? = nil
    ) async throws -> [Double] {
        let cleanQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("请输入自然语言检索内容。"))
        }

        // 1. Prefer dedicated Embedding configuration whenever no explicit non-Anthropic AI profile is forced
        let embeddingStore = AIEmbeddingSettingsStore.shared
        if serviceProfileID == nil && embeddingStore.isConfigured {
            return try await embedWithDedicatedConfig(
                cleanQuery,
                modelOverride: embeddingModel,
                targetDimensions: targetDimensions
            )
        }

        // 2. If user explicitly picked a chat AI profile, reject Anthropic immediately (never send Claude keys to /embeddings!)
        let store = AIServiceStore.shared
        if let explicitID = serviceProfileID,
           let aiProfile = store.profiles.first(where: { $0.id == explicitID }) {
            if aiProfile.provider == .anthropic {
                if embeddingStore.isConfigured {
                    return try await embedWithDedicatedConfig(
                        cleanQuery,
                        modelOverride: embeddingModel,
                        targetDimensions: targetDimensions
                    )
                }
                throw VectorDBError(WorkbenchLocalization.string("Anthropic Claude 不提供 /embeddings 向量接口。请在「设置 → AI」下方的「向量 Embedding 独立模型配置」中配置 OpenAI / Ollama / SiliconFlow / 百炼。"))
            }

            let client = try await store.client(for: explicitID)
            let modelName = embeddingModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? suggestedEmbeddingModel(for: aiProfile)
                : embeddingModel.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(modelName, forKey: defaultModelKey)

            let vector: [Double]
            if aiProfile.provider == .gemini {
                vector = try await callGeminiEmbeddings(
                    baseURL: client.base,
                    apiKey: client.key,
                    modelName: modelName,
                    query: cleanQuery,
                    targetDimensions: targetDimensions
                )
            } else {
                let sendDim = (modelName.lowercased().contains("text-embedding-3") || modelName.lowercased().contains("text-embedding-v3"))
                    ? targetDimensions : nil
                vector = try await callOpenAICompatibleEmbeddings(
                    baseURL: client.base,
                    apiKey: client.key,
                    modelName: modelName,
                    query: cleanQuery,
                    requestDimensions: sendDim
                )
            }
            try validateDimensionAlignment(vector: vector, expectedDimension: targetDimensions, modelName: modelName)
            return vector
        }

        if embeddingStore.isConfigured {
            return try await embedWithDedicatedConfig(
                cleanQuery,
                modelOverride: embeddingModel,
                targetDimensions: targetDimensions
            )
        }

        throw VectorDBError(WorkbenchLocalization.string("尚未配置向量 Embedding 模型。请先在「设置 → AI → 向量 Embedding 独立模型配置」中设置供应商（OpenAI / Ollama / SiliconFlow / 百炼）与密钥。"))
    }

    static func validateDimensionAlignment(vector: [Double], expectedDimension: Int?, modelName: String) throws {
        guard let expected = expectedDimension, expected > 0 else { return }
        if vector.count != expected {
            throw VectorDBError(
                WorkbenchLocalization.string("Embedding 模型「\(modelName)」返回了 \(vector.count) 维向量，但目标 Collection 字段要求 \(expected) 维。请更换匹配的 Embedding 模型或调整字段维度。")
            )
        }
    }

    private static func callOpenAICompatibleEmbeddings(
        baseURL: URL,
        apiKey: String?,
        modelName: String,
        query: String,
        requestDimensions: Int?
    ) async throws -> [Double] {
        let ephemeral = URLSessionConfiguration.ephemeral
        ephemeral.timeoutIntervalForRequest = 25
        ephemeral.httpShouldSetCookies = false
        let urlSession = URLSession(configuration: ephemeral)
        defer { urlSession.invalidateAndCancel() }

        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let currentPath = comps?.path ?? ""
        if !currentPath.hasSuffix("/embeddings") {
            comps?.path = currentPath + "/embeddings"
        }
        guard let url = comps?.url else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Embedding API 接口地址。"))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        var body: [String: Any] = [
            "model": modelName,
            "input": query
        ]
        if let requestDimensions, requestDimensions > 0 {
            body["dimensions"] = requestDimensions
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await urlSession.data(for: req)
        try verifyHTTP(response: response, data: data)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]],
              let first = list.first,
              let vals = first["embedding"] as? [NSNumber], !vals.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("Embedding API 未返回有效的 data[0].embedding 向量数组。"))
        }
        return vals.map(\.doubleValue)
    }

    private static func callGeminiEmbeddings(
        baseURL: URL,
        apiKey: String?,
        modelName: String,
        query: String,
        targetDimensions: Int?
    ) async throws -> [Double] {
        let ephemeral = URLSessionConfiguration.ephemeral
        ephemeral.timeoutIntervalForRequest = 25
        ephemeral.httpShouldSetCookies = false
        let urlSession = URLSession(configuration: ephemeral)
        defer { urlSession.invalidateAndCancel() }

        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let cleanModel = modelName.hasPrefix("models/") ? modelName : "models/\(modelName)"
        comps?.path += "/\(cleanModel):embedContent"
        guard let url = comps?.url else {
            throw VectorDBError(WorkbenchLocalization.string("无效的 Gemini Embedding 接口地址。"))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey, !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
        var body: [String: Any] = [
            "model": cleanModel,
            "content": ["parts": [["text": query]]]
        ]
        if let targetDimensions, targetDimensions > 0 {
            body["outputDimensionality"] = targetDimensions
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await urlSession.data(for: req)
        try verifyHTTP(response: response, data: data)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let emb = root["embedding"] as? [String: Any],
              let vals = emb["values"] as? [NSNumber], !vals.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("Gemini Embedding 接口未返回有效的向量数组。"))
        }
        return vals.map(\.doubleValue)
    }

    @MainActor
    static func suggestedEmbeddingModel(for profile: AIServiceProfile? = nil) -> String {
        let dedicated = AIEmbeddingSettingsStore.shared.configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dedicated.isEmpty {
            return dedicated
        }
        if let saved = UserDefaults.standard.string(forKey: defaultModelKey), !saved.isEmpty {
            return saved
        }
        if profile?.provider == .gemini {
            return "text-embedding-004"
        }
        return "text-embedding-3-small"
    }

    private static func verifyHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw VectorDBError(WorkbenchLocalization.string("Embedding 服务无响应。"))
        }
        guard (200...299).contains(http.statusCode) else {
            let preview = String(decoding: data.prefix(320), as: UTF8.self)
            throw VectorDBError("Embedding HTTP \(http.statusCode): \(preview)")
        }
    }
}
