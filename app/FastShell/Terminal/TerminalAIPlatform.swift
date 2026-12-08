import Foundation

/// The only automatically collected terminal context allowed in a draft request.
struct TerminalAIPlatform: Equatable, Sendable {
    private enum OS: String, Sendable {
        case macOS, ubuntu = "Ubuntu", debian = "Debian", linux = "Linux"
    }

    private enum Architecture: String, Sendable {
        case arm64, x86_64, armv7l, i686, riscv64, ppc64le, s390x
    }

    private enum HomebrewBinary: String, Sendable {
        case appleSilicon = "/opt/homebrew/bin/brew"
        case intel = "/usr/local/bin/brew"
    }

    private let os: OS?
    private let version: String?
    private let architecture: Architecture?
    private let homebrew: HomebrewBinary?
    private let checkedHomebrew: Bool

    static let unknown = Self(os: nil, version: nil, architecture: nil, homebrew: nil, checkedHomebrew: false)

    static var localMac: Self {
        #if os(macOS)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let release = "\(version.majorVersion).\(version.minorVersion)"
            + (version.patchVersion == 0 ? "" : ".\(version.patchVersion)")
        #if arch(arm64)
        let architecture: Architecture? = .arm64
        let paths: [HomebrewBinary] = [.appleSilicon, .intel]
        #elseif arch(x86_64)
        let architecture: Architecture? = .x86_64
        let paths: [HomebrewBinary] = [.intel, .appleSilicon]
        #else
        let architecture: Architecture? = nil
        let paths: [HomebrewBinary] = [.appleSilicon, .intel]
        #endif
        let files = FileManager.default
        let homebrew = paths.first { binary in
            var isDirectory: ObjCBool = false
            return files.fileExists(atPath: binary.rawValue, isDirectory: &isDirectory)
                && !isDirectory.boolValue && files.isExecutableFile(atPath: binary.rawValue)
        }
        return Self(os: .macOS, version: release, architecture: architecture, homebrew: homebrew, checkedHomebrew: true)
        #else
        return .unknown
        #endif
    }

    static func remote(_ facts: ServerFacts?) -> Self {
        let release = facts?.os.flatMap(remoteRelease)
        let architecture: Architecture? = switch facts?.architecture {
        case "aarch64", "arm64": .arm64
        case "amd64", "x86_64": .x86_64
        case "i386", "i686": .i686
        case let value?: Architecture(rawValue: value)
        case nil: nil
        }
        return Self(os: release?.0, version: release?.1, architecture: architecture, homebrew: nil, checkedHomebrew: false)
    }

    private static func remoteRelease(_ name: String) -> (OS, String?)? {
        // ServerFacts contains a human-readable OS label, not an authoritative distro ID.
        // Recognize narrowly shaped labels and retain only a fixed name and a numeric version.
        let prefixes: [(String, OS)] = [
            ("Debian GNU/Linux", .debian), ("Debian", .debian), ("Ubuntu", .ubuntu),
            ("macOS", .macOS), ("Mac OS X", .macOS), ("Linux", .linux),
        ]
        for (prefix, os) in prefixes {
            if name == prefix { return (os, nil) }
            guard os != .linux, name.hasPrefix(prefix + " ") else { continue }
            let parts = name.dropFirst(prefix.count + 1).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let version = parts.first, version.wholeMatch(of: /[0-9]{1,3}(?:\.[0-9]{1,3}){0,2}/) != nil else { continue }
            let suffix = parts.count == 2 ? parts[1] : ""
            let knownShape = switch os {
            case .debian: suffix.isEmpty || suffix.wholeMatch(of: /\([a-z]{1,24}\)/) != nil
            case .ubuntu: suffix.isEmpty || suffix.wholeMatch(of: /(?:LTS(?: \([A-Za-z]{1,16} [A-Za-z]{1,16}\))?|\([A-Za-z]{1,16} [A-Za-z]{1,16}\))/) != nil
            case .macOS, .linux: suffix.isEmpty
            }
            if knownShape { return (os, String(version)) }
        }
        return nil
    }

    var displaySummary: String {
        var parts = [os.map { $0.rawValue + (version.map { " \($0)" } ?? "") } ?? WorkbenchLocalization.string("未知系统")]
        if let architecture { parts.append(architecture.rawValue) }
        if checkedHomebrew {
            parts.append(WorkbenchLocalization.string(homebrew == nil ? "未检测到 Homebrew" : "检测到 Homebrew"))
        }
        return parts.joined(separator: " · ")
    }

    var supportsGNUInspection: Bool { os == .ubuntu || os == .debian }

    var modelContext: String {
        var facts = ["os: \(os?.rawValue ?? "unknown")"]
        if let version { facts.append("version: \(version)") }
        if let architecture { facts.append("architecture: \(architecture.rawValue)") }
        if checkedHomebrew { facts.append(homebrew == nil ? "homebrew: not detected" : "homebrew: detected") }
        return facts.joined(separator: ", ")
    }
}
