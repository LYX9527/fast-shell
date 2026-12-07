import SwiftUI

struct AIServiceSettingsView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var store: AIServiceStore
    @State private var draft: AIServiceProfile
    @State private var creating = false
    @State private var previousSelection: UUID?
    @State private var detailsExpanded = false
    @State private var showingInspector = true
    @State private var key = ""
    @State private var message: LocalizedStringResource?
    @State private var issue: AIServiceError?
    @State private var confirmation: Removal?
    @State private var request: Task<Void, Never>?
    @State private var running: Operation?
    @State private var requestID: UUID?
    @State private var probe: Result<Int, AIServiceError>?
    @State private var models: Result<AIModelList, AIServiceError>?
    @State private var manualModel = false
    @State private var balance: Result<AIBalance, AIServiceError>?
    @State private var terminalErrorConsent: AIGenerationTarget?

    private enum Operation { case probe, models, balance }
    private enum Removal: String, Identifiable { case key, service; var id: String { rawValue } }

    init(store: AIServiceStore = .shared) {
        self.store = store
        _draft = State(initialValue: store.preferredID.flatMap(store.profile) ?? store.profiles.first ?? AIServiceProfile())
    }

    private var saved: AIServiceProfile? { store.profile(draft.id) }
    private var sameTarget: Bool { saved?.credentialScope != nil && saved?.credentialScope == draft.credentialScope }
    private var savedKey: Bool { sameTarget && saved?.hasKey == true }
    private var canRequest: Bool {
        sameTarget && key.isEmpty && (savedKey || draft.provider == .compatible) && !store.unreadable
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                Toggle("启用 AI 功能", isOn: Binding(get: { store.enabled }, set: { enabled in
                    mutate { try store.setEnabled(enabled) }
                })).toggleStyle(.switch).accessibilityIdentifier("settings-ai-enabled")
                Spacer(minLength: 6)
                addProvider
            }.disabled(store.unreadable)
            PanelNote("开关控制 AI 草稿和排障。新建服务、保存和设为默认都不会联网。")
            generationReadiness
            terminalErrorSettings
            PanelRule()
            serviceForm
            if let issue { PanelNote(issue.label, color: PanelPalette.warning) }
            else if let message { PanelNote(message, color: PanelPalette.good) }
        }
        .accessibilityIdentifier("settings-ai-page")
        .onDisappear { cancelRequest(); key = "" }
        .onChange(of: draft.credentialScope) { _, _ in key = ""; clearResults() }
        .confirmationDialog("移除模型服务内容？", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                            titleVisibility: .visible, presenting: confirmation) { item in
            switch item {
            case .key:
                Button("移除 API 密钥", role: .destructive) { removeKey() }
            case .service:
                Button("删除模型服务", role: .destructive) { removeService() }
            }
            Button("取消", role: .cancel) { confirmation = nil }
        } message: { item in
            Text(item == .key ? "密钥会从本机钥匙串移除，服务配置会保留。" : "服务配置和对应的本机 API 密钥都会移除。")
        }
    }

    @ViewBuilder private var generationReadiness: some View {
        switch store.generationReadiness {
        case let .ready(target):
            PanelNote("生成配置已就绪：\(target.profile.name) · \(target.profile.model)。", color: PanelPalette.good)
        case let .blocked(blocker):
            PanelNote(blocker.label, color: PanelPalette.warning)
            if !creating, let id = store.preferredID, draft.id != id {
                WorkbenchAction("查看默认服务", compact: true) { select(id) }
                    .accessibilityIdentifier("settings-ai-view-default")
            }
        }
    }

    private var terminalErrorSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("自动分析终端错误", isOn: Binding(get: { store.terminalErrorApproval != nil }, set: { enabled in
                if enabled { terminalErrorConsent = store.generationTarget() }
                else { terminalErrorConsent = nil; store.revokeTerminalErrors() }
            }))
            .toggleStyle(.switch)
            .disabled(store.generationTarget() == nil)
            .accessibilityIdentifier("settings-ai-terminal-auto")
            PanelNote("本机建议优先。未授权时，终端错误不会发送给 AI 服务。")
            if let approval = store.terminalErrorApproval {
                PanelNote("本次运行已授权：\(approval.target.profile.name) · \(approval.target.profile.model)。")
            }
            if let pending = terminalErrorConsent {
                VStack(alignment: .leading, spacing: 6) {
                    Text("允许自动发送错误类型？").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    Text(verbatim: "\(name(pending.profile.provider)) · \(pending.profile.name) · \(pending.profile.model)")
                    if let endpoint = pending.profile.endpoint {
                        Text(verbatim: endpoint.absoluteString).monospaced().foregroundStyle(PanelPalette.muted)
                    }
                    PanelNote("仅发送固定指令和错误类型：命令未找到、目录不存在或列表路径不存在。不发送终端输出、命令或参数、路径、SSH 凭据、主机、历史或环境。")
                    PanelNote("无需逐条确认。可随时在这里关闭；退出应用或更改 AI 配置后需重新授权。关闭无法撤回已发出的请求。")
                    HStack {
                        WorkbenchAction("否", compact: true) { terminalErrorConsent = nil }
                        WorkbenchAction("是", primary: true, compact: true) {
                            store.approveTerminalErrors(for: pending)
                            terminalErrorConsent = nil
                        }
                        .disabled(!store.permitsGeneration(pending))
                        .accessibilityIdentifier("settings-ai-terminal-auto-confirm")
                    }
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .onChange(of: store.configurationRevision) { terminalErrorConsent = nil }
    }

    private var addProvider: some View {
        Button(action: beginCreation) {
            Label("添加供应商", systemImage: "plus")
                .font(.system(size: 12, weight: .semibold)).padding(.horizontal, 9).frame(height: 26)
        }
        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: PanelPalette.selected))
        .disabled(creating).accessibilityIdentifier("settings-ai-create-service")
    }

    private var serviceForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已保存的模型服务").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if creating {
                creationForm
            } else if store.profiles.isEmpty {
                PanelNote("没有已保存的服务。点右上角「添加供应商」添加配置。")
                    .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            } else {
                ForEach(store.profiles) { profile in
                    serviceCard(profile)
                }
                if showingInspector, let saved { savedService(saved) }
            }
        }
        .disabled(store.unreadable)
    }

    private func serviceCard(_ profile: AIServiceProfile) -> some View {
        let active = store.preferredID == profile.id
        let managing = showingInspector && saved?.id == profile.id
        return HStack(spacing: 8) {
            Image(profile.provider.icon).resizable().scaledToFit().frame(width: 27, height: 27).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    Text(verbatim: name(profile.provider)).lineLimit(1).fixedSize()
                    Text(verbatim: "·").accessibilityHidden(true)
                    if profile.model.isEmpty { Text("未选择模型").lineLimit(1) }
                    else { Text(verbatim: profile.model).monospaced().lineLimit(1).truncationMode(.middle) }
                }.font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            }
            Spacer(minLength: 4)
            if active {
                Label("默认服务", systemImage: "checkmark.circle").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PanelPalette.accent).fixedSize()
            } else {
                WorkbenchAction("启用此服务", compact: true) { useService(profile.id) }
                    .help("设为默认服务；不更改 AI 功能开关。")
                    .accessibilityIdentifier("settings-ai-set-default-\(profile.id.uuidString)")
            }
            WorkbenchAction(managing ? "收起" : "配置", compact: true) {
                if managing { showingInspector = false; clearResults() }
                else { select(profile.id) }
            }.accessibilityIdentifier("settings-ai-configure-\(profile.id.uuidString)")
        }
        .padding(8)
        .background(active ? PanelPalette.selected.opacity(0.65) : PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(active ? PanelPalette.accent.opacity(0.55) : PanelPalette.track).allowsHitTesting(false) }
        .accessibilityElement(children: .contain).accessibilityIdentifier("settings-ai-service-\(profile.id.uuidString)")
    }

    private var creationForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("新建模型服务").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                WorkbenchAction("取消新建", compact: true) {
                    select(previousSelection ?? store.preferredID ?? store.profiles.first?.id)
                }.accessibilityIdentifier("settings-ai-cancel-create")
            }
            PanelNote("新建只保存服务配置；不会开启 AI，也不会设为默认服务。")
            serviceDetails
        }.padding(9).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityIdentifier("settings-ai-creation-form")
    }

    private func savedService(_ profile: AIServiceProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("配置「\(profile.name)」").font(.system(size: 13, weight: .semibold))
                .lineLimit(1).accessibilityAddTraits(.isHeader)
            modelPicker
            inspections
            DisclosureGroup("编辑服务配置", isExpanded: $detailsExpanded) { serviceDetails }
        }.padding(.leading, 14).padding(.bottom, 4)
    }

    private func useService(_ id: UUID) {
        if saved?.id != id { select(id) }
        showingInspector = true
        mutate { try store.setPreferred(id) }
    }

    private var serviceDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            WorkbenchField(label: local("服务名称"), text: $draft.name, placeholder: local("服务名称"))
            providerPicker
            if draft.provider == .compatible {
                WorkbenchField(label: local("API 基地址"), text: $draft.customBase, placeholder: "https://example.com/v1", icon: "link")
                    .accessibilityIdentifier("settings-ai-base-url")
                PanelNote("使用 HTTPS。仅数字回环地址可使用 HTTP。请填基地址，不要填模型列表路径。")
            } else if let endpoint = draft.endpoint {
                Text(verbatim: endpoint.absoluteString).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted).textSelection(.enabled)
            }
            WorkbenchField(label: local("API 密钥"), text: $key, placeholder: local(savedKey ? "已存入钥匙串；留空保留" : "输入 API 密钥"),
                           secure: true, icon: "lock")
                .accessibilityIdentifier("settings-ai-key")
            if saved?.hasKey == true && !sameTarget {
                PanelNote("保存新协议或地址时，旧密钥不会沿用。", color: PanelPalette.warning)
            }
            if saved == nil { manualModelPicker }
            actions
        }
        .disabled(running != nil)
    }

    private var providerPicker: some View {
        let recommended = AIProvider.recommended(for: locale)
        return VStack(alignment: .leading, spacing: 5) {
            Text("推荐服务").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            providerRow(recommended)
            Text("其他服务").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
            providerRow(AIProvider.allCases.filter { !recommended.contains($0) })
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("服务协议")
    }

    private func providerRow(_ providers: [AIProvider]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 127), spacing: 5)], alignment: .leading, spacing: 5) {
            ForEach(providers, id: \.self) { provider in
                let selected = draft.provider == provider
                Button {
                    guard !selected else { return }
                    draft.provider = provider
                    draft.model = ""
                } label: {
                    HStack(spacing: 5) {
                        Image(provider.icon).resizable().scaledToFit().frame(width: 20, height: 20).accessibilityHidden(true)
                        Text(verbatim: provider == .compatible ? local("兼容服务") : name(provider)).lineLimit(1)
                        Spacer(minLength: 0)
                        if selected { Image(systemName: "checkmark").foregroundStyle(PanelPalette.accent).accessibilityHidden(true) }
                    }
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .padding(.horizontal, 6).frame(height: 29).contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : PanelPalette.listing))
                .accessibilityLabel(name(provider)).accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings-ai-provider-\(provider.rawValue)")
                .help(name(provider))
            }
        }
    }

    private func name(_ provider: AIProvider) -> String {
        switch provider {
        case .glm: local("智谱 GLM")
        case .compatible: local("自定义（OpenAI 兼容）")
        default: provider.standardName ?? provider.rawValue
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { formButtons }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) { formButtons }
        }
    }

    @ViewBuilder private var formButtons: some View {
        WorkbenchAction(creating ? "创建服务" : "保存服务", primary: true, compact: true) { persist() }
            .disabled(saved == draft && key.isEmpty || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("settings-ai-save-profile")
        if let saved {
            if saved.hasKey { WorkbenchAction("移除 API 密钥", compact: true) { confirmation = .key } }
            WorkbenchAction("删除模型服务", compact: true) { confirmation = .service }
        }
    }

    private var inspections: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("服务检查").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if canRequest, let endpoint = saved?.endpoint {
                Text(verbatim: endpoint.absoluteString).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted).textSelection(.enabled)
            } else {
                PanelNote("请先保存服务及所需密钥。更改地址或密钥后需再次保存。")
            }
            inspectionRow("连接", action: "测试连接", operation: .probe, enabled: canRequest) {
                if let probe {
                    switch probe {
                    case let .success(ms): PanelNote("模型列表接口可用 · 响应头用时 \(ms) 毫秒。未测试生成。", color: PanelPalette.good)
                    case let .failure(error): failure(error)
                    }
                } else { PanelNote("使用模型列表接口探测鉴权，不测试生成。") }
            }
            if draft.provider.adapter.supportsBalance {
                inspectionRow("账户余额", action: "查询余额", operation: .balance, enabled: canRequest) {
                    if let balance {
                        switch balance {
                        case let .success(result):
                            PanelNote(result.available ? "服务报告余额可用。" : "服务报告余额不可用。")
                            if result.amounts.isEmpty { PanelNote("服务未返回任何币种的余额。") }
                            ForEach(Array(result.amounts.enumerated()), id: \.offset) { _, amount in
                                Text(verbatim: amount.currency + " " + amount.total)
                                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            }
                        case let .failure(error): failure(error)
                        }
                    }
                }
            } else {
                Text("账户余额").fontWeight(.medium)
                PanelNote("该服务不支持查询账户余额。")
            }
            PanelNote("账户用量与余额不同；此处不查询组织用量或配额。")
        }
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            inspectionRow("生成模型", action: "获取模型", operation: .models, enabled: canRequest) {
                if sameTarget, let saved, !saved.model.isEmpty {
                    PanelNote("已保存模型：\(saved.model)。", color: PanelPalette.good)
                }
                if !canRequest {
                    PanelNote("请先保存服务及所需密钥。更改地址或密钥后需再次保存。")
                } else if let models {
                    switch models {
                    case let .success(list): fetchedModels(list)
                    case let .failure(error): failure(error)
                    }
                } else {
                    PanelNote("获取服务返回的模型列表，然后选择一项。获取列表不会测试生成。")
                }
            }
            manualModelPicker.disabled(running != nil)
        }
        .padding(8).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
    }

    private var manualModelPicker: some View {
        DisclosureGroup("手动填写模型 ID", isExpanded: $manualModel) {
            WorkbenchField(label: local("模型 ID"), text: $draft.model, placeholder: local("模型 ID（生成时必填）"))
                .accessibilityIdentifier("settings-ai-model-id")
            if let saved {
                WorkbenchAction("保存手填模型", compact: true) { persistManualModel(saved) }
                    .disabled(!sameTarget || !key.isEmpty || draft.model == saved.model
                              || draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("settings-ai-save-manual-model")
            }
        }
    }

    @ViewBuilder private func fetchedModels(_ list: AIModelList) -> some View {
        if list.ids.isEmpty {
            PanelNote("服务未返回模型。可手动填写模型 ID。")
        } else if let saved, let scope = saved.credentialScope {
            if list.partial { PanelNote("已获取 \(list.ids.count) 个模型（列表不完整）。") }
            WorkbenchDropdown(local("从服务返回的列表选择模型"),
                              selection: Binding(get: { saved.model }, set: { model in
                                  guard canRequest, self.saved?.id == saved.id, self.saved?.credentialScope == scope,
                                        running == nil, case let .success(current)? = models,
                                        current.ids.contains(where: { $0.utf8.elementsEqual(model.utf8) }) else { return }
                                  persistModel(model, id: saved.id, scope: scope)
                              }), choices: list.ids.map { ($0, $0) })
                .accessibilityIdentifier("settings-ai-fetched-model")
                .disabled(running != nil)
            PanelNote("选择一项立即保存到此服务，不发送生成请求。SQL 使用默认服务的模型。")
        }
    }

    private func persistManualModel(_ saved: AIServiceProfile) {
        guard sameTarget, key.isEmpty, saved.id == draft.id, let scope = saved.credentialScope else { return }
        persistModel(draft.model.trimmingCharacters(in: .whitespacesAndNewlines), id: saved.id, scope: scope)
    }

    private func persistModel(_ model: String, id: UUID, scope: String) {
        mutate {
            let profile = try store.applyModel(model, to: id, expectedScope: scope)
            draft.model = profile.model // Keep other unsaved fields intact.
            message = "已保存模型：\(profile.model)。"
        }
    }

    private func inspectionRow<Detail: View>(_ title: LocalizedStringResource, action: LocalizedStringResource,
                                             operation: Operation, enabled: Bool, @ViewBuilder detail: () -> Detail) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).fontWeight(.medium)
                Spacer(minLength: 0)
                if running == operation {
                    ProgressView().controlSize(.small).accessibilityLabel("正在请求模型服务")
                    WorkbenchAction("取消", compact: true, action: cancelRequest)
                } else {
                    WorkbenchAction(action, compact: true) { inspect(operation) }.disabled(!enabled || running != nil)
                }
            }
            detail()
        }
    }

    private func failure(_ error: AIServiceError) -> some View { PanelNote(error.label, color: PanelPalette.warning) }
    private func local(_ key: LocalizedStringResource) -> String { WorkbenchLocalization.string(key, locale: locale) }

    private func beginCreation() {
        previousSelection = saved?.id
        clearResults()
        creating = true
        draft = AIServiceProfile(provider: AIProvider.recommended(for: locale)[0])
        key = ""
        manualModel = false
        detailsExpanded = false
        message = nil
        issue = nil
    }

    private func select(_ id: UUID?) {
        clearResults()
        creating = false
        previousSelection = nil
        draft = id.flatMap(store.profile) ?? AIServiceProfile()
        showingInspector = id != nil
        key = ""
        manualModel = false
        detailsExpanded = false
        message = nil
        issue = nil
    }

    private func persist() {
        mutate {
            let newService = creating
            let shouldClear = !sameTarget || !key.isEmpty
            draft = try store.save(draft, proposedKey: key)
            key = ""
            if shouldClear { clearResults() }
            creating = false
            previousSelection = nil
            if newService { showingInspector = true; detailsExpanded = false; manualModel = false }
            message = newService ? "服务已添加。要用于生成，请在卡片上点「启用此服务」。" : "模型服务已保存，未发送请求。"
        }
    }

    private func removeKey() {
        mutate {
            draft = try store.clearKey(for: draft.id)
            key = ""
            clearResults()
            message = "已移除本机 API 密钥。"
        }
    }

    private func removeService() {
        mutate {
            try store.remove(draft.id)
            select(store.preferredID ?? store.profiles.first?.id)
            message = "已删除模型服务。"
        }
    }

    private func mutate(_ action: () throws -> Void) {
        message = nil
        issue = nil
        do { try action() }
        catch { issue = error as? AIServiceError ?? .storage }
    }

    private func clearResults() {
        cancelRequest()
        probe = nil; models = nil; balance = nil
    }

    private func cancelRequest() {
        requestID = nil
        running = nil
        request?.cancel()
        request = nil
    }

    private func inspect(_ operation: Operation) {
        guard canRequest, running == nil, let id = saved?.id else { return }
        let ticket = UUID()
        running = operation
        requestID = ticket
        switch operation {
        case .probe: probe = nil
        case .models: models = nil
        case .balance: balance = nil
        }
        request = Task {
            defer { if requestID == ticket { requestID = nil; running = nil; request = nil } }
            do {
                let client = try await store.client(for: id)
                switch operation {
                case .probe:
                    let result = try await client.probe()
                    if requestID == ticket { probe = .success(result) }
                case .models:
                    let result = try await client.listModels()
                    if requestID == ticket { models = .success(result) }
                case .balance:
                    let result = try await client.checkBalance()
                    if requestID == ticket { balance = .success(result) }
                }
            } catch is CancellationError {
                // Closing the tab or cancelling cannot publish a result into a different profile.
            } catch {
                guard requestID == ticket else { return }
                let typed = error as? AIServiceError ?? .network
                switch operation {
                case .probe: probe = .failure(typed)
                case .models: models = .failure(typed)
                case .balance: balance = .failure(typed)
                }
            }
        }
    }
}

