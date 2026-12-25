import AppKit
import Foundation
import WorkbenchConnectors
import WorkbenchUI

enum SmartEntitySourceKind: Sendable {
    case terminal
    case database
    case redis
    case kafka
    case api
    case docker
}

enum LogHTTPRequestExtractor {
    /// Extracts an `APIRequest` from selected terminal or Docker log text containing
    /// either a `curl` command or a raw HTTP request / access log line.
    static func extract(from rawSelection: String) -> APIRequest? {
        let trimmed = rawSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 * 1024 else { return nil }

        // 1. Direct or log-prefixed `curl` command
        if let curlRange = trimmed.range(of: #"(?:^|\s)curl\s+"#, options: .regularExpression) {
            let curlText = String(trimmed[curlRange.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = (try? APICurlAdapter.importRequest(curlText))?.collection.requests.first {
                return parsed
            }
        }

        // 2. Raw HTTP request block or structured access log (e.g. `POST https://...` or `"GET /api/v1/orders HTTP/1.1"`)
        let lines = trimmed.components(separatedBy: .newlines)
        guard let firstLine = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }

        let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
        let pattern = #"\b(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s+((?:https?://|/)[^\s"']+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: firstLine, range: NSRange(firstLine.startIndex..., in: firstLine)),
              let mRange = Range(match.range(at: 1), in: firstLine),
              let uRange = Range(match.range(at: 2), in: firstLine) else {
            return nil
        }

        let method = String(firstLine[mRange]).uppercased()
        guard methods.contains(method) else { return nil }
        var urlOrPath = String(firstLine[uRange])

        var headers: [APIField] = []
        var hostHeader: String?
        var bodyLines: [String] = []
        var inBody = false

        for line in lines.dropFirst() {
            if inBody {
                bodyLines.append(line)
                continue
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                inBody = true
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name.allSatisfy({ $0.isASCII && !$0.isWhitespace }) {
                    if name.caseInsensitiveCompare("Host") == .orderedSame {
                        hostHeader = val
                    } else {
                        headers.append(APIField(enabled: true, key: name, value: val))
                    }
                    continue
                }
            }
            let trimLine = line.trimmingCharacters(in: .whitespaces)
            if trimLine.hasPrefix("{") || trimLine.hasPrefix("[") {
                inBody = true
                bodyLines.append(line)
            }
        }

        if urlOrPath.hasPrefix("/") {
            if let hostHeader, !hostHeader.isEmpty {
                let scheme = (hostHeader.hasPrefix("localhost") || hostHeader.hasPrefix("127.")) ? "http" : "https"
                urlOrPath = "\(scheme)://\(hostHeader)\(urlOrPath)"
            } else {
                urlOrPath = "{{base_url}}\(urlOrPath)"
            }
        }

        var req = APIRequest(url: urlOrPath)
        req.method = method
        req.name = "\(method) \(URL(string: urlOrPath)?.path.isEmpty == false ? URL(string: urlOrPath)!.path : String(urlOrPath.prefix(36)))"
        req.headers = headers
        let joinedBody = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !joinedBody.isEmpty {
            req.body = joinedBody
            req.bodyKind = (joinedBody.hasPrefix("{") || joinedBody.hasPrefix("[")) ? .json : .text
        }
        return req
    }
}

extension WorkspaceModel {
    func crossPaneEntityActions(
        rawText: String,
        sourceKind: SmartEntitySourceKind,
        in explicitWindow: UUID? = nil,
        locale: Locale = .current
    ) -> [WorkbenchPopupItem] {
        guard controlsEnabled else { return [] }
        let targetWindow = explicitWindow ?? activeKeyWindowID() ?? windows.keys.first
        guard let window = targetWindow, let currentLayout = windows[window] else { return [] }

        var actions: [WorkbenchPopupItem] = []

        let trimmedEvidence = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedEvidence.isEmpty {
            let sourceLabel = switch sourceKind {
            case .terminal: "Terminal"
            case .database: "SQL Database"
            case .redis: "Redis"
            case .kafka: "Kafka"
            case .api: "API Workbench"
            case .docker: "Docker"
            }
            actions.append(WorkbenchPopupItem(
                WorkbenchLocalization.string("固定到事故复盘时间线", locale: locale),
                icon: "pin.fill"
            ) { [weak self] in
                let firstLine = trimmedEvidence.components(separatedBy: .newlines).first ?? sourceLabel
                IncidentTimelineStore.shared.pin(
                    source: sourceLabel,
                    title: String(firstLine.prefix(72)),
                    snippet: trimmedEvidence
                )
                self?.windowRouters[window]?.value?.toasts.show(.init(
                    text: WorkbenchLocalization.string("已固定证据片段到事故复盘时间线", locale: locale),
                    icon: "pin.fill"
                ))
            })
        }

        // A. Terminal / Docker Log -> API Workbench Replay (`curl` or HTTP request log)
        if (sourceKind == .terminal || sourceKind == .docker),
           let extractedRequest = LogHTTPRequestExtractor.extract(from: rawText) {
            actions.append(WorkbenchPopupItem(
                WorkbenchLocalization.string("送入 API 工作台重放", locale: locale),
                icon: "bolt.horizontal.circle.fill",
                separator: true
            ) { [weak self] in
                guard let self, let router = self.windowRouters[window]?.value else { return }
                if router.apiTabs.open(extractedRequest) {
                    self.showContent(.api(extractedRequest.id), in: window)
                    self.focusWorkbenchPane(in: window)
                    router.toasts.show(.init(
                        text: WorkbenchLocalization.string("已载入 \(extractedRequest.method) 请求到 API 工作台", locale: locale),
                        icon: "bolt.horizontal.circle"
                    ))
                }
            })
        }

        guard let entity = Self.normalizedSmartEntity(rawText) else {
            return actions
        }

        let openAuxPages = currentLayout.activePanes.flatMap { currentLayout.auxiliaryTabs(in: $0) }
        let visibleAuxPages = Set(currentLayout.activePanes.map { currentLayout.content(in: $0) })

        // 1. Jump & filter in connected SQL Database tab
        if let connections = windowConnections[window] {
            let connectedDBIDs: [UUID] = openAuxPages.compactMap { page in
                guard case let .database(id) = page, connections.databases[id]?.connected == true else { return nil }
                return id
            }
            let preferredDBID: UUID? = if sourceKind == .database {
                connectedDBIDs.first(where: { currentLayout.selectedContent != .database($0) })
            } else {
                connectedDBIDs.first(where: { visibleAuxPages.contains(.database($0)) })
                    ?? connectedDBIDs.first(where: {
                        if case .table = connections.databases[$0]?.activeDocument?.content { return true }
                        return false
                    })
                    ?? connectedDBIDs.first
            }
            if let dbID = preferredDBID {
                actions.append(WorkbenchPopupItem(
                    WorkbenchLocalization.string("在 SQL 数据库中筛选此值", locale: locale),
                    icon: "line.3.horizontal.decrease.circle",
                    separator: actions.isEmpty
                ) { [weak self] in
                    guard let self, let dbSession = self.windowConnections[window]?.databases[dbID],
                          dbSession.connected else { return }
                    self.showContent(.database(dbID), in: window)
                    self.focusWorkbenchPane(in: window)
                    dbSession.applySmartEntityLens(entity)
                })
            }
        }

        // 2. Jump & locate in connected Redis tab
        if let router = windowRouters[window]?.value {
            let connections = windowConnections[window]
            let readyRedisIDs: [UUID] = openAuxPages.compactMap { page in
                guard case let .service(id) = page,
                      let tab = connections?.serviceTab(for: id, primary: router.services) ?? router.services.tabs[id],
                      case let .redis(redisSession) = tab.client,
                      redisSession.ready else { return nil }
                return id
            }
            let preferredRedisID: UUID? = if sourceKind == .redis {
                readyRedisIDs.first(where: { currentLayout.selectedContent != .service($0) })
            } else {
                readyRedisIDs.first(where: { visibleAuxPages.contains(.service($0)) }) ?? readyRedisIDs.first
            }
            if let redisID = preferredRedisID {
                actions.append(WorkbenchPopupItem(
                    WorkbenchLocalization.string("在 Redis 中定位此 Key", locale: locale),
                    icon: "key.viewfinder",
                    separator: actions.isEmpty
                ) { [weak self] in
                    guard let self,
                          let router = self.windowRouters[window]?.value,
                          let tab = self.windowConnections[window]?.serviceTab(for: redisID, primary: router.services) ?? router.services.tabs[redisID],
                          case let .redis(redisSession) = tab.client,
                          redisSession.ready else { return }
                    self.showContent(.service(redisID), in: window)
                    self.focusWorkbenchPane(in: window)
                    Task { await redisSession.locateEntityKey(entity) }
                })
            }
        }

        // 3. Inject into active API Environment variable (`{{smart_entity}}`)
        actions.append(WorkbenchPopupItem(
            WorkbenchLocalization.string("注入活跃 API 环境变量 ({{smart_entity}})", locale: locale),
            icon: "curlybraces.square",
            separator: actions.isEmpty
        ) { [weak self] in
            let router = self?.windowRouters[window]?.value
            Self.injectIntoActiveAPIEnvironment(entity: entity, router: router)
            router?.toasts.show(.init(
                text: WorkbenchLocalization.string("已写入活跃 API 环境变量 {{smart_entity}} = \(String(entity.prefix(32)))", locale: locale),
                icon: "checkmark.circle"
            ))
        })

        // 4. Send to visible Terminal input (when triggered from non-terminal panes)
        if sourceKind != .terminal,
           let shellID = currentLayout.activePanes.compactMap({ currentLayout[$0] }).first,
           let shellTab = tabs.first(where: { $0.id == shellID && $0.phase.allowsInput }) {
            actions.append(WorkbenchPopupItem(
                WorkbenchLocalization.string("发送到分屏终端输入", locale: locale),
                icon: "terminal"
            ) { [weak self] in
                guard let self else { return }
                self.sendUserText(entity, to: shellTab.id)
            })
        }

        return actions
    }

