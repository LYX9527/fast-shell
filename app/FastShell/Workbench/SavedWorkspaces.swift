import CryptoKit
import Foundation
import SQLite3

struct SavedWorkspace: Identifiable, Codable, Sendable {
    enum EntryKind: String, Codable, Sendable {
        case local
        case ssh
        case database
        case vectorDB
        case api
        case redis
        case kafka
        case mqtt
        case mongodb
        case kubernetes
        case objectStorage
        case rdp
        case vnc
        case mosh
        case telnet
        case serial

        var isShellTab: Bool {
            switch self {
            case .local, .ssh, .mosh, .telnet, .serial: true
            case .database, .vectorDB, .api, .redis, .kafka, .mqtt, .mongodb, .kubernetes, .objectStorage, .rdp, .vnc: false
            }
        }
    }

    struct Entry: Codable, Sendable {
        let title: String
        let profileID: UUID?
        let remoteDirectory: String?
        let routeStamp: String?
        // Optional v2 All-in-One fields; absent in legacy terminal-only snapshots.
        var kind: EntryKind? = nil
        var databaseCatalog: String? = nil
        var apiMethod: String? = nil
        var apiURL: String? = nil

        var resolvedKind: EntryKind {
            if let kind { return kind }
            return profileID == nil ? .local : .ssh
        }

        var badgeIcon: ServerIconPreset {
            switch resolvedKind {
            case .local, .ssh, .mosh, .telnet, .serial: .terminal
            case .database, .mongodb: .database
            case .vectorDB, .redis: .layers
            case .kafka: .workflow
            case .mqtt: .satelliteDish
            case .kubernetes: .container
            case .objectStorage: .cloud
            case .rdp, .vnc: .desktop
            case .api: .squareCode
            }
        }
    }

    struct Window: Codable, Sendable {
        struct Pane: Codable, Sendable {
            let entries: [Entry]
            let selected: Int?
        }
        struct Grid: Codable, Sendable {
            let bottomLeft: Pane
            let bottomRight: Pane
            let focused: SessionPane
        }

        let left: [Entry]
        let right: [Entry]
        let selectedLeft: Int?
        let selectedRight: Int?
        let split: Bool
        let focusRight: Bool
        // Absent in legacy payloads and in new single/side-by-side snapshots.
        var grid: Grid? = nil
        // Optional v2 split orientation and divider ratios (100% backward compatible via decodeIfPresent).
        var vertical: Bool? = nil
        var columnFraction: Double? = nil
        var rowFraction: Double? = nil
        // Optional v3 recursive binary-tree split & extra panes (`左1右2 品字形`, `左2右1`, 5-6 pane splits).
        var splitTree: SplitNode? = nil
        var extraPanes: [String: Pane]? = nil
        var focusedPaneRaw: String? = nil

        var focused: SessionPane {
            if let raw = focusedPaneRaw, let parsed = SessionPane(rawValue: raw) { return parsed }
            return grid?.focused ?? (focusRight ? .right : .left)
        }
        var entries: [Entry] { SessionPane.allCases.flatMap { self[$0].entries } }

        subscript(pane: SessionPane) -> Pane {
            switch pane {
            case .left: return Pane(entries: left, selected: selectedLeft)
            case .right: return Pane(entries: right, selected: selectedRight)
            case .bottomLeft:
                return grid?.bottomLeft ?? extraPanes?[pane.rawValue] ?? Pane(entries: [], selected: nil)
            case .bottomRight:
                return grid?.bottomRight ?? extraPanes?[pane.rawValue] ?? Pane(entries: [], selected: nil)
            case .extra1, .extra2:
                return extraPanes?[pane.rawValue] ?? Pane(entries: [], selected: nil)
            }
        }
    }

    let id: UUID
    let name: String
    let windows: [Window]
    var updatedAt: Int64? = nil

    static func routeStamp(_ route: [ConnectionProfile]) -> String? {
        guard !route.isEmpty else { return nil }
        let fields = route.map { "\($0.host)\t\($0.port)\t\($0.user)\t\($0.authentication.rawValue)" }.joined(separator: "\n")
        return Data(SHA256.hash(data: Data(fields.utf8))).base64EncodedString()
    }

