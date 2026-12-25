import AppKit
import CryptoKit
import Darwin
import SQLite3
import SwiftUI
import WorkbenchUI

/// Settings are local. Credentials are separate, authenticated to the exact endpoint.
enum ExternalConnectionKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case telnet, serial, mosh, vnc

    var id: Self { self }
    var title: String {
        switch self {
        case .telnet: "Telnet"
        case .serial: WorkbenchLocalization.string("串口")
        case .mosh: "Mosh"
        case .vnc: "VNC"
        }
    }
    var symbol: String {
        switch self {
        case .telnet: "terminal"
        case .serial: "cable.connector"
        case .mosh: "antenna.radiowaves.left.and.right"
        case .vnc: "display"
        }
    }
    var port: UInt16 { switch self { case .telnet: 23; case .serial: 0; case .mosh: 22; case .vnc: 5900 } }
    var caption: LocalizedStringResource {
        switch self {
        case .telnet: "明文连接到 Telnet 终端"
        case .serial: "连接本机串口设备"
        case .mosh: "通过 SSH 验证主机后，以 UDP 连接终端"
        case .vnc: "在工作台内查看和控制远程桌面"
        }
    }
    var guidance: LocalizedStringResource {
        switch self {
        case .telnet: "Telnet 不加密。密码不会自动发送；请勿用于传输敏感信息。"
        case .serial: "直接打开本机 /dev/cu.* 设备。默认使用 8N1、无流控，串口没有连接密码。"
        case .mosh: "SSH 跳板仅用于启动 Mosh。UDP 不经过跳板；Mac 必须能直接访问目标主机上 mosh-server 分配的端口（通常为 60000–61000）。"
        case .vnc: "支持标准 VNC 密码认证。VNC 不加密，请使用可信网络或 SSH 隧道。"
        }
    }
}

enum MoshAuthentication: String, CaseIterable, Codable, Sendable {
    case password, agent, interactive

    var ssh: ConnectionProfile.Authentication {
        switch self {
        case .password: .password
        case .agent: .agent
        case .interactive: .interactive
        }
    }
}

struct ExternalConnectionProfile: Identifiable, Codable, Equatable, Sendable {
    static let baudRates: [UInt32] = [1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400]

    let id: UUID
    var kind: ExternalConnectionKind
    var name: String
    var host: String
    var port: UInt16
    var user: String
    var device: String
    var baud: UInt32
    var groupID: UUID?
    // A missing value in older records means password authentication.
    var moshAuthentication: MoshAuthentication? = nil
    var moshJumpID: UUID? = nil
    // Missing settings in older serial records preserve 8N1 with no flow control.
    var serialSettings: SerialSettings? = nil
    // Older saved VNC profiles keep their original unencrypted transport.
    var vncRequiresTLS: Bool? = nil
    // Optional SSH Tunnel host for VNC and Telnet connections.
    var sshProfileID: UUID? = nil

    var supportsPassword: Bool { kind != .serial && (kind != .mosh || (moshAuthentication ?? .password) == .password) }

    var moshSSHProfile: ConnectionProfile? {
        guard kind == .mosh else { return nil }
        let canonicalHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        return ConnectionProfile(id: id, name: name, host: canonicalHost.lowercased(), port: port, user: user,
                                 authentication: (moshAuthentication ?? .password).ssh, jumpID: moshJumpID, icon: icon)
    }

