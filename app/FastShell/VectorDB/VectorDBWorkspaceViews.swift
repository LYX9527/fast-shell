import SwiftUI

// MARK: - Main VectorDB Workspace

struct VectorDBWorkspace: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var catalog: VectorDBWorkbenchModel
    @ObservedObject var session: VectorDBSessionModel

    @State private var secret = ""
    @State private var hasStoredSecret = false
    @State private var creatingCollection = false

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                header(profile)
                DatabaseRule()
                if session.connected { documents }
                else { disconnected(profile) }
                if let failure = session.failure {
                    statusLine(failure, icon: "exclamationmark.circle", color: PanelPalette.error)
                } else if let notice = session.notice {
                    statusLine(notice, icon: "checkmark.circle", color: PanelPalette.good)
                }
                if session.operation != nil { WorkbenchActivityLine() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.surface).foregroundStyle(PanelPalette.ink)
        .sheet(isPresented: $creatingCollection) {
            if let profile = session.profile, let db = session.activeDatabase ?? session.databases.first {
                VectorCreateCollectionSheet(engine: profile.engine, database: db) { req in
                    try await session.createCollection(req)
                }
            }
        }
        .task(id: session.profile) {
            secret = ""
            hasStoredSecret = false
            if let profile = session.profile {
                let stored = (try? await catalog.hasSecret(for: profile)) == true
                if !Task.isCancelled { hasStoredSecret = stored }
            }
        }
    }

    private func header(_ profile: VectorDBProfile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: profile.engine.symbol).font(.system(size: 14)).foregroundStyle(PanelPalette.accent)
            Text(verbatim: profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if profile.engine.supportsDatabases, let database = session.databaseTitle, database != profile.name {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                Text(verbatim: database).font(.system(size: 12)).lineLimit(1)
            }
            Spacer(minLength: 4)
            if session.connected, session.activeDatabase != nil {
                WorkbenchAction("新建 Collection", compact: true) { creatingCollection = true }
                    .disabled(session.operation != nil)
            }
            if session.operation != nil {
                WorkbenchAction("取消并断开", compact: true, action: session.cancel)
            } else if session.connected {
                WorkbenchAction("断开", compact: true, action: session.disconnect)
            }
        }.padding(.horizontal, 10).frame(height: 39).help(profile.address)
    }

    private func disconnected(_ profile: VectorDBProfile) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if let operation = session.operation {
                Label { Text(operation) } icon: { Image(systemName: "ellipsis.circle") }
            } else {
                Label(session.failure == nil ? "未连接" : "连接未就绪", systemImage: "bolt.slash")
                Text(verbatim: "\(profile.engine.title) · \(profile.address)")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                WorkbenchField(label: WorkbenchLocalization.string(profile.engine.secretLabel, locale: locale), text: $secret,
                               placeholder: hasStoredSecret ? WorkbenchLocalization.string("已保存，留空继续使用", locale: locale) : WorkbenchLocalization.string(profile.engine.secretPlaceholder, locale: locale),
                               secure: true)
                WorkbenchAction("打开连接", primary: true, shortcut: .defaultAction) {
                    session.open(enteredSecret: secret)
                    secret = ""
                }
            }
        }
        .font(.system(size: 13)).frame(maxWidth: 370, alignment: .leading).padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var documents: some View {
        VStack(spacing: 0) {
            documentBar
            DatabaseRule()
            if let document = session.activeDocument {
                switch document.content {
                case let .collection(col):
                    VectorCollectionBrowserView(session: session, document: document, collection: col).id(document.id)
                case let .search(search):
                    VectorSearchPaneView(session: session, document: document, search: search).id(document.id)
                }
            } else {
                emptyWorkbench
            }
        }
    }

    private var documentBar: some View {
        HStack(spacing: 8) {
            Button { session.createSearch() } label: {
                Label("新建向量检索", systemImage: "sparkle.magnifyingglass").font(.system(size: 11, weight: .medium))
                    .fixedSize().padding(.horizontal, 8).frame(height: 25)
            }
            .buttonStyle(WorkbenchButton(ink: PanelPalette.accent, fill: PanelPalette.selected))
            .disabled(!session.canCreateSearch)
            .help(session.activeDatabase == nil ? "先在左侧选择数据库" : "在当前数据库新建 ANN 向量检索")
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(session.documents) { document in
                            documentTab(document).id(document.id)
                        }
                    }.frame(minHeight: 32)
                }.scrollIndicators(.hidden)
                    .onChange(of: session.activeDocumentID) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }.padding(.horizontal, 9).frame(height: 35)
    }

    private func documentTab(_ document: VectorDBDocument) -> some View {
        let selected = session.activeDocumentID == document.id
        return HStack(spacing: 1) {
            Button { session.activateDocument(document.id) } label: {
                Label(document.displayTitle(locale: locale), systemImage: document.icon).font(.system(size: 11, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                    .padding(.leading, 8).padding(.trailing, 4).frame(height: 28)
            }.buttonStyle(WorkbenchButton(ink: selected ? PanelPalette.ink : PanelPalette.muted))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(document.database) · \(document.displayTitle(locale: locale))")
            DatabaseIconButton("xmark", "关闭 \(document.displayTitle(locale: locale))") { session.closeDocument(document.id) }
        }
        .background(selected ? PanelPalette.listing : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .bottom) {
            if selected { Rectangle().fill(PanelPalette.accent).frame(height: 1).allowsHitTesting(false) }
        }
        .disabled(session.operation != nil)
    }

    private var emptyWorkbench: some View {
        VStack(spacing: 9) {
            Image(systemName: "cube.transparent").font(.system(size: 26, weight: .light)).foregroundStyle(PanelPalette.accent)
            Text(session.activeDatabase ?? WorkbenchLocalization.string("向量库工作区", locale: locale))
                .font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Text(session.databases.isEmpty
                 ? "此连接没有可打开的数据库。"
                 : "双击左侧 Collection 浏览数据，或点击上方「新建向量检索」进行相似度查询。")
                .font(.system(size: 12)).foregroundStyle(PanelPalette.muted).multilineTextAlignment(.center)
            if session.canCreateSearch {
                HStack(spacing: 8) {
                    WorkbenchAction("新建向量检索", primary: true) { session.createSearch() }
                    WorkbenchAction("新建 Collection") { creatingCollection = true }
                }.padding(.top, 4)
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelPalette.listing)
    }

    private func statusLine(_ message: String, icon: String, color: Color) -> some View {
        VStack(spacing: 0) {
            DatabaseRule()
            Label(message, systemImage: icon).font(.system(size: 11)).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
        }
    }
}
