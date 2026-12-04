import Darwin
import Foundation

public final class JDBCScratch: @unchecked Sendable {
    public let url: URL
    public init(parent: URL = FileManager.default.temporaryDirectory, prefix: String = "fastshell-jdbc") throws {
        var bytes = Array(parent.appendingPathComponent(prefix + ".XXXXXX").path.utf8CString)
        guard let path = mkdtemp(&bytes) else { throw JDBCError(localizing: "无法建立私有临时目录。") }
        url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}
