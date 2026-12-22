import AppKit
import SwiftUI

enum WorkbenchAppearance: String, CaseIterable {
    case system, light, dark

    var title: LocalizedStringResource {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    @MainActor var override: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// App chrome is a local preference, independent of imported terminal themes and settings drafts.
@MainActor
final class WorkbenchAppearanceStore: ObservableObject {
    static let shared = WorkbenchAppearanceStore(defaults: .standard)
    static let defaultsKey = "workbench.appearance"

    private let defaults: UserDefaults

    @Published var selection: WorkbenchAppearance {
        didSet {
            guard selection != oldValue else { return }
            defaults.set(selection.rawValue, forKey: Self.defaultsKey)
            apply(to: NSApplication.shared)
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        selection = defaults.string(forKey: Self.defaultsKey).flatMap(WorkbenchAppearance.init(rawValue:)) ?? .system
    }

    func apply(to app: NSApplication) {
        // A nil override preserves live macOS appearance changes. Both SwiftUI hosting
        // windows and independently created AppKit windows inherit from the application.
        app.appearance = selection.override
    }
}
