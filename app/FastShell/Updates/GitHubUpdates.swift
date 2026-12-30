import CryptoKit
import Darwin
import Foundation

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

    static func comparable(_ raw: String) -> UpdateVersion? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        if let dash = cleaned.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            cleaned = String(cleaned[..<dash])
        }
        return UpdateVersion(cleaned)
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

enum SHA256SumsParser {
    struct Entry: Equatable, Sendable {
        let filename: String
        let sha256: String
    }

    static func isLowerHex64(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func parseEntries(in text: String) throws -> [Entry] {
        var results: [Entry] = []
        var byName: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard line.utf8.count > 65 else { continue }
            let splitIndex = line.index(line.startIndex, offsetBy: 64, limitedBy: line.endIndex)
            guard let splitIndex, splitIndex < line.endIndex else { continue }
            let digestCandidate = String(line[..<splitIndex]).lowercased()
            let afterDigest = line[splitIndex...]
            guard isLowerHex64(digestCandidate),
                  let firstSep = afterDigest.first,
                  firstSep == " " || firstSep == "\t" else { continue }
            var namePart = String(afterDigest.drop(while: { $0 == " " || $0 == "\t" }))
            if namePart.hasPrefix("*"), namePart.count > 1 {
                namePart.removeFirst()
            }
            if namePart.hasPrefix("./"), namePart.count > 2 {
                namePart.removeFirst(2)
            }
            guard !namePart.isEmpty,
                  !namePart.contains("/"),
                  !namePart.contains("\\"),
                  namePart != ".",
                  namePart != ".." else { continue }
            if let existing = byName[namePart], existing != digestCandidate {
                throw UpdateError.invalidManifest
            }
            if byName[namePart] == nil {
                byName[namePart] = digestCandidate
                results.append(Entry(filename: namePart, sha256: digestCandidate))
            }
        }
        return results
    }

    static func digest(for filename: String, in text: String) throws -> String? {
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("\\") else {
            throw UpdateError.invalidManifest
        }
        return try parseEntries(in: text).first(where: { $0.filename == filename })?.sha256
    }
}

struct GitHubUpdateRelease: Identifiable, Sendable {
    static let manifestName = "FastShell-Update.json"
    static let signatureName = "FastShell-Update.sig"
    fileprivate static let repository = URL(string: "https://github.com/LYX9527/fast-shell")!
    let version: UpdateVersion
    let publishedAt: Date?
    private let assets: Set<String>
    private let assetSizes: [String: Int]
    var id: String { version.text }

