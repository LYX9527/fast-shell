package sqlplugin

import (
	"archive/zip"
	"bufio"
	"bytes"
	"context"
	"encoding/csv"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

type ExportDataRequest struct {
	DestPath    string `json:"destPath"`
	Format      string `json:"format"` // "csv" | "json" | "ndjson" | "sql" | "xlsx"
	TableSchema string `json:"tableSchema,omitempty"`
	TableName   string `json:"tableName,omitempty"`
	SQL         string `json:"sql,omitempty"`
	MaxRows     uint64 `json:"maxRows,omitempty"`
}

type ExportDataResponse struct {
	RowsExported int64 `json:"rowsExported"`
	BytesWritten int64 `json:"bytesWritten"`
}

type byteCountingWriter struct {
	w io.Writer
	n int64
}

func (c *byteCountingWriter) Write(p []byte) (int, error) {
	written, err := c.w.Write(p)
	c.n += int64(written)
	return written, err
}

func validateLocalFilePath(path string) (string, error) {
	p := strings.TrimSpace(path)
	if p == "" || strings.IndexByte(p, 0) >= 0 {
		return "", Reject(ErrInvalid)
	}
	return filepath.Clean(p), nil
}

// ============================================================================
// 1. OpExportData — Streaming Database Cursor -> CSV / JSON / NDJSON / SQL / XLSX
// ============================================================================

func handleExportData(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req ExportDataRequest
	if err := ReadJSONPayload(in, CellMax, &req); err != nil {
		return err
	}
	destPath, err := validateLocalFilePath(req.DestPath)
	if err != nil {
		return err
	}
	req.DestPath = destPath
	format := strings.ToLower(strings.TrimSpace(req.Format))
	switch format {
	case "csv", "json", "ndjson", "sql", "xlsx":
		req.Format = format
	default:
		return Reject(ErrInvalid)
	}

	var querySQL string
	var targetTable string
	if strings.TrimSpace(req.SQL) != "" {
		querySQL = strings.TrimSpace(req.SQL)
		if !IsReadOnlySQL(querySQL, session.Engine) {
			return Reject(ErrReadOnly)
		}
		if session.Engine == EngineOracle {
			querySQL = strings.TrimRight(querySQL, "; \t\r\n")
		}
		if strings.TrimSpace(req.TableName) != "" && validDDLIdentifier(req.TableName) {
			obj := ResolveTableObject(session, req.TableSchema, req.TableName)
			targetTable = session.Engine.QualifiedName(obj)
		} else {
			targetTable = session.Engine.QuoteIdent("export_data")
		}
	} else if validDDLIdentifier(req.TableName) {
		obj := ResolveTableObject(session, req.TableSchema, req.TableName)
		targetTable = session.Engine.QualifiedName(obj)
		querySQL = "SELECT * FROM " + targetTable
	} else {
		return Reject(ErrInvalid)
	}

	// Allow long-running streaming exports (up to 30 minutes) while remaining cancellable via OpCancelRequest.
	qctx, cancel := context.WithTimeout(ctx, 30*time.Minute)
	defer cancel()

	runner, inTx, unlock := session.AcquireExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}
	defer unlock()
	rows, err := runner.QueryContext(qctx, querySQL)
	if err != nil {
		return session.WrapError(err)
	}
	defer rows.Close()

	colNames, err := rows.Columns()
	if err != nil {
		return session.WrapError(err)
	}
	colTypes, err := rows.ColumnTypes()
	if err != nil {
		return session.WrapError(err)
	}
	dbTypes := make([]string, len(colNames))
	for i := range colNames {
		if i < len(colTypes) && colTypes[i] != nil {
			dbTypes[i] = colTypes[i].DatabaseTypeName()
		}
	}

	rawVals := make([]any, len(colNames))
	scanPtrs := make([]any, len(colNames))
	for i := range rawVals {
		scanPtrs[i] = &rawVals[i]
	}

	hitMax := false
	var emitted uint64
	nextRow := func() ([]any, bool, error) {
		if req.MaxRows > 0 && emitted >= req.MaxRows {
			// Probe if more rows exist so we can abort unread stream on non-tx pool connections.
			if rows.Next() {
				hitMax = true
			}
			return nil, false, rows.Err()
		}
		if !rows.Next() {
			return nil, false, rows.Err()
		}
		for i := range rawVals {
			rawVals[i] = nil
		}
		if err := rows.Scan(scanPtrs...); err != nil {
			return nil, false, err
		}
		emitted++
		rowCopy := make([]any, len(rawVals))
		for i, v := range rawVals {
			if b, ok := v.([]byte); ok && b != nil {
				cp := make([]byte, len(b))
				copy(cp, b)
				rowCopy[i] = cp
			} else {
				rowCopy[i] = v
			}
		}
		return rowCopy, true, nil
	}

	rowsExported, bytesWritten, err := ExportStreamToFile(session.Engine, targetTable, colNames, dbTypes, nextRow, req)
	if hitMax && !inTx {
		cancel()
	}
	if err != nil {
		var rej *RejectedError
		if errors.As(err, &rej) {
			return rej
		}
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}

	return WriteJSONText(body, ExportDataResponse{
		RowsExported: rowsExported,
		BytesWritten: bytesWritten,
	})
}

