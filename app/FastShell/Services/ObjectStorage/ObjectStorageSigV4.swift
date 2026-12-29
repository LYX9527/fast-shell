import CryptoKit
import Foundation

struct ObjectStorageCredentials: Sendable, Equatable {
    let accessKeyID: String
    let secretAccessKey: String
}

enum ObjectStorageError: LocalizedError, Sendable {
    case invalidEndpoint(String)
    case missingCredentials
    case missingBucket
    case httpError(status: Int, code: String, message: String)
    case invalidXML
    case multipartUploadFailed(String)

    var errorDescription: String? {
        switch self {
        case let .invalidEndpoint(raw):
            return WorkbenchLocalization.string("无效的对象存储 Endpoint 地址：\(raw)")
        case .missingCredentials:
            return WorkbenchLocalization.string("请配置对象存储 Access Key ID（用户名）与 Secret Access Key（密码）。")
        case .missingBucket:
            return WorkbenchLocalization.string("请先选择或输入 Bucket 名称。")
        case let .httpError(status, code, message):
            if !code.isEmpty && !message.isEmpty {
                return "HTTP \(status) [\(code)]: \(message)"
            } else if !message.isEmpty {
                return "HTTP \(status): \(message)"
            }
            return "HTTP \(status)"
        case .invalidXML:
            return WorkbenchLocalization.string("无法解析对象存储返回的 XML 响应。")
        case let .multipartUploadFailed(detail):
            return WorkbenchLocalization.string("分片上传失败：\(detail)")
        }
    }
}

enum ObjectStorageEndpointResolver {
    static func buildURL(
        endpointURL: String,
        bucket: String?,
        key: String?,
        forcePathStyle: Bool,
        queryItems: [URLQueryItem] = []
    ) throws -> URL {
        let trimmedEndpoint = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseComps = URLComponents(string: trimmedEndpoint),
              let scheme = baseComps.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let baseHost = baseComps.host, !baseHost.isEmpty else {
            throw ObjectStorageError.invalidEndpoint(endpointURL)
        }

        let cleanBucket = bucket?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useVirtualHost: Bool = {
            guard !cleanBucket.isEmpty, !forcePathStyle else { return false }
            if isIPLiteral(baseHost) { return false }
            if scheme == "https" && cleanBucket.contains(".") { return false }
            return true
        }()

        let targetHost = useVirtualHost ? "\(cleanBucket).\(baseHost)" : baseHost
        let portPart: String = {
            if let port = baseComps.port { return ":\(port)" }
            return ""
        }()

        var pathSegments: [String] = []
        let basePath = baseComps.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !basePath.isEmpty {
            pathSegments.append(basePath)
        }
        if !cleanBucket.isEmpty && !useVirtualHost {
            pathSegments.append(ObjectStorageSigV4.awsURIEncode(cleanBucket, encodeSlash: true))
        }
        if let key, !key.isEmpty {
            let cleanKey = key.hasPrefix("/") ? String(key.dropFirst()) : key
            pathSegments.append(ObjectStorageSigV4.awsURIEncode(cleanKey, encodeSlash: false))
        }

        var rawPath = "/" + pathSegments.joined(separator: "/")
        if let key, key.hasSuffix("/"), !rawPath.hasSuffix("/") {
            rawPath += "/"
        }

        var queryPart = ""
        if !queryItems.isEmpty {
            let pairs = queryItems.map { item -> String in
                let encName = ObjectStorageSigV4.awsURIEncode(item.name, encodeSlash: true)
                if let value = item.value {
                    let encVal = ObjectStorageSigV4.awsURIEncode(value, encodeSlash: true)
                    return "\(encName)=\(encVal)"
                }
                return encName
            }
            queryPart = "?" + pairs.joined(separator: "&")
        }

        let hostLiteral = targetHost.contains(":") && !targetHost.hasPrefix("[") ? "[\(targetHost)]" : targetHost
        let fullURLString = "\(scheme)://\(hostLiteral)\(portPart)\(rawPath)\(queryPart)"
        guard let url = URL(string: fullURLString) else {
            throw ObjectStorageError.invalidEndpoint(fullURLString)
        }
        return url
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
    }
}

enum ObjectStorageSigV4 {
    static let serviceName = "s3"
    static let unsignedPayload = "UNSIGNED-PAYLOAD"

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func signRequest(
        _ request: inout URLRequest,
        payloadData: Data?,
        credentials: ObjectStorageCredentials,
        region: String,
        now: Date = Date()
    ) {
        guard let url = request.url, let hostHeader = hostHeaderValue(for: url) else { return }
        let method = (request.httpMethod ?? "GET").uppercased()
        let effectiveRegion = normalizedRegion(region)
        let (amzDate, dateStamp) = formatTimestamps(now)

        let payloadHash = payloadData.map(sha256Hex) ?? unsignedPayload
        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        var headersToSign: [(String, String)] = [
            ("host", hostHeader),
            ("x-amz-content-sha256", payloadHash),
            ("x-amz-date", amzDate)
        ]
        if let ct = request.value(forHTTPHeaderField: "Content-Type")?.trimmingCharacters(in: .whitespaces), !ct.isEmpty {
            headersToSign.append(("content-type", ct))
        }
        headersToSign.sort { $0.0 < $1.0 }

        let canonicalHeaders = headersToSign.map { "\($0.0):\($0.1)\n" }.joined()
        let signedHeaders = headersToSign.map(\.0).joined(separator: ";")
        let canonicalURI = canonicalPath(for: url)
        let canonicalQuery = canonicalQueryString(from: url)

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(effectiveRegion)/\(serviceName)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let signingKey = deriveSigningKey(
            secret: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: effectiveRegion,
            service: serviceName
        )
        let signature = hmacSHA256Hex(key: signingKey, message: stringToSign)
        let authHeader = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
    }

