import CryptoKit
import Foundation

/// Stable GitHub releases are discovery only. An embedded Ed25519 key, not GitHub
/// metadata or a checksum file served next to the installer, authorizes in-app downloads.
struct UpdateVersion: Comparable, Sendable {
    let text: String
    private let parts: [Int]

    init?(_ value: String) {
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ (1...9).contains($0.utf8.count)
            && $0.utf8.allSatisfy { (48...57).contains($0) }
            && ($0.count == 1 || $0.first != "0") }) else { return nil }
        let parsed = fields.compactMap { Int($0) }
        guard parsed.count == 3 else { return nil }
        text = value
        parts = parsed
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct GitHubUpdateRelease: Identifiable, Sendable {
    static let manifestName = "FastShell-Update.json"
    static let signatureName = "FastShell-Update.sig"
    fileprivate static let repository = URL(string: "https://github.com/LYX9527/fast-shell")!
    let version: UpdateVersion
    let publishedAt: Date?
    private let assets: Set<String>
    var id: String { version.text }

    private struct Metadata: Decodable {
        struct Asset: Decodable { let name: String }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let published_at: String?
        let assets: [Asset]
    }

    init?(metadata: Data) throws {
        self.init(try JSONDecoder().decode(Metadata.self, from: metadata))
    }

    private init?(_ metadata: Metadata) {
        guard !metadata.draft, !metadata.prerelease, metadata.tag_name.hasPrefix("v"),
              let version = UpdateVersion(String(metadata.tag_name.dropFirst())) else { return nil }
        self.version = version
        publishedAt = metadata.published_at.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        assets = Set(metadata.assets.map(\.name))
    }

    static func history(metadata: Data) throws -> (releases: [Self], rawCount: Int) {
        let entries = try JSONDecoder().decode([Metadata].self, from: metadata)
        return (entries.compactMap(Self.init), entries.count)
    }

    static var currentMacDmgSuffix: String {
        #if arch(x86_64)
        "-macos-x86_64.dmg"
        #else
        "-macos-arm64.dmg"
        #endif
    }

    /// Display only. Authorization always comes from the signed manifest, never filenames.
    var reportedBuild: Int? {
        let prefix = "FastShell-\(version.text)-build"
        let suffix = Self.currentMacDmgSuffix
        let builds = Set(assets.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
            let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
            guard let build = Int(digits), (1...999_999_999).contains(build), String(build) == digits else { return nil }
            return build
        })
        return builds.count == 1 ? builds.first : nil
    }

    var notesURL: URL { Self.repository.appending(path: "releases/tag/v\(version.text)") }
    var hasSignedAssets: Bool { assets.contains(Self.manifestName) && assets.contains(Self.signatureName) }

    func assetURL(_ filename: String) throws -> URL {
        guard assets.contains(filename), !filename.contains("/"), !filename.contains("\\"),
              !filename.isEmpty, filename != ".", filename != ".." else { throw UpdateError.invalidManifest }
        return Self.repository.appending(path: "releases/download/v\(version.text)/\(filename)")
    }
}

enum UpdateError: Error, Equatable { case network, responseTooLarge, invalidManifest, invalidSignature, invalidPackage }

struct SignedUpdateManifest: Sendable {
    static let maxPackageBytes = 256 * 1_024 * 1_024
    private struct Payload: Decodable, Sendable {
        let version: String
        let build: Int
        let asset: String
        let size: Int
        let sha256: String
    }
    private let payload: Payload
    var version: String { payload.version }
    var build: Int { payload.build }
    var asset: String { payload.asset }
    var size: Int { payload.size }