    static func permitsDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { c in
                  if CharacterSet.controlCharacters.contains(c) { return true }
                  switch c.value {
                  case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
                  default: return false
                  }
              }) else { return false }
        return path == "/" || path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    fileprivate func validate() throws {
        let count = windows.reduce(0) { $0 + $1.entries.count }
        guard (1...12).contains(windows.count), (1...64).contains(count) else {
            throw ProfileValidation(message: WorkbenchLocalization.string("工作区必须包含 1 至 12 个窗口和 1 至 64 个标签。"))
        }
        for window in windows {
            let hasExtra = window.extraPanes?.values.contains(where: { !$0.entries.isEmpty }) == true
            guard window.split || (!hasExtra && window.right.isEmpty && !window.focusRight && window.grid == nil && window.vertical != true && window.splitTree == nil) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
            }
            if let col = window.columnFraction, !col.isFinite || !(0.05...0.95).contains(col) {
                throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
            }
            if let row = window.rowFraction, !row.isFinite || !(0.05...0.95).contains(row) {
                throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
            }
            for slot in SessionPane.allCases {
                let pane = window[slot]
                guard pane.selected.map(pane.entries.indices.contains) ?? pane.entries.isEmpty else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
                }
            }
            for entry in window.entries {
                _ = try validatedProfileField(entry.title, limit: 160, error: WorkbenchLocalization.string("工作区含有无效的标签名称。"))
                let kind = entry.resolvedKind
                if kind != .local && kind != .api && entry.profileID == nil {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
                }
                if let path = entry.remoteDirectory, kind != .ssh || entry.profileID == nil || !Self.permitsDirectory(path) {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区含有无效的远端目录。"))
                }
                if let catalog = entry.databaseCatalog, catalog.utf8.count > 4096 || catalog.utf8.contains(0) {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
                }
                if let url = entry.apiURL, url.utf8.count > 8192 || url.utf8.contains(0) {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
                }
                if let method = entry.apiMethod, method.utf8.count > 32 || method.utf8.contains(0) {
                    throw ProfileValidation(message: WorkbenchLocalization.string("工作区布局无效。"))
                }
            }
        }
    }
}

extension ProfileStore {
    func savedWorkspaces() throws -> [SavedWorkspace] {
        try withDatabase { database in
            try statement("SELECT id, name, payload FROM named_workspaces ORDER BY name COLLATE NOCASE, id", on: database) { row in
                var result: [SavedWorkspace] = []
                while true {
                    switch sqlite3_step(row) {
                    case SQLITE_DONE: return result
                    case SQLITE_ROW:
                        guard let id = UUID(uuidString: try text(0, on: row)), result.count < 24 else { throw StoreError.invalidRecord }
                        let name = try text(1, on: row)
                        let bytes = Data(try text(2, on: row).utf8)
                        let windows = try JSONDecoder().decode([SavedWorkspace.Window].self, from: bytes)
                        let workspace = SavedWorkspace(id: id, name: name, windows: windows)
                        try workspace.validate()
                        result.append(workspace)
                    default: throw StoreError.database
                    }
                }
            }
        }
    }

    func saveWorkspace(named input: String, windows: [SavedWorkspace.Window]) throws {
        let name = try validatedProfileField(input, limit: 120, error: WorkbenchLocalization.string("请输入工作区名称（最多 120 字节）。"))
        let workspace = SavedWorkspace(id: UUID(), name: name, windows: windows)
        try workspace.validate()
        let payload = try JSONEncoder().encode(windows)
        guard payload.count <= 524_288 else { throw ProfileValidation(message: WorkbenchLocalization.string("工作区保存内容超过上限。")) }
        try withDatabase { database in
            try transaction(on: database) {
                try statement("""
                    INSERT INTO named_workspaces(id, name, payload)
                    SELECT ?1, ?2, ?3 WHERE (SELECT COUNT(*) FROM named_workspaces) < 24
                    ON CONFLICT(name) DO NOTHING
                    """, on: database) { row in
                    try bind(workspace.id.uuidString, at: 1, on: row)
                    try bind(name, at: 2, on: row)
                    try bind(String(decoding: payload, as: UTF8.self), at: 3, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                    guard sqlite3_changes(database) == 1 else { throw ProfileValidation(message: WorkbenchLocalization.string("工作区已达上限或此名称已存在。")) }
                }
            }
        }
    }

    func upsertImportedWorkspace(_ workspace: SavedWorkspace) throws {
        try workspace.validate()
        let payload = try JSONEncoder().encode(workspace.windows)
        guard payload.count <= 524_288 else { return }
        try withDatabase { database in
            try transaction(on: database) {
                try statement("""
                    INSERT INTO named_workspaces(id, name, payload)
                    VALUES (?1, ?2, ?3)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, payload = excluded.payload
                    """, on: database) { row in
                    try bind(workspace.id.uuidString, at: 1, on: row)
                    try bind(workspace.name, at: 2, on: row)
                    try bind(String(decoding: payload, as: UTF8.self), at: 3, on: row)
                    _ = sqlite3_step(row)
                }
            }
        }
    }

    func deleteWorkspace(_ id: UUID) throws {
        try withDatabase { database in
            try statement("DELETE FROM named_workspaces WHERE id = ?1", on: database) { row in
                try bind(id.uuidString, at: 1, on: row)
                guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
            }
        }
    }
}
