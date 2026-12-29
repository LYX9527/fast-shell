import Foundation
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor
final class ObjectStorageWorkbenchSession {
    private(set) var ready = false
    private(set) var busy = false
    private(set) var loadingMore = false
    private(set) var uploading = false
    private(set) var uploadProgressText: String?
    private(set) var loadingPreview = false
    var errorMessage: String?
    var statusBanner: String?

    private(set) var profile: ServiceProfile?
    private var client: ObjectStorageClient?

    private(set) var buckets: [ObjectStorageBucketItem] = []
    var selectedBucket: String = ""
    var manualBucketInput: String = ""
    private(set) var currentPrefix: String = ""
    private(set) var entries: [ObjectStorageEntry] = []
    private(set) var isTruncated = false
    private(set) var nextContinuationToken: String?
    var filterText: String = ""

    var canLoadMore: Bool {
        isTruncated && (nextContinuationToken?.isEmpty == false)
    }

    var selectedEntry: ObjectStorageEntry?
    private(set) var preview: ObjectStorageObjectPreview?

    var presignedMethod: String = "GET"
    var presignedExpiresSeconds: Int = 3600
    private(set) var generatedPresignedURL: String?

    var breadcrumbSegments: [(title: String, prefix: String)] {
        guard !currentPrefix.isEmpty else { return [] }
        let parts = currentPrefix.split(separator: "/", omittingEmptySubsequences: true)
        var acc = ""
        return parts.map { segment in
            acc += "\(segment)/"
            return (String(segment), acc)
        }
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        errorMessage = nil
        statusBanner = nil
        busy = true
        defer { busy = false }

        do {
            let s3Client = try ObjectStorageClient(profile: profile, secretAccessKey: password)
            let defaultBucket = (profile.objectStorage?.defaultBucket ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            var discoveredBuckets: [ObjectStorageBucketItem] = []
            do {
                discoveredBuckets = try await s3Client.listBuckets()
            } catch {
                // Scoped IAM / OSS RAM keys often allow bucket-level ListObjectsV2 without s3:ListAllMyBuckets
                if defaultBucket.isEmpty {
                    throw error
                }
                discoveredBuckets = [ObjectStorageBucketItem(name: defaultBucket, creationDate: "")]
            }

            if !defaultBucket.isEmpty, !discoveredBuckets.contains(where: { $0.name == defaultBucket }) {
                discoveredBuckets.insert(ObjectStorageBucketItem(name: defaultBucket, creationDate: ""), at: 0)
            }

            self.profile = profile
            self.client = s3Client
            self.buckets = discoveredBuckets
            self.ready = true

            let initialBucket = !defaultBucket.isEmpty ? defaultBucket : (discoveredBuckets.first?.name ?? "")
            if !initialBucket.isEmpty {
                await selectBucket(initialBucket)
            }
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            self.ready = false
            self.client = nil
            self.errorMessage = error.localizedDescription
        }
    }

    func disconnect() {
        ready = false
        busy = false
        loadingMore = false
        uploading = false
        uploadProgressText = nil
        loadingPreview = false
        client = nil
        profile = nil
        buckets = []
        selectedBucket = ""
        currentPrefix = ""
        entries = []
        isTruncated = false
        nextContinuationToken = nil
        selectedEntry = nil
        preview = nil
        generatedPresignedURL = nil
        errorMessage = nil
        statusBanner = nil
    }

    func reloadBuckets() async {
        guard let client else { return }
        busy = true
        defer { busy = false }
        do {
            buckets = try await client.listBuckets()
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func selectBucket(_ name: String) async {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !buckets.contains(where: { $0.name == clean }) {
            buckets.insert(ObjectStorageBucketItem(name: clean, creationDate: ""), at: 0)
        }
        selectedBucket = clean
        currentPrefix = ""
        selectedEntry = nil
        preview = nil
        generatedPresignedURL = nil
        await reloadObjects()
    }

    func navigateToPrefix(_ prefix: String) async {
        currentPrefix = prefix
        selectedEntry = nil
        preview = nil
        generatedPresignedURL = nil
        await reloadObjects()
    }

    func navigateUp() async {
        let segments = breadcrumbSegments
        let parentPrefix = segments.count >= 2 ? segments[segments.count - 2].prefix : ""
        await navigateToPrefix(parentPrefix)
    }

    func reloadObjects() async {
        guard let client, !selectedBucket.isEmpty else { return }
        let targetBucket = selectedBucket
        let targetPrefix = currentPrefix
        errorMessage = nil
        isTruncated = false
        nextContinuationToken = nil
        busy = true
        defer { if selectedBucket == targetBucket && currentPrefix == targetPrefix { busy = false } }
        do {
            let result = try await client.listObjectsV2(bucket: targetBucket, prefix: targetPrefix)
            guard selectedBucket == targetBucket, currentPrefix == targetPrefix else { return }
            entries = result.entries
            isTruncated = result.isTruncated
            nextContinuationToken = result.isTruncated ? result.nextContinuationToken : nil
        } catch {
            guard !isWorkbenchCancellation(error), selectedBucket == targetBucket, currentPrefix == targetPrefix else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadMoreObjects() async {
        guard let client,
              !selectedBucket.isEmpty,
              let token = nextContinuationToken, !token.isEmpty,
              !loadingMore, !busy else { return }
        let targetBucket = selectedBucket
        let targetPrefix = currentPrefix
        errorMessage = nil
        loadingMore = true
        defer { if selectedBucket == targetBucket && currentPrefix == targetPrefix { loadingMore = false } }

        do {
            let result = try await client.listObjectsV2(
                bucket: targetBucket,
                prefix: targetPrefix,
                continuationToken: token
            )
            guard selectedBucket == targetBucket, currentPrefix == targetPrefix else { return }
            var seen = Set(entries.map(\.id))
            var merged = entries
            for item in result.entries where seen.insert(item.id).inserted {
                merged.append(item)
            }
            merged.sort { a, b in
                if a.isFolder != b.isFolder { return a.isFolder && !b.isFolder }
                return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
            }
            entries = merged
            if result.isTruncated, let nextTok = result.nextContinuationToken, !nextTok.isEmpty, nextTok != token {
                isTruncated = true
                nextContinuationToken = nextTok
            } else {
                isTruncated = false
                nextContinuationToken = nil
            }
        } catch {
            guard !isWorkbenchCancellation(error), selectedBucket == targetBucket, currentPrefix == targetPrefix else { return }
            errorMessage = error.localizedDescription
        }
    }

    func selectEntry(_ entry: ObjectStorageEntry) async {
        if entry.isFolder {
            await navigateToPrefix(entry.key)
            return
        }
        selectedEntry = entry
        regeneratePresignedURL()
        await loadInlinePreview(for: entry)
    }

    func regeneratePresignedURL() {
        guard let client, !selectedBucket.isEmpty, let entry = selectedEntry, !entry.isFolder else {
            generatedPresignedURL = nil
            return
        }
        do {
            let url = try client.presignedURL(
                bucket: selectedBucket,
                key: entry.key,
                method: presignedMethod,
                expiresSeconds: presignedExpiresSeconds
            )
            generatedPresignedURL = url.absoluteString
        } catch {
            generatedPresignedURL = nil
            errorMessage = error.localizedDescription
        }
    }

    func loadInlinePreview(for entry: ObjectStorageEntry) async {
        guard let client, !selectedBucket.isEmpty, !entry.isFolder else { return }
        loadingPreview = true
        defer { loadingPreview = false }

        let maxBytes = 2 * 1024 * 1024 // 2 MiB inline preview cap
        let isTruncated = entry.size > Int64(maxBytes)
        let range: ClosedRange<Int>? = isTruncated ? (0...(maxBytes - 1)) : nil

        do {
            let (data, headers) = try await client.getObject(bucket: selectedBucket, key: entry.key, rangeBytes: range)
            let headerCT = headers.first(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value
            let ct = (headerCT ?? Self.inferContentType(for: entry.key)).lowercased()
            let lowerKey = entry.key.lowercased()

            let kind: ObjectStorageObjectPreview.Kind
            if ct.hasPrefix("image/") || Self.hasImageExtension(lowerKey) {
                kind = .image(data)
            } else if ct.contains("json") || lowerKey.hasSuffix(".json") || lowerKey.hasSuffix(".jsonl") {
                if let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                   JSONSerialization.isValidJSONObject(obj),
                   let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                    kind = .json(String(decoding: pretty, as: UTF8.self))
                } else if let text = String(data: data, encoding: .utf8) {
                    kind = .json(text)
                } else {
                    kind = .binary(hexPreview: Self.hexPreview(data))
                }
            } else if let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) {
                kind = .text(text)
            } else {
                kind = .binary(hexPreview: Self.hexPreview(data))
            }

            preview = ObjectStorageObjectPreview(
                key: entry.key,
                contentType: ct,
                size: entry.size,
                etag: entry.etag,
                lastModified: entry.lastModified,
                truncated: isTruncated,
                kind: kind
            )
        } catch {
            guard !isWorkbenchCancellation(error), selectedEntry?.key == entry.key else { return }
            errorMessage = error.localizedDescription
        }
    }

    func uploadFiles(urls: [URL]) async {
        guard let client, !selectedBucket.isEmpty, !urls.isEmpty else { return }
        errorMessage = nil
        uploading = true
        uploadProgressText = nil
        defer {
            uploading = false
            uploadProgressText = nil
        }

        var uploadedCount = 0
        for (idx, fileURL) in urls.enumerated() {
            let scoped = fileURL.startAccessingSecurityScopedResource()
            defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
            do {
                let vals = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals.isRegularFile == true else { continue }
                let fileName = fileURL.lastPathComponent
                let targetKey = currentPrefix + fileName
                let contentType = Self.inferContentType(for: fileName)
                let fileOrdinalPrefix = urls.count > 1 ? "(\(idx + 1)/\(urls.count)) " : ""
                try await client.uploadFile(
                    bucket: selectedBucket,
                    key: targetKey,
                    fileURL: fileURL,
                    contentType: contentType
                ) { [weak self] sent, total in
                    Task { @MainActor [weak self] in
                        guard let self, self.uploading else { return }
                        if total > ObjectStorageClient.multipartThresholdBytes {
                            let pct = total > 0 ? Int((Double(sent) / Double(total)) * 100.0) : 100
                            self.uploadProgressText = "\(fileOrdinalPrefix)\(fileName) · \(MongoJSONHelper.formatBytes(sent)) / \(MongoJSONHelper.formatBytes(total)) (\(pct)%)"
                        } else {
                            self.uploadProgressText = "\(fileOrdinalPrefix)\(fileName)"
                        }
                    }
                }
                uploadedCount += 1
            } catch {
                errorMessage = error.localizedDescription
                break
            }
        }
        if uploadedCount > 0 {
            statusBanner = WorkbenchLocalization.string("已成功上传 \(uploadedCount) 个文件至 \(selectedBucket)/\(currentPrefix)。")
            await reloadObjects()
        }
    }

    func createFolder(name: String) async {
        guard let client, !selectedBucket.isEmpty else { return }
        let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        guard !clean.isEmpty else { return }
        let folderKey = "\(currentPrefix)\(clean)/"
        do {
            try await client.putObject(bucket: selectedBucket, key: folderKey, data: Data(), contentType: "application/x-directory")
            statusBanner = WorkbenchLocalization.string("已创建目录 \(clean)/。")
            await reloadObjects()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func downloadEntry(_ entry: ObjectStorageEntry, destinationURL: URL) async {
        guard let client, !selectedBucket.isEmpty, !entry.isFolder else { return }
        busy = true
        defer { busy = false }
        do {
            let (data, _) = try await client.getObject(bucket: selectedBucket, key: entry.key, rangeBytes: nil)
            try data.write(to: destinationURL, options: [.atomic])
            statusBanner = WorkbenchLocalization.string("已下载 \(entry.displayName) 到本地。")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteEntry(_ entry: ObjectStorageEntry) async {
        guard let client, !selectedBucket.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.deleteObject(bucket: selectedBucket, key: entry.key)
            if selectedEntry?.id == entry.id {
                selectedEntry = nil
                preview = nil
                generatedPresignedURL = nil
            }
            statusBanner = WorkbenchLocalization.string("已删除对象 \(entry.key)。")
            await reloadObjects()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func hasImageExtension(_ key: String) -> Bool {
        [".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".heic", ".tiff"].contains { key.hasSuffix($0) }
    }

    static func inferContentType(for filename: String) -> String {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        if let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    private static func hexPreview(_ data: Data) -> String {
        data.prefix(256).enumerated().map { idx, byte in
            let sep = (idx % 16 == 15) ? "\n" : " "
            return String(format: "%02X%@", byte, sep)
        }.joined()
    }
}