    static func verify(_ data: Data, signature: Data, publicKey: Data,
                       release: GitHubUpdateRelease, installedVersion: UpdateVersion,
                       installedBuild: Int) throws -> Self {
        guard signature.count == 64, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              key.isValidSignature(signature, for: data) else { throw UpdateError.invalidSignature }
        guard let manifest = try? JSONDecoder().decode(Payload.self, from: data),
              let version = UpdateVersion(manifest.version), version == release.version, version > installedVersion,
              (1...999_999_999).contains(manifest.build), manifest.build > installedBuild,
              manifest.asset == "FastShell-\(manifest.version)-build\(manifest.build)\(GitHubUpdateRelease.currentMacDmgSuffix)",
              (1...maxPackageBytes).contains(manifest.size), manifest.sha256.utf8.count == 64,
              manifest.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw UpdateError.invalidManifest
        }
        _ = try release.assetURL(manifest.asset)
        return Self(payload: manifest)
    }

    func matches(_ digest: SHA256.Digest, size actualSize: Int) -> Bool {
        actualSize == size && digest.map { String(format: "%02x", $0) }.joined() == payload.sha256
    }
}

private final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return switch url.host() {
        case "api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com": true
        default: false
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allows(request.url) && request.httpMethod == "GET" ? request : nil)
    }
}

