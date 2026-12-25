import Foundation
import Observation
import WorkbenchConnectors

@MainActor @Observable
final class GRPCWorkbenchController {
    var registry = GRPCSchemaRegistry()
    var reflecting = false
    var invoking = false
    var errorMessage: String?
    var invokeResult: GRPCInvokeResult?
    var verdicts: [APIVerdict] = []
    @ObservationIgnored private var invokeTask: Task<Void, Never>?

    func cancelInvoke() {
        invokeTask?.cancel()
        invokeTask = nil
        invoking = false
    }

    func restoreInlineProtoIfNeeded(session: APISession) {
        guard registry.services.isEmpty,
              let cfg = session.request.grpcConfig,
              let savedProto = cfg.protoSourceText, !savedProto.isEmpty,
              let parsed = try? GRPCProtoParser.parse(source: savedProto, fileName: cfg.protoFileName ?? "inline.proto") else {
            return
        }
        applyLoadedRegistry(GRPCSchemaRegistry(files: [parsed]), session: session)
    }

    func loadProtoFromFile(_ url: URL, session: APISession) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            try loadProtoSource(text, fileName: url.lastPathComponent, session: session)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadProtoSource(_ text: String, fileName: String, session: APISession) throws {
        let parsed = try GRPCProtoParser.parse(source: text, fileName: fileName)
        var cfg = session.request.grpcConfig ?? GRPCRequestConfig()
        cfg.protoFileName = fileName
        cfg.protoSourceText = text
        session.request.grpcConfig = cfg
        applyLoadedRegistry(GRPCSchemaRegistry(files: [parsed]), session: session)
        errorMessage = nil
    }

    func applyLoadedRegistry(_ loaded: GRPCSchemaRegistry, session: APISession) {
        registry = loaded
        guard let firstSvc = loaded.services.first else { return }
        var cfg = session.request.grpcConfig ?? GRPCRequestConfig()
        if !loaded.services.contains(where: { $0.fullName == cfg.serviceName }) {
            cfg.serviceName = firstSvc.fullName
        }
        if let activeSvc = loaded.services.first(where: { $0.fullName == cfg.serviceName }) ?? loaded.services.first,
           let firstMethod = activeSvc.methods.first,
           !activeSvc.methods.contains(where: { $0.name == cfg.methodName }) {
            cfg.methodName = firstMethod.name
            let trimmed = cfg.payloadJSON.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "{}" {
                cfg.payloadJSON = loaded.sampleJSON(forMessageType: firstMethod.inputType)
            }
        }
        session.request.grpcConfig = cfg
    }

