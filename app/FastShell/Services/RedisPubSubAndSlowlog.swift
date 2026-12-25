import AppKit
import Combine
import Foundation
import SwiftUI
import WorkbenchUI

struct RedisPubSubMessage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let channel: String
    let pattern: String?
    let payload: Data
    let receivedAt: Date

    var payloadPreview: String {
        if let utf8 = String(data: payload, encoding: .utf8) {
            return utf8
        }
        return "Base64: " + payload.base64EncodedString()
    }
}

struct RedisSlowlogEntry: Identifiable, Equatable, Sendable {
    let id: Int64
    let timestamp: Date
    let durationMicros: Int64
    let commandText: String
    let clientAddr: String
    let clientName: String

    var durationMsString: String {
        String(format: "%.2f ms", Double(durationMicros) / 1000.0)
    }
}

/// Multi-frame RESP2 streaming decoder for dedicated Pub/Sub subscriber connections.
struct RedisMultiFrameRESPDecoder {
    private var buffer = Data()

    mutating func append(_ chunk: Data) throws -> [RedisReply] {
        guard buffer.count + chunk.count <= 4 * 1024 * 1024 else {
            throw RedisFailure.limit
        }
        buffer.append(chunk)
        var replies: [RedisReply] = []
        while !buffer.isEmpty {
            guard let (reply, consumed) = try parseOne(from: buffer[...]) else {
                break
            }
            replies.append(reply)
            buffer.removeFirst(consumed)
        }
        return replies
    }

    private func parseOne(from slice: Data.SubSequence) throws -> (RedisReply, Int)? {
        guard let first = slice.first else { return nil }
        guard let cr = slice.dropFirst().firstIndex(of: 13) else { return nil }
        let lfIndex = slice.index(after: cr)
        guard lfIndex < slice.endIndex, slice[lfIndex] == 10 else { return nil }
        let lineBytes = Data(slice[slice.index(after: slice.startIndex)..<cr])
        let headerLen = slice.distance(from: slice.startIndex, to: slice.index(after: lfIndex))

        switch first {
        case 43: // '+'
            return (.simple(lineBytes), headerLen)
        case 45: // '-'
            return (.error(lineBytes), headerLen)
        case 58: // ':'
            guard let val = Int64(String(decoding: lineBytes, as: UTF8.self)) else { throw RedisFailure.malformed }
            return (.integer(val), headerLen)
        case 36: // '$'
            guard let count = Int(String(decoding: lineBytes, as: UTF8.self)) else { throw RedisFailure.malformed }
            if count == -1 { return (.bulk(nil), headerLen) }
            guard count >= 0, count <= RedisLimits.frame else { throw RedisFailure.limit }
            let needed = headerLen + count + 2
            guard slice.count >= needed else { return nil }
            let bodyStart = slice.index(slice.startIndex, offsetBy: headerLen)
            let bodyEnd = slice.index(bodyStart, offsetBy: count)
            return (.bulk(Data(slice[bodyStart..<bodyEnd])), needed)
        case 42: // '*'
            guard let count = Int(String(decoding: lineBytes, as: UTF8.self)) else { throw RedisFailure.malformed }
            if count == -1 { return (.array(nil), headerLen) }
            guard count >= 0, count <= 128 else { throw RedisFailure.limit }
            var offset = headerLen
            var items: [RedisReply] = []
            items.reserveCapacity(count)
            for _ in 0..<count {
                let subStart = slice.index(slice.startIndex, offsetBy: offset)
                guard let (child, used) = try parseOne(from: slice[subStart...]) else {
                    return nil
                }
                items.append(child)
                offset += used
            }
            return (.array(items), offset)
        default:
            throw RedisFailure.malformed
        }
    }
}

@MainActor
final class RedisPubSubController: ObservableObject {
    @Published private(set) var subscribing = false
    @Published private(set) var activeFilter = ""
    @Published private(set) var isPattern = false
    @Published private(set) var messages: [RedisPubSubMessage] = []
    @Published private(set) var statusError: String?
    @Published var paused = false

