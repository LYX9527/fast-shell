package sqlplugin

import (
	"context"
	"database/sql"
	"encoding/json"
	"sort"
	"strings"
	"time"
)

type pendingPlan struct {
	applyOp   uint8
	payload   []byte
	createdAt time.Time
	insert    *plannedInsert
	del       *plannedDelete
}

type plannedInsert struct {
	shape      *TableShape
	cols       []int
	values     []TypedValue
	displaySQL string
	execSQL    string
}

type deleteRowItem struct {
	originals []Cell
	keys      []any
	token     string
}

type plannedDelete struct {
	shape      *TableShape
	rows       []deleteRowItem
	where      string
	displaySQL string
	execSQL    string
	snapTime   time.Time
}

type Mutations struct {
	session   *Session
	catalog   *Catalog
	snapshots *Snapshots
	rules     *MutationRules
	plan      *pendingPlan
}

func NewMutations(session *Session, catalog *Catalog, snapshots *Snapshots, rules *MutationRules) *Mutations {
	return &Mutations{session: session, catalog: catalog, snapshots: snapshots, rules: rules}
}

func (m *Mutations) ClearPlan() {
	m.plan = nil
}

func (m *Mutations) ClearBrowseState() {
	m.snapshots.Clear()
	m.catalog.ClearShapeCache()
	m.plan = nil
}

