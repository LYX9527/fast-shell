import Foundation

extension GRPCProtobufCodec {
    // MARK: - Built-in Binary `google.protobuf.FileDescriptorProto` Decoder

    static func decodeFileDescriptorProto(_ data: Data) throws -> GRPCFileDescriptor {
        var name = ""
        var packageName = ""
        var dependencies: [String] = []
        var messages: [GRPCMessageDescriptor] = []
        var enums: [GRPCEnumDescriptor] = []
        var services: [GRPCServiceDescriptor] = []

        var reader = WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3)
            let wt = Int(tag & 0x07)
            switch (fn, wt) {
            case (1, 2): name = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (2, 2): packageName = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (3, 2): dependencies.append(String(decoding: try reader.readLengthDelimited(), as: UTF8.self))
            case (4, 2): messages.append(try decodeDescriptorProto(try reader.readLengthDelimited()))
            case (5, 2): enums.append(try decodeEnumDescriptorProto(try reader.readLengthDelimited()))
            case (6, 2): services.append(try decodeServiceDescriptorProto(try reader.readLengthDelimited()))
            default: try reader.skip(wireType: wt)
            }
        }
        return GRPCFileDescriptor(
            name: name,
            packageName: packageName,
            dependencies: dependencies,
            messages: messages,
            enums: enums,
            services: services
        )
    }

    private static func decodeDescriptorProto(_ data: Data) throws -> GRPCMessageDescriptor {
        var name = ""
        var fields: [GRPCFieldDescriptor] = []
        var nestedMessages: [GRPCMessageDescriptor] = []
        var nestedEnums: [GRPCEnumDescriptor] = []
        var isMapEntry = false

        var reader = WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 0x07)
            switch (fn, wt) {
            case (1, 2): name = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (2, 2): fields.append(try decodeFieldDescriptorProto(try reader.readLengthDelimited()))
            case (3, 2): nestedMessages.append(try decodeDescriptorProto(try reader.readLengthDelimited()))
            case (4, 2): nestedEnums.append(try decodeEnumDescriptorProto(try reader.readLengthDelimited()))
            case (7, 2):
                var optReader = WireReader(data: try reader.readLengthDelimited())
                while !optReader.isAtEnd {
                    let ot = try optReader.readVarint()
                    if Int(ot >> 3) == 7 && Int(ot & 7) == 0 { isMapEntry = (try optReader.readVarint()) != 0 }
                    else { try optReader.skip(wireType: Int(ot & 7)) }
                }
            default: try reader.skip(wireType: wt)
            }
        }
        return GRPCMessageDescriptor(
            name: name,
            fullName: name,
            fields: fields,
            nestedMessages: nestedMessages,
            nestedEnums: nestedEnums,
            isMapEntry: isMapEntry
        )
    }

    private static func decodeFieldDescriptorProto(_ data: Data) throws -> GRPCFieldDescriptor {
        var name = "", jsonName = "", typeName = ""
        var number = 0, labelRaw = 1, typeRaw = 9
        var rawOneofIndex: Int?
        var proto3Optional = false
        var reader = WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 0x07)
            switch (fn, wt) {
            case (1, 2): name = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (3, 0): number = Int(try reader.readVarint())
            case (4, 0): labelRaw = Int(try reader.readVarint())
            case (5, 0): typeRaw = Int(try reader.readVarint())
            case (6, 2): typeName = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (9, 0): rawOneofIndex = Int(Int32(truncatingIfNeeded: Int64(bitPattern: try reader.readVarint())))
            case (10, 2): jsonName = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            case (17, 0): proto3Optional = (try reader.readVarint()) != 0
            default: try reader.skip(wireType: wt)
            }
        }
        return GRPCFieldDescriptor(
            name: name,
            jsonName: jsonName.isEmpty ? name : jsonName,
            number: number,
            label: GRPCFieldLabel(rawValue: labelRaw) ?? .optional,
            type: GRPCFieldType(rawValue: typeRaw) ?? .string,
            typeName: typeName,
            oneofIndex: proto3Optional ? nil : rawOneofIndex
        )
    }

    private static func decodeEnumDescriptorProto(_ data: Data) throws -> GRPCEnumDescriptor {
        var name = ""
        var byNum: [Int: String] = [:], byName: [String: Int] = [:]
        var reader = WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 0x07)
            if fn == 1 && wt == 2 {
                name = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            } else if fn == 2 && wt == 2 {
                var vr = WireReader(data: try reader.readLengthDelimited())
                var vName = "", vNum = 0
                while !vr.isAtEnd {
                    let vt = try vr.readVarint()
                    if Int(vt >> 3) == 1 && Int(vt & 7) == 2 { vName = String(decoding: try vr.readLengthDelimited(), as: UTF8.self) }
                    else if Int(vt >> 3) == 2 && Int(vt & 7) == 0 { vNum = Int(Int32(truncatingIfNeeded: Int64(bitPattern: try vr.readVarint()))) }
                    else { try vr.skip(wireType: Int(vt & 7)) }
                }
                byNum[vNum] = vName
                byName[vName] = vNum
            } else {
                try reader.skip(wireType: wt)
            }
        }
        return GRPCEnumDescriptor(name: name, fullName: name, valuesByNumber: byNum, numbersByName: byName)
    }

    private static func decodeServiceDescriptorProto(_ data: Data) throws -> GRPCServiceDescriptor {
        var name = ""
        var methods: [GRPCMethodDescriptor] = []
        var reader = WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 0x07)
            if fn == 1 && wt == 2 {
                name = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            } else if fn == 2 && wt == 2 {
                var mr = WireReader(data: try reader.readLengthDelimited())
                var mName = "", inType = "", outType = ""
                var cStream = false, sStream = false
                while !mr.isAtEnd {
                    let mt = try mr.readVarint()
                    switch (Int(mt >> 3), Int(mt & 7)) {
                    case (1, 2): mName = String(decoding: try mr.readLengthDelimited(), as: UTF8.self)
                    case (2, 2): inType = String(decoding: try mr.readLengthDelimited(), as: UTF8.self)
                    case (3, 2): outType = String(decoding: try mr.readLengthDelimited(), as: UTF8.self)
                    case (5, 0): cStream = (try mr.readVarint()) != 0
                    case (6, 0): sStream = (try mr.readVarint()) != 0
                    default: try mr.skip(wireType: Int(mt & 7))
                    }
                }
                methods.append(GRPCMethodDescriptor(name: mName, inputType: inType, outputType: outType, clientStreaming: cStream, serverStreaming: sStream))
            } else {
                try reader.skip(wireType: wt)
            }
        }
        return GRPCServiceDescriptor(name: name, fullName: name, methods: methods)
    }

    // MARK: - Low-Level Wire Reader

    struct WireReader {
        let bytes: [UInt8]
        var offset: Int = 0
        init(data: Data) { self.bytes = Array(data) }
        var isAtEnd: Bool { offset >= bytes.count }

        mutating func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < bytes.count && shift < 64 {
                let b = bytes[offset]; offset += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift += 7
            }
            throw GRPCProtobufError.truncatedWireData
        }

        mutating func readFixed32() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw GRPCProtobufError.truncatedWireData }
            let v = UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return v
        }

        mutating func readFixed64() throws -> UInt64 {
            let lo = UInt64(try readFixed32())
            let hi = UInt64(try readFixed32())
            return lo | (hi << 32)
        }

        mutating func readLengthDelimited() throws -> Data {
            let len = Int(try readVarint())
            guard len >= 0, offset + len <= bytes.count else { throw GRPCProtobufError.truncatedWireData }
            let sub = Data(bytes[offset..<(offset + len)])
            offset += len
            return sub
        }

        mutating func skip(wireType: Int) throws {
            switch wireType {
            case 0: _ = try readVarint()
            case 1: _ = try readFixed64()
            case 2: _ = try readLengthDelimited()
            case 5: _ = try readFixed32()
            default: throw GRPCProtobufError.invalidWireType(wireType)
            }
        }
    }
}
