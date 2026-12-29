import Foundation

struct GRPCRequestConfig: Codable, Equatable, Sendable {
    var target: String = "127.0.0.1:50051"
    var useTLS: Bool = false
    var serviceName: String = ""
    var methodName: String = ""
    var payloadJSON: String = "{\n  \n}"
    var metadata: [APIField] = []
    var protoFileName: String? = nil
    var protoSourceText: String? = nil

    init(
        target: String = "127.0.0.1:50051",
        useTLS: Bool = false,
        serviceName: String = "",
        methodName: String = "",
        payloadJSON: String = "{\n  \n}",
        metadata: [APIField] = [],
        protoFileName: String? = nil,
        protoSourceText: String? = nil
    ) {
        self.target = target
        self.useTLS = useTLS
        self.serviceName = serviceName
        self.methodName = methodName
        self.payloadJSON = payloadJSON
        self.metadata = metadata
        self.protoFileName = protoFileName
        self.protoSourceText = protoSourceText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? "127.0.0.1:50051"
        useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? false
        serviceName = try c.decodeIfPresent(String.self, forKey: .serviceName) ?? ""
        methodName = try c.decodeIfPresent(String.self, forKey: .methodName) ?? ""
        payloadJSON = try c.decodeIfPresent(String.self, forKey: .payloadJSON) ?? "{\n  \n}"
        metadata = try c.decodeIfPresent([APIField].self, forKey: .metadata) ?? []
        protoFileName = try c.decodeIfPresent(String.self, forKey: .protoFileName)
        protoSourceText = try c.decodeIfPresent(String.self, forKey: .protoSourceText)
    }
}

enum GRPCFieldType: Int, Codable, Equatable, Sendable {
    case double = 1
    case float = 2
    case int64 = 3
    case uint64 = 4
    case int32 = 5
    case fixed64 = 6
    case fixed32 = 7
    case bool = 8
    case string = 9
    case group = 10
    case message = 11
    case bytes = 12
    case uint32 = 13
    case enumType = 14
    case sfixed32 = 15
    case sfixed64 = 16
    case sint32 = 17
    case sint64 = 18
}

enum GRPCFieldLabel: Int, Codable, Equatable, Sendable {
    case optional = 1
    case required = 2
    case repeated = 3
}

struct GRPCFieldDescriptor: Equatable, Sendable {
    var name: String
    var jsonName: String
    var number: Int
    var label: GRPCFieldLabel
    var type: GRPCFieldType
    var typeName: String // Fully-qualified or relative message/enum type name
    var oneofIndex: Int? = nil
}

struct GRPCEnumDescriptor: Equatable, Sendable {
    var name: String
    var fullName: String
    var valuesByNumber: [Int: String]
    var numbersByName: [String: Int]
}

struct GRPCMessageDescriptor: Equatable, Sendable {
    var name: String
    var fullName: String
    var fields: [GRPCFieldDescriptor]
    var nestedMessages: [GRPCMessageDescriptor] = []
    var nestedEnums: [GRPCEnumDescriptor] = []
    var isMapEntry: Bool = false

    func field(byNumber num: Int) -> GRPCFieldDescriptor? {
        fields.first { $0.number == num }
    }

    func field(byJSONKey key: String) -> GRPCFieldDescriptor? {
        fields.first { $0.name == key || $0.jsonName == key }
    }
}

struct GRPCMethodDescriptor: Identifiable, Equatable, Sendable {
    var name: String
    var inputType: String
    var outputType: String
    var clientStreaming: Bool
    var serverStreaming: Bool

    var id: String { name }

    var streamingBadge: String {
        switch (clientStreaming, serverStreaming) {
        case (false, false): return "Unary"
        case (false, true): return "Server Stream"
        case (true, false): return "Client Stream"
        case (true, true): return "Bidi Stream"
        }
    }
}

struct GRPCServiceDescriptor: Identifiable, Equatable, Sendable {
    var name: String
    var fullName: String
    var methods: [GRPCMethodDescriptor]

    var id: String { fullName }
}

