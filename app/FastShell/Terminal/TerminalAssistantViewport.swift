import Foundation
import SwiftTerm

/// A send-time excerpt of the visible normal terminal, not a capture of scrollback.
enum TerminalAssistantViewport {
    static func excerpt(from rows: [TerminalContentRowSnapshot]) -> String? {
        var remaining = 1_800
        var lines: [String] = []
        for row in rows.reversed() {
            // SwiftTerm uses NUL placeholders for unwritten cells. Use its display-text
            // reconstruction, but blank invisible cells before asking it for the text.
            let visible = TerminalContentRowSnapshot(absoluteRow: row.absoluteRow, cells: row.cells.map { cell in
                cell.attribute.style.contains(.invisible)
                    ? TerminalCellSnapshot(text: "", width: cell.width, attribute: cell.attribute) : cell
            })
            let line = visible.text.trimmingCharacters(in: .whitespaces)
            guard AIReviewedText.accepts(line) else { continue }
            let cost = line.utf8.count + (lines.isEmpty ? 0 : 1)
            guard cost <= remaining else { break }
            lines.append(line)
            remaining -= cost
            // Count nonempty lines so blank screen rows cannot displace recent output.
            if lines.count == 20 { break }
        }
        return lines.isEmpty ? nil : lines.reversed().joined(separator: "\n")
    }
}