func ExportStreamToFile(
	engine Engine,
	targetTable string,
	colNames []string,
	dbTypes []string,
	nextRow func() ([]any, bool, error),
	req ExportDataRequest,
) (int64, int64, error) {
	if err := os.MkdirAll(filepath.Dir(req.DestPath), 0o755); err != nil {
		return 0, 0, err
	}
	f, err := os.Create(req.DestPath)
	if err != nil {
		return 0, 0, err
	}
	cw := &byteCountingWriter{w: f}
	bw := bufio.NewWriterSize(cw, 256*1024)

	var rowsExported int64
	switch strings.ToLower(req.Format) {
	case "csv":
		rowsExported, err = exportStreamCSV(bw, colNames, dbTypes, nextRow)
	case "json":
		rowsExported, err = exportStreamJSON(bw, colNames, dbTypes, nextRow, false)
	case "ndjson":
		rowsExported, err = exportStreamJSON(bw, colNames, dbTypes, nextRow, true)
	case "sql":
		rowsExported, err = exportStreamSQL(bw, engine, targetTable, colNames, dbTypes, nextRow)
	case "xlsx":
		rowsExported, err = exportStreamXLSX(bw, colNames, dbTypes, nextRow)
	default:
		_ = f.Close()
		return 0, 0, Reject(ErrInvalid)
	}
	if err != nil {
		_ = f.Close()
		return rowsExported, cw.n, err
	}
	if err := bw.Flush(); err != nil {
		_ = f.Close()
		return rowsExported, cw.n, err
	}
	if err := f.Close(); err != nil {
		return rowsExported, cw.n, err
	}
	return rowsExported, cw.n, nil
}

type exportedCellKind uint8

const (
	expNull exportedCellKind = iota
	expBool
	expNumber
	expString
	expBytes
)

type exportedCell struct {
	kind    exportedCellKind
	boolVal bool
	text    string
	raw     []byte
}

func classifyExportCell(val any, dbType string) exportedCell {
	if val == nil {
		return exportedCell{kind: expNull}
	}
	upperType := strings.ToUpper(dbType)
	isBinary := strings.Contains(upperType, "BLOB") ||
		strings.Contains(upperType, "BINARY") ||
		strings.Contains(upperType, "BYTEA") ||
		upperType == "RAW" || upperType == "LONG RAW" || upperType == "BFILE" ||
		upperType == "IMAGE" || upperType == "ROWVERSION"
	isNumeric := strings.Contains(upperType, "INT") ||
		strings.Contains(upperType, "DEC") ||
		strings.Contains(upperType, "NUM") ||
		strings.Contains(upperType, "FLOAT") ||
		strings.Contains(upperType, "DOUBLE") ||
		strings.Contains(upperType, "REAL") ||
		strings.Contains(upperType, "MONEY") ||
		upperType == "NUMBER"
	isBool := upperType == "BOOL" || upperType == "BOOLEAN" || upperType == "BIT"

	switch v := val.(type) {
	case bool:
		return exportedCell{kind: expBool, boolVal: v}
	case int64, int32, int16, int8, int, uint64, uint32, uint16, uint8, uint:
		s := formatScalarString(v)
		return exportedCell{kind: expNumber, text: s}
	case float64, float32:
		s := formatScalarString(v)
		if isValidJSONNumber(s) {
			return exportedCell{kind: expNumber, text: s}
		}
		return exportedCell{kind: expString, text: s}
	case time.Time:
		return exportedCell{kind: expString, text: formatTimeValue(v, upperType)}
	case []byte:
		if v == nil {
			return exportedCell{kind: expNull}
		}
		if isBinary || !utf8.Valid(v) {
			return exportedCell{kind: expBytes, raw: v, text: "0x" + hex.EncodeToString(v)}
		}
		s := string(v)
		if isBool && (s == "0" || s == "1" || strings.EqualFold(s, "true") || strings.EqualFold(s, "false")) {
			return exportedCell{kind: expBool, boolVal: s == "1" || strings.EqualFold(s, "true")}
		}
		if isNumeric && isValidJSONNumber(s) {
			return exportedCell{kind: expNumber, text: s}
		}
		return exportedCell{kind: expString, text: s}
	case string:
		if !utf8.ValidString(v) {
			b := []byte(v)
			return exportedCell{kind: expBytes, raw: b, text: "0x" + hex.EncodeToString(b)}
		}
		if isNumeric && isValidJSONNumber(v) {
			return exportedCell{kind: expNumber, text: v}
		}
		return exportedCell{kind: expString, text: v}
	default:
		s := formatScalarString(v)
		if isNumeric && isValidJSONNumber(s) {
			return exportedCell{kind: expNumber, text: s}
		}
		return exportedCell{kind: expString, text: s}
	}
}

