import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Only a short-lived, single-use token sits on the drag pasteboard. The file
/// selection and origin remain in the authenticated SFTP browser that owns it.
@MainActor
final class SFTPDragStore {
    enum Kind {
        case local, remote
        var type: String {
            switch self {
            case .local: "com.fastshell.workbench.local-sftp-selection"
            case .remote: "com.fastshell.workbench.remote-sftp-selection"
            }
        }
    }

    enum Source {
        case local(folder: URL, files: [[UInt8]])
        case remote(path: String, files: [[UInt8]])

        var kind: Kind {
            switch self { case .local: .local; case .remote: .remote }
        }
    }

    private var pending: (data: Data, source: Source, expires: ContinuousClock.Instant)?

    func provider(for source: Source) -> NSItemProvider {
        let data = Data(UUID().uuidString.utf8)
        pending = (data, source, .now.advanced(by: .seconds(120)))
        let provider = NSItemProvider()
        // Let AppKit advertise the type to SwiftUI's drop target. Only the opaque token
        // is visible on the pasteboard; another browser or process cannot redeem it.
        provider.registerDataRepresentation(forTypeIdentifier: source.kind.type, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    func take(_ data: Data, kind: Kind) -> Source? {
        guard let pending else { return nil }
        if pending.expires <= .now { clear(); return nil }
        guard pending.source.kind == kind, pending.data == data else { return nil }
        clear()
        return pending.source
    }

    func clear() { pending = nil }
}

struct SFTPDraggedFile: Sendable {
    let url: URL
    let name: String
    let size: UInt64?
}

enum SFTPFileDrop {
    static let fileType = UTType.fileURL.identifier

    /// Start every provider read before returning from the system drop handler.
    /// Only decoded local URLs cross from provider callbacks to the main actor.
    @MainActor
    static func read(_ providers: [NSItemProvider], completion: @escaping @MainActor ([URL]?) -> Void) {
        guard !providers.isEmpty, providers.allSatisfy({ $0.hasItemConformingToTypeIdentifier(fileType) }) else {
            completion(nil)
            return
        }
        let batch = Batch(count: providers.count, completion: completion)
        for (index, provider) in providers.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier: fileType) { data, error in
                let url = error == nil ? data.flatMap(localURL(from:)) : nil
                Task { @MainActor in batch.record(url, at: index) }
            }
        }
    }

    private static func localURL(from bytes: Data) -> URL? {
        guard bytes.count <= 32_768, let parsed = URL(dataRepresentation: bytes, relativeTo: nil),
              parsed.isFileURL, parsed.path.utf8.first == 47,
              parsed.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) != false else { return nil }
        return parsed
    }

    /// Metadata checks are off the main thread; the queue rechecks the file open
    /// without following symlinks even if the source changed after the drop.
    static func regularFiles(_ urls: [URL]) throws -> [SFTPDraggedFile] {
        var seen = Set<[UInt8]>()
        var files: [SFTPDraggedFile] = []
        for url in urls {
            let name = url.lastPathComponent
            guard url.isFileURL, SFTPPathSafety.isSafeName(name) else {
                throw TransferIssue("只支持拖放本机普通文件。")
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, values.isAliasFile != true else {
                throw TransferIssue("只能拖入普通文件，不支持文件夹、链接或替身。")
            }
            if seen.insert(Array(url.path.utf8)).inserted {
                files.append(SFTPDraggedFile(url: url, name: name, size: values.fileSize.flatMap { UInt64(exactly: $0) }))
            }
        }
        return files
    }

    @MainActor
    private final class Batch {
        var urls: [URL?]
        var remaining: Int
        let completion: @MainActor ([URL]?) -> Void

        init(count: Int, completion: @escaping @MainActor ([URL]?) -> Void) {
            urls = Array(repeating: nil, count: count)
            remaining = count
            self.completion = completion
        }

        func record(_ url: URL?, at index: Int) {
            urls[index] = url
            remaining -= 1
            if remaining == 0 {
                let collected = urls.compactMap { $0 }
                completion(collected.count == urls.count ? collected : nil)
            }
        }
    }
}

@MainActor
struct SFTPDropZone: ViewModifier {
    let enabled: Bool
    let direction: TransferRequest.Direction
    let types: [String]
    let accept: @MainActor ([NSItemProvider]) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onDrop(of: enabled ? types : [], isTargeted: $targeted, perform: accept)
            .overlay(alignment: .bottomTrailing) {
                if enabled && targeted {
                    ZStack(alignment: .bottomTrailing) {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(PanelPalette.accent.opacity(0.08))
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(PanelPalette.accent, lineWidth: 1.5)
                        Label(direction == .upload ? "松开上传到当前目录" : "松开下载到本机当前目录",
                              systemImage: direction.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(PanelPalette.ink).padding(.horizontal, 9).padding(.vertical, 5)
                            .background(PanelPalette.selected, in: RoundedRectangle(cornerRadius: 4))
                            .padding(7)
                    }.padding(2).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onChange(of: enabled) { _, value in if !value { targeted = false } }
    }
}

@MainActor
struct SFTPDragSource: ViewModifier {
    let enabled: Bool
    let provider: @MainActor () -> NSItemProvider

    func body(content: Content) -> some View {
        if enabled { content.onDrag(provider) }
        else { content }
    }
}
