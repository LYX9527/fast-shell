import Darwin
import Foundation
import WorkbenchConnectors

struct ObjectStorageBucketItem: Identifiable, Equatable, Sendable {
    let name: String
    let creationDate: String

    var id: String { name }
}

struct ObjectStorageEntry: Identifiable, Equatable, Sendable {
    let key: String
    let displayName: String
    let isFolder: Bool
    let size: Int64
    let lastModified: String
    let etag: String
    let storageClass: String

    var id: String { isFolder ? "dir:\(key)" : "obj:\(key)" }

    var formattedSize: String {
        isFolder ? "—" : MongoJSONHelper.formatBytes(size)
    }
}

struct ObjectStorageListResult: Sendable {
    let entries: [ObjectStorageEntry]
    let isTruncated: Bool
    let nextContinuationToken: String?
}

struct ObjectStorageObjectPreview: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case json(String)
        case text(String)
        case image(Data)
        case binary(hexPreview: String)
    }

    let key: String
    let contentType: String
    let size: Int64
    let etag: String
    let lastModified: String
    let truncated: Bool
    let kind: Kind
}

struct ObjectStorageClient: Sendable {
    static let multipartThresholdBytes: Int64 = 16 * 1024 * 1024
    static let defaultMultipartChunkBytes: Int = 8 * 1024 * 1024
    static let minimumMultipartChunkBytes: Int = 5 * 1024 * 1024

    struct CompletedPart: Sendable, Equatable {
        let partNumber: Int
        let etag: String
    }

    let options: ObjectStorageOptions
    let credentials: ObjectStorageCredentials
    let caPEM: String?
    let tunnelLocalPort: UInt16?

    init(profile: ServiceProfile, secretAccessKey: String?) throws {
        let opts = profile.objectStorage ?? ObjectStorageOptions()
        let accessKey = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretKey = (secretAccessKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessKey.isEmpty, !secretKey.isEmpty else {
            throw ObjectStorageError.missingCredentials
        }
        self.options = opts
        self.credentials = ObjectStorageCredentials(accessKeyID: accessKey, secretAccessKey: secretKey)
        self.caPEM = profile.caPEM
        if let tunnel = profile.runtimeTunnel, tunnel.socks5Proxy == nil {
            self.tunnelLocalPort = tunnel.connectPort
        } else {
            self.tunnelLocalPort = nil
        }
    }

    func listBuckets() async throws -> [ObjectStorageBucketItem] {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: nil,
            key: nil,
            forcePathStyle: true
        )
        let (data, _) = try await performRequest(method: "GET", url: url, body: nil)
        return try S3XMLParsers.parseBuckets(data)
    }

