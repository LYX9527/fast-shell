import Foundation
import WorkbenchCore

public struct HTTPConnector: Connector {
    public static let id = ConnectorID(rawValue: "fastshell.http")
    public init() {}

    public func connect(_ configuration: HTTPTransport.CookieSession?, credential: HTTPTransport.ClientIdentity?) async throws -> HTTPConnectorSession {
        try Task.checkCancellation()
        return HTTPConnectorSession(cookies: configuration, identity: credential)
    }
}

public struct HTTPOperation: ConnectorOperation {
    // May include resolved authentication headers. Never persist or log this request.
    let urlRequest: URLRequest
    let followsRedirects: Bool
    let tunnelLocalPort: UInt16?
    let insecureSkipTLSVerify: Bool
    let customCAPEM: String?
    public var effect: ConnectorOperationEffect { .unknown }

    public init(urlRequest: URLRequest, followsRedirects: Bool,
                tunnelLocalPort: UInt16? = nil,
                insecureSkipTLSVerify: Bool = false,
                customCAPEM: String? = nil) {
        self.urlRequest = urlRequest
        self.followsRedirects = followsRedirects
        self.tunnelLocalPort = tunnelLocalPort
        self.insecureSkipTLSVerify = insecureSkipTLSVerify
        self.customCAPEM = customCAPEM
    }
}

/// HTTP does not have an object tree or a persistent socket. A session owns one in-flight request
/// and only borrows the tab's optional cookie storage.
public actor HTTPConnectorSession: OperationSession {
    private var cookies: HTTPTransport.CookieSession?
    private var identity: HTTPTransport.ClientIdentity?
    private var pending: Task<HTTPTransport.Response, Error>?
    private var closed = false

    fileprivate init(cookies: HTTPTransport.CookieSession?, identity: HTTPTransport.ClientIdentity?) {
        (self.cookies, self.identity) = (cookies, identity)
    }

    public func performOperation(_ operation: HTTPOperation) async throws -> HTTPTransport.Response {
        try Task.checkCancellation()
        guard !closed, pending == nil else { throw APIProblem(localized: "HTTP 会话已关闭或请求仍在运行。") }
        let request = Task { [cookies, identity] in
            try await HTTPTransport.send(operation, cookieSession: cookies, clientIdentity: identity)
        }
        pending = request
        defer { pending = nil }
        return try await withTaskCancellationHandler {
            let response = try await request.value
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            return response
        } onCancel: {
            request.cancel()
        }
    }

    public func close() {
        closed = true
        pending?.cancel()
        identity = nil
        cookies = nil
    }
}
