import AppKit
import CoreFoundation
import Foundation

struct TerminalRGB: Equatable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init(_ hex: UInt32) {
        red = UInt8(truncatingIfNeeded: hex >> 16)
        green = UInt8(truncatingIfNeeded: hex >> 8)
        blue = UInt8(truncatingIfNeeded: hex)
    }

    init?(hex: String) {
        let bytes = hex.utf8
        guard bytes.count == 7, bytes.first == 0x23,
              bytes.dropFirst().allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(value)
    }

    init?(color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
        guard channels.allSatisfy(\.isFinite) else { return nil }
        let bytes = channels.map { UInt8((min(1, max(0, $0)) * 255).rounded()) }
        self.init(UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2]))
    }

    var hex: String { String(format: "#%02X%02X%02X", Int(red), Int(green), Int(blue)) }

    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}

enum TerminalColorRole: String, CaseIterable {
    case background = "terminal.background"
    case foreground = "terminal.foreground"
    case cursor = "terminalCursor.foreground"
    case cursorText = "terminalCursor.background"
    case selection = "terminal.selectionBackground"
    case selectionText = "terminal.selectionForeground"
    case black = "terminal.ansiBlack"
    case red = "terminal.ansiRed"
    case green = "terminal.ansiGreen"
    case yellow = "terminal.ansiYellow"
    case blue = "terminal.ansiBlue"
    case magenta = "terminal.ansiMagenta"
    case cyan = "terminal.ansiCyan"
    case white = "terminal.ansiWhite"
    case brightBlack = "terminal.ansiBrightBlack"
    case brightRed = "terminal.ansiBrightRed"
    case brightGreen = "terminal.ansiBrightGreen"
    case brightYellow = "terminal.ansiBrightYellow"
    case brightBlue = "terminal.ansiBrightBlue"
    case brightMagenta = "terminal.ansiBrightMagenta"
    case brightCyan = "terminal.ansiBrightCyan"
    case brightWhite = "terminal.ansiBrightWhite"

    // SwiftTerm expects the sixteen base/bright colors in ANSI order.
    static let ansi: [Self] = [
        .black, .red, .green, .yellow, .blue, .magenta, .cyan, .white,
        .brightBlack, .brightRed, .brightGreen, .brightYellow, .brightBlue, .brightMagenta, .brightCyan, .brightWhite,
    ]

    var defaultColor: TerminalRGB {
        let hex: UInt32 = switch self {
        case .background, .cursorText: 0x212125
        case .foreground, .selectionText: 0xece9ee
        case .cursor: 0xd2bef2
        case .selection: 0x423653
        case .black: 0x26242c
        case .red: 0xe6989b
        case .green: 0x9acbb6
        case .yellow: 0xe6bd93
        case .blue: 0x9db6df
        case .magenta: 0xc4abe4
        case .cyan: 0x9ccacb
        case .white: 0xd9d3df
        case .brightBlack: 0xa39bab
        case .brightRed: 0xffb1b3
        case .brightGreen: 0xb2dec9
        case .brightYellow: 0xffd3a6
        case .brightBlue: 0xb5ccf3
        case .brightMagenta: 0xdcc7f6
        case .brightCyan: 0xb8e0df
        case .brightWhite: 0xf2edf4
        }
        return TerminalRGB(hex)
    }

    static let iTermRoles: [(String, Self)] = [
        ("Background Color", .background), ("Foreground Color", .foreground),
        ("Cursor Color", .cursor), ("Cursor Text Color", .cursorText),
        ("Selection Color", .selection), ("Selected Text Color", .selectionText),
    ] + ansi.enumerated().map { ("Ansi \($0.offset) Color", $0.element) }
}

struct TerminalPalette: Equatable {
    static let dark = Self()
    static let light: Self = {
        var palette = Self()
        for role in TerminalColorRole.allCases {
            let hex: UInt32 = switch role {
            case .background, .cursorText: 0xf7f7fa
            case .foreground, .selectionText: 0x26232e
            case .cursor: 0x5e448e
            case .selection: 0xe8e0f4
            case .black: 0x24222b
            case .red: 0xa13035
            case .green: 0x216650
            case .yellow: 0x7e5015
            case .blue: 0x244a9c
            case .magenta: 0x733a85
            case .cyan: 0x16606a
            case .white: 0x56515d
            case .brightBlack: 0x625c6f
            case .brightRed: 0xb52743
            case .brightGreen: 0x1c6950
            case .brightYellow: 0x87501c
            case .brightBlue: 0x2b54a8
            case .brightMagenta: 0x7d3995
            case .brightCyan: 0x176575
            case .brightWhite: 0x463f51
            }
            palette[role] = TerminalRGB(hex)
        }
        return palette
    }()

