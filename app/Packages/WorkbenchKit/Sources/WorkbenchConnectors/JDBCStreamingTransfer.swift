import CryptoKit
import Darwin
import Foundation
import WorkbenchCore
import zlib

/// Procedural-aware SQL splitter supporting quotes, `--` / `#` / `/*...*/` comments,
/// PostgreSQL `$tag$...$tag$`, MySQL `DELIMITER`, `BEGIN...END` procedural blocks, and T-SQL `GO` batch lines.
public enum JDBCSQLStatementSplitter {
    public static func split(_ sql: String) -> [String] {
        // Pre-pass: honor MySQL `DELIMITER <token>` and T-SQL standalone `GO` lines while preserving bodies.
        var normalizedBlocks: [(body: String, customDelimiter: String?)] = []
        var currentDelimiter = ";"
        var buffer: [String] = []
        let rawLines = sql.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        func flushBuffer(forceCustom: Bool) {
            guard !buffer.isEmpty else { return }
            let text = buffer.joined(separator: "\n")
            buffer.removeAll(keepingCapacity: true)
            normalizedBlocks.append((text, forceCustom || currentDelimiter != ";" ? currentDelimiter : nil))
        }

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let upper = trimmed.uppercased()
            if upper.hasPrefix("DELIMITER ") {
                flushBuffer(forceCustom: currentDelimiter != ";")
                let nextDelim = String(trimmed.dropFirst("DELIMITER ".count)).trimmingCharacters(in: .whitespaces)
                if !nextDelim.isEmpty {
                    currentDelimiter = nextDelim
                }
                continue
            }
            // Standalone T-SQL `GO` or `GO <count>` batch separator (only when delimiter is standard `;`)
            if currentDelimiter == ";",
               (upper == "GO" || (upper.hasPrefix("GO ") && upper.dropFirst(3).trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber))) {
                flushBuffer(forceCustom: false)
                continue
            }
            buffer.append(line)
        }
        flushBuffer(forceCustom: currentDelimiter != ";")

        var statements: [String] = []
        for block in normalizedBlocks {
            if let custom = block.customDelimiter, custom != ";" {
                for piece in block.body.components(separatedBy: custom) {
                    var clean = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.hasSuffix(";") {
                        // Keep trailing `;` inside `END;` procedural definitions intact.
                    }
                    clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { statements.append(clean) }
                }
            } else {
                statements.append(contentsOf: splitStandardBlock(block.body))
            }
        }
        return statements
    }

    private static func splitStandardBlock(_ sql: String) -> [String] {
        let chars = Array(sql.unicodeScalars)
        var statements: [String] = []
        var start = 0
        var i = 0
        var inSingle = false
        var inDouble = false
        var inBacktick = false
        var inBracket = false
        var dollarTag: String?
        var beginEndDepth = 0
        var inProceduralHeader = false

        func isWordBoundary(_ idx: Int) -> Bool {
            guard idx >= 0 && idx < chars.count else { return true }
            let s = chars[idx]
            return !(s.properties.isAlphabetic || ("0"..."9").contains(s) || s == "_")
        }

        func readUpperWord(at idx: Int) -> (word: String, next: Int)? {
            guard idx < chars.count, isWordBoundary(idx - 1),
                  chars[idx].properties.isAlphabetic || chars[idx] == "_" else { return nil }
            var j = idx
            while j < chars.count && (chars[j].properties.isAlphabetic || ("0"..."9").contains(chars[j]) || chars[j] == "_") {
                j += 1
            }
            return (String(String.UnicodeScalarView(chars[idx..<j])).uppercased(), j)
        }

        func nextUpperWord(after idx: Int) -> String? {
            var k = idx
            while k < chars.count && (chars[k] == " " || chars[k] == "\t" || chars[k] == "\n" || chars[k] == "\r") {
                k += 1
            }
            return readUpperWord(at: k)?.word
        }

        func appendSlice(end: Int) {
            guard end > start else { return }
            let text = String(String.UnicodeScalarView(chars[start..<end])).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { statements.append(text) }
        }

        while i < chars.count {
            let c = chars[i]
            if let tag = dollarTag {
                if c == "$" {
                    let tagScalars = Array(tag.unicodeScalars)
                    if i + tagScalars.count <= chars.count && Array(chars[i..<(i + tagScalars.count)]) == tagScalars {
                        dollarTag = nil
                        i += tagScalars.count
                        continue
                    }
                }
                i += 1
                continue
            }
            if inSingle {
                if c == "'" {
                    if i + 1 < chars.count && chars[i + 1] == "'" { i += 2; continue }
                    inSingle = false
                } else if c == "\\" && i + 1 < chars.count {
                    i += 2; continue
                }
                i += 1
                continue
            }
            if inDouble {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { i += 2; continue }
                    inDouble = false
                }
                i += 1
                continue
            }
            if inBacktick {
                if c == "`" {
                    if i + 1 < chars.count && chars[i + 1] == "`" { i += 2; continue }
                    inBacktick = false
                }
                i += 1
                continue
            }
            if inBracket {
                if c == "]" {
                    if i + 1 < chars.count && chars[i + 1] == "]" { i += 2; continue }
                    inBracket = false
                }
                i += 1
                continue
            }

            if (c == "-" && i + 1 < chars.count && chars[i + 1] == "-") || c == "#" {
                i += (c == "#" ? 1 : 2)
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "$" {
                var j = i + 1
                while j < chars.count && (chars[j].properties.isAlphabetic || ("0"..."9").contains(chars[j]) || chars[j] == "_") {
                    j += 1
                }
                if j < chars.count && chars[j] == "$" {
                    dollarTag = String(String.UnicodeScalarView(chars[i...j]))
                    i = j + 1
                    continue
                }
            }

            if let (word, nextIdx) = readUpperWord(at: i) {
                if word == "CREATE" || word == "ALTER" {
                    if let objWord = nextUpperWord(after: nextIdx),
                       ["PROCEDURE", "FUNCTION", "TRIGGER", "PACKAGE", "OR", "DEFINER", "AGGREGATE"].contains(objWord) {
                        inProceduralHeader = true
                    }
                } else if word == "BEGIN" {
                    let following = nextUpperWord(after: nextIdx) ?? ""
                    let isTxBegin = !inProceduralHeader && beginEndDepth == 0
                        && (following.isEmpty || ["TRANSACTION", "WORK", "DEFERRED", "IMMEDIATE", "EXCLUSIVE"].contains(following)
                            || (nextIdx < chars.count && chars[nextIdx] == ";"))
                    if !isTxBegin {
                        beginEndDepth += 1
                    }
                } else if word == "CASE" && (beginEndDepth > 0 || inProceduralHeader) {
                    // Note: PL/SQL & MySQL `END CASE` closes `CASE`; regular `CASE ... END` in expressions also increments/decrements cleanly unless followed by `CASE`/`IF`/`LOOP`.
                } else if word == "END" && beginEndDepth > 0 {
                    let following = nextUpperWord(after: nextIdx) ?? ""
                    if !["IF", "LOOP", "CASE", "WHILE", "REPEAT"].contains(following) {
                        beginEndDepth = max(0, beginEndDepth - 1)
                    }
                }
                i = nextIdx
                continue
            }

            switch c {
            case "'": inSingle = true
            case "\"": inDouble = true
            case "`": inBacktick = true
            case "[": inBracket = true
            case ";":
                if beginEndDepth == 0 {
                    appendSlice(end: i)
                    start = i + 1
                    inProceduralHeader = false
                }
            default: break
            }
            i += 1
        }
        appendSlice(end: chars.count)
        return statements
    }
}

