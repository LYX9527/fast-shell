package sqlplugin

import (
	"context"
	"strconv"
	"strings"
)

const (
	InsertFlagValue = 1
	InsertFlagNull  = 2
	InsertFlagOmit  = 4
)

type filterSpec struct {
	Column int
	Op     uint8
	First  string
	Second string
}

type sortSpec struct {
	Column    int
	Ascending bool
}

type pageRequest struct {
	Object           ObjectRef
	Offset           int
	Size             int
	Any              bool
	Filters          []filterSpec
	Sorts            []sortSpec
	IncludeSQL       bool
	IncludeCellFlags bool
	IncludeMutations bool
}

type Grid struct {
	session   *Session
	catalog   *Catalog
	snapshots *Snapshots
	rules     *MutationRules
}

func NewGrid(session *Session, catalog *Catalog, snapshots *Snapshots, rules *MutationRules) *Grid {
	return &Grid{session: session, catalog: catalog, snapshots: snapshots, rules: rules}
}

func (g *Grid) Preview(ctx context.Context, obj ObjectRef) (QueryResult, error) {
	table := g.session.Engine.QualifiedName(obj)
	var query string
	switch g.session.Engine {
	case EngineSQLServer:
		query = "SELECT TOP (101) * FROM " + table
	case EngineOracle:
		query = "SELECT * FROM " + table + " FETCH FIRST 101 ROWS ONLY"
	case EngineDM:
		query = "SELECT * FROM " + table + " WHERE ROWNUM <= 101"
	default:
		query = "SELECT * FROM " + table + " LIMIT 101"
	}
	return g.Execute(ctx, query, true)
}

func (g *Grid) Execute(ctx context.Context, sqlText string, preview bool) (QueryResult, error) {
	limit := RowMax
	if preview {
		limit = 100
	}
	return g.QueryEx(ctx, sqlText, limit, 0)
}

func (g *Grid) QueryEx(ctx context.Context, sqlText string, maxRows int, offset int) (QueryResult, error) {
	trimmed := strings.TrimSpace(sqlText)
	if trimmed == "" {
		return QueryResult{}, Reject(ErrInvalid)
	}
	if g.session.ReadOnly() && !IsReadOnlySQL(trimmed, g.session.Engine) {
		return QueryResult{}, Reject(ErrReadOnly)
	}
	if maxRows <= 0 {
		maxRows = 1000
	}
	if maxRows > 10_000 || offset < 0 {
		return QueryResult{}, Reject(ErrInvalid)
	}
	if g.session.Engine == EngineOracle {
		trimmedNoSemi := strings.TrimRight(trimmed, " \t\r\n")
		upper := strings.ToUpper(trimmedNoSemi)
		// Strip trailing semicolon for regular non-PL/SQL statements on go-ora
		if strings.HasSuffix(trimmedNoSemi, ";") && !strings.HasPrefix(upper, "BEGIN") && !strings.HasPrefix(upper, "DECLARE") {
			sqlText = strings.TrimSuffix(trimmedNoSemi, ";")
			trimmed = strings.TrimSpace(sqlText)
		}
	}

	// Keep manual Session transaction synchronized if user explicitly executes BEGIN / COMMIT / ROLLBACK SQL
	switch normalizeTxControlKeyword(trimmed) {
	case "BEGIN":
		if !g.session.InTransaction() {
			if err := g.session.BeginTx(ctx); err != nil {
				return QueryResult{}, err
			}
			return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: 0}, nil
		}
	case "COMMIT":
		if g.session.InTransaction() {
			if err := g.session.CommitTx(ctx); err != nil {
				return QueryResult{}, err
			}
			return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: 0}, nil
		}
	case "ROLLBACK":
		if g.session.InTransaction() {
			if err := g.session.RollbackTx(ctx); err != nil {
				return QueryResult{}, err
			}
			return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: 0}, nil
		}
	}

	qctx, cancel := g.session.QueryContext(ctx, 60)
	defer cancel()

	runner, inTx, unlock := g.session.AcquireExecQuerier()
	if runner == nil {
		return QueryResult{}, Reject(ErrLaneClosed)
	}
	defer unlock()

	// Lexical read-vs-write execution: QueryContext returns rows for SELECT/SHOW/EXPLAIN/read-only WITH/RETURNING;
	// for pure DML/DDL statements (including writable CTEs without RETURNING) that return 0 columns, capture RowsAffected via ExecContext.
	if IsResultSetReturningSQL(trimmed, g.session.Engine) {
		rows, err := runner.QueryContext(qctx, sqlText)
		if err != nil {
			return QueryResult{}, g.session.WrapError(err)
		}
		defer rows.Close()
		cols, err := rows.Columns()
		if err != nil {
			return QueryResult{}, g.session.WrapError(err)
		}
		if len(cols) == 0 {
			return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: 0}, nil
		}
		res, _, _, err := ReadRowsWithOffset(rows, offset, maxRows, 0, CellMax, false, false)
		if err != nil {
			return QueryResult{}, g.session.WrapError(err)
		}
		if res.More && !inTx {
			// Abort streaming remaining unread rows on non-transactional pool connections
			// instead of blocking rows.Close() on draining gigabytes of unread TCP packets.
			// Never cancel qctx on an active transaction connection, as drivers poison the conn on mid-stream cancel.
			cancel()
		}
		return res, nil
	}

	execRes, err := runner.ExecContext(qctx, sqlText)
	if err != nil {
		return QueryResult{}, g.session.WrapError(err)
	}
	affected, err := execRes.RowsAffected()
	if err != nil {
		affected = 0
	}
	return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: affected}, nil
}