func isValidJSONNumber(s string) bool {
	if s == "" {
		return false
	}
	i := 0
	if s[i] == '-' {
		i++
		if i == len(s) {
			return false
		}
	}
	if s[i] == '0' {
		i++
		if i < len(s) && s[i] >= '0' && s[i] <= '9' {
			return false // Leading zero not valid in JSON
		}
	} else if s[i] >= '1' && s[i] <= '9' {
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i++
		}
	} else {
		return false
	}
	if i < len(s) && s[i] == '.' {
		i++
		if i == len(s) || s[i] < '0' || s[i] > '9' {
			return false
		}
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i++
		}
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i++
		if i < len(s) && (s[i] == '+' || s[i] == '-') {
			i++
		}
		if i == len(s) || s[i] < '0' || s[i] > '9' {
			return false
		}
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i++
		}
	}
	return i == len(s)
}

func exportStreamCSV(w *bufio.Writer, colNames []string, dbTypes []string, nextRow func() ([]any, bool, error)) (int64, error) {
	// UTF-8 BOM so Excel opens UTF-8 CSV directly without mojibake
	if _, err := w.Write([]byte{0xEF, 0xBB, 0xBF}); err != nil {
		return 0, err
	}
	cw := csv.NewWriter(w)
	if err := cw.Write(colNames); err != nil {
		return 0, err
	}
	record := make([]string, len(colNames))
	var count int64
	for {
		vals, ok, err := nextRow()
		if err != nil {
			return count, err
		}
		if !ok {
			break
		}
		for i, v := range vals {
			c := classifyExportCell(v, dbTypes[i])
			switch c.kind {
			case expNull:
				record[i] = ""
			case expBool:
				if c.boolVal {
					record[i] = "true"
				} else {
					record[i] = "false"
				}
			default:
				record[i] = c.text
			}
		}
		if err := cw.Write(record); err != nil {
			return count, err
		}
		count++
		if count%1000 == 0 {
			cw.Flush()
			if err := cw.Error(); err != nil {
				return count, err
			}
		}
	}
	cw.Flush()
	return count, cw.Error()
}

func exportStreamJSON(w *bufio.Writer, colNames []string, dbTypes []string, nextRow func() ([]any, bool, error), ndjson bool) (int64, error) {
	encodedKeys := make([][]byte, len(colNames))
	for i, name := range colNames {
		kb, err := json.Marshal(name)
		if err != nil {
			return 0, err
		}
		encodedKeys[i] = kb
	}
	if !ndjson {
		if _, err := w.WriteString("[\n"); err != nil {
			return 0, err
		}
	}
	var count int64
	var lineBuf bytes.Buffer
	for {
		vals, ok, err := nextRow()
		if err != nil {
			return count, err
		}
		if !ok {
			break
		}
		lineBuf.Reset()
		if !ndjson {
			if count > 0 {
				lineBuf.WriteString(",\n")
			}
			lineBuf.WriteString("  {")
		} else {
			lineBuf.WriteByte('{')
		}
		for i, v := range vals {
			if i > 0 {
				lineBuf.WriteByte(',')
			}
			lineBuf.Write(encodedKeys[i])
			lineBuf.WriteByte(':')
			c := classifyExportCell(v, dbTypes[i])
			switch c.kind {
			case expNull:
				lineBuf.WriteString("null")
			case expBool:
				if c.boolVal {
					lineBuf.WriteString("true")
				} else {
					lineBuf.WriteString("false")
				}
			case expNumber:
				lineBuf.WriteString(c.text)
			default:
				appendJSONString(&lineBuf, c.text)
			}
		}
		lineBuf.WriteByte('}')
		if ndjson {
			lineBuf.WriteByte('\n')
		}
		if _, err := w.Write(lineBuf.Bytes()); err != nil {
			return count, err
		}
		count++
	}
	if !ndjson {
		if count > 0 {
			if _, err := w.WriteString("\n]\n"); err != nil {
				return count, err
			}
		} else {
			if _, err := w.WriteString("]\n"); err != nil {
				return count, err
			}
		}
	}
	return count, nil
}