    private static func injectIntoActiveAPIEnvironment(entity: String, router: WorkbenchContentRouter?) {
        let library = APILibrary.shared
        if let activeID = router?.apiTabs.activeEnvironmentID ?? library.environments.first?.id {
            _ = try? library.applyExtractedVariables(["smart_entity": entity], to: activeID)
            router?.apiTabs.activeEnvironmentID = activeID
        } else {
            let created = APIEnvironment(name: "Smart Lens Env", variables: [
                APIField(enabled: true, key: "smart_entity", value: entity)
            ])
            try? library.saveEnvironment(created)
            router?.apiTabs.activeEnvironmentID = created.id
        }
    }

    func activeKeyWindowID() -> UUID? {
        for (winID, _) in windows where shownWindows.contains(winID) {
            if let tab = tabs.first(where: { $0.windowID == winID }),
               tab.surface.view.window?.isKeyWindow == true {
                return winID
            }
        }
        return shownWindows.first
    }

    // MARK: - Split-Pane Local Visual Timeline Bookmark on API Request Completion

    func injectSplitPaneTimelineBookmark(for exchange: APISession.CompletedExchange) {
        let shortURL: String = {
            if let parsed = URL(string: exchange.displayRoute), let host = parsed.host {
                let path = parsed.path.isEmpty ? "/" : parsed.path
                return "\(host)\(path)"
            }
            return String(exchange.displayRoute.prefix(56))
        }()
        let timeStr = exchange.timestamp.formatted(date: .omitted, time: .standard)
        let label = "[\(timeStr)] API \(exchange.method) \(shortURL) → HTTP \(exchange.statusCode) (\(exchange.elapsedMs) ms)"

        for (_, layout) in windows where layout.isSplit {
            for pane in layout.activePanes where layout.content(in: pane) == .terminal {
                guard let tabID = layout[pane],
                      let tab = tabs.first(where: { $0.id == tabID && $0.shellOpened }),
                      !tab.surface.isAlternateBuffer else { continue }
                tab.surface.injectLocalVisualBookmark(label)
            }
        }
    }

