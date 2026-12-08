import AppKit

@MainActor
enum SavedPasswordClipboard {
    static func copy(_ password: String, to board: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        item.setString(password, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { return false }
        let change = board.changeCount
        Task { @MainActor in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if board.changeCount == change { board.clearContents() }
        }
        return true
    }
}
