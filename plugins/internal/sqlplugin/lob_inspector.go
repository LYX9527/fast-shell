package sqlplugin

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	dm "gitee.com/chunanyong/dm"
)

type FetchFullLobRequest struct {
	Database  string   `json:"database"`
	Schema    string   `json:"schema"`
	Table     string   `json:"table"`
	Column    string   `json:"column"`
	PKColumns []string `json:"pkColumns"`
	PKValues  []any    `json:"pkValues"`
}

type FetchFullLobResponse struct {
	IsNull     bool   `json:"isNull"`
	ByteLength int    `json:"byteLength"`
	Mime       string `json:"mime"`
	Encoding   string `json:"encoding"` // "utf8" | "base64"
	Data       string `json:"data"`
}

func resolveScopedTableObject(session *Session, database, schema, table string) ObjectRef {
	db := strings.TrimSpace(database)
	sch := strings.TrimSpace(schema)
	tbl := strings.TrimSpace(table)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		cat := db
		if cat == "" {
			cat = sch
		}
		if cat == "" {
			cat = session.Database()
		}
		return ObjectRef{Catalog: cat, Name: tbl, Type: "BASE TABLE"}
	case EngineSQLServer:
		cat := db
		if cat == "" {
			cat = session.Database()
		}
		if sch == "" {
			sch = "dbo"
		}
		return ObjectRef{Catalog: cat, Schema: sch, Name: tbl, Type: "BASE TABLE"}
	case EngineOracle, EngineDM:
		if sch == "" {
			sch = db
		}
		if sch == "" {
			sch = session.Database()
			if sch == "" {
				sch = session.ResolvedCatalog()
			}
		}
		return ObjectRef{Schema: sch, Name: tbl, Type: "TABLE"}
	default:
		if sch == "" {
			sch = "public"
		}
		if db == "" {
			db = session.Database()
			if db == "" {
				db = session.ResolvedCatalog()
			}
		}
		return ObjectRef{Catalog: db, Schema: sch, Name: tbl, Type: "TABLE"}
	}
}

