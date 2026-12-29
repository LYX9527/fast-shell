package sqlplugin

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/csv"
	"encoding/json"
	"io"
	"os"
	"strings"
	"time"
)

type ImportDataRequest struct {
	FilePath   string   `json:"filePath"`
	Format     string   `json:"format"` // "csv" | "json"
	Schema     string   `json:"schema"`
	Table      string   `json:"table"`
	HasHeader  bool     `json:"hasHeader"`
	NullTokens []string `json:"nullTokens,omitempty"`
}

type ImportDataResponse struct {
	RowsImported int64 `json:"rowsImported"`
}

// ============================================================================
// 3. OpImportData — Streaming CSV / JSON Importer with 200-Row Prepared Batches
// ============================================================================

func handleImportData(ctx context.Context, session *Session, catalog *Catalog, in *WireReader, body *WireWriter) error {
	if session.ReadOnly() {
		return Reject(ErrReadOnly)
	}
	var req ImportDataRequest
	if err := ReadJSONPayload(in, 64*1024, &req); err != nil {
		return err
	}
	filePath, err := validateLocalFilePath(req.FilePath)
	if err != nil {
		return err
	}
	format := strings.ToLower(strings.TrimSpace(req.Format))
	if format != "csv" && format != "json" {
		return Reject(ErrInvalid)
	}
	if !validDDLIdentifier(req.Table) {
		return Reject(ErrInvalid)
	}
	obj := ResolveTableObject(session, req.Schema, req.Table)
	shape, err := catalog.FreshShape(ctx, obj)
	if err != nil {
		return err
	}

	f, err := os.Open(filePath)
	if err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	defer f.Close()

	nullSet := make(map[string]bool)
	hasCustomNulls := req.NullTokens != nil
	if hasCustomNulls {
		for _, tok := range req.NullTokens {
			nullSet[tok] = true
		}
	} else {
		nullSet["NULL"] = true
		nullSet["\\N"] = true
	}

	qctx, cancel := context.WithTimeout(ctx, 30*time.Minute)
	defer cancel()

	var imported int64
	err = session.RunInMutationTx(qctx, func(tx ExecQuerier) error {
		var impErr error
		if format == "csv" {
			imported, impErr = importCSVStream(qctx, tx, session.Engine, shape, f, req.HasHeader, nullSet, hasCustomNulls)
		} else {
			imported, impErr = importJSONStream(qctx, tx, session.Engine, shape, f, req.HasHeader, nullSet, hasCustomNulls)
		}
		return impErr
	})
	if err != nil {
		return err
	}

	return WriteJSONText(body, ImportDataResponse{
		RowsImported: imported,
	})
}

type batchInserter struct {
	ctx           context.Context
	tx            ExecQuerier
	engine        Engine
	shape         *TableShape
	targetCols    []Column
	colListSQL    string
	batchRowCap   int
	fullBatchStmt *sql.Stmt
	singleStmt    *sql.Stmt
	pendingArgs   []any
	pendingRows   int
	totalRows     int64
}

func newBatchInserter(ctx context.Context, tx ExecQuerier, engine Engine, shape *TableShape, targetCols []Column) (*batchInserter, error) {
	if len(targetCols) == 0 {
		return nil, RejectSQL(ErrQuery, "", 0, "no matching writable columns found for import")
	}
	quoted := make([]string, len(targetCols))
	for i, c := range targetCols {
		quoted[i] = engine.QuoteIdent(c.Name)
	}
	colList := strings.Join(quoted, ", ")

	// Compute max rows per multi-value INSERT (target 200 rows, respecting engine parameter caps)
	batchCap := 200
	maxParams := 60000
	if engine == EngineSQLServer {
		maxParams = 2000
	}
	if len(targetCols)*batchCap > maxParams {
		batchCap = maxParams / len(targetCols)
		if batchCap < 1 {
			batchCap = 1
		}
	}
	if engine == EngineOracle {
		batchCap = 200 // Oracle executes 200 rows per flush using a single precompiled prepared statement
	}

	ins := &batchInserter{
		ctx:         ctx,
		tx:          tx,
		engine:      engine,
		shape:       shape,
		targetCols:  targetCols,
		colListSQL:  colList,
		batchRowCap: batchCap,
		pendingArgs: make([]any, 0, batchCap*len(targetCols)),
	}
	return ins, nil
}