    func listObjectsV2(
        bucket: String,
        prefix: String,
        delimiter: String = "/",
        maxKeys: Int = 500,
        continuationToken: String? = nil
    ) async throws -> ObjectStorageListResult {
        guard !bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ObjectStorageError.missingBucket
        }
        var query: [URLQueryItem] = [
            URLQueryItem(name: "list-type", value: "2"),
            URLQueryItem(name: "max-keys", value: String(max(1, min(maxKeys, 1000))))
        ]
        if !delimiter.isEmpty {
            query.append(URLQueryItem(name: "delimiter", value: delimiter))
        }
        if !prefix.isEmpty {
            query.append(URLQueryItem(name: "prefix", value: prefix))
        }
        if let continuationToken, !continuationToken.isEmpty {
            query.append(URLQueryItem(name: "continuation-token", value: continuationToken))
        }

        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: nil,
            forcePathStyle: options.forcePathStyle,
            queryItems: query
        )
        let (data, _) = try await performRequest(method: "GET", url: url, body: nil)
        return try S3XMLParsers.parseListObjectsV2(data, currentPrefix: prefix)
    }

    func getObject(
        bucket: String,
        key: String,
        rangeBytes: ClosedRange<Int>? = nil
    ) async throws -> (Data, [HTTPTransport.Header]) {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle
        )
        var extraHeaders: [String: String] = [:]
        if let rangeBytes {
            extraHeaders["Range"] = "bytes=\(rangeBytes.lowerBound)-\(rangeBytes.upperBound)"
        }
        return try await performRequest(method: "GET", url: url, body: nil, extraHeaders: extraHeaders)
    }

    func putObject(
        bucket: String,
        key: String,
        data: Data,
        contentType: String
    ) async throws {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle
        )
        _ = try await performRequest(
            method: "PUT",
            url: url,
            body: data,
            extraHeaders: ["Content-Type": contentType]
        )
    }

    static func optimalMultipartChunkSize(for fileSize: Int64) -> Int {
        let minChunk = Int64(defaultMultipartChunkBytes)
        // S3 limits Multipart Upload to 10,000 parts; keep comfortably <= 9,000 parts.
        let requiredForCap = (fileSize + 8_999) / 9_000
        let chosen = max(minChunk, requiredForCap)
        let mb: Int64 = 1024 * 1024
        let aligned = ((chosen + mb - 1) / mb) * mb
        return Int(min(aligned, 512 * mb))
    }

    /// Streams a local file to S3/OSS without reading the full file into memory.
    /// Uses single `PUT` up to `multipartThreshold` (default 16 MiB) and S3 Multipart Upload above it,
    /// automatically aborting orphan multipart uploads on error or cancellation.
    func uploadFile(
        bucket: String,
        key: String,
        fileURL: URL,
        contentType: String,
        multipartThreshold: Int64 = Self.multipartThresholdBytes,
        onProgress: (@Sendable (_ sentBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var st = Darwin.stat()
        guard Darwin.fstat(handle.fileDescriptor, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            throw ObjectStorageError.multipartUploadFailed("无法读取常规本地文件：\(fileURL.lastPathComponent)")
        }
        let totalBytes = Int64(st.st_size)

        if totalBytes <= max(Int64(Self.minimumMultipartChunkBytes), multipartThreshold) {
            let smallData = (totalBytes > 0 ? (try handle.read(upToCount: Int(totalBytes))) : Data()) ?? Data()
            onProgress?(0, totalBytes)
            try await putObject(bucket: bucket, key: key, data: smallData, contentType: contentType)
            onProgress?(totalBytes, totalBytes)
            return
        }

        let partSize = Self.optimalMultipartChunkSize(for: totalBytes)
        let uploadID = try await createMultipartUpload(bucket: bucket, key: key, contentType: contentType)
        let clientCopy = self

        do {
            var completedParts: [CompletedPart] = []
            var sentBytes: Int64 = 0
            var partNumber = 1
            onProgress?(0, totalBytes)

            while true {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: partSize), !chunk.isEmpty else {
                    break
                }
                let etag = try await uploadPart(
                    bucket: bucket,
                    key: key,
                    uploadID: uploadID,
                    partNumber: partNumber,
                    data: chunk
                )
                completedParts.append(CompletedPart(partNumber: partNumber, etag: etag))
                sentBytes += Int64(chunk.count)
                onProgress?(min(sentBytes, totalBytes), totalBytes)
                partNumber += 1
            }

            guard !completedParts.isEmpty else {
                throw ObjectStorageError.multipartUploadFailed("未读取到可上传的文件分片数据。")
            }
            try await completeMultipartUpload(
                bucket: bucket,
                key: key,
                uploadID: uploadID,
                parts: completedParts
            )
            onProgress?(totalBytes, totalBytes)
        } catch {
            await Task.detached(priority: .utility) {
                try? await clientCopy.abortMultipartUpload(bucket: bucket, key: key, uploadID: uploadID)
            }.value
            throw error
        }
    }

    func createMultipartUpload(
        bucket: String,
        key: String,
        contentType: String
    ) async throws -> String {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle,
            queryItems: [URLQueryItem(name: "uploads", value: nil)]
        )
        let (data, _) = try await performRequest(
            method: "POST",
            url: url,
            body: Data(),
            extraHeaders: ["Content-Type": contentType]
        )
        let uploadID = try S3XMLParsers.parseInitiateMultipartUpload(data)
        guard !uploadID.isEmpty else {
            throw ObjectStorageError.invalidXML
        }
        return uploadID
    }

    func uploadPart(
        bucket: String,
        key: String,
        uploadID: String,
        partNumber: Int,
        data: Data
    ) async throws -> String {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle,
            queryItems: [
                URLQueryItem(name: "partNumber", value: String(partNumber)),
                URLQueryItem(name: "uploadId", value: uploadID)
            ]
        )
        let (_, headers) = try await performRequest(
            method: "PUT",
            url: url,
            body: data,
            timeoutInterval: 180
        )
        guard let rawETag = headers.first(where: { $0.name.caseInsensitiveCompare("ETag") == .orderedSame })?.value
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawETag.isEmpty else {
            throw ObjectStorageError.multipartUploadFailed("分片 #\(partNumber) 响应缺少 ETag 头。")
        }
        let clean = rawETag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return "\"\(clean)\""
    }

    func completeMultipartUpload(
        bucket: String,
        key: String,
        uploadID: String,
        parts: [CompletedPart]
    ) async throws {
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        var xml = "<CompleteMultipartUpload>"
        for part in sorted {
            let escapedETag = Self.xmlEscape(part.etag)
            xml += "<Part><PartNumber>\(part.partNumber)</PartNumber><ETag>\(escapedETag)</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"

        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle,
            queryItems: [URLQueryItem(name: "uploadId", value: uploadID)]
        )
        let (respBody, _) = try await performRequest(
            method: "POST",
            url: url,
            body: Data(xml.utf8),
            extraHeaders: ["Content-Type": "application/xml"],
            timeoutInterval: 120
        )
        // S3 can return HTTP 200 OK with an <Error> XML body if final part assembly fails asynchronously.
        if S3XMLParsers.isErrorRootXML(respBody) {
            let errInfo = S3XMLParsers.parseError(respBody)
            throw ObjectStorageError.httpError(
                status: 500,
                code: errInfo.code.isEmpty ? "CompleteMultipartUploadFailed" : errInfo.code,
                message: errInfo.message
            )
        }
    }

    func abortMultipartUpload(
        bucket: String,
        key: String,
        uploadID: String
    ) async throws {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle,
            queryItems: [URLQueryItem(name: "uploadId", value: uploadID)]
        )
        _ = try await performRequest(
            method: "DELETE",
            url: url,
            body: Data(),
            timeoutInterval: 30
        )
    }

    private static func xmlEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    func deleteObject(bucket: String, key: String) async throws {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle
        )
        _ = try await performRequest(method: "DELETE", url: url, body: nil)
    }

    func presignedURL(
        bucket: String,
        key: String,
        method: String = "GET",
        expiresSeconds: Int = 3600
    ) throws -> URL {
        let url = try ObjectStorageEndpointResolver.buildURL(
            endpointURL: options.endpointURL,
            bucket: bucket,
            key: key,
            forcePathStyle: options.forcePathStyle
        )
        return try ObjectStorageSigV4.presignedURL(
            method: method,
            url: url,
            expiresSeconds: expiresSeconds,
            credentials: credentials,
            region: options.region
        )
    }

    private func performRequest(
        method: String,
        url: URL,
        body: Data?,
        extraHeaders: [String: String] = [:],
        timeoutInterval: TimeInterval = 45
    ) async throws -> (Data, [HTTPTransport.Header]) {
        var req = URLRequest(url: url, timeoutInterval: timeoutInterval)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        ObjectStorageSigV4.signRequest(
            &req,
            payloadData: body,
            credentials: credentials,
            region: options.region
        )

        let connector = HTTPConnector()
        let session = try await connector.connect(nil, credential: nil)
        defer { Task { await session.close() } }

        let result = try await session.performOperation(
            HTTPOperation(
                urlRequest: req,
                followsRedirects: false,
                tunnelLocalPort: tunnelLocalPort,
                insecureSkipTLSVerify: options.insecureSkipTLSVerify,
                customCAPEM: caPEM
            )
        )
        guard (200...299).contains(result.statusCode) else {
            let errInfo = S3XMLParsers.parseError(result.body)
            throw ObjectStorageError.httpError(
                status: result.statusCode,
                code: errInfo.code,
                message: errInfo.message
            )
        }
        return (result.body, result.headers)
    }
}

