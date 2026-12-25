import FastShellCore
import Foundation
import Observation
import Darwin

@MainActor @Observable
final class ResourceSampler {
    @ObservationIgnored var presentation: UUID?
    private(set) var started = false
    private(set) var sampling = false
    private(set) var refreshQueued = false
    private(set) var current: ResourceFrame?
    private(set) var updated: Date?
    private(set) var facts: ServerFacts?
    private(set) var failure: String?
    var allowed = false
    var automatic = false
    var request: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var earliest: ContinuousClock.Instant?
    private var retryAfter: ContinuousClock.Instant?
    private var resumedAfter: ContinuousClock.Instant?
    private var lastSample: ContinuousClock.Instant?
    private var factsRequest: Task<Void, Never>?
    private var factsTimer: Task<Void, Never>?
    private var factsAfter: ContinuousClock.Instant?
    private var factsAttempts = 0
    private var cpuBaseline: (counters: [UInt64], uptime: Double?)?
    private var networkActivity = NetworkActivity()
    private let interval: Duration
    private let factsInterval: Duration
    private let fetchFacts: @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8]
    private let fetch: @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8]

    init(interval: Duration = .milliseconds(5050), factsInterval: Duration = .seconds(61),
         fetchFacts: @escaping @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8] = {
             try await $0.sshTool($1, operation: 8)
         }, fetch: @escaping @MainActor (WorkspaceModel, UInt64) async throws -> [UInt8] = {
             try await $0.sshTool($1, operation: 0)
         }) {
        self.interval = interval
        self.factsInterval = factsInterval
        self.fetchFacts = fetchFacts
        self.fetch = fetch
    }

    var canRequest: Bool { allowed && started && request == nil }

    // Facts have their own admission clock and do not depend on live metrics being enabled.
    // A failed snapshot may retry twice, never once per visibility change.
    private func scheduleFacts(_ model: WorkspaceModel, _ session: UInt64) {
        guard allowed, model.hasRemoteSession(session), facts == nil, factsAttempts < 3,
              factsRequest == nil, factsTimer == nil else { return }
        if let deadline = factsAfter, deadline > .now {
            factsTimer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.factsTimer = nil
                self.scheduleFacts(model, session)
            }
            return
        }
        factsRequest = Task { [weak self] in
            guard let self else { return }
            defer {
                self.factsRequest = nil
                self.scheduleFacts(model, session)
            }
            guard !Task.isCancelled, self.allowed, model.hasRemoteSession(session) else { return }
            self.factsAttempts += 1
            self.factsAfter = ContinuousClock.now.advanced(by: self.factsInterval)
            guard let bytes = try? await self.fetchFacts(model, session), !Task.isCancelled,
                  model.hasRemoteSession(session) else { return }
            self.facts = ServerFacts(bytes: Data(bytes))
        }
    }

    func stop() {
        allowed = false
        automatic = false
        timer?.cancel()
        timer = nil
        factsTimer?.cancel()
        factsTimer = nil
        request?.cancel()
        factsRequest?.cancel()
        refreshQueued = false
        sampling = false
        started = false
        current = nil
        updated = nil
        failure = nil
        facts = nil
        factsAttempts = 0
        factsAfter = nil
        earliest = nil
        retryAfter = nil
        resumedAfter = nil
        lastSample = nil
        resetBaselines()
    }

    func update(_ model: WorkspaceModel, _ session: UInt64, connected: Bool, allowed: Bool, automatic: Bool) {
        guard connected else { stop(); return }
        if self.allowed != allowed || self.automatic != automatic {
            // Browsing away stops future polling, not the outstanding bounded probe. Its result
            // can still populate this session's cache; revisiting doesn't produce a burst.
            if allowed, !self.allowed, started {
                resumedAfter = ContinuousClock.now.advanced(by: interval)
            }
            timer?.cancel()
            timer = nil
            if !allowed {
                refreshQueued = false
                factsTimer?.cancel()
                factsTimer = nil
            }
            self.allowed = allowed
            self.automatic = automatic
        }
        if automatic { started = true }
        schedule(model, session)
        scheduleFacts(model, session)
    }

    func refresh(_ model: WorkspaceModel, _ session: UInt64) {
        guard canRequest else { return }
        refreshQueued = true
        retryAfter = nil
        timer?.cancel()
        timer = nil
        schedule(model, session)
    }

    private func resetBaselines() {
        cpuBaseline = nil
        networkActivity.reset()
    }

    private func schedule(_ model: WorkspaceModel, _ session: UInt64) {
        guard allowed, model.hasRemoteSession(session), automatic || refreshQueued, timer == nil, request == nil else { return }
        let deadline = max(earliest ?? .now, retryAfter ?? .now, refreshQueued ? .now : (resumedAfter ?? .now))
        if deadline > .now {
            timer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.timer = nil
                self.schedule(model, session)
            }
            return
        }
        let manualRefresh = refreshQueued
        refreshQueued = false
        sampling = true
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                self.request = nil
                self.sampling = false
                self.schedule(model, session)
            }
            do {
                try Task.checkCancellation()
                guard self.allowed, self.automatic || manualRefresh, model.hasRemoteSession(session) else { return }
                // Leave a small margin for the core's independent five-second admission clock.
                self.earliest = ContinuousClock.now.advanced(by: self.interval)
                let bytes = try await self.fetch(model, session)
                try Task.checkCancellation()
                guard model.hasRemoteSession(session) else { return }
                try self.accept(ResourceFrame(bytes), sampledAt: Date())
            } catch is CancellationError {
                // Cancellation invalidates the epoch, not the last successful sample.
            } catch let error as WorkspaceModel.ToolFailure where error.admissionStatus == FS_BUSY {
                guard !Task.isCancelled, self.allowed, model.hasRemoteSession(session) else { return }
                // The native slot may still be draining or inside its rate limit.
                // No sample was taken; leave the last good baseline and retry soon.
                self.earliest = ContinuousClock.now.advanced(by: .milliseconds(600))
                self.retryAfter = nil
                self.refreshQueued = manualRefresh
            } catch {
                guard !Task.isCancelled, model.hasRemoteSession(session) else { return }
                self.failure = error.localizedDescription
                self.resetBaselines()
                self.retryAfter = ContinuousClock.now.advanced(by: .seconds(10))
            }
        }
    }

    func accept(_ input: ResourceFrame, sampledAt: Date) {
        let instant = ContinuousClock.now
        if let lastSample, lastSample.duration(to: instant) > .seconds(25) { resetBaselines() }
        lastSample = instant
        var frame = input
        if let cpu = frame.cpu, let previous = cpuBaseline,
           !(frame.uptime.flatMap { now in previous.uptime.map { now < $0 } } ?? false) {
            frame.cpuLoad = ResourceFrame.load(cpu, since: previous.counters)
        }
        cpuBaseline = frame.cpu.map { ($0, frame.uptime) }

        let network = networkActivity.sample(frame.interfaces, uptime: frame.uptime, preferred: frame.preferredInterface)
        frame.networkInterface = network.interface
        frame.rate = network.rate
        current = frame.fillingMissingReadings(from: current)
        updated = sampledAt
        failure = nil
        retryAfter = nil
    }
}