func (b *batchInserter) buildMultiRowInsertSQL(rowCount int) string {
	numCols := len(b.targetCols)
	var sb strings.Builder
	sb.WriteString("INSERT INTO ")
	sb.WriteString(b.shape.Qualified)
	sb.WriteString(" (")
	sb.WriteString(b.colListSQL)
	sb.WriteString(") VALUES ")
	paramIdx := 1
	for r := 0; r < rowCount; r++ {
		if r > 0 {
			sb.WriteString(", ")
		}
		sb.WriteByte('(')
		for c := 0; c < numCols; c++ {
			if c > 0 {
				sb.WriteString(", ")
			}
			col := b.targetCols[c]
			if col.PGCastType != "" && b.engine.IsPostgresFamily() {
				sb.WriteString("CAST(")
				sb.WriteString(b.engine.Placeholder(paramIdx))
				sb.WriteString(" AS ")
				sb.WriteString(col.PGCastType)
				sb.WriteByte(')')
			} else {
				switch b.engine {
				case EngineMySQL, EngineMariaDB, EngineDM:
					sb.WriteByte('?')
				default:
					sb.WriteString(b.engine.Placeholder(paramIdx))
				}
			}
			paramIdx++
		}
		sb.WriteByte(')')
	}
	return sb.String()
}

func (b *batchInserter) AddRow(rowValues []any) error {
	b.pendingArgs = append(b.pendingArgs, rowValues...)
	b.pendingRows++
	if b.pendingRows >= b.batchRowCap {
		return b.Flush()
	}
	return nil
}

func (b *batchInserter) Flush() error {
	if b.pendingRows == 0 {
		return nil
	}
	numCols := len(b.targetCols)

	if b.engine == EngineOracle {
		if b.singleStmt == nil {
			sqlText := b.buildMultiRowInsertSQL(1)
			stmt, err := b.tx.PrepareContext(b.ctx, sqlText)
			if err != nil {
				return err
			}
			b.singleStmt = stmt
		}
		for r := 0; r < b.pendingRows; r++ {
			slice := b.pendingArgs[r*numCols : (r+1)*numCols]
			if _, err := b.singleStmt.ExecContext(b.ctx, slice...); err != nil {
				return err
			}
		}
	} else if b.pendingRows == b.batchRowCap {
		if b.fullBatchStmt == nil {
			sqlText := b.buildMultiRowInsertSQL(b.batchRowCap)
			stmt, err := b.tx.PrepareContext(b.ctx, sqlText)
			if err != nil {
				return err
			}
			b.fullBatchStmt = stmt
		}
		if _, err := b.fullBatchStmt.ExecContext(b.ctx, b.pendingArgs...); err != nil {
			return err
		}
	} else {
		sqlText := b.buildMultiRowInsertSQL(b.pendingRows)
		if _, err := b.tx.ExecContext(b.ctx, sqlText, b.pendingArgs...); err != nil {
			return err
		}
	}

	b.totalRows += int64(b.pendingRows)
	b.pendingArgs = b.pendingArgs[:0]
	b.pendingRows = 0
	return nil
}

func (b *batchInserter) Close() {
	if b.fullBatchStmt != nil {
		_ = b.fullBatchStmt.Close()
	}
	if b.singleStmt != nil {
		_ = b.singleStmt.Close()
	}
}

func coerceImportCellString(engine Engine, col Column, raw string, nullSet map[string]bool, hasCustomNulls bool) (any, error) {
	if nullSet[raw] {
		return nil, nil
	}
	if raw == "" && !hasCustomNulls && col.Type != ValText && col.Type != ValMySQLJSON && col.Nullable {
		return nil, nil
	}
	if col.Type == ValUnknown {
		if raw == "" && col.Nullable {
			return nil, nil
		}
		return raw, nil
	}
	tv, err := ParseTypedValue(engine, col, raw)
	if err != nil {
		return nil, err
	}
	return tv.Raw, nil
}

func coerceImportJSONVal(engine Engine, col Column, val any, nullSet map[string]bool, hasCustomNulls bool) (any, error) {
	if val == nil {
		return nil, nil
	}
	switch v := val.(type) {
	case string:
		return coerceImportCellString(engine, col, v, nullSet, hasCustomNulls)
	case json.Number:
		return coerceImportCellString(engine, col, v.String(), nullSet, hasCustomNulls)
	case bool:
		if v {
			return coerceImportCellString(engine, col, "true", nullSet, hasCustomNulls)
		}
		return coerceImportCellString(engine, col, "false", nullSet, hasCustomNulls)
	default:
		b, err := json.Marshal(v)
		if err != nil {
			return nil, Reject(ErrFilterValue)
		}
		return coerceImportCellString(engine, col, string(b), nullSet, hasCustomNulls)
	}
}

