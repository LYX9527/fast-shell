import Foundation

/// The provider can ask for a deeper read without choosing SQL, raw values or an unbounded query.
enum DatabaseAIEvidenceDepth: String, Codable, Sendable {
    case preview, expanded, deep, profile

    var rowLimit: Int? {
        switch self {
        case .preview: 64
        case .expanded: 512
        case .deep: 4_096
        case .profile: nil
        }
    }
}

/// Driver aggregates stay local. Model notes contain only qualitative facts about approved fields.
struct DatabaseAISample: Sendable {
    struct Column: Sendable {
        let name: String
        let nulls: Int
        let distinct: Int
        let numericSigns: UInt8
    }
    let rows: Int
    let columns: [Column]
    let hasMore: Bool
}

struct DatabaseAISampleWarning: Sendable {
    let field: String
    let allNull: Bool

    var label: LocalizedStringResource {
        if allNull { return "\(field) 在样本中全为 NULL；请核对该筛选或聚合是否符合预期。" }
        return "\(field) 在样本中含 NULL；该筛选或聚合可能会忽略这些行。"
    }
}

struct DatabaseAIEvidenceSnapshot {
    struct Note: Encodable {
        enum Coverage: String, Encodable { case unavailable, noRows, partial, complete }
        enum Nulls: String, Encodable { case noneObserved, someObserved, allObserved }
        enum Variation: String, Encodable { case oneValueObserved, multipleValuesObserved }

        let field: DatabaseAIReference
        let depth: DatabaseAIEvidenceDepth
        let coverage: Coverage
        var nulls: Nulls? = nil
        var variation: Variation? = nil
        var negativeObserved: Bool? = nil
        var zeroObserved: Bool? = nil
        var positiveObserved: Bool? = nil
    }

    private var notes: [DatabaseAIReference: Note] = [:]
    private var attemptedDepth: [DatabaseAIReference: Int] = [:]

    var modelNotes: [Note] {
        notes.values.sorted { ($0.field.table, $0.field.column) < ($1.field.table, $1.field.column) }
    }

    /// Check against the scoped shape first. The JDBC worker rechecks the actual catalog and type.
    static func eligible(_ column: DatabaseAIColumn, in shape: DatabaseAITableShape) -> Bool {
        let protected = #/(?:password|passwd|credential|secret|token|salt|hash|key|email|phone|mobile|address|ssn|identity|passport|card|account|latitude|longitude|(?:^|_)id(?:$|_))/#
        return !column.primaryKey && column.name.lowercased().firstMatch(of: protected) == nil &&
            !shape.foreignKeys.contains { key in key.pairs.contains { $0.from.utf8.elementsEqual(column.name.utf8) } } &&
            (column.numeric || ["date", "datetime", "timestamp", "enum"].contains(column.type ?? ""))
    }

    func needsRead(_ field: DatabaseAIReference, at depth: DatabaseAIEvidenceDepth) -> Bool {
        guard let note = notes[field] else { return true }
        return note.coverage == .partial && (attemptedDepth[field] ?? 0) < (depth.rowLimit ?? .max)
    }

    mutating func record(_ sample: DatabaseAISample?, fields: [(DatabaseAIReference, String)], at depth: DatabaseAIEvidenceDepth) {
        for (ref, name) in fields {
            attemptedDepth[ref] = depth.rowLimit ?? .max
            guard let sample, let column = sample.columns.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
                // Keep earlier observations if a deeper refresh times out or this field is no longer readable.
                if notes[ref] == nil { notes[ref] = .init(field: ref, depth: depth, coverage: .unavailable) }
                continue
            }
            let coverage: Note.Coverage = sample.rows == 0 ? .noRows : sample.hasMore ? .partial : .complete
            var note = Note(field: ref, depth: depth, coverage: coverage)
            if sample.rows > 0 {
                note.nulls = column.nulls == 0 ? .noneObserved : column.nulls == sample.rows ? .allObserved : .someObserved
                if column.distinct > 0 {
                    note.variation = column.distinct == 1 ? .oneValueObserved : .multipleValuesObserved
                }
                if column.numericSigns != 0 {
                    note.negativeObserved = column.numericSigns & 1 != 0
                    note.zeroObserved = column.numericSigns & 2 != 0
                    note.positiveObserved = column.numericSigns & 4 != 0
                }
            }
            notes[ref] = note
        }
    }

    func warnings(for fields: Set<DatabaseAIReference>, in shapes: [Int: DatabaseAITableShape]) -> [DatabaseAISampleWarning] {
        modelNotes.compactMap { note in
            guard fields.contains(note.field), note.nulls == .someObserved || note.nulls == .allObserved,
                  let shape = shapes[note.field.table], let column = shape.columns.first(where: { $0.id == note.field.column }) else { return nil }
            return .init(field: "\(shape.table.name).\(column.name)", allNull: note.nulls == .allObserved)
        }
    }
}
