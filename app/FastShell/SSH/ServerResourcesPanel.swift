import Foundation
import SwiftUI

@MainActor
struct ServerResourcesPanel: View {
    @ObservedObject var model: WorkspaceModel
    let session: UInt64
    let hostName: String
    let visible: Bool

    let sampler: ResourceSampler
    @Environment(\.locale) private var locale
    @State private var windowActive = false
    @State private var activeTab: ServerOpsTab = .overview
    @State private var showingDeepOpsDrawer = false
    @State var presentation = UUID()

    var connected: Bool { model.hasRemoteSession(session) }
    var enabled: Bool { model.metricsEnabled(for: session) }
    private var isProd: Bool {
        guard let profile = model.tabs.first(where: { $0.id == session })?.profile else { return false }
        return EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID) == .prod
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if connected {
                serverFacts(sampler.facts)
                PanelRule().padding(.vertical, 3)
            }
            HStack(spacing: 4) {
                Text("主机运维与监控").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if connected {
                    WorkbenchAction("展开运维中心", svgIcon: "maximize-2", compact: true) { showingDeepOpsDrawer = true }
                        .help("打开 Systemd 服务、Journalctl、Crontab 与防火墙端口暴露面矩阵")
                }
                if connected && activeTab == .overview {
                    if sampler.started {
                        PanelIconButton("arrow.clockwise", "刷新资源") { sampler.refresh(model, session) }
                            .disabled(!sampler.canRequest || sampler.refreshQueued || sampler.sampling)
                    }
                    if enabled {
                        PanelIconButton("pause.fill", "暂停采集") { model.setMetrics(false, for: session) }
                    } else {
                        PanelIconButton("play.fill", "继续采集") { model.setMetrics(true, for: session) }
                            .disabled(!visible || !windowActive)
                    }
                }
            }
            if connected {
                WorkbenchSegmentedTabs(
                    selection: $activeTab,
                    items: ServerOpsTab.allCases.map { ($0, WorkbenchLocalization.string($0.title, locale: locale)) }
                )
            }
            HStack(spacing: 6) {
                Text(verbatim: hostName).lineLimit(1).truncationMode(.middle).help(hostName)
                Spacer(minLength: 0)
                if connected && activeTab == .overview && !enabled { Text("已暂停").fixedSize() }
            }.font(.system(size: 10)).foregroundStyle(PanelPalette.muted)