    private var streamTask: Task<Void, Never>?
    private var channelRef: ServiceChannel?
    private var tunnelLease: SSHTunnelBroker.Lease?

    deinit {
        streamTask?.cancel()
        channelRef?.cancel()
        tunnelLease?.release()
    }

    func start(profile: ServiceProfile, password: String?, channelOrPattern: String, patternMode: Bool) {
        stop()
        let target = channelOrPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            statusError = WorkbenchLocalization.string("请输入要订阅的频道名称或通配模式（如 events:*）。")
            return
        }
        statusError = nil
        subscribing = true
        activeFilter = target
        isPattern = patternMode

        streamTask = Task { [weak self] in
            guard let self else { return }
            var resolvedHost = profile.effectiveConnectHost
            var resolvedPort = profile.effectiveConnectPort
            var tlsSNI = profile.effectiveTLSServerName
            var lease: SSHTunnelBroker.Lease?

            do {
                if resolvedHost == profile.host && resolvedPort == profile.port,
                   let sshID = profile.sshProfileID {
                    let acquired = try await SSHTunnelBroker.shared.acquire(
                        sshProfileID: sshID,
                        remoteHost: profile.host,
                        remotePort: profile.port,
                        label: "Redis Pub/Sub \(profile.name)",
                        ownerID: profile.id
                    )
                    lease = acquired
                    resolvedHost = "127.0.0.1"
                    resolvedPort = acquired.localPort
                    tlsSNI = profile.host
                }

                // If Sentinel mode, resolve master first before opening Pub/Sub channel
                if profile.redis?.topology == .sentinel {
                    let masterName = (profile.redis?.sentinelMasterName ?? "mymaster").trimmingCharacters(in: .whitespacesAndNewlines)
                    let sentinelChan = ServiceChannel(
                        host: resolvedHost,
                        port: resolvedPort,
                        transport: profile.transport,
                        webSocketPath: profile.webSocketPath,
                        caPEM: profile.caPEM,
                        tlsServerName: tlsSNI
                    )
                    defer { sentinelChan.cancel() }
                    try await sentinelChan.connect()
                    if let password, !password.isEmpty {
                        var sentinelAuth = redisArgs("AUTH")
                        if !profile.user.isEmpty { sentinelAuth += redisArgs(profile.user) }
                        sentinelAuth += redisArgs(password)
                        try await sentinelChan.send(RedisRESPDecoder.request(sentinelAuth))
                        _ = try? await sentinelChan.receive(timeout: .seconds(4))
                    }
                    try await sentinelChan.send(RedisRESPDecoder.request(redisArgs("SENTINEL", "get-master-addr-by-name", masterName)))
                    let chunk = try await sentinelChan.receive(timeout: .seconds(5))
                    var dec = RedisRESPDecoder()
                    if let rep = try dec.feed(chunk), let els = rep.elements, els.count >= 2,
                       let mHostBytes = els[0].bytes, let mPortBytes = els[1].bytes,
                       let mPort = UInt16(String(decoding: mPortBytes, as: UTF8.self)) {
                        let mHost = String(decoding: mHostBytes, as: UTF8.self)
                        lease?.release()
                        lease = nil
                        if let sshID = profile.sshProfileID {
                            let mLease = try await SSHTunnelBroker.shared.acquire(
                                sshProfileID: sshID,
                                remoteHost: mHost,
                                remotePort: mPort,
                                label: "Redis Master Pub/Sub \(profile.name)",
                                ownerID: profile.id
                            )
                            lease = mLease
                            resolvedHost = "127.0.0.1"
                            resolvedPort = mLease.localPort
                            tlsSNI = mHost
                        } else {
                            resolvedHost = mHost
                            resolvedPort = mPort
                            tlsSNI = nil
                        }
                    }
                }

                self.tunnelLease = lease
                let channel = ServiceChannel(
                    host: resolvedHost,
                    port: resolvedPort,
                    transport: profile.transport,
                    webSocketPath: profile.webSocketPath,
                    caPEM: profile.caPEM,
                    tlsServerName: tlsSNI
                )
                self.channelRef = channel
                try await channel.connect()

                var decoder = RedisMultiFrameRESPDecoder()
                if let password, !password.isEmpty {
                    var authArgs = redisArgs("AUTH")
                    if !profile.user.isEmpty { authArgs += redisArgs(profile.user) }
                    authArgs += redisArgs(password)
                    try await channel.send(RedisRESPDecoder.request(authArgs))
                    let authChunk = try await channel.receive(timeout: .seconds(6))
                    let authReplies = try decoder.append(authChunk)
                    if let first = authReplies.first, case .error = first {
                        throw RedisFailure.auth
                    }
                }

                let subCmd = patternMode ? "PSUBSCRIBE" : "SUBSCRIBE"
                try await channel.send(RedisRESPDecoder.request(redisArgs(subCmd, target)))

                while !Task.isCancelled {
                    do {
                        let chunk = try await channel.receive(timeout: .seconds(86_400))
                        if chunk.isEmpty { break }
                        let frames = try decoder.append(chunk)
                        for frame in frames {
                            self.consumeFrame(frame)
                        }
                    } catch ServiceChannelError.timeout {
                        break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                self.statusError = error.localizedDescription
            }
            self.subscribing = false
        }
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        channelRef?.cancel()
        channelRef = nil
        tunnelLease?.release()
        tunnelLease = nil
        subscribing = false
    }

    func clearMessages() {
        messages.removeAll()
    }

    private func consumeFrame(_ frame: RedisReply) {
        guard !paused, let elements = frame.elements, elements.count >= 3,
              let kindBytes = elements[0].bytes else { return }
        let kind = String(decoding: kindBytes, as: UTF8.self).lowercased()
        if kind == "message", let chanBytes = elements[1].bytes {
            let payload = elements[2].bytes ?? Data()
            appendMessage(RedisPubSubMessage(
                channel: String(decoding: chanBytes, as: UTF8.self),
                pattern: nil,
                payload: payload,
                receivedAt: Date()
            ))
        } else if kind == "pmessage", elements.count >= 4,
                  let patBytes = elements[1].bytes, let chanBytes = elements[2].bytes {
            let payload = elements[3].bytes ?? Data()
            appendMessage(RedisPubSubMessage(
                channel: String(decoding: chanBytes, as: UTF8.self),
                pattern: String(decoding: patBytes, as: UTF8.self),
                payload: payload,
                receivedAt: Date()
            ))
        }
    }

    private func appendMessage(_ msg: RedisPubSubMessage) {
        messages.insert(msg, at: 0)
        if messages.count > 300 {
            messages.removeLast(messages.count - 300)
        }
    }
}

struct RedisPubSubSection: View {
    @Environment(\.locale) private var locale
    let session: RedisWorkbenchSession
    @ObservedObject var controller: RedisPubSubController

