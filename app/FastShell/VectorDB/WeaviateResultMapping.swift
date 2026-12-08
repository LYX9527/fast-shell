import Foundation
import WorkbenchCore

/// Maps Weaviate REST objects and GraphQL hits to shared vector rows and grid results.
enum WeaviateResultMapping {
    static func buildRESTResult(objects: [VectorJSONValue], detail: VectorCollectionDetail?,
                                includeVectors: Bool, requestedLimit: Int,
                                latencyMs: Int, preview: String) -> VectorQueryResult {
        var orderedColumns: [String] = ["id"]
        var seen: Set<String> = ["id"]
        if let detail {
            for field in detail.scalarFields where !field.isPrimary {
                if seen.insert(field.name).inserted { orderedColumns.append(field.name) }
            }
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(objects.count)
        var extraCols: [String] = []
        var hasVector = false

        for (idx, item) in objects.enumerated() {
            guard let obj = item.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            let idStr = obj["id"]?.stringValue
            if let idStr { flat["id"] = .string(idStr) }

            if let props = obj["properties"]?.objectValue {
                for key in props.keys.sorted() {
                    if let v = props[key] {
                        let col = key == "id" ? "properties.id" : key
                        flat[col] = v
                        if seen.insert(col).inserted { extraCols.append(col) }
                    }
                }
            }
            if includeVectors {
                if let vectors = obj["vectors"], vectors != .null {
                    flat["vectors"] = vectors
                    hasVector = true
                } else if let vector = obj["vector"], vector != .null {
                    flat["vector"] = vector
                    hasVector = true
                }
            }

            let pk = idStr.map(VectorPrimaryKey.string)
            entityRows.append(VectorEntityRow(
                id: pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)",
                primaryKeyValue: pk,
                distance: nil,
                fields: flat,
                rawJSON: item.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: extraCols)
        if hasVector {
            if entityRows.contains(where: { $0.fields["vectors"] != nil }) && seen.insert("vectors").inserted {
                orderedColumns.append("vectors")
            } else if entityRows.contains(where: { $0.fields["vector"] != nil }) && seen.insert("vector").inserted {
                orderedColumns.append("vector")
            }
        }
        if !entityRows.isEmpty {
            orderedColumns = orderedColumns.filter { col in
                entityRows.contains(where: { $0.fields[col] != nil })
            }
        }

        return makeQueryResult(columns: orderedColumns, rows: entityRows, requestedLimit: requestedLimit,
                               latencyMs: latencyMs, preview: preview)
    }

    static func buildGraphQLResult(items: [VectorJSONValue], detail: VectorCollectionDetail?,
                                   includeDistance: Bool, includeVectors: Bool,
                                   requestedLimit: Int, latencyMs: Int, preview: String) -> VectorQueryResult {
        var orderedColumns: [String] = ["id"]
        var seen: Set<String> = ["id"]
        if includeDistance {
            orderedColumns.append("distance")
            seen.insert("distance")
        }
        if let detail {
            for field in detail.scalarFields where !field.isPrimary {
                if seen.insert(field.name).inserted { orderedColumns.append(field.name) }
            }
        }

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(items.count)
        var extraCols: [String] = []
        var hasVector = false

        for (idx, item) in items.enumerated() {
            guard let obj = item.objectValue else { continue }
            var flat: [String: VectorJSONValue] = [:]
            let additional = obj["_additional"]?.objectValue
            let idStr = additional?["id"]?.stringValue
            if let idStr { flat["id"] = .string(idStr) }

            let dist = additional?["distance"]?.doubleValue
            if includeDistance, let distVal = additional?["distance"] {
                flat["distance"] = distVal
            }
            if includeDistance, let certVal = additional?["certainty"], certVal != .null {
                flat["certainty"] = certVal
                if seen.insert("certainty").inserted { extraCols.append("certainty") }
            }

            for key in obj.keys.sorted() where key != "_additional" {
                if let v = obj[key] {
                    flat[key] = v
                    if seen.insert(key).inserted { extraCols.append(key) }
                }
            }
            if includeVectors {
                if let vectors = additional?["vectors"], vectors != .null {
                    flat["vectors"] = vectors
                    hasVector = true
                } else if let vector = additional?["vector"], vector != .null {
                    flat["vector"] = vector
                    hasVector = true
                }
            }

            let pk = idStr.map(VectorPrimaryKey.string)
            entityRows.append(VectorEntityRow(
                id: pk.map { "\($0.display)#\(idx)" } ?? "row-\(idx)",
                primaryKeyValue: pk,
                distance: dist,
                fields: flat,
                rawJSON: item.prettyJSON()
            ))
        }

        orderedColumns.append(contentsOf: extraCols)
        if hasVector {
            if entityRows.contains(where: { $0.fields["vectors"] != nil }) && seen.insert("vectors").inserted {
                orderedColumns.append("vectors")
            } else if entityRows.contains(where: { $0.fields["vector"] != nil }) && seen.insert("vector").inserted {
                orderedColumns.append("vector")
            }
        }
        if !entityRows.isEmpty {
            orderedColumns = orderedColumns.filter { col in
                entityRows.contains(where: { $0.fields[col] != nil })
            }
        }

        return makeQueryResult(columns: orderedColumns, rows: entityRows, requestedLimit: requestedLimit,
                               latencyMs: latencyMs, preview: preview)
    }

    private static func makeQueryResult(columns: [String], rows: [VectorEntityRow],
                                        requestedLimit: Int, latencyMs: Int, preview: String) -> VectorQueryResult {
        let gridRows: [[TabularCell]] = rows.map { row in
            columns.map { col in
                guard let value = row.fields[col] else { return TabularCell(kind: .null, value: "") }
                if (col == "distance" || col == "certainty"), let d = value.doubleValue {
                    return TabularCell(kind: .number, value: String(format: "%.6f", d))
                }
                return value.toGridCell()
            }
        }
        let gridResult = TabularResult(
            columns: columns,
            rows: gridRows,
            truncated: rows.count >= requestedLimit,
            updates: -1
        )
        return VectorQueryResult(
            columns: columns,
            rows: rows,
            gridResult: gridResult,
            hasMore: rows.count >= requestedLimit,
            nextCursor: nil,
            latencyMs: latencyMs,
            requestPreview: preview
        )
    }
}
