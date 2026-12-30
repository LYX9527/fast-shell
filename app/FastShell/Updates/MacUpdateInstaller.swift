import Darwin
import Foundation
import MachO
import Security

/// Stages a verified DMG's app on the destination volume, then atomically swaps bundles.
actor MacUpdateInstaller {
    enum Failure: Error { case location, image, application, incompatible, systemPolicy }

    struct Destination: Sendable {
        let url: URL
        fileprivate let referenceURL: URL
        fileprivate let replacesExisting: Bool
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let bundleID: String
    }

    struct Prepared: Sendable {
        let version: String
        var installedAppURL: URL { destination.url }
        fileprivate let build: Int
        fileprivate let publicKey: String
        fileprivate let destination: Destination
        fileprivate let directory: URL
        fileprivate let stagedApp: URL
    }

    private let allowedParents: [URL]?
    private let executionAssessment: @Sendable (URL) throws -> Bool

    init(allowedParents: [URL]? = nil,
         executionAssessment: @escaping @Sendable (URL) throws -> Bool = MacUpdateInstaller.assessApplication) {
        self.allowedParents = allowedParents?.map { $0.resolvingSymlinksInPath() }
        self.executionAssessment = executionAssessment
    }

    func destination(for bundleURL: URL, bundleID: String) throws -> Destination {
        let original = bundleURL.standardizedFileURL
        guard original.isFileURL, original.pathExtension == "app", Self.directoryInfo(original) != nil else {
            throw Failure.location
        }
        let resolved = original.resolvingSymlinksInPath()
        guard let resolvedInfo = Self.directoryInfo(resolved) else {
            throw Failure.location
        }
        let parent = resolved.deletingLastPathComponent()
        let onMountedVolume = resolved.path.hasPrefix("/Volumes/") || parent.path.hasPrefix("/Volumes/")
        if !onMountedVolume && !Self.isReadOnlyFileSystem(parent) && access(parent.path, W_OK | X_OK) == 0 {
            if let allowedParents, !allowedParents.contains(where: { $0.path == parent.path }) {
                throw Failure.location
            }
            return Destination(
                url: resolved,
                referenceURL: resolved,
                replacesExisting: true,
                device: resolvedInfo.st_dev,
                inode: resolvedInfo.st_ino,
                bundleID: bundleID
            )
        }

        // If running from a read-only mounted DMG (/Volumes/...) and /Applications is writable,
        // allow installing directly into /Applications/FastShell.app.
        let applicationsDir = URL(fileURLWithPath: "/Applications", isDirectory: true).resolvingSymlinksInPath()
        if onMountedVolume || Self.isReadOnlyFileSystem(parent) {
            if let allowedParents, !allowedParents.contains(where: { $0.path == applicationsDir.path }) {
                throw Failure.location
            }
            guard !Self.isReadOnlyFileSystem(applicationsDir),
                  access(applicationsDir.path, W_OK | X_OK) == 0 else {
                throw Failure.location
            }
            let targetApp = applicationsDir.appending(path: "FastShell.app", directoryHint: .isDirectory)
            if let existingInfo = Self.directoryInfo(targetApp) {
                return Destination(
                    url: targetApp,
                    referenceURL: targetApp,
                    replacesExisting: true,
                    device: existingInfo.st_dev,
                    inode: existingInfo.st_ino,
                    bundleID: bundleID
                )
            }
            return Destination(
                url: targetApp,
                referenceURL: resolved,
                replacesExisting: false,
                device: resolvedInfo.st_dev,
                inode: resolvedInfo.st_ino,
                bundleID: bundleID
            )
        }

        throw Failure.location
    }

    func prepare(_ download: GitHubUpdates.VerifiedDownload, for destination: Destination,
                 publicKey: Data? = nil) throws -> Prepared {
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
        Self.stripQuarantineRecursively(at: staged)

        let keyText = publicKey.map { $0.base64EncodedString() } ?? ""
        let prepared = Prepared(version: download.manifest.version, build: download.manifest.build,
                                publicKey: keyText, destination: destination,
                                directory: directory, stagedApp: staged)
        try validateForInstallation(prepared)
        Self.stripQuarantineRecursively(at: staged)
        guard try Self.detach(mount) else { throw Failure.image }
        mounted = false
        complete = true
        return prepared
    }

    func install(_ prepared: Prepared) throws {
        let parent = prepared.destination.url.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.location }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try validateForInstallation(prepared)
        Self.stripQuarantineRecursively(at: prepared.stagedApp)

        if !prepared.destination.replacesExisting && !FileManager.default.fileExists(atPath: prepared.destination.url.path) {
            if renamex_np(prepared.stagedApp.path, prepared.destination.url.path, UInt32(RENAME_EXCL)) == 0 {
                return
            }
        }
        guard renamex_np(prepared.stagedApp.path, prepared.destination.url.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    nonisolated static func discard(_ prepared: Prepared) {
        try? FileManager.default.removeItem(at: prepared.directory)
    }

    nonisolated static func retirePrevious(_ swapped: Prepared) {
        if !FileManager.default.fileExists(atPath: swapped.stagedApp.path) {
            _ = rmdir(swapped.directory.path)
            return
        }
        do {
            try FileManager.default.trashItem(at: swapped.stagedApp, resultingItemURL: nil)
            _ = rmdir(swapped.directory.path)
        } catch {}
    }

    nonisolated static func spawnDetachedRelaunch(pid: pid_t = getpid(), appURL: URL) throws {
        let script = """
        i=0
        while kill -0 "$1" 2>/dev/null && [ "$i" -lt 150 ]; do
          /bin/sleep 0.1
          i=$((i + 1))
        done
        exec /usr/bin/open "$2" >/dev/null 2>&1
        """
        let argvStrings = ["/bin/sh", "-c", script, "fastshell-relaunch", String(pid), appURL.path]
        let cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgs {
                if let ptr { free(ptr) }
            }
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw POSIXError(.ENOMEM)
        }
        defer { posix_spawnattr_destroy(&attr) }
        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        _ = posix_spawnattr_setflags(&attr, spawnFlags)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw POSIXError(.ENOMEM)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        _ = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        let envStrings = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        let cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cEnv {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let rc = cArgs.withUnsafeBufferPointer { argsBuf in
            cEnv.withUnsafeBufferPointer { envBuf in
                posix_spawn(&childPID, "/bin/sh", &actions, &attr, argsBuf.baseAddress, envBuf.baseAddress)
            }
        }
        guard rc == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }
    }

    private func validateForInstallation(_ prepared: Prepared) throws {
        let candidate = try Self.validate(prepared)
        // Only run spctl Gatekeeper assessment for Developer ID signed apps (which carry a
        // non-empty TeamIdentifier). Ad-hoc signed open-source/CI builds have signingTeam == nil
        // and are always rejected by spctl despite passing strict SecStaticCodeCheckValidity.
        if (try? Self.signingTeam(candidate)) != nil {
            guard (try? executionAssessment(prepared.stagedApp)) == true else {
                throw Failure.systemPolicy
            }
        }
    }

    @discardableResult
    private static func validate(_ prepared: Prepared) throws -> SecStaticCode {
        let referenceURL = prepared.destination.referenceURL
        let allowedInstalledIDs: Set<String> = [prepared.destination.bundleID, "com.fastshell.workbench", "org.yltf.fastshell"]
        let allowedCandidateIDs: Set<String> = [prepared.destination.bundleID, "com.fastshell.workbench", "org.yltf.fastshell"]
        guard let installed = directoryInfo(referenceURL),
              installed.st_dev == prepared.destination.device, installed.st_ino == prepared.destination.inode,
              let oldInfo = NSDictionary(contentsOf: referenceURL.appending(path: "Contents/Info.plist")),
              let oldBundleID = oldInfo["CFBundleIdentifier"] as? String,
              allowedInstalledIDs.contains(oldBundleID),
              let currentVersion = (oldInfo["CFBundleShortVersionString"] as? String).flatMap(UpdateVersion.init),
              let currentBuild = (oldInfo["CFBundleVersion"] as? String).flatMap(Int.init),
              let nextVersion = UpdateVersion(prepared.version),
              (nextVersion > currentVersion || (nextVersion == currentVersion && prepared.build > currentBuild)) else {
            throw Failure.location
        }
        if !prepared.publicKey.isEmpty {
            guard oldInfo["FastShellUpdatePublicKey"] as? String == prepared.publicKey else {
                throw Failure.location
            }
        }

        let app = prepared.stagedApp
        let plist = app.appending(path: "Contents/Info.plist")
        guard directoryInfo(app) != nil, let info = NSDictionary(contentsOf: plist),
              info["CFBundlePackageType"] as? String == "APPL",
              let candidateBundleID = info["CFBundleIdentifier"] as? String,
              allowedCandidateIDs.contains(candidateBundleID),
              info["CFBundleShortVersionString"] as? String == prepared.version,
              info["CFBundleVersion"] as? String == String(prepared.build) else {
            throw Failure.application
        }
        if !prepared.publicKey.isEmpty {
            guard info["FastShellUpdatePublicKey"] as? String == prepared.publicKey else {
                throw Failure.application
            }
        }

        let previous = try staticCode(referenceURL)
        let candidate = try staticCode(app)
        var requirement: SecRequirement?
        if let team = try signingTeam(previous) {
            guard try signingTeam(candidate) == team,
                  SecCodeCopyDesignatedRequirement(previous, SecCSFlags(), &requirement) == errSecSuccess,
                  requirement != nil else { throw Failure.application }
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(candidate, flags, requirement) == errSecSuccess else { throw Failure.application }
        guard supportsCurrentArchitecture(app),
              let minimum = info["LSMinimumSystemVersion"] as? String,
              supports(minimum: minimum) else { throw Failure.incompatible }
        return candidate
    }

    private static var currentCPUType: cpu_type_t {
        #if arch(x86_64)
        CPU_TYPE_X86_64
        #else
        CPU_TYPE_ARM64
        #endif
    }

    private static func supportsCurrentArchitecture(_ app: URL) -> Bool {
        guard let bundle = Bundle(url: app) else { return false }
        let expected = currentCPUType
        if let architectures = bundle.executableArchitectures,
           architectures.contains(NSNumber(value: expected)) {
            return true
        }
        guard let executable = bundle.executableURL else { return false }
        return machOBinaryContains(expected, at: executable)
    }

    private static func machOBinaryContains(_ expected: cpu_type_t, at executable: URL) -> Bool {
        let fd = open(executable.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let header = try? handle.read(upToCount: 4_096), header.count >= 8 else { return false }
        func u32BE(_ offset: Int) -> UInt32 {
            UInt32(header[offset]) << 24 | UInt32(header[offset + 1]) << 16
                | UInt32(header[offset + 2]) << 8 | UInt32(header[offset + 3])
        }
        func u32LE(_ offset: Int) -> UInt32 {
            UInt32(header[offset]) | UInt32(header[offset + 1]) << 8
                | UInt32(header[offset + 2]) << 16 | UInt32(header[offset + 3]) << 24
        }
        let magicBE = u32BE(0)
        let magicLE = u32LE(0)
        if magicLE == MH_MAGIC_64 || magicLE == MH_MAGIC {
            return cpu_type_t(bitPattern: u32LE(4)) == expected
        }
        if magicBE == MH_MAGIC_64 || magicBE == MH_MAGIC {
            return cpu_type_t(bitPattern: u32BE(4)) == expected
        }
        if magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64 {
            let is64 = magicBE == FAT_MAGIC_64
            let stride = is64 ? 32 : 20
            let count = Int(u32BE(4))
            guard (1...16).contains(count), header.count >= 8 + count * stride else { return false }
            for index in 0..<count {
                let cpu = cpu_type_t(bitPattern: u32BE(8 + index * stride))
                if cpu == expected { return true }
            }
        }
        return false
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
        if let team = values[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
            return team
        }
        return nil
    }

    private static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code else {
            throw Failure.application
        }
        return code
    }

    nonisolated static func stripQuarantineRecursively(at root: URL) {
        _ = removexattr(root.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for case let item as URL in enumerator {
            _ = removexattr(item.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    private static func isReadOnlyFileSystem(_ url: URL) -> Bool {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return true }
        return (fs.f_flags & UInt32(MNT_RDONLY)) != 0
    }

    private static func directoryInfo(_ url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return info
    }

    private nonisolated static func assessApplication(_ app: URL) throws -> Bool {
        try run("/usr/sbin/spctl", ["--assess", "--type", "execute", "--ignore-cache", "--no-cache", app.path])
    }

    private nonisolated static func detach(_ mount: URL) throws -> Bool {
        try hdiutil(["detach", "-quiet", mount.path]) || hdiutil(["detach", "-quiet", "-force", mount.path])
    }

    private nonisolated static func hdiutil(_ arguments: [String]) throws -> Bool {
        try run("/usr/bin/hdiutil", arguments)
    }

    private nonisolated static func run(_ executable: String, _ arguments: [String]) throws -> Bool {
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
