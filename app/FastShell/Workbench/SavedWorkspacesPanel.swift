import SwiftUI

@MainActor
struct SavedWorkspacesPanel: View {
    let store: ProfileStore
    let capture: () -> [SavedWorkspace.Window]
    let restore: (SavedWorkspace) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SavedWorkspace] = []
    @State private var name = ""
    @State private var selected: UUID?
    @State private var deleting: SavedWorkspace?
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("工作区").font(.title3.weight(.semibold))
            note(WorkbenchLocalization.string("保存窗口、分屏布局比例、全模块标签顺序及最近打开的 SFTP 目录。不保存终端输出、凭据或运行中的任务。"))
            HStack(spacing: 8) {
                WorkbenchField(label: WorkbenchLocalization.string("工作区名称"), text: $name, placeholder: WorkbenchLocalization.string("例如：生产环境"))
                WorkbenchAction("保存当前布局") { save() }.disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    if items.isEmpty { note(WorkbenchLocalization.string("还没有保存的工作区。")).frame(maxWidth: .infinity, alignment: .leading).padding(6) }
                    ForEach(items) { row($0) }
                }.padding(6)
            }.frame(height: 185).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            note(WorkbenchLocalization.string("在新窗口打开布局；每个连接都要你手动确认，不会自动登录。"))
            if let message { note(message).foregroundStyle(PanelPalette.warning) }
            WorkbenchFormActions {
                if let item = items.first(where: { $0.id == selected }) {
                    WorkbenchAction("删除…") { deleting = item }.disabled(busy)
                }
                WorkbenchAction("关闭", shortcut: .cancelAction) { dismiss() }.disabled(busy)
                WorkbenchAction("打开布局", primary: true) {
                    guard let item = items.first(where: { $0.id == selected }) else { return }
                    if restore(item) { dismiss() }
                    else { message = WorkbenchLocalization.string("暂时无法打开更多窗口。") }
                }.disabled(busy || selected == nil)
            }
        }.padding(17).frame(width: 490)
            .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
            .interactiveDismissDisabled(busy)
            .task { await reload() }
            .workbenchConfirm(
                item: $deleting,
                title: { _ in WorkbenchLocalization.string("删除工作区？") },
                message: { item in WorkbenchLocalization.string("仅移除「\(item.name)」的保存布局，不关闭任何终端。") },
                confirmTitle: { _ in WorkbenchLocalization.string("删除") },
                cancelTitle: WorkbenchLocalization.string("取消"),
                destructive: true
            ) { item in
                delete(item)
            }
    }

    private func row(_ item: SavedWorkspace) -> some View {
        let tabCount = item.windows.reduce(0) { $0 + $1.entries.count }
        let isSelected = selected == item.id
        let hasGrid = item.windows.contains { $0.grid != nil }
        let hasVertical = item.windows.contains { $0.vertical == true }
        let icon = hasGrid ? "rectangle.split.2x2" : (hasVertical ? "rectangle.split.1x2" : "rectangle.split.2x1")
        return Button { selected = item.id } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(PanelPalette.accent)
                Text(verbatim: item.name).lineLimit(1)
                Spacer(minLength: 8)
                note(WorkbenchLocalization.string("\(item.windows.count) 窗口 · \(tabCount) 标签"))
            }.padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .background(isSelected ? PanelPalette.selected : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
    }

    private func reload() async {
        do {
            items = try await store.savedWorkspaces()
            if !items.contains(where: { $0.id == selected }) { selected = items.first?.id }
        } catch { message = WorkbenchLocalization.string("无法读取已保存的工作区。") }
    }

    private func save() {
        let windows = capture(), title = name
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await store.saveWorkspace(named: title, windows: windows)
                name = ""
                await reload()
            } catch { message = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("未能保存工作区。") }
        }
    }

    private func delete(_ item: SavedWorkspace) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await store.deleteWorkspace(item.id)
                ConnectionMetadataStore.shared.recordTombstone(kind: "workspace", id: item.id.uuidString)
                await reload()
            }
            catch { message = WorkbenchLocalization.string("未能删除工作区。") }
        }
    }
}
