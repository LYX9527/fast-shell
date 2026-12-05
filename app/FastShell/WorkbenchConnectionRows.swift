import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func databaseRow(_ profile: JDBCProfile) -> some View {
        let live = databaseSession.profile.flatMap { $0.id == profile.id ? $0 : nil }
        let active = live != nil && activePage == .database
        let opened = live != nil && databaseSession.connected
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(databaseTreeCollapsed ? "chevron.right" : "chevron.down", databaseTreeCollapsed ? "展开连接" : "收起连接") {
                    databaseTreeCollapsed.toggle()
                }
            }
            Button { selectDatabase(profile) } label: {
                HStack(spacing: 7) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    if opened { Circle().fill(good).frame(width: 6, height: 6).accessibilityHidden(true) }
                }.padding(.leading, opened ? 0 : 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: ink))
        }
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue(profile.isServer ? localized("\(profile.engine.title) 服务器") : profile.engine.title)
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? localized("查看连接") : localized("打开连接"), icon: "bolt.horizontal") { selectDatabase(profile) }]
            if opened, let live {
                let idle = databaseSession.operation == nil && !databaseSession.hasWriteDraft
                items.append(WorkbenchPopupItem(live.isServer ? localized("刷新数据库") : localized("刷新对象"), icon: "arrow.clockwise", enabled: idle) {
                    guard databaseSession.profile?.id == profile.id, databaseSession.connected,
                          databaseSession.operation == nil, !databaseSession.hasWriteDraft else { return }
                    if live.isServer { databaseSession.reloadDatabases() }
                    else if let name = databaseSession.activeDatabase { databaseSession.reloadObjects(in: name) }
                })
                items.append(WorkbenchPopupItem(localized("重新连接"), icon: "arrow.triangle.2.circlepath", enabled: idle) {
                    requestDatabaseReset(profile, reconnect: true)
                })
                items.append(WorkbenchPopupItem(localized("断开连接"), icon: "stop.circle", enabled: idle) {
                    requestDatabaseReset(profile, reconnect: false)
                })
            }
            items.append(WorkbenchPopupItem(localized("编辑"), icon: "pencil") { databaseEdit = profile })
            if profile.engine != .sqlite {
                items.append(WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                    Task { await copyStoredPassword { try await databases.savedPassword(for: profile) } }
                })
            }
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { databaseRemoval = profile })
            return items
        }
        .help(profile.engine == .sqlite ? localized("数据库文件：\(profile.database)") : connectionEndpointHelp(host: profile.host, port: profile.port))
    }

    func vectorDBRow(_ profile: VectorDBProfile) -> some View {
        let live = vectorDBSession.profile.flatMap { $0.id == profile.id ? $0 : nil }
        let active = live != nil && activePage == .vectorDB
        let opened = live != nil && vectorDBSession.connected
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(vectorDBTreeCollapsed ? "chevron.right" : "chevron.down",
                                   vectorDBTreeCollapsed ? "展开连接" : "收起连接") {
                    vectorDBTreeCollapsed.toggle()
                }
            }
            Button { selectVectorDB(profile) } label: {
                HStack(spacing: 7) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    if opened { Circle().fill(good).frame(width: 6, height: 6).accessibilityHidden(true) }
                }.padding(.leading, opened ? 0 : 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(WorkbenchButton(ink: ink))
        }
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue("\(profile.engine.title) 向量数据库")
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? localized("查看连接") : localized("打开连接"), icon: "bolt.horizontal") { selectVectorDB(profile) }]
            if opened {
                let idle = vectorDBSession.operation == nil
                items.append(WorkbenchPopupItem(localized("刷新列表"), icon: "arrow.clockwise", enabled: idle) {
                    vectorDBSession.reloadDatabases()
                })
                items.append(WorkbenchPopupItem(localized("重新连接"), icon: "arrow.triangle.2.circlepath", enabled: idle) {
                    vectorDBSession.disconnect()
                    vectorDBSession.select(profile, catalog: vectorDBs)
                    vectorDBSession.open()
                })
                items.append(WorkbenchPopupItem(localized("断开连接"), icon: "stop.circle", enabled: idle) {
                    vectorDBSession.disconnect()
                })
            }
            items.append(WorkbenchPopupItem(localized("编辑"), icon: "pencil") { vectorDBEdit = profile })
            items.append(WorkbenchPopupItem(localized("复制已保存凭据"), icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await vectorDBs.savedSecret(for: profile) } }
            })
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { vectorDBRemoval = profile })
            return items
        }
        .help(profile.address)
    }

    func rdpRow(_ profile: RDPProfile) -> some View {
        let current = rdp.profile?.id == profile.id
        let active = current && activePage == .rdp
        return HStack(spacing: 7) {
            ServerIconBadge(preset: profile.icon)
            Text(verbatim: profile.name).lineLimit(1)
            Spacer(minLength: 1)
            if current { Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(accent).accessibilityHidden(true) }
        }
        .padding(.leading, 19).padding(.trailing, 6).frame(height: 28)
        .background(active ? PanelPalette.selected : .clear, in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            if focusedRDPProfileID == profile.id {
                RoundedRectangle(cornerRadius: 4).strokeBorder(accent.opacity(0.72))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { click in
            focusedRDPProfileID = profile.id
            if case .first = click { selectRDP(profile) }
        })
        .focusable()
        .focused($focusedRDPProfileID, equals: profile.id)
        .focusEffectDisabled()
        .onKeyPress(.return) { selectRDP(profile); return .handled }
        .onKeyPress(.space) { selectRDP(profile); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.name)
        .accessibilityValue(current ? "\(profile.address) · \(rdp.phase.caption)" : profile.address)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectRDP(profile) }
        .workbenchContextMenu(profile.name) {
            [WorkbenchPopupItem(localized("打开远程桌面"), icon: ConnectionFilter.rdp.symbol, enabled: model.controlsEnabled) { selectRDP(profile) },
             WorkbenchPopupItem(localized("编辑"), icon: "pencil") { rdpEdit = profile },
             WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                 Task { await copyStoredPassword { try await store.readRDPPassword(for: profile) } }
             },
             WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { rdpRemoval = profile }]
        }
        .help(connectionEndpointHelp(host: profile.host, port: profile.port))
        .disabled(busy)
    }

    func serviceRow(_ profile: ServiceProfile) -> some View {
        let page = WorkbenchContent.service(profile.id)
        let opened = serviceTabs[profile.id] != nil
        let active = activePage == page
        return Button { selectService(profile) } label: {
            HStack(spacing: 7) {
                ServerIconBadge(preset: profile.icon)
                Text(verbatim: profile.name).lineLimit(1)
                Spacer(minLength: 1)
                if opened { Circle().fill(accent).frame(width: 6, height: 6).accessibilityHidden(true) }
            }.padding(.leading, 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: active ? PanelPalette.selected : .clear))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(accent).frame(width: 2).padding(.vertical, 3).allowsHitTesting(false) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue("\(profile.kind.title) · \(profile.address)")
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(opened ? localized("查看标签") : localized("打开标签"), icon: profile.kind.symbol, enabled: model.controlsEnabled) {
                selectService(profile)
            }]
            if opened {
                items.append(WorkbenchPopupItem(localized("关闭标签"), icon: "xmark") { closeContent(page) })
            }
            items.append(WorkbenchPopupItem(localized("编辑"), icon: "pencil") { serviceEdit = profile })
            items.append(WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await store.readServicePassword(for: profile) } }
            })
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { serviceRemoval = profile })
            return items
        }
        .help(connectionEndpointHelp(host: profile.host, port: profile.port))
        .disabled(busy)
    }

    func externalRow(_ profile: ExternalConnectionProfile) -> some View {
        let opened = nativeDesktops[profile.id] != nil || nativeConnecting.contains(profile.id)
            || tabs.contains { $0.externalProfile?.id == profile.id && $0.phase.canStop }
        let active = activePage == .vnc(profile.id) || selected?.externalProfile?.id == profile.id && activePage == .terminal
        return Button { selectExternal(profile) } label: {
            HStack(spacing: 7) {
                Image(systemName: profile.kind.symbol).font(.system(size: 12)).foregroundStyle(accent)
                    .frame(width: 18).accessibilityHidden(true)
                Text(verbatim: profile.name).lineLimit(1)
                Spacer(minLength: 1)
                if opened { Circle().fill(accent).frame(width: 6, height: 6).accessibilityHidden(true) }
            }.padding(.leading, 19).padding(.trailing, 6).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(WorkbenchButton(ink: ink, fill: active ? PanelPalette.selected : .clear))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue("\(profile.kind.title) · \(profile.address)")
        .workbenchContextMenu(profile.name) {
            var items = [WorkbenchPopupItem(localized("打开标签"), icon: profile.kind.symbol, enabled: model.controlsEnabled) { selectExternal(profile) },
                         WorkbenchPopupItem(localized("编辑"), icon: "pencil") { externalEdit = profile }]
            if profile.supportsPassword {
                items.append(WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                    Task { await copyStoredPassword { try await store.externalPassword(profile) } }
                })
            }
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { externalRemoval = profile })
            return items
        }
        .help(profile.address)
        .disabled(busy)
    }

    func connectionEndpointHelp(host: String, port: UInt16) -> String {
        WorkbenchLocalization.string("主机：\(host)\n端口：\(port)")
    }
}