func normalizeTxControlKeyword(trimmed string) string {
	s := strings.TrimSpace(strings.TrimRight(trimmed, "; \t\r\n"))
	upper := strings.ToUpper(s)
	switch upper {
	case "BEGIN", "BEGIN WORK", "BEGIN TRAN", "BEGIN TRANSACTION", "START TRANSACTION":
		return "BEGIN"
	case "COMMIT", "COMMIT WORK", "COMMIT TRAN", "COMMIT TRANSACTION":
		return "COMMIT"
	case "ROLLBACK", "ROLLBACK WORK", "ROLLBACK TRAN", "ROLLBACK TRANSACTION":
		return "ROLLBACK"
	default:
		return ""
	}
}

func looksLikeResultSetQuery(s string) bool {
	// Strip leading SQL comments
	for {
		s = strings.TrimSpace(s)
		if strings.HasPrefix(s, "--") {
			if nl := strings.IndexByte(s, '\n'); nl >= 0 {
				s = s[nl+1:]
				continue
			}
			return true
		}
		if strings.HasPrefix(s, "/*") {
			if end := strings.Index(s, "*/"); end >= 0 {
				s = s[end+2:]
				continue
			}
			return true
		}
		break
	}
	upper := strings.ToUpper(s)
	for _, kw := range []string{"SELECT", "WITH", "SHOW", "DESC", "DESCRIBE", "EXPLAIN", "PRAGMA", "VALUES", "TABLE"} {
		if strings.HasPrefix(upper, kw) && (len(upper) == len(kw) || !isWordChar(upper[len(kw)])) {
			return true
		}
	}
	if idx := strings.Index(upper, "RETURNING"); idx > 0 {
		before := upper[idx-1]
		afterIdx := idx + len("RETURNING")
		if !isWordChar(before) && (afterIdx == len(upper) || !isWordChar(upper[afterIdx])) {
			return true
		}
	}
	return false
}