    private var overrides: [TerminalColorRole: TerminalRGB] = [:]

    subscript(_ role: TerminalColorRole) -> TerminalRGB {
        get { overrides[role] ?? role.defaultColor }
        set { overrides[role] = newValue == role.defaultColor ? nil : newValue }
    }

    var isCustomized: Bool { !overrides.isEmpty }

    func resolved(isLight: Bool) -> Self {
        // Older settings serialize all the dark defaults. Only meaningful overrides pin the palette.
        isLight && !isCustomized ? .light : self
    }
}

struct TerminalSettings: Equatable {
    // v1 remains readable. v2 adds preferences while retaining existing terminal keys and paths.
    static let version = 2
    static let systemFont = "system"
    static let fontSizes = 8...32
    static let scrollbackLimits = 0...20_000
    static let defaults = Self()

    var fontFamily = Self.systemFont
    var fontSize = 13
    var scrollback = 5_000
    var shellPath: String?
    var language: WorkbenchLanguage = .system
    var keybindings: [WorkbenchBinding: String] = [:]
    var palette = TerminalPalette.dark
    var cursorStyle: TerminalCursorPreset = .steadyBar
    var copyOnSelect = false
    var rightClickPaste = false
    var allowOsc52Clipboard = false
    var keywordHighlighting = false
    var autoReconnectSSH = false

    // JSON and existing custom palettes continue to use the original dark defaults as their base.
    subscript(_ role: TerminalColorRole) -> TerminalRGB {
        get { palette[role] }
        set { palette[role] = newValue }
    }

    var customFont: NSFont? {
        guard fontFamily != Self.systemFont, let font = NSFont(name: fontFamily, size: CGFloat(fontSize)),
              font.isFixedPitch else { return nil }
        return font
    }

