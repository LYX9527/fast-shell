import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum VectorDBJSONLCoder {
    static let maxImportFileBytes = 64 * 1024 * 1024

    static func encodeRows(_ rows: [VectorEntityRow]) -> Data {
        var output = Data()
        for row in rows {
            var dict: [String: Any] = [:]
            for (k, v) in row.fields {
                dict[k] = v.foundationObject
            }
            if dict.isEmpty,
               let rawObj = (try? JSONSerialization.jsonObject(with: Data(row.rawJSON.utf8))) as? [String: Any] {
                dict = rawObj
            }
            guard JSONSerialization.isValidJSONObject(dict),
                  let lineData = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                continue
            }
            output.append(lineData)
            output.append(0x0A)
        }
        return output
    }

    static func parseJSONLOrJSONArray(_ data: Data, detail: VectorCollectionDetail?) throws -> [[String: VectorJSONValue]] {
        guard !data.isEmpty, data.count <= maxImportFileBytes else {
            throw VectorDBError(WorkbenchLocalization.string("JSONL 导入文件为空或超过 64 MiB 上限。"))
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw VectorDBError(WorkbenchLocalization.string("导入文件不是有效的 UTF-8 编码。"))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("导入文件内容为空。"))
        }

        let rows: [[String: VectorJSONValue]]
        if trimmed.hasPrefix("[") {
            rows = try VectorInputParser.parseInsertJSON(trimmed)
        } else {
            var parsed: [[String: VectorJSONValue]] = []
            let lines = trimmed.components(separatedBy: .newlines)
            for (idx, rawLine) in lines.enumerated() {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
                    throw VectorDBError(WorkbenchLocalization.string("JSONL 第 \(idx + 1) 行不是有效的 JSON 对象。"))
                }
                parsed.append(obj.mapValues(VectorJSONValue.init(foundation:)))
                if parsed.count > 20_000 {
                    throw VectorDBError(WorkbenchLocalization.string("单次 JSONL 批量导入最多支持 20,000 条记录。"))
                }
            }
            rows = parsed
        }

        guard !rows.isEmpty else {
            throw VectorDBError(WorkbenchLocalization.string("未在文件中解析到任何可导入的记录。"))
        }

        if let detail {
            for vecField in detail.vectorFields {
                guard let expectedDim = vecField.dimension, expectedDim > 0 else { continue }
                for (rIdx, row) in rows.enumerated() {
                    if let val = row[vecField.name], let arr = val.arrayValue {
                        if arr.count != expectedDim {
                            throw VectorDBError(
                                WorkbenchLocalization.string("第 \(rIdx + 1) 行的向量字段「\(vecField.name)」维度为 \(arr.count)D，与 Collection 定义的 \(expectedDim)D 不匹配。")
                            )
                        }
                    }
                }
            }
        }

        return rows
    }

    static func extractNumericVector(from entity: VectorEntityRow, preferredField: String?, detail: VectorCollectionDetail?) -> (field: String, values: [Double])? {
        var candidateNames: [String] = []
        if let preferredField, !preferredField.isEmpty {
            candidateNames.append(preferredField)
        }
        if let detail {
            for vf in detail.vectorFields where !candidateNames.contains(vf.name) {
                candidateNames.append(vf.name)
            }
        }
        for fallback in ["vector", "embedding", "embeddings", "values", "$vector"] where !candidateNames.contains(fallback) {
            candidateNames.append(fallback)
        }
        for key in entity.fields.keys.sorted() where !candidateNames.contains(key) {
            candidateNames.append(key)
        }

        for name in candidateNames {
            if let value = entity.fields[name], let nums = doubleVector(from: value) {
                return (name, nums)
            }
        }

        // Also inspect rawJSON in case vector was nested in payload/vectors object
        if let rawObj = (try? JSONSerialization.jsonObject(with: Data(entity.rawJSON.utf8))) as? [String: Any] {
            for key in ["vector", "vectors", "embedding", "values"] {
                if let arr = rawObj[key] as? [NSNumber], arr.count >= 2 {
                    return (preferredField ?? key, arr.map(\.doubleValue))
                }
                if let map = rawObj[key] as? [String: Any] {
                    for (subKey, subVal) in map {
                        if let arr = subVal as? [NSNumber], arr.count >= 2 {
                            return (subKey, arr.map(\.doubleValue))
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func doubleVector(from val: VectorJSONValue) -> [Double]? {
        if let arr = val.arrayValue, arr.count >= 2 {
            let doubles = arr.compactMap(\.doubleValue)
            if doubles.count == arr.count {
                return doubles
            }
        }
        if case let .string(str) = val {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]"),
               let arr = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [NSNumber],
               arr.count >= 2 {
                return arr.map(\.doubleValue)
            }
        }
        return nil
    }
}

extension VectorDBSessionModel {
    /// Reuses an inspected/selected row's existing vector directly to open or run a similarity search
    /// without invoking any external Embedding API.
    func findSimilar(
        from entity: VectorEntityRow,
        in database: String,
        collection: String,
        preferredVectorField: String? = nil
    ) {
        guard connected, operation == nil, let client = activeClient else { return }
        let key = VectorCollectionKey(database: database, name: collection)
        let cachedDetail = collectionDetails[key]

        if let extracted = VectorDBJSONLCoder.extractNumericVector(
            from: entity,
            preferredField: preferredVectorField,
            detail: cachedDetail
        ) {
            openAndRunDirectVectorSearch(
                database: database,
                collection: collection,
                vectorField: extracted.field,
                vector: extracted.values
            )
            return
        }

        // If browse page had `includeVectors == false`, fetch with `includeVectors = true` to locate this entity's vector
        work("正在读取记录向量并检索相似项") {
            let detail: VectorCollectionDetail
            if let cachedDetail {
                detail = cachedDetail
            } else {
                detail = try await client.readDetail(.init(database: database, name: collection))
                try Task.checkCancellation()
                self.collectionDetails[key] = detail
            }

            var req = VectorBrowseRequest(filter: "", limit: 50, offset: 0, cursor: nil, includeVectors: true)
            if let pkField = detail.primaryKeyField, let pkVal = entity.primaryKeyValue {
                switch pkVal {
                case let .int64(n): req.filter = "\(pkField.name) == \(n)"
                case let .uint64(n): req.filter = "\(pkField.name) == \(n)"
                case let .string(s):
                    let escaped = s.replacingOccurrences(of: "\"", with: "\\\"")
                    req.filter = "\(pkField.name) == \"\(escaped)\""
                }
                req.limit = 5
            }

            var locatedRow: VectorEntityRow?
            if !req.filter.isEmpty,
               let singleRes = try? await client.executeQuery(.browse(collection: collection, database: database, request: req, detail: detail)) {
                locatedRow = singleRes.rows.first(where: { $0.id == entity.id }) ?? singleRes.rows.first
            }
            if locatedRow == nil {
                let fallbackReq = VectorBrowseRequest(filter: "", limit: 100, offset: 0, cursor: nil, includeVectors: true)
                let pageRes = try await client.executeQuery(.browse(collection: collection, database: database, request: fallbackReq, detail: detail))
                locatedRow = pageRes.rows.first(where: { $0.id == entity.id })
            }

            guard let rowWithVec = locatedRow,
                  let extracted = VectorDBJSONLCoder.extractNumericVector(
                      from: rowWithVec,
                      preferredField: preferredVectorField,
                      detail: detail
                  ) else {
                throw VectorDBError(WorkbenchLocalization.string("未能从该记录中读取到向量数组。请先勾选「向量列」刷新后再试。"))
            }

            let targetField = detail.vectorFields.contains(where: { $0.name == extracted.field })
                ? extracted.field
                : (detail.vectorFields.first?.name ?? extracted.field)
            let formatted = "[" + extracted.values.map { String(format: "%.6f", $0) }.joined(separator: ", ") + "]"

            var searchReq = VectorSearchRequest()
            searchReq.collection = collection
            searchReq.vectorField = targetField
            searchReq.vectorText = formatted
            searchReq.limit = 20
            let result = try await client.executeQuery(.search(database: database, request: searchReq, detail: detail))
            try Task.checkCancellation()

            self.presentDirectSearchResult(
                database: database,
                request: searchReq,
                result: result
            )
            self.notice = WorkbenchLocalization.string("已直接复用记录「\(entity.id)」的 \(extracted.values.count)D 向量完成相似检索（零 Embedding API 调用）。")
        }
    }

    private func openAndRunDirectVectorSearch(
        database: String,
        collection: String,
        vectorField: String,
        vector: [Double]
    ) {
        let key = VectorCollectionKey(database: database, name: collection)
        let detail = collectionDetails[key]
        let resolvedField: String
        if let detail, !detail.vectorFields.isEmpty {
            resolvedField = detail.vectorFields.contains(where: { $0.name == vectorField })
                ? vectorField
                : (detail.vectorFields.first?.name ?? vectorField)
        } else {
            resolvedField = vectorField
        }
        let formatted = "[" + vector.map { String(format: "%.6f", $0) }.joined(separator: ", ") + "]"

        if let activeID = activeDocumentID,
           let activeDoc = documents.first(where: { $0.id == activeID && $0.database == database }),
           case .search = activeDoc.content {
            updateSearchRequest(activeID) { req in
                req.collection = collection
                req.vectorField = resolvedField
                req.vectorText = formatted
            }
            runSearch(activeID)
            return
        }

        createSearch(in: database, collection: collection)
        if let newID = activeDocumentID {
            updateSearchRequest(newID) { req in
                req.collection = collection
                req.vectorField = resolvedField
                req.vectorText = formatted
            }
            runSearch(newID)
        }
    }

    func exportCollectionJSONL(collection: String, in database: String, locale: Locale = .current) {
        guard connected, operation == nil, let client = activeClient else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json, .plainText]
        panel.nameFieldStringValue = "\(collection).jsonl"
        panel.title = WorkbenchLocalization.string("导出 Collection 为 JSONL（含向量与标量）", locale: locale)
        guard panel.runModal() == .OK, let targetURL = panel.url else { return }

        let key = VectorCollectionKey(database: database, name: collection)
        work("正在批量导出 Collection JSONL") {
            let detail: VectorCollectionDetail
            if let cached = self.collectionDetails[key] {
                detail = cached
            } else {
                detail = try await client.readDetail(.init(database: database, name: collection))
                try Task.checkCancellation()
                self.collectionDetails[key] = detail
            }

            var allRows: [VectorEntityRow] = []
            var offset = 0
            var cursor: VectorPrimaryKey? = nil
            let pageSize = 200
            for _ in 0..<50 {
                try Task.checkCancellation()
                let req = VectorBrowseRequest(filter: "", limit: pageSize, offset: offset, cursor: cursor, includeVectors: true)
                let res = try await client.executeQuery(.browse(collection: collection, database: database, request: req, detail: detail))
                allRows.append(contentsOf: res.rows)
                if !res.hasMore || res.rows.isEmpty { break }
                if let nextCur = res.nextCursor, nextCur != cursor {
                    cursor = nextCur
                } else {
                    offset += res.rows.count
                }
            }

            let jsonlData = VectorDBJSONLCoder.encodeRows(allRows)
            try jsonlData.write(to: targetURL, options: .atomic)
            self.notice = WorkbenchLocalization.string("已导出 \(allRows.count) 条记录到 \(targetURL.lastPathComponent)。")
        }
    }

    func importCollectionJSONL(collection: String, in database: String, refreshDocumentID: UUID?, locale: Locale = .current) {
        guard connected, operation == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText, .item]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = WorkbenchLocalization.string("选择 JSONL 或 JSON 数组文件批量导入", locale: locale)
        guard panel.runModal() == .OK, let sourceURL = panel.url else { return }

        let key = VectorCollectionKey(database: database, name: collection)
        work("正在批量导入 JSONL") {
            guard let client = self.activeClient else { return }
            let detail: VectorCollectionDetail
            if let cached = self.collectionDetails[key] {
                detail = cached
            } else {
                detail = try await client.readDetail(.init(database: database, name: collection))
                try Task.checkCancellation()
                self.collectionDetails[key] = detail
            }

            let rawData = try Data(contentsOf: sourceURL)
            let rows = try VectorDBJSONLCoder.parseJSONLOrJSONArray(rawData, detail: detail)
            var totalInserted = 0
            let batchSize = 100
            for start in stride(from: 0, to: rows.count, by: batchSize) {
                try Task.checkCancellation()
                let slice = Array(rows[start..<min(start + batchSize, rows.count)])
                let count = try await client.performOperation(.insert(.init(database: database, name: collection), rows: slice, detail: detail)) ?? slice.count
                totalInserted += count
            }

            if let id = refreshDocumentID,
               let doc = self.documents.first(where: { $0.id == id }),
               case let .collection(col) = doc.content,
               let refreshed = try? await client.executeQuery(.browse(collection: collection, database: database, request: col.request, detail: detail)) {
                self.update(id) { content in
                    var updated = col
                    updated.result = refreshed
                    updated.selectedRows = []
                    content = .collection(updated)
                }
            }
            self.notice = WorkbenchLocalization.string("已从 \(sourceURL.lastPathComponent) 批量写入 \(totalInserted) 条记录。")
        }
    }
}
