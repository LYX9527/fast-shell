import SwiftUI

// MARK: - Quick Create Collection Sheet

struct VectorCreateCollectionSheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let engine: VectorDBEngine
    let database: String
    let create: (VectorCreateCollectionRequest) async throws -> Void

    @State private var name = ""
    @State private var dimension = "1536"
    @State private var metricType: String
    @State private var primaryField = "id"
    @State private var vectorField: String
    @State private var idType = "Int64"
    @State private var autoID = true
    @State private var dynamicField = true
    @State private var busy = false
    @State private var error: String?

    init(engine: VectorDBEngine, database: String, create: @escaping (VectorCreateCollectionRequest) async throws -> Void) {
        self.engine = engine
        self.database = database
        self.create = create
        _metricType = State(initialValue: engine.metricChoices.first?.0 ?? "COSINE")
        _vectorField = State(initialValue: engine == .milvus ? "vector" : (engine == .pgvector || engine == .elasticsearch) ? "embedding" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(engine.supportsDatabases ? "新建 Collection（\(database)）" : engine == .elasticsearch ? "新建 Elasticsearch 索引" : "新建 \(engine.title) Collection")
                .font(.system(size: 15, weight: .semibold))
            Text(engine == .milvus
                 ? "使用 Milvus 快速建表接口，自动创建主键、向量字段及默认索引。"
                 : engine == .qdrant
                     ? "通过 Qdrant REST 接口创建 Collection，并配置向量维度与距离度量。"
                     : engine == .pgvector
                         ? "自动启用 pgvector 扩展，创建含主键、content、metadata JSONB 与向量列的表并建立 HNSW 索引。"
                         : engine == .elasticsearch
                             ? "创建含 dense_vector、text 与 metadata 映射的 Elasticsearch 索引（名称需为小写）。"
                             : "通过 Weaviate Schema 接口创建 Collection（向量维度在首次写入时自动推断）。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            VStack(spacing: 8) {
                row("名称") {
                    WorkbenchField(label: WorkbenchLocalization.string("Collection 名称", locale: locale), text: $name,
                                   placeholder: engine == .weaviate ? WorkbenchLocalization.string("例如 Article（首字母需大写）", locale: locale) : WorkbenchLocalization.string("例如 documents", locale: locale),
                                   autofocus: true)
                }
                if engine != .weaviate && engine != .chroma && engine != .pinecone {
                    row("向量维度") { WorkbenchField(label: WorkbenchLocalization.string("维度", locale: locale), text: $dimension, placeholder: WorkbenchLocalization.string("例如 1536 / 768 / 1024", locale: locale)) }
                }
                row("距离度量") {
                    WorkbenchDropdown(WorkbenchLocalization.string("距离度量", locale: locale), selection: $metricType, choices: engine.metricChoices.map { ($0, WorkbenchLocalization.string($1, locale: locale)) })
                }
                if engine == .milvus || engine == .pgvector {
                    row("主键字段") { WorkbenchField(label: WorkbenchLocalization.string("主键字段名", locale: locale), text: $primaryField, placeholder: "id") }
                    row("主键类型") {
                        WorkbenchDropdown(WorkbenchLocalization.string("主键类型", locale: locale), selection: $idType, choices: [("Int64", "Int64"), ("VarChar", "VarChar")])
                    }
                    row("向量字段") { WorkbenchField(label: WorkbenchLocalization.string("向量字段名", locale: locale), text: $vectorField, placeholder: engine == .pgvector ? "embedding" : "vector") }
                    row(nil) {
                        HStack(spacing: 14) {
                            WorkbenchCheckbox("自动生成主键 (AutoID)", isOn: $autoID, compact: true)
                            if engine == .milvus {
                                WorkbenchCheckbox("启用动态字段", isOn: $dynamicField, compact: true)
                            }
                        }
                    }
                } else if engine == .elasticsearch {
                    row("向量字段") {
                        WorkbenchField(label: WorkbenchLocalization.string("dense_vector 字段名", locale: locale), text: $vectorField, placeholder: "embedding")
                    }
                } else {
                    row("命名向量") {
                        WorkbenchField(label: WorkbenchLocalization.string("命名向量（选填）", locale: locale), text: $vectorField, placeholder: WorkbenchLocalization.string("留空使用默认未命名向量，或填名称如 text", locale: locale))
                    }
                }
            }.font(.system(size: 12)).disabled(busy)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("创建", primary: true, shortcut: .defaultAction, action: submit).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 440)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
    }

    private func row<Content: View>(_ label: LocalizedStringResource?, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label ?? "").fixedSize(horizontal: false, vertical: true).frame(width: 94, alignment: .leading).padding(.top, 6).accessibilityHidden(true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func submit() {
        error = nil
        let dim: Int
        if engine == .weaviate || engine == .chroma || engine == .pinecone {
            dim = 0
        } else {
            guard let parsed = Int(dimension.trimmingCharacters(in: .whitespaces)), (1...32_768).contains(parsed) else {
                error = WorkbenchLocalization.string("请输入有效的向量维度（1 到 32768）。", locale: locale)
                return
            }
            dim = parsed
        }
        let req = VectorCreateCollectionRequest(
            database: database,
            collectionName: name,
            dimension: dim,
            metricType: metricType,
            primaryFieldName: primaryField,
            vectorFieldName: vectorField,
            idType: idType,
            autoID: autoID,
            enableDynamicField: dynamicField
        )
        busy = true
        Task {
            defer { busy = false }
            do {
                try await create(req)
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("创建 Collection 失败。", locale: locale)
            }
        }
    }
}

// MARK: - Insert JSON Entity Sheet

