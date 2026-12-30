import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security
import SwiftUI

@MainActor
struct APIOAuthSheet: View {
    @APIViewLocalization private var localized
    let onToken: @MainActor (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var flow = APIOAuthFlow()
    @State private var authorizationEndpoint = ""
    @State private var tokenEndpoint = ""
    @State private var clientID = ""
    @State private var scope = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 5) {
                Text("OAuth 2.0 授权").font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("使用支持 PKCE（S256）的公共客户端，不需要客户端密钥。令牌过期后需重新授权。")
                    .foregroundStyle(PanelPalette.muted)
            }
            VStack(alignment: .leading, spacing: 9) {
                field("授权端点", placeholder: "https://…/authorize", text: $authorizationEndpoint)
                field("令牌端点", placeholder: "https://…/token", text: $tokenEndpoint)
                field("客户端 ID", placeholder: "Client ID", text: $clientID)
                field("权限范围（可选）", placeholder: "多个 scope 用空格分隔", text: $scope)
            }.disabled(flow.isBusy)
            VStack(alignment: .leading, spacing: 5) {
                Text("将此回调 URI 注册到 OAuth 客户端：").foregroundStyle(PanelPalette.muted)
                Text(verbatim: APIOAuthAttempt.redirectURI)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(PanelPalette.accent)
            }
            if let status = flow.status {
                Text(status).foregroundStyle(flow.isBusy ? PanelPalette.muted : PanelPalette.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) {
                    flow.cancel()
                    dismiss()
                }
                WorkbenchAction("在浏览器授权", primary: true) {
                    flow.start(authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
                               clientID: clientID, scope: scope) { [onToken, dismiss] token in
                        try onToken(token)
                        dismiss()
                    }
                }.disabled(flow.isBusy || [authorizationEndpoint, tokenEndpoint, clientID].contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
            }
        }
        .padding(20).frame(width: 500, alignment: .leading)
        .font(.system(size: 12)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
        .onDisappear { flow.cancel() }
    }

    private func field(_ label: LocalizedStringResource, placeholder: LocalizedStringResource, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).foregroundStyle(PanelPalette.muted).accessibilityHidden(true)
            WorkbenchField(label: localized(label), text: text, placeholder: localized(placeholder))
        }
    }
}

@Observable @MainActor
private final class APIOAuthFlow {
    private(set) var isBusy = false
    private(set) var status: LocalizedStringResource?
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var browser: ASWebAuthenticationSession?
    @ObservationIgnored private var presentation: APIOAuthPresentation?
    @ObservationIgnored private var exchange: Task<Void, Never>?

    func start(authorizationEndpoint: String, tokenEndpoint: String, clientID: String, scope: String,
               onToken: @escaping @MainActor (String) throws -> Void) {
        guard !isBusy else { return }
        do {
            let attempt = try APIOAuthAttempt(authorizationEndpoint: authorizationEndpoint,
                                             tokenEndpoint: tokenEndpoint, clientID: clientID, scope: scope)
            guard let window = NSApp.keyWindow else { throw APIOAuthFailure.browser }
            let id = UUID()
            let complete: ASWebAuthenticationSession.CompletionHandler = { [weak self] url, error in
                Task { @MainActor in
                    self?.receive(url, error: error, id: id, attempt: attempt, onToken: onToken)
                }
            }
            let session: ASWebAuthenticationSession
            if #available(macOS 14.4, *) {
                session = ASWebAuthenticationSession(url: attempt.authorizationURL,
                    callback: .customScheme(APIOAuthAttempt.redirectScheme), completionHandler: complete)
            } else {
                session = ASWebAuthenticationSession(url: attempt.authorizationURL,
                    callbackURLScheme: APIOAuthAttempt.redirectScheme, completionHandler: complete)
            }
            let provider = APIOAuthPresentation(window: window)
            session.presentationContextProvider = provider
            session.prefersEphemeralWebBrowserSession = true
            attemptID = id
            presentation = provider
            browser = session
            isBusy = true
            status = "等待浏览器授权…"
            guard session.start() else { throw APIOAuthFailure.browser }
        } catch {
            cancel()
            status = (error as? APIOAuthFailure ?? .browser).message
        }
    }

    func cancel() {
        attemptID = nil
        browser?.cancel()
        browser = nil
        presentation = nil
        exchange?.cancel()
        exchange = nil
        isBusy = false
        status = nil
    }

    private func receive(_ url: URL?, error: Error?, id: UUID, attempt: APIOAuthAttempt,
                         onToken: @escaping @MainActor (String) throws -> Void) {
        guard id == attemptID, browser != nil else { return }
        browser = nil
        presentation = nil
        do {
            if let error {
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { throw APIOAuthFailure.cancelled }
                throw APIOAuthFailure.browser
            }
            guard let url else { throw APIOAuthFailure.callback }
            let code = try attempt.authorizationCode(from: url)
            status = "正在交换访问令牌…"
            exchange = Task { [weak self] in
                do {
                    let token = try await attempt.accessToken(for: code)
                    guard !Task.isCancelled, let self, self.attemptID == id else { return }
                    do { try onToken(token) }
                    catch { throw APIOAuthFailure.save }
                    self.finish()
                } catch {
                    guard !Task.isCancelled, let self, self.attemptID == id else { return }
                    self.finish(error as? APIOAuthFailure ?? .exchange)
                }
            }
        } catch {
            finish(error as? APIOAuthFailure ?? .callback)
        }
    }

    private func finish(_ failure: APIOAuthFailure? = nil) {
        attemptID = nil
        exchange = nil
        isBusy = false
        status = failure?.message
    }
}

