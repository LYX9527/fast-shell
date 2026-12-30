import CryptoKit
import Darwin
import Foundation
import WorkbenchConnectors

struct RemotePluginAsset: Equatable, Sendable {
    let plugin: NativePluginID
    let version: String
    let filename: String
    let urls: [URL]
    let expectedSHA256: String?
    let expectedSize: Int?
    let checksumURLs: [URL]
}

final class PluginRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static func customBaseHost() -> (scheme: String, host: String, port: Int?)? {
        guard let raw = ProcessInfo.processInfo.environment["FASTSHELL_PLUGIN_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              let host = url.host()?.lowercased(),
              url.user == nil, url.password == nil else {
            return nil
        }
        if scheme == "https" {
            return (scheme, host, url.port)
        }
        if scheme == "http" && (host == "127.0.0.1" || host == "::1" || host == "[::1]") {
            return (scheme, host, url.port)
        }
        return nil
    }

    static func allows(_ url: URL?) -> Bool {
        guard let url, url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host()?.lowercased() else {
            return false
        }
        if scheme == "http" && (host == "127.0.0.1" || host == "::1" || host == "[::1]") {
            return true
        }
        guard scheme == "https" else { return false }
        if let custom = customBaseHost(), custom.scheme == "https", custom.host == host,
           (custom.port == url.port || url.port == nil || url.port == 443) {
            return true
        }
        guard url.port == nil || url.port == 443 else { return false }
        switch host {
        case "github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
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

actor NativePluginReleaseCatalog {
    static let shared = NativePluginReleaseCatalog()

    private struct ReleaseMetadata: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private static let repositoryWebBase = URL(string: "https://github.com/LYX9527/fast-shell")!
    private static let releasesAPIBase = URL(string: "https://api.github.com/repos/LYX9527/fast-shell/releases")!
    private static let cacheTTL: TimeInterval = 300

    private var cachedAssets: [NativePluginID: RemotePluginAsset] = [:]
    private var cachedBaseEnv: String?
    private var lastFetchedAt: Date?

    func discoverAll(forceRefresh: Bool = false) async -> (assets: [NativePluginID: RemotePluginAsset], onlineConfirmed: Bool) {
        let currentEnv = ProcessInfo.processInfo.environment["FASTSHELL_PLUGIN_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !forceRefresh,
           cachedBaseEnv == currentEnv,
           let lastFetchedAt,
           Date().timeIntervalSince(lastFetchedAt) < Self.cacheTTL,
           cachedAssets.count == NativePluginID.allCases.count {
            return (cachedAssets, true)
        }

        let archTag = JDBCDriverStore.currentMacAssetTag
        let appVer = JDBCDriverStore.appVersion()
        var discovered: [NativePluginID: RemotePluginAsset] = [:]
        var onlineConfirmed = false

        // 1. If FASTSHELL_PLUGIN_BASE_URL is configured and serves SHA256SUMS, inspect it first.
        if let customBase = Self.normalizedCustomBaseURL() {
            if let entries = await fetchChecksumEntries(baseURL: customBase, archTag: archTag) {
                onlineConfirmed = true
                for (plugin, parsed) in Self.matchPluginEntries(entries, archTag: archTag) {
                    let customURL = URL(string: parsed.filename, relativeTo: customBase)?.absoluteURL
                    var urls: [URL] = []
                    if let customURL { urls.append(customURL) }
                    if let gh = Self.githubDownloadURL(tag: "v\(parsed.version)", filename: parsed.filename) {
                        urls.append(gh)
                    }
                    discovered[plugin] = RemotePluginAsset(
                        plugin: plugin,
                        version: parsed.version,
                        filename: parsed.filename,
                        urls: urls,
                        expectedSHA256: parsed.sha256,
                        expectedSize: nil,
                        checksumURLs: Self.checksumURLs(baseURL: customBase, archTag: archTag)
                    )
                }
            }
        }

        // 2. Query GitHub Releases API (releases/latest and releases/tags/v<appVer> if needed).
        var apiReleases: [ReleaseMetadata] = []
        if let latest = await fetchReleaseMetadata(url: Self.releasesAPIBase.appending(path: "latest")) {
            apiReleases.append(latest)
            onlineConfirmed = true
        }
        let appTag = "v\(appVer)"
        if !apiReleases.contains(where: { $0.tag_name == appTag }) {
            if let tagged = await fetchReleaseMetadata(url: Self.releasesAPIBase.appending(path: "tags/\(appTag)")) {
                apiReleases.append(tagged)
                onlineConfirmed = true
            }
        }

        for release in apiReleases where !release.draft && !release.prerelease {
            let assetNames = Set(release.assets.map(\.name))
            let checksumNames = ["SHA256SUMS-\(archTag).txt", "SHA256SUMS.txt"].filter { assetNames.contains($0) }
            let checksumURLs = checksumNames.compactMap { Self.githubDownloadURL(tag: release.tag_name, filename: $0) }
            for plugin in NativePluginID.allCases {
                guard let match = Self.bestAssetInRelease(release.assets, plugin: plugin, archTag: archTag) else {
                    continue
                }
                if let existing = discovered[plugin],
                   let existingVer = UpdateVersion.comparable(existing.version),
                   let candidateVer = UpdateVersion.comparable(match.version),
                   existingVer >= candidateVer {
                    continue
                }
                var urls: [URL] = []
                if let customBase = Self.normalizedCustomBaseURL(),
                   let customURL = URL(string: match.filename, relativeTo: customBase)?.absoluteURL {
                    urls.append(customURL)
                }
                if let gh = Self.githubDownloadURL(tag: release.tag_name, filename: match.filename) {
                    urls.append(gh)
                }
                discovered[plugin] = RemotePluginAsset(
                    plugin: plugin,
                    version: match.version,
                    filename: match.filename,
                    urls: urls,
                    expectedSHA256: nil,
                    expectedSize: match.size,
                    checksumURLs: checksumURLs
                )
            }
        }

        // 3. Fallback when GitHub REST API is rate-limited: inspect releases/latest/download/SHA256SUMS*.
        if discovered.count < NativePluginID.allCases.count {
            let latestDownloadBase = URL(string: "https://github.com/LYX9527/fast-shell/releases/latest/download/")!
            if let entries = await fetchChecksumEntries(baseURL: latestDownloadBase, archTag: archTag) {
                onlineConfirmed = true
                for (plugin, parsed) in Self.matchPluginEntries(entries, archTag: archTag) {
                    if let existing = discovered[plugin],
                       let existingVer = UpdateVersion.comparable(existing.version),
                       let candidateVer = UpdateVersion.comparable(parsed.version),
                       existingVer >= candidateVer {
                        continue
                    }
                    var urls: [URL] = []
                    if let customBase = Self.normalizedCustomBaseURL(),
                       let customURL = URL(string: parsed.filename, relativeTo: customBase)?.absoluteURL {
                        urls.append(customURL)
                    }
                    if let gh = Self.githubDownloadURL(tag: "v\(parsed.version)", filename: parsed.filename) {
                        urls.append(gh)
                    }
                    if let latestDirect = URL(string: parsed.filename, relativeTo: latestDownloadBase)?.absoluteURL {
                        urls.append(latestDirect)
                    }
                    discovered[plugin] = RemotePluginAsset(
                        plugin: plugin,
                        version: parsed.version,
                        filename: parsed.filename,
                        urls: urls,
                        expectedSHA256: parsed.sha256,
                        expectedSize: nil,
                        checksumURLs: Self.checksumURLs(baseURL: latestDownloadBase, archTag: archTag)
                    )
                }
            }
        }

        // 4. Direct URL fallback for v<appVer> for any remaining plugin.
        for plugin in NativePluginID.allCases where discovered[plugin] == nil {
            let filename = "FastShell-Plugin-\(plugin.rawValue)-\(appVer)-\(archTag).tar.gz"
            let fallbackTag = "v\(appVer)"
            var checksums: [URL] = []
            if let customBase = Self.normalizedCustomBaseURL() {
                checksums.append(contentsOf: Self.checksumURLs(baseURL: customBase, archTag: archTag))
            }
            for sumsName in ["SHA256SUMS-\(archTag).txt", "SHA256SUMS.txt"] {
                if let ghSums = Self.githubDownloadURL(tag: fallbackTag, filename: sumsName) {
                    checksums.append(ghSums)
                }
            }
            discovered[plugin] = RemotePluginAsset(
                plugin: plugin,
                version: appVer,
                filename: filename,
                urls: JDBCDriverStore.pluginReleaseURLs(for: plugin, version: appVer),
                expectedSHA256: nil,
                expectedSize: nil,
                checksumURLs: checksums
            )
        }

        if onlineConfirmed {
            cachedAssets = discovered
            cachedBaseEnv = currentEnv
            lastFetchedAt = Date()
        }
        return (discovered, onlineConfirmed)
    }

    private static func normalizedCustomBaseURL() -> URL? {
        guard let raw = ProcessInfo.processInfo.environment["FASTSHELL_PLUGIN_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let normalized = raw.hasSuffix("/") ? raw : raw + "/"
        guard let url = URL(string: normalized), PluginRedirectPolicy.allows(url) else { return nil }
        return url
    }

    private static func githubDownloadURL(tag: String, filename: String) -> URL? {
        guard !tag.isEmpty, !filename.isEmpty, !filename.contains("/"), !filename.contains("\\") else { return nil }
        return repositoryWebBase.appending(path: "releases/download/\(tag)/\(filename)")
    }

    private static func checksumURLs(baseURL: URL, archTag: String) -> [URL] {
        ["SHA256SUMS-\(archTag).txt", "SHA256SUMS.txt"].compactMap {
            URL(string: $0, relativeTo: baseURL)?.absoluteURL
        }
    }

    private static func parsePluginVersion(from filename: String, plugin: NativePluginID, archTag: String) -> String? {
        let prefix = "FastShell-Plugin-\(plugin.rawValue)-"
        let suffix = "-\(archTag).tar.gz"
        guard filename.hasPrefix(prefix), filename.hasSuffix(suffix) else { return nil }
        let middle = String(filename.dropFirst(prefix.count).dropLast(suffix.count))
        guard UpdateVersion.comparable(middle) != nil else { return nil }
        return middle
    }

    private static func bestAssetInRelease(
        _ assets: [ReleaseMetadata.Asset],
        plugin: NativePluginID,
        archTag: String
    ) -> (filename: String, version: String, size: Int?)? {
        var best: (filename: String, version: String, parsed: UpdateVersion, size: Int?)?
        for asset in assets {
            guard let verText = parsePluginVersion(from: asset.name, plugin: plugin, archTag: archTag),
                  let parsed = UpdateVersion.comparable(verText) else { continue }
            if let current = best, current.parsed >= parsed { continue }
            best = (asset.name, verText, parsed, asset.size.flatMap { $0 > 0 ? $0 : nil })
        }
        return best.map { ($0.filename, $0.version, $0.size) }
    }

    private static func matchPluginEntries(
        _ entries: [SHA256SumsParser.Entry],
        archTag: String
    ) -> [NativePluginID: (filename: String, version: String, sha256: String)] {
        var matched: [NativePluginID: (filename: String, version: String, parsed: UpdateVersion, sha256: String)] = [:]
        for entry in entries {
            for plugin in NativePluginID.allCases {
                guard let verText = parsePluginVersion(from: entry.filename, plugin: plugin, archTag: archTag),
                      let parsed = UpdateVersion.comparable(verText) else { continue }
                if let current = matched[plugin], current.parsed >= parsed { continue }
                matched[plugin] = (entry.filename, verText, parsed, entry.sha256)
            }
        }
        return matched.mapValues { ($0.filename, $0.version, $0.sha256) }
    }

    private func fetchReleaseMetadata(url: URL) async -> ReleaseMetadata? {
        guard let data = try? await NativePluginDownload.readSmall(
            url: url,
            maxBytes: 1_048_576,
            accept: "application/vnd.github+json",
            timeout: 12
        ) else { return nil }
        return try? JSONDecoder().decode(ReleaseMetadata.self, from: data)
    }

    private func fetchChecksumEntries(baseURL: URL, archTag: String) async -> [SHA256SumsParser.Entry]? {
        for url in Self.checksumURLs(baseURL: baseURL, archTag: archTag) {
            guard let data = try? await NativePluginDownload.readSmall(
                url: url,
                maxBytes: 262_144,
                accept: "application/octet-stream",
                timeout: 10
            ),
            let text = String(data: data, encoding: .utf8),
            let entries = try? SHA256SumsParser.parseEntries(in: text),
            !entries.isEmpty else {
                continue
            }
            return entries
        }
        return nil
    }
}

enum NativePluginDownload {
    typealias ProgressHandler = @Sendable (_ downloadedBytes: Int64, _ totalBytes: Int64?) -> Void

    static func discoverAvailableVersions(forceRefresh: Bool = false) async -> (versions: [NativePluginID: String], onlineConfirmed: Bool) {
        let result = await NativePluginReleaseCatalog.shared.discoverAll(forceRefresh: forceRefresh)
        var map: [NativePluginID: String] = [:]
        for (plugin, asset) in result.assets {
            map[plugin] = asset.version
        }
        return (map, result.onlineConfirmed)
    }

    static func resolveAsset(for plugin: NativePluginID, forceRefresh: Bool = false) async -> RemotePluginAsset {
        let result = await NativePluginReleaseCatalog.shared.discoverAll(forceRefresh: forceRefresh)
        if let found = result.assets[plugin] {
            return found
        }
        let ver = JDBCDriverStore.appVersion()
        let arch = JDBCDriverStore.currentMacAssetTag
        let filename = "FastShell-Plugin-\(plugin.rawValue)-\(ver)-\(arch).tar.gz"
        return RemotePluginAsset(
            plugin: plugin,
            version: ver,
            filename: filename,
            urls: JDBCDriverStore.pluginReleaseURLs(for: plugin, version: ver),
            expectedSHA256: nil,
            expectedSize: nil,
            checksumURLs: []
        )
    }

    static func fetch(
        asset: RemotePluginAsset,
        into destination: URL,
        onProgress: ProgressHandler? = nil
    ) async throws {
        var expectedDigest = asset.expectedSHA256
        if expectedDigest == nil {
            for sumsURL in asset.checksumURLs {
                if let raw = try? await readSmall(url: sumsURL, maxBytes: 262_144, accept: "application/octet-stream", timeout: 10),
                   let text = String(data: raw, encoding: .utf8) {
                    do {
                        if let parsed = try SHA256SumsParser.digest(for: asset.filename, in: text) {
                            expectedDigest = parsed
                            break
                        }
                    } catch {
                        throw JDBCError(localizing: "插件校验清单格式异常，已中止下载。")
                    }
                }
            }
        }
        try await fetch(
            urls: asset.urls,
            expectedSHA256: expectedDigest,
            expectedSize: asset.expectedSize,
            into: destination,
            onProgress: onProgress
        )
    }

    static func fetch(
        urls: [URL],
        expectedSHA256: String? = nil,
        expectedSize: Int? = nil,
        into destination: URL,
        onProgress: ProgressHandler? = nil
    ) async throws {
        guard !urls.isEmpty else {
            throw JDBCError(localizing: "未配置可用的插件下载地址。")
        }
        var lastError: Error?
        for url in urls {
            try? FileManager.default.removeItem(at: destination)
            do {
                try await fetchSingle(
                    url: url,
                    expectedSHA256: expectedSHA256,
                    expectedSize: expectedSize,
                    into: destination,
                    onProgress: onProgress
                )
                return
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: destination)
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: destination)
                lastError = error
            }
        }
        if let jdbcErr = lastError as? JDBCError { throw jdbcErr }
        throw JDBCError(localizing: "未能下载插件包，请检查网络连接或使用离线包导入。")
    }

    fileprivate static func readSmall(url: URL, maxBytes: Int, accept: String, timeout: TimeInterval) async throws -> Data? {
        guard PluginRedirectPolicy.allows(url) else { return nil }
        let session = makeSession(requestTimeout: timeout, resourceTimeout: max(timeout * 2, 20))
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("FastShell/\(JDBCDriverStore.appVersion())", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              PluginRedirectPolicy.allows(http.url) else {
            return nil
        }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200,
              response.expectedContentLength <= Int64(maxBytes) else {
            return nil
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { return nil }
            data.append(byte)
        }
        return data
    }

    private static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: PluginRedirectPolicy(), delegateQueue: nil)
    }

    private static func fetchSingle(
        url: URL,
        expectedSHA256: String?,
        expectedSize: Int?,
        into file: URL,
        onProgress: ProgressHandler?
    ) async throws {
        guard PluginRedirectPolicy.allows(url) else {
            throw JDBCError(localizing: "插件下载仅允许受信任的 HTTPS 地址。")
        }
        let maxBytes = NativePluginVerifier.maxArchiveBytes
        if let expectedSize {
            guard (1...maxBytes).contains(expectedSize) else {
                throw JDBCError(localizing: "插件包超过大小上限。")
            }
        }

        let session = makeSession(requestTimeout: 25, resourceTimeout: 300)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("FastShell/\(JDBCDriverStore.appVersion())", forHTTPHeaderField: "User-Agent")

        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              PluginRedirectPolicy.allows(http.url),
              http.statusCode == 200 else {
            throw JDBCError(localizing: "暂时无法获取在线插件包，请稍后重试或导入离线包。")
        }
        let expectedHeader = response.expectedContentLength
        if expectedHeader > Int64(maxBytes) {
            throw JDBCError(localizing: "插件包超过大小上限。")
        }
        if let expectedSize, expectedHeader > 0, expectedHeader != Int64(expectedSize) {
            throw JDBCError(localizing: "插件包大小与发布清单不一致。")
        }

        let totalBytes: Int64? = if expectedHeader > 0 {
            expectedHeader
        } else if let expectedSize {
            Int64(expectedSize)
        } else {
            nil
        }

        let dstFD = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else {
            throw JDBCError(localizing: "无法创建插件安装暂存文件。")
        }
        let dstHandle = FileHandle(fileDescriptor: dstFD, closeOnDealloc: true)
        defer { try? dstHandle.close() }

        var block = Data()
        block.reserveCapacity(65_536)
        var count = 0
        var lastReported = 0
        var hash = SHA256()
        onProgress?(0, totalBytes)

        for try await byte in stream {
            guard count < maxBytes else {
                throw JDBCError(localizing: "插件包超过大小上限。")
            }
            block.append(byte)
            count += 1
            if block.count == 65_536 {
                try Task.checkCancellation()
                hash.update(data: block)
                try dstHandle.write(contentsOf: block)
                block.removeAll(keepingCapacity: true)
                if count - lastReported >= 65_536 {
                    lastReported = count
                    onProgress?(Int64(count), totalBytes)
                }
            }
        }
        if !block.isEmpty {
            hash.update(data: block)
            try dstHandle.write(contentsOf: block)
        }
        guard count > 0 else {
            throw JDBCError(localizing: "下载的插件包为空，请重试。")
        }
        if expectedHeader > 0 && Int64(count) != expectedHeader {
            throw JDBCError(localizing: "插件包下载不完整，请重试。")
        }
        if let expectedSize, count != expectedSize {
            throw JDBCError(localizing: "插件包大小与发布清单不一致。")
        }
        let actualDigest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, actualDigest != expectedSHA256.lowercased() {
            throw JDBCError(localizing: "插件安装包 SHA-256 校验未通过。")
        }
        _ = fchmod(dstFD, 0o600)
        try dstHandle.close()
        _ = removexattr(file.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        onProgress?(Int64(count), totalBytes ?? Int64(count))
    }
}
