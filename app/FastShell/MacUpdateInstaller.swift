import Darwin
import Foundation
import Security

/// Stages a verified DMG's app on the destination volume, then atomically swaps bundles.
/// No privileged helper, shell interpolation, or changes to Gatekeeper policy are needed.
actor MacUpdateInstaller {
    enum Failure: Error { case location, image, application, incompatible, systemPolicy }

    struct Destination: Sendable {
        fileprivate let url: URL
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let bundleID: String
    }

    struct Prepared: Sendable {
        let version: String
        fileprivate let build: Int
        fileprivate let publicKey: String
        fileprivate let destination: Destination
        fileprivate let directory: URL
        fileprivate let stagedApp: URL
    }

    private let allowedParents: [URL]
    private let executionAssessment: @Sendable (URL) throws -> Bool

    init(allowedParents: [URL] = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                                  FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)],
         executionAssessment: @escaping @Sendable (URL) throws -> Bool = MacUpdateInstaller.assessApplication) {
        self.allowedParents = allowedParents.map { $0.resolvingSymlinksInPath() }
        self.executionAssessment = executionAssessment
    }

    func destination(for bundleURL: URL, bundleID: String) throws -> Destination {
        let original = bundleURL.standardizedFileURL
        guard original.isFileURL, original.pathExtension == "app", let info = Self.directoryInfo(original) else {
            throw Failure.location
        }
        let resolved = original.resolvingSymlinksInPath()
        let parent = resolved.deletingLastPathComponent()
        guard allowedParents.contains(where: { $0.path == parent.path }),
              access(parent.path, W_OK | X_OK) == 0 else { throw Failure.location }
        return Destination(url: resolved, device: info.st_dev, inode: info.st_ino, bundleID: bundleID)
    }

    func prepare(_ download: GitHubUpdates.VerifiedDownload, for destination: Destination, publicKey: Data) throws -> Prepared {
        let fm = FileManager.default
        let mount = fm.temporaryDirectory.appending(path: "FastShell-mount-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Never recursively remove a mount point, including after a detach failure.
        defer { _ = rmdir(mount.path) }
        guard try Self.hdiutil(["attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen",
                                "-mountpoint", mount.path, download.file.path]) else { throw Failure.image }
        var mounted = true
        defer { if mounted { _ = try? Self.detach(mount) } }

        let directory = destination.url.deletingLastPathComponent()
            .appending(path: ".FastShell-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        do { try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { throw Failure.location }
        var complete = false
        defer { if !complete { try? fm.removeItem(at: directory) } }

        let source = mount.appending(path: "FastShell.app", directoryHint: .isDirectory)
        guard Self.directoryInfo(source) != nil else { throw Failure.application }
        let staged = directory.appending(path: destination.url.lastPathComponent, directoryHint: .isDirectory)
        try fm.copyItem(at: source, to: staged)
        try Self.copyQuarantine(from: download.file, to: staged)
        let prepared = Prepared(version: download.manifest.version, build: download.manifest.build,
                                publicKey: publicKey.base64EncodedString(), destination: destination,
                                directory: directory, stagedApp: staged)
        try validateForInstallation(prepared)
        guard try Self.detach(mount) else { throw Failure.image }
        mounted = false
        complete = true
        return prepared
    }

    func install(_ prepared: Prepared) throws {
        // Serialize the final validation and swap across processes in this directory, not
        // just across tasks in this actor. The lock is released even if the process exits.
        let parent = prepared.destination.url.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.location }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try validateForInstallation(prepared)
        // A failed swap leaves the original application untouched. Keep the old bundle at
        // the staging location until the running process finishes shutting down.
        guard renamex_np(prepared.stagedApp.path, prepared.destination.url.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    nonisolated static func discard(_ prepared: Prepared) {
        try? FileManager.default.removeItem(at: prepared.directory)
    }

    nonisolated static func retirePrevious(_ swapped: Prepared) {
        // Keep a recoverable old copy in case macOS blocks the new version at first launch.
        // If Trash is unavailable, leave the private old bundle in the staging directory.
        do {
            try FileManager.default.trashItem(at: swapped.stagedApp, resultingItemURL: nil)
            _ = rmdir(swapped.directory.path)
        } catch {}
    }

    private func validateForInstallation(_ prepared: Prepared) throws {
        try Self.validate(prepared)
        // The manifest and code seal authenticate contents; they do not guarantee that
        // Gatekeeper will launch the app. Do not replace a working app with a blocked one.
        guard (try? executionAssessment(prepared.stagedApp)) == true else { throw Failure.systemPolicy }
    }

    private static func validate(_ prepared: Prepared) throws {
        let installedURL = prepared.destination.url
        // Read on-disk identity anew in case another update ran while this one was staged.
        guard let installed = directoryInfo(installedURL),
              installed.st_dev == prepared.destination.device, installed.st_ino == prepared.destination.inode,
              let oldInfo = NSDictionary(contentsOf: installedURL.appending(path: "Contents/Info.plist")),
              oldInfo["CFBundleIdentifier"] as? String == prepared.destination.bundleID,
              oldInfo["FastShellUpdatePublicKey"] as? String == prepared.publicKey,
              let currentVersion = (oldInfo["CFBundleShortVersionString"] as? String).flatMap(UpdateVersion.init),
              let currentBuild = (oldInfo["CFBundleVersion"] as? String).flatMap(Int.init),
              let nextVersion = UpdateVersion(prepared.version), nextVersion > currentVersion, prepared.build > currentBuild else {
            throw Failure.location
        }
        let app = prepared.stagedApp
        let plist = app.appending(path: "Contents/Info.plist")
        guard directoryInfo(app) != nil, let info = NSDictionary(contentsOf: plist),
              info["CFBundlePackageType"] as? String == "APPL",
              info["CFBundleIdentifier"] as? String == prepared.destination.bundleID,
              info["CFBundleShortVersionString"] as? String == prepared.version,
              info["CFBundleVersion"] as? String == String(prepared.build),
              info["FastShellUpdatePublicKey"] as? String == prepared.publicKey,
              getxattr(app.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 else {
            throw Failure.application
        }
        let previous = try staticCode(installedURL)
        let candidate = try staticCode(app)
        var requirement: SecRequirement?
        if let team = try signingTeam(previous) {
            // Preserve an existing Developer ID trust boundary. Ad-hoc builds rely on the
            // separately pinned release signing key and still require a valid app seal.
            guard try signingTeam(candidate) == team,
                  SecCodeCopyDesignatedRequirement(previous, SecCSFlags(), &requirement) == errSecSuccess,
                  requirement != nil else { throw Failure.application }
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(candidate, flags, requirement) == errSecSuccess else { throw Failure.application }
        guard let bundle = Bundle(url: app),
              bundle.executableArchitectures?.contains(NSNumber(value: CPU_TYPE_ARM64)) == true,
              let minimum = info["LSMinimumSystemVersion"] as? String,
              supports(minimum: minimum) else { throw Failure.incompatible }
    }

    private static func supports(minimum: String) -> Bool {
        let fields = minimum.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { Int($0) }
        guard (1...3).contains(fields.count), parts.count == fields.count,
              parts.allSatisfy({ (0...9_999).contains($0) }) else { return false }
        let version = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts.count > 1 ? parts[1] : 0,
                                             patchVersion: parts.count > 2 ? parts[2] : 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(version)
    }

    private static func signingTeam(_ code: SecStaticCode) throws -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any] else { throw Failure.application }
        return values[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code else {
            throw Failure.application
        }
        return code
    }

    private static func copyQuarantine(from source: URL, to app: URL) throws {
        let attribute = "com.apple.quarantine"
        let size = getxattr(source.path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard (1...4_096).contains(size) else { throw Failure.application }
        var value = [UInt8](repeating: 0, count: size)
        let count = value.withUnsafeMutableBytes { getxattr(source.path, attribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard count == size,
              value.withUnsafeBytes({ setxattr(app.path, attribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }) == 0 else {
            throw Failure.application
        }
    }

    private static func directoryInfo(_ url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return info
    }

    private static func assessApplication(_ app: URL) throws -> Bool {
        try run("/usr/sbin/spctl", ["--assess", "--type", "execute", "--ignore-cache", "--no-cache", app.path])
    }

    private static func detach(_ mount: URL) throws -> Bool {
        try hdiutil(["detach", "-quiet", mount.path]) || hdiutil(["detach", "-quiet", "-force", mount.path])
    }

    private static func hdiutil(_ arguments: [String]) throws -> Bool {
        try run("/usr/bin/hdiutil", arguments)
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