    static func presignedURL(
        method: String = "GET",
        url: URL,
        expiresSeconds: Int = 3600,
        credentials: ObjectStorageCredentials,
        region: String,
        now: Date = Date()
    ) throws -> URL {
        guard let hostHeader = hostHeaderValue(for: url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ObjectStorageError.invalidEndpoint(url.absoluteString)
        }
        let clampedExpires = max(1, min(expiresSeconds, 604_800))
        let effectiveRegion = normalizedRegion(region)
        let (amzDate, dateStamp) = formatTimestamps(now)
        let credentialScope = "\(dateStamp)/\(effectiveRegion)/\(serviceName)/aws4_request"

        var queryPairs: [(String, String)] = (comps.queryItems ?? []).map {
            (awsURIEncode($0.name, encodeSlash: true), awsURIEncode($0.value ?? "", encodeSlash: true))
        }
        queryPairs.append(("X-Amz-Algorithm", "AWS4-HMAC-SHA256"))
        queryPairs.append(("X-Amz-Credential", awsURIEncode("\(credentials.accessKeyID)/\(credentialScope)", encodeSlash: true)))
        queryPairs.append(("X-Amz-Date", amzDate))
        queryPairs.append(("X-Amz-Expires", String(clampedExpires)))
        queryPairs.append(("X-Amz-SignedHeaders", "host"))

        queryPairs.sort { a, b in
            a.0 == b.0 ? a.1 < b.1 : a.0 < b.0
        }
        let canonicalQuery = queryPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        let canonicalURI = canonicalPath(for: url)
        let canonicalHeaders = "host:\(hostHeader)\n"

        let canonicalRequest = [
            method.uppercased(),
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            "host",
            unsignedPayload
        ].joined(separator: "\n")

        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let signingKey = deriveSigningKey(
            secret: credentials.secretAccessKey,
            dateStamp: dateStamp,
            region: effectiveRegion,
            service: serviceName
        )
        let signature = hmacSHA256Hex(key: signingKey, message: stringToSign)
        comps.percentEncodedQuery = canonicalQuery + "&X-Amz-Signature=\(signature)"
        guard let signedURL = comps.url else {
            throw ObjectStorageError.invalidEndpoint(url.absoluteString)
        }
        return signedURL
    }

    static func awsURIEncode(_ input: String, encodeSlash: Bool) -> String {
        var out = ""
        out.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            let isUnreserved =
                (65...90).contains(byte) ||
                (97...122).contains(byte) ||
                (48...57).contains(byte) ||
                byte == 45 || byte == 95 || byte == 46 || byte == 126
            if isUnreserved || (!encodeSlash && byte == 47) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    private static func normalizedRegion(_ region: String) -> String {
        let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "us-east-1" : trimmed
    }

    private static func hostHeaderValue(for url: URL) -> String? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host else { return nil }
        let scheme = comps.scheme?.lowercased() ?? "https"
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port = comps.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            if !isDefault {
                return "\(formattedHost):\(port)"
            }
        }
        return formattedHost
    }

    private static func canonicalPath(for url: URL) -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "/" }
        let raw = comps.percentEncodedPath
        return raw.isEmpty ? "/" : raw
    }

    private static func canonicalQueryString(from url: URL) -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let encodedQuery = comps.percentEncodedQuery, !encodedQuery.isEmpty else {
            return ""
        }
        var pairs: [(String, String)] = []
        for part in encodedQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(kv[0])
            let val = kv.count > 1 ? String(kv[1]) : ""
            pairs.append((name, val))
        }
        pairs.sort { a, b in a.0 == b.0 ? a.1 < b.1 : a.0 < b.0 }
        return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    private static func formatTimestamps(_ date: Date) -> (amzDate: String, dateStamp: String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let dateStamp = String(format: "%04d%02d%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
        let amzDate = String(format: "%@T%02d%02d%02dZ", dateStamp, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        return (amzDate, dateStamp)
    }

    private static func deriveSigningKey(secret: String, dateStamp: String, region: String, service: String) -> SymmetricKey {
        let kSecret = SymmetricKey(data: Data(("AWS4" + secret).utf8))
        let kDate = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(dateStamp.utf8), using: kSecret)))
        let kRegion = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(region.utf8), using: kDate)))
        let kService = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(service.utf8), using: kRegion)))
        return SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("aws4_request".utf8), using: kService)))
    }

    private static func hmacSHA256Hex(key: SymmetricKey, message: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
