import Foundation
import WorkbenchConnectors

extension DatabaseSessionModel {
    func refreshTable(_ id: UUID) { changeTable(id) { _ in } }

    func applyRules(_ options: JDBCTableRequest, document id: UUID) {
        changeTable(id) { table in
            table.request = options
            table.request.offset = 0
            table.previousOffsets = []
        }
    }

    func sortTable(_ id: UUID, column: Int) {
        changeTable(id) { table in
            if let first = table.request.sorts.first, first.column == column {
                table.request.sorts = first.ascending ? [JDBCSort(column: column, ascending: false)] : []
            } else { table.request.sorts = [JDBCSort(column: column)] }
            table.request.offset = 0
            table.previousOffsets = []
        }
    }

    func pageTable(_ id: UUID, forward: Bool) {
        guard let document = documents.first(where: { $0.id == id }), case let .table(table) = document.content,
              let page = table.page else { return }
        if forward {
            let nextOffset = table.request.offset + page.result.rows.count
            guard page.result.truncated, nextOffset > table.request.offset, nextOffset <= 1_000_000 else { return }
            changeTable(id) { table in
                table.previousOffsets.append(table.request.offset)
                table.request.offset = nextOffset
            }
        } else if !table.previousOffsets.isEmpty {
            changeTable(id) { table in
                table.request.offset = table.previousOffsets.removeLast()
            }
        }
    }
}