    // MARK: - Independent Split-Pane Secondary Sessions (`TabID != ProfileID`)

    private func ensureSecondarySplitTargetPane(_ layout: inout SessionLayout) -> SessionPane {
        if !layout.isSplit {
            layout.enableSplit(vertical: false)
        }
        let others = layout.activePanes.filter { $0 != layout.focused }
        return others.first ?? .right
    }

    func openSecondaryDatabaseInSplit(
        _ profile: JDBCProfile,
        catalog: DatabaseWorkbenchModel,
        connections: WorkbenchWindowConnections,
        in window: UUID
    ) {
        guard controlsEnabled, var layout = windows[window] else { return }
        let targetPane = ensureSecondarySplitTargetPane(&layout)
        let (secondaryTabID, session) = connections.openSecondaryDatabaseTab(for: profile.id)
        // Preserve original `profile.id` on `profile` so saved passwords decrypt 100% and PROD guardrails hold!
        session.select(profile, catalog: catalog)
        ConnectionMetadataStore.shared.recordRecent(
            kind: .database,
            profileID: profile.id,
            title: profile.name,
            subtitle: profile.address
        )
        layout.selectContent(.database(secondaryTabID), in: targetPane)
        layout.focused = targetPane
        windows[window] = layout
    }

    func openSecondaryServiceInSplit(
        _ profile: ServiceProfile,
        router: WorkbenchContentRouter,
        in window: UUID
    ) {
        guard controlsEnabled, var layout = windows[window] else { return }
        let connections = connectionSessions(in: window)
        guard let secondaryTabID = connections.openSecondaryServiceTab(
            profile,
            primaryTabs: router.services,
            using: store
        ) else { return }
        ConnectionMetadataStore.shared.recordRecent(
            kind: .service,
            profileID: profile.id,
            title: profile.name,
            subtitle: profile.address
        )
        let targetPane = ensureSecondarySplitTargetPane(&layout)
        layout.selectContent(.service(secondaryTabID), in: targetPane)
        layout.focused = targetPane
        windows[window] = layout
    }
}
