import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TerminalSettingsView: View {
    @ObservedObject private var store: TerminalSettingsStore
    @ObservedObject private var appearancePreference = WorkbenchAppearanceStore.shared
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedSection: Section?
    @ObservedObject private var navigation: Navigation
    private let updater: AppUpdateCoordinator
    private var section: Section { navigation.section }
    @State private var draft: TerminalSettings
    @State private var scrollbackText: String
    @State private var importing = false
    @State private var confirmReload = false
    @State private var actionError: String?
    @State private var installedShells: [String] = []
    @State private var installedFonts: [String] = []
    @State private var recording: WorkbenchBinding?
    @State private var shortcutIssue: LocalizedStringResource?

    @MainActor final class Navigation: ObservableObject {
        @Published var section: Section = .general
    }

    enum Section: String, CaseIterable {
        case general, terminal, shortcuts, ai, mcpGateway, cloudSync, diagnostics, configuration, updates

        var title: LocalizedStringResource {
            switch self {
            case .general: "常规"
            case .terminal: "终端外观"
            case .shortcuts: "快捷键"
            case .ai: "AI"
            case .mcpGateway: "MCP & CLI 零信任网关"
            case .cloudSync: "云同步 (E2EE Sync)"
            case .diagnostics: "诊断"
            case .configuration: "配置文件"
            case .updates: "软件更新"
            }
        }

        var navigationTitle: LocalizedStringResource {
            switch self {
            case .configuration: "配置"
            case .mcpGateway: "MCP & CLI"
            case .cloudSync: "云同步"
            default: title
            }
        }

        var icon: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .terminal: "terminal"
            case .shortcuts: "keyboard"
            case .ai: "sparkles"
            case .mcpGateway: "shield.lefthalf.filled.badge.checkmark"
            case .cloudSync: "lock.icloud"
            case .diagnostics: "doc.text.magnifyingglass"
            case .configuration: "doc.text"
            case .updates: "arrow.clockwise.circle"
            }
        }
    }

    init(store: TerminalSettingsStore, navigation: Navigation, updater: AppUpdateCoordinator = .shared) {
        self.store = store
        self.navigation = navigation
        self.updater = updater
        _draft = State(initialValue: store.current)
        _scrollbackText = State(initialValue: String(store.current.scrollback))
    }

    private var editedSettings: TerminalSettings? {
        guard let lines = Int(scrollbackText), TerminalSettings.scrollbackLimits.contains(lines) else { return nil }
        var settings = draft
        settings.scrollback = lines
        return settings
    }

    private var hasEdits: Bool { editedSettings != store.current }

    private var validationIssue: String? {
        guard let editedSettings else { return label("请输入 0 到 20,000 之间的整数。") }
        do { try editedSettings.validate(); return nil }
        catch let error as TerminalSettingsError { return error.message(locale: locale) }
        catch { return error.localizedDescription }
    }

    private static let sidebarWidth: CGFloat = 170
    private static let contentInset: CGFloat = 20

    @MainActor
    private enum CachedSystemChoices {
        static var shells: [String]?
        static var fonts: [String]?

        static func loadShells() -> [String] {
            if let shells { return shells }
            let resolved = LocalShellChoices.installed()
            shells = resolved
            return resolved
        }

        static func loadFonts() -> [String] {
            if let fonts { return fonts }
            let resolved = (NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? [])
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            fonts = resolved
            return resolved
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let contentWidth = geometry.size.width - Self.sidebarWidth - 1 - 2 * Self.contentInset
            HStack(spacing: 0) {
                sidebar
                Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    header
                    PanelRule()
                    ScrollView {
                        sectionBody(wide: contentWidth >= 550)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Self.contentInset).padding(.vertical, 16)
                    }
                    .id(section)
                    if section != .updates && section != .ai && section != .mcpGateway && section != .cloudSync && section != .diagnostics { footer }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(PanelPalette.ink).tint(PanelPalette.accent)
        .background(PanelPalette.surface)
        .frame(minWidth: 630, idealWidth: 790, minHeight: 405, idealHeight: 485)
        .onAppear {
            installedShells = CachedSystemChoices.loadShells()
            installedFonts = CachedSystemChoices.loadFonts()
        }
        .onChange(of: section) { stopRecording() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "itermcolors") ?? .propertyList]) {
            importPreset($0)
        }
        .workbenchConfirm(
            title: WorkbenchLocalization.string("放弃未存储的设置？"),
            isPresented: $confirmReload,
            message: WorkbenchLocalization.string("放弃当前未保存的修改并重新载入磁盘上的设置。"),
            confirmTitle: WorkbenchLocalization.string("放弃并重新载入"),
            cancelTitle: WorkbenchLocalization.string("取消"),
            destructive: true,
            onConfirm: reload
        )
        .workbenchNotice(
            title: WorkbenchLocalization.string("无法完成终端设置操作"),
            message: $actionError,
            dismissTitle: WorkbenchLocalization.string("好")
        )
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Section.allCases, id: \.self) { item in
                let selected = section == item
                Button { navigation.section = item } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon).font(.system(size: 11)).frame(width: 16)
                            .foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                        Text(item.navigationTitle).fontWeight(selected ? .semibold : .medium).lineLimit(2).layoutPriority(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9).frame(height: 29)
                    .overlay(alignment: .leading) {
                        if selected {
                            Rectangle().fill(PanelPalette.accent).frame(width: 2).padding(.vertical, 5)
                                .accessibilityHidden(true)
                        }
                    }
                    .overlay {
                        if focusedSection == item {
                            RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.accent).allowsHitTesting(false)
                        }
                    }
                }
                .buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted,
                                            fill: selected ? PanelPalette.selected : .clear))
                .focused($focusedSection, equals: item).focusEffectDisabled()
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings-section-\(item.rawValue)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.top, 15)
        .frame(width: Self.sidebarWidth)
        .background(PanelPalette.listing)
    }

    private var header: some View {
        Text(section.title).font(.system(size: 16, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: 43, alignment: .leading)
            .padding(.horizontal, 20)
    }

    @ViewBuilder private func sectionBody(wide: Bool) -> some View {
        switch section {
        case .general: general
        case .terminal: terminal(wide: wide)
        case .shortcuts: shortcuts
        case .ai:
            VStack(alignment: .leading, spacing: 14) {
                AIServiceSettingsView()
                PanelRule()
                TerminalAssistantHistoryManagement()
            }
        case .mcpGateway: MCPGatewaySettingsView()
        case .cloudSync: CloudSyncSettingsView()
        case .diagnostics: DiagnosticsSettingsView()
        case .configuration: configuration
        case .updates: SoftwareUpdateView(updater: updater)
        }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("界面外观", hint: "立即应用到 FastShell 窗口和未自定义配色的终端。") {
                WorkbenchDropdown(label("界面外观"), selection: $appearancePreference.selection,
                                  choices: WorkbenchAppearance.allCases.map { ($0, label($0.title)) })
            }
            PanelRule()
            row("界面语言", hint: "已翻译的界面随设置更新。macOS 标准菜单可能需要重新启动 FastShell。") {
                WorkbenchDropdown(label("界面语言"), selection: $draft.language, choices: languageChoices)
            }
            PanelRule()
            row("默认 Shell", hint: "只影响新建的本地终端。可选项来自 /etc/shells，不会更改系统登录 Shell 或远端 Shell。") {
                WorkbenchDropdown(label("默认 Shell"), selection: $draft.shellPath, choices: shellChoices)
            }
            if let path = draft.shellPath, !installedShells.contains(path) {
                note("所选 Shell 在此 Mac 上不可用。请改用系统默认或选择其他 Shell。", symbol: "exclamationmark.triangle")
            }
            PanelRule()
            Text("终端交互与肌肉记忆").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            row("选中即自动复制 (Copy on Select)", hint: "鼠标拖拽选中文本后自动写入系统剪贴板。", controlWidth: 64) {
                HStack { Spacer(); WorkbenchSwitch("", isOn: $draft.copyOnSelect) }
            }
            row("右键直接粘贴 / 复制", hint: "开启后：有选区时右键复制，无选区时右键直接粘贴（按住 Shift 右键仍可打开上下文菜单）。", controlWidth: 64) {
                HStack { Spacer(); WorkbenchSwitch("", isOn: $draft.rightClickPaste) }
            }
            row("允许安全 OSC 52 剪贴板写入", hint: "允许远端 tmux / Neovim 通过 OSC 52 向本机剪贴板单向写入文本（始终禁止远端读取剪贴板）。", controlWidth: 64) {
                HStack { Spacer(); WorkbenchSwitch("", isOn: $draft.allowOsc52Clipboard) }
            }
            row("日志关键字与 IP 自动高亮", hint: "对未带 ANSI 颜色的纯文本输出高亮 ERROR / WARN 与 IPv4 地址（全屏 TUI 自动跳过）。", controlWidth: 64) {
                HStack { Spacer(); WorkbenchSwitch("", isOn: $draft.keywordHighlighting) }
            }
            row("SSH 意外断线自动原位重连", hint: "网络闪断时在当前终端标签内自动重连，保留上方历史输出。", controlWidth: 64) {
                HStack { Spacer(); WorkbenchSwitch("", isOn: $draft.autoReconnectSSH) }
            }
        }
    }

    private var languageChoices: [(WorkbenchLanguage, String)] {
        WorkbenchLanguage.allCases.map { language in
            let name: String
            switch language {
            case .system: name = label("跟随系统")
            case .simplifiedChinese: name = label("简体中文")
            case .english: name = label("English")
            default:
                name = language.locale.localizedString(forIdentifier: language.rawValue) ?? language.rawValue
            }
            return (language, name)
        }
    }

    private var shellChoices: [(String?, String)] {
        var choices: [(String?, String)] = [(nil, label("使用系统登录 Shell"))]
        choices += installedShells.map { (Optional($0), $0) }
        if let path = draft.shellPath, !installedShells.contains(path) { choices.append((path, path)) }
        return choices
    }

    @ViewBuilder private func terminal(wide: Bool) -> some View {
        if wide {
            HStack(alignment: .top, spacing: 22) {
                typography.frame(minWidth: 214, maxWidth: .infinity, alignment: .leading)
                appearance.frame(minWidth: 278, maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 17) {
                typography
                PanelRule()
                appearance
            }
        }
    }

    private var typography: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("字体和历史记录").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            WorkbenchDropdown(label("字体"), selection: $draft.fontFamily, choices: fontChoices)
            if draft.usesFontFallback {
                note("此字体不可用或不是等宽字体。已改用系统等宽字体。", symbol: "exclamationmark.triangle")
            }
            row("字号", controlWidth: 102) { fontSizeControl }
            PanelRule()
            row("滚动历史行数", controlWidth: 78) {
                WorkbenchField(label: label("滚动历史行数"), text: $scrollbackText)
            }
            note("滚动历史上限仅对新终端生效。设为 0 将禁用滚动历史。")
            PanelRule()
            Text("光标样式").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            WorkbenchDropdown(
                label("光标样式"),
                selection: $draft.cursorStyle,
                choices: TerminalCursorPreset.allCases.map { ($0, label($0.title)) }
            )
            note("立即应用到所有终端；按住 ⌘ 点击终端中的 HTTP/HTTPS 链接可在浏览器打开。")
        }
    }

    private var fontChoices: [(String, String)] {
        var choices = [(TerminalSettings.systemFont, label("系统等宽字体"))] + installedFonts.map { ($0, $0) }
        if draft.fontFamily != TerminalSettings.systemFont, !installedFonts.contains(draft.fontFamily) {
            choices.append((draft.fontFamily, draft.fontFamily))
        }
        return choices
    }

    private var fontSizeControl: some View {
        HStack(spacing: 3) {
            sizeButton("minus", "减小字号", step: -1)
            Text("\(draft.fontSize) 点").monospacedDigit().lineLimit(1)
                .frame(maxWidth: .infinity)
            sizeButton("plus", "增大字号", step: 1)
        }
        .frame(height: 28)
        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
    }

    private func sizeButton(_ icon: String, _ title: LocalizedStringResource, step: Int) -> some View {
        Button { draft.fontSize += step } label: {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
                .frame(width: 25, height: 26)
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.accent))
        .disabled(!TerminalSettings.fontSizes.contains(draft.fontSize + step))
        .help(label(title)).accessibilityLabel(Text(title))
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("配色").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            preview
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    swatch("背景", .background)
                    swatch("前景", .foreground)
                }
                GridRow {
                    swatch("光标", .cursor)
                    swatch("光标文字", .cursorText)
                }
                GridRow {
                    swatch("选区", .selection)
                    swatch("选中文字", .selectionText)
                }
            }
            note(draft.palette.isCustomized ? "自定义配色不会随界面外观切换。" : "终端配色跟随界面外观。")
            PanelRule()
            HStack(spacing: 8) {
                WorkbenchAction("导入 iTerm2 配色…", compact: true) { importing = true }
                WorkbenchAction("恢复跟随界面外观", compact: true) { draft.palette = .dark }
                    .disabled(!draft.palette.isCustomized)
            }
            note("仅导入颜色。可通过 JSON 修改 16 个 ANSI 颜色。")
        }
    }

    private var previewPalette: TerminalPalette { draft.palette.resolved(isLight: colorScheme == .light) }

    private var preview: some View {
        let palette = previewPalette
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 0) {
                Text(verbatim: "$ printf 'hello\\n'")
                    .foregroundStyle(Color(nsColor: palette[.foreground].nsColor))
                Rectangle().fill(Color(nsColor: palette[.cursor].nsColor)).frame(width: 2, height: CGFloat(draft.fontSize))
                    .padding(.leading, 3)
            }
            .lineLimit(1)
            Text(verbatim: "hello")
                .foregroundStyle(Color(nsColor: palette[.selectionText].nsColor))
                .background(Color(nsColor: palette[.selection].nsColor))
            HStack(spacing: 0) {
                ForEach(TerminalColorRole.ansi, id: \.self) { role in
                    Rectangle().fill(Color(nsColor: palette[role].nsColor)).frame(height: 4)
                }
            }
            .clipShape(.rect(cornerRadius: 2))
        }
        .font(Font(draft.resolvedFont))
        .padding(11).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: palette[.background].nsColor), in: .rect(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
        .accessibilityHidden(true)
    }

    private func swatch(_ title: LocalizedStringResource, _ role: TerminalColorRole) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(PanelPalette.muted)
            Spacer(minLength: 3)
            ColorPicker(selection: colorBinding(role), supportsOpacity: false) { Text(title) }
                .labelsHidden().controlSize(.small)
        }.frame(minHeight: 23)
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(WorkbenchBinding.allCases, id: \.self) { binding in
                row(binding.title, controlWidth: 192) { shortcutControl(binding) }
                if binding != WorkbenchBinding.allCases.last { PanelRule() }
            }
            if let shortcutIssue {
                note(shortcutIssue, symbol: "exclamationmark.circle").padding(.top, 6)
            }
            note("点击快捷键后按下含 ⌘ 的组合键。用右侧菜单恢复默认或停用。")
                .padding(.top, 7)
        }
    }

    private func shortcutControl(_ binding: WorkbenchBinding) -> some View {
        HStack(spacing: 6) {
            WorkbenchShortcutRecorder(title: binding.title, shortcut: draft.shortcut(for: binding),
                                      isRecording: recording == binding) {
                if recording == binding { stopRecording() }
                else { recording = binding; shortcutIssue = nil }
            } cancel: {
                if recording == binding { stopRecording() }
            } record: { event in
                guard recording == binding else { return }
                guard let shortcut = WorkbenchShortcut(recording: event) else {
                    shortcutIssue = "请按下含 ⌘ 的有效组合键。"
                    return
                }
                assignShortcut(shortcut, to: binding)
            }
            .accessibilityIdentifier("settings-shortcut-\(binding.rawValue)")
            WorkbenchMenuButton(label: label("快捷键操作"), items: {
                [WorkbenchPopupItem(label("恢复默认快捷键"), icon: "arrow.counterclockwise") {
                    if let shortcut = WorkbenchShortcut(binding.defaultValue) { assignShortcut(shortcut, to: binding) }
                }, WorkbenchPopupItem(label("停用快捷键"), icon: "minus.circle") {
                    if let shortcut = WorkbenchShortcut("none") { assignShortcut(shortcut, to: binding) }
                }]
            }) {
                Image(systemName: "ellipsis").frame(width: 20, height: 30).foregroundStyle(PanelPalette.muted)
            }.buttonStyle(.plain)
        }
    }

    private func assignShortcut(_ shortcut: WorkbenchShortcut, to binding: WorkbenchBinding) {
        if shortcut.isReserved {
            shortcutIssue = "此组合键已被 macOS 或 FastShell 保留。"
            return
        }
        if shortcut.value != "none", WorkbenchBinding.allCases.contains(where: {
            $0 != binding && draft.shortcut(for: $0) == shortcut
        }) {
            shortcutIssue = "此组合键已分配给另一个操作。"
            return
        }
        draft.keybindings[binding] = shortcut.value == binding.defaultValue ? nil : shortcut.value
        stopRecording()
    }

    private func stopRecording() {
        recording = nil
        shortcutIssue = nil
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(PanelPalette.accent).accessibilityHidden(true)
                Text(verbatim: store.jsonURL.lastPathComponent).monospaced().textSelection(.enabled)
            }
            Text(verbatim: store.jsonURL.deletingLastPathComponent().path)
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                .textSelection(.enabled)
            note("可在这里编辑，也可在文本编辑器中修改 JSON 后重新载入。")
            HStack(spacing: 8) {
                WorkbenchAction("打开 JSON", action: openJSON)
                WorkbenchAction("重新载入 JSON") {
                    if hasEdits { confirmReload = true } else { reload() }
                }
            }
            if let issue = store.loadIssue {
                PanelRule()
                Text(verbatim: issue.message(locale: locale)).foregroundStyle(PanelPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                note("仍在使用上次有效的设置；若无有效设置，则使用默认值。")
            }
            if store.backupWriteFailed {
                note("设置已生效，但无法更新上次有效设置的备份。", symbol: "exclamationmark.triangle")
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            PanelRule()
            HStack(spacing: 8) {
                if let issue = validationIssue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(PanelPalette.warning).lineLimit(2)
                } else if store.loadIssue != nil, section != .configuration {
                    Button { navigation.section = .configuration } label: { Label("检查配置文件", systemImage: "exclamationmark.circle") }
                        .buttonStyle(WorkbenchButton(ink: PanelPalette.warning))
                } else {
                    Text(hasEdits ? "有未保存的更改" : "无未保存的更改").foregroundStyle(PanelPalette.muted)
                }
                Spacer(minLength: 5)
                WorkbenchAction("恢复默认值") { setDraft(.defaults) }.disabled(editedSettings == .defaults)
                WorkbenchAction("存储设置", primary: true, shortcut: .defaultAction, action: save)
                    .disabled(!hasEdits || validationIssue != nil)
                    .accessibilityIdentifier("settings-save")
            }
            .font(.system(size: 11))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(minHeight: 46)
        }
        .background(PanelPalette.listing)
    }

    private func row<Control: View>(_ title: LocalizedStringResource, hint: LocalizedStringResource? = nil,
                                     controlWidth: CGFloat = 215, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: hint == nil ? .center : .top, spacing: 13) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if let hint { note(hint) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control().frame(width: controlWidth)
        }
        .frame(minHeight: 29)
    }

    private func note(_ text: LocalizedStringResource, symbol: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11)).foregroundStyle(symbol == nil ? PanelPalette.muted : PanelPalette.warning)
    }

    private func label(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private func colorBinding(_ role: TerminalColorRole) -> Binding<Color> {
        Binding(get: { Color(nsColor: previewPalette[role].nsColor) }, set: { value in
            var palette = previewPalette
            guard let rgb = TerminalRGB(color: NSColor(value)), palette[role] != rgb else { return }
            // Pin the palette being edited, not the legacy dark defaults behind it.
            palette[role] = rgb
            draft.palette = palette
        })
    }

    private func setDraft(_ settings: TerminalSettings) {
        stopRecording()
        draft = settings
        scrollbackText = String(settings.scrollback)
    }

    private func reload() {
        store.reload()
        setDraft(store.current)
    }

    private func save() {
        guard let editedSettings else { return }
        do {
            try store.save(editedSettings)
            setDraft(store.current)
        } catch { actionError = error.localizedDescription }
    }

    private func openJSON() {
        do {
            guard NSWorkspace.shared.open(try store.openableJSON()) else { throw TerminalSettingsError.cannotOpenJSON }
        } catch { actionError = error.localizedDescription }
    }

    private func importPreset(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try TerminalSettingsFile.read(url, limit: TerminalITermColors.maxBytes) else {
                throw TerminalSettingsError.readFailed
            }
            draft = try TerminalITermColors.importColors(data, into: draft, isLight: colorScheme == .light)
        } catch { actionError = error.localizedDescription }
    }
}
