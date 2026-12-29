import SwiftUI

/// Native, selectable Markdown. No web views, executable HTML or automatic resource loads.
struct WorkbenchMarkdown: View, Equatable {
    let source: String
    let allowsWebLinks: Bool

    init(source: String, allowsWebLinks: Bool = false) {
        self.source = source
        self.allowsWebLinks = allowsWebLinks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(WorkbenchMarkdownDocument(source).blocks) { block in
                switch block.content {
                case .prose(let text, let level, let depth, let marker, let quoted):
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if let marker {
                            switch marker {
                            case .text(let str):
                                Text(verbatim: str).font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PanelPalette.accent)
                            case .checkbox(let checked):
                                WorkbenchSVGIcon(checked ? "square-check" : "square", size: 12)
                                    .foregroundStyle(checked ? PanelPalette.good : PanelPalette.muted)
                                    .offset(y: 1.5)
                            }
                        } else if depth > 0 {
                            Color.clear.frame(width: 9, height: 1).accessibilityHidden(true)
                        }
                        inline(text).font(.system(size: level == 0 ? 12 : level <= 2 ? 15 : 13,
                                                  weight: level == 0 ? .regular : .semibold))
                            .lineSpacing(2)
                            .accessibilityAddTraits(level == 0 ? [] : .isHeader)
                    }
                    .padding(.leading, CGFloat(min(max(0, depth - 1), 3)) * 9)
                    .padding(.leading, quoted ? 8 : 0)
                    .overlay(alignment: .leading) {
                        if quoted { RoundedRectangle(cornerRadius: 1).fill(PanelPalette.accent.opacity(0.55)).frame(width: 2) }
                    }
                case .code(let text, let language):
                    VStack(alignment: .leading, spacing: 5) {
                        if let language, !language.isEmpty {
                            PanelNote(verbatim: language)
                        }
                        Text(verbatim: text).font(.system(size: 11, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(PanelPalette.track).allowsHitTesting(false) }
                case .rule:
                    PanelRule()
                case .table(let columns, let rows):
                    ViewThatFits(in: .horizontal) {
                        table(columns, rows: rows)
                        ScrollView(.horizontal) { table(columns, rows: rows) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelPalette.surface, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func table(_ columns: [PresentationIntent.TableColumn], rows: [WorkbenchMarkdownDocument.Row]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(rows) { row in
                GridRow {
                    ForEach(row.cells.indices, id: \.self) { index in
                        inline(row.cells[index]).font(.system(size: 11, weight: row.isHeader ? .semibold : .regular))
                            .foregroundStyle(row.isHeader ? PanelPalette.accent : PanelPalette.ink)
                            .gridColumnAlignment(columnAlignment(columns[index]))
                    }
                }
                if row.isHeader { PanelRule().gridCellUnsizedAxes(.horizontal) }
            }
        }.padding(8)
    }

    private func columnAlignment(_ column: PresentationIntent.TableColumn) -> HorizontalAlignment {
        switch column.alignment {
        case .center: .center
        case .right: .trailing
        default: .leading
        }
    }

    private func inline(_ source: AttributedString) -> Text { Text(styledInline(source)) }

    func styledInline(_ source: AttributedString) -> AttributedString {
        var text = source
        for run in Array(text.runs) {
            let range = run.range
            if let url = run.link {
                text[range].foregroundColor = PanelPalette.accent
                if !allowsWebLinks || !["https", "http"].contains(url.scheme?.lowercased() ?? "")
                    || url.host == nil || url.user != nil || url.password != nil {
                    text[range].link = nil
                } else {
                    text[range].underlineStyle = .single
                }
            }
            if run.imageURL != nil {
                text[range].imageURL = nil
                text[range].link = nil
                text[range].foregroundColor = PanelPalette.muted
            }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true {
                text[range].strikethroughStyle = .single
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                text[range].font = .system(size: 11, weight: .medium, design: .monospaced)
                text[range].foregroundColor = PanelPalette.accent
            }
        }
        return text
    }
}

struct WorkbenchMarkdownDocument {
    struct Row: Identifiable {
        let id: Int
        let isHeader: Bool
        var cells: [AttributedString]
    }

    struct Block: Identifiable {
        enum ListMarker: Equatable {
            case text(String)
            case checkbox(Bool)
        }
        enum Content {
            case prose(AttributedString, level: Int, depth: Int, marker: ListMarker?, quoted: Bool)
            case code(String, language: String?)
            case rule
            case table([PresentationIntent.TableColumn], [Row])
        }
        let id: Int
        var content: Content
    }

    private struct Segment {
        let components: [PresentationIntent.IntentType]
        var text: AttributedString
    }

    let blocks: [Block]

    init(_ source: String) {
        var rendered: [Block] = []
        var seenListItems: Set<Int> = []
        for segment in Self.segments(source) {
            let path = segment.components
            if case .tableCell(let column) = path.first?.kind,
               let table = path.first(where: { if case .table = $0.kind { true } else { false } }),
               case .table(let columns) = table.kind, columns.indices.contains(column),
               let row = path.first(where: { switch $0.kind { case .tableHeaderRow, .tableRow: true; default: false } }) {
                let isHeader = if case .tableHeaderRow = row.kind { true } else { false }
                var rows: [Row] = []
                if let last = rendered.last, last.id == table.identity, case .table(_, let previous) = last.content {
                    rows = previous
                    rendered.removeLast()
                }
                if rows.last?.id != row.identity {
                    rows.append(Row(id: row.identity, isHeader: isHeader, cells: Array(repeating: AttributedString(), count: columns.count)))
                }
                rows[rows.count - 1].cells[column] = segment.text
                rendered.append(Block(id: table.identity, content: .table(columns, rows)))
                continue
            }
            let id = path.first?.identity ?? 0
            if case .codeBlock(let language) = path.first?.kind {
                let code = String(segment.text.characters)
                rendered.append(Block(id: id, content: .code(code.hasSuffix("\n") ? String(code.dropLast()) : code, language: language)))
            } else if case .thematicBreak = path.first?.kind {
                rendered.append(Block(id: id, content: .rule))
            } else {
                let level = if case .header(let level) = path.first?.kind { level } else { 0 }
                let quoted = path.contains { if case .blockQuote = $0.kind { true } else { false } }
                let items = path.indices.filter { if case .listItem = path[$0].kind { true } else { false } }
                var marker: Block.ListMarker?
                var text = segment.text
                if let item = items.first, case .listItem(let number) = path[item].kind,
                   seenListItems.insert(path[item].identity).inserted {
                    let parent = path.index(after: item)
                    let prefix = String(text.characters.prefix(4)).lowercased()
                    if path.indices.contains(parent), case .orderedList = path[parent].kind {
                        marker = .text("\(number).")
                    } else if prefix == "[ ] " || prefix == "[x] " {
                        marker = .checkbox(prefix == "[x] ")
                        let body = text.characters.index(text.startIndex, offsetBy: 4)
                        text = AttributedString(text[body...])
                    } else {
                        marker = .text("•")
                    }
                }
                rendered.append(Block(id: id, content: .prose(text, level: level, depth: items.count, marker: marker, quoted: quoted)))
            }
        }
        blocks = rendered
    }

    private static func segments(_ source: String) -> [Segment] {
        let parsed = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full))) ?? AttributedString(source)
        guard !parsed.characters.isEmpty else { return [Segment(components: [], text: AttributedString(source))] }
        var segments: [Segment] = []
        for run in parsed.runs {
            let path = run.presentationIntent?.components ?? []
            let text = AttributedString(parsed[run.range])
            if let last = segments.last, last.components.first?.identity == path.first?.identity {
                segments[segments.count - 1].text += text
            } else {
                segments.append(Segment(components: path, text: text))
            }
        }
        return segments
    }
}
