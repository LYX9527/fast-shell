import Foundation

struct RemoteDirectory {
    let path: String
    let entries: [RemoteEntry]
    let cursor: String?
    let encodedBytes: Int

    // Reserve room for a full next page. A partial list is always identified as such.
    var allowsAnotherPage: Bool { entries.count <= 8_192 - 512 && encodedBytes <= 4 * 1024 * 1024 - 8 * 1024 }

    init(_ bytes: [UInt8]) throws {
        guard bytes.count <= 8 * 1024 else { throw PanelProblem(WorkbenchLocalization.string("目录响应超出大小上限。")) }
        var lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        guard bytes.last == 10, lines.count >= 3, let path = String(bytes: lines.removeFirst(), encoding: .utf8),
              path.utf8.first == 47, RemoteEntry.isSafeText(path),
              (path == "/" || path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })) else {
            throw PanelProblem(WorkbenchLocalization.string("服务器未返回有效的远端绝对路径。"))
        }
        let token = lines.removeFirst()
        let cursor: String?
        if token.elementsEqual([45]) { cursor = nil }
        else {
            let value = String(decoding: token, as: UTF8.self)
            guard (1...20).contains(token.count), token.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt64(value), number > 0 else { throw PanelProblem(WorkbenchLocalization.string("目录继续读取标识无效。")) }
            cursor = value
        }
        lines.removeLast()
        guard lines.count <= 512 else { throw PanelProblem(WorkbenchLocalization.string("单批目录条目数超出上限。")) }
        var entries: [RemoteEntry] = []
        var names = Set<[UInt8]>()
        for row in lines {
            let fields = row.split(separator: 9, omittingEmptySubsequences: false)
            guard (3...6).contains(fields.count),
                  let kind = RemoteEntry.Kind(rawValue: String(decoding: fields[0], as: UTF8.self)),
                  let nameBytes = fields.last, let name = String(bytes: nameBytes, encoding: .utf8), RemoteEntry.isSafeName(name),
                  names.insert(Array(nameBytes)).inserted else {
                throw PanelProblem(WorkbenchLocalization.string("目录包含无法安全识别的条目。"))
            }
            let rawSize = String(decoding: fields[1], as: UTF8.self)
            let size = UInt64(rawSize)
            guard rawSize == "-" || size != nil else { throw PanelProblem(WorkbenchLocalization.string("目录条目的文件大小无效。")) }
            let rawModified = fields.count >= 4 ? String(decoding: fields[2], as: UTF8.self) : "-"
            let rawOwner = fields.count >= 5 ? String(decoding: fields[3], as: UTF8.self) : "-"
            let rawMode = fields.count == 6 ? String(decoding: fields[4], as: UTF8.self) : "-"
            let seconds = UInt32(rawModified), uid = UInt32(rawOwner)
            guard rawModified == "-" || seconds != nil else { throw PanelProblem(WorkbenchLocalization.string("目录条目的修改时间无效。")) }
            guard rawOwner == "-" || uid != nil else { throw PanelProblem(WorkbenchLocalization.string("目录条目的属主 UID 无效。")) }
            let modeOctal: String? = if rawMode == "-" {
                nil
            } else if let norm = SFTPPermissions.normalizedOctal(rawMode) {
                norm
            } else {
                throw PanelProblem(WorkbenchLocalization.string("目录条目的权限模式无效。"))
            }
            let modified = seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            entries.append(RemoteEntry(name: name, kind: kind, size: size, modified: modified, ownerUID: uid, modeOctal: modeOctal))
        }
        self.init(path: path, entries: entries, cursor: cursor, encodedBytes: bytes.count)
    }

    private init(path: String, entries: [RemoteEntry], cursor: String?, encodedBytes: Int) {
        self.path = path
        self.cursor = cursor
        self.encodedBytes = encodedBytes
        self.entries = entries.sorted {
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
    }

    func appending(_ page: Self) throws -> Self {
        guard cursor != nil, page.cursor != cursor, path.utf8.elementsEqual(page.path.utf8) else {
            throw PanelProblem(WorkbenchLocalization.string("远端目录已变化，请重新读取。"))
        }
        var names = Set(entries.map(\.id))
        guard page.entries.allSatisfy({ names.insert($0.id).inserted }) else {
            throw PanelProblem(WorkbenchLocalization.string("目录含重复条目，请重新读取。"))
        }
        return Self(path: path, entries: entries + page.entries, cursor: page.cursor, encodedBytes: encodedBytes + page.encodedBytes)
    }

    func visibleEntries(hidingHidden: Bool) -> [RemoteEntry] {
        hidingHidden ? entries.filter { !$0.isHidden } : entries
    }

    var parent: String? {
        guard path != "/", let slash = path.utf8.lastIndex(of: 47) else { return nil }
        return slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
    }

    func child(_ name: String) -> String { Self.child(name, in: path) }
    static func child(_ name: String, in path: String) -> String { path == "/" ? "/" + name : path + "/" + name }
}

struct RemoteEntry: Identifiable {
    enum Kind: String, Sendable {
        case folder = "d", file = "f", link = "l", unknown = "?"
        var isTransferable: Bool { self == .folder || self == .file }
        var symbol: String {
            switch self { case .folder: "folder"; case .file: "doc"; case .link: "link"; case .unknown: "questionmark.square" }
        }
        var caption: LocalizedStringResource {
            switch self { case .folder: "文件夹"; case .file: "普通文件"; case .link: "符号链接，不跟随"; case .unknown: "未知类型" }
        }
    }
    let name: String
    let kind: Kind
    let size: UInt64?
    let modified: Date?
    let ownerUID: UInt32?
    var modeOctal: String? = nil

    var isHidden: Bool { name.utf8.first == 46 }
    var ownerText: String? { ownerUID.map { "UID \($0)" } }
    var permissionsText: String? { modeOctal.flatMap(SFTPPermissions.display(fromOctal:)) }
    var shortPermissionsText: String? { modeOctal.flatMap(SFTPPermissions.symbolic(fromOctal:)) }

    var metadataDescription: String {
        let time = modified?.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)
            .hour().minute().second().timeZone(.specificName(.short)))
        let unavailable = WorkbenchLocalization.string("未提供")
        let base = WorkbenchLocalization.string("修改时间：\(time ?? unavailable)\n属主：\(ownerText ?? unavailable)")
        if let perm = permissionsText {
            return base + "\n" + WorkbenchLocalization.string("权限：\(perm)")
        }
        return base
    }

    var fileAttributes: String {
        guard kind == .file else { return metadataDescription }
        let sizeText = size.map { WorkbenchLocalization.string("\($0) 字节") } ?? WorkbenchLocalization.string("未提供")
        return WorkbenchLocalization.string("大小：\(sizeText)\n\(metadataDescription)")
    }

    var metadataHelp: String { "\(name) · \(WorkbenchLocalization.string(kind.caption))\n\(fileAttributes)" }

    // Swift String equality folds canonically equivalent Unicode; remote names are byte identities.
    var id: [UInt8] { Array(name.utf8) }

    static func isSafeName(_ name: String) -> Bool { SFTPPathSafety.isSafeName(name) }
    static func isSafeText(_ text: String) -> Bool { SFTPPathSafety.isSafeText(text) }
}

func fileFilterMatches(_ name: String, query: String) -> Bool {
    query.isEmpty || name.localizedStandardContains(query)
}

struct PanelProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
