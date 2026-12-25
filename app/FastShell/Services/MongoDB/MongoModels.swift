import Foundation

enum MongoClientError: LocalizedError, Sendable {
    case pluginMissing
    case transport(String)
    case server(code: String, serverCode: Int64?, message: String)
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .pluginMissing:
            return WorkbenchLocalization.string("未检测到已签名的 MongoDB 插件 (mongo.fsplugin)，请先安装或导入插件。")
        case let .transport(detail):
            return detail.isEmpty
                ? WorkbenchLocalization.string("MongoDB 插件进程通信中断，请重新连接。")
                : detail
        case let .server(_, serverCode, message):
            if let serverCode, serverCode != 0 {
                return "\(message) (#\(serverCode))"
            }
            return message
        case let .invalidJSON(detail):
            return detail
        }
    }
}

struct MongoServerStatus: Equatable, Sendable {
    var version: String = ""
    var topology: String = "Standalone"
    var setName: String = ""
    var host: String = ""
    var isWritablePrimary: Bool = true
    var uptimeSeconds: Int64 = 0
    var currentConnections: Int64 = 0
    var availableConnections: Int64 = 0
    var residentMemoryMB: Int64 = 0

    static func parse(_ dict: [String: Any]) -> MongoServerStatus {
        let conns = dict["connections"] as? [String: Any]
        let mem = dict["memory"] as? [String: Any]
        return MongoServerStatus(
            version: (dict["version"] as? String) ?? "",
            topology: (dict["topology"] as? String) ?? "Standalone",
            setName: (dict["setName"] as? String) ?? "",
            host: (dict["host"] as? String) ?? "",
            isWritablePrimary: (dict["isWritablePrimary"] as? Bool) ?? true,
            uptimeSeconds: MongoJSONHelper.int64(dict["uptimeSeconds"]),
            currentConnections: MongoJSONHelper.int64(conns?["current"]),
            availableConnections: MongoJSONHelper.int64(conns?["available"]),
            residentMemoryMB: MongoJSONHelper.int64(mem?["residentMb"])
        )
    }
}

struct MongoDatabaseSummary: Identifiable, Equatable, Sendable {
    let name: String
    let sizeOnDisk: Int64
    let empty: Bool

    var id: String { name }

    var formattedSize: String {
        MongoJSONHelper.formatBytes(sizeOnDisk)
    }
}

struct MongoCollectionSummary: Identifiable, Equatable, Sendable {
    let db: String
    let name: String
    let type: String
    let count: Int64
    let size: Int64
    let avgObjSize: Int64
    let storageSize: Int64
    let nindexes: Int64

    var id: String { "\(db).\(name)" }

    var formattedStorageSize: String {
        MongoJSONHelper.formatBytes(storageSize > 0 ? storageSize : size)
    }
}

struct MongoDocumentTreeNode: Identifiable, Equatable, Sendable {
    let id: String
    let key: String
    let typeBadge: String
    let valuePreview: String
    let children: [MongoDocumentTreeNode]
}

struct MongoDocumentRow: Identifiable, Equatable, Sendable {
    let id: String
    let idDisplay: String
    let idRawJSON: String
    let prettyJSON: String
    let compactJSON: String
    let flattenedCells: [String: String]
    let treeNodes: [MongoDocumentTreeNode]
}

struct MongoAggregateStageDraft: Identifiable, Equatable, Sendable {
    var id = UUID()
    var operatorName: String
    var bodyJSON: String
    var enabled: Bool = true

    static let supportedOperators: [String] = [
        "$match", "$project", "$group", "$sort", "$limit", "$skip", "$unwind", "$lookup", "$addFields", "$count"
    ]

