import AppKit
import SwiftUI
import WorkbenchUI

enum SuperCommandCategory: String, CaseIterable, Identifiable {
    case all
    case connections
    case openTabs
    case api
    case sql
    case snippets
    case actions

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .all: "全部"
        case .connections: "连接"
        case .openTabs: "已开标签"
        case .api: "API"
        case .sql: "SQL 查询"
        case .snippets: "命令片段"
        case .actions: "动作 & 工作区"
        }
    }
}

struct SuperCommandItem: Identifiable {
    let id: String
    let category: SuperCommandCategory
    let title: String
    let subtitle: String
    let badgeText: String?
    let environmentTier: EnvironmentTier?
    let systemIcon: String?
    let serverIcon: ServerIconPreset?
    let searchFields: [String]
    let execute: @MainActor () -> Void
}

struct SuperCommandPaletteView: View {
    @Environment(\.locale) private var locale
    let items: [SuperCommandItem]
    var onDirectCommand: (@MainActor (DirectConnectCommandParser.Action) -> Void)? = nil
    let onNewConnection: @MainActor () -> Void
    let onNewLocalTerminal: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    @State private var query = ""
    @State private var category: SuperCommandCategory = .all
    @State private var selectionIndex = 0
    @State private var cachedResults: [ScoredEntry] = []
    @State private var hasComputedInitial = false

    fileprivate struct ScoredEntry: Identifiable {
        let item: SuperCommandItem
        let score: Int
        let titleHits: Set<Int>
        var id: String { item.id }
    }

    private func computeScoredEntries() -> [ScoredEntry] {
        var results: [ScoredEntry] = []
        if category == .all, let direct = DirectConnectCommandParser.parse(query, locale: locale), let onDirectCommand {
            let directItem = SuperCommandItem(
                id: "direct-uri-action",
                category: .actions,
                title: direct.title,
                subtitle: direct.subtitle,
                badgeText: direct.badge,
                environmentTier: nil,
                systemIcon: direct.icon,
                serverIcon: nil,
                searchFields: [query],
                execute: { onDirectCommand(direct.action) }
            )
            results.append(ScoredEntry(item: directItem, score: 100_000, titleHits: []))
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in items {
            if category != .all && item.category != category { continue }
            if trimmed.isEmpty {
                results.append(ScoredEntry(item: item, score: 0, titleHits: []))
            } else if let match = WorkbenchFuzzyScorer.score(query: trimmed, title: item.title, fields: item.searchFields) {
                results.append(ScoredEntry(item: item, score: match.score, titleHits: match.titleHitIndices))
            }
        }
        if !trimmed.isEmpty {
            results.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.item.title.localizedStandardCompare(rhs.item.title) == .orderedAscending
            }
        }
        return results
    }

    private func refreshScoredEntries() {
        cachedResults = computeScoredEntries()
        hasComputedInitial = true
    }

