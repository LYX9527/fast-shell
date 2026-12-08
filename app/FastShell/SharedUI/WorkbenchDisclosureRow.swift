import SwiftUI

/// A stable tree header. Expanding a group changes its indicator, not the label's layout.
struct WorkbenchDisclosureRow: View {
    let title: String
    let isExpanded: Bool
    var locksExpansion = false
    let menuLabel: String
    let toggle: () -> Void
    let items: () -> [WorkbenchPopupItem]

    var body: some View {
        HStack(spacing: 4) {
            Button {
                if !locksExpansion { toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(PanelPalette.muted)
                        .frame(width: 13, height: 24)
                        .accessibilityHidden(true)
                    Text(verbatim: title).fontWeight(.semibold).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(locksExpansion)
            .accessibilityValue(isExpanded ? Text("已展开") : Text("已折叠"))
            WorkbenchMenuButton(label: menuLabel, items: items) {
                Image(systemName: "ellipsis").frame(width: 20, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .frame(height: 24)
        .contentShape(Rectangle())
        .workbenchContextMenu(title, items: items)
    }
}
