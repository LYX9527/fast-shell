import Foundation

enum GRPCProtobufError: LocalizedError, Sendable {
    case invalidJSONPayload
    case unknownMessageDescriptor(String)
    case truncatedWireData
    case invalidWireType(Int)

    var errorDescription: String? {
        switch self {
        case .invalidJSONPayload:
            return WorkbenchLocalization.string("gRPC 请求负载必须是合法的 JSON 对象。")
        case let .unknownMessageDescriptor(name):
            return WorkbenchLocalization.string("未找到 Protobuf 消息类型定义：\(name)")
        case .truncatedWireData:
            return WorkbenchLocalization.string("Protobuf 二进制响应帧不完整。")
        case let .invalidWireType(wt):
            return WorkbenchLocalization.string("不支持的 Protobuf WireType：\(wt)")
        }
    }
}

enum GRPCProtobufCodec {
    // MARK: - JSON -> Protobuf Binary Wire Encoder

    static func encodeJSON(
        _ jsonText: String,
        messageType: String,
        registry: GRPCSchemaRegistry
    ) throws -> Data {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawText = trimmed.isEmpty ? "{}" : trimmed
        guard let jsonData = rawText.data(using: .utf8),
              let parsedAny = try? JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed]) else {
            throw GRPCProtobufError.invalidJSONPayload
        }
        guard let descriptor = registry.message(for: messageType) else {
            throw GRPCProtobufError.unknownMessageDescriptor(messageType)
        }
        if let coercedDict = coerceWellKnownJSONValue(parsedAny, descriptor: descriptor) {
            return try encodeMessage(coercedDict, descriptor: descriptor, registry: registry)
        }
        guard let dict = parsedAny as? [String: Any] else {
            throw GRPCProtobufError.invalidJSONPayload
        }
        return try encodeMessage(dict, descriptor: descriptor, registry: registry)
    }

    static func encodeMessage(
        _ dict: [String: Any],
        descriptor: GRPCMessageDescriptor,
        registry: GRPCSchemaRegistry
    ) throws -> Data {
        var out = Data()
        for field in descriptor.fields {
            guard let rawVal = dict[field.name] ?? dict[field.jsonName], !(rawVal is NSNull) else {
                continue
            }
            if field.label == .repeated {
                if field.type == .message,
                   let mapEntry = registry.message(for: field.typeName, contextMessage: descriptor.fullName),
                   mapEntry.isMapEntry,
                   let mapObj = rawVal as? [String: Any] {
                    for keyStr in mapObj.keys.sorted() {
                        let entryDict: [String: Any] = ["key": coerceMapKey(keyStr, field: mapEntry.field(byNumber: 1)), "value": mapObj[keyStr] ?? NSNull()]
                        let entryBytes = try encodeMessage(entryDict, descriptor: mapEntry, registry: registry)
                        appendTag(fieldNumber: field.number, wireType: 2, to: &out)
                        appendVarint(UInt64(entryBytes.count), to: &out)
                        out.append(entryBytes)
                    }
                    continue
                }
                if let arr = rawVal as? [Any] {
                    for item in arr where !(item is NSNull) {
                        try encodeSingleValue(item, field: field, parentFull: descriptor.fullName, registry: registry, into: &out)
                    }
                }
            } else {
                try encodeSingleValue(rawVal, field: field, parentFull: descriptor.fullName, registry: registry, into: &out)
            }
        }
        return out
    }

    private static func coerceMapKey(_ key: String, field: GRPCFieldDescriptor?) -> Any {
        guard let field else { return key }
        switch field.type {
        case .int32, .int64, .sint32, .sint64, .sfixed32, .sfixed64:
            return Int64(key) ?? 0
        case .uint32, .uint64, .fixed32, .fixed64:
            return UInt64(key) ?? 0
        case .bool:
            return (key.lowercased() == "true")
        default:
            return key
        }
    }

    private static func encodeSingleValue(
        _ val: Any,
        field: GRPCFieldDescriptor,
        parentFull: String,
        registry: GRPCSchemaRegistry,
        into out: inout Data
    ) throws {
        switch field.type {
        case .double:
            let d = (val as? NSNumber)?.doubleValue ?? Double("\(val)") ?? 0
            appendTag(fieldNumber: field.number, wireType: 1, to: &out)
            var bits = d.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        case .float:
            let f = (val as? NSNumber)?.floatValue ?? Float("\(val)") ?? 0
            appendTag(fieldNumber: field.number, wireType: 5, to: &out)
            var bits = f.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        case .int64, .int32:
            let i = int64Value(val)
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(UInt64(bitPattern: i), to: &out)
        case .uint64, .uint32:
            let u = uint64Value(val)
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(u, to: &out)
        case .sint32:
            let i = Int32(truncatingIfNeeded: int64Value(val))
            let zigzag = UInt32(bitPattern: (i << 1) ^ (i >> 31))
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(UInt64(zigzag), to: &out)
        case .sint64:
            let i = int64Value(val)
            let zigzag = UInt64(bitPattern: (i << 1) ^ (i >> 63))
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(zigzag, to: &out)
        case .fixed64, .sfixed64:
            let u = (field.type == .sfixed64) ? UInt64(bitPattern: int64Value(val)) : uint64Value(val)
            appendTag(fieldNumber: field.number, wireType: 1, to: &out)
            var le = u.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        case .fixed32, .sfixed32:
            let u = UInt32(truncatingIfNeeded: (field.type == .sfixed32) ? UInt64(bitPattern: int64Value(val)) : uint64Value(val))
            appendTag(fieldNumber: field.number, wireType: 5, to: &out)
            var le = u.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        case .bool:
            let b: Bool = (val as? Bool) ?? ((val as? NSNumber)?.boolValue ?? ("\(val)" == "true"))
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(b ? 1 : 0, to: &out)
        case .enumType:
            let enumNum: Int
            if let str = val as? String,
               let enDesc = registry.enumDescriptor(for: field.typeName, contextMessage: parentFull),
               let mapped = enDesc.numbersByName[str] {
                enumNum = mapped
            } else {
                enumNum = Int(int64Value(val))
            }
            appendTag(fieldNumber: field.number, wireType: 0, to: &out)
            appendVarint(UInt64(bitPattern: Int64(enumNum)), to: &out)
        case .string:
            let str = (val as? String) ?? "\(val)"
            let utf8 = Data(str.utf8)
            appendTag(fieldNumber: field.number, wireType: 2, to: &out)
            appendVarint(UInt64(utf8.count), to: &out)
            out.append(utf8)
        case .bytes:
            let bytes: Data
            if let str = val as? String, let b64 = Data(base64Encoded: str) {
                bytes = b64
            } else if let str = val as? String {
                bytes = Data(str.utf8)
            } else {
                bytes = Data()
            }
            appendTag(fieldNumber: field.number, wireType: 2, to: &out)
            appendVarint(UInt64(bytes.count), to: &out)
            out.append(bytes)
        case .message, .group:
            guard let subDesc = registry.message(for: field.typeName, contextMessage: parentFull) else {
                return
            }
            let subDict: [String: Any]
            if let coerced = coerceWellKnownJSONValue(val, descriptor: subDesc) {
                subDict = coerced
            } else if let d = val as? [String: Any] {
                subDict = d
            } else {
                return
            }
            let subBytes = try encodeMessage(subDict, descriptor: subDesc, registry: registry)
            appendTag(fieldNumber: field.number, wireType: 2, to: &out)
            appendVarint(UInt64(subBytes.count), to: &out)
            out.append(subBytes)
        }
    }

    /// Supports both raw descriptor field dictionaries (`{"seconds": 123}`, `{"value": "abc"}`)
    /// and canonical ProtoJSON shorthand (`"2026-12-29T01:36:06Z"`, `"3.5s"`, `"abc"`, `{"a": 1}`) for Well-Known Types.
    private static func coerceWellKnownJSONValue(_ val: Any, descriptor: GRPCMessageDescriptor) -> [String: Any]? {
        switch descriptor.fullName {
        case "google.protobuf.Timestamp":
            if let str = val as? String, let date = KubeAgeFormatter.parseTimestamp(str) {
                let ti = date.timeIntervalSince1970
                let secs = Int64(floor(ti))
                let nanos = Int32((ti - Double(secs)) * 1_000_000_000)
                return ["seconds": secs, "nanos": nanos]
            }
            return val as? [String: Any]
        case "google.protobuf.Duration":
            if let str = val as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                let numPart = trimmed.hasSuffix("s") ? String(trimmed.dropLast()) : trimmed
                if let d = Double(numPart), d.isFinite {
                    let secs = Int64(d.rounded(.towardZero))
                    let nanos = Int32(((d - Double(secs)) * 1_000_000_000).rounded())
                    return ["seconds": secs, "nanos": nanos]
                }
            }
            return val as? [String: Any]
        case "google.protobuf.FieldMask":
            if let str = val as? String {
                let paths = str.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                return ["paths": paths]
            }
            return val as? [String: Any]
        case "google.protobuf.DoubleValue", "google.protobuf.FloatValue",
             "google.protobuf.Int64Value", "google.protobuf.UInt64Value",
             "google.protobuf.Int32Value", "google.protobuf.UInt32Value",
             "google.protobuf.BoolValue", "google.protobuf.StringValue",
             "google.protobuf.BytesValue":
            if let dict = val as? [String: Any] { return dict }
            if val is NSNull { return nil }
            return ["value": val]
        case "google.protobuf.Struct":
            if let dict = val as? [String: Any] {
                if dict.count == 1, let explicitFields = dict["fields"] as? [String: Any],
                   explicitFields.values.allSatisfy({ valueObj in
                       guard let m = valueObj as? [String: Any] else { return false }
                       return m.keys.contains(where: { ["null_value", "nullValue", "number_value", "numberValue", "string_value", "stringValue", "bool_value", "boolValue", "struct_value", "structValue", "list_value", "listValue"].contains($0) })
                   }) {
                    return dict
                }
                var mapped: [String: Any] = [:]
                for (k, v) in dict {
                    mapped[k] = coerceToProtobufValueDict(v)
                }
                return ["fields": mapped]
            }
            return nil
        case "google.protobuf.ListValue":
            if let arr = val as? [Any] {
                return ["values": arr.map(coerceToProtobufValueDict)]
            }
            return val as? [String: Any]
        case "google.protobuf.Value":
            if let dict = val as? [String: Any],
               dict.keys.contains(where: { ["null_value", "nullValue", "number_value", "numberValue", "string_value", "stringValue", "bool_value", "boolValue", "struct_value", "structValue", "list_value", "listValue"].contains($0) }) {
                return dict
            }
            return coerceToProtobufValueDict(val)
        default:
            return nil
        }
    }

    private static func coerceToProtobufValueDict(_ val: Any) -> [String: Any] {
        if val is NSNull {
            return ["null_value": "NULL_VALUE"]
        }
        if let b = val as? Bool {
            return ["bool_value": b]
        }
        if let n = val as? NSNumber {
            // Distinguish CFBoolean from numeric NSNumber on macOS Objective-C bridge
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return ["bool_value": n.boolValue]
            }
            return ["number_value": n.doubleValue]
        }
        if let s = val as? String {
            return ["string_value": s]
        }
        if let arr = val as? [Any] {
            return ["list_value": ["values": arr.map(coerceToProtobufValueDict)]]
        }
        if let dict = val as? [String: Any] {
            var fields: [String: Any] = [:]
            for (k, v) in dict {
                fields[k] = coerceToProtobufValueDict(v)
            }
            return ["struct_value": ["fields": fields]]
        }
        return ["string_value": "\(val)"]
    }

    // MARK: - Protobuf Binary Wire -> JSON Decoder

    static func decodeToJSONObject(
        _ data: Data,
        messageType: String?,
        registry: GRPCSchemaRegistry
    ) throws -> [String: Any] {
        let desc = messageType.flatMap { registry.message(for: $0) }
        return try decodeMessage(data, descriptor: desc, registry: registry)
    }

    static func decodeMessage(
        _ data: Data,
        descriptor: GRPCMessageDescriptor?,
        registry: GRPCSchemaRegistry
    ) throws -> [String: Any] {
        var result: [String: Any] = [:]
        var reader = WireReader(data: data)

        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fieldNum = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard fieldNum > 0 else { throw GRPCProtobufError.truncatedWireData }

            if let field = descriptor?.field(byNumber: fieldNum) {
                let parentFull = descriptor?.fullName ?? ""
                if field.label == .repeated, isPackable(field.type), wireType == 2 {
                    let slice = try reader.readLengthDelimited()
                    var subReader = WireReader(data: slice)
                    var arr = (result[field.name] as? [Any]) ?? []
                    while !subReader.isAtEnd {
                        let v = try decodeFieldValue(reader: &subReader, wireType: expectedWireType(field.type), field: field, parentFull: parentFull, registry: registry)
                        arr.append(v)
                    }
                    result[field.name] = arr
                } else if field.label == .repeated,
                          field.type == .message,
                          let entryDesc = registry.message(for: field.typeName, contextMessage: parentFull),
                          entryDesc.isMapEntry,
                          wireType == 2 {
                    let slice = try reader.readLengthDelimited()
                    let entryObj = try decodeMessage(slice, descriptor: entryDesc, registry: registry)
                    var mapDict = (result[field.name] as? [String: Any]) ?? [:]
                    let k = "\(entryObj["key"] ?? "")"
                    mapDict[k] = entryObj["value"] ?? NSNull()
                    result[field.name] = mapDict
                } else {
                    let val = try decodeFieldValue(reader: &reader, wireType: wireType, field: field, parentFull: parentFull, registry: registry)
                    if field.label == .repeated {
                        var arr = (result[field.name] as? [Any]) ?? []
                        arr.append(val)
                        result[field.name] = arr
                    } else {
                        result[field.name] = val
                    }
                }
            } else {
                let rawKey = "field_\(fieldNum)"
                let fallbackVal = try decodeRawUnknown(reader: &reader, wireType: wireType)
                if let existing = result[rawKey] {
                    if var arr = existing as? [Any] { arr.append(fallbackVal); result[rawKey] = arr }
                    else { result[rawKey] = [existing, fallbackVal] }
                } else {
                    result[rawKey] = fallbackVal
                }
            }
        }
        return result
    }

    private static func decodeFieldValue(
        reader: inout WireReader,
        wireType: Int,
        field: GRPCFieldDescriptor,
        parentFull: String,
        registry: GRPCSchemaRegistry
    ) throws -> Any {
        switch field.type {
        case .double:
            let bits = try reader.readFixed64()
            return Double(bitPattern: bits)
        case .float:
            let bits = try reader.readFixed32()
            return Double(Float(bitPattern: bits))
        case .int64:
            return Int64(bitPattern: try reader.readVarint())
        case .uint64:
            return try reader.readVarint()
        case .int32:
            return Int32(truncatingIfNeeded: Int64(bitPattern: try reader.readVarint()))
        case .uint32:
            return UInt32(truncatingIfNeeded: try reader.readVarint())
        case .sint32:
            let raw = UInt32(truncatingIfNeeded: try reader.readVarint())
            return Int32(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
        case .sint64:
            let raw = try reader.readVarint()
            return Int64(bitPattern: (raw >> 1) ^ (0 &- (raw & 1)))
        case .fixed64:
            return try reader.readFixed64()
        case .sfixed64:
            return Int64(bitPattern: try reader.readFixed64())
        case .fixed32:
            return try reader.readFixed32()
        case .sfixed32:
            return Int32(bitPattern: try reader.readFixed32())
        case .bool:
            return (try reader.readVarint()) != 0
        case .enumType:
            let num = Int(Int32(truncatingIfNeeded: Int64(bitPattern: try reader.readVarint())))
            if let en = registry.enumDescriptor(for: field.typeName, contextMessage: parentFull),
               let name = en.valuesByNumber[num] {
                return name
            }
            return num
        case .string:
            let slice = try reader.readLengthDelimited()
            return String(decoding: slice, as: UTF8.self)
        case .bytes:
            let slice = try reader.readLengthDelimited()
            return slice.base64EncodedString()
        case .message, .group:
            let slice = try reader.readLengthDelimited()
            let subDesc = registry.message(for: field.typeName, contextMessage: parentFull)
            return try decodeMessage(slice, descriptor: subDesc, registry: registry)
        }
    }

    private static func decodeRawUnknown(reader: inout WireReader, wireType: Int) throws -> Any {
        switch wireType {
        case 0: return Int64(bitPattern: try reader.readVarint())
        case 1: return try reader.readFixed64()
        case 2:
            let slice = try reader.readLengthDelimited()
            if let str = String(data: slice, encoding: .utf8), !str.unicodeScalars.contains(where: { $0.value < 9 }) {
                return str
            }
            return slice.base64EncodedString()
        case 5: return try reader.readFixed32()
        default: throw GRPCProtobufError.invalidWireType(wireType)
        }
    }

    // MARK: - Low-Level Wire Helpers

    static func appendTag(fieldNumber: Int, wireType: Int, to out: inout Data) {
        appendVarint(UInt64((fieldNumber << 3) | wireType), to: &out)
    }

    static func appendVarint(_ value: UInt64, to out: inout Data) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
    }

    private static func isPackable(_ type: GRPCFieldType) -> Bool {
        ![.string, .bytes, .message, .group].contains(type)
    }

    private static func expectedWireType(_ type: GRPCFieldType) -> Int {
        switch type {
        case .double, .fixed64, .sfixed64: return 1
        case .float, .fixed32, .sfixed32: return 5
        case .string, .bytes, .message, .group: return 2
        default: return 0
        }
    }

    private static func int64Value(_ val: Any) -> Int64 {
        if let i = val as? Int64 { return i }
        if let i = val as? Int { return Int64(i) }
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String, let parsed = Int64(s) { return parsed }
        return 0
    }

    private static func uint64Value(_ val: Any) -> UInt64 {
        if let u = val as? UInt64 { return u }
        if let n = val as? NSNumber { return n.uint64Value }
        if let s = val as? String, let parsed = UInt64(s) { return parsed }
        return 0
    }
}