func appendJSONString(b *bytes.Buffer, s string) {
	var tmp bytes.Buffer
	enc := json.NewEncoder(&tmp)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(s)
	raw := tmp.Bytes()
	if len(raw) > 0 && raw[len(raw)-1] == '\n' {
		raw = raw[:len(raw)-1]
	}
	b.Write(raw)
}

func exportStreamSQL(
	w *bufio.Writer,
	engine Engine,
	targetTable string,
	colNames []string,
	dbTypes []string,
	nextRow func() ([]any, bool, error),
) (int64, error) {
	quotedCols := make([]string, len(colNames))
	for i, name := range colNames {
		quotedCols[i] = engine.QuoteIdent(name)
	}
	insertPrefix := "INSERT INTO " + targetTable + " (" + strings.Join(quotedCols, ", ") + ") VALUES"
	batchCap := 100
	if engine == EngineOracle {
		batchCap = 1
	}

	var count int64
	inBatch := 0
	for {
		vals, ok, err := nextRow()
		if err != nil {
			return count, err
		}
		if !ok {
			break
		}
		if inBatch == 0 {
			if count > 0 {
				if err := w.WriteByte('\n'); err != nil {
					return count, err
				}
			}
			if _, err := w.WriteString(insertPrefix); err != nil {
				return count, err
			}
			if batchCap == 1 {
				if _, err := w.WriteString(" ("); err != nil {
					return count, err
				}
			} else {
				if _, err := w.WriteString("\n  ("); err != nil {
					return count, err
				}
			}
		} else {
			if _, err := w.WriteString(",\n  ("); err != nil {
				return count, err
			}
		}
		for i, v := range vals {
			if i > 0 {
				if _, err := w.WriteString(", "); err != nil {
					return count, err
				}
			}
			c := classifyExportCell(v, dbTypes[i])
			lit := formatSQLLiteral(engine, c)
			if _, err := w.WriteString(lit); err != nil {
				return count, err
			}
		}
		if err := w.WriteByte(')'); err != nil {
			return count, err
		}
		inBatch++
		count++
		if inBatch >= batchCap {
			if _, err := w.WriteString(";\n"); err != nil {
				return count, err
			}
			inBatch = 0
		}
	}
	if inBatch > 0 {
		if _, err := w.WriteString(";\n"); err != nil {
			return count, err
		}
	}
	return count, nil
}

func formatSQLLiteral(engine Engine, c exportedCell) string {
	switch c.kind {
	case expNull:
		return "NULL"
	case expBool:
		if engine == EngineSQLServer || engine.IsOracleFamily() {
			if c.boolVal {
				return "1"
			}
			return "0"
		}
		if c.boolVal {
			return "TRUE"
		}
		return "FALSE"
	case expNumber:
		return c.text
	case expBytes:
		hx := hex.EncodeToString(c.raw)
		switch engine {
		case EngineMySQL, EngineMariaDB:
			return "X'" + hx + "'"
		case EnginePostgres, EngineKingbase:
			return "'\\x" + hx + "'::bytea"
		case EngineSQLServer:
			return "0x" + hx
		default:
			return "HEXTORAW('" + strings.ToUpper(hx) + "')"
		}
	default:
		if engine.IsMySQLFamily() {
			var b strings.Builder
			b.Grow(len(c.text) + 8)
			b.WriteByte('\'')
			for i := 0; i < len(c.text); i++ {
				switch c.text[i] {
				case '\'':
					b.WriteString("''")
				case '\\':
					b.WriteString("\\\\")
				case 0:
					b.WriteString("\\0")
				case '\n':
					b.WriteString("\\n")
				case '\r':
					b.WriteString("\\r")
				default:
					b.WriteByte(c.text[i])
				}
			}
			b.WriteByte('\'')
			return b.String()
		}
		return "'" + strings.ReplaceAll(c.text, "'", "''") + "'"
	}
}