            if connected {
                switch activeTab {
                case .overview:
                    let current = sampler.current
                    meter("CPU", fraction: current?.cpuLoad ?? 0,
                          detail: Text(current?.cpuLoad ?? 0, format: .percent.precision(.fractionLength(0))))
                    if let load = current?.loadAverage {
                        HStack {
                            Text("负载 (1m / 5m / 15m)").font(.system(size: 11))
                            Spacer(minLength: 4)
                            Text(verbatim: String(format: "%.2f / %.2f / %.2f", load.one, load.five, load.fifteen))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                        }
                    }
                    capacityMeter("内存", current?.memory)
                    if let swap = current?.swap {
                        capacityMeter("Swap", swap)
                    }
                    if let mounts = current?.mounts, !mounts.isEmpty {
                        ForEach(mounts.prefix(6)) { mount in
                            capacityMeter(LocalizedStringKey("磁盘 \(mount.mountpoint)"), mount.capacity)
                        }
                    } else {
                        capacityMeter("磁盘 /", current?.disk)
                    }
                    PanelRule()
                    network(current)
                    if let updated = sampler.updated {
                        Text("最后更新 \(updated, format: Date.FormatStyle(date: .abbreviated, time: .standard))")
                            .font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                            .monospacedDigit()
                    }
                case .processes:
                    ServerProcessesPanel(model: model, session: session, isProd: isProd)
                case .ports:
                    ServerListeningPortsPanel(model: model, session: session)
                }
            }
        }
        .foregroundStyle(PanelPalette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .overlay(alignment: .top) { PanelRule() }
        .background(PanelWindowProbe { _, active in
            windowActive = active
            reconcile()
        })
        .onAppear { sampler.presentation = presentation; reconcile() }
        .onDisappear {
            guard sampler.presentation == presentation else { return }
            sampler.presentation = nil
            sampler.update(model, session, connected: connected, allowed: false, automatic: enabled)
        }
        .onChange(of: visible) { reconcile() }
        .onChange(of: enabled) { reconcile() }
        .onChange(of: connected) { reconcile() }
        .sheet(isPresented: $showingDeepOpsDrawer) {
            ServerDeepOpsDrawer(model: model, session: session, hostName: hostName, isProd: isProd)
        }
        .accessibilityElement(children: .contain)
    }

    func reconcile() {
        guard sampler.presentation == presentation else { return }
        sampler.update(model, session, connected: connected, allowed: visible && windowActive, automatic: enabled)
    }

    private func serverFacts(_ facts: ServerFacts?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("系统信息").font(.system(size: 11, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                fact("操作系统", facts?.os)
                fact("内核", facts?.kernel)
                fact("OpenSSL", facts?.openssl)
                fact("主机名", facts?.hostname)
                fact("架构", facts?.architecture)
                fact("逻辑 CPU", facts?.logicalCPUs.map(String.init))
            }.font(.system(size: 10))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fact(_ name: LocalizedStringKey, _ value: String?) -> some View {
        GridRow {
            Text(name).fixedSize().foregroundStyle(PanelPalette.muted)
            Text(verbatim: value ?? "—").lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(value.map { Text(verbatim: $0) } ?? Text("服务器未报告此项"))
        }.accessibilityElement(children: .combine)
    }

    private func meter(_ name: LocalizedStringKey, fraction: Double?, detail: Text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(name).fixedSize()
                Spacer(minLength: 0)
                detail.monospacedDigit().foregroundStyle(PanelPalette.muted)
            }
            GeometryReader { geometry in
                Capsule().fill(PanelPalette.track)
                    .overlay(alignment: .leading) {
                        if let fraction {
                            Capsule().fill(PanelPalette.accent)
                                .frame(width: geometry.size.width * min(1, max(0, fraction)))
                        }
                    }
            }.frame(height: 3).accessibilityHidden(true)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name)).accessibilityValue(detail)
    }

    private func capacityMeter(_ name: LocalizedStringKey, _ size: ResourceFrame.Capacity?) -> some View {
        let decimal = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let fraction = size?.fraction ?? 0
        let detail: Text
        if let size {
            let used = Double(size.used) / 1_048_576
            let total = Double(size.total) / 1_048_576
            detail = Text("\(used, format: decimal) / \(total, format: decimal) GiB  \(fraction, format: percent)")
        } else {
            detail = Text("0 GiB  \(fraction, format: percent)")
        }
        return meter(name, fraction: size?.fraction, detail: detail)
    }

    func network(_ current: ResourceFrame?) -> some View {
        let rate = current?.rate ?? (rx: 0, tx: 0)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text("网络")
                Spacer(minLength: 0)
                if let interface = current?.networkInterface {
                    Text(verbatim: interface).monospaced().foregroundStyle(PanelPalette.muted)
                        .accessibilityLabel("自动选用网卡 \(interface)")
                }
            }
            HStack(spacing: 12) {
                Label("上行 \(Self.rateText(rate.tx))", systemImage: "arrow.up")
                Label("下行 \(Self.rateText(rate.rx))", systemImage: "arrow.down")
            }.monospacedDigit().foregroundStyle(PanelPalette.muted)
        }.font(.system(size: 11))
    }

    private static func rateText(_ bytesPerSecond: Double) -> Text {
        let decimal = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        if bytesPerSecond >= 1_048_576 { return Text("\(bytesPerSecond / 1_048_576, format: decimal) MiB/s") }
        if bytesPerSecond >= 1024 { return Text("\(bytesPerSecond / 1024, format: decimal) KiB/s") }
        return Text("\(bytesPerSecond, format: .number.precision(.fractionLength(0))) B/s")
    }
}