enum JDBCStreamingTransfer {
    static func exportRows(
        engine: JDBCEngine,
        targetTable: String,
        columns: [String],
        destPath: String,
        format: String,
        nextRow: () throws -> [TabularCell]?
    ) throws -> JDBCExportResponse {
        let url = URL(fileURLWithPath: destPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        var written: Int64 = 0
        func write(_ data: Data) throws {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
        }
        func writeString(_ text: String) throws {
            try write(Data(text.utf8))
        }

        var rowsExported: Int64 = 0
        switch format.lowercased() {
        case "csv":
            try writeString(columns.map(csvEscape).joined(separator: ",") + "\r\n")
            while let row = try nextRow() {
                try Task.checkCancellation()
                let line = row.map { $0.kind == .null ? "" : csvEscape($0.value) }.joined(separator: ",") + "\r\n"
                try writeString(line)
                rowsExported += 1
            }

        case "json":
            try writeString("[\n")
            while let row = try nextRow() {
                try Task.checkCancellation()
                if rowsExported > 0 { try writeString(",\n") }
                try writeString("  " + rowJSONObject(columns: columns, row: row))
                rowsExported += 1
            }
            try writeString(rowsExported > 0 ? "\n]\n" : "]\n")

        case "ndjson":
            while let row = try nextRow() {
                try Task.checkCancellation()
                try writeString(rowJSONObject(columns: columns, row: row) + "\n")
                rowsExported += 1
            }

        case "sql":
            let quotedCols = columns.map { quoteIdent($0, engine: engine) }.joined(separator: ", ")
            while let row = try nextRow() {
                try Task.checkCancellation()
                let vals = row.map { sqlLiteral($0, engine: engine) }.joined(separator: ", ")
                try writeString("INSERT INTO \(targetTable) (\(quotedCols)) VALUES (\(vals));\n")
                rowsExported += 1
            }

        case "xlsx":
            let (count, xlsxData) = try buildMinimalXLSX(columns: columns, nextRow: nextRow)
            rowsExported = count
            try write(xlsxData)

        default:
            throw JDBCError(localizing: "不支持的导出格式。")
        }

        try handle.synchronize()
        return JDBCExportResponse(rowsExported: rowsExported, bytesWritten: written)
    }

    static func parseImportRows(filePath: String, format: String, hasHeader: Bool,
                                nullTokens: [String]?) throws -> (headers: [String]?, rows: [[String?]]) {
        let url = URL(fileURLWithPath: filePath)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 64 * 1024 * 1024 else {
            throw JDBCError(localizing: "导入文件超过 64 MiB 上限。")
        }
        let nulls = Set(nullTokens ?? ["", "NULL", "\\N"])
        switch format.lowercased() {
        case "csv":
            guard let text = String(data: data, encoding: .utf8) else {
                throw JDBCError(localizing: "导入文件必须是有效的 UTF-8 文本。")
            }
            let rawRows = parseCSV(text)
            guard !rawRows.isEmpty else { return (nil, []) }
            if hasHeader {
                let headers = rawRows[0]
                let mapped: [[String?]] = rawRows.dropFirst().map { r in
                    r.map { token in nulls.contains(token) ? nil : token }
                }
                return (headers, mapped)
            } else {
                let mapped: [[String?]] = rawRows.map { r in
                    r.map { token in nulls.contains(token) ? nil : token }
                }
                return (nil, mapped)
            }

        case "json":
            if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                guard let first = arr.first else { return ([], []) }
                var orderedKeys: [String] = Array(first.keys).sorted()
                var keySet = Set(orderedKeys)
                for item in arr.dropFirst() {
                    for k in item.keys.sorted() where keySet.insert(k).inserted { orderedKeys.append(k) }
                }
                let rows: [[String?]] = arr.map { obj in
                    orderedKeys.map { key -> String? in
                        guard let val = obj[key], !(val is NSNull) else { return nil }
                        if let str = val as? String { return str }
                        if let num = val as? NSNumber { return num.stringValue }
                        if JSONSerialization.isValidJSONObject(val),
                           let bytes = try? JSONSerialization.data(withJSONObject: val) {
                            return String(decoding: bytes, as: UTF8.self)
                        }
                        return String(describing: val)
                    }
                }
                return (orderedKeys, rows)
            }
            // Also support NDJSON lines
            guard let text = String(data: data, encoding: .utf8) else {
                throw JDBCError(localizing: "JSON 导入文件无效。")
            }
            var dicts: [[String: Any]] = []
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
                    throw JDBCError(localizing: "JSON 导入文件包含无效对象行。")
                }
                dicts.append(obj)
            }
            guard let first = dicts.first else { return ([], []) }
            let keys = Array(first.keys).sorted()
            let rows: [[String?]] = dicts.map { obj in
                keys.map { key -> String? in
                    guard let val = obj[key], !(val is NSNull) else { return nil }
                    if let str = val as? String { return str }
                    if let num = val as? NSNumber { return num.stringValue }
                    if JSONSerialization.isValidJSONObject(val),
                       let bytes = try? JSONSerialization.data(withJSONObject: val) {
                        return String(decoding: bytes, as: UTF8.self)
                    }
                    return String(describing: val)
                }
            }
            return (keys, rows)

