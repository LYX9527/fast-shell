import Foundation

struct ConnectionGroup: Identifiable, Equatable, Sendable, Codable {
    static let ungroupedTitle = "未分组"
    static let maxDepth = 8

    enum Icon: String, CaseIterable, Sendable, Codable {
        case folder, filled, work, network, archive, favorite

        var title: String {
            switch self {
            case .folder: WorkbenchLocalization.string("文件夹")
            case .filled: WorkbenchLocalization.string("实心文件夹")
            case .work: WorkbenchLocalization.string("工作")
            case .network: WorkbenchLocalization.string("网络")
            case .archive: WorkbenchLocalization.string("归档")
            case .favorite: WorkbenchLocalization.string("收藏")
            }
        }

        var symbol: String {
            switch self {
            case .folder: "folder"
            case .filled: "folder.fill"
            case .work: "briefcase"
            case .network: "network"
            case .archive: "archivebox"
            case .favorite: "star"
            }
        }
    }

    let id: UUID
    let name: String
    let parentID: UUID?
    // Omitted for legacy/default folders, including in exported flat archives.
    private let customIcon: Icon?
    enum CodingKeys: String, CodingKey { case id, name, parentID; case customIcon = "icon" }
    var icon: Icon { customIcon ?? .folder }

    init(id: UUID, name: String, parentID: UUID? = nil, icon: Icon = .folder) {
        self.id = id
        self.name = name
        self.parentID = parentID
        customIcon = icon == .folder ? nil : icon
    }

    static func validatedName(_ input: String) throws -> String {
        let name = try validatedProfileField(input, limit: 120, error: WorkbenchLocalization.string("请输入分组名称（最多 120 字节）。"))
        guard name != ungroupedTitle else {
            throw ProfileValidation(message: WorkbenchLocalization.string("「\(name)」用于没有分组的连接，请使用其他名称。"))
        }
        return name
    }
}

struct ConnectionGroupTree {
    let byID: [UUID: ConnectionGroup]
    let children: [UUID?: [ConnectionGroup]]

    init(_ groups: [ConnectionGroup]) {
        byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: groups, by: \.parentID).mapValues { siblings in
            siblings.sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
        }
    }

    // Includes the requested group, then its parents up to the root.
    func lineage(_ id: UUID) -> [ConnectionGroup]? {
        var result: [ConnectionGroup] = []
        var current: UUID? = id
        var seen: Set<UUID> = []
        while let next = current {
            guard result.count < ConnectionGroup.maxDepth, seen.insert(next).inserted, let group = byID[next] else { return nil }
            result.append(group)
            current = group.parentID
        }
        return result
    }

    func path(_ id: UUID) -> String? {
        lineage(id)?.reversed().map(\.name).joined(separator: " / ")
    }

    func depthFirst(expanded: (UUID) -> Bool = { _ in true }) -> [(group: ConnectionGroup, depth: Int)] {
        var entries: [(ConnectionGroup, Int)] = []
        func visit(_ parent: UUID?, at depth: Int) {
            guard depth < ConnectionGroup.maxDepth else { return }
            for group in children[parent] ?? [] {
                entries.append((group, depth))
                if expanded(group.id) { visit(group.id, at: depth + 1) }
            }
        }
        visit(nil, at: 0)
        return entries
    }

    var choices: [(UUID?, String)] {
        [(nil, WorkbenchLocalization.string("未分组"))] + depthFirst().compactMap { entry in
            path(entry.group.id).map { (Optional(entry.group.id), $0) }
        }
    }

    func height(of id: UUID) -> Int {
        1 + (children[id]?.map { height(of: $0.id) }.max() ?? 0)
    }

    func validateMove(_ id: UUID, to parentID: UUID?) throws {
        guard let group = byID[id], lineage(id) != nil else {
            throw ProfileValidation(message: WorkbenchLocalization.string("此分组已不存在或无法移动。"))
        }
        if let parentID {
            guard let line = lineage(parentID), !line.contains(where: { $0.id == id }),
                  line.count + height(of: id) <= ConnectionGroup.maxDepth else {
                throw ProfileValidation(message: WorkbenchLocalization.string("不能移入自身、子分组或超过 \(ConnectionGroup.maxDepth) 层的位置。"))
            }
        }
        guard children[parentID]?.contains(where: { $0.id != id && $0.name == group.name }) != true else {
            throw ProfileValidation(message: WorkbenchLocalization.string("目标位置已有同名分组。"))
        }
    }

    func parentChoices(for groupID: UUID?) -> [(UUID?, String)] {
        let height = groupID.map { self.height(of: $0) } ?? 1
        return [(nil, WorkbenchLocalization.string("顶层"))] + depthFirst().compactMap { entry in
            guard let line = lineage(entry.group.id), line.count + height <= ConnectionGroup.maxDepth,
                  !line.contains(where: { $0.id == groupID }) else { return nil }
            return (entry.group.id, line.reversed().map(\.name).joined(separator: " / "))
        }
    }
}

struct ConnectionCatalog: Sendable {
    let profiles: [ConnectionProfile]
    let groups: [ConnectionGroup]
}
