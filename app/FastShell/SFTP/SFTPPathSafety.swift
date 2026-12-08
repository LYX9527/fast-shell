/// Shared by directory parsing, local browsing and transfer admission.
enum SFTPPathSafety {
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            !name.utf8.contains(47) && !name.utf8.contains(92) && isSafeText(name)
    }

    static func isSafeAbsolutePath(_ path: String) -> Bool {
        guard path.utf8.first == 47, isSafeText(path) else { return false }
        return path == "/" || path.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false)
            .allSatisfy { isSafeName(String(decoding: $0, as: UTF8.self)) }
    }

    static func isSafeText(_ text: String) -> Bool {
        text.utf8.count <= 4096 && !text.unicodeScalars.contains { c in
            if c.properties.generalCategory == .control { return true }
            switch c.value {
            case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
            default: return false
            }
        }
    }
}