@MainActor
private final class APIOAuthPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    private weak var anchor: NSWindow?

    init(window: NSWindow) { anchor = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }
}

private enum APIOAuthFailure: Error {
    case endpoints, authorizationParameters, clientID, randomness, browser, cancelled, callback, denied, exchange, save

    var message: LocalizedStringResource {
        switch self {
        case .endpoints: "请输入有效的 HTTPS 端点，不可包含账号、密码或片段。"
        case .authorizationParameters: "端点 URL 不可预填 OAuth 参数。请核对端点配置。"
        case .clientID: "请输入有效的公共客户端 ID。"
        case .randomness: "无法安全地生成授权参数，请重试。"
        case .browser: "无法完成浏览器授权，请重试。"
        case .cancelled: "已取消浏览器授权。"
        case .callback: "授权回调无效，请检查注册的回调 URI，再重新授权。"
        case .denied: "授权未获批准。请检查客户端配置和权限范围。"
        case .exchange: "未能获取有效的 Bearer 令牌。请检查令牌端点和客户端配置。"
        case .save: "无法将访问令牌保存到钥匙串，请重试。"
        }
    }
}

private struct APIOAuthAttempt: Sendable {
    static let redirectScheme = "fastshell-api"
    static let redirectURI = "fastshell-api://oauth/callback"
    private static let responseLimit = 128 * 1024
    private static let reservedParameters: Set<String> = [
        "response_type", "response_mode", "client_id", "client_secret", "redirect_uri", "scope", "state",
        "code_challenge", "code_challenge_method", "code_verifier", "grant_type", "code", "access_token",
        "refresh_token", "id_token", "client_assertion", "client_assertion_type", "request", "request_uri",
    ]

    let authorizationURL: URL
    private let tokenURL: URL
    private let clientID: String
    private let state: String
    private let verifier: String

    init(authorizationEndpoint: String, tokenEndpoint: String, clientID: String, scope: String) throws {
        var authorization = try Self.endpoint(authorizationEndpoint)
        let token = try Self.endpoint(tokenEndpoint)
        guard let tokenURL = token.url else { throw APIOAuthFailure.endpoints }
        let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, clientID.utf8.count <= 2048, scope.utf8.count <= 4096,
              !clientID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !scope.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw APIOAuthFailure.clientID }

        let state = try Self.randomValue()
        let verifier = try Self.randomValue()
        var fields = [
            ("response_type", "code"), ("client_id", clientID), ("redirect_uri", Self.redirectURI),
            ("state", state), ("code_challenge", Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            ("code_challenge_method", "S256"),
        ]
        if !scope.isEmpty { fields.append(("scope", scope)) }
        let query = Self.formBody(fields)
        let existingQuery = authorization.percentEncodedQuery ?? ""
        authorization.percentEncodedQuery = existingQuery.isEmpty ? query : existingQuery + "&" + query
        guard let authorizationURL = authorization.url else { throw APIOAuthFailure.endpoints }
        self.authorizationURL = authorizationURL
        self.tokenURL = tokenURL
        self.clientID = clientID
        self.state = state
        self.verifier = verifier
    }