func defaultWritableColumns(shape *TableShape) []Column {
	var cols []Column
	for _, c := range shape.Columns {
		if c.Writable && !c.GeneratedKey && !c.SequenceDefault {
			cols = append(cols, c)
		}
	}
	if len(cols) == 0 {
		for _, c := range shape.Columns {
			if c.Writable {
				cols = append(cols, c)
			}
		}
	}
	return cols
}

func importCSVStream(
	ctx context.Context,
	tx ExecQuerier,
	engine Engine,
	shape *TableShape,
	r io.Reader,
	hasHeader bool,
	nullSet map[string]bool,
	hasCustomNulls bool,
) (int64, error) {
	br := bufio.NewReaderSize(r, 256*1024)
	if bom, err := br.Peek(3); err == nil && len(bom) == 3 && bom[0] == 0xEF && bom[1] == 0xBB && bom[2] == 0xBF {
		_, _ = br.Discard(3)
	}
	cr := csv.NewReader(br)
	cr.FieldsPerRecord = -1
	cr.LazyQuotes = true

	var targetCols []Column
	var csvIndices []int
	var inserter *batchInserter
	defer func() {
		if inserter != nil {
			inserter.Close()
		}
	}()

	if hasHeader {
		hdr, err := cr.Read()
		if err == io.EOF {
			return 0, nil
		}
		if err != nil {
			return 0, RejectSQL(ErrQuery, "", 0, "CSV header parse error: "+sanitizeSQLDetail(err.Error()))
		}
		byLower := make(map[string]Column, len(shape.Columns))
		for _, col := range shape.Columns {
			// Skip virtual/computed columns; allow explicit PKs in header except SQL Server IDENTITY
			if !col.Writable && !(col.GeneratedKey && engine != EngineSQLServer) {
				continue
			}
			byLower[strings.ToLower(col.Name)] = col
		}
		used := make(map[string]bool)
		for idx, h := range hdr {
			key := strings.ToLower(strings.TrimSpace(h))
			if col, ok := byLower[key]; ok && !used[col.Name] {
				used[col.Name] = true
				targetCols = append(targetCols, col)
				csvIndices = append(csvIndices, idx)
			}
		}
		var errIns error
		inserter, errIns = newBatchInserter(ctx, tx, engine, shape, targetCols)
		if errIns != nil {
			return 0, errIns
		}
	}

	writableDefaults := defaultWritableColumns(shape)

	for {
		rec, err := cr.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			return 0, RejectSQL(ErrQuery, "", 0, "CSV row parse error: "+sanitizeSQLDetail(err.Error()))
		}
		if !hasHeader && inserter == nil {
			n := len(rec)
			if n > len(writableDefaults) {
				n = len(writableDefaults)
			}
			targetCols = writableDefaults[:n]
			csvIndices = make([]int, n)
			for i := 0; i < n; i++ {
				csvIndices[i] = i
			}
			var errIns error
			inserter, errIns = newBatchInserter(ctx, tx, engine, shape, targetCols)
			if errIns != nil {
				return 0, errIns
			}
		}

		rowArgs := make([]any, len(targetCols))
		for i, col := range targetCols {
			srcIdx := csvIndices[i]
			cellStr := ""
			if srcIdx < len(rec) {
				cellStr = rec[srcIdx]
			}
			val, err := coerceImportCellString(engine, col, cellStr, nullSet, hasCustomNulls)
			if err != nil {
				return 0, err
			}
			rowArgs[i] = val
		}
		if err := inserter.AddRow(rowArgs); err != nil {
			return 0, ClassifySQLError(engine, err, false, false)
		}
	}

	if inserter == nil {
		return 0, nil
	}
	if err := inserter.Flush(); err != nil {
		return 0, ClassifySQLError(engine, err, false, false)
	}
	return inserter.totalRows, nil
}

