import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension WorkbenchView {
    func databaseRow(_ profile: JDBCProfile) -> some View {
        let session = connections.databases[profile.id]
        let active = activePage == .database(profile.id)
        let opened = session?.connected == true
        let collapsed = collapsedDatabaseTrees.contains(profile.id)
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(collapsed ? "chevron.right" : "chevron.down", collapsed ? "展开连接" : "收起连接") {
                    if collapsedDatabaseTrees.remove(profile.id) == nil { collapsedDatabaseTrees.insert(profile.id) }
                }
            }
            Button {
                handleSidebarRowPrimaryAction(.database(profile)) { selectDatabase(profile) }
            } label: {
                HStack(spacing: 6) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    connectionMetadataBadges(for: profile.id)
                    if let tier { EnvironmentBadge(tier: tier, compact: true) }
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
            var items = [
                WorkbenchPopupItem(opened ? localized("查看连接") : localized("打开连接"), icon: "bolt.horizontal") { selectDatabase(profile) },
                WorkbenchPopupItem(localized("在分屏中打开独立副会话"), icon: "rectangle.split.2x1", enabled: model.controlsEnabled) {
                    model.openSecondaryDatabaseInSplit(profile, catalog: databases, connections: connections, in: windowID)
                }
            ]
            if let session, session.connected, let live = session.profile {
                let idle = session.operation == nil && !session.hasWriteDraft
                let sqliteLocked = live.engine == .sqlite && !session.sqliteReadWrite
                if DatabaseAdminSQL.supportsCatalogCRUD(live.engine) {
                    items.append(WorkbenchPopupItem(localized("新建数据库…"), icon: "plus.circle", enabled: idle, separator: true) {
                        selectDatabase(profile)
                        session.activeCatalogModal = .create
                    })
                }
                if let activeDB = session.activeDatabase, session.branches[activeDB] != nil {
                    items.append(WorkbenchPopupItem(localized("新建查询"), icon: "plus", enabled: idle) {
                        selectDatabase(profile)
                        session.createQuery(in: activeDB)
                    })
                    items.append(WorkbenchPopupItem(localized("新建表…"), icon: "tablecells", enabled: idle && !sqliteLocked) {
                        selectDatabase(profile)
                        session.activeTableModal = .create(database: activeDB)
                    })
                }
                if DatabaseUserSQL.supportsUserManagement(live.engine) {
                    items.append(WorkbenchPopupItem(localized("用户管理"), icon: "person.2", enabled: idle) {
                        selectDatabase(profile)
                        session.openUsersManager()
                    })
                }
                items.append(WorkbenchPopupItem(live.isServer ? localized("刷新数据库") : localized("刷新对象"), icon: "arrow.clockwise", enabled: idle, separator: true) {
                    guard connections.databases[profile.id] === session, session.connected,
                          session.operation == nil, !session.hasWriteDraft else { return }
                    if live.isServer { session.reloadDatabases() }
                    else if let name = session.activeDatabase { session.reloadObjects(in: name) }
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
            let dbEndpoint: (host: String, port: UInt16)? = (profile.engine != .sqlite && profile.port > 0) ? (profile.host, profile.port) : nil
            items += metadataMenuItems(for: profile.id, endpoint: dbEndpoint)
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { databaseRemoval = profile })
            return items
        }
        .help(profile.engine == .sqlite ? localized("数据库文件：\(profile.database)") : connectionEndpointHelp(host: profile.host, port: profile.port))
    }

    func vectorDBRow(_ profile: VectorDBProfile) -> some View {
        let session = connections.vectors[profile.id]
        let active = activePage == .vectorDB(profile.id)
        let opened = session?.connected == true
        let collapsed = collapsedVectorDBTrees.contains(profile.id)
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        return HStack(spacing: 0) {
            if opened {
                DatabaseIconButton(collapsed ? "chevron.right" : "chevron.down", collapsed ? "展开连接" : "收起连接") {
                    if collapsedVectorDBTrees.remove(profile.id) == nil { collapsedVectorDBTrees.insert(profile.id) }
                }
            }
            Button {
                handleSidebarRowPrimaryAction(.vectorDB(profile)) { selectVectorDB(profile) }
            } label: {
                HStack(spacing: 6) {
                    ServerIconBadge(preset: profile.icon)
                    Text(verbatim: profile.name).lineLimit(1)
                    Spacer(minLength: 1)
                    connectionMetadataBadges(for: profile.id)
                    if let tier { EnvironmentBadge(tier: tier, compact: true) }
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
            if let session, session.connected {
                let idle = session.operation == nil
                items.append(WorkbenchPopupItem(localized("刷新列表"), icon: "arrow.clockwise", enabled: idle) {
                    session.reloadDatabases()
                })
                items.append(WorkbenchPopupItem(localized("重新连接"), icon: "arrow.triangle.2.circlepath", enabled: idle) {
                    guard connections.vectors[profile.id] === session, session.connected, session.operation == nil else { return }
                    session.disconnect()
                    session.select(profile, catalog: vectorDBs)
                    session.open()
                })
                items.append(WorkbenchPopupItem(localized("断开连接"), icon: "stop.circle", enabled: idle) {
                    guard session.connected, session.operation == nil else { return }
                    session.disconnect()
                })
            }
            items.append(WorkbenchPopupItem(localized("编辑"), icon: "pencil") { vectorDBEdit = profile })
            items.append(WorkbenchPopupItem(localized("复制已保存凭据"), icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await vectorDBs.savedSecret(for: profile) } }
            })
            items += metadataMenuItems(for: profile.id, endpoint: profile.port > 0 ? (profile.host, profile.port) : nil)
            items.append(WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { vectorDBRemoval = profile })
            return items
        }
        .help(profile.address)
    }

    func rdpRow(_ profile: RDPProfile) -> some View {
        let session = connections.rdp[profile.id]
        let active = activePage == .rdp(profile.id)
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        return HStack(spacing: 6) {
            ServerIconBadge(preset: profile.icon)
            Text(verbatim: profile.name).lineLimit(1)
            Spacer(minLength: 1)
            connectionMetadataBadges(for: profile.id)
            if let tier { EnvironmentBadge(tier: tier, compact: true) }
            if let session {
                Circle().fill(session.phase == .active ? good : accent).frame(width: 6, height: 6).accessibilityHidden(true)
            }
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
            if NSEvent.modifierFlags.contains(.command) {
                toggleMultiSelect(.rdp(profile))
                return
            }
            if !selectedConnectionIDs.isEmpty { selectedConnectionIDs.removeAll() }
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
        .accessibilityValue(session.map { "\(profile.address) · \(localized($0.phase.captionResource))" } ?? profile.address)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectRDP(profile) }
        .workbenchContextMenu(profile.name) {
            [WorkbenchPopupItem(localized("打开远程桌面"), icon: ConnectionFilter.rdp.symbol, enabled: model.controlsEnabled) { selectRDP(profile) },
             WorkbenchPopupItem(localized("编辑"), icon: "pencil") { rdpEdit = profile },
             WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                 Task { await copyStoredPassword { try await store.readRDPPassword(for: profile) } }
             }] + metadataMenuItems(for: profile.id, endpoint: (profile.host, profile.port)) + [
             WorkbenchPopupItem(localized("删除…"), icon: "trash", destructive: true, separator: true) { rdpRemoval = profile }]
        }
        .help(connectionEndpointHelp(host: profile.host, port: profile.port))
        .disabled(busy)
    }

    func serviceRow(_ profile: ServiceProfile) -> some View {
        let page = WorkbenchContent.service(profile.id)
        let opened = serviceTabs[profile.id] != nil
        let active = activePage == page
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        return Button {
            handleSidebarRowPrimaryAction(.service(profile)) { selectService(profile) }
        } label: {
            HStack(spacing: 6) {
                ServerIconBadge(preset: profile.icon)
                Text(verbatim: profile.name).lineLimit(1)
                Spacer(minLength: 1)
                connectionMetadataBadges(for: profile.id)
                if let tier { EnvironmentBadge(tier: tier, compact: true) }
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
            var items = [
                WorkbenchPopupItem(opened ? localized("查看标签") : localized("打开标签"), icon: profile.kind.symbol, enabled: model.controlsEnabled) {
                    selectService(profile)
                },
                WorkbenchPopupItem(localized("在分屏中打开独立副会话"), icon: "rectangle.split.2x1", enabled: model.controlsEnabled) {
                    model.openSecondaryServiceInSplit(profile, router: content, in: windowID)
                }
            ]
            if opened {
                items.append(WorkbenchPopupItem(localized("关闭标签"), icon: "xmark") { closeContent(page) })
            }
            items.append(WorkbenchPopupItem(localized("编辑"), icon: "pencil") { serviceEdit = profile })
            items.append(WorkbenchPopupItem(localized("复制已保存密码"), icon: "doc.on.doc") {
                Task { await copyStoredPassword { try await store.readServicePassword(for: profile) } }
            })
            items += metadataMenuItems(for: profile.id, endpoint: (profile.host, profile.port))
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
        let tier = environmentStore.effectiveTier(connectionID: profile.id, groupID: profile.groupID, groups: groups)
        return Button {
            handleSidebarRowPrimaryAction(.native(profile)) { selectExternal(profile) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: profile.kind.symbol).font(.system(size: 12)).foregroundStyle(accent)
                    .frame(width: 18).accessibilityHidden(true)
                Text(verbatim: profile.name).lineLimit(1)
                Spacer(minLength: 1)
                connectionMetadataBadges(for: profile.id)
                if let tier { EnvironmentBadge(tier: tier, compact: true) }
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
            let extEp: (host: String, port: UInt16)? = (profile.kind != .serial && profile.port > 0) ? (profile.host, profile.port) : nil
            items += metadataMenuItems(for: profile.id, endpoint: extEp)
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
