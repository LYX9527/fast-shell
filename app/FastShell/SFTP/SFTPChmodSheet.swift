import SwiftUI
import WorkbenchUI

enum SFTPPermissions {
    static func isValidOctal(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard (3...4).contains(trimmed.count),
              trimmed.utf8.allSatisfy({ (48...55).contains($0) }) else { return false }
        return true
    }

    static func normalizedOctal(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard isValidOctal(trimmed) else { return nil }
        return trimmed.count == 3 ? "0" + trimmed : trimmed
    }

    static func symbolic(fromOctal octal: String) -> String? {
        guard let norm = normalizedOctal(octal),
              let bits = UInt16(norm, radix: 8) else { return nil }
        let special = (bits >> 9) & 0o7
        let owner = (bits >> 6) & 0o7
        let group = (bits >> 3) & 0o7
        let other = bits & 0o7

        func triad(_ val: UInt16, execSpecial: Character?, upperSpecial: Character?) -> String {
            let r: Character = (val & 0o4) != 0 ? "r" : "-"
            let w: Character = (val & 0o2) != 0 ? "w" : "-"
            let hasX = (val & 0o1) != 0
            let x: Character = if let execSpecial, let upperSpecial {
                hasX ? execSpecial : upperSpecial
            } else {
                hasX ? "x" : "-"
            }
            return String([r, w, x])
        }

        let uStr = triad(owner, execSpecial: (special & 0o4) != 0 ? "s" : nil, upperSpecial: (special & 0o4) != 0 ? "S" : nil)
        let gStr = triad(group, execSpecial: (special & 0o2) != 0 ? "s" : nil, upperSpecial: (special & 0o2) != 0 ? "S" : nil)
        let oStr = triad(other, execSpecial: (special & 0o1) != 0 ? "t" : nil, upperSpecial: (special & 0o1) != 0 ? "T" : nil)
        return "\(uStr)\(gStr)\(oStr)"
    }

    static func display(fromOctal octal: String) -> String? {
        guard let norm = normalizedOctal(octal), let sym = symbolic(fromOctal: norm) else { return nil }
        return "\(sym) (\(norm))"
    }
}

