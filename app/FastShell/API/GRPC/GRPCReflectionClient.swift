import Foundation
import WorkbenchConnectors

/// Pure-Swift `grpc.reflection.v1` & `grpc.reflection.v1alpha` Server Reflection client.
enum GRPCReflectionClient {
    private static let v1Path = "/grpc.reflection.v1.ServerReflection/ServerReflectionInfo"
    private static let v1AlphaPath = "/grpc.reflection.v1alpha.ServerReflection/ServerReflectionInfo"

    static func reflect(
        endpoint: GRPCEndpointOptions,
        authority: String,
        metadata: [(String, String)]
    ) async throws -> GRPCSchemaRegistry {
        // 1. Discover reflection endpoint version (v1 -> fallback to v1alpha on UNIMPLEMENTED code 12)
        let listReq = encodeListServicesRequest()
        var activePath = v1Path
        var listResp = try await GRPCHTTP2Client.invoke(
            endpoint: endpoint,
            authority: authority,
            path: activePath,
            metadata: metadata,
            requestFrames: [listReq]
        )

        if listResp.grpcStatus == 12 {
            activePath = v1AlphaPath
            listResp = try await GRPCHTTP2Client.invoke(
                endpoint: endpoint,
                authority: authority,
                path: activePath,
                metadata: metadata,
                requestFrames: [listReq]
            )
        }

        guard listResp.grpcStatus == 0 else {
            let detail = listResp.grpcMessage.isEmpty ? GRPCInvokeResult.statusName(listResp.grpcStatus) : listResp.grpcMessage
            throw APIProblem(localized: "gRPC 反射调用失败 (\(GRPCInvokeResult.statusName(listResp.grpcStatus)))：\(detail)")
        }

        var serviceNames: [String] = []
        for frame in listResp.frames {
            serviceNames.append(contentsOf: try decodeListServicesResponse(frame))
        }
        let businessServices = serviceNames.filter {
            !$0.hasPrefix("grpc.reflection.")
        }
        let targets = businessServices.isEmpty ? serviceNames : businessServices
        guard !targets.isEmpty else {
            throw APIProblem(localized: "gRPC 服务端已启用反射，但未注册任何可调用服务。")
        }

        // 2. Fetch `file_containing_symbol` for all discovered services (batched in one bidi stream!)
        var parsedFilesByName: [String: GRPCFileDescriptor] = [:]
        var pendingDeps: Set<String> = []

        let symbolFrames = targets.map { encodeFileContainingSymbolRequest($0) }
        let symResp = try await GRPCHTTP2Client.invoke(
            endpoint: endpoint,
            authority: authority,
            path: activePath,
            metadata: metadata,
            requestFrames: symbolFrames
        )
        for frame in symResp.frames {
            let rawProtos = try decodeFileDescriptorPayload(frame)
            for protoBytes in rawProtos {
                let fd = try GRPCProtobufCodec.decodeFileDescriptorProto(protoBytes)
                if !fd.name.isEmpty, parsedFilesByName[fd.name] == nil {
                    parsedFilesByName[fd.name] = fd
                    for dep in fd.dependencies where parsedFilesByName[dep] == nil {
                        pendingDeps.insert(dep)
                    }
                }
            }
        }

        // 3. Transitively resolve imported `.proto` dependencies (up to 4 rounds)
        var rounds = 0
        while !pendingDeps.isEmpty && rounds < 4 {
            rounds += 1
            let batch = Array(pendingDeps.subtracting(parsedFilesByName.keys))
            pendingDeps.removeAll()
            guard !batch.isEmpty else { break }

            let depFrames = batch.map { encodeFileByFilenameRequest($0) }
            if let depResp = try? await GRPCHTTP2Client.invoke(
                endpoint: endpoint,
                authority: authority,
                path: activePath,
                metadata: metadata,
                requestFrames: depFrames
            ), depResp.grpcStatus == 0 {
                for frame in depResp.frames {
                    if let rawProtos = try? decodeFileDescriptorPayload(frame) {
                        for protoBytes in rawProtos {
                            if let fd = try? GRPCProtobufCodec.decodeFileDescriptorProto(protoBytes), !fd.name.isEmpty {
                                parsedFilesByName[fd.name] = fd
                                for dep in fd.dependencies where parsedFilesByName[dep] == nil {
                                    pendingDeps.insert(dep)
                                }
                            }
                        }
                    }
                }
            }
        }

        return GRPCSchemaRegistry(files: Array(parsedFilesByName.values))
    }

