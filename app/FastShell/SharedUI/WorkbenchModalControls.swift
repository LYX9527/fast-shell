import AppKit
import SwiftUI

/// Custom system-themed modal confirmation card replacing native `.alert(...)` and `.confirmationDialog(...)`.
struct WorkbenchConfirmSheet: View {
    let title: String
    let message: String
    var confirmTitle: String
    var cancelTitle: String? = nil
    var showCancel: Bool = true
    var destructive: Bool = false
    var icon: String? = nil
    let onConfirm: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: icon ?? (destructive ? "exclamationmark.triangle.fill" : "questionmark.circle.fill"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(destructive ? PanelPalette.error : PanelPalette.accent)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(PanelPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if !message.isEmpty {
                            Text(verbatim: message)
                                .font(.system(size: 11.5))
                                .foregroundStyle(PanelPalette.muted)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                WorkbenchFormActions {
                    if showCancel {
                        WorkbenchAction(verbatim: cancelTitle ?? WorkbenchLocalization.string("取消", locale: locale), shortcut: .cancelAction) {
                            onCancel()
                        }
                    }
                    WorkbenchAction(
                        verbatim: confirmTitle,
                        primary: !destructive,
                        destructive: destructive,
                        shortcut: destructive ? nil : .defaultAction
                    ) {
                        onConfirm()
                    }
                }
            }
            .padding(16)
            .frame(minWidth: 320, idealWidth: 400, maxWidth: 440)
            .background(PanelPalette.popup, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(destructive ? PanelPalette.error.opacity(0.55) : PanelPalette.edge, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.34), radius: 18, y: 8)
            .padding(20)
        }
        .zIndex(999)
    }
}

/// Custom disclosure container replacing native `DisclosureGroup`.
struct WorkbenchExpandableSection<LabelContent: View, BodyContent: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder var label: () -> LabelContent
    @ViewBuilder var content: () -> BodyContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(WorkbenchMotion.inlineChange(reduceMotion: reduceMotion)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PanelPalette.muted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                    label()
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
                .background(hovering ? PanelPalette.hover : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityValue(isExpanded ? Text("已展开") : Text("已折叠"))

            if isExpanded {
                content()
                    .padding(.leading, 8)
            }
        }
    }
}

/// Custom date selector (`YYYY-MM-DD` field + `-1d / Today / +1d`) replacing native `DatePicker`.
struct WorkbenchDateStepper: View {
    @Environment(\.locale) private var locale
    @Binding var date: Date
    @State private var draftText: String = ""

    private static func format(_ date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    private static func parse(_ raw: String) -> Date? {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1970...2100).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        return Calendar.current.date(from: comps).map { Calendar.current.startOfDay(for: $0) }
    }

    var body: some View {
        HStack(spacing: 4) {
            WorkbenchAction(verbatim: "−1d", compact: true) {
                if let shifted = Calendar.current.date(byAdding: .day, value: -1, to: date) {
                    date = Calendar.current.startOfDay(for: shifted)
                }
            }
            WorkbenchField(
                label: WorkbenchLocalization.string("日期 (YYYY-MM-DD)", locale: locale),
                text: $draftText,
                placeholder: "YYYY-MM-DD",
                onSubmit: commitDraft
            )
            .frame(width: 108)
            .onChange(of: draftText) { _, next in
                if let parsed = Self.parse(next) { date = parsed }
            }
            WorkbenchAction("今天", compact: true) {
                date = Calendar.current.startOfDay(for: .now)
            }
            WorkbenchAction(verbatim: "+1d", compact: true) {
                if let shifted = Calendar.current.date(byAdding: .day, value: 1, to: date) {
                    date = Calendar.current.startOfDay(for: shifted)
                }
            }
        }
        .onAppear { draftText = Self.format(date) }
        .onChange(of: date) { _, newValue in
            let formatted = Self.format(newValue)
            if draftText != formatted { draftText = formatted }
        }
    }

    private func commitDraft() {
        if let parsed = Self.parse(draftText) {
            date = parsed
        } else {
            draftText = Self.format(date)
        }
    }
}

extension View {
    func workbenchConfirm(
        title: String,
        isPresented: Binding<Bool>,
        message: String,
        confirmTitle: String,
        cancelTitle: String? = WorkbenchLocalization.string("取消"),
        destructive: Bool = false,
        onConfirm: @escaping @MainActor () -> Void
    ) -> some View {
        overlay {
            if isPresented.wrappedValue {
                WorkbenchConfirmSheet(
                    title: title,
                    message: message,
                    confirmTitle: confirmTitle,
                    cancelTitle: cancelTitle,
                    destructive: destructive,
                    onConfirm: {
                        isPresented.wrappedValue = false
                        onConfirm()
                    },
                    onCancel: {
                        isPresented.wrappedValue = false
                    }
                )
            }
        }
    }

    func workbenchConfirm<Item>(
        item: Binding<Item?>,
        title: (Item) -> String,
        message: (Item) -> String,
        confirmTitle: (Item) -> String,
        cancelTitle: String? = WorkbenchLocalization.string("取消"),
        destructive: Bool = false,
        onConfirm: @escaping @MainActor (Item) -> Void
    ) -> some View {
        overlay {
            if let current = item.wrappedValue {
                WorkbenchConfirmSheet(
                    title: title(current),
                    message: message(current),
                    confirmTitle: confirmTitle(current),
                    cancelTitle: cancelTitle,
                    destructive: destructive,
                    onConfirm: {
                        item.wrappedValue = nil
                        onConfirm(current)
                    },
                    onCancel: {
                        item.wrappedValue = nil
                    }
                )
            }
        }
    }

    func workbenchNotice(
        title: String,
        message: Binding<String?>,
        dismissTitle: String = WorkbenchLocalization.string("好")
    ) -> some View {
        overlay {
            if let current = message.wrappedValue {
                WorkbenchConfirmSheet(
                    title: title,
                    message: current,
                    confirmTitle: dismissTitle,
                    cancelTitle: nil,
                    showCancel: false,
                    destructive: false,
                    icon: "exclamationmark.circle.fill",
                    onConfirm: { message.wrappedValue = nil },
                    onCancel: { message.wrappedValue = nil }
                )
            }
        }
    }
}