    var resolvedFont: NSFont { customFont ?? .monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular) }

    // An unavailable name can travel with the JSON. The terminal still has a usable fixed-width font.
    var usesFontFallback: Bool { fontFamily != Self.systemFont && customFont == nil }

    private enum Key: String, CaseIterable {
        case version
        case fontFamily = "terminal.integrated.fontFamily"
        case fontSize = "terminal.integrated.fontSize"
        case scrollback = "terminal.integrated.scrollback"
        case colors = "workbench.colorCustomizations"
        case shell = "terminal.integrated.shell.osx"
        case language = "workbench.language"
        case keybindings = "workbench.keybindings"
        case cursorStyle = "terminal.integrated.cursorStyle"
        case copyOnSelect = "terminal.integrated.copyOnSelect"
        case rightClickPaste = "terminal.integrated.rightClickPaste"
        case allowOsc52Clipboard = "terminal.integrated.allowOsc52Clipboard"
        case keywordHighlighting = "terminal.integrated.keywordHighlighting"
        case autoReconnectSSH = "terminal.integrated.autoReconnectSSH"
    }

    static let maxJSONBytes = 64 * 1024

    static func decodeJSON(_ data: Data) throws -> Self {
        guard data.count <= maxJSONBytes else { throw TerminalSettingsError.tooLarge }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw TerminalSettingsError.invalidJSON
        }
        guard let version = integer(root[Key.version.rawValue]) else {
            throw TerminalSettingsError.invalidValue(Key.version.rawValue)
        }
        guard version == 1 || version == Self.version else { throw TerminalSettingsError.unsupportedVersion(version) }
        if let unknown = root.keys.sorted().first(where: { Key(rawValue: $0) == nil }) {
            throw TerminalSettingsError.unknownKey(unknown)
        }
        var settings = Self.defaults
        if let raw = root[Key.fontFamily.rawValue] {
            guard let name = raw as? String else { throw TerminalSettingsError.invalidValue(Key.fontFamily.rawValue) }
            settings.fontFamily = name
        }
        for (key, path) in [(Key.fontSize, \Self.fontSize), (.scrollback, \Self.scrollback)] {
            if let raw = root[key.rawValue] {
                guard let value = integer(raw) else { throw TerminalSettingsError.invalidValue(key.rawValue) }
                settings[keyPath: path] = value
            }
        }
        if let raw = root[Key.colors.rawValue] {
            guard let overrides = raw as? [String: Any] else { throw TerminalSettingsError.invalidValue(Key.colors.rawValue) }
            for key in overrides.keys.sorted() {
                guard let role = TerminalColorRole(rawValue: key) else { throw TerminalSettingsError.unknownKey(key) }
                guard let value = overrides[key] as? String, let color = TerminalRGB(hex: value) else {
                    throw TerminalSettingsError.invalidValue(key)
                }
                settings[role] = color
            }
        }
        if let raw = root[Key.shell.rawValue] {
            guard let shell = raw as? String else { throw TerminalSettingsError.invalidValue(Key.shell.rawValue) }
            if shell != "system" { settings.shellPath = shell }
        }
        if let raw = root[Key.language.rawValue] {
            guard let value = raw as? String, let language = WorkbenchLanguage(rawValue: value) else {
                throw TerminalSettingsError.invalidValue(Key.language.rawValue)
            }
            settings.language = language
        }
        if let raw = root[Key.keybindings.rawValue] {
            guard let bindings = raw as? [String: Any] else { throw TerminalSettingsError.invalidValue(Key.keybindings.rawValue) }
            for key in bindings.keys.sorted() {
                guard let binding = WorkbenchBinding(rawValue: key) else {
                    throw TerminalSettingsError.unknownKey("\(Key.keybindings.rawValue).\(key)")
                }
                guard let value = bindings[key] as? String else { throw TerminalSettingsError.invalidShortcut(key) }
                settings.keybindings[binding] = value
            }
        }
        if let raw = root[Key.cursorStyle.rawValue] {
            guard let val = raw as? String, let style = TerminalCursorPreset(rawValue: val) else {
                throw TerminalSettingsError.invalidValue(Key.cursorStyle.rawValue)
            }
            settings.cursorStyle = style
        }
        for (key, path) in [
            (Key.copyOnSelect, \Self.copyOnSelect),
            (.rightClickPaste, \Self.rightClickPaste),
            (.allowOsc52Clipboard, \Self.allowOsc52Clipboard),
            (.keywordHighlighting, \Self.keywordHighlighting),
            (.autoReconnectSSH, \Self.autoReconnectSSH),
        ] {
            if let raw = root[key.rawValue] {
                guard let flag = boolean(raw) else { throw TerminalSettingsError.invalidValue(key.rawValue) }
                settings[keyPath: path] = flag
            }
        }
        try settings.validate()
        return settings
    }

    func encodeJSON() throws -> Data {
        try validate()
        let palette = Dictionary(uniqueKeysWithValues: TerminalColorRole.allCases.map { ($0.rawValue, self[$0].hex) })
        var root: [String: Any] = [
            Key.version.rawValue: Self.version, Key.fontFamily.rawValue: fontFamily, Key.fontSize.rawValue: fontSize,
            Key.scrollback.rawValue: scrollback, Key.colors.rawValue: palette,
            Key.shell.rawValue: shellPath ?? "system", Key.language.rawValue: language.rawValue,
            Key.keybindings.rawValue: Dictionary(uniqueKeysWithValues: keybindings.map { ($0.key.rawValue, $0.value) }),
        ]
        if cursorStyle != .steadyBar { root[Key.cursorStyle.rawValue] = cursorStyle.rawValue }
        if copyOnSelect { root[Key.copyOnSelect.rawValue] = true }
        if rightClickPaste { root[Key.rightClickPaste.rawValue] = true }
        if allowOsc52Clipboard { root[Key.allowOsc52Clipboard.rawValue] = true }
        if keywordHighlighting { root[Key.keywordHighlighting.rawValue] = true }
        if autoReconnectSSH { root[Key.autoReconnectSSH.rawValue] = true }
        var data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        return data
    }

    func shortcut(for binding: WorkbenchBinding) -> WorkbenchShortcut? {
        WorkbenchShortcut(keybindings[binding] ?? binding.defaultValue)
    }

    func validate() throws {
        guard !fontFamily.isEmpty, fontFamily.utf8.count <= 128,
              fontFamily == fontFamily.trimmingCharacters(in: .whitespacesAndNewlines),
              fontFamily.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw TerminalSettingsError.invalidValue(Key.fontFamily.rawValue)
        }
        guard Self.fontSizes.contains(fontSize) else {
            throw TerminalSettingsError.outOfRange(Key.fontSize.rawValue, Self.fontSizes)
        }
        guard Self.scrollbackLimits.contains(scrollback) else {
            throw TerminalSettingsError.outOfRange(Key.scrollback.rawValue, Self.scrollbackLimits)
        }
        if let shellPath, !LocalShellChoices.isPath(shellPath) { throw TerminalSettingsError.invalidValue(Key.shell.rawValue) }
        var active = Set<WorkbenchShortcut>()
        for binding in WorkbenchBinding.allCases {
            guard let shortcut = shortcut(for: binding) else { throw TerminalSettingsError.invalidShortcut(binding.rawValue) }
            guard !shortcut.isReserved else { throw TerminalSettingsError.reservedShortcut(shortcut.value) }
            if shortcut.value != "none", !active.insert(shortcut).inserted {
                throw TerminalSettingsError.duplicateShortcut(shortcut.value)
            }
        }
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