    var body: some View {
        let results = hasComputedInitial ? cachedResults : computeScoredEntries()
        let activeIndex = results.isEmpty ? 0 : min(max(0, selectionIndex), results.count - 1)
        let selectedItem = results.indices.contains(activeIndex) ? results[activeIndex].item : nil

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "command.square.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(PanelPalette.accent)
                Text("全局超级命令面板")
                    .font(.system(size: 15, weight: .semibold))
                Text("⌘K / ⌘⇧K")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.muted))
            }

            SuperPaletteInputBox(
                text: $query,
                placeholder: WorkbenchLocalization.string("搜索连接（支持拼音首字母/模糊匹配）、ssh user@host、mysql://… 或 > env prod / > split / > diag…", locale: locale),
                onMove: { delta in
                    guard !results.isEmpty else { return }
                    let cur = min(max(0, selectionIndex), results.count - 1)
                    selectionIndex = min(max(0, cur + delta), results.count - 1)
                },
                onSubmit: {
                    if let selectedItem {
                        onClose()
                        selectedItem.execute()
                    }
                },
                onCancel: onClose
            )
            .onChange(of: query) { _, _ in
                selectionIndex = 0
                refreshScoredEntries()
            }
            .onChange(of: category) { _, _ in
                refreshScoredEntries()
            }
            .onAppear {
                if !hasComputedInitial { refreshScoredEntries() }
            }

            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(SuperCommandCategory.allCases) { cat in
                        Button {
                            category = cat
                            selectionIndex = 0
                        } label: {
                            Text(cat.title)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9)
                                .frame(height: 23)
                        }
                        .buttonStyle(WorkbenchButton(
                            ink: category == cat ? PanelPalette.accent : PanelPalette.muted,
                            fill: category == cat ? PanelPalette.selected : PanelPalette.listing
                        ))
                    }
                }
            }
            .scrollIndicators(.hidden)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { idx, entry in
                            SuperCommandEntryRow(
                                entry: entry,
                                isSelected: idx == activeIndex,
                                onActivate: {
                                    selectionIndex = idx
                                    onClose()
                                    entry.item.execute()
                                }
                            )
                            .equatable()
                            .id(entry.id)
                        }
                        if results.isEmpty {
                            Text("没有匹配的命令、连接或查询。")
                                .font(.system(size: 12))
                                .foregroundStyle(PanelPalette.muted)
                                .frame(maxWidth: .infinity, minHeight: 90)
                        }
                    }
                    .padding(4)
                }
                .onChange(of: activeIndex) { _, idx in
                    if results.indices.contains(idx) {
                        proxy.scrollTo(results[idx].id)
                    }
                }
            }
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 8) {
                WorkbenchAction("新建连接", primary: true, compact: true) {
                    onClose()
                    onNewConnection()
                }
                WorkbenchAction("新建本地终端", compact: true) {
                    onClose()
                    onNewLocalTerminal()
                }
                Spacer()
                Text("↑↓ 选择 · ↵ 执行 · Esc 关闭")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PanelPalette.muted)
            }
        }
        .padding(14)
        .frame(width: 580, height: 440)
        .background(PanelPalette.popup)
        .foregroundStyle(PanelPalette.ink)
    }
}