    var address: String {
        guard kind != .serial else { return device }
        let endpoint = (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
        return user.isEmpty ? endpoint : "\(user)@\(endpoint)"
    }
    var icon: ServerIconPreset { kind == .vnc ? .desktop : .terminal }
    var binding: Data {
        var text = "FastShell native profile v1\n\(id)\n\(kind.rawValue)\n\(host)\n\(port)\n\(user)"
        if kind == .mosh, let moshJumpID { text += "\n\(moshJumpID)" }
        return Data(text.utf8)
    }

    func validated() throws -> Self {
        var value = self
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        value.device = device.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind != .mosh || value.moshAuthentication == .password { value.moshAuthentication = nil }
        if kind != .mosh { value.moshJumpID = nil }
        if kind != .serial || value.serialSettings == SerialSettings() { value.serialSettings = nil }
        if kind != .vnc || value.vncRequiresTLS != true { value.vncRequiresTLS = nil }
        if kind != .vnc && kind != .telnet { value.sshProfileID = nil }
        guard (1...128).contains(value.name.utf8.count), value.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ProfileValidation(message: WorkbenchLocalization.string("请输入连接名称。"))
        }
        if kind == .serial {
            let prefix = "/dev/cu."
            let suffix = value.device.dropFirst(prefix.count).utf8
            guard value.device.hasPrefix(prefix), (1...255).contains(suffix.count),
                  suffix.allSatisfy({ Self.alphanumeric($0) || [45, 46, 95].contains($0) }),
                  Self.baudRates.contains(baud) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("请输入已连接的 /dev/cu.* 串口设备路径。"))
            }
            value.host = ""; value.port = 0; value.user = ""
        } else {
            value.host = try Self.validatedHost(value.host)
            guard value.port > 0 else { throw ProfileValidation(message: WorkbenchLocalization.string("请输入 1 到 65535 之间的端口。")) }
            let bytes = value.user.utf8
            guard bytes.count <= 64, kind != .mosh || !bytes.isEmpty,
                  bytes.first.map({ Self.alphanumeric($0) || $0 == 95 }) ?? true,
                  bytes.allSatisfy({ Self.alphanumeric($0) || [45, 46, 95].contains($0) }) else {
                throw ProfileValidation(message: WorkbenchLocalization.string("请输入有效的用户名（字母、数字、点、下划线或连字符）。"))
            }
            if kind == .vnc { value.user = "" }
            value.device = ""; value.baud = 0
        }
        return value
    }

    private static func validatedHost(_ input: String) throws -> String {
        let error = ProfileValidation(message: WorkbenchLocalization.string("请输入有效的主机名或 IP 地址，不要包含协议、端口或路径。"))
        guard input.utf8.count <= 254, input.utf8.allSatisfy({ (0x21..<0x7f).contains($0) }) else { throw error }
        let bracketed = input.hasPrefix("[") && input.hasSuffix("]")
        let value = bracketed ? String(input.dropFirst().dropLast()) : input
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 { return value }
        guard !bracketed else { throw error }
        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 { return value }
        let name = value.hasSuffix(".") ? value.dropLast() : value[...]
        guard !name.isEmpty, name.utf8.count <= 253,
              !(name.contains(".") && name.utf8.allSatisfy({ digit($0) || $0 == 46 })),
              name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  let bytes = label.utf8
                  return bytes.count <= 63 && bytes.first.map(alphanumeric) == true && bytes.last.map(alphanumeric) == true
                      && bytes.allSatisfy({ alphanumeric($0) || $0 == 45 })
              }) else { throw error }
        return value
    }

    private static func digit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    private static func alphanumeric(_ byte: UInt8) -> Bool { digit(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
}

extension ProfileStore {
    func externalProfiles() throws -> [ExternalConnectionProfile] {
        try withDatabase { db in
            try ensureExternalProfiles(on: db)
            return try externalRows(on: db).map(\.profile)
        }
    }

    func readAllExternalProfiles(on db: OpaquePointer) throws -> [ExternalConnectionProfile] {
        try ensureExternalProfiles(on: db)
        return try externalRows(on: db).map(\.profile)
    }

    func insertImportedExternalProfile(_ input: ExternalConnectionProfile, on db: OpaquePointer) throws {
        let profile = try input.validated()
        try ensureExternalProfiles(on: db)
        if let bootstrap = profile.moshSSHProfile { _ = try connectionPlan(for: bootstrap, on: db) }
        var metadata = profile
        metadata.groupID = nil
        let encoded = String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
        guard encoded.utf8.count <= 4096 else { throw StoreError.invalidRecord }
        try statement("""
            INSERT INTO native_profiles (id, group_id, metadata, sealed)
            VALUES (?1, (SELECT id FROM connection_groups WHERE id = ?2), ?3, NULL)
            """, on: db) { row in
            try bind(profile.id.uuidString, at: 1, on: row)
            try bind(profile.groupID?.uuidString, at: 2, on: row)
            try bind(encoded, at: 3, on: row)
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    func externalProfile(id: UUID) throws -> ExternalConnectionProfile? {
        try withDatabase { db in
            try ensureExternalProfiles(on: db)
            return try externalRows(on: db, id: id).first?.profile
        }
    }

    func moshConnectionPlan(for profile: ExternalConnectionProfile) throws -> [ConnectionProfile] {
        try withDatabase { db in
            try ensureExternalProfiles(on: db)
            guard let current = try externalRows(on: db, id: profile.id).first?.profile,
                  current.binding == profile.binding, current.moshAuthentication == profile.moshAuthentication,
                  let bootstrap = current.moshSSHProfile else {
                throw ProfileValidation(message: WorkbenchLocalization.string("Mosh 连接配置已更改或删除，请从连接列表重新打开。"))
            }
            return try connectionPlan(for: bootstrap, on: db)
        }
    }

    /// Trust-once still permits manual login, but never releases an at-rest credential.
    func moshPassword(for profile: ExternalConnectionProfile, verifiedKey: SSHHostKey, via: [ConnectionProfile]) throws -> String? {
        guard profile.supportsPassword, let bootstrap = profile.moshSSHProfile,
              try moshConnectionPlan(for: profile).dropLast().elementsEqual(via),
              try checkTrust(for: bootstrap, offered: verifiedKey, via: via) == .matches else { return nil }
        return try externalPassword(profile)
    }

    func saveExternal(_ input: ExternalConnectionProfile, replacing original: ExternalConnectionProfile?,
                      password: ServicePasswordChange) throws {
        let profile = try input.validated()
        try withDatabase { db, url in
            try transaction(on: db) {
                try ensureExternalProfiles(on: db)
                let current = try externalRows(on: db, id: profile.id).first
                guard current?.profile == original, original?.kind == nil || original?.kind == profile.kind else {
                    throw ProfileValidation(message: WorkbenchLocalization.string("连接已在另一个窗口修改或移除。请重新打开编辑对话框。"))
                }
                if let bootstrap = profile.moshSSHProfile { _ = try connectionPlan(for: bootstrap, on: db) }
                let sealed: String?
                switch password {
                case .keep: sealed = profile.supportsPassword && current?.profile.binding == profile.binding ? current?.sealed : nil
                case .remove: sealed = nil
                case let .replace(secret):
                    var bytes = Data(secret.utf8)
                    defer { bytes.resetBytes(in: 0..<bytes.count) }
                    guard profile.supportsPassword, (1...4096).contains(bytes.count), !bytes.contains(0) else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("密码必须为 1 到 4096 字节，不含空字符。"))
                    }
                    guard profile.kind != .vnc || (bytes.count <= 8 && bytes.allSatisfy({ (32...126).contains($0) })) else {
                        throw ProfileValidation(message: WorkbenchLocalization.string("标准 VNC 密码必须为 1 到 8 个可打印 ASCII 字符。"))
                    }
                    let location = url.appendingPathExtension("native-protocols")
                    let key: SymmetricKey
                    if let saved = try LocalPasswordKey.read(beside: location) { key = saved }
                    else {
                        let hasCiphertext = try statement("SELECT 1 FROM native_profiles WHERE sealed IS NOT NULL LIMIT 1", on: db) { row in
                            let status = sqlite3_step(row)
                            guard status == SQLITE_ROW || status == SQLITE_DONE else { throw StoreError.database }
                            return status == SQLITE_ROW
                        }
                        guard !hasCiphertext else { throw PasswordError.keyUnavailable }
                        key = try LocalPasswordKey.create(beside: location)
                    }
                    guard let cipher = try AES.GCM.seal(bytes, using: key, authenticating: profile.binding).combined else { throw PasswordError.invalidRecord }
                    sealed = cipher.base64EncodedString()
                }
                var metadata = profile
                metadata.groupID = nil
                let encoded = String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
                try statement("""
                    INSERT INTO native_profiles (id, group_id, metadata, sealed)
                    VALUES (?1, (SELECT id FROM connection_groups WHERE id = ?2), ?3, ?4)
                    ON CONFLICT(id) DO UPDATE SET group_id = excluded.group_id, metadata = excluded.metadata, sealed = excluded.sealed
                    """, on: db) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    try bind(profile.groupID?.uuidString, at: 2, on: row)
                    try bind(encoded, at: 3, on: row)
                    try bind(sealed, at: 4, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
            }
        }
    }

    func removeExternal(_ profile: ExternalConnectionProfile) throws {
        try withDatabase { db in
            try transaction(on: db) {
                try ensureExternalProfiles(on: db)
                guard try externalRows(on: db, id: profile.id).first?.profile == profile else { throw PasswordError.profileChanged }
                try statement("DELETE FROM native_profiles WHERE id = ?1", on: db) { row in
                    try bind(profile.id.uuidString, at: 1, on: row)
                    guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
                }
            }
        }
    }

    func hasExternalPassword(_ profile: ExternalConnectionProfile) throws -> Bool {
        try withDatabase { db in
            try ensureExternalProfiles(on: db)
            return try verifiedExternalRow(profile, on: db).sealed != nil
        }
    }

    func externalPassword(_ profile: ExternalConnectionProfile) throws -> String? {
        try withDatabase { db, url in
            try ensureExternalProfiles(on: db)
            guard let value = try verifiedExternalRow(profile, on: db).sealed else { return nil }
            guard value.utf8.count <= 5600, let cipher = Data(base64Encoded: value),
                  let key = try LocalPasswordKey.read(beside: url.appendingPathExtension("native-protocols")) else { throw PasswordError.keyUnavailable }
            var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: cipher), using: key, authenticating: profile.binding)
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard let password = String(data: bytes, encoding: .utf8), !password.isEmpty else { throw PasswordError.invalidRecord }
            return password
        }
    }

    private func ensureExternalProfiles(on db: OpaquePointer) throws {
        try statement("""
            CREATE TABLE IF NOT EXISTS native_profiles (
                id TEXT PRIMARY KEY NOT NULL,
                group_id TEXT REFERENCES connection_groups(id) ON DELETE SET NULL,
                metadata TEXT NOT NULL,
                sealed TEXT
            )
            """, on: db) { row in
            guard sqlite3_step(row) == SQLITE_DONE else { throw StoreError.database }
        }
    }

    private struct ExternalRow {
        var profile: ExternalConnectionProfile
        let sealed: String?
    }

    private func verifiedExternalRow(_ profile: ExternalConnectionProfile, on db: OpaquePointer) throws -> ExternalRow {
        guard let row = try externalRows(on: db, id: profile.id).first, row.profile.binding == profile.binding,
              profile.kind != .vnc || (row.profile.vncRequiresTLS == true) == (profile.vncRequiresTLS == true) else {
            throw PasswordError.profileChanged
        }
        return row
    }

    private func externalRows(on db: OpaquePointer, id: UUID? = nil) throws -> [ExternalRow] {
        let sql = "SELECT id, group_id, metadata, sealed FROM native_profiles" + (id == nil ? " ORDER BY id" : " WHERE id = ?1")
        return try statement(sql, on: db) { row in
            if let id { try bind(id.uuidString, at: 1, on: row) }
            var rows: [ExternalRow] = []
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return rows }
                guard status == SQLITE_ROW, let rawID = sqlite3_column_text(row, 0),
                      let text = sqlite3_column_text(row, 2), sqlite3_column_bytes(row, 2) <= 4096 else { throw StoreError.invalidRecord }
                var profile = try JSONDecoder().decode(ExternalConnectionProfile.self, from: Data(String(cString: text).utf8))
                guard profile.id.uuidString == String(cString: rawID) else { throw StoreError.invalidRecord }
                profile.groupID = sqlite3_column_text(row, 1).flatMap { UUID(uuidString: String(cString: $0)) }
                let sealed = sqlite3_column_text(row, 3).map { String(cString: $0) }
                rows.append(ExternalRow(profile: try profile.validated(), sealed: sealed))
            }
        }
    }
}