    func authorizationCode(from url: URL) throws -> String {
        // The system matcher can match any host/path on our scheme. Compare the raw URI exactly.
        let raw = url.absoluteString
        let prefix = Self.redirectURI + "?"
        guard raw.utf8.count <= 32 * 1024, raw.utf8.starts(with: prefix.utf8), !raw.contains("#"),
              let fields = Self.formFields(raw.dropFirst(prefix.count)), let states = fields["state"], states.count == 1,
              states[0].utf8.elementsEqual(state.utf8) else { throw APIOAuthFailure.callback }
        if fields["error"] != nil { throw APIOAuthFailure.denied }
        guard fields["access_token"] == nil, fields["id_token"] == nil,
              let codes = fields["code"], codes.count == 1, let code = codes.first, !code.isEmpty,
              code.utf8.allSatisfy({ (32...126).contains($0) }) else { throw APIOAuthFailure.callback }
        return code
    }

    func accessToken(for code: String) async throws -> String {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formBody([
            ("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
            ("redirect_uri", Self.redirectURI), ("code_verifier", verifier),
        ]).utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Default authentication challenge handling retains system TLS trust validation.
        let session = URLSession(configuration: configuration, delegate: APIOAuthNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == tokenURL,
              (200..<300).contains(http.statusCode), http.expectedContentLength <= Self.responseLimit
        else { throw APIOAuthFailure.exchange }
        var body = Data()
        for try await byte in bytes {
            guard body.count < Self.responseLimit else { throw APIOAuthFailure.exchange }
            body.append(byte)
        }
        try Task.checkCancellation()
        return try Self.bearerToken(from: body)
    }

    private static func bearerToken(from body: Data) throws -> String {
        struct TokenResponse: Decodable {
            let access_token: String
            let token_type: String
            let error: String?
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: body), token.error == nil,
              token.token_type.caseInsensitiveCompare("Bearer") == .orderedSame else { throw APIOAuthFailure.exchange }
        // RFC 6750 b64token grammar; a provider value may not inject arbitrary header bytes.
        let value = token.access_token.utf8
        let core = value.prefix { $0 != 61 }
        guard !core.isEmpty, core.allSatisfy({
            switch $0 {
            case 65...90, 97...122, 48...57, 45, 46, 95, 126, 43, 47: true
            default: false
            }
        }), value.dropFirst(core.count).allSatisfy({ $0 == 61 }) else { throw APIOAuthFailure.exchange }
        return token.access_token
    }

    private static func endpoint(_ input: String) throws -> URLComponents {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.utf8.count <= 8192, let url = URL(string: input, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true
        else { throw APIOAuthFailure.endpoints }
        if let query = parts.percentEncodedQuery {
            guard let fields = formFields(query[...]), reservedParameters.isDisjoint(with: fields.keys) else {
                throw APIOAuthFailure.authorizationParameters
            }
        }
        return parts
    }

    private static func formFields(_ query: Substring) -> [String: [String]]? {
        var fields = [String: [String]]()
        for item in query.split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = pair[0].replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
                  let value = (pair.count == 2 ? pair[1] : "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            else { return nil }
            fields[key, default: []].append(value)
        }
        return fields
    }

    private static func formBody(_ fields: [(String, String)]) -> String {
        let formSafe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._")
        return fields.map { key, value in
            // Adding percent encoding with a fixed ASCII set always succeeds for Swift strings.
            let encoded = value.addingPercentEncoding(withAllowedCharacters: formSafe) ?? ""
            return key + "=" + encoded.replacingOccurrences(of: "%20", with: "+")
        }.joined(separator: "&")
    }

    private static func randomValue() throws -> String {
        var bytes = Data(count: 32)
        let result = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard result == errSecSuccess else { throw APIOAuthFailure.randomness }
        return base64URL(bytes)
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private final class APIOAuthNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
