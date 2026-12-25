import AppKit
import Foundation
import SwiftUI

struct RedisStreamGroupsView: View {
    let groups: [RedisStreamGroupInfo]
    let loading: Bool
    let onRefresh: () -> Void
    @State private var expandedGroups: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Stream 消费组 (XINFO GROUPS · \(groups.count))", systemImage: "person.3.sequence")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PanelPalette.accent)
                Spacer()
                WorkbenchAction(loading ? "读取中…" : "刷新消费组", compact: true, action: onRefresh)
                    .disabled(loading)
            }
            if groups.isEmpty {
                Text(loading ? "正在查询 XINFO GROUPS…" : "当前 Stream 尚未创建消费组。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
            } else {
                ForEach(groups) { grp in
                    let isOpen = expandedGroups.contains(grp.name)
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            if isOpen { expandedGroups.remove(grp.name) }
                            else { expandedGroups.insert(grp.name) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(PanelPalette.muted)
                                Text(verbatim: grp.name)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                Spacer()
                                Text("Pending \(grp.pendingCount)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(grp.pendingCount > 0 ? PanelPalette.warning : PanelPalette.muted)
                                if let lag = grp.lag {
                                    Text("Lag \(lag)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(lag > 0 ? PanelPalette.error : PanelPalette.good)
                                }
                                Text("\(grp.consumersCount) 消费者")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PanelPalette.muted)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Text(verbatim: "Last Delivered: \(grp.lastDeliveredID)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                        if isOpen && !grp.consumers.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(grp.consumers) { c in
                                    HStack {
                                        Text(verbatim: c.name).font(.system(size: 10.5, design: .monospaced))
                                        Spacer()
                                        Text("Pending \(c.pending) · Idle \(c.idleMs) ms")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(PanelPalette.muted)
                                    }
                                }
                            }
                            .padding(.leading, 14)
                        }
                    }
                    .padding(7)
                    .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
        .padding(8)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track) }
    }
}

struct RedisHistoryCommandField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let history: [String]
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.textColor = PanelPalette.Native.ink
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RedisHistoryCommandField
        private var historyCursor: Int?
        private var draftBeforeHistory: String = ""

        init(_ parent: RedisHistoryCommandField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
            historyCursor = nil
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                historyCursor = nil
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                let items = parent.history
                guard !items.isEmpty else { return true }
                let nextIdx: Int
                if let current = historyCursor {
                    nextIdx = max(0, current - 1)
                } else {
                    draftBeforeHistory = parent.text
                    nextIdx = items.count - 1
                }
                historyCursor = nextIdx
                let val = items[nextIdx]
                parent.text = val
                control.stringValue = val
                textView.setSelectedRange(NSRange(location: (val as NSString).length, length: 0))
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                guard let current = historyCursor else { return false }
                let items = parent.history
                if current + 1 < items.count {
                    let nextIdx = current + 1
                    historyCursor = nextIdx
                    let val = items[nextIdx]
                    parent.text = val
                    control.stringValue = val
                    textView.setSelectedRange(NSRange(location: (val as NSString).length, length: 0))
                } else {
                    historyCursor = nil
                    parent.text = draftBeforeHistory
                    control.stringValue = draftBeforeHistory
                    textView.setSelectedRange(NSRange(location: (draftBeforeHistory as NSString).length, length: 0))
                }
                return true
            }
            return false
        }
    }
}