func (m *Mutations) Edit(ctx context.Context, r *WireReader, w *WireWriter, apply bool) error {
	snapID, err := r.ReadU32()
	if err != nil {
		return err
	}
	rowIdxRaw, err := r.ReadI32()
	if err != nil {
		return err
	}
	colIdxRaw, err := r.ReadI32()
	if err != nil {
		return err
	}
	isNull, err := r.ReadBool()
	if err != nil {
		return err
	}
	replacement, err := r.ReadText(CellMax, true)
	if err != nil {
		return err
	}
	if err := r.RequireEnd(); err != nil {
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
	rowIdx := int(rowIdxRaw)
	colIdx := int(colIdxRaw)
	if rowIdx < 0 || rowIdx >= len(snap.Rows) || colIdx < 0 || colIdx >= len(shape.Columns) ||
		rowIdx >= len(snap.Eligible) || colIdx >= len(snap.Eligible[rowIdx]) || !snap.Eligible[rowIdx][colIdx] {
		return Reject(ErrEditUnavailable)
	}

	col := shape.Columns[colIdx]
	origRow := snap.Rows[rowIdx]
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

	fullRow := !m.rules.HasPrimaryLocator(shape, origRow)
	if !m.rules.Writable(shape, colIdx) || (fullRow && (!m.session.Engine.IsMySQLFamily() || !shape.MutationTable || !m.rules.CanLocateFullRow(shape, origRow))) {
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

	execSQL := "UPDATE " + m.session.Engine.EditSource(shape) + " SET " + shape.ColumnIdent(colIdx) + " = ? WHERE " + where
	if fullRow {
		execSQL += " LIMIT 1"
	}
	displaySQL := m.session.Engine.RebindPlaceholders(execSQL)

	qctx, cancel := m.session.QueryContext(ctx, 25)
	defer cancel()

	if !apply {
		if err := m.verifyLiveShape(qctx, shape); err != nil {
			return err
		}
		if err := m.verifySingleRowCell(qctx, shape, where, locator, colIdx, origRow[colIdx]); err != nil {
			return err
		}
		w.WriteText(displaySQL)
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
	if err := m.verifySingleRowCellTx(qctx, tx, shape, where, locator, colIdx, origRow[colIdx]); err != nil {
		m.snapshots.Clear()
		return err
	}

	args := make([]any, 0, 1+len(locator))
	if repVal == nil {
		args = append(args, nil)
	} else {
		args = append(args, repVal.Raw)
	}
	args = append(args, locator...)

	res, err := tx.ExecContext(qctx, displaySQL, args...)
	if err != nil {
		m.snapshots.Clear()
		return m.wrapMutationError(err)
	}
	affected, err := res.RowsAffected()
	if err != nil || affected != 1 {
		m.snapshots.Clear()
		return Reject(ErrEditConflict)
	}
	if err := tx.Commit(); err != nil {
		m.snapshots.Clear()
		return m.wrapMutationError(err)
	}
	committed = true
	m.snapshots.Clear()
	w.WriteI64(1)
	return nil
}

func (m *Mutations) Mutate(ctx context.Context, r *WireReader, w *WireWriter, op uint8) error {
	pending := m.plan
	m.plan = nil
	if !m.session.EditContext() {
		return Reject(ErrMutationUnavailable)
	}
	rawPayload := r.ReadAll()
	apply := op == OpApplyInsert || op == OpApplyDelete

	qctx, cancel := m.session.QueryContext(ctx, 30)
	defer cancel()

	if apply {
		var affected int64
		var err error
		if pending != nil && pending.applyOp == op && string(pending.payload) == string(rawPayload) &&
			time.Since(pending.createdAt) <= SnapshotTTL {
			m.ClearBrowseState()
			if pending.insert != nil {
				affected, err = m.applyInsert(qctx, pending.insert)
			} else {
				affected, err = m.applyDelete(qctx, pending.del)
			}
		} else {
			// Support direct one-step Navicat-style save without requiring a prior Plan round-trip.
			directReader := NewWireReader(rawPayload)
			if op == OpApplyInsert {
				ins, planErr := m.planInsert(qctx, directReader)
				if planErr != nil {
					return planErr
				}
				m.ClearBrowseState()
				affected, err = m.applyInsert(qctx, ins)
			} else {
				del, planErr := m.planDelete(qctx, directReader)
				if planErr != nil {
					return planErr
				}
				m.ClearBrowseState()
				affected, err = m.applyDelete(qctx, del)
			}
		}
		if err != nil {
			return err
		}
		w.WriteI64(affected)
		return nil
	}

	subReader := NewWireReader(rawPayload)
	if op == OpPlanInsert {
		ins, err := m.planInsert(qctx, subReader)
		if err != nil {
			return err
		}
		w.WriteText(ins.displaySQL)
		m.plan = &pendingPlan{
			applyOp:   OpApplyInsert,
			payload:   rawPayload,
			createdAt: time.Now(),
			insert:    ins,
		}
		return nil
	}

	del, err := m.planDelete(qctx, subReader)
	if err != nil {
		return err
	}
	w.WriteText(del.displaySQL)
	m.plan = &pendingPlan{
		applyOp:   OpApplyDelete,
		payload:   rawPayload,
		createdAt: del.snapTime,
		del:       del,
	}
	return nil
}

func (m *Mutations) planInsert(ctx context.Context, r *WireReader) (*plannedInsert, error) {
	handle, err := r.ReadI32()
	if err != nil {
		return nil, err
	}
	obj, err := m.catalog.Object(handle)
	if err != nil {
		return nil, err
	}
	if !IsBaseTable(obj) {
		return nil, Reject(ErrMutationUnavailable)
	}
	countRaw, err := r.ReadI32()
	if err != nil {
		return nil, err
	}
	count, err := Bounded(int(countRaw), 0, ColMax)
	if err != nil {
		return nil, err
	}
	shape, err := m.catalog.FreshShape(ctx, obj)
	if err != nil {
		return nil, err
	}
	colFlags := m.rules.InsertColumns(shape)
	if len(colFlags) == 0 || !m.catalog.CompleteMySQLMutationShape(ctx, shape) {
		return nil, Reject(ErrMutationUnavailable)
	}

	supplied := make(map[int]TypedValue, count)
	suppliedNull := make(map[int]bool, count)
	for n := 0; n < count; n++ {
		colRaw, err := r.ReadI32()
		if err != nil {
			return nil, err
		}
		colIdx, err := Bounded(int(colRaw), 0, len(colFlags)-1)
		if err != nil {
			return nil, err
		}
		if _, dup := supplied[colIdx]; dup || suppliedNull[colIdx] {
			return nil, Reject(ErrInvalid)
		}
		isNull, err := r.ReadBool()
		if err != nil {
			return nil, err
		}
		if (colFlags[colIdx] & InsertFlagValue) == 0 {
			return nil, Reject(ErrMutationUnavailable)
		}
		if isNull && (colFlags[colIdx]&InsertFlagNull) == 0 {
			return nil, Reject(ErrInsertRequired)
		}
		if isNull {
			suppliedNull[colIdx] = true
			supplied[colIdx] = TypedValue{Raw: nil}
		} else {
			col := shape.Columns[colIdx]
			longText := col.Type == ValText || col.Type == ValMySQLJSON
			limit := ValueMax
			if longText {
				limit = CellMax
			}
			txt, err := r.ReadText(limit, longText)
			if err != nil {
				return nil, err
			}
			if !longText && strings.IndexByte(txt, 0) >= 0 {
				return nil, Reject(ErrFilterValue)
			}
			tv, err := ParseTypedValue(m.session.Engine, col, txt)
			if err != nil {
				return nil, err
			}
			if col.Type == ValMySQLJSON {
				var parsed any
				if json.Unmarshal([]byte(txt), &parsed) != nil {
					return nil, Reject(ErrFilterValue)
				}
			}
			supplied[colIdx] = tv
		}
	}
	if err := r.RequireEnd(); err != nil {
		return nil, err
	}

	for i, fl := range colFlags {
		if (fl&InsertFlagOmit) == 0 && !suppliedNull[i] {
			if _, ok := supplied[i]; !ok {
				return nil, Reject(ErrInsertRequired)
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
	return &plannedInsert{
		shape:      shape,
		cols:       orderedCols,
		values:     values,
		displaySQL: m.session.Engine.RebindPlaceholders(execSQL),
		execSQL:    execSQL,
	}, nil
}

func (m *Mutations) planDelete(ctx context.Context, r *WireReader) (*plannedDelete, error) {
	snapID, err := r.ReadU32()
	if err != nil {
		return nil, err
	}
	countRaw, err := r.ReadI32()
	if err != nil {
		return nil, err
	}
	count, err := Bounded(int(countRaw), 1, 200)
	if err != nil {
		return nil, err
	}
	seen := make(map[int]bool, count)
	indices := make([]int, 0, count)
	for n := 0; n < count; n++ {
		rowRaw, err := r.ReadI32()
		if err != nil {
			return nil, err
		}
		row, err := Bounded(int(rowRaw), 0, 199)
		if err != nil {
			return nil, err
		}
		if seen[row] {
			return nil, Reject(ErrInvalid)
		}
		seen[row] = true
		indices = append(indices, row)
	}
	if err := r.RequireEnd(); err != nil {
		return nil, err
	}
	sort.Ints(indices)

	snap := m.snapshots.Get(snapID)
	if snap == nil || time.Since(snap.CreatedAt) > SnapshotTTL {
		m.snapshots.Remove(snapID)
		return nil, Reject(ErrEditSnapshot)
	}
	shape := snap.Shape
	items := make([]deleteRowItem, 0, len(indices))
	for _, rowIdx := range indices {
		if rowIdx >= len(snap.Deletable) || !snap.Deletable[rowIdx] {
			return nil, Reject(ErrMutationUnavailable)
		}
		originals := snap.Rows[rowIdx]
		keys, err := ExtractRowKeys(m.session.Engine, shape, originals)
		if err != nil {
			return nil, err
		}
		tok := ""
		if rowIdx < len(snap.DeleteTokens) {
			tok = snap.DeleteTokens[rowIdx]
		}
		items = append(items, deleteRowItem{originals: originals, keys: keys, token: tok})
	}
	where := keyWhere(shape)
	execSQL := "DELETE FROM " + m.session.Engine.EditSource(shape) + " WHERE " + where
	if err := m.verifyLiveShape(ctx, shape); err != nil {
		return nil, err
	}
	for _, item := range items {
		if err := m.verifyFullDeleteRow(ctx, nil, shape, where, item); err != nil {
			return nil, err
		}
	}
	return &plannedDelete{
		shape:      shape,
		rows:       items,
		where:      where,
		displaySQL: m.session.Engine.RebindPlaceholders(execSQL),
		execSQL:    execSQL,
		snapTime:   snap.CreatedAt,
	}, nil
}

func (m *Mutations) applyInsert(ctx context.Context, ins *plannedInsert) (int64, error) {
	tx, err := m.session.DB().BeginTx(ctx, nil)
	if err != nil {
		return 0, m.session.WrapError(err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	if err := m.verifyLiveShape(ctx, ins.shape); err != nil {
		return 0, err
	}
	args := make([]any, len(ins.values))
	for i, v := range ins.values {
		args[i] = v.Raw
	}
	res, err := tx.ExecContext(ctx, ins.displaySQL, args...)
	if err != nil {
		return 0, m.wrapMutationError(err)
	}
	affected, err := res.RowsAffected()
	if err == nil && affected != 1 {
		return 0, Reject(ErrEditConflict)
	}
	if err := tx.Commit(); err != nil {
		return 0, m.wrapMutationError(err)
	}
	committed = true
	return 1, nil
}

func (m *Mutations) applyDelete(ctx context.Context, del *plannedDelete) (int64, error) {
	tx, err := m.session.DB().BeginTx(ctx, nil)
	if err != nil {
		return 0, m.session.WrapError(err)
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	if err := m.verifyLiveShape(ctx, del.shape); err != nil {
		return 0, err
	}
	for _, item := range del.rows {
		if err := m.verifyFullDeleteRow(ctx, tx, del.shape, del.where, item); err != nil {
			return 0, err
		}
		res, err := tx.ExecContext(ctx, del.displaySQL, item.keys...)
		if err != nil {
			return 0, m.wrapMutationError(err)
		}
		if aff, err := res.RowsAffected(); err != nil || aff != 1 {
			return 0, Reject(ErrEditConflict)
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, m.wrapMutationError(err)
	}
	committed = true
	return int64(len(del.rows)), nil
}

func (m *Mutations) verifyLiveShape(ctx context.Context, expected *TableShape) error {
	current, err := m.catalog.FreshShape(ctx, expected.Object)
	if err != nil || !expected.Equals(current) || !m.catalog.CompleteMySQLMutationShape(ctx, current) {
		return Reject(ErrEditConflict)
	}
	return nil
}

func (m *Mutations) verifySingleRowCell(ctx context.Context, shape *TableShape, where string, locator []any, colIdx int, expected Cell) error {
	return m.verifySingleRowCellQuery(ctx, m.session.DB(), shape, where, locator, colIdx, expected)
}

func (m *Mutations) verifySingleRowCellTx(ctx context.Context, tx *sql.Tx, shape *TableShape, where string, locator []any, colIdx int, expected Cell) error {
	return m.verifySingleRowCellQuery(ctx, tx, shape, where, locator, colIdx, expected)
}

type queryRunner interface {
	QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error)
}

func (m *Mutations) verifySingleRowCellQuery(ctx context.Context, q queryRunner, shape *TableShape, where string, locator []any, colIdx int, expected Cell) error {
	query := "SELECT " + shape.Projection(colIdx) + " FROM " + m.session.Engine.EditSource(shape) + " WHERE " + where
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
	live := res.Rows[0][0]
	if !sameCellValue(m.session.Engine, shape.Columns[colIdx], expected, live) {
		return Reject(ErrEditConflict)
	}
	return nil
}

func (m *Mutations) verifyFullDeleteRow(ctx context.Context, tx *sql.Tx, shape *TableShape, where string, item deleteRowItem) error {
	var q queryRunner = m.session.DB()
	if tx != nil {
		q = tx
	}
	projs := make([]string, len(shape.Columns))
	for i := range shape.Columns {
		projs[i] = shape.BrowseProjection(i)
	}
	withTok := item.token != ""
	if withTok {
		tokExpr := m.rules.DeleteToken(shape)
		if tokExpr != "" {
			projs = append([]string{tokExpr}, projs...)
		} else {
			withTok = false
		}
	}
	query := "SELECT " + strings.Join(projs, ", ") + " FROM " + m.session.Engine.EditSource(shape) + " WHERE " + where
	rows, err := q.QueryContext(ctx, m.session.Engine.RebindPlaceholders(query), item.keys...)
	if err != nil {
		return m.wrapMutationError(err)
	}
	defer rows.Close()
	res, _, tokens, err := ReadRows(rows, 2, 0, CellMax, false, withTok)
	if err != nil {
		return err
	}
	if len(res.Rows) != 1 {
		return Reject(ErrEditConflict)
	}
	for i, exp := range item.originals {
		if !sameCellValue(m.session.Engine, shape.Columns[i], exp, res.Rows[0][i]) {
			return Reject(ErrEditConflict)
		}
	}
	if withTok && len(tokens) == 1 && tokens[0] != item.token {
		return Reject(ErrEditConflict)
	}
	return nil
}

func sameCellValue(engine Engine, col Column, a, b Cell) bool {
	if a.Kind == b.Kind && a.Value == b.Value {
		return true
	}
	if a.Kind == 2 || b.Kind == 2 {
		return a.Kind == b.Kind
	}
	va, errA := ParseTypedValue(engine, col, a.Value)
	vb, errB := ParseTypedValue(engine, col, b.Value)
	if errA == nil && errB == nil {
		return SameTypedValue(&va, &vb)
	}
	return false
}

func keyWhere(shape *TableShape) string {
	parts := make([]string, len(shape.Key))
	for i, k := range shape.Key {
		parts[i] = shape.ColumnIdent(k) + " = ?"
	}
	return strings.Join(parts, " AND ")
}

func (m *Mutations) mysqlFullRowWhere(shape *TableShape, row []Cell) (string, []any, error) {
	parts := make([]string, 0, len(shape.Columns))
	vals := make([]any, 0, len(shape.Columns))
	for i, col := range shape.Columns {
		name := shape.ColumnIdent(i)
		if col.Type == ValText || col.Type == ValMySQLJSON {
			parts = append(parts, "CAST(CAST("+name+" AS CHAR CHARACTER SET utf8mb4) AS BINARY) <=> CAST(? AS BINARY)")
		} else {
			parts = append(parts, name+" <=> ?")
		}
		if row[i].Kind == 2 {
			vals = append(vals, nil)
		} else {
			tv, err := ParseTypedValue(m.session.Engine, col, row[i].Value)
			if err != nil {
				return "", nil, Reject(ErrEditUnavailable)
			}
			vals = append(vals, tv.Raw)
		}
	}
	return strings.Join(parts, " AND "), vals, nil
}

func (m *Mutations) wrapMutationError(err error) error {
	wrapped := m.session.WrapError(err)
	if rej, ok := wrapped.(*RejectedError); ok {
		switch rej.SQLState {
		case "23000", "23505":
			return Reject(ErrEditDuplicate)
		case "40001", "40P01", "42P01", "42703", "42S02", "42S22", "55P03":
			return Reject(ErrEditConflict)
		}
		if rej.VendorCode == 1062 || rej.VendorCode == 2627 || rej.VendorCode == 2601 || rej.VendorCode == 1 {
			return Reject(ErrEditDuplicate)
		}
	}
	return wrapped
}