struct GRPCFileDescriptor: Equatable, Sendable {
    var name: String
    var packageName: String
    var dependencies: [String]
    var messages: [GRPCMessageDescriptor]
    var enums: [GRPCEnumDescriptor]
    var services: [GRPCServiceDescriptor]
}

struct GRPCSchemaRegistry: Equatable, Sendable {
    private(set) var services: [GRPCServiceDescriptor] = []
    private(set) var messagesByFullName: [String: GRPCMessageDescriptor] = [:]
    private(set) var enumsByFullName: [String: GRPCEnumDescriptor] = [:]

    init(files: [GRPCFileDescriptor] = [], includeWellKnownTypes: Bool = true) {
        if includeWellKnownTypes {
            for wkt in GRPCWellKnownTypes.files {
                register(file: wkt)
            }
        }
        for file in files {
            register(file: file)
        }
        services.sort { $0.fullName < $1.fullName }
    }

    mutating func register(file: GRPCFileDescriptor) {
        let pkgPrefix = file.packageName.isEmpty ? "" : ".\(file.packageName)"
        for en in file.enums {
            let full = "\(pkgPrefix).\(en.name)"
            var copy = en
            copy.fullName = Self.cleanFullName(full)
            enumsByFullName[copy.fullName] = copy
        }
        for msg in file.messages {
            registerMessage(msg, parentFullName: pkgPrefix)
        }
        // Upgrade `.proto`-parsed enum fields whose enum was declared at file/package scope
        for key in Array(messagesByFullName.keys) {
            guard var msg = messagesByFullName[key] else { continue }
            var changed = false
            for idx in msg.fields.indices where msg.fields[idx].type == .message {
                if enumDescriptor(for: msg.fields[idx].typeName, contextMessage: msg.fullName) != nil {
                    msg.fields[idx].type = .enumType
                    changed = true
                }
            }
            if changed { messagesByFullName[key] = msg }
        }
        for svc in file.services {
            let fullSvcName = file.packageName.isEmpty ? svc.name : "\(file.packageName).\(svc.name)"
            var normalizedSvc = svc
            normalizedSvc.fullName = fullSvcName
            normalizedSvc.methods = svc.methods.map { m in
                var nm = m
                nm.inputType = resolveRelativeType(m.inputType, packageName: file.packageName)
                nm.outputType = resolveRelativeType(m.outputType, packageName: file.packageName)
                return nm
            }
            if let idx = services.firstIndex(where: { $0.fullName == fullSvcName }) {
                services[idx] = normalizedSvc
            } else {
                services.append(normalizedSvc)
            }
        }
    }

    private mutating func registerMessage(_ msg: GRPCMessageDescriptor, parentFullName: String) {
        let full = Self.cleanFullName("\(parentFullName).\(msg.name)")
        var copy = msg
        copy.fullName = full
        messagesByFullName[full] = copy

        for nestedEn in msg.nestedEnums {
            var ec = nestedEn
            ec.fullName = Self.cleanFullName("\(full).\(nestedEn.name)")
            enumsByFullName[ec.fullName] = ec
        }
        for nestedMsg in msg.nestedMessages {
            registerMessage(nestedMsg, parentFullName: full)
        }
    }

    private func resolveRelativeType(_ raw: String, packageName: String) -> String {
        if raw.hasPrefix(".") {
            return Self.cleanFullName(raw)
        }
        if raw.contains(".") {
            return Self.cleanFullName(raw)
        }
        return packageName.isEmpty ? raw : "\(packageName).\(raw)"
    }

    func message(for typeName: String, contextMessage: String? = nil) -> GRPCMessageDescriptor? {
        let clean = Self.cleanFullName(typeName)
        if let direct = messagesByFullName[clean] {
            return direct
        }
        if let ctx = contextMessage {
            var scope = Self.cleanFullName(ctx)
            while !scope.isEmpty {
                if let scoped = messagesByFullName["\(scope).\(clean)"] {
                    return scoped
                }
                if let dot = scope.lastIndex(of: ".") {
                    scope = String(scope[..<dot])
                } else {
                    break
                }
            }
        }
        return messagesByFullName.first(where: { $0.key.hasSuffix(".\(clean)") })?.value
    }

