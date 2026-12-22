import AppKit

final class WorkbenchLineGutter: NSRulerView {
    struct Folding {
        let sourceLineCount: Int
        let sourceLines: [Int]?
        let isFolded: (Int) -> Bool?
        let toggle: (Int) -> Void
    }

    private weak var text: NSTextView?
    private var lines: SFTPTextLines?
    private var firstLine = 1
    private var lastPage = true
    private var lineCount = 1
    private let foldLane: CGFloat = 19
    var folding: Folding? {
        didSet {
            updateThickness()
            needsDisplay = true
        }
    }
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    var activeLine = 0 {
        didSet { if oldValue != activeLine { needsDisplay = true } }
    }

    init(scroll: NSScrollView, text: NSTextView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text
        ruleThickness = 42
        setAccessibilityElement(false)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func clearLines() {
        lines = nil
        needsDisplay = true
    }

    func setLines(_ lines: SFTPTextLines, firstLine: Int, total: Int, lastPage: Bool) {
        self.lines = lines
        self.firstLine = firstLine
        self.lastPage = lastPage
        self.lineCount = total
        updateThickness()
        needsDisplay = true
    }

    private func updateThickness() {
        let digits = max(3, String(folding?.sourceLineCount ?? lineCount).count)
        let base = ceil(CGFloat(digits) * ("0" as NSString).size(withAttributes: [.font: labelFont]).width) + 20
        let width = base + (folding == nil ? 0 : foldLane)
        if ruleThickness != width { ruleThickness = width }
    }

    @discardableResult
    func toggleFold(atCharacter index: Int, collapse: Bool? = nil) -> Bool {
        guard let lines, lines.length == text?.textStorage?.length, (0..<lines.length).contains(index),
              let folding else { return false }
        let line = sourceLine(for: lines.index(at: index))
        guard let closed = folding.isFolded(line), closed != collapse else { return false }
        folding.toggle(line)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if folding != nil, point.x < bounds.minX + foldLane, let text, let layout = text.layoutManager,
           let container = text.textContainer, layout.numberOfGlyphs > 0 {
            let y = text.convert(point, from: self).y - text.textContainerOrigin.y
            let glyph = layout.glyphIndex(for: NSPoint(x: container.lineFragmentPadding, y: y), in: container,
                                          fractionOfDistanceThroughGlyph: nil)
            if glyph < layout.numberOfGlyphs {
                let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                if (fragment.minY..<fragment.maxY).contains(y), toggleFold(atCharacter: layout.characterIndexForGlyph(at: glyph)) { return }
            }
        }
        super.mouseDown(with: event)
    }

    private func sourceLine(for line: Int) -> Int {
        guard let mapped = folding?.sourceLines, mapped.indices.contains(line) else { return line }
        return mapped[line]
    }

    override func draw(_ dirtyRect: NSRect) {
        // Keep drawing inside the gutter even when a window-wide redraw shares the graphics context.
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        defer { NSGraphicsContext.restoreGraphicsState() }
        PanelPalette.Native.surface.setFill()
        rect.fill()
        PanelPalette.Native.track.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
        guard let text, let scrollView, let layout = text.layoutManager, let container = text.textContainer,
              let lines, lines.length == text.textStorage?.length else { return }
        let origin = text.textContainerOrigin
        let visible = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            guard range.length > 0 else { return }
            let offset = layout.characterIndexForGlyph(at: range.location)
            let line = lines.index(at: offset)
            guard lines.starts[line] == offset else { return } // Soft wraps don't get a second line number.
            self.drawLabel(line, fragment: fragment, origin: origin, text: text, dirty: rect)
        }
        if lines.starts.last == lines.length && (lastPage || lines.length == 0) {
            // Empty documents and the blank line after a trailing newline have no glyphs.
            let extra = layout.extraLineFragmentRect
            if layout.extraLineFragmentTextContainer === container, extra.height > 0 {
                drawLabel(lines.starts.count - 1, fragment: extra, origin: origin, text: text, dirty: rect)
            } else if lines.length == 0, let font = text.font {
                let empty = NSRect(x: 0, y: 0, width: 0, height: layout.defaultLineHeight(for: font))
                drawLabel(0, fragment: empty, origin: origin, text: text, dirty: rect)
            }
        }
    }

    private func drawLabel(_ line: Int, fragment: NSRect, origin: NSPoint, text: NSTextView, dirty: NSRect) {
        let y = convert(NSPoint(x: 0, y: fragment.minY + origin.y), from: text).y
        let row = NSRect(x: bounds.minX, y: y, width: bounds.width - 1, height: fragment.height)
        guard row.intersects(dirty) else { return }
        if line == activeLine {
            PanelPalette.Native.selected.setFill()
            row.fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: labelFont, .foregroundColor: line == activeLine ? PanelPalette.Native.accent : PanelPalette.Native.muted,
        ]
        let original = sourceLine(for: line)
        let label = String(firstLine + original) as NSString
        let size = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: row.maxX - 9 - size.width, y: y + (fragment.height - size.height) / 2), withAttributes: attributes)
        guard let closed = folding?.isFolded(original) else { return }
        let x = row.minX + foldLane / 2
        let mid = row.midY
        let marker = NSBezierPath()
        marker.lineWidth = 1.35
        marker.lineCapStyle = .round
        marker.lineJoinStyle = .round
        if closed {
            marker.move(to: NSPoint(x: x - 2, y: mid - 3))
            marker.line(to: NSPoint(x: x + 1, y: mid))
            marker.line(to: NSPoint(x: x - 2, y: mid + 3))
        } else {
            marker.move(to: NSPoint(x: x - 3, y: mid - 1.5))
            marker.line(to: NSPoint(x: x, y: mid + 1.5))
            marker.line(to: NSPoint(x: x + 3, y: mid - 1.5))
        }
        (closed ? PanelPalette.Native.accent : PanelPalette.Native.muted).setStroke()
        marker.stroke()
    }
}