enum TerminalITermColors {
    static let maxBytes = 256 * 1024

    static func importColors(_ data: Data, into settings: TerminalSettings, isLight: Bool = false) throws -> TerminalSettings {
        guard data.count <= maxBytes else { throw TerminalSettingsError.tooLarge }
        guard let preset = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            throw TerminalSettingsError.invalidPreset
        }
        var palette = settings.palette.resolved(isLight: isLight)
        var imported = false
        for (key, role) in TerminalColorRole.iTermRoles {
            guard let raw = preset[key] else { continue }
            guard let components = raw as? [String: Any], let color = parseColor(components) else {
                throw TerminalSettingsError.invalidPresetColor(key)
            }
            palette[role] = color
            imported = true
        }
        guard imported else { throw TerminalSettingsError.invalidPreset }
        var result = settings
        result.palette = palette
        return result
    }

    private static func parseColor(_ values: [String: Any]) -> TerminalRGB? {
        func component(_ key: String) -> CGFloat? {
            guard let number = values[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return (0...1).contains(value) ? CGFloat(value) : nil
        }
        guard let red = component("Red Component"), let green = component("Green Component"),
              let blue = component("Blue Component"),
              values["Alpha Component"] == nil || component("Alpha Component") != nil else { return nil }
        // Import colors only; profiles, commands, images and transparency are never applied.
        let source: NSColor
        switch values["Color Space"] {
        case nil, "Calibrated" as String:
            source = NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1)
        case "sRGB" as String:
            source = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        case "Display P3" as String, "P3" as String:
            source = NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
        default: return nil
        }
        return TerminalRGB(color: source)
    }
}

enum TerminalSettingsError: LocalizedError {
    case invalidJSON, tooLarge, unsupportedVersion(Int), unknownKey(String), invalidValue(String)
    case outOfRange(String, ClosedRange<Int>)
    case invalidShortcut(String), reservedShortcut(String), duplicateShortcut(String)
    case invalidPreset, invalidPresetColor(String)
    case notRegularFile, readFailed, writeFailed, changedOnDisk, missingJSON, cannotOpenJSON

    var errorDescription: String? { WorkbenchLocalization.string(resource) }

    func message(locale: Locale) -> String { WorkbenchLocalization.string(resource, locale: locale) }

    private var resource: LocalizedStringResource {
        switch self {
        case .invalidJSON: "终端设置文件必须是一个有效的 JSON 对象。"
        case .tooLarge: "文件超过大小限制。"
        case let .unsupportedVersion(version): "不支持终端设置版本 \(version)。"
        case let .unknownKey(key): "未知的终端设置项：\(key)。"
        case let .invalidValue(key): "终端设置项 \(key) 的值或类型无效。"
        case let .outOfRange(key, range): "\(key) 必须介于 \(range.lowerBound) 和 \(range.upperBound) 之间。"
        case let .invalidShortcut(key): "快捷键 \(key) 的格式无效。请包含 cmd，或使用 none 停用。"
        case let .reservedShortcut(value): "\(value) 已保留给系统或其他工作台命令。"
        case let .duplicateShortcut(value): "\(value) 已分配给多个命令。"
        case .invalidPreset: "此文件不包含可导入的 iTerm2 配色。"
        case let .invalidPresetColor(key): "iTerm2 配色项 \(key) 无效或使用了不支持的色彩空间。"
        case .notRegularFile: "请选择普通文件，不支持符号链接。"
        case .readFailed: "无法读取文件。请检查文件权限。"
        case .writeFailed: "无法写入终端设置。请检查文件夹权限。"
        case .changedOnDisk: "JSON 文件已在磁盘上更改。请先检查文件并重新载入。"
        case .missingJSON: "找不到设置 JSON。可打开 JSON 以重新创建文件。"
        case .cannotOpenJSON: "无法打开终端设置 JSON。请在文本编辑器中直接打开文件。"
        }
    }
}
