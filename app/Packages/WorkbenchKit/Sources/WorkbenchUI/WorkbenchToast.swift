import AppKit
import Observation
import SwiftUI

public struct WorkbenchToast: Identifiable {
    public let id = UUID()
    let text: String
    let icon: String

    public init(text: String, icon: String) { (self.text, self.icon) = (text, icon) }

    public static func copied(_ text: String) -> Self { .init(text: text, icon: "doc.on.doc") }
    public static func pasted(_ text: String) -> Self { .init(text: text, icon: "clipboard") }
}

@Observable @MainActor public final class WorkbenchToastCenter {
    private(set) var current: WorkbenchToast?

    public init() {}

    public func show(_ toast: WorkbenchToast) { current = toast }
    func expire(_ id: UUID) {
        if current?.id == id { current = nil }
    }
}

private struct WorkbenchToastKey: EnvironmentKey {
    static let defaultValue: WorkbenchToastCenter? = nil
}

public extension EnvironmentValues {
    var workbenchToast: WorkbenchToastCenter? {
        get { self[WorkbenchToastKey.self] }
        set { self[WorkbenchToastKey.self] = newValue }
    }
}

public struct WorkbenchToastOverlay: ViewModifier {
    let center: WorkbenchToastCenter
    let foreground: Color
    let background: Color
    let border: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(center: WorkbenchToastCenter, foreground: Color, background: Color, border: Color) {
        (self.center, self.foreground, self.background, self.border) = (center, foreground, background, border)
    }

    public func body(content: Content) -> some View {
        content.environment(\.workbenchToast, center)
            .overlay(alignment: .top) {
                ZStack {
                    if let toast = center.current {
                        Label(toast.text, systemImage: toast.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .labelStyle(.titleAndIcon).foregroundStyle(foreground)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .background(background, in: Capsule())
                            .overlay { Capsule().strokeBorder(border) }
                            .accessibilityIdentifier("workbench-toast")
                            .transition(.opacity)
                    }
                }
                .padding(.top, 12)
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: center.current?.id)
                .task(id: center.current?.id) { @MainActor in
                    guard let toast = center.current else { return }
                    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                         userInfo: [.announcement: toast.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
                    do { try await Task.sleep(for: .seconds(1.75)) } catch { return }
                    center.expire(toast.id)
                }
                .onDisappear {
                    if let toast = center.current { center.expire(toast.id) }
                }
            }
    }
}