func importJSONStream(
	ctx context.Context,
	tx ExecQuerier,
	engine Engine,
	shape *TableShape,
	r io.Reader,
	hasHeader bool,
	nullSet map[string]bool,
	hasCustomNulls bool,
) (int64, error) {
	br := bufio.NewReaderSize(r, 256*1024)
	if bom, err := br.Peek(3); err == nil && len(bom) == 3 && bom[0] == 0xEF && bom[1] == 0xBB && bom[2] == 0xBF {
		_, _ = br.Discard(3)
	}

	dec := json.NewDecoder(br)
	dec.UseNumber()

	tok, err := dec.Token()
	if err == io.EOF {
		return 0, nil
	}
	if err != nil {
		return 0, RejectSQL(ErrQuery, "", 0, "JSON parse error: "+sanitizeSQLDetail(err.Error()))
	}

	byLower := make(map[string]Column, len(shape.Columns))
	for _, col := range shape.Columns {
		if !col.Writable && !(col.GeneratedKey && engine != EngineSQLServer) {
			continue
		}
		byLower[strings.ToLower(col.Name)] = col
	}
	writableDefaults := defaultWritableColumns(shape)

	var targetCols []Column
	var targetKeys []string
	var inserter *batchInserter
	defer func() {
		if inserter != nil {
			inserter.Close()
		}
	}()

	processObject := func(objMap map[string]any) error {
		lowerValues := make(map[string]any, len(objMap))
		for k, v := range objMap {
			lowerValues[strings.ToLower(strings.TrimSpace(k))] = v
		}
		if inserter == nil {
			for _, col := range shape.Columns {
				lk := strings.ToLower(col.Name)
				if _, ok := byLower[lk]; !ok {
					continue
				}
				if _, present := lowerValues[lk]; present {
					targetCols = append(targetCols, col)
					targetKeys = append(targetKeys, lk)
				}
			}
			var errIns error
			inserter, errIns = newBatchInserter(ctx, tx, engine, shape, targetCols)
			if errIns != nil {
				return errIns
			}
		}
		rowArgs := make([]any, len(targetCols))
		for i, col := range targetCols {
			rawVal, exists := lowerValues[targetKeys[i]]
			if !exists {
				rowArgs[i] = nil
				continue
			}
			coerced, err := coerceImportJSONVal(engine, col, rawVal, nullSet, hasCustomNulls)
			if err != nil {
				return err
			}
			rowArgs[i] = coerced
		}
		if err := inserter.AddRow(rowArgs); err != nil {
			return ClassifySQLError(engine, err, false, false)
		}
		return nil
	}

	processArray := func(arr []any) error {
		if inserter == nil {
			n := len(arr)
			if n > len(writableDefaults) {
				n = len(writableDefaults)
			}
			targetCols = writableDefaults[:n]
			var errIns error
			inserter, errIns = newBatchInserter(ctx, tx, engine, shape, targetCols)
			if errIns != nil {
				return errIns
			}
		}
		rowArgs := make([]any, len(targetCols))
		for i, col := range targetCols {
			var rawVal any
			if i < len(arr) {
				rawVal = arr[i]
			}
			coerced, err := coerceImportJSONVal(engine, col, rawVal, nullSet, hasCustomNulls)
			if err != nil {
				return err
			}
			rowArgs[i] = coerced
		}
		if err := inserter.AddRow(rowArgs); err != nil {
			return ClassifySQLError(engine, err, false, false)
		}
		return nil
	}

	if delim, ok := tok.(json.Delim); ok && delim == '[' {
		for dec.More() {
			var item any
			if err := dec.Decode(&item); err != nil {
				return 0, RejectSQL(ErrQuery, "", 0, "JSON array item parse error: "+sanitizeSQLDetail(err.Error()))
			}
			switch v := item.(type) {
			case map[string]any:
				if err := processObject(v); err != nil {
					return 0, err
				}
			case []any:
				if hasHeader && inserter == nil {
					// First row in array-of-arrays acts as header
					used := make(map[string]bool)
					for _, h := range v {
						key := strings.ToLower(strings.TrimSpace(formatScalarString(h)))
						if col, exists := byLower[key]; exists && !used[col.Name] {
							used[col.Name] = true
							targetCols = append(targetCols, col)
						}
					}
					var errIns error
					inserter, errIns = newBatchInserter(ctx, tx, engine, shape, targetCols)
					if errIns != nil {
						return 0, errIns
					}
					continue
				}
				if err := processArray(v); err != nil {
					return 0, err
				}
			default:
				return 0, Reject(ErrInvalid)
			}
		}
		_, _ = dec.Token() // closing ']'
	} else if delim, ok := tok.(json.Delim); ok && delim == '{' {
		// NDJSON stream starting with '{' — re-decode from buffered reader
		ndDec := json.NewDecoder(io.MultiReader(strings.NewReader("{"), dec.Buffered(), br))
		ndDec.UseNumber()
		for {
			var objMap map[string]any
			err := ndDec.Decode(&objMap)
			if err == io.EOF {
				break
			}
			if err != nil {
				return 0, RejectSQL(ErrQuery, "", 0, "NDJSON parse error: "+sanitizeSQLDetail(err.Error()))
			}
			if err := processObject(objMap); err != nil {
				return 0, err
			}
		}
	} else {
		return 0, Reject(ErrInvalid)
	}

	if inserter == nil {
		return 0, nil
	}
	if err := inserter.Flush(); err != nil {
		return 0, ClassifySQLError(engine, err, false, false)
	}
	return inserter.totalRows, nil
}