// MARK: - Pure-Swift S3 XML Parsers

private enum S3XMLParsers {
    static func parseBuckets(_ data: Data) throws -> [ObjectStorageBucketItem] {
        let delegate = BucketsXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { throw ObjectStorageError.invalidXML }
        return delegate.buckets
    }

    static func parseListObjectsV2(_ data: Data, currentPrefix: String) throws -> ObjectStorageListResult {
        let delegate = ListObjectsXMLDelegate(currentPrefix: currentPrefix)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { throw ObjectStorageError.invalidXML }
        let sorted = delegate.entries.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder && !b.isFolder }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
        return ObjectStorageListResult(
            entries: sorted,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    static func parseError(_ data: Data) -> (code: String, message: String) {
        let delegate = ErrorXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        if parser.parse(), (!delegate.code.isEmpty || !delegate.message.isEmpty) {
            return (delegate.code, delegate.message)
        }
        let fallback = String(decoding: data.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ("", fallback)
    }

    static func parseInitiateMultipartUpload(_ data: Data) throws -> String {
        let delegate = InitiateMultipartXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.uploadID.isEmpty else {
            throw ObjectStorageError.invalidXML
        }
        return delegate.uploadID
    }

    static func isErrorRootXML(_ data: Data) -> Bool {
        let delegate = RootElementXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.rootElement.caseInsensitiveCompare("Error") == .orderedSame
    }
}

private final class InitiateMultipartXMLDelegate: NSObject, XMLParserDelegate {
    var uploadID = ""
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if localName == "UploadId" {
            uploadID = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        currentText = ""
    }
}

private final class RootElementXMLDelegate: NSObject, XMLParserDelegate {
    var rootElement = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if rootElement.isEmpty {
            rootElement = elementName.split(separator: ":").last.map(String.init) ?? elementName
            parser.abortParsing()
        }
    }
}

private final class BucketsXMLDelegate: NSObject, XMLParserDelegate {
    var buckets: [ObjectStorageBucketItem] = []
    private var insideBucket = false
    private var currentText = ""
    private var name = ""
    private var creationDate = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Bucket" {
            insideBucket = true
            name = ""
            creationDate = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if insideBucket {
            if elementName == "Name" { name = trimmed }
            else if elementName == "CreationDate" { creationDate = trimmed }
            else if elementName == "Bucket" {
                if !name.isEmpty {
                    buckets.append(ObjectStorageBucketItem(name: name, creationDate: creationDate))
                }
                insideBucket = false
            }
        }
        currentText = ""
    }
}