    static func template(for op: String) -> String {
        switch op {
        case "$match": return "{\n  \"status\": \"active\"\n}"
        case "$project": return "{\n  \"_id\": 1,\n  \"name\": 1,\n  \"createdAt\": 1\n}"
        case "$group": return "{\n  \"_id\": \"$status\",\n  \"count\": { \"$sum\": 1 }\n}"
        case "$sort": return "{\n  \"_id\": -1\n}"
        case "$limit": return "20"
        case "$skip": return "0"
        case "$unwind": return "\"$items\""
        case "$lookup":
            return "{\n  \"from\": \"target_collection\",\n  \"localField\": \"refId\",\n  \"foreignField\": \"_id\",\n  \"as\": \"joined\"\n}"
        case "$addFields": return "{\n  \"computed\": true\n}"
        case "$count": return "\"total\""
        default: return "{}"
        }
    }

    func stageJSONObject() throws -> Any {
        let trimmed = bodyJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBody = trimmed.isEmpty ? "{}" : trimmed
        guard let bodyData = rawBody.data(using: .utf8),
              let parsedBody = try? JSONSerialization.jsonObject(with: bodyData, options: [.fragmentsAllowed]) else {
            throw MongoClientError.invalidJSON(
                WorkbenchLocalization.string("聚合阶段 \(operatorName) 的 EJSON 格式无效。")
            )
        }
        return [operatorName: parsedBody]
    }
}

struct MongoAggregateStageMetric: Identifiable, Equatable, Sendable {
    let index: Int
    let stage: String
    let count: Int64
    let durationMs: Int64
    let samplePrettyJSONs: [String]

    var id: Int { index }
}

struct MongoIndexItem: Identifiable, Equatable, Sendable {
    let name: String
    let keyJSON: String
    let unique: Bool
    let sparse: Bool
    let expireAfterSeconds: Int64?
    let version: Int64

    var id: String { name }
}

enum MongoJSONHelper {
    static func int64(_ value: Any?) -> Int64 {
        if let v = value as? Int64 { return v }
        if let v = value as? Int { return Int64(v) }
        if let v = value as? NSNumber { return v.int64Value }
        if let s = value as? String, let parsed = Int64(s) { return parsed }
        return 0
    }