    private struct Metadata: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int?
        }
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
        var sizes: [String: Int] = [:]
        for item in metadata.assets {
            if let size = item.size, size > 0 {
                sizes[item.name] = size
            }
        }
        assetSizes = sizes
    }

    static func history(metadata: Data) throws -> (releases: [Self], rawCount: Int) {
        let entries = try JSONDecoder().decode([Metadata].self, from: metadata)
        return (entries.compactMap(Self.init), entries.count)
    }

    static var currentMacArchTag: String {
        #if arch(x86_64)
        "macos-x86_64"
        #else
        "macos-arm64"
        #endif
    }

    static var currentMacDmgSuffix: String {
        "-\(currentMacArchTag).dmg"
    }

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

    var dmgAssetName: String? {
        guard let build = reportedBuild else { return nil }
        let candidate = "FastShell-\(version.text)-build\(build)\(Self.currentMacDmgSuffix)"
        return assets.contains(candidate) ? candidate : nil
    }

    var dmgAssetSize: Int? {
        dmgAssetName.flatMap { assetSizes[$0] }
    }

    var checksumAssetNames: [String] {
        ["SHA256SUMS-\(Self.currentMacArchTag).txt", "SHA256SUMS.txt"].filter { assets.contains($0) }
    }

    var notesURL: URL { Self.repository.appending(path: "releases/tag/v\(version.text)") }
    var hasSignedAssets: Bool { assets.contains(Self.manifestName) && assets.contains(Self.signatureName) }
    var hasChecksumVerifiedDmg: Bool { dmgAssetName != nil && !checksumAssetNames.isEmpty }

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

    let version: String
    let build: Int
    let asset: String
    let expectedSize: Int?
    let sha256: String
    var size: Int { expectedSize ?? Self.maxPackageBytes }

    static func verify(_ data: Data, signature: Data, publicKey: Data,
                       release: GitHubUpdateRelease, installedVersion: UpdateVersion,
                       installedBuild: Int) throws -> Self {
        guard signature.count == 64, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              key.isValidSignature(signature, for: data) else { throw UpdateError.invalidSignature }
        guard let manifest = try? JSONDecoder().decode(Payload.self, from: data),
              let version = UpdateVersion(manifest.version), version == release.version,
              (1...999_999_999).contains(manifest.build),
              (version > installedVersion || (version == installedVersion && manifest.build > installedBuild)),
              manifest.build > installedBuild || version > installedVersion,
              manifest.asset == "FastShell-\(manifest.version)-build\(manifest.build)\(GitHubUpdateRelease.currentMacDmgSuffix)",
              (1...maxPackageBytes).contains(manifest.size),
              SHA256SumsParser.isLowerHex64(manifest.sha256) else {
            throw UpdateError.invalidManifest
        }
        _ = try release.assetURL(manifest.asset)
        return Self(version: manifest.version, build: manifest.build, asset: manifest.asset,
                    expectedSize: manifest.size, sha256: manifest.sha256)
    }

    static func verifyChecksum(sha256: String, expectedSize: Int?,
                               release: GitHubUpdateRelease, installedVersion: UpdateVersion,
                               installedBuild: Int) throws -> Self {
        let normalizedDigest = sha256.lowercased()
        guard let build = release.reportedBuild,
              let asset = release.dmgAssetName,
              (1...999_999_999).contains(build),
              (release.version > installedVersion || (release.version == installedVersion && build > installedBuild)),
              SHA256SumsParser.isLowerHex64(normalizedDigest) else {
            throw UpdateError.invalidManifest
        }
        if let expectedSize {
            guard (1...maxPackageBytes).contains(expectedSize) else {
                throw UpdateError.invalidManifest
            }
        }
        _ = try release.assetURL(asset)
        return Self(version: release.version.text, build: build, asset: asset,
                    expectedSize: expectedSize, sha256: normalizedDigest)
    }

    func matches(_ digest: SHA256.Digest, size actualSize: Int) -> Bool {
        guard (1...Self.maxPackageBytes).contains(actualSize) else { return false }
        if let expectedSize, actualSize != expectedSize { return false }
        return digest.map { String(format: "%02x", $0) }.joined() == sha256
    }
}

final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host()?.lowercased() else { return false }
        switch host {
        case "api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
            return true
        default:
            return host.hasSuffix(".githubusercontent.com") || host.hasSuffix(".blob.core.windows.net")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allows(request.url) && request.httpMethod == "GET" ? request : nil)
    }
}