        default:
            throw JDBCError(localizing: "不支持的导入格式。")
        }
    }

    // MARK: - Helpers & OpenXML .xlsx ZIP Builder

    private static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    private static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { field.append("\""); i += 2; continue }
                    inQuotes = false
                } else {
                    field.append(c)
                }
            } else {
                if c == "\"" && field.isEmpty {
                    inQuotes = true
                } else if c == "," {
                    row.append(field); field = ""
                } else if c == "\r\n" || c == "\n" || c == "\r" {
                    row.append(field); field = ""
                    if !(row.count == 1 && row[0].isEmpty && i == chars.count - 1) {
                        rows.append(row)
                    }
                    row = []
                } else {
                    field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private static func rowJSONObject(columns: [String], row: [TabularCell]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(columns.count)
        for (idx, col) in columns.enumerated() {
            let key = jsonString(col)
            guard idx < row.count else { parts.append("\(key):null"); continue }
            let cell = row[idx]
            switch cell.kind {
            case .null:
                parts.append("\(key):null")
            case .number:
                if Double(cell.value)?.isFinite == true && !cell.value.hasPrefix("0") || cell.value == "0" || cell.value.hasPrefix("0.") {
                    parts.append("\(key):\(cell.value)")
                } else {
                    parts.append("\(key):\(jsonString(cell.value))")
                }
            default:
                parts.append("\(key):\(jsonString(cell.value))")
            }
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private static func jsonString(_ s: String) -> String {
        if let data = try? JSONEncoder().encode(s), let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        return "\"\""
    }

    static func quoteIdent(_ name: String, engine: JDBCEngine) -> String {
        switch engine {
        case .mysql, .mariadb, .clickHouse:
            return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
        case .sqlServer:
            return "[" + name.replacingOccurrences(of: "]", with: "]]") + "]"
        default:
            return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
    }

    static func sqlLiteral(_ cell: TabularCell, engine: JDBCEngine) -> String {
        switch cell.kind {
        case .null:
            return "NULL"
        case .number:
            if Double(cell.value)?.isFinite == true { return cell.value }
            return "'" + cell.value.replacingOccurrences(of: "'", with: "''") + "'"
        case .blob:
            if engine == .sqlite || engine == .mysql || engine == .mariadb {
                return "X'" + cell.value + "'"
            }
            return "'" + cell.value.replacingOccurrences(of: "'", with: "''") + "'"
        default:
            return "'" + cell.value.replacingOccurrences(of: "'", with: "''") + "'"
        }
    }

    private static func xmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default:
                let v = scalar.value
                if v == 0x9 || v == 0xA || v == 0xD || (0x20...0xD7FF).contains(v) || (0xE000...0xFFFD).contains(v) || (0x10000...0x10FFFF).contains(v) {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    private static func excelColumnName(_ index: Int) -> String {
        var n = index + 1
        var chars: [Character] = []
        while n > 0 {
            let rem = (n - 1) % 26
            chars.append(Character(UnicodeScalar(65 + rem)!))
            n = (n - 1) / 26
        }
        return String(chars.reversed())
    }

    private static func buildMinimalXLSX(columns: [String], nextRow: () throws -> [TabularCell]?) throws -> (Int64, Data) {
        var sheet = Data("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>".utf8)
        // Header row 1
        sheet.append(Data("<row r=\"1\">".utf8))
        for (cIdx, col) in columns.enumerated() {
            let ref = "\(excelColumnName(cIdx))1"
            sheet.append(Data("<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(xmlEscape(col))</t></is></c>".utf8))
        }
        sheet.append(Data("</row>".utf8))

        var count: Int64 = 0
        var excelRow = 2
        while let row = try nextRow() {
            try Task.checkCancellation()
            sheet.append(Data("<row r=\"\(excelRow)\">".utf8))
            for (cIdx, cell) in row.enumerated() where cell.kind != .null {
                let ref = "\(excelColumnName(cIdx))\(excelRow)"
                if cell.kind == .number, let d = Double(cell.value), d.isFinite, cell.value.count <= 15 {
                    sheet.append(Data("<c r=\"\(ref)\"><v>\(cell.value)</v></c>".utf8))
                } else {
                    sheet.append(Data("<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(xmlEscape(cell.value))</t></is></c>".utf8))
                }
            }
            sheet.append(Data("</row>".utf8))
            count += 1
            excelRow += 1
        }
        sheet.append(Data("</sheetData></worksheet>".utf8))

        let contentTypes = Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
        </Types>
        """.utf8)

        let rels = Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """.utf8)

        let workbook = Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets><sheet name="Result" sheetId="1" r:id="rId1"/></sheets>
        </workbook>
        """.utf8)

        let workbookRels = Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """.utf8)

        let styles = Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
          <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
          <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>
        </styleSheet>
        """.utf8)

        let archive = buildZIP([
            ("[Content_Types].xml", contentTypes),
            ("_rels/.rels", rels),
            ("xl/workbook.xml", workbook),
            ("xl/_rels/workbook.xml.rels", workbookRels),
            ("xl/styles.xml", styles),
            ("xl/worksheets/sheet1.xml", sheet)
        ])
        return (count, archive)
    }

    private static func buildZIP(_ entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let compressed = rawDeflate(entry.data)
            let useDeflate = compressed != nil && compressed!.count < entry.data.count
            let payload = useDeflate ? compressed! : entry.data
            let method: UInt16 = useDeflate ? 8 : 0
            let localOffset = UInt32(out.count)

            out.appendLE(UInt32(0x04034b50))
            out.appendLE(UInt16(20))
            out.appendLE(UInt16(0x0800)) // UTF-8 filename
            out.appendLE(method)
            out.appendLE(UInt16(0))
            out.appendLE(UInt16(0))
            out.appendLE(crc)
            out.appendLE(UInt32(payload.count))
            out.appendLE(UInt32(entry.data.count))
            out.appendLE(UInt16(nameBytes.count))
            out.appendLE(UInt16(0))
            out.append(nameBytes)
            out.append(payload)

            central.appendLE(UInt32(0x02014b50))
            central.appendLE(UInt16(20))
            central.appendLE(UInt16(20))
            central.appendLE(UInt16(0x0800))
            central.appendLE(method)
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(crc)
            central.appendLE(UInt32(payload.count))
            central.appendLE(UInt32(entry.data.count))
            central.appendLE(UInt16(nameBytes.count))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt32(0))
            central.appendLE(localOffset)
            central.append(nameBytes)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        out.appendLE(UInt32(0x06054b50))
        out.appendLE(UInt16(0))
        out.appendLE(UInt16(0))
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt32(central.count))
        out.appendLE(cdOffset)
        out.appendLE(UInt16(0))
        return out
    }

    private static func rawDeflate(_ source: Data) -> Data? {
        guard !source.isEmpty else { return nil }
        var stream = z_stream()
        let initRC = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initRC == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        let bound = Int(deflateBound(&stream, uLong(source.count)))
        var dst = Data(count: max(bound, 64))
        let status: Int32 = source.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) -> Int32 in
            dst.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) -> Int32 in
                guard let srcPtr = srcRaw.bindMemory(to: Bytef.self).baseAddress,
                      let dstPtr = dstRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcPtr)
                stream.avail_in = uInt(source.count)
                stream.next_out = dstPtr
                stream.avail_out = uInt(bound)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        return dst.prefix(Int(stream.total_out))
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            var idx = (crc ^ UInt32(byte)) & 0xFF
            for _ in 0..<8 {
                idx = (idx & 1) != 0 ? (idx >> 1) ^ 0xEDB8_8320 : (idx >> 1)
            }
            crc = (crc >> 8) ^ idx
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
