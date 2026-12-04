import SwiftUI
import WorkbenchUI

extension WorkbenchToast {
    static func copied() -> Self { .copied(WorkbenchLocalization.string("已复制到剪贴板")) }
    static func pasted() -> Self { .pasted(WorkbenchLocalization.string("已粘贴到终端")) }
}

struct WorkbenchToastHost: ViewModifier {
    let center: WorkbenchToastCenter

    func body(content: Content) -> some View {
        content.modifier(WorkbenchToastOverlay(center: center, foreground: PanelPalette.ink,
                                              background: Color(nsColor: WorkbenchSearchAppearance.color(0x352e3d)),
                                              border: PanelPalette.accent.opacity(0.65)))
    }
}