    func enumDescriptor(for typeName: String, contextMessage: String? = nil) -> GRPCEnumDescriptor? {
        let clean = Self.cleanFullName(typeName)
        if let direct = enumsByFullName[clean] {
            return direct
        }
        if let ctx = contextMessage {
            let scoped = "\(Self.cleanFullName(ctx)).\(clean)"
            if let hit = enumsByFullName[scoped] { return hit }
        }
        return enumsByFullName.first(where: { $0.key.hasSuffix(".\(clean)") })?.value
    }

    func sampleJSON(forMessageType typeName: String) -> String {
        let obj = buildSampleObject(typeName: typeName, visited: [])
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
            return "{\n  \n}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func buildSampleObject(typeName: String, visited: Set<String>, depth: Int = 0) -> [String: Any] {
        guard depth <= 5, let desc = message(for: typeName), !visited.contains(desc.fullName) else {
            return [:]
        }
        var nextVisited = visited
        nextVisited.insert(desc.fullName)
        var dict: [String: Any] = [:]
        var emittedOneofGroups: Set<Int> = []

        for field in desc.fields {
            if let oneofGroup = field.oneofIndex {
                // Only emit the first branch of each `oneof` group by default so sample JSON never sets mutually-exclusive fields simultaneously.
                if !emittedOneofGroups.insert(oneofGroup).inserted {
                    continue
                }
            }
            if field.label == .repeated {
                if field.type == .message,
                   let entryDesc = message(for: field.typeName, contextMessage: desc.fullName),
                   entryDesc.isMapEntry {
                    let valField = entryDesc.field(byNumber: 2)
                    let sampleVal = valField.map { sampleScalarOrMessage(field: $0, parentFull: entryDesc.fullName, visited: nextVisited, depth: depth + 1) } ?? ""
                    dict[field.name] = ["key": sampleVal]
                    continue
                }
                dict[field.name] = [sampleScalarOrMessage(field: field, parentFull: desc.fullName, visited: nextVisited, depth: depth + 1)]
            } else {
                dict[field.name] = sampleScalarOrMessage(field: field, parentFull: desc.fullName, visited: nextVisited, depth: depth + 1)
            }
        }
        return dict
    }

    private func sampleScalarOrMessage(field: GRPCFieldDescriptor, parentFull: String, visited: Set<String>, depth: Int) -> Any {
        switch field.type {
        case .double, .float: return 0.0
        case .int32, .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64: return 0
        case .bool: return false
        case .string: return ""
        case .bytes: return ""
        case .enumType:
            if let en = enumDescriptor(for: field.typeName, contextMessage: parentFull),
               let zeroName = en.valuesByNumber[0] ?? en.valuesByNumber.values.sorted().first {
                return zeroName
            }
            return 0
        case .message, .group:
            return buildSampleObject(typeName: field.typeName, visited: visited, depth: depth)
        }
    }

    static func cleanFullName(_ raw: String) -> String {
        raw.hasPrefix(".") ? String(raw.dropFirst()) : raw
    }
}

struct GRPCInvokeResult: Equatable, Sendable {
    let grpcStatus: Int
    let grpcMessage: String
    let httpStatus: Int
    let elapsedMs: Int
    let responseHeaders: [(String, String)]
    let trailers: [(String, String)]
    let messagesJSON: [String]
    let combinedJSONText: String
    let routedViaTunnel: Bool

    static func == (lhs: GRPCInvokeResult, rhs: GRPCInvokeResult) -> Bool {
        lhs.grpcStatus == rhs.grpcStatus
            && lhs.grpcMessage == rhs.grpcMessage
            && lhs.httpStatus == rhs.httpStatus
            && lhs.elapsedMs == rhs.elapsedMs
            && lhs.messagesJSON == rhs.messagesJSON
            && lhs.combinedJSONText == rhs.combinedJSONText
            && lhs.routedViaTunnel == rhs.routedViaTunnel
    }

