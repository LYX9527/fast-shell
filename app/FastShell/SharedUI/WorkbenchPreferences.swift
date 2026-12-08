import Foundation
import SwiftUI

/// Shared controls distinguish a catalog key from text already resolved by the caller.
/// The latter is also used for user and protocol values, which must never be translated.
enum WorkbenchDisplayText {
    case resource(LocalizedStringResource)
    case verbatim(String)

    var text: Text {
        switch self {
        case let .resource(resource): Text(resource)
        case let .verbatim(value): Text(verbatim: value)
        }
    }
}

private struct WorkbenchLocaleModifier: ViewModifier {
    @ObservedObject var settings: TerminalSettingsStore

    func body(content: Content) -> some View {
        content.environment(\.locale, settings.current.language.locale)
    }
}

extension View {
    @MainActor func workbenchLocale(_ settings: TerminalSettingsStore = .shared) -> some View {
        modifier(WorkbenchLocaleModifier(settings: settings))
    }
}

enum WorkbenchBinding: String, CaseIterable {
    case newWindow, newLocalTerminal, findInTerminal, toggleSplit, focusLeft, focusRight

    var defaultValue: String {
        switch self {
        case .newWindow: "cmd+n"
        case .newLocalTerminal: "cmd+t"
        case .findInTerminal: "cmd+f"
        case .toggleSplit: "cmd+backslash"
        case .focusLeft: "cmd+opt+left"
        case .focusRight: "cmd+opt+right"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .newWindow: "新建窗口"
        case .newLocalTerminal: "新建本地终端"
        case .findInTerminal: "在当前终端查找"
        case .toggleSplit: "左右分屏"
        case .focusLeft: "聚焦左侧窗格"
        case .focusRight: "聚焦右侧窗格"
        }
    }
}

struct WorkbenchShortcut: Equatable, Hashable {
    let value: String
    private let modifiers: Set<Modifier>
    private let key: String?

    private enum Modifier: String, CaseIterable {
        case cmd, ctrl, opt, shift
    }

    private static let namedKeys: [String: KeyEquivalent] = [
        "left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow,
        "backslash": "\\", "space": .space, "minus": "-", "equals": "=", "period": ".", "comma": ","
    ]

    init?(_ input: String) {
        guard input.utf8.count <= 64 else { return nil }
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if input == "none" {
            (value, modifiers, key) = (input, [], nil)
            return
        }
        let parts = input.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard (2...5).contains(parts.count), let key = parts.last,
              Self.namedKeys[key] != nil || (key.utf8.count == 1 && "abcdefghijklmnopqrstuvwxyz0123456789".contains(key)) else { return nil }
        let parsed = parts.dropLast().compactMap(Modifier.init(rawValue:))
        let mask = Set(parsed)
        // Require Command so input intended for a local or remote PTY is not intercepted.
        guard mask.contains(.cmd), mask.count == parts.count - 1 else { return nil }
        self.key = key
        modifiers = mask
        value = (Modifier.allCases.filter(mask.contains).map(\.rawValue) + [key]).joined(separator: "+")
    }

    var keyboardShortcut: KeyboardShortcut? {
        guard let key else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.cmd) { flags.insert(.command) }
        if modifiers.contains(.ctrl) { flags.insert(.control) }
        if modifiers.contains(.opt) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        return KeyboardShortcut(Self.namedKeys[key] ?? KeyEquivalent(Character(key)), modifiers: flags)
    }

    struct Keycap {
        let glyph: String
        var spokenName: LocalizedStringResource? = nil
    }

    var keycaps: [Keycap] {
        guard let key else { return [] }
        var caps: [Keycap] = []
        if modifiers.contains(.ctrl) { caps.append(.init(glyph: "⌃", spokenName: "Control 键")) }
        if modifiers.contains(.opt) { caps.append(.init(glyph: "⌥", spokenName: "Option 键")) }
        if modifiers.contains(.shift) { caps.append(.init(glyph: "⇧", spokenName: "Shift 键")) }
        if modifiers.contains(.cmd) { caps.append(.init(glyph: "⌘", spokenName: "Command 键")) }
        switch key {
        case "left": caps.append(.init(glyph: "←", spokenName: "左箭头键"))
        case "right": caps.append(.init(glyph: "→", spokenName: "右箭头键"))
        case "up": caps.append(.init(glyph: "↑", spokenName: "上箭头键"))
        case "down": caps.append(.init(glyph: "↓", spokenName: "下箭头键"))
        case "space": caps.append(.init(glyph: "␣", spokenName: "空格键"))
        case "backslash": caps.append(.init(glyph: "\\"))
        case "minus": caps.append(.init(glyph: "−"))
        case "equals": caps.append(.init(glyph: "="))
        case "period": caps.append(.init(glyph: "."))
        case "comma": caps.append(.init(glyph: ","))
        default: caps.append(.init(glyph: key.uppercased()))
        }
        return caps
    }

    /// Protect normal macOS editing/window commands, numbered tabs, and fixed calls in workbench pages.
    var isReserved: Bool {
        let reserved: Set<String> = [
            "cmd+a", "cmd+c", "cmd+v", "cmd+x", "cmd+z", "cmd+shift+z", "cmd+shift+v",
            "cmd+s", "cmd+shift+s", "cmd+o", "cmd+q", "cmd+w", "cmd+shift+w",
            "cmd+h", "cmd+opt+h", "cmd+m", "cmd+opt+m", "cmd+comma", "cmd+space", "cmd+opt+space",
            "cmd+shift+k", "cmd+shift+g", "cmd+ctrl+f", "cmd+period",
        ]
        return reserved.contains(value) || (modifiers == [.cmd] && key.map { "123456789".contains($0) } == true)
    }
}

enum LocalShellChoices {
    static func isPath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func installed() -> [String] {
        guard let input = try? TerminalSettingsFile.read(URL(fileURLWithPath: "/etc/shells"), limit: 65_536),
              let list = String(data: input, encoding: .utf8) else { return [] }
        let candidates = list.split(separator: "\n").map {
            $0.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Set(candidates.filter { path in
            isPath(path) && FileManager.default.isExecutableFile(atPath: path)
                && (try? URL(fileURLWithPath: path).resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }).sorted()
    }
}