func handleFetchFullLob(ctx context.Context, session *Session, catalog *Catalog, in *WireReader, body *WireWriter) error {
	var req FetchFullLobRequest
	if err := ReadJSONPayload(in, 256*1024, &req); err != nil {
		return err
	}
	if !validDDLIdentifier(req.Table) || !validDDLIdentifier(req.Column) {
		return Reject(ErrInvalid)
	}
	if len(req.PKColumns) == 0 || len(req.PKColumns) > ColMax || len(req.PKColumns) != len(req.PKValues) {
		return Reject(ErrInvalid)
	}
	for _, pkc := range req.PKColumns {
		if !validDDLIdentifier(pkc) {
			return Reject(ErrInvalid)
		}
	}

	obj := resolveScopedTableObject(session, req.Database, req.Schema, req.Table)
	qualified := session.Engine.QualifiedName(obj)

	// Optional shape lookup for accurate typed PK binding & JSON/XML projection
	var colByLower map[string]Column
	if shape, err := catalog.Shape(ctx, obj); err == nil && shape != nil {
		colByLower = make(map[string]Column, len(shape.Columns))
		for _, c := range shape.Columns {
			colByLower[strings.ToLower(c.Name)] = c
		}
	}

	targetIdent := session.Engine.QuoteIdent(req.Column)
	selectExpr := targetIdent
	if colMeta, ok := colByLower[strings.ToLower(req.Column)]; ok {
		rawType := strings.ToLower(colMeta.RawType)
		switch {
		case session.Engine.IsMySQLFamily() && rawType == "json":
			selectExpr = "CAST(" + targetIdent + " AS CHAR)"
		case session.Engine.IsPostgresFamily() && (rawType == "json" || rawType == "jsonb" || rawType == "xml"):
			selectExpr = targetIdent + "::pg_catalog.text"
		}
	}

	var whereParts []string
	var args []any
	paramIdx := 1
	for i, pkName := range req.PKColumns {
		pkIdent := session.Engine.QuoteIdent(pkName)
		rawVal := req.PKValues[i]
		if rawVal == nil {
			whereParts = append(whereParts, pkIdent+" IS NULL")
			continue
		}
		strVal := jsonAnyToString(rawVal)
		var boundArg any = strVal
		if colMeta, ok := colByLower[strings.ToLower(pkName)]; ok && colMeta.Type != ValUnknown {
			if tv, err := ParseTypedValue(session.Engine, colMeta, strVal); err == nil {
				boundArg = tv.Raw
			}
		} else {
			switch v := rawVal.(type) {
			case json.Number:
				if i64, err := v.Int64(); err == nil {
					boundArg = i64
				} else {
					boundArg = v.String()
				}
			case bool:
				boundArg = v
			}
		}

		placeholder := "?"
		switch session.Engine {
		case EngineMySQL, EngineMariaDB, EngineDM:
			placeholder = "?"
		default:
			placeholder = session.Engine.Placeholder(paramIdx)
		}
		paramIdx++
		whereParts = append(whereParts, pkIdent+" = "+placeholder)
		args = append(args, boundArg)
	}

	whereSQL := strings.Join(whereParts, " AND ")
	var querySQL string
	switch session.Engine {
	case EngineSQLServer:
		querySQL = "SELECT TOP (1) " + selectExpr + " FROM " + qualified + " WHERE " + whereSQL
	case EngineOracle:
		querySQL = "SELECT " + selectExpr + " FROM " + qualified + " WHERE " + whereSQL + " AND ROWNUM = 1"
	case EngineDM:
		querySQL = "SELECT " + selectExpr + " FROM " + qualified + " WHERE " + whereSQL + " AND ROWNUM = 1"
	default:
		querySQL = "SELECT " + selectExpr + " FROM " + qualified + " WHERE " + whereSQL + " LIMIT 1"
	}

	qctx, cancel := session.QueryContext(ctx, 45)
	defer cancel()

	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}
	rows, err := runner.QueryContext(qctx, querySQL, args...)
	if err != nil {
		return session.WrapError(err)
	}
	defer rows.Close()

	if !rows.Next() {
		if err := rows.Err(); err != nil {
			return session.WrapError(err)
		}
		return RejectSQL(ErrQuery, "02000", 0, "target row not found for primary key")
	}

	var scanned any
	if err := rows.Scan(&scanned); err != nil {
		return session.WrapError(err)
	}

	rawBytes, isNull, err := extractLobRawBytes(scanned, CellMax)
	if err != nil {
		return session.WrapError(err)
	}
	if isNull {
		return WriteJSONText(body, FetchFullLobResponse{
			IsNull:     true,
			ByteLength: 0,
			Mime:       "application/octet-stream",
			Encoding:   "utf8",
			Data:       "",
		})
	}

	mimeType, encoding, encodedData := DetectLobMimeAndEncode(rawBytes)
	return WriteJSONText(body, FetchFullLobResponse{
		IsNull:     false,
		ByteLength: len(rawBytes),
		Mime:       mimeType,
		Encoding:   encoding,
		Data:       encodedData,
	})
}

func jsonAnyToString(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case json.Number:
		return x.String()
	case bool:
		if x {
			return "true"
		}
		return "false"
	default:
		return fmt.Sprintf("%v", v)
	}
}