@MainActor
struct SFTPChmodSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let entry: RemoteEntry
    let fullPath: String
    let apply: (String) -> Void

    @State private var ownerR = true
    @State private var ownerW = true
    @State private var ownerX = false
    @State private var groupR = true
    @State private var groupW = false
    @State private var groupX = false
    @State private var otherR = true
    @State private var otherW = false
    @State private var otherX = false
    @State private var specialBits: UInt16 = 0
    @State private var octalText: String = "0644"
    @State private var syncingFromGrid = false

    init(entry: RemoteEntry, fullPath: String, apply: @escaping (String) -> Void) {
        self.entry = entry
        self.fullPath = fullPath
        self.apply = apply
        let initial = SFTPPermissions.normalizedOctal(entry.modeOctal ?? (entry.kind == .folder ? "0755" : "0644"))
            ?? (entry.kind == .folder ? "0755" : "0644")
        let bits = UInt16(initial, radix: 8) ?? (entry.kind == .folder ? 0o0755 : 0o0644)
        _specialBits = State(initialValue: (bits >> 9) & 0o7)
        _ownerR = State(initialValue: (bits & 0o400) != 0)
        _ownerW = State(initialValue: (bits & 0o200) != 0)
        _ownerX = State(initialValue: (bits & 0o100) != 0)
        _groupR = State(initialValue: (bits & 0o040) != 0)
        _groupW = State(initialValue: (bits & 0o020) != 0)
        _groupX = State(initialValue: (bits & 0o010) != 0)
        _otherR = State(initialValue: (bits & 0o004) != 0)
        _otherW = State(initialValue: (bits & 0o002) != 0)
        _otherX = State(initialValue: (bits & 0o001) != 0)
        _octalText = State(initialValue: initial)
    }

    private var normalizedOctal: String? {
        SFTPPermissions.normalizedOctal(octalText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "lock.shield").foregroundStyle(PanelPalette.accent)
                Text("修改远端权限 (chmod)").font(.system(size: 15, weight: .semibold))
            }
            Text(verbatim: fullPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .lineLimit(2).truncationMode(.middle)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("角色").foregroundStyle(PanelPalette.muted)
                    Text("读取 (r)").foregroundStyle(PanelPalette.muted)
                    Text("写入 (w)").foregroundStyle(PanelPalette.muted)
                    Text("执行 (x)").foregroundStyle(PanelPalette.muted)
                }.font(.system(size: 11, weight: .semibold))
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    Text("属主 (Owner)").fontWeight(.medium)
                    WorkbenchCheckbox(isOn: $ownerR)
                    WorkbenchCheckbox(isOn: $ownerW)
                    WorkbenchCheckbox(isOn: $ownerX)
                }
                GridRow {
                    Text("属组 (Group)").fontWeight(.medium)
                    WorkbenchCheckbox(isOn: $groupR)
                    WorkbenchCheckbox(isOn: $groupW)
                    WorkbenchCheckbox(isOn: $groupX)
                }
                GridRow {
                    Text("其他 (Others)").fontWeight(.medium)
                    WorkbenchCheckbox(isOn: $otherR)
                    WorkbenchCheckbox(isOn: $otherW)
                    WorkbenchCheckbox(isOn: $otherX)
                }
            }
            .font(.system(size: 12))
            .padding(10)
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.track) }

            HStack(spacing: 8) {
                Text("八进制权限").font(.system(size: 12, weight: .medium))
                WorkbenchField(label: WorkbenchLocalization.string("八进制权限", locale: locale),
                               text: $octalText, placeholder: "0755")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 84)
                if let norm = normalizedOctal, let sym = SFTPPermissions.symbolic(fromOctal: norm) {
                    Text(verbatim: sym)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PanelPalette.accent)
                } else {
                    Text("请输入 3–4 位八进制（0–7）")
                        .font(.system(size: 11)).foregroundStyle(PanelPalette.error)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Text("常用预设：").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                ForEach(["0755", "0644", "0700", "0600"], id: \.self) { preset in
                    WorkbenchAction(verbatim: preset, compact: true) {
                        octalText = preset
                        syncGridFromOctal(preset)
                    }
                }
            }

            WorkbenchFormActions {
                WorkbenchAction("取消", shortcut: .cancelAction) { dismiss() }
                WorkbenchAction("应用权限", primary: true, shortcut: .defaultAction) {
                    guard let norm = normalizedOctal else { return }
                    apply(norm)
                    dismiss()
                }.disabled(normalizedOctal == nil)
            }
        }
        .padding(16)
        .frame(width: 390)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onChange(of: [ownerR, ownerW, ownerX, groupR, groupW, groupX, otherR, otherW, otherX]) { _, _ in
            guard !syncingFromGrid else { return }
            let u: UInt16 = (ownerR ? 4 : 0) | (ownerW ? 2 : 0) | (ownerX ? 1 : 0)
            let g: UInt16 = (groupR ? 4 : 0) | (groupW ? 2 : 0) | (groupX ? 1 : 0)
            let o: UInt16 = (otherR ? 4 : 0) | (otherW ? 2 : 0) | (otherX ? 1 : 0)
            let combined = (specialBits << 9) | (u << 6) | (g << 3) | o
            octalText = String(format: "%04o", combined)
        }
        .onChange(of: octalText) { _, next in
            syncGridFromOctal(next)
        }
    }

    private func syncGridFromOctal(_ text: String) {
        guard let norm = SFTPPermissions.normalizedOctal(text),
              let bits = UInt16(norm, radix: 8) else { return }
        syncingFromGrid = true
        defer { syncingFromGrid = false }
        specialBits = (bits >> 9) & 0o7
        ownerR = (bits & 0o400) != 0
        ownerW = (bits & 0o200) != 0
        ownerX = (bits & 0o100) != 0
        groupR = (bits & 0o040) != 0
        groupW = (bits & 0o020) != 0
        groupX = (bits & 0o010) != 0
        otherR = (bits & 0o004) != 0
        otherW = (bits & 0o002) != 0
        otherX = (bits & 0o001) != 0
    }
}
