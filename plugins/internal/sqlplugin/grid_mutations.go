package sqlplugin

import (
	"context"
	"database/sql"
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"time"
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
	trimmed := strings.TrimSpace(sqlText)
	if trimmed == "" {
		return QueryResult{}, Reject(ErrInvalid)
	}
	limit := RowMax
	if preview {
		limit = 100
	}
	qctx, cancel := g.session.QueryContext(ctx, 60)
	defer cancel()

	// Heuristic read-vs-write execution: QueryContext returns rows for SELECT/SHOW/EXPLAIN/WITH/RETURNING;
	// for pure DML/DDL statements that return 0 columns, fall back or capture RowsAffected via ExecContext.
	if looksLikeResultSetQuery(trimmed) {
		rows, err := g.session.DB().QueryContext(qctx, sqlText)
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
		res, _, _, err := ReadRows(rows, limit, 0, CellMax, false, false)
		if err != nil {
			return QueryResult{}, g.session.WrapError(err)
		}
		if res.More {
			// Abort streaming remaining unread rows (e.g. unbounded SELECT * FROM 100M-row table)
			// instead of blocking rows.Close() on draining gigabytes of unread TCP packets.
			cancel()
		}
		return res, nil
	}

	execRes, err := g.session.DB().ExecContext(qctx, sqlText)
	if err != nil {
		return QueryResult{}, g.session.WrapError(err)
	}
	affected, err := execRes.RowsAffected()
	if err != nil {
		affected = 0
	}
	return QueryResult{Columns: []string{}, Rows: [][]Cell{}, More: false, Updates: affected}, nil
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
	if strings.Contains(upper, " RETURNING ") {
		return true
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
	rows, err := g.session.DB().QueryContext(qctx, g.session.Engine.RebindPlaceholders(browseSQL), bindings...)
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
	switch f.Op {
	case 9:
		return name + " IS NULL", nil
	case 10:
		return name + " IS NOT NULL", nil
	case 6, 7, 8, 12:
		if col.Type != ValText {
			return "", Reject(ErrFilterValue)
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
		return name + opStr, nil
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
		return name + " BETWEEN ? AND ?", nil
	default:
		v1, err := ParseTypedValue(g.session.Engine, col, f.First)
		if err != nil {
			return "", err
		}
		*bindings = append(*bindings, v1.Raw)
		switch f.Op {
		case 0:
			return name + " = ?", nil
		case 1:
			return name + " <> ?", nil
		case 2:
			return name + " < ?", nil
		case 3:
			return name + " <= ?", nil
		case 4:
			return name + " > ?", nil
		case 5:
			return name + " >= ?", nil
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
	if !shape.MutationTable || (r.session.Engine.IsMySQLFamily() && !shape.EditCapable) {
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
		if pending == nil || pending.applyOp != op || string(pending.payload) != string(rawPayload) ||
			time.Since(pending.createdAt) > SnapshotTTL {
			return Reject(ErrEditSnapshot)
		}
		m.ClearBrowseState()
		var affected int64
		var err error
		if pending.insert != nil {
			affected, err = m.applyInsert(qctx, pending.insert)
		} else {
			affected, err = m.applyDelete(qctx, pending.del)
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
			txt, err := r.ReadText(ValueMax, false)
			if err != nil {
				return nil, err
			}
			tv, err := ParseTypedValue(m.session.Engine, shape.Columns[colIdx], txt)
			if err != nil {
				return nil, err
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