const xlsxMaxDataRowsPerSheet = 1_048_575 // Row 1 is header, Excel max is 1,048,576 rows per sheet

func exportStreamXLSX(w io.Writer, colNames []string, dbTypes []string, nextRow func() ([]any, bool, error)) (int64, error) {
	zw := zip.NewWriter(w)

	// Precompute column letters ("A", "B", ..., "AA", ...)
	colLetters := make([]string, len(colNames))
	for i := range colNames {
		colLetters[i] = xlsxColumnName(i)
	}

	var totalRows int64
	sheetCount := 0
	var currentSheet io.Writer
	sheetRowNum := 0

	openNextSheet := func() error {
		if currentSheet != nil {
			if _, err := io.WriteString(currentSheet, `</sheetData></worksheet>`); err != nil {
				return err
			}
		}
		sheetCount++
		entryName := fmt.Sprintf("xl/worksheets/sheet%d.xml", sheetCount)
		sw, err := zw.Create(entryName)
		if err != nil {
			return err
		}
		currentSheet = sw
		sheetRowNum = 1
		if _, err := io.WriteString(sw, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>`+"\n"+
			`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>`); err != nil {
			return err
		}
		// Header row (style s="1" bold)
		var hb strings.Builder
		hb.WriteString(`<row r="1">`)
		for i, name := range colNames {
			hb.WriteString(`<c r="`)
			hb.WriteString(colLetters[i])
			hb.WriteString(`1" s="1" t="inlineStr"><is><t xml:space="preserve">`)
			writeEscapedXLSXText(&hb, name)
			hb.WriteString(`</t></is></c>`)
		}
		hb.WriteString(`</row>`)
		_, err = io.WriteString(sw, hb.String())
		return err
	}

	if err := openNextSheet(); err != nil {
		_ = zw.Close()
		return 0, err
	}

	var rowBuf strings.Builder
	for {
		vals, ok, err := nextRow()
		if err != nil {
			_ = zw.Close()
			return totalRows, err
		}
		if !ok {
			break
		}
		if sheetRowNum >= xlsxMaxDataRowsPerSheet+1 {
			if err := openNextSheet(); err != nil {
				_ = zw.Close()
				return totalRows, err
			}
		}
		sheetRowNum++
		rowStr := strconv.Itoa(sheetRowNum)
		rowBuf.Reset()
		rowBuf.WriteString(`<row r="`)
		rowBuf.WriteString(rowStr)
		rowBuf.WriteString(`">`)
		for i, v := range vals {
			c := classifyExportCell(v, dbTypes[i])
			if c.kind == expNull {
				continue
			}
			ref := colLetters[i] + rowStr
			switch c.kind {
			case expBool:
				rowBuf.WriteString(`<c r="`)
				rowBuf.WriteString(ref)
				rowBuf.WriteString(`" t="b"><v>`)
				if c.boolVal {
					rowBuf.WriteByte('1')
				} else {
					rowBuf.WriteByte('0')
				}
				rowBuf.WriteString(`</v></c>`)
			case expNumber:
				if isSafeExcelFloatNumber(c.text) {
					rowBuf.WriteString(`<c r="`)
					rowBuf.WriteString(ref)
					rowBuf.WriteString(`" t="n"><v>`)
					rowBuf.WriteString(c.text)
					rowBuf.WriteString(`</v></c>`)
				} else {
					// Preserve 64-bit Snowflake IDs / high-precision decimals (>15 digits) without IEEE-754 rounding
					rowBuf.WriteString(`<c r="`)
					rowBuf.WriteString(ref)
					rowBuf.WriteString(`" t="inlineStr"><is><t>`)
					writeEscapedXLSXText(&rowBuf, c.text)
					rowBuf.WriteString(`</t></is></c>`)
				}
			default:
				rowBuf.WriteString(`<c r="`)
				rowBuf.WriteString(ref)
				rowBuf.WriteString(`" t="inlineStr"><is><t xml:space="preserve">`)
				writeEscapedXLSXText(&rowBuf, c.text)
				rowBuf.WriteString(`</t></is></c>`)
			}
		}
		rowBuf.WriteString(`</row>`)
		if _, err := io.WriteString(currentSheet, rowBuf.String()); err != nil {
			_ = zw.Close()
			return totalRows, err
		}
		totalRows++
	}

	if currentSheet != nil {
		if _, err := io.WriteString(currentSheet, `</sheetData></worksheet>`); err != nil {
			_ = zw.Close()
			return totalRows, err
		}
	}

	// Write package metadata entries after streaming worksheets
	var ct strings.Builder
	ct.WriteString(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` + "\n" +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
		`<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>`)
	for s := 1; s <= sheetCount; s++ {
		ct.WriteString(fmt.Sprintf(`<Override PartName="/xl/worksheets/sheet%d.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`, s))
	}
	ct.WriteString(`</Types>`)
	if err := writeZipTextEntry(zw, "[Content_Types].xml", ct.String()); err != nil {
		_ = zw.Close()
		return totalRows, err
	}

	const rootRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>`
	if err := writeZipTextEntry(zw, "_rels/.rels", rootRels); err != nil {
		_ = zw.Close()
		return totalRows, err
	}

	var wb strings.Builder
	wb.WriteString(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` + "\n" +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>`)
	for s := 1; s <= sheetCount; s++ {
		name := "Sheet1"
		if sheetCount > 1 || s > 1 {
			name = fmt.Sprintf("Sheet%d", s)
		}
		wb.WriteString(fmt.Sprintf(`<sheet name="%s" sheetId="%d" r:id="rId%d"/>`, name, s, s))
	}
	wb.WriteString(`</sheets></workbook>`)
	if err := writeZipTextEntry(zw, "xl/workbook.xml", wb.String()); err != nil {
		_ = zw.Close()
		return totalRows, err
	}

	var wbRels strings.Builder
	wbRels.WriteString(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` + "\n" +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)
	for s := 1; s <= sheetCount; s++ {
		wbRels.WriteString(fmt.Sprintf(`<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet%d.xml"/>`, s, s))
	}
	wbRels.WriteString(fmt.Sprintf(`<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`, sheetCount+1))
	wbRels.WriteString(`</Relationships>`)
	if err := writeZipTextEntry(zw, "xl/_rels/workbook.xml.rels", wbRels.String()); err != nil {
		_ = zw.Close()
		return totalRows, err
	}

	const stylesXML = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <fonts count="2">
    <font><sz val="11"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><name val="Calibri"/></font>
  </fonts>
  <fills count="2">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
  </fills>
  <borders count="1">
    <border><left/><right/><top/><bottom/><diagonal/></border>
  </borders>
  <cellStyleXfs count="1">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>
  </cellStyleXfs>
  <cellXfs count="2">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>
  </cellXfs>