private final class ListObjectsXMLDelegate: NSObject, XMLParserDelegate {
    let currentPrefix: String
    var entries: [ObjectStorageEntry] = []
    var isTruncated = false
    var nextContinuationToken: String?

    private enum Section { case root, contents, commonPrefixes }
    private var section: Section = .root
    private var currentText = ""
    private var key = ""
    private var size: Int64 = 0
    private var lastModified = ""
    private var etag = ""
    private var storageClass = ""
    private var folderPrefix = ""

    init(currentPrefix: String) {
        self.currentPrefix = currentPrefix
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        if elementName == "Contents" {
            section = .contents
            key = ""; size = 0; lastModified = ""; etag = ""; storageClass = ""
        } else if elementName == "CommonPrefixes" {
            section = .commonPrefixes
            folderPrefix = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch section {
        case .root:
            if elementName == "IsTruncated" { isTruncated = (trimmed.lowercased() == "true") }
            else if elementName == "NextContinuationToken" && !trimmed.isEmpty { nextContinuationToken = trimmed }
        case .contents:
            if elementName == "Key" { key = currentText.trimmingCharacters(in: .newlines) }
            else if elementName == "Size" { size = Int64(trimmed) ?? 0 }
            else if elementName == "LastModified" { lastModified = trimmed }
            else if elementName == "ETag" { etag = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            else if elementName == "StorageClass" { storageClass = trimmed }
            else if elementName == "Contents" {
                if !key.isEmpty && key != currentPrefix {
                    let display = key.hasPrefix(currentPrefix) ? String(key.dropFirst(currentPrefix.count)) : key
                    entries.append(ObjectStorageEntry(
                        key: key,
                        displayName: display,
                        isFolder: key.hasSuffix("/") && size == 0,
                        size: size,
                        lastModified: lastModified,
                        etag: etag,
                        storageClass: storageClass
                    ))
                }
                section = .root
            }
        case .commonPrefixes:
            if elementName == "Prefix" { folderPrefix = currentText.trimmingCharacters(in: .newlines) }
            else if elementName == "CommonPrefixes" {
                if !folderPrefix.isEmpty && folderPrefix != currentPrefix {
                    let display = folderPrefix.hasPrefix(currentPrefix) ? String(folderPrefix.dropFirst(currentPrefix.count)) : folderPrefix
                    entries.append(ObjectStorageEntry(
                        key: folderPrefix,
                        displayName: display,
                        isFolder: true,
                        size: 0,
                        lastModified: "",
                        etag: "",
                        storageClass: ""
                    ))
                }
                section = .root
            }
        }
        currentText = ""
    }
}

private final class ErrorXMLDelegate: NSObject, XMLParserDelegate {
    var code = ""
    var message = ""
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if elementName == "Code" { code = trimmed }
        else if elementName == "Message" { message = trimmed }
        currentText = ""
    }
}