    static func statusName(_ code: Int) -> String {
        switch code {
        case 0: return "OK"
        case 1: return "CANCELLED"
        case 2: return "UNKNOWN"
        case 3: return "INVALID_ARGUMENT"
        case 4: return "DEADLINE_EXCEEDED"
        case 5: return "NOT_FOUND"
        case 6: return "ALREADY_EXISTS"
        case 7: return "PERMISSION_DENIED"
        case 8: return "RESOURCE_EXHAUSTED"
        case 9: return "FAILED_PRECONDITION"
        case 10: return "ABORTED"
        case 11: return "OUT_OF_RANGE"
        case 12: return "UNIMPLEMENTED"
        case 13: return "INTERNAL"
        case 14: return "UNAVAILABLE"
        case 15: return "DATA_LOSS"
        case 16: return "UNAUTHENTICATED"
        default: return "CODE_\(code)"
        }
    }
}

/// Built-in `google/protobuf/*` Well-Known Types automatically registered for local `.proto` schemas
/// (`Empty`, `Timestamp`, `Duration`, `FieldMask`, `Any`, `Struct`/`Value`/`ListValue`/`NullValue`, and all Wrappers).
enum GRPCWellKnownTypes {
    static let files: [GRPCFileDescriptor] = [
        emptyFile,
        timestampFile,
        durationFile,
        fieldMaskFile,
        anyFile,
        structFile,
        wrappersFile
    ]

    private static let emptyFile = GRPCFileDescriptor(
        name: "google/protobuf/empty.proto",
        packageName: "google.protobuf",
        dependencies: [],
        messages: [
            GRPCMessageDescriptor(name: "Empty", fullName: "google.protobuf.Empty", fields: [])
        ],
        enums: [],
        services: []
    )

    private static let timestampFile = GRPCFileDescriptor(
        name: "google/protobuf/timestamp.proto",
        packageName: "google.protobuf",
        dependencies: [],
        messages: [
            GRPCMessageDescriptor(
                name: "Timestamp",
                fullName: "google.protobuf.Timestamp",
                fields: [
                    GRPCFieldDescriptor(name: "seconds", jsonName: "seconds", number: 1, label: .optional, type: .int64, typeName: ""),
                    GRPCFieldDescriptor(name: "nanos", jsonName: "nanos", number: 2, label: .optional, type: .int32, typeName: "")
                ]
            )
        ],
        enums: [],
        services: []
    )

    private static let durationFile = GRPCFileDescriptor(
        name: "google/protobuf/duration.proto",
        packageName: "google.protobuf",
        dependencies: [],
        messages: [
            GRPCMessageDescriptor(
                name: "Duration",
                fullName: "google.protobuf.Duration",
                fields: [
                    GRPCFieldDescriptor(name: "seconds", jsonName: "seconds", number: 1, label: .optional, type: .int64, typeName: ""),
                    GRPCFieldDescriptor(name: "nanos", jsonName: "nanos", number: 2, label: .optional, type: .int32, typeName: "")
                ]
            )
        ],
        enums: [],
        services: []
    )

    private static let fieldMaskFile = GRPCFileDescriptor(
        name: "google/protobuf/field_mask.proto",
        packageName: "google.protobuf",
        dependencies: [],
        messages: [
            GRPCMessageDescriptor(
                name: "FieldMask",
                fullName: "google.protobuf.FieldMask",
                fields: [
                    GRPCFieldDescriptor(name: "paths", jsonName: "paths", number: 1, label: .repeated, type: .string, typeName: "")
                ]
            )
        ],
        enums: [],
        services: []
    )

    private static let anyFile = GRPCFileDescriptor(
        name: "google/protobuf/any.proto",
        packageName: "google.protobuf",
        dependencies: [],
        messages: [
            GRPCMessageDescriptor(
                name: "Any",
                fullName: "google.protobuf.Any",
                fields: [
                    GRPCFieldDescriptor(name: "type_url", jsonName: "typeUrl", number: 1, label: .optional, type: .string, typeName: ""),
                    GRPCFieldDescriptor(name: "value", jsonName: "value", number: 2, label: .optional, type: .bytes, typeName: "")
                ]
            )
        ],
        enums: [],
        services: []
    )