</styleSheet>`
	if err := writeZipTextEntry(zw, "xl/styles.xml", stylesXML); err != nil {
		_ = zw.Close()
		return totalRows, err
	}

	if err := zw.Close(); err != nil {
		return totalRows, err
	}
	return totalRows, nil
}

func writeZipTextEntry(zw *zip.Writer, name string, content string) error {
	ew, err := zw.Create(name)
	if err != nil {
		return err
	}
	_, err = io.WriteString(ew, content)
	return err
}

func xlsxColumnName(index int) string {
	var buf [8]byte
	pos := len(buf)
	n := index
	for {
		pos--
		buf[pos] = byte('A' + (n % 26))
		n = n/26 - 1
		if n < 0 {
			break
		}
	}
	return string(buf[pos:])
}

func isSafeExcelFloatNumber(s string) bool {
	if !isValidJSONNumber(s) {
		return false
	}
	sigDigits := 0
	for i := 0; i < len(s); i++ {
		if s[i] >= '0' && s[i] <= '9' {
			sigDigits++
		}
	}
	return sigDigits <= 15
}

func writeEscapedXLSXText(b *strings.Builder, s string) {
	// Excel limits cell text to 32,767 characters and rejects XML 1.0 illegal control characters.
	const maxChars = 32767
	chars := 0
	for _, r := range s {
		if chars >= maxChars {
			break
		}
		if r < 0x20 && r != '\t' && r != '\n' && r != '\r' {
			continue
		}
		if r == 0xFFFE || r == 0xFFFF {
			continue
		}
		chars++
		switch r {
		case '&':
			b.WriteString("&amp;")
		case '<':
			b.WriteString("&lt;")
		case '>':
			b.WriteString("&gt;")
		case '"':
			b.WriteString("&quot;")
		case '\'':
			b.WriteString("&apos;")
		default:
			b.WriteRune(r)
		}
	}
}