    static func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1024 && unitIndex < units.count - 1 {
            value /= 1024
            unitIndex += 1
        }
        if unitIndex == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[unitIndex])
    }

    static func validateJSONObjectOrEmpty(_ raw: String, fieldName: String) throws -> Any? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "{}" { return nil }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              obj is [String: Any] else {
            throw MongoClientError.invalidJSON(
                WorkbenchLocalization.string("\(fieldName) 必须是合法的 JSON / EJSON 对象。")
            )
        }
        return obj
    }

    static func buildDocumentRow(from obj: Any, index: Int) -> MongoDocumentRow {
        let dict = (obj as? [String: Any]) ?? [:]
        let prettyData = (try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        let compactData = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data("{}".utf8)
        let pretty = String(decoding: prettyData, as: UTF8.self)
        let compact = String(decoding: compactData, as: UTF8.self)

        let rawIDValue = dict["_id"]
        let idRawJSON: String
        let idDisplay: String
        if let rawIDValue {
            if let idData = try? JSONSerialization.data(withJSONObject: rawIDValue, options: [.fragmentsAllowed]) {
                idRawJSON = String(decoding: idData, as: UTF8.self)
            } else {
                idRawJSON = "\"\(rawIDValue)\""
            }
            idDisplay = scalarPreview(rawIDValue)
        } else {
            idRawJSON = ""
            idDisplay = "#\(index + 1)"
        }

        var flattened: [String: String] = [:]
        flattenDict(dict, prefix: "", depth: 0, into: &flattened)
        let nodes = buildTreeNodes(from: dict, pathPrefix: "doc_\(index)")
        let stableID = idRawJSON.isEmpty ? "row_\(index)_\(compact.hashValue)" : "\(idRawJSON)_\(index)"

        return MongoDocumentRow(
            id: stableID,
            idDisplay: idDisplay,
            idRawJSON: idRawJSON,
            prettyJSON: pretty,
            compactJSON: compact,
            flattenedCells: flattened,
            treeNodes: nodes
        )
    }

    private static func flattenDict(_ dict: [String: Any], prefix: String, depth: Int, into out: inout [String: String]) {
        for key in dict.keys.sorted() {
            let fullKey = prefix.isEmpty ? key : "\(prefix).\(key)"
            let val = dict[key] ?? NSNull()
            if let sub = val as? [String: Any] {
                if let ejsonSummary = specialEJSONPreview(sub) {
                    out[fullKey] = ejsonSummary
                } else if depth < 2 && !sub.isEmpty {
                    flattenDict(sub, prefix: fullKey, depth: depth + 1, into: &out)
                } else {
                    out[fullKey] = "{…\(sub.count)}"
                }
            } else {
                out[fullKey] = scalarPreview(val)
            }
        }
    }

    private static func buildTreeNodes(from dict: [String: Any], pathPrefix: String) -> [MongoDocumentTreeNode] {
        let orderedKeys = dict.keys.sorted { a, b in
            if a == "_id" { return true }
            if b == "_id" { return false }
            return a < b
        }
        return orderedKeys.map { key in
            let path = "\(pathPrefix).\(key)"
            return makeNode(key: key, value: dict[key] ?? NSNull(), path: path)
        }
    }

    private static func makeNode(key: String, value: Any, path: String) -> MongoDocumentTreeNode {
        if let sub = value as? [String: Any] {
            if let special = specialEJSONTypeAndValue(sub) {
                return MongoDocumentTreeNode(id: path, key: key, typeBadge: special.badge, valuePreview: special.preview, children: [])
            }
            let children = buildTreeNodes(from: sub, pathPrefix: path)
            return MongoDocumentTreeNode(id: path, key: key, typeBadge: "Object", valuePreview: "{\(sub.count)}", children: children)
        }
        if let arr = value as? [Any] {
            let children = arr.enumerated().map { idx, item in
                makeNode(key: "[\(idx)]", value: item, path: "\(path)[\(idx)]")
            }
            return MongoDocumentTreeNode(id: path, key: key, typeBadge: "Array", valuePreview: "[\(arr.count)]", children: children)
        }
        if value is NSNull {
            return MongoDocumentTreeNode(id: path, key: key, typeBadge: "Null", valuePreview: "null", children: [])
        }
        if let str = value as? String {
            let badge = (key == "_id" && str.count == 24 && str.utf8.allSatisfy(isHexDigit)) ? "ObjectId" : "String"
            return MongoDocumentTreeNode(id: path, key: key, typeBadge: badge, valuePreview: "\"\(str)\"", children: [])
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return MongoDocumentTreeNode(id: path, key: key, typeBadge: "Bool", valuePreview: num.boolValue ? "true" : "false", children: [])
            }
            let isFloat = CFNumberIsFloatType(num)
            return MongoDocumentTreeNode(id: path, key: key, typeBadge: isFloat ? "Double" : "Int", valuePreview: num.stringValue, children: [])
        }
        return MongoDocumentTreeNode(id: path, key: key, typeBadge: "Value", valuePreview: "\(value)", children: [])
    }

    private static func specialEJSONPreview(_ dict: [String: Any]) -> String? {
        specialEJSONTypeAndValue(dict)?.preview
    }

    private static func specialEJSONTypeAndValue(_ dict: [String: Any]) -> (badge: String, preview: String)? {
        if dict.count == 1 {
            if let oid = dict["$oid"] as? String { return ("ObjectId", "ObjectId(\"\(oid)\")") }
            if let date = dict["$date"] { return ("Date", "\(date)") }
            if let dec = dict["$numberDecimal"] as? String { return ("Decimal128", dec) }
            if let lng = dict["$numberLong"] as? String { return ("Int64", lng) }
            if let uuid = dict["$uuid"] as? String { return ("UUID", uuid) }
        }
        if dict["$binary"] != nil { return ("Binary", "<Binary>") }
        return nil
    }

    private static func scalarPreview(_ val: Any) -> String {
        if val is NSNull { return "null" }
        if let dict = val as? [String: Any] {
            if let special = specialEJSONPreview(dict) { return special }
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) {
                return String(decoding: data, as: UTF8.self)
            }
            return "{…}"
        }
        if let arr = val as? [Any] {
            return "[\(arr.count)]"
        }
        if let num = val as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue ? "true" : "false"
        }
        return "\(val)"
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}