actor GitHubUpdates {
    struct VerifiedDownload: Sendable {
        let directory: URL
        let file: URL
        let manifest: SignedUpdateManifest

        fileprivate init(directory: URL, file: URL, manifest: SignedUpdateManifest) {
            self.directory = directory
            self.file = file
            self.manifest = manifest
        }
    }

    struct HistoryPage: Sendable {
        let releases: [GitHubUpdateRelease]
        let nextPage: Int?
    }

    private static let releasesURL = URL(string: "https://api.github.com/repos/LYX9527/fast-shell/releases")!
    private static let historyPageSize = 20
    private static let lastHistoryPage = 100
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        session = URLSession(configuration: configuration, delegate: UpdateRedirectPolicy(), delegateQueue: nil)
    }

    private func stream(_ url: URL, maxSize: Int, accept: String) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        guard UpdateRedirectPolicy.allows(url) else { throw UpdateError.network }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("FastShell-Update", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, UpdateRedirectPolicy.allows(http.url) else {
            bytes.task.cancel()
            throw UpdateError.network
        }
        guard response.expectedContentLength <= Int64(maxSize) else {
            bytes.task.cancel()
            throw UpdateError.responseTooLarge
        }
        return (bytes, http)
    }

    private func readResponse(_ url: URL, maxSize: Int, accept: String, missingAllowed: Bool = false) async throws
        -> (data: Data, response: HTTPURLResponse)? {
        let (stream, response) = try await stream(url, maxSize: maxSize, accept: accept)
        defer { stream.task.cancel() }
        if missingAllowed && response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else { throw UpdateError.network }
        var data = Data()
        for try await byte in stream {
            guard data.count < maxSize else { throw UpdateError.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    private func read(_ url: URL, maxSize: Int, accept: String, missingAllowed: Bool = false) async throws -> Data? {
        try await readResponse(url, maxSize: maxSize, accept: accept, missingAllowed: missingAllowed)?.data
    }

    func latest() async throws -> GitHubUpdateRelease? {
        let url = Self.releasesURL.appending(path: "latest")
        guard let data = try await read(url, maxSize: 1_048_576, accept: "application/vnd.github+json", missingAllowed: true) else { return nil }
        return try GitHubUpdateRelease(metadata: data)
    }

    func history(page: Int) async throws -> HistoryPage {
        guard (1...Self.lastHistoryPage).contains(page),
              var components = URLComponents(url: Self.releasesURL, resolvingAgainstBaseURL: false) else {
            throw UpdateError.network
        }
        components.queryItems = [URLQueryItem(name: "per_page", value: String(Self.historyPageSize)),
                                 URLQueryItem(name: "page", value: String(page))]
        guard let url = components.url,
              let result = try await readResponse(url, maxSize: 4 * 1_048_576, accept: "application/vnd.github+json") else {
            throw UpdateError.network
        }
        let metadata = try GitHubUpdateRelease.history(metadata: result.data)
        guard metadata.rawCount <= Self.historyPageSize else { throw UpdateError.network }
        // Use the relation as a continuation flag only. Never request a URL from a Link header.
        let hasNext = result.response.value(forHTTPHeaderField: "Link")?.split(separator: ",").contains { link in
            guard let endOfURL = link.firstIndex(of: ">") else { return false }
            return link.suffix(from: link.index(after: endOfURL)).split(separator: ";").contains {
                $0.trimmingCharacters(in: .whitespaces) == #"rel="next""#
            }
        } ?? false
        return HistoryPage(releases: metadata.releases, nextPage: hasNext && page < Self.lastHistoryPage ? page + 1 : nil)
    }

    func manifest(for release: GitHubUpdateRelease, publicKey: Data,
                  installedVersion: UpdateVersion, installedBuild: Int) async throws -> SignedUpdateManifest {
        async let manifest = read(release.assetURL(GitHubUpdateRelease.manifestName), maxSize: 16_384, accept: "application/octet-stream")
        // Missing/error responses need not have a 64-byte body; only the verified signature does.
        async let signature = read(release.assetURL(GitHubUpdateRelease.signatureName), maxSize: 1_024, accept: "application/octet-stream")
        guard let document = try await manifest, let attestation = try await signature else { throw UpdateError.invalidManifest }
        return try SignedUpdateManifest.verify(document, signature: attestation, publicKey: publicKey,
                                               release: release, installedVersion: installedVersion, installedBuild: installedBuild)
    }

    func download(_ manifest: SignedUpdateManifest, for release: GitHubUpdateRelease) async throws -> VerifiedDownload {
        let url = try release.assetURL(manifest.asset)
        let (stream, response) = try await stream(url, maxSize: manifest.size, accept: "application/octet-stream")
        defer { stream.task.cancel() }
        let expected = response.expectedContentLength
        guard response.statusCode == 200, expected == -1 || expected == Int64(manifest.size) else { throw UpdateError.invalidPackage }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "FastShell-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appending(path: manifest.asset)
        var complete = false
        defer { if !complete { try? manager.removeItem(at: directory) } }
        guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw UpdateError.invalidPackage
        }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var block = Data()
        block.reserveCapacity(65_536)
        var count = 0
        var hash = SHA256()
        for try await byte in stream {
            guard count < manifest.size else { throw UpdateError.invalidPackage }
            block.append(byte)
            count += 1
            if block.count == 65_536 {
                try Task.checkCancellation()
                hash.update(data: block)
                try output.write(contentsOf: block)
                block.removeAll(keepingCapacity: true)
            }
        }
        hash.update(data: block)
        guard manifest.matches(hash.finalize(), size: count) else { throw UpdateError.invalidPackage }
        try output.write(contentsOf: block)
        try output.close()
        // Retain macOS's normal Gatekeeper checks when the user opens the verified installer.
        let stamp = String(Int(Date().timeIntervalSince1970), radix: 16)
        let quarantine = Array("0081;\(stamp);FastShell;".utf8)
        let statusCode = quarantine.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in setxattr(file.path, "com.apple.quarantine", raw.baseAddress, raw.count, 0, 0) }
        guard statusCode == 0 else { throw UpdateError.invalidPackage }
        complete = true
        return VerifiedDownload(directory: directory, file: file, manifest: manifest)
    }

    func save(_ download: VerifiedDownload, to destination: URL) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "dmg" else { throw UpdateError.invalidPackage }
        let manager = FileManager.default
        let stage = destination.deletingLastPathComponent().appending(path: ".FastShell-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        let copy = stage.appending(path: "verified.dmg")
        try manager.copyItem(at: download.file, to: copy)
        guard getxattr(copy.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 else { throw UpdateError.invalidPackage }
        // An interrupted copy cannot leave a partial installer at the selected path. Even
        // if the save dialog confirmed replacement, the updater will not overwrite a file.
        guard renamex_np(copy.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