struct VectorInsertEntitySheet: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let engine: VectorDBEngine
    let collection: String
    let database: String
    let detail: VectorCollectionDetail?
    let insert: (String) async throws -> Void

    @State private var jsonText: String
    @State private var busy = false
    @State private var error: String?

    init(engine: VectorDBEngine, collection: String, database: String, detail: VectorCollectionDetail?,
         insert: @escaping (String) async throws -> Void) {
        self.engine = engine
        self.collection = collection
        self.database = database
        self.detail = detail
        self.insert = insert
        _jsonText = State(initialValue: Self.templateJSON(for: detail, engine: engine))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("插入数据到「\(collection)」").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let vec = detail?.vectorFields.first, let dim = vec.dimension {
                    WorkbenchAction("填入随机 \(dim)D 模板", compact: true) {
                        jsonText = Self.templateJSON(for: detail, engine: engine, randomVector: true)
                    }.disabled(busy)
                }
            }
            Text(engine == .qdrant ? "输入 JSON 对象或数组。指定已有 ID 会覆盖对应 Point；省略 ID 则创建新 Point。" : "输入单个 JSON 对象 `{...}` 或对象数组 `[{...}]`。")
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            TextEditor(text: $jsonText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 240)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                .disabled(busy)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("插入", primary: true, action: submit).disabled(busy)
            }
            if busy { WorkbenchActivityLine() }
        }
        .padding(16).frame(width: 520)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(busy)
    }

    private func submit() {
        error = nil
        busy = true
        let payload = jsonText
        Task {
            defer { busy = false }
            do {
                try await insert(payload)
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("插入数据失败。", locale: locale)
            }
        }
    }

    private static func templateJSON(for detail: VectorCollectionDetail?, engine: VectorDBEngine, randomVector: Bool = false) -> String {
        if engine == .chroma {
            let dim = detail?.vectorFields.first?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            return "[\n  {\n    \"id\": \"doc-1\",\n    \"document\": \"sample text\",\n    \"metadata\": { \"source\": \"manual\" },\n    \"embedding\": \(vecStr)\n  }\n]"
        }
        if engine == .pinecone {
            let dim = detail?.vectorFields.first?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            return "[\n  {\n    \"id\": \"vec-1\",\n    \"values\": \(vecStr),\n    \"metadata\": { \"text\": \"sample\" }\n  }\n]"
        }
        if engine == .elasticsearch {
            let firstVec = detail?.vectorFields.first
            let vecName = firstVec?.name ?? "embedding"
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            return "[\n  {\n    \"_id\": \"doc-1\",\n    \"text\": \"sample\",\n    \"\(vecName)\": \(vecStr)\n  }\n]"
        }
        if engine == .weaviate {
            let firstVec = detail?.vectorFields.first
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.1", count: min(dim, 4)).joined(separator: ", "))]"
            let vecLine: String
            if let name = firstVec?.name, name != WeaviateClient.unnamedVectorField {
                vecLine = "    \"vectors\": { \"\(name)\": \(vecStr) }"
            } else {
                vecLine = "    \"vector\": \(vecStr)"
            }
            let propLines = (detail?.scalarFields ?? [])
                .filter { !$0.isPrimary }
                .prefix(4)
                .map { "      \"\($0.name)\": \"\"" }
            let propsBlock = propLines.isEmpty ? "      \"text\": \"sample\"" : propLines.joined(separator: ",\n")
            return "[\n  {\n    \"properties\": {\n\(propsBlock)\n    },\n\(vecLine)\n  }\n]"
        }
        if engine == .qdrant {
            let firstVec = detail?.vectorFields.first
            let dim = firstVec?.dimension ?? 4
            let vecStr = randomVector
                ? VectorInputParser.randomVector(dimension: dim)
                : "[\(Array(repeating: "0.0", count: min(dim, 4)).joined(separator: ", "))]"
            let vectorFieldLine: String
            if let name = firstVec?.name, name != QdrantClient.unnamedVectorField {
                vectorFieldLine = "    \"vector\": { \"\(name)\": \(vecStr) }"
            } else {
                vectorFieldLine = "    \"vector\": \(vecStr)"
            }
            return "[\n  {\n\(vectorFieldLine),\n    \"payload\": {\n      \"text\": \"sample\"\n    }\n  }\n]"
        }
        guard let detail, !detail.fields.isEmpty else {
            return "[\n  {\n    \"vector\": [0.1, 0.2, 0.3],\n    \"text\": \"sample\"\n  }\n]"
        }
        var lines: [String] = []
        for field in detail.fields {
            if field.isPrimary && field.autoID { continue }
            if field.isVector {
                let dim = field.dimension ?? 4
                let vec: String
                if randomVector {
                    vec = VectorInputParser.randomVector(dimension: dim)
                } else {
                    let preview = Array(repeating: "0.0", count: min(dim, 4)).joined(separator: ", ")
                    vec = dim <= 4 ? "[\(preview)]" : "[\(preview)]"
                }
                lines.append("    \"\(field.name)\": \(vec)")
            } else if field.dataType.lowercased().contains("int") {
                lines.append("    \"\(field.name)\": 1")
            } else if field.dataType.lowercased().contains("float") || field.dataType.lowercased().contains("double") {
                lines.append("    \"\(field.name)\": 0.0")
            } else if field.dataType.lowercased().contains("bool") {
                lines.append("    \"\(field.name)\": true")
            } else if field.dataType.lowercased().contains("json") {
                lines.append("    \"\(field.name)\": {}")
            } else {
                lines.append("    \"\(field.name)\": \"\"")
            }
        }
        return "[\n  {\n\(lines.joined(separator: ",\n"))\n  }\n]"
    }
}