func isWordChar(b byte) bool {
	return (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

func (g *Grid) TableData(ctx context.Context, r *WireReader, w *WireWriter) error {
	req, err := g.readPageRequest(r)
	if err != nil {
		return err
	}
	shape, err := g.catalog.Shape(ctx, req.Object)
	if err != nil {
		return err
	}
	writable, insertCols, fullRowEdits, mayDelete, deleteToken := g.computePageEdits(ctx, shape, req.IncludeMutations)
	withToken := deleteToken != ""
	displaySQL, browseSQL, bindings, err := g.buildPageQuery(shape, req, deleteToken)
	if err != nil {
		return err
	}
	previewSize := 0
	if req.IncludeSQL {
		previewSize = EncodedSize(displaySQL)
	}
	if previewSize > ReplyMax/2 {
		return Reject(ErrRange)
	}

	hasAnyWritable := false
	for _, flag := range writable {
		if flag {
			hasAnyWritable = true
			break
		}
	}
	maySnapshot := hasAnyWritable || mayDelete
	colCount := len(shape.Columns)
	reserved := 8 + previewSize
	if maySnapshot {
		reserved += colCount
	}
	if req.IncludeCellFlags {
		reserved += 4
		if maySnapshot {
			reserved += req.Size * colCount
		}
	}
	if req.IncludeMutations {
		reserved += 9 + len(insertCols)
		if mayDelete {
			reserved += req.Size
		}
	}

	qctx, cancel := g.session.QueryContext(ctx, 35)
	defer cancel()
	runner, _, unlock := g.session.AcquireExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}
	defer unlock()
	rows, err := runner.QueryContext(qctx, g.session.Engine.RebindPlaceholders(browseSQL), bindings...)
	if err != nil {
		return g.session.WrapError(err)
	}
	defer rows.Close()

	result, completeCells, deleteTokens, err := ReadRows(rows, req.Size, reserved, BrowseCellMax, maySnapshot, withToken)
	if err != nil {
		return g.session.WrapError(err)
	}

	if len(result.Columns) != colCount {
		return Reject(ErrQuery)
	}
	for i := 0; i < colCount; i++ {
		if result.Columns[i] != shape.Columns[i].Name {
			for j := range writable {
				writable[j] = false
			}
			insertCols = nil
			mayDelete = false
			break
		}
	}

	anyEditable := make([]bool, colCount)
	deletable := make([]bool, len(result.Rows))
	anyDeletable := false
	for i := 0; i < len(completeCells); i++ {
		cells := completeCells[i]
		row := result.Rows[i]
		primary := g.rules.HasPrimaryLocator(shape, row)
		complete := true
		for _, ok := range cells {
			if !ok {
				complete = false
				break
			}
		}
		fullRow := fullRowEdits && complete && g.rules.CanLocateFullRow(shape, row)
		if mayDelete && primary && complete && (!withToken || i < len(deleteTokens)) && g.rules.VerifiableRow(shape, row) {
			deletable[i] = true
			anyDeletable = true
		}
		if (!primary && !fullRow) || (!req.IncludeCellFlags && !complete) {
			for j := range cells {
				cells[j] = false
			}
		}
		for col := 0; col < colCount; col++ {
			if !writable[col] || !cells[col] {
				cells[col] = false
				continue
			}
			if !g.rules.UsableOriginal(shape.Columns[col], row[col]) {
				cells[col] = false
				continue
			}
			anyEditable[col] = true
		}
	}

	anyEditCol := false
	for _, b := range anyEditable {
		if b {
			anyEditCol = true
			break
		}
	}
	var snapID uint32
	if anyEditCol || anyDeletable {
		snapID = g.snapshots.Cache(shape, result.Rows, completeCells, deletable, deleteTokens)
	}
	colFlags := writable
	if req.IncludeCellFlags {
		colFlags = anyEditable
	}

	w.WriteU32(snapID)
	if snapID == 0 {
		w.WriteI32(0)
	} else {
		w.WriteI32(int32(colCount))
		for i := 0; i < colCount; i++ {
			w.WriteBool(colFlags[i])
		}
	}
	if req.IncludeSQL {
		w.WriteText(displaySQL)
	}
	if req.IncludeCellFlags {
		if snapID == 0 {
			w.WriteI32(0)
		} else {
			w.WriteI32(int32(len(completeCells)))
			for _, row := range completeCells {
				for i := 0; i < colCount; i++ {
					w.WriteBool(row[i])
				}
			}
		}
	}
	if req.IncludeMutations {
		w.WriteBool(len(insertCols) > 0)
		w.WriteI32(int32(len(insertCols)))
		w.WriteRaw(insertCols)
		canDelete := snapID != 0 && anyDeletable
		if canDelete {
			w.WriteI32(int32(len(result.Rows)))
			for i := 0; i < len(result.Rows); i++ {
				w.WriteBool(deletable[i])
			}
		} else {
			w.WriteI32(0)
		}
	}
	WriteResult(w, result)
	return nil
}

func (g *Grid) readPageRequest(r *WireReader) (pageRequest, error) {
	handle, err := r.ReadI32()
	if err != nil {
		return pageRequest{}, err
	}
	obj, err := g.catalog.Object(handle)
	if err != nil {
		return pageRequest{}, err
	}
	offRaw, err := r.ReadI32()
	if err != nil {
		return pageRequest{}, err
	}
	offset, err := Bounded(int(offRaw), 0, 1_000_000)
	if err != nil {
		return pageRequest{}, err
	}
	szRaw, err := r.ReadI32()
	if err != nil {
		return pageRequest{}, err
	}
	size, err := Bounded(int(szRaw), 1, 200)
	if err != nil {
		return pageRequest{}, err
	}
	anyMatch, err := r.ReadBool()
	if err != nil {
		return pageRequest{}, err
	}
	fCountRaw, err := r.ReadI32()
	if err != nil {
		return pageRequest{}, err
	}
	fCount, err := Bounded(int(fCountRaw), 0, 16)
	if err != nil {
		return pageRequest{}, err
	}
	filters := make([]filterSpec, 0, fCount)
	for i := 0; i < fCount; i++ {
		col, err := r.ReadI32()
		if err != nil {
			return pageRequest{}, err
		}
		opRaw, err := r.ReadU8()
		if err != nil {
			return pageRequest{}, err
		}
		if opRaw > 12 {
			return pageRequest{}, Reject(ErrInvalid)
		}
		first, err := r.ReadText(ValueMax, false)
		if err != nil {
			return pageRequest{}, err
		}
		second, err := r.ReadText(ValueMax, false)
		if err != nil {
			return pageRequest{}, err
		}
		filters = append(filters, filterSpec{Column: int(col), Op: opRaw, First: first, Second: second})
	}
	sCountRaw, err := r.ReadI32()
	if err != nil {
		return pageRequest{}, err
	}
	sCount, err := Bounded(int(sCountRaw), 0, 8)
	if err != nil {
		return pageRequest{}, err
	}
	sorts := make([]sortSpec, 0, sCount)
	for i := 0; i < sCount; i++ {
		col, err := r.ReadI32()
		if err != nil {
			return pageRequest{}, err
		}
		asc, err := r.ReadBool()
		if err != nil {
			return pageRequest{}, err
		}
		sorts = append(sorts, sortSpec{Column: int(col), Ascending: asc})
	}
	incSQL := false
	if r.Remaining() > 0 {
		if incSQL, err = r.ReadBool(); err != nil {
			return pageRequest{}, err
		}
	}
	incCells := false
	if r.Remaining() > 0 {
		if incCells, err = r.ReadBool(); err != nil {
			return pageRequest{}, err
		}
	}
	incMut := false
	if r.Remaining() > 0 {
		if incMut, err = r.ReadBool(); err != nil {
			return pageRequest{}, err
		}
	}
	if err := r.RequireEnd(); err != nil {
		return pageRequest{}, err
	}
	return pageRequest{
		Object:           obj,
		Offset:           offset,
		Size:             size,
		Any:              anyMatch,
		Filters:          filters,
		Sorts:            sorts,
		IncludeSQL:       incSQL,
		IncludeCellFlags: incCells,
		IncludeMutations: incMut,
	}, nil
}

func (g *Grid) buildPageQuery(shape *TableShape, page pageRequest, deleteToken string) (displaySQL string, execSQL string, bindings []any, err error) {
	dispProjs := make([]string, len(shape.Columns))
	execProjs := make([]string, 0, len(shape.Columns)+1)
	if deleteToken != "" {
		execProjs = append(execProjs, deleteToken)
	}
	for i := range shape.Columns {
		dispProjs[i] = shape.ColumnIdent(i)
		execProjs = append(execProjs, shape.BrowseProjection(i))
	}
	dispProjection := strings.Join(dispProjs, ", ")
	execProjection := strings.Join(execProjs, ", ")

	var whereClause strings.Builder
	if len(page.Filters) > 0 {
		sep := " AND "
		if page.Any {
			sep = " OR "
		}
		conds := make([]string, 0, len(page.Filters))
		for _, f := range page.Filters {
			c, err := g.buildFilter(shape, f, &bindings)
			if err != nil {
				return "", "", nil, err
			}
			conds = append(conds, c)
		}
		whereClause.WriteString(" WHERE (")
		whereClause.WriteString(strings.Join(conds, sep))
		whereClause.WriteString(")")
	}

	// Only sort when the user explicitly requested a column sort; never inject an unsolicited ORDER BY
	// on huge multi-million-row or partitioned tables when browsing unsorted pages.
	var orderParts []string
	if len(page.Sorts) > 0 {
		ordered := make(map[int]bool)
		for _, s := range page.Sorts {
			colIdx, err := Bounded(s.Column, 0, len(shape.Columns)-1)
			if err != nil {
				return "", "", nil, err
			}
			if !ordered[colIdx] {
				dir := " DESC"
				if s.Ascending {
					dir = " ASC"
				}
				orderParts = append(orderParts, shape.ColumnIdent(colIdx)+dir)
				ordered[colIdx] = true
			}
		}
		for _, k := range shape.Key {
			if !ordered[k] {
				orderParts = append(orderParts, shape.ColumnIdent(k)+" ASC")
				ordered[k] = true
			}
		}
	}
	order := ""
	if len(orderParts) > 0 {
		order = " ORDER BY " + strings.Join(orderParts, ", ")
	}

	source := " FROM " + g.session.Engine.EditSource(shape) + whereClause.String()
	dispBase := "SELECT " + dispProjection + source
	execBase := "SELECT " + execProjection + source

	limit := page.Size + 1
	offset := page.Offset
	switch g.session.Engine {
	case EngineSQLServer:
		if order == "" && offset == 0 {
			topPrefix := "SELECT TOP (" + strconv.Itoa(limit) + ") "
			dq := topPrefix + dispProjection + source
			eq := topPrefix + execProjection + source
			return g.session.Engine.RebindPlaceholders(dq), eq, bindings, nil
		}
		ord := order
		if ord == "" {
			ord = " ORDER BY (SELECT NULL)"
		}
		suffix := ord + " OFFSET " + strconv.Itoa(offset) + " ROWS FETCH NEXT " + strconv.Itoa(limit) + " ROWS ONLY"
		return g.session.Engine.RebindPlaceholders(dispBase + suffix), execBase + suffix, bindings, nil
	case EngineOracle:
		suffix := order + " OFFSET " + strconv.Itoa(offset) + " ROWS FETCH NEXT " + strconv.Itoa(limit) + " ROWS ONLY"
		return g.session.Engine.RebindPlaceholders(dispBase + suffix), execBase + suffix, bindings, nil
	case EngineDM:
		dq := dmPaginatedSQL(dispBase, order, dispProjection, shape, limit, offset)
		outerExecProjs := make([]string, 0, len(shape.Columns)+1)
		if deleteToken != "" {
			outerExecProjs = append(outerExecProjs, shape.Engine.QuoteIdent("FS$DELTOK"))
			execBase = "SELECT " + deleteToken + " AS " + shape.Engine.QuoteIdent("FS$DELTOK") + ", " + strings.Join(execProjs[1:], ", ") + source
		}
		for i := range shape.Columns {
			outerExecProjs = append(outerExecProjs, shape.ColumnIdent(i))
		}
		eq := dmPaginatedSQL(execBase, order, strings.Join(outerExecProjs, ", "), shape, limit, offset)
		return dq, eq, bindings, nil
	default:
		suffix := order + " LIMIT " + strconv.Itoa(limit) + " OFFSET " + strconv.Itoa(offset)
		return g.session.Engine.RebindPlaceholders(dispBase + suffix), execBase + suffix, bindings, nil
	}
}

func dmPaginatedSQL(selectSQL, order, projection string, shape *TableShape, limit, offset int) string {
	upperCols := make(map[string]bool, len(shape.Columns))
	for _, col := range shape.Columns {
		upperCols[strings.ToUpper(col.Name)] = true
	}
	rowNum := "FS$ROWNUM"
	for i := 1; upperCols[rowNum]; i++ {
		rowNum = "FS$ROWNUM" + strconv.Itoa(i)
	}
	alias := shape.Engine.QuoteIdent(rowNum)
	return "SELECT " + projection + " FROM (SELECT fs_source.*, ROWNUM " + alias +
		" FROM (" + selectSQL + order + ") fs_source WHERE ROWNUM <= " + strconv.Itoa(offset+limit) +
		") fs_page WHERE " + alias + " > " + strconv.Itoa(offset) + " ORDER BY " + alias
}

func (g *Grid) buildFilter(shape *TableShape, f filterSpec, bindings *[]any) (string, error) {
	idx, err := Bounded(f.Column, 0, len(shape.Columns)-1)
	if err != nil {
		return "", err
	}
	col := shape.Columns[idx]
	if col.Type == ValMySQLJSON && f.Op != 9 && f.Op != 10 {
		return "", Reject(ErrFilterValue)
	}
	name := shape.ColumnIdent(idx)
	ph := col.ValuePlaceholder(g.session.Engine)
	switch f.Op {
	case 9:
		return name + " IS NULL", nil
	case 10:
		return name + " IS NOT NULL", nil
	case 6, 7, 8, 12:
		if col.Type != ValText {
			return "", Reject(ErrFilterValue)
		}
		likeTarget := name
		if col.PGCastType != "" && g.session.Engine.IsPostgresFamily() {
			likeTarget = "(" + name + "::pg_catalog.text)"
		}
		val := strings.ReplaceAll(f.First, "!", "!!")
		val = strings.ReplaceAll(val, "%", "!%")
		val = strings.ReplaceAll(val, "_", "!_")
		if g.session.Engine == EngineSQLServer {
			val = strings.ReplaceAll(val, "[", "![")
		}
		prefix := "%"
		if f.Op == 7 {
			prefix = ""
		}
		suffix := "%"
		if f.Op == 8 {
			suffix = ""
		}
		*bindings = append(*bindings, prefix+val+suffix)
		opStr := " LIKE ? ESCAPE '!'"
		if f.Op == 12 {
			opStr = " NOT LIKE ? ESCAPE '!'"
		}
		return likeTarget + opStr, nil
	case 11:
		v1, err := ParseTypedValue(g.session.Engine, col, f.First)
		if err != nil {
			return "", err
		}
		v2, err := ParseTypedValue(g.session.Engine, col, f.Second)
		if err != nil {
			return "", err
		}
		*bindings = append(*bindings, v1.Raw, v2.Raw)
		return name + " BETWEEN " + ph + " AND " + ph, nil
	default:
		v1, err := ParseTypedValue(g.session.Engine, col, f.First)
		if err != nil {
			return "", err
		}
		*bindings = append(*bindings, v1.Raw)
		switch f.Op {
		case 0:
			return name + " = " + ph, nil
		case 1:
			return name + " <> " + ph, nil
		case 2:
			return name + " < " + ph, nil
		case 3:
			return name + " <= " + ph, nil
		case 4:
			return name + " > " + ph, nil
		case 5:
			return name + " >= " + ph, nil
		default:
			return "", Reject(ErrInvalid)
		}
	}
}

func (g *Grid) computePageEdits(ctx context.Context, shape *TableShape, includeMutations bool) ([]bool, []byte, bool, bool, string) {
	writable := make([]bool, len(shape.Columns))
	mySQL := g.session.Engine.IsMySQLFamily()
	checkMut := shape.MutationTable && (mySQL || includeMutations)
	contextOK := (shape.EditCapable || checkMut) && g.session.EditContext()
	fullMut := contextOK && checkMut && g.catalog.CompleteMySQLMutationShape(ctx, shape)
	fullRowEdits := fullMut && mySQL
	if contextOK && (shape.EditCapable || fullRowEdits) {
		for i := range shape.Columns {
			if g.rules.Writable(shape, i) {
				writable[i] = true
			}
		}
	}
	var insertCols []byte
	if includeMutations && fullMut {
		insertCols = g.rules.InsertColumns(shape)
	}
	mayDelete := includeMutations && fullMut && shape.EditCapable
	deleteToken := ""
	if mayDelete {
		deleteToken = g.rules.DeleteToken(shape)
	}
	return writable, insertCols, fullRowEdits, mayDelete, deleteToken
}

type MutationRules struct {
	session *Session
}

func NewMutationRules(session *Session) *MutationRules {
	return &MutationRules{session: session}
}

func (r *MutationRules) Writable(shape *TableShape, idx int) bool {
	col := shape.Columns[idx]
	isKey := false
	for _, k := range shape.Key {
		if k == idx {
			isKey = true
			break
		}
	}
	return (col.Writable || (r.session.Engine.IsMySQLFamily() && col.GeneratedKey)) &&
		col.Type != ValUnknown &&
		(r.session.Engine.IsMySQLFamily() || !isKey)
}

func (r *MutationRules) HasPrimaryLocator(shape *TableShape, row []Cell) bool {
	if !shape.EditCapable {
		return false
	}
	_, err := ExtractRowKeys(r.session.Engine, shape, row)
	return err == nil
}

func (r *MutationRules) CanLocateFullRow(shape *TableShape, row []Cell) bool {
	for i, cell := range row {
		col := shape.Columns[i]
		if col.Type == ValUnknown || !r.UsableOriginal(col, cell) {
			return false
		}
	}
	return true
}

func (r *MutationRules) UsableOriginal(col Column, cell Cell) bool {
	if cell.Kind == 2 {
		return true
	}
	if cell.Kind == 3 || cell.Kind == 4 {
		return false
	}
	if col.Type != ValText && col.Type != ValMySQLJSON && len(cell.Value) > ValueMax {
		return false
	}
	_, err := ParseTypedValue(r.session.Engine, col, cell.Value)
	return err == nil
}

func (r *MutationRules) VerifiableRow(shape *TableShape, row []Cell) bool {
	for i, cell := range row {
		if cell.Kind == 4 {
			return false
		}
		if cell.Kind != 3 && shape.Columns[i].Type != ValUnknown && !r.UsableOriginal(shape.Columns[i], cell) {
			return false
		}
	}
	return true
}

func (r *MutationRules) InsertColumns(shape *TableShape) []byte {
	if shape == nil || !shape.MutationTable || !IsBaseTable(shape.Object) {
		return nil
	}
	flags := make([]byte, len(shape.Columns))
	keySet := make(map[int]bool, len(shape.Key))
	for _, k := range shape.Key {
		keySet[k] = true
	}
	for i, col := range shape.Columns {
		supply := col.Writable && !col.SequenceDefault && col.Type != ValUnknown
		omit := col.Omittable()
		if !r.session.Engine.IsPostgresFamily() && keySet[i] && !col.GeneratedKey && !col.SequenceDefault {
			if !supply {
				return nil
			}
			omit = false
		}
		if !supply && !omit {
			return nil
		}
		var b byte
		if supply {
			b |= InsertFlagValue
			if col.Nullable {
				b |= InsertFlagNull
			}
		}
		if omit {
			b |= InsertFlagOmit
		}
		flags[i] = b
	}
	return flags
}

func (r *MutationRules) DeleteToken(shape *TableShape) string {
	if r.session.Engine == EnginePostgres {
		return "xmin::pg_catalog.text || ':' || ctid::pg_catalog.text"
	}
	if r.session.Engine.IsMySQLFamily() {
		var parts []string
		for i, col := range shape.Columns {
			if col.Type == ValDateTime && strings.HasPrefix(strings.ToLower(col.Descriptor), "timestamp") {
				parts = append(parts, "COALESCE(CAST(UNIX_TIMESTAMP("+shape.ColumnIdent(i)+") AS CHAR), '-')")
			}
		}
		if len(parts) > 0 {
			return "CONCAT_WS(':', " + strings.Join(parts, ", ") + ")"
		}
	}
	return ""
}
