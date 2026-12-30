import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

struct RunningBuild {
    let version: UpdateVersion?
    let number: Int?
    let builtAt: Date?

    init(bundle: Bundle) {
        version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(UpdateVersion.init)
        number = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        if let url = bundle.url(forResource: "FastShellBuildTime", withExtension: "txt"),
           let date = try? String(contentsOf: url, encoding: .utf8) {
            builtAt = try? Date.ISO8601FormatStyle().parse(date.trimmingCharacters(in: .whitespacesAndNewlines))
        } else { builtAt = nil }
    }
}

@MainActor
final class AppUpdateCoordinator: ObservableObject {
    static let shared = AppUpdateCoordinator()
    private static let autoKey = "updates.automaticChecks"
    private static let checkedKey = "updates.lastCheck"
    private static let remindedKey = "updates.lastRemindedVersion"
    private static let interval: TimeInterval = 24 * 60 * 60

    enum Activity { case backgroundCheck, refresh, history, download, staging, install }
    enum DownloadStatus { case saved, failed, invalid, installLocation, installFailed, incompatible, systemPolicy }

    struct TransferProgress: Equatable, Sendable {
        let downloadedBytes: Int64
        let totalBytes: Int64?

        var fraction: Double? {
            guard let totalBytes, totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
        }

        var percentInt: Int? {
            fraction.map { Int(($0 * 100.0).rounded()) }
        }
    }

    struct ReleaseHistoryPage {
        let number: Int
        let releases: [GitHubUpdateRelease]
        let nextPage: Int?
    }

    let running: RunningBuild
    // A writable key path lets both toggles share state without converting an actor-isolated
    // method reference to Binding's generic setter (which crashes Swift 6.3.3 IRGen).
    @Published var automaticChecks: Bool {
        didSet {
            guard automaticChecks != oldValue else { return }
            defaults.set(automaticChecks, forKey: Self.autoKey)
            if automaticChecks { checkAutomatically() } else { pending = nil }
        }
    }
    @Published private(set) var activity: Activity?
    @Published private(set) var latest: GitHubUpdateRelease?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var checkFailed = false
    @Published private(set) var history: ReleaseHistoryPage?
    @Published private(set) var isLoadingHistory = false
    @Published private var failedHistoryPage: Int?
    var historyFailurePage: Int? {
        guard let failedHistoryPage, failedHistoryPage == 1 || failedHistoryPage == history?.nextPage else { return nil }
        return failedHistoryPage
    }
    @Published private(set) var downloadStatus: DownloadStatus?
    @Published private(set) var downloadProgress: TransferProgress?
    @Published private(set) var preparedVersion: String?
    @Published private(set) var offersManualSave = false

    var isBusy: Bool { activity != nil }
    var canGoToNextHistoryPage: Bool {
        guard let next = history?.nextPage else { return false }
        return historyCache[next] != nil || historyFailurePage == nil
    }
    var isReplacingApplication: Bool { activity == .install && replaced == nil }
    var hasNewerRelease: Bool {
        guard let latest, let installed = running.version else { return false }
        if latest.version > installed { return true }
        if latest.version == installed,
           let remoteBuild = latest.reportedBuild,
           let localBuild = running.number,
           remoteBuild > localBuild {
            return true
        }
        return false
    }
    var canVerifyLatestRelease: Bool {
        guard let latest else { return false }
        if publicKey != nil && latest.hasSignedAssets { return true }
        return latest.hasChecksumVerifiedDmg
    }
    var canDownload: Bool {
        !checkFailed && hasNewerRelease && canVerifyLatestRelease && running.number != nil
    }