private struct SuperCommandEntryRow: View, Equatable {
    let entry: SuperCommandPaletteView.ScoredEntry
    let isSelected: Bool
    let onActivate: @MainActor () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSelected == rhs.isSelected
            && lhs.entry.id == rhs.entry.id
            && lhs.entry.titleHits == rhs.entry.titleHits
            && lhs.entry.item.title == rhs.entry.item.title
            && lhs.entry.item.subtitle == rhs.entry.item.subtitle
            && lhs.entry.item.badgeText == rhs.entry.item.badgeText
            && lhs.entry.item.environmentTier == rhs.entry.item.environmentTier
    }

    var body: some View {
        let item = entry.item
        Button(action: onActivate) {
            HStack(spacing: 9) {
                if let preset = item.serverIcon {
                    ServerIconBadge(preset: preset)
                } else if let sys = item.systemIcon {
                    Image(systemName: sys)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(PanelPalette.accent)
                        .frame(width: 22, height: 22)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(WorkbenchFuzzyScorer.highlightedText(
                            item.title,
                            hitIndices: entry.titleHits,
                            baseColor: PanelPalette.ink,
                            hitColor: PanelPalette.copper
                        ))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        if let tier = item.environmentTier {
                            EnvironmentBadge(tier: tier, compact: true)
                        }
                    }
                    if !item.subtitle.isEmpty {
                        Text(verbatim: item.subtitle)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PanelPalette.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let badge = item.badgeText, !badge.isEmpty {
                    Text(verbatim: badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(PanelPalette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(
            ink: PanelPalette.ink,
            fill: isSelected ? PanelPalette.selected : .clear
        ))
        .overlay(alignment: .leading) {
            if isSelected {
                Capsule().fill(PanelPalette.copper).frame(width: 2.5).padding(.vertical, 4)
            }
        }
    }
}

private struct SuperPaletteInputBox: View {
    @Binding var text: String
    let placeholder: String
    let onMove: @MainActor (Int) -> Void
    let onSubmit: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    @State private var focused = true

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(PanelPalette.muted)
            SuperPaletteNSTextField(
                text: $text,
                placeholder: placeholder,
                focused: $focused,
                onMove: onMove,
                onSubmit: onSubmit,
                onCancel: onCancel
            )
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(PanelPalette.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .modifier(WorkbenchControlChrome(focused: focused))
    }
}

private struct SuperPaletteNSTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var focused: Bool
    let onMove: @MainActor (Int) -> Void
    let onSubmit: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 12.5)
        field.textColor = PanelPalette.Native.ink
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        DispatchQueue.main.async { [weak field] in
            field?.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.placeholderString = placeholder
        if nsView.stringValue != text, (nsView.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            nsView.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SuperPaletteNSTextField
        init(parent: SuperPaletteNSTextField) { self.parent = parent }

        func controlTextDidBeginEditing(_ obj: Notification) { parent.focused = true }
        func controlTextDidEndEditing(_ obj: Notification) { parent.focused = false }
        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.moveDown(_:)) { parent.onMove(1); return true }
            if commandSelector == #selector(NSResponder.moveUp(_:)) { parent.onMove(-1); return true }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

struct TopBarEnvironmentSwitcherView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var store: EnvironmentContextStore = .shared
    var apiLibrary: APILibrary = .shared
    var apiTabs: APITabs? = nil
    let groups: [ConnectionGroup]
    var compact: Bool = false

    var body: some View {
        WorkbenchMenuButton(
            label: WorkbenchLocalization.string("切换环境上下文", locale: locale),
            items: menuItems
        ) {
            HStack(spacing: 4) {
                if let active = store.activeFilter {
                    EnvironmentBadge(tier: active, compact: true)
                } else {
                    Image(systemName: "globe.americas")
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.muted)
                    if !compact {
                        Text("全部环境")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(PanelPalette.muted)
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(PanelPalette.muted)
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(
                store.activeFilter?.color.opacity(0.10) ?? PanelPalette.listing.opacity(0.01),
                in: RoundedRectangle(cornerRadius: 5)
            )
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink))
    }

    private func menuItems() -> [WorkbenchPopupItem] {
        var list: [WorkbenchPopupItem] = [
            WorkbenchPopupItem(
                WorkbenchLocalization.string("显示全部环境连接", locale: locale),
                icon: "globe",
                checked: store.activeFilter == nil
            ) {
                store.activeFilter = nil
            }
        ]
        for tier in EnvironmentTier.allCases {
            list.append(WorkbenchPopupItem(
                tier.title(locale: locale),
                icon: tier == .prod ? "exclamationmark.shield.fill" : "tag",
                checked: store.activeFilter == tier,
                separator: tier == .local
            ) {
                store.activeFilter = tier
                syncLinkedAPIEnvironment(for: tier)
            })
        }
        return list
    }

    private func syncLinkedAPIEnvironment(for tier: EnvironmentTier) {
        // If a connection group tagged with `tier` has a linked APIEnvironment, or an APIEnvironment matches by tier/name, activate it!
        for group in groups where store.directTier(forGroup: group.id) == tier {
            if let envID = store.linkedAPIEnvironment(forGroup: group.id),
               apiLibrary.environments.contains(where: { $0.id == envID }) {
                activateAPIEnvironment(envID)
                return
            }
        }
        if let byTier = apiLibrary.environments.first(where: { $0.environmentTier == tier }) {
            activateAPIEnvironment(byTier.id)
            return
        }
        if let byName = apiLibrary.environments.first(where: {
            $0.name.localizedCaseInsensitiveContains(tier.rawValue)
        }) {
            activateAPIEnvironment(byName.id)
        }
    }

    private func activateAPIEnvironment(_ envID: UUID) {
        apiTabs?.activeEnvironmentID = envID
        if let apiTabs {
            for session in apiTabs.tabs.values {
                session.environmentID = envID
            }
        }
    }
}