    @State private var subscribeTarget = "*"
    @State private var usePattern = true
    @State private var publishChannel = ""
    @State private var publishPayload = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Pub/Sub 实时订阅（独立副连接，不阻塞键值浏览）")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if controller.subscribing {
                    Label("订阅中：\(controller.activeFilter)", systemImage: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11))
                        .foregroundStyle(PanelPalette.good)
                }
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("频道或模式", locale: locale),
                    text: $subscribeTarget,
                    placeholder: "order.* / chat:room1"
                )
                WorkbenchTogglePill("PSUBSCRIBE 通配模式", isOn: $usePattern)
                    .disabled(controller.subscribing)
                if controller.subscribing {
                    WorkbenchAction(controller.paused ? "继续显示" : "暂停显示", compact: true) {
                        controller.paused.toggle()
                    }
                    WorkbenchAction("停止订阅", compact: true) {
                        controller.stop()
                    }
                } else {
                    WorkbenchAction("开始订阅", primary: true, compact: true) {
                        if let profile = session.profile {
                            controller.start(
                                profile: profile,
                                password: session.activeCredentialForSecondaryChannel,
                                channelOrPattern: subscribeTarget,
                                patternMode: usePattern
                            )
                        }
                    }
                    .disabled(session.profile == nil)
                }
                WorkbenchAction("清空 (\(controller.messages.count))", compact: true) {
                    controller.clearMessages()
                }
                .disabled(controller.messages.isEmpty)
            }

            if let err = controller.statusError {
                Text(verbatim: err).font(.system(size: 11.5)).foregroundStyle(PanelPalette.error)
            }

            HStack(spacing: 8) {
                WorkbenchField(
                    label: WorkbenchLocalization.string("发布目标频道", locale: locale),
                    text: $publishChannel,
                    placeholder: "events:test"
                )
                .frame(width: 190)
                WorkbenchField(
                    label: WorkbenchLocalization.string("发布消息内容", locale: locale),
                    text: $publishPayload,
                    placeholder: "{\"event\":\"ping\"}"
                )
                WorkbenchAction("PUBLISH 发送", compact: true) {
                    let ch = publishChannel.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !ch.isEmpty else { return }
                    Task { await session.publishMessage(channel: ch, message: publishPayload) }
                }
                .disabled(session.busy || publishChannel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if controller.messages.isEmpty {
                Text(controller.subscribing ? "正在等待频道推送消息…" : "点击「开始订阅」建立独立副连接并实时接收 Redis Pub/Sub 消息。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(controller.messages) { msg in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(verbatim: msg.channel)
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                    if let pat = msg.pattern {
                                        Text(verbatim: "(\(pat))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(PanelPalette.muted)
                                    }
                                    Spacer()
                                    Text(msg.receivedAt.formatted(date: .omitted, time: .standard))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(PanelPalette.muted)
                                    WorkbenchAction("复制", compact: true) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(msg.payloadPreview, forType: .string)
                                    }
                                }
                                Text(verbatim: msg.payloadPreview)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(height: 280)
            }
        }
        .padding(10)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
        .onDisappear { controller.stop() }
    }
}