struct ResourceFrame {
    struct Capacity {
        let used: UInt64
        let total: UInt64
        var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
    }
    struct LoadAverage: Equatable, Sendable {
        let one: Double
        let five: Double
        let fifteen: Double
    }
    struct MountCapacity: Identifiable, Sendable {
        var id: String { mountpoint }
        let mountpoint: String
        let fsType: String
        let capacity: Capacity
    }
    var cpu: [UInt64]?
    var loadAverage: LoadAverage?
    var memory: Capacity?
    var swap: Capacity?
    var disk: Capacity?
    var mounts: [MountCapacity] = []
    var uptime: Double?
    var interfaces: [String: NetworkActivity.Counters] = [:]
    var preferredInterface: String?
    var networkInterface: String?
    var cpuLoad: Double?
    var rate: NetworkActivity.Rate?

    init(_ bytes: [UInt8]) throws {
        guard bytes.count <= 32 * 1024, let text = String(bytes: bytes, encoding: .utf8) else {
            throw PanelProblem(WorkbenchLocalization.string("资源响应无效或超出大小上限。"))
        }
        for row in text.split(separator: "\n") {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            switch fields[0] {
            case "cpu" where fields.count == 9:
                let counters = fields.dropFirst().compactMap { UInt64($0) }
                if counters.count == 8 { cpu = counters }
            case "load" where fields.count == 4:
                if let m1 = Double(fields[1]), let m5 = Double(fields[2]), let m15 = Double(fields[3]),
                   m1.isFinite, m5.isFinite, m15.isFinite {
                    loadAverage = LoadAverage(one: m1, five: m5, fifteen: m15)
                }
            case "mem", "disk":
                guard fields.count == 3, let used = UInt64(fields[1]), let total = UInt64(fields[2]),
                      total > 0, used <= total else { continue }
                if fields[0] == "mem" { memory = Capacity(used: used, total: total) }
                else { disk = Capacity(used: used, total: total) }
            case "swap" where fields.count == 3:
                if let used = UInt64(fields[1]), let total = UInt64(fields[2]), total > 0, used <= total {
                    swap = Capacity(used: used, total: total)
                }
            case "mount" where fields.count >= 4:
                let mp = String(fields[1])
                let fstype = fields.count >= 5 ? String(fields[4]) : ""
                guard !mp.isEmpty, let used = UInt64(fields[2]), let total = UInt64(fields[3]),
                      total > 0, used <= total else { continue }
                if !mounts.contains(where: { $0.mountpoint == mp }) {
                    mounts.append(MountCapacity(mountpoint: mp, fsType: fstype, capacity: Capacity(used: used, total: total)))
                }
            case "uptime" where fields.count == 2:
                if let seconds = Double(fields[1]), seconds.isFinite, seconds >= 0 { uptime = seconds }
            case "nic" where fields.count == 2:
                preferredInterface = String(fields[1])
            case "net" where fields.count == 4:
                let name = String(fields[1])
                guard name != "lo", !name.isEmpty, let rx = UInt64(fields[2]), let tx = UInt64(fields[3]) else { continue }
                interfaces[name] = (rx, tx)
            default: continue
            }
        }
        guard cpu != nil || loadAverage != nil || memory != nil || disk != nil || !mounts.isEmpty || !interfaces.isEmpty else {
            throw PanelProblem(WorkbenchLocalization.string("服务器未返回可用的资源指标。"))
        }
    }

    /// Retain only display values; counters and uptime always come from the new sample.
    func fillingMissingReadings(from previous: Self?) -> Self {
        guard let previous else { return self }
        var displayed = self
        displayed.cpuLoad = cpuLoad ?? previous.cpuLoad
        displayed.loadAverage = loadAverage ?? previous.loadAverage
        displayed.memory = memory ?? previous.memory
        displayed.swap = swap ?? previous.swap
        displayed.disk = disk ?? previous.disk
        if displayed.mounts.isEmpty { displayed.mounts = previous.mounts }
        if rate == nil, previous.rate != nil {
            displayed.rate = previous.rate
            displayed.networkInterface = previous.networkInterface
        }
        return displayed
    }

    static func load(_ counters: [UInt64], since previous: [UInt64]) -> Double? {
        var total = 0.0
        var busy = 0.0
        for index in counters.indices {
            guard counters[index] >= previous[index] else { return nil }
            let delta = Double(counters[index] - previous[index])
            total += delta
            if index != 3 && index != 4 { busy += delta }
        }
        return total > 0 ? busy / total : nil
    }
}