struct ExternalConnectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts
    let original: ExternalConnectionProfile?
    let kind: ExternalConnectionKind
    let groups: [ConnectionGroup]
    let store: ProfileStore
    let chooseKind: (() -> Void)?
    let sshProfiles: [ConnectionProfile]
    let save: (ExternalConnectionProfile, ExternalConnectionProfile?, ProfileStore.ServicePasswordChange) async throws -> Void
    @State private var name: String
    @State private var group: UUID?
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var device: String
    @State private var baud: UInt32
    @State private var moshAuthentication: MoshAuthentication
    @State private var moshJumpID: UUID?
    @State private var serialSettings: SerialSettings
    @State private var vncRequiresTLS: Bool
    @State private var sshProfileID: UUID?
    @State private var environmentTier: EnvironmentTier?
    @State private var password = ""
    @State private var hasPassword = false
    @State private var removePassword = false
    @State private var saving = false
    @State private var error: String?

    init(kind: ExternalConnectionKind, original: ExternalConnectionProfile? = nil, group: UUID? = nil,
         sshProfiles: [ConnectionProfile], groups: [ConnectionGroup], store: ProfileStore, chooseKind: (() -> Void)? = nil,
         save: @escaping (ExternalConnectionProfile, ExternalConnectionProfile?, ProfileStore.ServicePasswordChange) async throws -> Void) {
        self.kind = kind; self.original = original; self.groups = groups; self.store = store
        self.chooseKind = chooseKind; self.save = save; self.sshProfiles = sshProfiles
        _name = State(initialValue: original?.name ?? "")
        _group = State(initialValue: original?.groupID ?? group)
        _host = State(initialValue: original?.host ?? "")
        _port = State(initialValue: String(original?.port ?? kind.port))
        _user = State(initialValue: original?.user ?? "")
        _device = State(initialValue: original?.device ?? "")
        _baud = State(initialValue: original?.baud ?? 115200)
        _moshAuthentication = State(initialValue: original?.moshAuthentication ?? .password)
        _moshJumpID = State(initialValue: original?.moshJumpID)
        _serialSettings = State(initialValue: original?.serialSettings ?? SerialSettings())
        _vncRequiresTLS = State(initialValue: original == nil || original?.vncRequiresTLS == true)
        _sshProfileID = State(initialValue: original?.sshProfileID)
        _environmentTier = State(initialValue: original.flatMap { EnvironmentContextStore.shared.directTier(forConnection: $0.id) })
    }

    private var supportsPassword: Bool { kind != .serial && (kind != .mosh || moshAuthentication == .password) }

    private var moshJumpChoices: [(UUID?, String)] {
        var choices: [(UUID?, String)] = [(nil, local("无 · 直连"))]
        if let moshJumpID, !sshProfiles.contains(where: { $0.id == moshJumpID }) {
            choices.append((moshJumpID, local("连接引用的跳板配置不存在。")))
        }
        choices += sshProfiles.sorted { $0.name < $1.name }.map { (Optional($0.id), "\($0.name) · \($0.address)") }
        return choices
    }

    private var sshTunnelChoices: [(UUID?, String)] {
        var choices: [(UUID?, String)] = [(nil, local("不使用（直连）"))]
        if let sshProfileID, !sshProfiles.contains(where: { $0.id == sshProfileID }) {
            choices.append((sshProfileID, local("连接引用的跳板配置不存在。")))
        }
        choices += sshProfiles.sorted { $0.name < $1.name }.map { (Optional($0.id), "\($0.name) · \($0.address)") }
        return choices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: kind.symbol).foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(verbatim: original == nil ? local("新建 \(kind.title) 连接") : local("编辑 \(kind.title) 连接"))
                    .font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let chooseKind { WorkbenchAction("更换连接类型", compact: true) { chooseKind() }.disabled(saving) }
            }
            Text(kind == .vnc && vncRequiresTLS
                 ? "服务端需启用 VeNCrypt 证书认证。证书须受 macOS 信任，且与连接的主机名或 IP 匹配。"
                 : kind.guidance)
                .font(.system(size: 11)).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow { Text("名称"); WorkbenchField(label: local("名称"), text: $name, placeholder: kind.title, autofocus: true) }
                GridRow { Text("分组"); WorkbenchDropdown(local("分组"), selection: $group, choices: ConnectionGroupTree(groups).choices) }
                GridRow {
                    Text("环境等级")
                    EnvironmentTierDropdown(
                        selection: $environmentTier,
                        inherited: EnvironmentContextStore.shared.inheritedTier(groupID: group, groups: groups)
                    )
                }
                if kind == .serial {
                    GridRow { Text("串口设备"); WorkbenchField(label: local("串口设备"), text: $device, placeholder: "/dev/cu.usbserial-…") }
                    GridRow { Text("波特率"); WorkbenchDropdown(local("波特率"), selection: $baud, choices: ExternalConnectionProfile.baudRates.map { ($0, String($0)) }) }
                    GridRow {
                        Text("数据位")
                        WorkbenchDropdown(local("数据位"), selection: $serialSettings.dataBits,
                                          choices: SerialSettings.DataBits.allCases.map { ($0, String($0.rawValue)) })
                    }
                    GridRow {
                        Text("校验位")
                        WorkbenchDropdown(local("校验位"), selection: $serialSettings.parity,
                                          choices: SerialSettings.Parity.allCases.map { ($0, local($0.title)) })
                    }
                    GridRow {
                        Text("停止位")
                        WorkbenchDropdown(local("停止位"), selection: $serialSettings.stopBits,
                                          choices: SerialSettings.StopBits.allCases.map { ($0, String($0.rawValue)) })
                    }
                    GridRow {
                        Text("流量控制")
                        WorkbenchDropdown(local("流量控制"), selection: $serialSettings.flowControl,
                                          choices: SerialSettings.FlowControl.allCases.map { ($0, local($0.title)) })
                    }
                } else {
                    if kind == .vnc || kind == .telnet {
                        GridRow {
                            Text("SSH 隧道")
                            WorkbenchDropdown(local("SSH 隧道"), selection: $sshProfileID, choices: sshTunnelChoices)
                        }
                    }
                    GridRow { Text("主机"); WorkbenchField(label: local("主机"), text: $host, placeholder: "host.example") }
                    GridRow { Text("端口"); WorkbenchField(label: local("端口"), text: $port, placeholder: String(kind.port)) }
                    if kind == .vnc {
                        GridRow {
                            Text("连接安全")
                            WorkbenchDropdown(local("连接安全"), selection: $vncRequiresTLS,
                                              choices: [(true, local("要求 TLS（验证证书）")), (false, local("未加密（兼容旧服务器）"))])
                        }
                    } else {
                        GridRow { Text("用户名"); WorkbenchField(label: local("用户名"), text: $user, placeholder: "") }
                    }
                    if kind == .mosh {
                        GridRow {
                            Text("认证方式")
                            WorkbenchDropdown(local("认证方式"), selection: $moshAuthentication,
                                              choices: MoshAuthentication.allCases.map { ($0, local($0.ssh.title)) })
                        }
                        GridRow {
                            Text("SSH 跳板")
                            WorkbenchDropdown(local("SSH 跳板"), selection: $moshJumpID, choices: moshJumpChoices)
                        }
                    }
                    if supportsPassword {
                        GridRow {
                            Text("密码")
                            WorkbenchField(label: local("密码"), text: $password, placeholder: local("留空则不更改密码"), secure: true)
                        }
                    }
                }
            }.font(.system(size: 12)).disabled(saving)
            if supportsPassword && hasPassword && !removePassword {
                HStack {
                    WorkbenchAction("复制已保存密码", compact: true, action: copyPassword)
                    WorkbenchAction("移除已保存的密码", compact: true) { removePassword = true }
                }
            } else if supportsPassword && removePassword {
                WorkbenchAction("保留已保存的密码", compact: true) { removePassword = false }
            }
            if let error { Text(verbatim: error).font(.system(size: 11)).foregroundStyle(PanelPalette.warning) }
            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }.disabled(saving)
                WorkbenchAction("保存", primary: true, shortcut: .defaultAction, action: submit).disabled(saving || name.isEmpty)
            }
        }
        .padding(16).frame(width: 430).background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .interactiveDismissDisabled(saving)
        .onChange(of: moshAuthentication) { _, method in if method != .password { password = "" } }
        .task { if let original { hasPassword = (try? await store.hasExternalPassword(original)) == true } }
    }

    private func local(_ text: LocalizedStringResource) -> String { WorkbenchLocalization.string(text, locale: locale) }

    private func copyPassword() {
        guard let original else { return }
        Task {
            do {
                guard let secret = try await store.externalPassword(original), SavedPasswordClipboard.copy(secret) else { throw ProfileStore.PasswordError.invalidRecord }
                toasts?.show(.init(text: local("已复制密码"), icon: "checkmark.circle"))
            } catch { self.error = local("无法复制已保存的密码。") }
        }
    }

    private func submit() {
        guard !saving else { return }
        if kind != .serial && UInt16(port) == nil { error = local("请输入 1 到 65535 之间的端口。"); return }
        var profile = ExternalConnectionProfile(id: original?.id ?? UUID(), kind: kind, name: name, host: host,
            port: UInt16(port) ?? 0, user: user, device: device, baud: baud, groupID: group,
            moshAuthentication: kind == .mosh && moshAuthentication != .password ? moshAuthentication : nil,
            moshJumpID: kind == .mosh ? moshJumpID : nil, serialSettings: kind == .serial ? serialSettings : nil,
            sshProfileID: (kind == .vnc || kind == .telnet) ? sshProfileID : nil)
        if kind == .vnc && vncRequiresTLS { profile.vncRequiresTLS = true }
        let change: ProfileStore.ServicePasswordChange = !supportsPassword || removePassword && password.isEmpty
            ? .remove : password.isEmpty ? .keep : .replace(password)
        saving = true; error = nil
        Task {
            defer { saving = false }
            do {
                try await save(profile, original, change)
                EnvironmentContextStore.shared.setConnectionTier(environmentTier, for: profile.id)
                password = ""
                dismiss()
            }
            catch let failure as ProfileValidation { error = failure.message }
            catch { self.error = local("未保存连接，请检查本地连接目录和密码配置。") }
        }
    }
}