    private static let structFile: GRPCFileDescriptor = {
        let nullEnum = GRPCEnumDescriptor(
            name: "NullValue",
            fullName: "google.protobuf.NullValue",
            valuesByNumber: [0: "NULL_VALUE"],
            numbersByName: ["NULL_VALUE": 0]
        )
        let structEntry = GRPCMessageDescriptor(
            name: "FieldsEntry",
            fullName: "google.protobuf.Struct.FieldsEntry",
            fields: [
                GRPCFieldDescriptor(name: "key", jsonName: "key", number: 1, label: .optional, type: .string, typeName: ""),
                GRPCFieldDescriptor(name: "value", jsonName: "value", number: 2, label: .optional, type: .message, typeName: "google.protobuf.Value")
            ],
            isMapEntry: true
        )
        let structMsg = GRPCMessageDescriptor(
            name: "Struct",
            fullName: "google.protobuf.Struct",
            fields: [
                GRPCFieldDescriptor(name: "fields", jsonName: "fields", number: 1, label: .repeated, type: .message, typeName: "FieldsEntry")
            ],
            nestedMessages: [structEntry]
        )
        let valueMsg = GRPCMessageDescriptor(
            name: "Value",
            fullName: "google.protobuf.Value",
            fields: [
                GRPCFieldDescriptor(name: "null_value", jsonName: "nullValue", number: 1, label: .optional, type: .enumType, typeName: "google.protobuf.NullValue", oneofIndex: 0),
                GRPCFieldDescriptor(name: "number_value", jsonName: "numberValue", number: 2, label: .optional, type: .double, typeName: "", oneofIndex: 0),
                GRPCFieldDescriptor(name: "string_value", jsonName: "stringValue", number: 3, label: .optional, type: .string, typeName: "", oneofIndex: 0),
                GRPCFieldDescriptor(name: "bool_value", jsonName: "boolValue", number: 4, label: .optional, type: .bool, typeName: "", oneofIndex: 0),
                GRPCFieldDescriptor(name: "struct_value", jsonName: "structValue", number: 5, label: .optional, type: .message, typeName: "google.protobuf.Struct", oneofIndex: 0),
                GRPCFieldDescriptor(name: "list_value", jsonName: "listValue", number: 6, label: .optional, type: .message, typeName: "google.protobuf.ListValue", oneofIndex: 0)
            ]
        )
        let listValueMsg = GRPCMessageDescriptor(
            name: "ListValue",
            fullName: "google.protobuf.ListValue",
            fields: [
                GRPCFieldDescriptor(name: "values", jsonName: "values", number: 1, label: .repeated, type: .message, typeName: "google.protobuf.Value")
            ]
        )
        return GRPCFileDescriptor(
            name: "google/protobuf/struct.proto",
            packageName: "google.protobuf",
            dependencies: [],
            messages: [structMsg, valueMsg, listValueMsg],
            enums: [nullEnum],
            services: []
        )
    }()

    private static let wrappersFile: GRPCFileDescriptor = {
        let specs: [(String, GRPCFieldType)] = [
            ("DoubleValue", .double),
            ("FloatValue", .float),
            ("Int64Value", .int64),
            ("UInt64Value", .uint64),
            ("Int32Value", .int32),
            ("UInt32Value", .uint32),
            ("BoolValue", .bool),
            ("StringValue", .string),
            ("BytesValue", .bytes)
        ]
        let msgs = specs.map { name, fType in
            GRPCMessageDescriptor(
                name: name,
                fullName: "google.protobuf.\(name)",
                fields: [
                    GRPCFieldDescriptor(name: "value", jsonName: "value", number: 1, label: .optional, type: fType, typeName: "")
                ]
            )
        }
        return GRPCFileDescriptor(
            name: "google/protobuf/wrappers.proto",
            packageName: "google.protobuf",
            dependencies: [],
            messages: msgs,
            enums: [],
            services: []
        )
    }()
}
