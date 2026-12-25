import Darwin
import Foundation
import WorkbenchConnectors

actor KafkaDaemonPool {
    static let shared = KafkaDaemonPool()

    private struct WireConn: Encodable {
        let bootstrap: String
        let `protocol`: String
        let mechanism: String
        let username: String
        let password: String
        let caPem: String
        let pkcs12Path: String
        let socks5Proxy: String
        let tlsServerName: String
        let schemaRegistryUrl: String
    }

    private struct WireEnvelope<P: Encodable>: Encodable {
        let id: String
        let op: String
        let conn: WireConn
        let params: P?
    }

    private struct WireError: Decodable {
        let code: String
        let message: String?
    }

    private struct RawReplyHead: Decodable {
        let id: String
        let ok: Bool
        let error: WireError?
    }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutTask: Task<Void, Never>?
    private var scratch: JDBCScratch?
    private var binaryPath: String?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]

    func shutdown() {
        stdoutTask?.cancel()
        stdoutTask = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        if let proc = process, proc.isRunning {
            kill(proc.processIdentifier, SIGTERM)
        }
        process = nil
        scratch = nil
        binaryPath = nil
        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: KafkaClientError.transport)
        }
    }

    func execute(
        executable: URL,
        operation: String,
        connection: KafkaConnection,
        password: String?,
        arguments: [Data]
    ) async throws -> [KafkaRow] {
        try ensureRunning(executable: executable)
        let reqID = UUID().uuidString
        let lineData = try buildRequestLine(
            id: reqID,
            operation: operation,
            connection: connection,
            password: password,
            arguments: arguments
        )
        let rawLine: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                pending[reqID] = continuation
                guard let writer = stdinHandle else {
                    pending.removeValue(forKey: reqID)
                    continuation.resume(throwing: KafkaClientError.transport)
                    return
                }
                do {
                    try writer.write(contentsOf: lineData)
                } catch {
                    pending.removeValue(forKey: reqID)
                    shutdown()
                    continuation.resume(throwing: KafkaClientError.transport)
                }
            }
        } onCancel: {
            Task { await self.cancelRequest(reqID) }
        }

        return try decodeResponseLine(rawLine, operation: operation)
    }

    func executeDaemonJSON(
        executable: URL,
        operation: String,
        connection: KafkaConnection,
        password: String?,
        paramsData: Data
    ) async throws -> Data {
        try ensureRunning(executable: executable)
        let reqID = UUID().uuidString
        let conn = WireConn(
            bootstrap: connection.bootstrap,
            protocol: connection.protocolName,
            mechanism: connection.mechanismName,
            username: connection.username,
            password: password ?? "",
            caPem: connection.caPEM ?? "",
            pkcs12Path: connection.clientPKCS12 ?? "",
            socks5Proxy: connection.socks5Proxy ?? "",
            tlsServerName: connection.tlsServerName ?? "",
            schemaRegistryUrl: connection.schemaRegistry ?? ""
        )
        let connObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(conn))
        let paramsObj = (try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any]) ?? [:]
        let envelope: [String: Any] = [
            "id": reqID,
            "op": operation,
            "conn": connObj,
            "params": paramsObj
        ]
        var lineData = try JSONSerialization.data(withJSONObject: envelope)
        lineData.append(10)

        let rawLine: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                pending[reqID] = continuation
                guard let writer = stdinHandle else {
                    pending.removeValue(forKey: reqID)
                    continuation.resume(throwing: KafkaClientError.transport)
                    return
                }
                do {
                    try writer.write(contentsOf: lineData)
                } catch {
                    pending.removeValue(forKey: reqID)
                    shutdown()
                    continuation.resume(throwing: KafkaClientError.transport)
                }
            }
        } onCancel: {
            Task { await self.cancelRequest(reqID) }
        }

        guard let root = try JSONSerialization.jsonObject(with: rawLine) as? [String: Any] else {
            throw KafkaClientError.transport
        }
        if let ok = root["ok"] as? Bool, !ok {
            let errObj = root["error"] as? [String: Any]
            let code = (errObj?["code"] as? String) ?? "KAFKA_ERROR"
            throw KafkaClientError.remote(Data(code.utf8))
        }
        let payload = (root["data"] as? [String: Any]) ?? [:]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func cancelRequest(_ id: String) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        }
    }

    private func ensureRunning(executable: URL) throws {
        if let proc = process, proc.isRunning, binaryPath == executable.path, stdinHandle != nil {
            return
        }
        shutdown()
        let tempScratch = try JDBCScratch(prefix: "fastshell-kafka-daemon")
        let inPipe = Pipe()
        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = ["--daemon"]
        proc.environment = ["PATH": "/usr/bin:/bin", "HOME": tempScratch.url.path, "TMPDIR": tempScratch.url.path]
        proc.currentDirectoryURL = tempScratch.url
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try proc.run()

        self.scratch = tempScratch
        self.process = proc
        self.binaryPath = executable.path
        self.stdinHandle = inPipe.fileHandleForWriting

        let reader = outPipe.fileHandleForReading
        self.stdoutTask = Task.detached(priority: .utility) { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = (try? reader.availableData) ?? Data()
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if !line.isEmpty {
                        await self?.deliverLine(line)
                    }
                }
            }
            await self?.handleEOF()
        }
    }

    private func deliverLine(_ line: Data) {
        guard let head = try? JSONDecoder().decode(RawReplyHead.self, from: line) else { return }
        guard let cont = pending.removeValue(forKey: head.id) else { return }
        if head.ok {
            cont.resume(returning: line)
        } else {
            let code = head.error?.code ?? "KAFKA_ERROR"
            cont.resume(throwing: KafkaClientError.remote(Data(code.utf8)))
        }
    }

    private func handleEOF() {
        let waiters = pending
        pending.removeAll()
        process = nil
        stdinHandle = nil
        for (_, cont) in waiters {
            cont.resume(throwing: KafkaClientError.transport)
        }
    }

    // MARK: - JSON-Lines Request & Response Mapping

    private struct EmptyParams: Encodable {}

    private func buildRequestLine(
        id: String,
        operation: String,
        connection: KafkaConnection,
        password: String?,
        arguments: [Data]
    ) throws -> Data {
        func argStr(_ idx: Int) -> String {
            guard arguments.indices.contains(idx) else { return "" }
            return String(decoding: arguments[idx], as: UTF8.self)
        }
        let conn = WireConn(
            bootstrap: connection.bootstrap,
            protocol: connection.protocolName,
            mechanism: connection.mechanismName,
            username: connection.username,
            password: password ?? "",
            caPem: connection.caPEM ?? "",
            pkcs12Path: connection.clientPKCS12 ?? "",
            socks5Proxy: connection.socks5Proxy ?? "",
            tlsServerName: connection.tlsServerName ?? "",
            schemaRegistryUrl: connection.schemaRegistry ?? ""
        )
        let encoder = JSONEncoder()
        var payload: Data

        switch operation {
        case "health", "topics", "groups":
            payload = try encoder.encode(WireEnvelope<EmptyParams>(id: id, op: operation, conn: conn, params: nil))
        case "topic", "configs", "deleteTopic":
            struct P: Encodable { let topic: String }
            payload = try encoder.encode(WireEnvelope(id: id, op: operation, conn: conn, params: P(topic: argStr(0))))
        case "group", "deleteGroup":
            struct P: Encodable { let group: String }
            payload = try encoder.encode(WireEnvelope(id: id, op: operation, conn: conn, params: P(group: argStr(0))))
        case "schema":
            struct P: Encodable { let id: Int64 }
            payload = try encoder.encode(WireEnvelope(id: id, op: operation, conn: conn, params: P(id: Int64(argStr(0)) ?? -1)))
        case "createTopic":
            struct P: Encodable { let topic: String; let partitions: Int32; let replicationFactor: Int16 }
            payload = try encoder.encode(WireEnvelope(
                id: id, op: operation, conn: conn,
                params: P(topic: argStr(0), partitions: Int32(argStr(1)) ?? 1, replicationFactor: Int16(argStr(2)) ?? 1)
            ))
        case "createPartitions":
            struct P: Encodable { let topic: String; let totalPartitions: Int }
            payload = try encoder.encode(WireEnvelope(
                id: id, op: operation, conn: conn,
                params: P(topic: argStr(0), totalPartitions: Int(argStr(1)) ?? 1)
            ))
        case "alterTopicConfigs":
            // Send raw configs JSON inline via JSONSerialization dictionary
            let cfgRaw = arguments.indices.contains(1) ? arguments[1] : Data("[]".utf8)
            let cfgObj = try JSONSerialization.jsonObject(with: cfgRaw)
            let dict: [String: Any] = [
                "id": id,
                "op": operation,
                "conn": try JSONSerialization.jsonObject(with: encoder.encode(conn)),
                "params": ["topic": argStr(0), "configs": cfgObj]
            ]
            payload = try JSONSerialization.data(withJSONObject: dict)
        case "resetGroupOffsets":
            struct P: Encodable {
                let group: String
                let topic: String
                let partitions: [Int32]?
                let mode: String
                let value: Int64
            }
            let pCSV = argStr(2).trimmingCharacters(in: .whitespaces)
            let parts: [Int32]? = pCSV.isEmpty ? nil : pCSV.split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            let val = Int64(argStr(4)) ?? 0
            payload = try encoder.encode(WireEnvelope(
                id: id, op: operation, conn: conn,
                params: P(group: argStr(0), topic: argStr(1), partitions: parts, mode: argStr(3), value: val)
            ))
        case "receive", "fetch":
            struct P: Encodable {
                let topic: String
                let partition: Int32?
                let mode: String
                let point: Int64
                let limit: Int
                let cursorCsv: String?
                let decodeFormat: String
                let localSchemaKind: String?
                let localSchemaText: String?
                let protobufMessageType: String?
            }
            let pOpt = argStr(1).isEmpty ? nil : Int32(argStr(1))
            let pt = Int64(argStr(3)) ?? 0
            let lim = Int(argStr(4)) ?? 100
            let cur = operation == "receive" ? argStr(5) : nil
            let sBase = operation == "receive" ? 6 : 5
            let sKind = argStr(sBase).isEmpty ? nil : argStr(sBase)
            let sText = argStr(sBase + 1).isEmpty ? nil : argStr(sBase + 1)
            let sMsg = argStr(sBase + 2).isEmpty ? nil : argStr(sBase + 2)
            payload = try encoder.encode(WireEnvelope(
                id: id, op: operation, conn: conn,
                params: P(
                    topic: argStr(0),
                    partition: pOpt,
                    mode: argStr(2),
                    point: pt,
                    limit: lim,
                    cursorCsv: cur,
                    decodeFormat: "auto",
                    localSchemaKind: sKind,
                    localSchemaText: sText,
                    protobufMessageType: sMsg
                )
            ))
        case "produce":
            let partOpt: Any = argStr(1).isEmpty ? NSNull() : (Int32(argStr(1)) ?? 0)
            let keyNull = argStr(2) == "true"
            let valNull = argStr(3) == "true"
            let keyB64: Any = keyNull ? NSNull() : (arguments.indices.contains(4) ? arguments[4].base64EncodedString() : "")
            let valB64: Any = valNull ? NSNull() : (arguments.indices.contains(5) ? arguments[5].base64EncodedString() : "")
            var paramsDict: [String: Any] = [
                "topic": argStr(0),
                "keyBase64": keyB64,
                "valueBase64": valB64
            ]
            if !(partOpt is NSNull) { paramsDict["partition"] = partOpt }
            if arguments.indices.contains(6), !arguments[6].isEmpty,
               let hdrObj = try? JSONSerialization.jsonObject(with: arguments[6]) {
                paramsDict["headers"] = hdrObj
            }
            let dict: [String: Any] = [
                "id": id,
                "op": operation,
                "conn": try JSONSerialization.jsonObject(with: encoder.encode(conn)),
                "params": paramsDict
            ]
            payload = try JSONSerialization.data(withJSONObject: dict)
        default:
            throw KafkaClientError.requestLimit
        }
        payload.append(10)
        return payload
    }

    private func decodeResponseLine(_ line: Data, operation: String) throws -> [KafkaRow] {
        guard let root = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw KafkaClientError.transport
        }
        let dataObj = root["data"]
        func row(_ kind: String, _ strings: [String]) -> KafkaRow {
            KafkaRow(kind: kind, fields: strings.map { Data($0.utf8) })
        }

        switch operation {
        case "health":
            guard let d = dataObj as? [String: Any] else { return [] }
            var out: [KafkaRow] = [row("health", [d["clusterId"] as? String ?? "", d["controllerId"] as? String ?? ""])]
            if let brokers = d["brokers"] as? [[String: Any]] {
                for b in brokers {
                    out.append(row("broker", [
                        b["nodeId"] as? String ?? "",
                        b["host"] as? String ?? "",
                        b["port"] as? String ?? "",
                        b["rack"] as? String ?? ""
                    ]))
                }
            }
            return out

        case "topics":
            guard let d = dataObj as? [String: Any] else { return [] }
            var out: [KafkaRow] = []
            if let items = d["topics"] as? [[String: Any]] {
                for t in items {
                    let internalFlag = (t["internal"] as? Bool == true) ? "true" : "false"
                    out.append(row("topic", [t["name"] as? String ?? "", internalFlag]))
                }
            }
            if d["limited"] as? Bool == true { out.append(KafkaRow(kind: "limited", fields: [])) }
            return out

        case "topic":
            guard let d = dataObj as? [String: Any], let parts = d["partitions"] as? [[String: Any]] else { return [] }
            return parts.map { p in
                row("partition", [
                    String((p["partition"] as? NSNumber)?.intValue ?? 0),
                    p["leader"] as? String ?? "",
                    p["replicas"] as? String ?? "",
                    p["isr"] as? String ?? "",
                    String((p["startOffset"] as? NSNumber)?.int64Value ?? 0),
                    String((p["endOffset"] as? NSNumber)?.int64Value ?? 0)
                ])
            }

        case "configs":
            guard let d = dataObj as? [String: Any], let cfgs = d["configs"] as? [[String: Any]] else { return [] }
            return cfgs.map { c in
                row("config", [
                    c["key"] as? String ?? "",
                    c["value"] as? String ?? "",
                    c["source"] as? String ?? "",
                    (c["sensitive"] as? Bool == true) ? "true" : "false"
                ])
            }

        case "groups":
            guard let d = dataObj as? [String: Any] else { return [] }
            var out: [KafkaRow] = []
            if let items = d["groups"] as? [[String: Any]] {
                for g in items {
                    out.append(row("group", [g["groupId"] as? String ?? "", g["state"] as? String ?? ""]))
                }
            }
            if d["limited"] as? Bool == true { out.append(KafkaRow(kind: "limited", fields: [])) }
            return out

        case "group":
            guard let d = dataObj as? [String: Any] else { return [] }
            var out: [KafkaRow] = []
            if let members = d["members"] as? [[String: Any]] {
                for m in members {
                    out.append(row("member", [
                        m["memberId"] as? String ?? "",
                        m["clientId"] as? String ?? "",
                        m["clientHost"] as? String ?? "",
                        m["assigned"] as? String ?? ""
                    ]))
                }
            }
            if let offsets = d["offsets"] as? [[String: Any]] {
                for o in offsets {
                    out.append(row("offset", [
                        o["topic"] as? String ?? "",
                        String((o["partition"] as? NSNumber)?.intValue ?? 0),
                        o["committed"] as? String ?? "",
                        o["endOffset"] as? String ?? "",
                        o["lag"] as? String ?? ""
                    ]))
                }
            }
            return out

        case "resetGroupOffsets":
            guard let d = dataObj as? [String: Any],
                  let topic = d["topic"] as? String,
                  let parts = d["partitions"] as? [[String: Any]] else { return [] }
            return parts.map { item in
                row("offset", [
                    topic,
                    String((item["partition"] as? NSNumber)?.intValue ?? 0),
                    String((item["offset"] as? NSNumber)?.int64Value ?? 0),
                    String((item["endOffset"] as? NSNumber)?.int64Value ?? 0),
                    String((item["lag"] as? NSNumber)?.int64Value ?? 0)
                ])
            }

        case "produce":
            guard let d = dataObj as? [String: Any] else { return [] }
            return [row("produced", [
                String((d["partition"] as? NSNumber)?.intValue ?? 0),
                String((d["offset"] as? NSNumber)?.int64Value ?? 0)
            ])]

        case "schema":
            if let dataObj {
                let raw = try JSONSerialization.data(withJSONObject: dataObj)
                return [KafkaRow(kind: "schema", fields: [raw])]
            }
            return []

        case "receive", "fetch":
            guard let d = dataObj as? [String: Any] else { return [] }
            var out: [KafkaRow] = []
            if let cursors = d["cursors"] as? [String: Any] {
                for k in cursors.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
                    if let num = cursors[k] as? NSNumber {
                        out.append(row("cursor", [k, String(num.int64Value)]))
                    }
                }
            }
            if let records = d["records"] as? [[String: Any]] {
                for rec in records {
                    out.append(Self.decodeRecordRow(from: rec))
                }
            }
            return out

        default:
            return []
        }
    }

    static func decodeRecordRow(from rec: [String: Any]) -> KafkaRow {
        let partStr = String((rec["partition"] as? NSNumber)?.intValue ?? 0)
        let offStr = String((rec["offset"] as? NSNumber)?.int64Value ?? 0)
        let tsStr = String((rec["timestampMs"] as? NSNumber)?.int64Value ?? -1)
        let keyNull = (rec["keyNull"] as? Bool == true)
        let valNull = (rec["valueNull"] as? Bool == true)
        let keyData: Data = if keyNull { Data() }
        else if let b64 = rec["keyBase64"] as? String, let dec = Data(base64Encoded: b64) { dec }
        else if let s = rec["key"] as? String { Data(s.utf8) }
        else { Data() }

        let valData: Data = if valNull { Data() }
        else if let b64 = rec["valueBase64"] as? String, let dec = Data(base64Encoded: b64) { dec }
        else if let s = rec["value"] as? String { Data(s.utf8) }
        else { Data() }

        let hdrSummary = rec["headersSummary"] as? String ?? ""
        let hdrJSON: Data = if let hdrArr = rec["headers"],
                               let encoded = try? JSONSerialization.data(withJSONObject: hdrArr) {
            encoded
        } else {
            Data("[]".utf8)
        }
        let decodedJSON = rec["decodedJson"] as? String ?? ""
        let schemaIDStr = (rec["schemaId"] as? NSNumber).map { String($0.int64Value) } ?? ""
        let schemaFmt = rec["schemaFormat"] as? String ?? ""
        let compression = rec["compression"] as? String ?? ""
        let decompressedVal = rec["decompressedValue"] as? String ?? ""

        return KafkaRow(kind: "record", fields: [
            Data(partStr.utf8),
            Data(offStr.utf8),
            Data(tsStr.utf8),
            keyData,
            valData,
            Data((keyNull ? "true" : "false").utf8),
            Data((valNull ? "true" : "false").utf8),
            Data(hdrSummary.utf8),
            hdrJSON,
            Data(decodedJSON.utf8),
            Data(schemaIDStr.utf8),
            Data(schemaFmt.utf8),
            Data(compression.utf8),
            Data(decompressedVal.utf8)
        ])
    }
}