func extractLobRawBytes(val any, maxBytes int) ([]byte, bool, error) {
	if val == nil {
		return nil, true, nil
	}
	switch v := val.(type) {
	case []byte:
		if v == nil {
			return nil, true, nil
		}
		if len(v) > maxBytes {
			v = v[:maxBytes]
		}
		cp := make([]byte, len(v))
		copy(cp, v)
		return cp, false, nil

	case string:
		b := []byte(v)
		if len(b) > maxBytes {
			b = b[:maxBytes]
		}
		return b, false, nil

	case *dm.DmBlob:
		if v == nil {
			return nil, true, nil
		}
		data, err := io.ReadAll(io.LimitReader(v, int64(maxBytes)))
		if err != nil && err != io.EOF {
			return nil, false, err
		}
		return data, false, nil

	case dm.DmBlob:
		data, err := io.ReadAll(io.LimitReader(&v, int64(maxBytes)))
		if err != nil && err != io.EOF {
			return nil, false, err
		}
		return data, false, nil

	case *dm.DmClob:
		if v == nil {
			return nil, true, nil
		}
		n, err := v.GetLength()
		if err != nil {
			return nil, false, err
		}
		if n <= 0 {
			return []byte{}, false, nil
		}
		if n > int64(maxBytes) {
			n = int64(maxBytes)
		}
		s, err := v.ReadString(1, int(n))
		if err != nil && err != io.EOF {
			return nil, false, err
		}
		b := []byte(s)
		if len(b) > maxBytes {
			b = b[:maxBytes]
		}
		return b, false, nil

	case dm.DmClob:
		n, err := v.GetLength()
		if err != nil {
			return nil, false, err
		}
		if n <= 0 {
			return []byte{}, false, nil
		}
		if n > int64(maxBytes) {
			n = int64(maxBytes)
		}
		s, err := v.ReadString(1, int(n))
		if err != nil && err != io.EOF {
			return nil, false, err
		}
		b := []byte(s)
		if len(b) > maxBytes {
			b = b[:maxBytes]
		}
		return b, false, nil

	case io.Reader:
		data, err := io.ReadAll(io.LimitReader(v, int64(maxBytes)))
		if err != nil && err != io.EOF {
			return nil, false, err
		}
		return data, false, nil

	case time.Time:
		return []byte(v.Format("2006-01-02 15:04:05.999999999-07:00")), false, nil

	case sql.NullString:
		if !v.Valid {
			return nil, true, nil
		}
		b := []byte(v.String)
		if len(b) > maxBytes {
			b = b[:maxBytes]
		}
		return b, false, nil

	default:
		b := []byte(formatScalarString(v))
		if len(b) > maxBytes {
			b = b[:maxBytes]
		}
		return b, false, nil
	}
}

// DetectLobMimeAndEncode classifies raw LOB bytes into one of:
// image/png, image/jpeg, image/gif, image/webp, application/pdf, application/json, text/plain, application/octet-stream
// and encodes text/JSON as "utf8" and binary/media formats as "base64".
func DetectLobMimeAndEncode(b []byte) (mimeType string, encoding string, data string) {
	if len(b) == 0 {
		return "text/plain", "utf8", ""
	}
	if len(b) >= 8 && bytes.Equal(b[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) {
		return "image/png", "base64", base64.StdEncoding.EncodeToString(b)
	}
	if len(b) >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF {
		return "image/jpeg", "base64", base64.StdEncoding.EncodeToString(b)
	}
	if len(b) >= 6 && (bytes.Equal(b[:6], []byte("GIF87a")) || bytes.Equal(b[:6], []byte("GIF89a"))) {
		return "image/gif", "base64", base64.StdEncoding.EncodeToString(b)
	}
	if len(b) >= 12 && bytes.Equal(b[:4], []byte("RIFF")) && bytes.Equal(b[8:12], []byte("WEBP")) {
		return "image/webp", "base64", base64.StdEncoding.EncodeToString(b)
	}
	if len(b) >= 5 && bytes.Equal(b[:5], []byte("%PDF-")) {
		return "application/pdf", "base64", base64.StdEncoding.EncodeToString(b)
	}

	if isReadableUTF8Lob(b) {
		trimmed := bytes.TrimSpace(b)
		if len(trimmed) > 0 && (trimmed[0] == '{' || trimmed[0] == '[') && json.Valid(trimmed) {
			return "application/json", "utf8", string(b)
		}
		return "text/plain", "utf8", string(b)
	}

	return "application/octet-stream", "base64", base64.StdEncoding.EncodeToString(b)
}

func isReadableUTF8Lob(b []byte) bool {
	if bytes.IndexByte(b, 0) >= 0 || !utf8.Valid(b) {
		return false
	}
	// Sample up to first 64 KiB for binary control characters
	sample := b
	if len(sample) > 65536 {
		cut := 65536
		for cut > 0 && !utf8.RuneStart(sample[cut]) {
			cut--
		}
		sample = sample[:cut]
	}
	for i := 0; i < len(sample); {
		r, w := utf8.DecodeRune(sample[i:])
		if r == utf8.RuneError && w == 1 {
			return false
		}
		if r != '\t' && r != '\n' && r != '\r' && unicode.IsControl(r) {
			return false
		}
		i += w
	}
	return true
}