struct RedisSlowlogSection: View {
    let session: RedisWorkbenchSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Slowlog 慢查询日志")
                    .font(.system(size: 13, weight: .semibold))
                Text("共 \(session.slowlogEntries.count) 条")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PanelPalette.muted)
                Spacer()
                WorkbenchAction("刷新慢日志", primary: true, compact: true) {
                    Task { await session.refreshSlowlog() }
                }
                .disabled(session.busy)
                WorkbenchAction("清空慢日志 (SLOWLOG RESET)", compact: true) {
                    Task { await session.resetSlowlog() }
                }
                .disabled(session.busy || session.slowlogEntries.isEmpty)
            }

            if session.slowlogEntries.isEmpty {
                Text("当前没有记录到 Redis 慢查询（或点击「刷新慢日志」读取最近 128 条）。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PanelPalette.muted)
                    .padding(.vertical, 14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(session.slowlogEntries) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(item.id)")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                    Text(verbatim: item.durationMsString)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(item.durationMicros >= 10_000 ? PanelPalette.error : PanelPalette.warning)
                                    if !item.clientAddr.isEmpty {
                                        Text(verbatim: item.clientName.isEmpty ? item.clientAddr : "\(item.clientName) (\(item.clientAddr))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(PanelPalette.muted)
                                    }
                                    Spacer()
                                    Text(item.timestamp.formatted(date: .abbreviated, time: .standard))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(PanelPalette.muted)
                                }
                                Text(verbatim: item.commandText)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(PanelPalette.ink)
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(height: 280)
            }
        }
        .padding(10)
        .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 6))
        .task {
            if session.slowlogEntries.isEmpty {
                await session.refreshSlowlog()
            }
        }
    }
}
