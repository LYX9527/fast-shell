import SwiftUI
import UniformTypeIdentifiers
import WorkbenchUI

struct RDPWorkbench: View {
    @Environment(\.locale) private var locale
    @Environment(\.workbenchToast) private var toasts

    private func localized(_ resource: LocalizedStringResource) -> String {
        WorkbenchLocalization.string(resource, locale: locale)
    }

    @ObservedObject var session: RDPSessionModel
    var detached = false
    @State private var password = ""
    @State private var rememberPassword = true

    var body: some View {
        VStack(spacing: 0) {
            if let profile = session.profile {
                toolbar(profile).zIndex(1)
                Divider().zIndex(1)
                if session.phase == .active {
                    if detached || !session.isFullScreen {
                        RDPDesktopView(currentFrame: session.currentDesktopFrame, send: session.send,
                                       clipboard: session.clipboard,
                                       scopeChanged: { session.desktopClipboardScope($0, detached: detached) },
                                       focusOnAttach: detached)
                            .clipped()
                            .onGeometryChange(for: CGSize.self, of: { $0.size }) { newSize in
                                session.notifyViewportResized(newSize)
                            }
                            .overlay {
                                if !session.hasDesktopImage {
                                    Label("等待远程画面…", systemImage: "display")
                                        .font(.callout).foregroundStyle(.white.opacity(0.72)).allowsHitTesting(false)
                                }
                            }
                    } else {
                        VStack(spacing: 12) {
                            Label("会话正在独立的全屏窗口中运行", systemImage: "macwindow")
                            WorkbenchAction("切换到全屏窗口", primary: true, action: session.showFullScreenWindow)
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if !detached {
                    login(profile)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if !detached { session.setVisible(true) } }
        .onDisappear { if !detached { session.setVisible(false); password = "" } }
        .onChange(of: session.profile?.id) { password = ""; rememberPassword = true }
        .task(id: session.profile) { if !detached { await session.refreshPasswordStatus() } }
    }

    private func toolbar(_ profile: RDPProfile) -> some View {
        HStack(spacing: 7) {
            if session.phase == .active {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 9) {
                        metrics
                        Text(profile.name).fontWeight(.semibold)
                        Text(profile.address).foregroundStyle(.secondary)
                        Text("TLS · NLA").foregroundStyle(.secondary)
                    }.fixedSize()
                    Text(profile.name).fontWeight(.semibold).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("\(profile.name) · \(profile.address) · TLS / NLA")
                if session.passwordSaveFailed {
                    Image(systemName: "exclamationmark.lock").foregroundStyle(PanelPalette.warning)
                        .help("已连接，但未能在本机加密保存密码。")
                        .accessibilityLabel("未能保存密码")
                }
                if detached || !session.isFullScreen {
                    screenshotMenu
                    resolutionMenu
                    clipboardMenu
                    WorkbenchMenuButton(label: localized("发送 Windows 按键"), items: {
                        [
                            WorkbenchPopupItem("Ctrl + Alt + Delete", icon: "keyboard") { session.shortcut(1) },
                            WorkbenchPopupItem(localized("Windows 键"), icon: "command") { session.shortcut(2) },
                            WorkbenchPopupItem("Windows + R", icon: "terminal") { session.shortcut(3) },
                            WorkbenchPopupItem("Alt + Tab", icon: "rectangle.on.rectangle") { session.shortcut(4) }
                        ]
                    }) {
                        Image(systemName: "keyboard")
                            .frame(width: 24, height: 24)
                            .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .fixedSize().help("发送 Windows 按键")
                }
                let fullScreenTitle = localized(session.isFullScreen ? "退出远程桌面全屏" : "远程桌面全屏")
                Button { session.toggleFullScreen() } label: {
                    Label(session.isFullScreen ? "退出全屏" : "全屏",
                          systemImage: session.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 4))
                }.fixedSize().help("\(fullScreenTitle)（⌃⌘F）").accessibilityLabel(fullScreenTitle)
                WorkbenchAction("断开", compact: true) { session.cancelConnection() }.fixedSize()
            } else {
                Label(profile.name, systemImage: "display").fontWeight(.semibold).lineLimit(1)
                Spacer()
            }
        }
        .font(.system(size: 11)).buttonStyle(.borderless)
        .foregroundStyle(PanelPalette.ink)
        .padding(.horizontal, 10).frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(PanelPalette.surface)
    }

    private var screenshotMenu: some View {
        WorkbenchMenuButton(label: localized("截屏存证"), items: {
            [
                WorkbenchPopupItem(localized("保存 PNG 截屏存证…"), icon: "camera.viewfinder") {
                    if let saved = session.saveScreenshotToDisk(locale: locale) {
                        toasts?.show(.init(
                            text: localized("已保存截屏：\(saved.lastPathComponent)"),
                            icon: "checkmark.circle"
                        ))
                    } else {
                        toasts?.show(.init(
                            text: localized("未能保存截屏，请等待远程画面就绪后重试。"),
                            icon: "exclamationmark.circle"
                        ))
                    }
                },
                WorkbenchPopupItem(localized("复制画面截图到剪贴板"), icon: "doc.on.clipboard") {
                    if session.copyScreenshotToClipboard() {
                        toasts?.show(.copied(localized("已复制远程桌面截图")))
                    } else {
                        toasts?.show(.init(
                            text: localized("当前暂无可复制的远程画面帧。"),
                            icon: "exclamationmark.circle"
                        ))
                    }
                }
            ]
        }) {
            Label("截屏存证", systemImage: "camera")
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!session.hasDesktopImage)
        .help(localized("将当前远程桌面画面保存为 PNG 或复制到剪贴板"))
    }

    private var resolutionMenu: some View {
        WorkbenchMenuButton(label: localized("分辨率"), items: {
            var items: [WorkbenchPopupItem] = [
                WorkbenchPopupItem(localized("自适应窗口分辨率 (DisplayControl)"), checked: session.autoFitResolution) {
                    session.autoFitResolution.toggle()
                },
                WorkbenchPopupItem("1280 × 720 (HD)", separator: true) { session.requestPresetResolution(width: 1280, height: 720) },
                WorkbenchPopupItem("1440 × 900") { session.requestPresetResolution(width: 1440, height: 900) },
                WorkbenchPopupItem("1920 × 1080 (FHD)") { session.requestPresetResolution(width: 1920, height: 1080) },
                WorkbenchPopupItem("2560 × 1440 (2K)") { session.requestPresetResolution(width: 2560, height: 1440) },
                WorkbenchPopupItem("3840 × 2160 (4K)") { session.requestPresetResolution(width: 3840, height: 2160) }
            ]
            for (idx, pct) in [UInt16(100), 125, 150, 200].enumerated() {
                items.append(WorkbenchPopupItem("\(localized("远程缩放比例")) \(pct)%", checked: session.remoteScalePercent == pct, separator: idx == 0) {
                    if let st = session.stats {
                        session.requestPresetResolution(width: st.width, height: st.height, scale: pct)
                    } else {
                        session.remoteScalePercent = pct
                    }
                })
            }
            return items
        }) {
            Label(session.autoFitResolution ? "自适应分辨率" : "分辨率", systemImage: "aspectratio")
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(session.autoFitResolution ? PanelPalette.selected : PanelPalette.action, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("动态调整远程 Windows 桌面分辨率（DisplayControl DVC）")
    }

    private var clipboardMenu: some View {
        WorkbenchMenuButton(label: localized("远程剪贴板"), items: {
            [
                WorkbenchPopupItem(localized("在 Windows 复制后，回到 Mac 直接粘贴。"), enabled: false) {},
                WorkbenchPopupItem(localized("在 Mac 复制后，在远程桌面按 ⌘V 或 Ctrl+V 粘贴。"), enabled: false) {},
                WorkbenchPopupItem(WorkbenchLocalization.string(session.clipboardStatus.caption), enabled: false, separator: true) {}
            ]
        }) {
            Image(systemName: session.clipboardStatus.icon)
                .frame(width: 24, height: 24)
                .background(PanelPalette.action, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .fixedSize().help(Text(session.clipboardStatus.caption))
    }

    private var metrics: some View {
        let stats = session.stats
        let resolution = stats.map { "\($0.width)×\($0.height)" } ?? "—"
        let fps = stats?.framesPerSecond.map(String.init) ?? "—"
        return HStack(spacing: 11) {
            Label(speed(stats?.receiveRate), systemImage: "arrow.down").help("下载速度")
                .accessibilityLabel("下载速度：\(speed(stats?.receiveRate))")
            Label(speed(stats?.sendRate), systemImage: "arrow.up").help("上传速度")
                .accessibilityLabel("上传速度：\(speed(stats?.sendRate))")
            Text("\(fps) FPS").help("本机每秒呈现的新画面帧数；画面静止时可为 0")
            Text(resolution).help("远程桌面分辨率")
        }.monospacedDigit().fixedSize()
    }

    private func speed(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        if bytes < 1_024 { return localized("\(bytes) B/s") }
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1)).locale(locale)
        if bytes >= 1_048_576 {
            return localized("\((Double(bytes) / 1_048_576).formatted(precision)) MiB/s")
        }
        return localized("\((Double(bytes) / 1_024).formatted(precision)) KiB/s")
    }

    private func login(_ profile: RDPProfile) -> some View {
        VStack(spacing: 13) {
            let checkingCertificate = session.phase == .confirmCertificate || session.phase == .certificate
            Image(systemName: checkingCertificate ? "exclamationmark.shield" : "display")
                .font(.system(size: 29)).foregroundStyle(.secondary)
            Text(session.phase.captionResource).font(.headline).multilineTextAlignment(.center)
            Text(verbatim: profile.endpoint).font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(.secondary).textSelection(.enabled)
            if session.phase == .confirmCertificate, let fingerprint = session.pendingFingerprint {
                certificateConfirmation(fingerprint, previous: profile.fingerprint)
            } else if session.phase.inProgress {
                ProgressView().controlSize(.small)
                WorkbenchAction("取消", shortcut: .cancelAction) { session.cancelConnection() }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text("连接分辨率预设")
                        .font(.caption)
                        .foregroundStyle(PanelPalette.muted)
                    WorkbenchSegmentedTabs(
                        selection: $session.preConnectPreset,
                        items: RDPSessionModel.PreConnectResolutionPreset.allCases.map {
                            ($0, localized($0.titleResource))
                        }
                    )
                }
                .frame(maxWidth: 320)
                WorkbenchField(label: localized("Windows 密码"), text: $password,
                               placeholder: localized(session.hasSavedPassword ? "已保存密码，留空沿用" : "Windows 密码"),
                               secure: true, autofocus: true, onSubmit: connect)
                    .frame(maxWidth: 280)
                if !password.isEmpty || !session.hasSavedPassword {
                    WorkbenchTogglePill("登录成功后在本机加密保存密码", isOn: $rememberPassword)
                }
                WorkbenchAction(session.phase == .ready ? "连接" : "重新连接", primary: true, action: connect)
                    .disabled((password.isEmpty && !session.hasSavedPassword) || session.isRetiring)
                if session.phase == .certificate {
                    Text(profile.trustMode == .strictCA
                         ? "请检查证书链、有效期和主机名/IP。使用私有 CA 时，可在连接的高级设置中导入。"
                         : "无法读取或验证服务器提供的证书。请向服务器管理员确认 RDP 证书配置。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                } else {
                    Text(session.hasSavedPassword ? "可在连接编辑器中复制或移除已保存的密码。" : "只有成功登录后才会保存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20).frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func certificateConfirmation(_ fingerprint: String, previous: String?) -> some View {
        VStack(spacing: 10) {
            Text(previous == nil
                 ? "此连接尚未信任任何证书。请通过独立的可信渠道向管理员核对 SHA-256 指纹。"
                 : "服务器证书与已保存的证书不同。若未预期换证，请取消，并向管理员核实。")
                .font(.callout).multilineTextAlignment(.center)
            if let previous { fingerprintText(previous, title: "已保存的 SHA-256 指纹") }
            fingerprintText(fingerprint, title: "服务器当前的 SHA-256 指纹")
            Text("核对一致后再信任。确认前不会发送 Windows 帐号或密码。")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                WorkbenchAction("取消连接", shortcut: .cancelAction) { session.cancelConnection() }
                WorkbenchAction(session.isSavingTrust ? "正在保存…" : "已核对，信任并连接", primary: true) {
                    session.trustCertificate()
                }.disabled(session.isSavingTrust)
            }
        }
    }

    private func fingerprintText(_ fingerprint: String, title: LocalizedStringResource) -> some View {
        let characters = Array(fingerprint.uppercased())
        let bytes = stride(from: 0, to: characters.count, by: 2).map { String(characters[$0 ..< $0 + 2]) }
        let display = bytes.prefix(16).joined(separator: ":") + "\n" + bytes.dropFirst(16).joined(separator: ":")
        return VStack(spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: display).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func connect() {
        guard (!password.isEmpty || session.hasSavedPassword), !session.isRetiring else { return }
        if session.connect(password: password, remember: rememberPassword) { password = "" }
    }
}