    func reflectServer(session: APISession, library: APILibrary, store: ProfileStore) async {
        errorMessage = nil
        reflecting = true
        defer { reflecting = false }
        var release: (@Sendable () -> Void)?
        defer { release?() }
        do {
            let prep = try await prepareEndpointAndMetadata(session: session, library: library, store: store)
            release = prep.release
            let loaded = try await GRPCReflectionClient.reflect(
                endpoint: prep.endpoint,
                authority: prep.authority,
                metadata: prep.metadata
            )
            applyLoadedRegistry(loaded, session: session)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startInvoke(
        service: GRPCServiceDescriptor,
        method: GRPCMethodDescriptor,
        session: APISession,
        library: APILibrary,
        store: ProfileStore
    ) {
        errorMessage = nil
        invoking = true
        let activeRegistry = registry
        invokeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.invoking = false }
            var release: (@Sendable () -> Void)?
            defer { release?() }
            do {
                let prep = try await self.prepareEndpointAndMetadata(session: session, library: library, store: store)
                release = prep.release
                let cfg = session.request.grpcConfig ?? GRPCRequestConfig()
                let expandedPayload = try APITransport.expandTemplate(
                    cfg.payloadJSON,
                    environment: prep.variables,
                    limit: 512 * 1024
                )
                let wireReq = try GRPCProtobufCodec.encodeJSON(
                    expandedPayload,
                    messageType: method.inputType,
                    registry: activeRegistry
                )
                let rpcPath = "/\(service.fullName)/\(method.name)"
                let rawResp = try await GRPCHTTP2Client.invoke(
                    endpoint: prep.endpoint,
                    authority: prep.authority,
                    path: rpcPath,
                    metadata: prep.metadata,
                    requestFrames: [wireReq]
                )

                var decodedObjects: [[String: Any]] = []
                var decodedStrings: [String] = []
                for frame in rawResp.frames {
                    let obj = try GRPCProtobufCodec.decodeToJSONObject(frame, messageType: method.outputType, registry: activeRegistry)
                    decodedObjects.append(obj)
                    if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                        decodedStrings.append(String(decoding: d, as: UTF8.self))
                    }
                }

                let combinedObj: Any = (method.serverStreaming || decodedObjects.count > 1)
                    ? decodedObjects
                    : (decodedObjects.first ?? [String: Any]())
                let combinedData = (try? JSONSerialization.data(withJSONObject: combinedObj, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
                let combinedText = String(decoding: combinedData, as: UTF8.self)

                self.invokeResult = GRPCInvokeResult(
                    grpcStatus: rawResp.grpcStatus,
                    grpcMessage: rawResp.grpcMessage,
                    httpStatus: rawResp.httpStatus,
                    elapsedMs: rawResp.elapsedMs,
                    responseHeaders: rawResp.responseHeaders,
                    trailers: rawResp.trailers,
                    messagesJSON: decodedStrings,
                    combinedJSONText: combinedText,
                    routedViaTunnel: prep.endpoint.routedViaTunnel
                )

                var allVerdicts = APIAssertions.evaluate(
                    session.request.assertions,
                    status: rawResp.grpcStatus == 0 ? 200 : (400 + min(199, rawResp.grpcStatus)),
                    headers: rawResp.responseHeaders + rawResp.trailers,
                    body: combinedData,
                    elapsed: Double(rawResp.elapsedMs) / 1000.0
                )
                var mergedVars = prep.variables
                if let extracted = try? APIAssertions.extract(session.request.extractions, body: combinedData), !extracted.isEmpty {
                    mergedVars.merge(extracted) { _, new in new }
                    if let envID = session.environmentID {
                        _ = try? library.applyExtractedVariables(extracted, to: envID)
                    }
                }
                if !session.request.crossStackAssertions.isEmpty {
                    let cross = await APICrossStackContextRegistry.evaluate(
                        session.request.crossStackAssertions,
                        variables: mergedVars
                    )
                    allVerdicts.append(contentsOf: cross)
                }
                self.verdicts = allVerdicts
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func prepareEndpointAndMetadata(
        session: APISession,
        library: APILibrary,
        store: ProfileStore
    ) async throws -> (
        endpoint: GRPCEndpointOptions,
        authority: String,
        metadata: [(String, String)],
        variables: [String: String],
        release: (@Sendable () -> Void)?
    ) {
        let env = library.environment(session.environmentID)
        var vars = try env?.resolved() ?? [:]
        if let preAuth = session.request.preRequestAuth, preAuth.mode != .none {
            let extra = try await APIPreRequestTokenCoordinator.shared.resolveVariables(
                config: preAuth,
                library: library,
                baseVariables: vars,
                fallbackSSH: session.request.sshProfileID ?? env?.sshProfileID
            )
            vars.merge(extra) { _, new in new }
        }
        let cfg = session.request.grpcConfig ?? GRPCRequestConfig()
        let expandedTarget = try APITransport.expandTemplate(cfg.target, environment: vars, limit: 2048)
        let parsed = try GRPCEndpointOptions.parseTarget(expandedTarget, defaultTLS: cfg.useTLS)
        let authority = "\(parsed.host):\(parsed.port)"

        var meta: [(String, String)] = []
        for field in cfg.metadata where field.enabled && !field.key.trimmingCharacters(in: .whitespaces).isEmpty {
            let val = try APITransport.expandTemplate(field.value, environment: vars, limit: 8192)
            meta.append((field.key.trimmingCharacters(in: .whitespaces), val))
        }

        var endpoint = GRPCEndpointOptions(
            host: parsed.host,
            port: parsed.port,
            useTLS: parsed.useTLS,
            tlsServerName: parsed.host,
            insecureSkipTLSVerify: session.request.insecureSkipTLSVerify,
            customCAPEM: session.request.customCAPEM,
            timeoutSeconds: session.request.timeout
        )

        var releaseTunnel: (@Sendable () -> Void)?
        if let sshID = session.request.sshProfileID ?? env?.sshProfileID {
            let lease = try await SSHTunnelBroker.shared.acquire(
                sshProfileID: sshID,
                remoteHost: parsed.host,
                remotePort: parsed.port,
                label: "gRPC · \(authority)"
            )
            endpoint.host = "127.0.0.1"
            endpoint.port = lease.localPort
            endpoint.routedViaTunnel = true
            releaseTunnel = { lease.release() }
        } else if let k8sTarget = session.request.k8sTunnel,
                  !k8sTarget.targetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let k8sLease = try await K8sTunnelBroker.shared.acquire(target: k8sTarget, using: store)
            endpoint.host = "127.0.0.1"
            endpoint.port = k8sLease.localPort
            endpoint.routedViaTunnel = true
            releaseTunnel = { k8sLease.release() }
        }

        return (endpoint, authority, meta, vars, releaseTunnel)
    }
}