actor GitHubUpdates {
    typealias ProgressHandler = @Sendable (_ downloadedBytes: Int64, _ totalBytes: Int64?) -> Void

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
        let hasNext = result.response.value(forHTTPHeaderField: "Link")?.split(separator: ",").contains { link in
            guard let endOfURL = link.firstIndex(of: ">") else { return false }
            return link.suffix(from: link.index(after: endOfURL)).split(separator: ";").contains {
                $0.trimmingCharacters(in: .whitespaces) == #"rel="next""#
            }
        } ?? false
        return HistoryPage(releases: metadata.releases, nextPage: hasNext && page < Self.lastHistoryPage ? page + 1 : nil)
    }

    func packageManifest(for release: GitHubUpdateRelease, publicKey: Data?,
                         installedVersion: UpdateVersion, installedBuild: Int) async throws -> SignedUpdateManifest {
        if let publicKey, release.hasSignedAssets {
            return try await manifest(for: release, publicKey: publicKey,
                                      installedVersion: installedVersion, installedBuild: installedBuild)
        }
        return try await checksumManifest(for: release, installedVersion: installedVersion, installedBuild: installedBuild)
    }

    func manifest(for release: GitHubUpdateRelease, publicKey: Data,
                  installedVersion: UpdateVersion, installedBuild: Int) async throws -> SignedUpdateManifest {
        async let manifest = read(release.assetURL(GitHubUpdateRelease.manifestName), maxSize: 16_384, accept: "application/octet-stream")
        async let signature = read(release.assetURL(GitHubUpdateRelease.signatureName), maxSize: 1_024, accept: "application/octet-stream")
        guard let document = try await manifest, let attestation = try await signature else { throw UpdateError.invalidManifest }
        return try SignedUpdateManifest.verify(document, signature: attestation, publicKey: publicKey,
                                               release: release, installedVersion: installedVersion, installedBuild: installedBuild)
    }

    func checksumManifest(for release: GitHubUpdateRelease,
                          installedVersion: UpdateVersion, installedBuild: Int) async throws -> SignedUpdateManifest {
        guard let dmgName = release.dmgAssetName, !release.checksumAssetNames.isEmpty else {
            throw UpdateError.invalidManifest
        }
        for checksumName in release.checksumAssetNames {
            let checksumURL = try release.assetURL(checksumName)
            guard let raw = try await read(checksumURL, maxSize: 262_144, accept: "application/octet-stream", missingAllowed: true),
                  let text = String(data: raw, encoding: .utf8) else {
                continue
            }
            if let digest = try SHA256SumsParser.digest(for: dmgName, in: text) {
                return try SignedUpdateManifest.verifyChecksum(
                    sha256: digest,
                    expectedSize: release.dmgAssetSize,
                    release: release,
                    installedVersion: installedVersion,
                    installedBuild: installedBuild
                )
            }
        }
        throw UpdateError.invalidManifest
    }

    func download(_ manifest: SignedUpdateManifest, for release: GitHubUpdateRelease,
                  onProgress: ProgressHandler? = nil) async throws -> VerifiedDownload {
        let url = try release.assetURL(manifest.asset)
        let maxBytes = manifest.expectedSize ?? SignedUpdateManifest.maxPackageBytes
        let (stream, response) = try await stream(url, maxSize: maxBytes, accept: "application/octet-stream")
        defer { stream.task.cancel() }
        let expectedHeader = response.expectedContentLength
        if let pinnedSize = manifest.expectedSize {
            guard response.statusCode == 200, expectedHeader == -1 || expectedHeader == Int64(pinnedSize) else {
                throw UpdateError.invalidPackage
            }
        } else {
            guard response.statusCode == 200,
                  expectedHeader == -1 || (1...Int64(SignedUpdateManifest.maxPackageBytes)).contains(expectedHeader) else {
                throw UpdateError.invalidPackage
            }
        }

        let totalBytes: Int64? = if expectedHeader > 0 {
            expectedHeader
        } else if let pinned = manifest.expectedSize {
            Int64(pinned)
        } else {
            nil
        }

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
        var lastReported = 0
        var hash = SHA256()
        onProgress?(0, totalBytes)
        for try await byte in stream {
            guard count < maxBytes else { throw UpdateError.invalidPackage }
            block.append(byte)
            count += 1
            if block.count == 65_536 {
                try Task.checkCancellation()
                hash.update(data: block)
                try output.write(contentsOf: block)
                block.removeAll(keepingCapacity: true)
                if count - lastReported >= 131_072 {
                    lastReported = count
                    onProgress?(Int64(count), totalBytes)
                }
            }
        }
        if !block.isEmpty {
            hash.update(data: block)
            try output.write(contentsOf: block)
        }
        if expectedHeader > 0 && Int64(count) != expectedHeader {
            throw UpdateError.invalidPackage
        }
        guard manifest.matches(hash.finalize(), size: count) else { throw UpdateError.invalidPackage }
        try output.close()
        onProgress?(Int64(count), totalBytes ?? Int64(count))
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
        // Retain macOS Gatekeeper checks when the user manually saves and opens a standalone DMG.
        let stamp = String(Int(Date().timeIntervalSince1970), radix: 16)
        let quarantine = Array("0081;\(stamp);FastShell;".utf8)
        let statusCode = quarantine.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            setxattr(copy.path, "com.apple.quarantine", raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
        }
        guard statusCode == 0,
              getxattr(copy.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 else {
            throw UpdateError.invalidPackage
        }
        guard renamex_np(copy.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