    /// Returns true if the active workbench displayed the reminder.
    var deliverReminder: ((GitHubUpdateRelease) -> Bool)?
    private let defaults: UserDefaults
    private let bundle: Bundle
    private let publicKey: Data?
    private let client: GitHubUpdates
    private let installer: MacUpdateInstaller
    private var prepared: MacUpdateInstaller.Prepared?
    private var replaced: MacUpdateInstaller.Prepared?
    private var scheduler: Task<Void, Never>?
    private var pending: GitHubUpdateRelease?
    private var historyCache: [Int: ReleaseHistoryPage] = [:]
    private var historyRequested = false
    private var shuttingDown = false
    private var finishDeferredTermination: (() -> Void)?

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main, client: GitHubUpdates = GitHubUpdates(),
         installer: MacUpdateInstaller = MacUpdateInstaller()) {
        self.defaults = defaults
        self.bundle = bundle
        self.client = client
        self.installer = installer
        _automaticChecks = Published(initialValue: defaults.object(forKey: Self.autoKey) == nil || defaults.bool(forKey: Self.autoKey))
        running = RunningBuild(bundle: bundle)
        if let text = bundle.object(forInfoDictionaryKey: "FastShellUpdatePublicKey") as? String,
           let key = Data(base64Encoded: text), key.count == 32, key.base64EncodedString() == text {
            publicKey = key
        } else { publicKey = nil }
    }

    func start() {
        guard scheduler == nil else { return }
        scheduler = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                self?.checkAutomatically()
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    func stop() {
        scheduler?.cancel()
        scheduler = nil
        if let prepared { MacUpdateInstaller.discard(prepared) }
        if let replaced { MacUpdateInstaller.retirePrevious(replaced) }
    }

    /// Let the read-only image detach and the staging task finish before a normal quit.
    func deferTerminationWhileStaging(_ finish: @escaping () -> Void) -> Bool {
        shuttingDown = true
        guard activity == .staging else { return false }
        finishDeferredTermination = finish
        return true
    }

    func becameActive() {
        guard let pending, automaticChecks, NSApp.isActive, deliverReminder?(pending) == true else { return }
        defaults.set(pending.id, forKey: Self.remindedKey)
        self.pending = nil
    }

    func loadSettings() {
        if history == nil && failedHistoryPage == nil { refresh() }
    }

    func refresh() {
        guard !shuttingDown, prepared == nil else { return }
        if activity == .backgroundCheck { historyRequested = true; return }
        guard !isBusy else { return }
        downloadStatus = nil
        beginCheck(interactive: true)
    }

    func previousHistoryPage() {
        guard !isBusy, !shuttingDown, let history, let previous = historyCache[history.number - 1] else { return }
        self.history = previous
    }

    func nextHistoryPage() {
        guard !isBusy, !shuttingDown, canGoToNextHistoryPage, let next = history?.nextPage else { return }
        if let cached = historyCache[next] {
            history = cached
        } else {
            requestHistory(page: next)
        }
    }

    func retryHistory() {
        if let historyFailurePage { requestHistory(page: historyFailurePage) }
    }

    private func requestHistory(page: Int) {
        guard !isBusy, !shuttingDown else { return }
        activity = .history
        Task {
            await fetchHistory(page: page)
            activity = nil
        }
    }

    private func checkAutomatically() {
        guard automaticChecks, !isBusy, !shuttingDown, prepared == nil, running.version != nil else { return }
        becameActive()
        let age = Date().timeIntervalSince1970 - defaults.double(forKey: Self.checkedKey)
        guard age >= Self.interval || age < 0 else { return }
        beginCheck(interactive: false)
    }

    private func beginCheck(interactive: Bool) {
        activity = interactive ? .refresh : .backgroundCheck
        defaults.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
        Task {
            if interactive {
                async let versions: Void = fetchHistory(page: 1)
                await fetchLatest(remind: false)
                await versions
            } else {
                await fetchLatest(remind: true)
                if historyRequested {
                    historyRequested = false
                    activity = .history
                    await fetchHistory(page: 1)
                }
            }
            activity = nil
        }
    }

    private func fetchLatest(remind: Bool) async {
        do {
            let release = try await client.latest()
            if release?.id != latest?.id { offersManualSave = false }
            latest = release
            checkedAt = Date()
            checkFailed = false
            guard let latest, hasNewerRelease else { pending = nil; return }
            if !remind {
                defaults.set(latest.id, forKey: Self.remindedKey)
                pending = nil
            } else if automaticChecks && !historyRequested && defaults.string(forKey: Self.remindedKey) != latest.id {
                pending = latest
                becameActive()
            }
        } catch { checkFailed = true }
    }

    private func fetchHistory(page: Int) async {
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let result = try await client.history(page: page)
            if page == 1 { historyCache.removeAll() }
            var seen = Set(historyCache.values.flatMap { $0.releases.map(\.id) })
            let releases = result.releases.filter { seen.insert($0.id).inserted }.sorted { $0.version > $1.version }
            let snapshot = ReleaseHistoryPage(number: page, releases: releases, nextPage: result.nextPage)
            historyCache[page] = snapshot
            history = snapshot
            failedHistoryPage = nil
        } catch { failedHistoryPage = page }
    }

    func prepareInstallation() { downloadLatest(forInstallation: true) }
    func saveInstaller() { downloadLatest(forInstallation: false) }

    private func downloadLatest(forInstallation: Bool) {
        guard let release = latest, canDownload, let installed = running.version,
              let build = running.number, !isBusy, !shuttingDown, prepared == nil else { return }
        let activePublicKey: Data? = (publicKey != nil && release.hasSignedAssets) ? publicKey : nil
        activity = .download
        downloadProgress = TransferProgress(downloadedBytes: 0, totalBytes: release.dmgAssetSize.map { Int64($0) })
        if forInstallation { downloadStatus = nil }
        let parent = NSApp.keyWindow
        Task { [weak parent, weak self] in
            defer {
                if let self {
                    self.activity = nil
                    self.downloadProgress = nil
                    let finish = self.finishDeferredTermination
                    self.finishDeferredTermination = nil
                    finish?()
                }
            }
            guard let self else { return }
            do {
                let location: MacUpdateInstaller.Destination?
                if forInstallation {
                    guard let id = self.bundle.bundleIdentifier else { throw MacUpdateInstaller.Failure.location }
                    location = try await self.installer.destination(for: self.bundle.bundleURL, bundleID: id)
                } else { location = nil }
                let manifest = try await self.client.packageManifest(
                    for: release,
                    publicKey: activePublicKey,
                    installedVersion: installed,
                    installedBuild: build
                )
                let download = try await self.client.download(manifest, for: release) { [weak self] downloaded, total in
                    Task { @MainActor [weak self] in
                        self?.downloadProgress = TransferProgress(downloadedBytes: downloaded, totalBytes: total)
                    }
                }
                defer { try? FileManager.default.removeItem(at: download.directory) }
                guard !self.shuttingDown else { return }
                if let location {
                    self.activity = .staging
                    let update = try await self.installer.prepare(download, for: location, publicKey: activePublicKey)
                    self.prepared = update
                    self.preparedVersion = update.version
                    self.offersManualSave = false
                } else {
                    try await self.save(download, parent: parent)
                }
            } catch MacUpdateInstaller.Failure.location {
                self.offersManualSave = true
                self.downloadStatus = .installLocation
            } catch MacUpdateInstaller.Failure.application {
                self.downloadStatus = .invalid
            } catch MacUpdateInstaller.Failure.incompatible {
                self.downloadStatus = .incompatible
            } catch MacUpdateInstaller.Failure.systemPolicy {
                self.offersManualSave = true
                self.downloadStatus = .systemPolicy
            } catch MacUpdateInstaller.Failure.image {
                self.offersManualSave = true
                self.downloadStatus = .installFailed
            } catch let error as UpdateError where error == .invalidSignature || error == .invalidManifest
                || error == .invalidPackage || error == .responseTooLarge {
                self.downloadStatus = .invalid
            } catch {
                if self.activity == .staging {
                    self.offersManualSave = true
                    self.downloadStatus = .installFailed
                } else { self.downloadStatus = .failed }
            }
        }
    }

    func cancelInstallation() {
        guard let prepared, !isBusy else { return }
        self.prepared = nil
        preparedVersion = nil
        Task.detached(priority: .utility) { MacUpdateInstaller.discard(prepared) }
    }

    func installAndQuit() {
        installAndRelaunch()
    }

    func installAndRelaunch() {
        guard let prepared, !isBusy, !shuttingDown else { return }
        activity = .install
        Task {
            do {
                try await installer.install(prepared)
                let relaunchTarget = prepared.installedAppURL
                self.prepared = nil
                preparedVersion = nil
                replaced = prepared
                try? MacUpdateInstaller.spawnDetachedRelaunch(appURL: relaunchTarget)
                NSApp.terminate(nil)
            } catch {
                self.prepared = nil
                preparedVersion = nil
                offersManualSave = true
                switch error {
                case MacUpdateInstaller.Failure.systemPolicy: downloadStatus = .systemPolicy
                case MacUpdateInstaller.Failure.incompatible: downloadStatus = .incompatible
                default: downloadStatus = .installFailed
                }
                activity = nil
                Task.detached(priority: .utility) { MacUpdateInstaller.discard(prepared) }
            }
        }
    }

    private func save(_ download: GitHubUpdates.VerifiedDownload, parent: NSWindow?) async throws {
        var previousName: String?
        while !shuttingDown, let destination = await chooseDestination(filename: previousName ?? download.manifest.asset,
                                                                        parent: parent, existingFile: previousName != nil) {
            guard !shuttingDown else { return }
            do {
                try await client.save(download, to: destination)
                downloadStatus = .saved
                NSWorkspace.shared.activateFileViewerSelecting([destination])
                return
            } catch let error as POSIXError where error.code == .EEXIST {
                previousName = destination.lastPathComponent
            }
        }
    }

    private func chooseDestination(filename: String, parent: NSWindow?, existingFile: Bool) async -> URL? {
        let panel = NSSavePanel()
        panel.title = WorkbenchLocalization.string("保存已验证的更新")
        if existingFile { panel.message = WorkbenchLocalization.string("目标文件已存在。请选择新文件名。") }
        panel.nameFieldStringValue = filename
        if let dmg = UTType(filenameExtension: "dmg") { panel.allowedContentTypes = [dmg] }
        return await withCheckedContinuation { continuation in
            let done: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let parent, parent.isVisible, parent.attachedSheet == nil { panel.beginSheetModal(for: parent, completionHandler: done) }
            else { panel.begin(completionHandler: done) }
        }
    }
}