    // MARK: - Reflection Wire Messages (`ServerReflectionRequest` / `ServerReflectionResponse`)

    private static func encodeListServicesRequest() -> Data {
        // field 7: string list_services = "*"
        var out = Data()
        GRPCProtobufCodec.appendTag(fieldNumber: 7, wireType: 2, to: &out)
        GRPCProtobufCodec.appendVarint(1, to: &out)
        out.append(UInt8(ascii: "*"))
        return out
    }

    private static func encodeFileContainingSymbolRequest(_ symbol: String) -> Data {
        // field 4: string file_containing_symbol
        let bytes = Data(symbol.utf8)
        var out = Data()
        GRPCProtobufCodec.appendTag(fieldNumber: 4, wireType: 2, to: &out)
        GRPCProtobufCodec.appendVarint(UInt64(bytes.count), to: &out)
        out.append(bytes)
        return out
    }

    private static func encodeFileByFilenameRequest(_ filename: String) -> Data {
        // field 3: string file_by_filename
        let bytes = Data(filename.utf8)
        var out = Data()
        GRPCProtobufCodec.appendTag(fieldNumber: 3, wireType: 2, to: &out)
        GRPCProtobufCodec.appendVarint(UInt64(bytes.count), to: &out)
        out.append(bytes)
        return out
    }

    private static func decodeListServicesResponse(_ data: Data) throws -> [String] {
        // ServerReflectionResponse: field 6 = ListServiceResponse, field 7 = ErrorResponse
        var services: [String] = []
        var reader = GRPCProtobufCodec.WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 7)
            if fn == 6 && wt == 2 {
                var lr = GRPCProtobufCodec.WireReader(data: try reader.readLengthDelimited())
                while !lr.isAtEnd {
                    let lt = try lr.readVarint()
                    if Int(lt >> 3) == 1 && Int(lt & 7) == 2 {
                        var sr = GRPCProtobufCodec.WireReader(data: try lr.readLengthDelimited())
                        while !sr.isAtEnd {
                            let st = try sr.readVarint()
                            if Int(st >> 3) == 1 && Int(st & 7) == 2 {
                                let name = String(decoding: try sr.readLengthDelimited(), as: UTF8.self)
                                if !name.isEmpty { services.append(name) }
                            } else {
                                try sr.skip(wireType: Int(st & 7))
                            }
                        }
                    } else {
                        try lr.skip(wireType: Int(lt & 7))
                    }
                }
            } else if fn == 7 && wt == 2 {
                throw try decodeReflectionError(try reader.readLengthDelimited())
            } else {
                try reader.skip(wireType: wt)
            }
        }
        return services
    }

    private static func decodeFileDescriptorPayload(_ data: Data) throws -> [Data] {
        // ServerReflectionResponse: field 4 = FileDescriptorResponse { repeated bytes file_descriptor_proto = 1 }
        var protos: [Data] = []
        var reader = GRPCProtobufCodec.WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fn = Int(tag >> 3), wt = Int(tag & 7)
            if fn == 4 && wt == 2 {
                var fr = GRPCProtobufCodec.WireReader(data: try reader.readLengthDelimited())
                while !fr.isAtEnd {
                    let ft = try fr.readVarint()
                    if Int(ft >> 3) == 1 && Int(ft & 7) == 2 {
                        protos.append(try fr.readLengthDelimited())
                    } else {
                        try fr.skip(wireType: Int(ft & 7))
                    }
                }
            } else if fn == 7 && wt == 2 {
                throw try decodeReflectionError(try reader.readLengthDelimited())
            } else {
                try reader.skip(wireType: wt)
            }
        }
        return protos
    }

    private static func decodeReflectionError(_ data: Data) throws -> Error {
        var msg = ""
        var reader = GRPCProtobufCodec.WireReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            if Int(tag >> 3) == 2 && Int(tag & 7) == 2 {
                msg = String(decoding: try reader.readLengthDelimited(), as: UTF8.self)
            } else {
                try reader.skip(wireType: Int(tag & 7))
            }
        }
        return APIProblem(localized: "gRPC 反射服务端返回错误：\(msg)")
    }
}