extension AIGenerationBlocker {
    var label: LocalizedStringResource {
        switch self {
        case .unreadable: "无法读取本机 AI 设置，未覆盖原配置。"
        case .disabled: "AI 尚未启用。请在「设置 → AI」打开开关。"
        case .missingDefault: "还没有默认模型服务。请在「设置 → AI」保存一个服务并设为默认。"
        case .invalidEndpoint: "默认服务的 API 基地址无效。请在 AI 设置中检查。"
        case let .missingKey(service): "默认服务「\(service)」缺少 API 密钥。请在 AI 设置中保存密钥。"
        case let .missingModel(service): "默认服务「\(service)」尚未选择模型。请获取模型列表并选择一项，或手动填写模型 ID 后保存。"
        }
    }
}

extension AIServiceError {
    var label: LocalizedStringResource {
        switch self {
        case .invalidProfile: "请输入有效的模型服务名称或模型 ID。"
        case .invalidEndpoint: "API 基地址无效，不能含用户信息、查询参数或片段。"
        case .invalidKey: "API 密钥格式无效。不能包含空格或控制字符。"
        case .noKey: "未找到该服务的 API 密钥。请重新输入并保存。"
        case .vault: "无法访问本机钥匙串，未完成操作。"
        case .tooManyProfiles: "最多可保存 24 个模型服务。"
        case .storage: "无法保存本机 AI 设置。"
        case .unauthorized: "鉴权失败（401）。请检查 API 密钥。"
        case .forbidden: "权限不足（403）。请检查密钥或服务权限。"
        case .rateLimited: "请求已被限流（429）。请稍后再试。"
        case .timedOut: "模型服务请求超时。"
        case .network: "无法连接模型服务。请检查网络或 TLS 证书。"
        case .redirect: "模型服务返回重定向。为保护密钥，未继续请求。"
        case .unsupported: "该服务不支持此检查。"
        case .malformed: "模型服务响应不符合所选协议。"
        case .generationEmpty: "模型没有返回可用文本。请检查模型是否支持文本生成后重试。"
        case .generationTruncated: "模型输出被截断。可缩小问题或更换能完整返回方案的模型。"
        case .tooLarge: "模型服务返回的响应超过大小限制。"
        case let .http(status): "模型服务返回 HTTP \(status)。"
        }
    }
}
