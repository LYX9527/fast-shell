package sqlplugin

import (
	"context"
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	MaxBatchEdits   = 1000
	MaxBatchInserts = 500
	BatchCellMax    = 4 * 1024 * 1024
)

type batchCellAssignment struct {
	colIdx int
	isNull bool
	val    *TypedValue
}

type batchRowUpdate struct {
	rowIdx     int
	assigns    []batchCellAssignment
	where      string
	locator    []any
	fullRow    bool
	execSQL    string
	displaySQL string
}

func (m *Mutations) BatchEdit(ctx context.Context, r *WireReader, w *WireWriter, apply bool) error {
	snapID, err := r.ReadU32()
	if err != nil {
		return err
	}
	countRaw, err := r.ReadI32()
	if err != nil {
		return err
	}
	count, err := Bounded(int(countRaw), 1, MaxBatchEdits)
	if err != nil {
		return err
	}

	snap := m.snapshots.Get(snapID)
	if snapID == 0 || !m.session.EditContext() {
		m.snapshots.Remove(snapID)
		return Reject(ErrEditUnavailable)
	}
	if snap == nil || time.Since(snap.CreatedAt) > SnapshotTTL {
		m.snapshots.Remove(snapID)
		return Reject(ErrEditSnapshot)
	}
	shape := snap.Shape

	type cellCoord struct {
		row int
		col int
	}
	seen := make(map[cellCoord]bool, count)
	byRow := make(map[int][]batchCellAssignment)
	var rowOrder []int

	for i := 0; i < count; i++ {
		rowRaw, err := r.ReadI32()
		if err != nil {
			return err
		}
		colRaw, err := r.ReadI32()
		if err != nil {
			return err
		}
		isNull, err := r.ReadBool()
		if err != nil {
			return err
		}
		replacement, err := r.ReadText(BatchCellMax, true)
		if err != nil {
			return err
		}
		rowIdx := int(rowRaw)
		colIdx := int(colRaw)
		if rowIdx < 0 || rowIdx >= len(snap.Rows) || colIdx < 0 || colIdx >= len(shape.Columns) ||
			rowIdx >= len(snap.Eligible) || colIdx >= len(snap.Eligible[rowIdx]) || !snap.Eligible[rowIdx][colIdx] {
			return Reject(ErrEditUnavailable)
		}
		coord := cellCoord{row: rowIdx, col: colIdx}
		if seen[coord] {
			return Reject(ErrInvalid)
		}
		seen[coord] = true

		col := shape.Columns[colIdx]
		if !m.rules.Writable(shape, colIdx) {
			return Reject(ErrEditUnavailable)
		}
		if isNull && (!col.Nullable || replacement != "") {
			return Reject(ErrFilterValue)
		}
		longText := col.Type == ValText || col.Type == ValMySQLJSON
		if !longText && (len(replacement) > ValueMax || strings.IndexByte(replacement, 0) >= 0) {
			return Reject(ErrFilterValue)
		}
		var repVal *TypedValue
		if !isNull {
			tv, err := ParseTypedValue(m.session.Engine, col, replacement)
			if err != nil {
				return err
			}
			if col.Type == ValMySQLJSON {
				var parsed any
				if json.Unmarshal([]byte(replacement), &parsed) != nil {
					return Reject(ErrFilterValue)
				}
			}
			repVal = &tv
		}
		if _, exists := byRow[rowIdx]; !exists {
			rowOrder = append(rowOrder, rowIdx)
		}
		byRow[rowIdx] = append(byRow[rowIdx], batchCellAssignment{
			colIdx: colIdx,
			isNull: isNull,
			val:    repVal,
		})
	}
	if err := r.RequireEnd(); err != nil {
		return err
	}

	sort.Ints(rowOrder)
	updates := make([]batchRowUpdate, 0, len(rowOrder))
	for _, rowIdx := range rowOrder {
		assigns := byRow[rowIdx]
		sort.Slice(assigns, func(i, j int) bool { return assigns[i].colIdx < assigns[j].colIdx })
		origRow := snap.Rows[rowIdx]
		fullRow := !m.rules.HasPrimaryLocator(shape, origRow)
		if fullRow && (!m.session.Engine.IsMySQLFamily() || !shape.MutationTable || !m.rules.CanLocateFullRow(shape, origRow)) {
			return Reject(ErrEditUnavailable)
		}
		var where string
		var locator []any
		if fullRow {
			where, locator, err = m.mysqlFullRowWhere(shape, origRow)
		} else {
			where = keyWhere(shape)
			locator, err = ExtractRowKeys(m.session.Engine, shape, origRow)
		}
		if err != nil {
			return err
		}
		setParts := make([]string, len(assigns))
		for idx, a := range assigns {
			setParts[idx] = shape.ColumnIdent(a.colIdx) + " = ?"
		}
		execSQL := "UPDATE " + m.session.Engine.EditSource(shape) + " SET " + strings.Join(setParts, ", ") + " WHERE " + where
		if fullRow {
			execSQL += " LIMIT 1"
		}
		updates = append(updates, batchRowUpdate{
			rowIdx:     rowIdx,
			assigns:    assigns,
			where:      where,
			locator:    locator,
			fullRow:    fullRow,
			execSQL:    execSQL,
			displaySQL: m.session.Engine.RebindPlaceholders(execSQL),
		})
	}

	qctx, cancel := m.session.QueryContext(ctx, 45)
	defer cancel()

	if !apply {
		if err := m.verifyLiveShape(qctx, shape); err != nil {
			return err
		}
		for _, u := range updates {
			if err := m.verifyRowAssignCells(qctx, m.session.DB(), shape, u.where, u.locator, u.assigns, snap.Rows[u.rowIdx]); err != nil {
				return err
			}
		}
		w.WriteText(formatBatchPreviewSQL(updatesToSQL(updates)))
		return nil
	}

	tx, err := m.session.DB().BeginTx(qctx, nil)
	if err != nil {
		return m.session.WrapError(err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	if err := m.verifyLiveShape(qctx, shape); err != nil {
		m.snapshots.Clear()
		return err
	}
	for _, u := range updates {
		if err := m.verifyRowAssignCells(qctx, tx, shape, u.where, u.locator, u.assigns, snap.Rows[u.rowIdx]); err != nil {
			m.snapshots.Clear()
			return err
		}
		args := make([]any, 0, len(u.assigns)+len(u.locator))
		for _, a := range u.assigns {
			if a.val == nil {
				args = append(args, nil)
			} else {
				args = append(args, a.val.Raw)
			}
		}
		args = append(args, u.locator...)
		res, err := tx.ExecContext(qctx, u.displaySQL, args...)
		if err != nil {
			m.snapshots.Clear()
			return m.wrapMutationError(err)
		}
		affected, err := res.RowsAffected()
		if err != nil || affected != 1 {
			m.snapshots.Clear()
			return Reject(ErrEditConflict)
		}
	}
	if err := tx.Commit(); err != nil {
		m.snapshots.Clear()
		return m.wrapMutationError(err)
	}
	committed = true
	m.snapshots.Clear()
	w.WriteI64(int64(count))
	return nil
}

func (m *Mutations) verifyRowAssignCells(ctx context.Context, q queryRunner, shape *TableShape, where string, locator []any, assigns []batchCellAssignment, origRow []Cell) error {
	projs := make([]string, len(assigns))
	for i, a := range assigns {
		projs[i] = shape.Projection(a.colIdx)
	}
	query := "SELECT " + strings.Join(projs, ", ") + " FROM " + m.session.Engine.EditSource(shape) + " WHERE " + where
	rows, err := q.QueryContext(ctx, m.session.Engine.RebindPlaceholders(query), locator...)
	if err != nil {
		return m.wrapMutationError(err)
	}
	defer rows.Close()
	res, _, _, err := ReadRows(rows, 2, 0, CellMax, false, false)
	if err != nil {
		return err
	}
	if len(res.Rows) == 0 {
		return Reject(ErrEditConflict)
	}
	if len(res.Rows) > 1 {
		return Reject(ErrEditAmbiguous)
	}
	for i, a := range assigns {
		if !sameCellValue(m.session.Engine, shape.Columns[a.colIdx], origRow[a.colIdx], res.Rows[0][i]) {
			return Reject(ErrEditConflict)
		}
	}
	return nil
}

func (m *Mutations) BatchInsert(ctx context.Context, r *WireReader, w *WireWriter, apply bool) error {
	if !m.session.EditContext() {
		return Reject(ErrMutationUnavailable)
	}
	handle, err := r.ReadI32()
	if err != nil {
		return err
	}
	obj, err := m.catalog.Object(handle)
	if err != nil {
		return err
	}
	if !IsBaseTable(obj) {
		return Reject(ErrMutationUnavailable)
	}
	rowCountRaw, err := r.ReadI32()
	if err != nil {
		return err
	}
	rowCount, err := Bounded(int(rowCountRaw), 1, MaxBatchInserts)
	if err != nil {
		return err
	}

	qctx, cancel := m.session.QueryContext(ctx, 45)
	defer cancel()

	shape, err := m.catalog.FreshShape(qctx, obj)
	if err != nil {
		return err
	}
	if !shape.MutationTable || !m.catalog.CompleteMySQLMutationShape(qctx, shape) {
		return Reject(ErrMutationUnavailable)
	}
	colFlags := m.rules.InsertColumns(shape)
	if len(colFlags) == 0 {
		return Reject(ErrMutationUnavailable)
	}
	// Allow explicit PK insert when pasting copied rows on engines that permit explicit auto-inc/serial values
	allowsExplicitAutoPK := m.session.Engine != EngineSQLServer

	plans := make([]plannedInsert, 0, rowCount)
	for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
		cCountRaw, err := r.ReadI32()
		if err != nil {
			return err
		}
		cCount, err := Bounded(int(cCountRaw), 0, ColMax)
		if err != nil {
			return err
		}
		supplied := make(map[int]TypedValue, cCount)
		suppliedNull := make(map[int]bool, cCount)
		for n := 0; n < cCount; n++ {
			colRaw, err := r.ReadI32()
			if err != nil {
				return err
			}
			colIdx, err := Bounded(int(colRaw), 0, len(colFlags)-1)
			if err != nil {
				return err
			}
			if _, dup := supplied[colIdx]; dup || suppliedNull[colIdx] {
				return Reject(ErrInvalid)
			}
			isNull, err := r.ReadBool()
			if err != nil {
				return err
			}
			col := shape.Columns[colIdx]
			explicitAutoPK := allowsExplicitAutoPK && (col.GeneratedKey || col.SequenceDefault) && col.Type != ValUnknown
			if (colFlags[colIdx]&InsertFlagValue) == 0 && !explicitAutoPK {
				return Reject(ErrMutationUnavailable)
			}
			if isNull {
				if (colFlags[colIdx] & InsertFlagNull) == 0 {
					return Reject(ErrInsertRequired)
				}
				suppliedNull[colIdx] = true
				supplied[colIdx] = TypedValue{Raw: nil}
			} else {
				txt, err := r.ReadText(BatchCellMax, true)
				if err != nil {
					return err
				}
				longText := col.Type == ValText || col.Type == ValMySQLJSON
				if !longText && (len(txt) > ValueMax || strings.IndexByte(txt, 0) >= 0) {
					return Reject(ErrFilterValue)
				}
				tv, err := ParseTypedValue(m.session.Engine, col, txt)
				if err != nil {
					return err
				}
				if col.Type == ValMySQLJSON {
					var parsed any
					if json.Unmarshal([]byte(txt), &parsed) != nil {
						return Reject(ErrFilterValue)
					}
				}
				supplied[colIdx] = tv
			}
		}
		for i, fl := range colFlags {
			if (fl&InsertFlagOmit) == 0 && !suppliedNull[i] {
				if _, ok := supplied[i]; !ok {
					return Reject(ErrInsertRequired)
				}
			}
		}
		orderedCols := make([]int, 0, len(supplied))
		for colIdx := range supplied {
			orderedCols = append(orderedCols, colIdx)
		}
		sort.Ints(orderedCols)

		values := make([]TypedValue, 0, len(orderedCols))
		colNames := make([]string, 0, len(orderedCols))
		placeholders := make([]string, 0, len(orderedCols))
		for _, colIdx := range orderedCols {
			values = append(values, supplied[colIdx])
			colNames = append(colNames, shape.ColumnIdent(colIdx))
			placeholders = append(placeholders, "?")
		}
		execSQL := "INSERT INTO " + shape.Qualified
		if len(orderedCols) == 0 {
			if m.session.Engine.IsMySQLFamily() {
				execSQL += " () VALUES ()"
			} else {
				execSQL += " DEFAULT VALUES"
			}
		} else {
			execSQL += " (" + strings.Join(colNames, ", ") + ") VALUES (" + strings.Join(placeholders, ", ") + ")"
		}
		plans = append(plans, plannedInsert{
			shape:      shape,
			cols:       orderedCols,
			values:     values,
			displaySQL: m.session.Engine.RebindPlaceholders(execSQL),
			execSQL:    execSQL,
		})
	}
	if err := r.RequireEnd(); err != nil {
		return err
	}

	if !apply {
		sqls := make([]string, len(plans))
		for i, p := range plans {
			sqls[i] = p.displaySQL
		}
		w.WriteText(formatBatchPreviewSQL(sqls))
		return nil
	}

	tx, err := m.session.DB().BeginTx(qctx, nil)
	if err != nil {
		return m.session.WrapError(err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	if err := m.verifyLiveShape(qctx, shape); err != nil {
		return err
	}
	for _, p := range plans {
		args := make([]any, len(p.values))
		for i, v := range p.values {
			args[i] = v.Raw
		}
		res, err := tx.ExecContext(qctx, p.displaySQL, args...)
		if err != nil {
			return m.wrapMutationError(err)
		}
		if affected, err := res.RowsAffected(); err == nil && affected != 1 {
			return Reject(ErrEditConflict)
		}
	}
	if err := tx.Commit(); err != nil {
		return m.wrapMutationError(err)
	}
	committed = true
	m.ClearBrowseState()
	w.WriteI64(int64(len(plans)))
	return nil
}

func updatesToSQL(updates []batchRowUpdate) []string {
	out := make([]string, len(updates))
	for i, u := range updates {
		out[i] = u.displaySQL
	}
	return out
}

func formatBatchPreviewSQL(statements []string) string {
	if len(statements) == 0 {
		return ""
	}
	if len(statements) == 1 {
		return statements[0] + ";"
	}
	// Collapse identical parameterized templates (common when pasting N rows with identical columns)
	allSame := true
	for i := 1; i < len(statements); i++ {
		if statements[i] != statements[0] {
			allSame = false
			break
		}
	}
	if allSame {
		return "BEGIN;\n" + statements[0] + "; -- × " + strconv.Itoa(len(statements)) + "\nCOMMIT;"
	}
	limit := len(statements)
	if limit > 20 {
		limit = 20
	}
	var b strings.Builder
	b.WriteString("BEGIN;\n")
	for i := 0; i < limit; i++ {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(statements[i])
		b.WriteByte(';')
	}
	if len(statements) > limit {
		b.WriteString("\n-- … +" + strconv.Itoa(len(statements)-limit))
	}
	b.WriteString("\nCOMMIT;")
	return b.String()
}
