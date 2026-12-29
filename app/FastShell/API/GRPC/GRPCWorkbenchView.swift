import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

@MainActor
struct GRPCWorkbenchView: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var workspace: WorkspaceModel
    @Bindable var session: APISession
    let library: APILibrary

    enum RequestPaneTab: String, CaseIterable, Identifiable {
        case payload, metadata, assertions
        var id: String { rawValue }
        var titleResource: LocalizedStringResource {
            switch self {
            case .payload: "JSON 负载"
            case .metadata: "Metadata 头"
            case .assertions: "跨栈断言 & 隧道"
            }
        }
    }

    enum ResponsePaneTab: String, CaseIterable, Identifiable {
        case messages, metadata, checks
        var id: String { rawValue }
        var titleResource: LocalizedStringResource {
            switch self {
            case .messages: "解码 JSON 响应"
            case .metadata: "Headers & Trailers"
            case .checks: "跨栈断言结果"
            }
        }
    }

    @State private var controller = GRPCWorkbenchController()
    @State private var requestTab: RequestPaneTab = .payload
    @State private var responseTab: ResponsePaneTab = .messages
    @State private var pickingProtoFile = false
    @State private var pastingProtoSheet = false
    @State private var protoDraftText = ""
    @State private var savedKubeProfiles: [ServiceProfile] = []
    @ObservedObject private var tunnelBroker = SSHTunnelBroker.shared

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    private var configBinding: Binding<GRPCRequestConfig> {
        Binding(
            get: { session.request.grpcConfig ?? GRPCRequestConfig() },
            set: { session.request.grpcConfig = $0 }
        )
    }

    private var selectedService: GRPCServiceDescriptor? {
        let name = configBinding.wrappedValue.serviceName
        return controller.registry.services.first(where: { $0.fullName == name }) ?? controller.registry.services.first
    }

    private var selectedMethod: GRPCMethodDescriptor? {
        guard let svc = selectedService else { return nil }
        let mName = configBinding.wrappedValue.methodName
        return svc.methods.first(where: { $0.name == mName }) ?? svc.methods.first
    }

    var body: some View {
        VStack(spacing: 0) {
            targetToolbar
            Divider().overlay(PanelPalette.track)
            serviceMethodToolbar
            Divider().overlay(PanelPalette.track)

            if let err = controller.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PanelPalette.error)
                    Text(err).font(.system(size: 11)).foregroundStyle(PanelPalette.error).lineLimit(2)
                    Spacer()
                    WorkbenchAction("关闭", compact: true) { controller.errorMessage = nil }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(PanelPalette.error.opacity(0.08))
                Divider().overlay(PanelPalette.track)
            }

            VSplitView {
                requestPane.frame(minHeight: 160, idealHeight: 240)
                responsePane.frame(minHeight: 160, maxHeight: .infinity)
            }
        }
        .task {
            await tunnelBroker.refreshSSHProfiles()
            if let svcs = try? await workspace.store.serviceProfiles() {
                savedKubeProfiles = svcs.filter { $0.kind == .kubernetes }
            }
            controller.restoreInlineProtoIfNeeded(session: session)
        }
        .fileImporter(isPresented: $pickingProtoFile, allowedContentTypes: [.item]) { result in
            if case let .success(url) = result {
                controller.loadProtoFromFile(url, session: session)
            }
        }
        .sheet(isPresented: $pastingProtoSheet) {
            VStack(alignment: .leading, spacing: 10) {
                Text("粘贴或编辑 .proto 服务契约").font(.system(size: 14, weight: .semibold))
                APITextInput(text: $protoDraftText, label: ".proto 定义").frame(height: 280)
                WorkbenchFormActions {
                    WorkbenchAction("取消", shortcut: .cancelAction) { pastingProtoSheet = false }
                    WorkbenchAction("解析并加载", primary: true, shortcut: .defaultAction) {
                        do {
                            try controller.loadProtoSource(protoDraftText, fileName: "inline.proto", session: session)
                            pastingProtoSheet = false
                        } catch {
                            controller.errorMessage = error.localizedDescription
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 560)
            .background(PanelPalette.surface)
        }
    }

    private var targetToolbar: some View {
        HStack(spacing: 7) {
            WorkbenchTogglePill(title: "TLS (h2)", isOn: configBinding.useTLS)
            WorkbenchField(
                label: localized("gRPC 目标地址"),
                text: configBinding.target,
                placeholder: "127.0.0.1:50051 或 {{grpc_host}}:50051"
            )
            .font(.system(size: 12, design: .monospaced))

            WorkbenchAction(
                controller.reflecting ? "反射中…" : "反射加载服务 (Reflect)",
                systemImage: "antenna.radiowaves.left.and.right",
                compact: true
            ) {
                Task { await controller.reflectServer(session: session, library: library, store: workspace.store) }
            }
            .disabled(controller.reflecting || controller.invoking)

            WorkbenchAction("加载 .proto…", systemImage: "doc.badge.plus", compact: true) {
                pickingProtoFile = true
            }
            WorkbenchAction("粘贴 .proto", compact: true) {
                protoDraftText = configBinding.wrappedValue.protoSourceText ?? ""
                pastingProtoSheet = true
            }

            WorkbenchAction(
                controller.invoking ? "取消" : "调用",
                systemImage: controller.invoking ? "xmark" : "play.fill",
                primary: true,
                compact: true
            ) {
                if controller.invoking {
                    controller.cancelInvoke()
                } else if let svc = selectedService, let method = selectedMethod {
                    controller.startInvoke(service: svc, method: method, session: session, library: library, store: workspace.store)
                }
            }
            .disabled(!controller.invoking && (selectedService == nil || selectedMethod == nil))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    private var serviceMethodToolbar: some View {
        HStack(spacing: 8) {
            if controller.registry.services.isEmpty {
                Text("点击“反射加载服务 (Reflect)”从 gRPC Server Reflection 自动拉取方法，或加载本地 .proto 文件。")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelPalette.muted)
                Spacer()
            } else {
                Text("Service").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                WorkbenchDropdown(
                    localized("gRPC Service"),
                    selection: Binding(
                        get: { selectedService?.fullName ?? "" },
                        set: { newSvc in
                            configBinding.wrappedValue.serviceName = newSvc
                            if let svc = controller.registry.services.first(where: { $0.fullName == newSvc }),
                               let firstMethod = svc.methods.first {
                                configBinding.wrappedValue.methodName = firstMethod.name
                                configBinding.wrappedValue.payloadJSON = controller.registry.sampleJSON(forMessageType: firstMethod.inputType)
                            }
                        }
                    ),
                    choices: controller.registry.services.map { ($0.fullName, $0.fullName) }
                )
                .frame(maxWidth: 260)

                if let svc = selectedService {
                    Text("Method").font(.system(size: 11, weight: .medium)).foregroundStyle(PanelPalette.muted)
                    WorkbenchDropdown(
                        localized("gRPC Method"),
                        selection: Binding(
                            get: { selectedMethod?.name ?? "" },
                            set: { newMethod in
                                configBinding.wrappedValue.methodName = newMethod
                                if let m = svc.methods.first(where: { $0.name == newMethod }) {
                                    configBinding.wrappedValue.payloadJSON = controller.registry.sampleJSON(forMessageType: m.inputType)
                                }
                            }
                        ),
                        choices: svc.methods.map { ($0.name, "\($0.name) (\($0.streamingBadge))") }
                    )
                    .frame(maxWidth: 220)
                }

                if let method = selectedMethod {
                    Text(verbatim: method.streamingBadge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PanelPalette.accent.opacity(0.14), in: Capsule())
                        .foregroundStyle(PanelPalette.accent)

                    WorkbenchAction("生成骨架 JSON", compact: true) {
                        configBinding.wrappedValue.payloadJSON = controller.registry.sampleJSON(forMessageType: method.inputType)
                    }
                }
                Spacer()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(PanelPalette.raised.opacity(0.5))
    }

    private var requestPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                WorkbenchSegmentedTabs(selection: $requestTab, items: RequestPaneTab.allCases) { tab in
                    localized(tab.titleResource)
                }
                Spacer()
                if requestTab == .payload {
                    WorkbenchAction("格式化 JSON", compact: true) {
                        if let pretty = try? APIJSONFormatting.pretty(configBinding.wrappedValue.payloadJSON) {
                            configBinding.wrappedValue.payloadJSON = pretty
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            Divider().overlay(PanelPalette.track)

            switch requestTab {
            case .payload:
                APICodeEditor(text: configBinding.payloadJSON, syntax: .json, label: "gRPC JSON 负载").padding(6)
            case .metadata:
                ScrollView {
                    APIFieldRows(label: "gRPC Metadata 请求头", items: configBinding.metadata).padding(9)
                }
            case .assertions:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("SSH 隧道").fontWeight(.medium)
                            WorkbenchDropdown(
                                localized("SSH 隧道"),
                                selection: $session.request.sshProfileID,
                                choices: tunnelBroker.sshChoices(
                                    noneLabel: localized("直连（或继承环境隧道）"),
                                    currentID: session.request.sshProfileID,
                                    missingLabel: localized("绑定的 SSH 主机不存在")
                                )
                            )
                            WorkbenchTogglePill(title: "跳过 TLS 证书校验", isOn: $session.request.insecureSkipTLSVerify)
                        }
                        if session.request.sshProfileID == nil {
                            K8sTunnelProfileSection(kubeProfiles: savedKubeProfiles, target: $session.request.k8sTunnel)
                        }
                        APIRulesEditor(
                            assertions: $session.request.assertions,
                            extractions: $session.request.extractions,
                            crossStackAssertions: $session.request.crossStackAssertions
                        )
                    }
                    .padding(9)
                }
            }
        }
        .background(PanelPalette.listing)
    }

    private var responsePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("gRPC 响应").fontWeight(.semibold)
                if let res = controller.invokeResult {
                    let ok = (res.grpcStatus == 0)
                    Text(verbatim: "gRPC \(res.grpcStatus) \(GRPCInvokeResult.statusName(res.grpcStatus))")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background((ok ? PanelPalette.good : PanelPalette.error).opacity(0.15), in: Capsule())
                        .foregroundStyle(ok ? PanelPalette.good : PanelPalette.error)

                    if res.messagesJSON.count > 1 {
                        Text("流式消息 \(res.messagesJSON.count) 帧")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(PanelPalette.accent)
                    }
                    if res.routedViaTunnel {
                        Text("隧道转发").font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(PanelPalette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(PanelPalette.accent)
                    }
                    Text(verbatim: "\(res.elapsedMs) ms").font(.system(size: 11, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                }
                Spacer()
                WorkbenchSegmentedTabs(selection: $responseTab, items: ResponsePaneTab.allCases) { tab in
                    localized(tab.titleResource)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            Divider().overlay(PanelPalette.track)

            if let res = controller.invokeResult {
                switch responseTab {
                case .messages:
                    if !res.grpcMessage.isEmpty && res.grpcStatus != 0 {
                        Text(verbatim: "grpc-message: \(res.grpcMessage)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PanelPalette.error)
                            .padding(.horizontal, 9).padding(.top, 6)
                    }
                    APICodeEditor(text: .constant(res.combinedJSONText), syntax: .json, label: "gRPC 解码 JSON 响应", readOnly: true)
                        .padding(6)
                case .metadata:
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            Text("Initial Metadata (Headers)").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                            ForEach(Array(res.responseHeaders.enumerated()), id: \.offset) { _, kv in
                                Text(verbatim: "\(kv.0): \(kv.1)").textSelection(.enabled)
                            }
                            Divider().padding(.vertical, 4)
                            Text("Trailing Metadata (Trailers)").font(.system(size: 11, weight: .semibold)).foregroundStyle(PanelPalette.muted)
                            ForEach(Array(res.trailers.enumerated()), id: \.offset) { _, kv in
                                Text(verbatim: "\(kv.0): \(kv.1)").textSelection(.enabled)
                            }
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .checks:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            if controller.verdicts.isEmpty {
                                Text("尚未配置响应或 SQL/Redis 跨栈后置断言。").foregroundStyle(PanelPalette.muted)
                            }
                            APIVerdictList(verdicts: controller.verdicts)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Spacer()
                Text(controller.invoking ? "正在执行 HTTP/2 gRPC 调用…" : "反射或加载 .proto 后点击“调用”查看解码 JSON 与跨栈断言结果。")
                    .foregroundStyle(PanelPalette.muted).frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .background(PanelPalette.listing)
    }
}
