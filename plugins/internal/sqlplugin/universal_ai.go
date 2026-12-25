package sqlplugin

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"regexp"
	"strconv"
	"strings"
)

type UniversalAISchemaRequest struct {
	Schema    string `json:"schema,omitempty"`
	MaxTables int    `json:"maxTables,omitempty"`
}

type UniversalAIColumn struct {
	Name         string `json:"name"`
	DataType     string `json:"dataType"`
	Nullable     bool   `json:"nullable"`
	IsPrimaryKey bool   `json:"isPrimaryKey"`
	Comment      string `json:"comment"`
}

type UniversalAIForeignKey struct {
	Name       string   `json:"name"`
	Columns    []string `json:"columns"`
	RefSchema  string   `json:"refSchema"`
	RefTable   string   `json:"refTable"`
	RefColumns []string `json:"refColumns"`
}

type UniversalAITable struct {
	Schema      string                  `json:"schema"`
	Name        string                  `json:"name"`
	Type        string                  `json:"type"`
	Comment     string                  `json:"comment"`
	Columns     []UniversalAIColumn     `json:"columns"`
	ForeignKeys []UniversalAIForeignKey `json:"foreignKeys"`
}

type UniversalAISchemaResponse struct {
	Engine    string             `json:"engine"`
	Database  string             `json:"database"`
	Truncated bool               `json:"truncated"`
	Tables    []UniversalAITable `json:"tables"`
}

type UniversalAISampleRequest struct {
	Schema      string   `json:"schema"`
	Table       string   `json:"table"`
	Columns     []string `json:"columns"`
	SampleLimit int      `json:"sampleLimit"`
}

type UniversalAIColumnSampleStats struct {
	TotalRows      int64 `json:"totalRows"`
	NullCount      int64 `json:"nullCount"`
	DistinctCount  int64 `json:"distinctCount"`
	HasEmptyString bool  `json:"hasEmptyString"`
}

type UniversalAISampleResponse struct {
	Schema         string                                  `json:"schema"`
	Table          string                                  `json:"table"`
	SampleLimit    int                                     `json:"sampleLimit"`
	TotalRows      int64                                   `json:"totalRows"`
	SkippedColumns []string                                `json:"skippedColumns"`
	Columns        map[string]UniversalAIColumnSampleStats `json:"columns"`
}

// aiUniversalSensitiveRegex blocks PII, credentials, tokens, hashes, financial & geolocation columns from AI qualitative sampling.
var aiUniversalSensitiveRegex = regexp.MustCompile(`(?i)password|passwd|pwd|credential|secret|token|api_key|apikey|private_key|access_key|salt|hash|email|mail|phone|mobile|tel|address|addr|ssn|sin|tax_id|id_card|idcard|identity|passport|credit_card|card_no|card_num|bank_account|iban|cvv|pin|biometric|salary|wage|latitude|longitude|gps`)

func IsSensitiveAIColumn(name string) bool {
	return aiUniversalSensitiveRegex.MatchString(name)
}

func handleAISchemaUniversal(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req UniversalAISchemaRequest
	if in.Remaining() > 0 {
		text, err := ReadTextOrRawPayload(in, 8192)
		if err != nil {
			return err
		}
		trimmed := strings.TrimSpace(text)
		if trimmed != "" && trimmed != "{}" {
			if err := ReadJSONPayload(NewWireReader([]byte(trimmed)), 8192, &req); err != nil {
				return err
			}
		}
	}
	maxTables := req.MaxTables
	if maxTables <= 0 {
		maxTables = 200
	}
	if maxTables > 500 {
		maxTables = 500
	}

	qctx, cancel := session.QueryContext(ctx, 20)
	defer cancel()

	var (
		resp UniversalAISchemaResponse
		err  error
	)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		resp, err = readMySQLUniversalAISchema(qctx, session, req.Schema, maxTables)
	case EnginePostgres, EngineKingbase:
		resp, err = readPostgresUniversalAISchema(qctx, session, req.Schema, maxTables)
	case EngineSQLServer:
		resp, err = readSQLServerUniversalAISchema(qctx, session, req.Schema, maxTables)
	case EngineOracle, EngineDM:
		resp, err = readOracleUniversalAISchema(qctx, session, req.Schema, maxTables)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return err
	}
	if resp.Tables == nil {
		resp.Tables = []UniversalAITable{}
	}
	return WriteJSONText(body, resp)
}

type schemaTableKey struct {
	schema string
	table  string
}

func readMySQLUniversalAISchema(ctx context.Context, session *Session, schemaOverride string, maxTables int) (UniversalAISchemaResponse, error) {
	dbName := strings.TrimSpace(schemaOverride)
	if dbName == "" {
		dbName = session.Database()
	}
	resp := UniversalAISchemaResponse{
		Engine:   string(session.Engine),
		Database: dbName,
		Tables:   []UniversalAITable{},
	}
	if dbName == "" {
		return resp, nil
	}

	tRows, err := session.DB().QueryContext(ctx, `
		SELECT TABLE_NAME, TABLE_TYPE, COALESCE(TABLE_COMMENT, '')
		FROM information_schema.TABLES
		WHERE TABLE_SCHEMA = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND TABLE_TYPE IN ('BASE TABLE', 'VIEW')
		ORDER BY TABLE_NAME`, dbName, dbName)
	if err != nil {
		return resp, session.WrapError(err)
	}
	defer tRows.Close()

	idxByKey := make(map[schemaTableKey]int)
	for tRows.Next() {
		var name, typ, comment string
		if err := tRows.Scan(&name, &typ, &comment); err != nil {
			return resp, session.WrapError(err)
		}
		if len(resp.Tables) >= maxTables {
			resp.Truncated = true
			break
		}
		k := schemaTableKey{schema: dbName, table: name}
		idxByKey[k] = len(resp.Tables)
		resp.Tables = append(resp.Tables, UniversalAITable{
			Schema:      dbName,
			Name:        name,
			Type:        typ,
			Comment:     SingleLineComment(comment),
			Columns:     []UniversalAIColumn{},
			ForeignKeys: []UniversalAIForeignKey{},
		})
	}
	if len(resp.Tables) == 0 {
		return resp, nil
	}

	cRows, err := session.DB().QueryContext(ctx, `
		SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COALESCE(COLUMN_KEY, ''), COALESCE(COLUMN_COMMENT, '')
		FROM information_schema.COLUMNS
		WHERE TABLE_SCHEMA = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		ORDER BY TABLE_NAME, ORDINAL_POSITION`, dbName, dbName)
	if err == nil {
		defer cRows.Close()
		for cRows.Next() {
			var tbl, col, dtype, isNull, colKey, comment string
			if cRows.Scan(&tbl, &col, &dtype, &isNull, &colKey, &comment) != nil {
				continue
			}
			if idx, ok := idxByKey[schemaTableKey{schema: dbName, table: tbl}]; ok {
				resp.Tables[idx].Columns = append(resp.Tables[idx].Columns, UniversalAIColumn{
					Name:         col,
					DataType:     dtype,
					Nullable:     strings.EqualFold(isNull, "YES"),
					IsPrimaryKey: strings.EqualFold(colKey, "PRI"),
					Comment:      SingleLineComment(comment),
				})
			}
		}
	}

	fkRows, err := session.DB().QueryContext(ctx, `
		SELECT TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME,
		       COALESCE(REFERENCED_TABLE_SCHEMA, ''), REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
		FROM information_schema.KEY_COLUMN_USAGE
		WHERE TABLE_SCHEMA = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND REFERENCED_TABLE_NAME IS NOT NULL
		ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION`, dbName, dbName)
	if err == nil {
		defer fkRows.Close()
		appendUniversalFKRows(&resp, idxByKey, dbName, fkRows)
	}
	return resp, nil
}

func readPostgresUniversalAISchema(ctx context.Context, session *Session, schemaFilter string, maxTables int) (UniversalAISchemaResponse, error) {
	dbName := session.Database()
	if dbName == "" {
		dbName = session.ResolvedCatalog()
	}
	resp := UniversalAISchemaResponse{
		Engine:   string(session.Engine),
		Database: dbName,
		Tables:   []UniversalAITable{},
	}

	tRows, err := session.DB().QueryContext(ctx, `
		SELECT n.nspname, c.relname,
		       CASE c.relkind
		           WHEN 'r' THEN 'TABLE'
		           WHEN 'p' THEN 'PARTITIONED TABLE'
		           WHEN 'v' THEN 'VIEW'
		           WHEN 'm' THEN 'MATERIALIZED VIEW'
		           ELSE 'TABLE'
		       END,
		       COALESCE(pg_catalog.obj_description(c.oid, 'pg_class'), '')
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		WHERE c.relkind IN ('r', 'p', 'v', 'm')
		  AND n.nspname NOT LIKE 'pg_%'
		  AND n.nspname <> 'information_schema'
		  AND n.nspname NOT LIKE 'sys_%'
		  AND n.nspname NOT IN ('sys', 'sysaudit', 'sysmac', 'anon', 'wm_catalog')
		  AND ($1 = '' OR n.nspname = $1)
		ORDER BY n.nspname, c.relname`, strings.TrimSpace(schemaFilter))
	if err != nil {
		return resp, session.WrapError(err)
	}
	defer tRows.Close()

	idxByKey := make(map[schemaTableKey]int)
	for tRows.Next() {
		var sch, name, typ, comment string
		if err := tRows.Scan(&sch, &name, &typ, &comment); err != nil {
			return resp, session.WrapError(err)
		}
		if len(resp.Tables) >= maxTables {
			resp.Truncated = true
			break
		}
		k := schemaTableKey{schema: sch, table: name}
		idxByKey[k] = len(resp.Tables)
		resp.Tables = append(resp.Tables, UniversalAITable{
			Schema:      sch,
			Name:        name,
			Type:        typ,
			Comment:     SingleLineComment(comment),
			Columns:     []UniversalAIColumn{},
			ForeignKeys: []UniversalAIForeignKey{},
		})
	}
	if len(resp.Tables) == 0 {
		return resp, nil
	}

	cRows, err := session.DB().QueryContext(ctx, `
		SELECT n.nspname, c.relname, a.attname,
		       pg_catalog.format_type(a.atttypid, a.atttypmod),
		       NOT a.attnotnull,
		       EXISTS (
		           SELECT 1 FROM pg_catalog.pg_index i
		           WHERE i.indrelid = c.oid AND i.indisprimary AND a.attnum = ANY(i.indkey)
		       ),
		       COALESCE(pg_catalog.col_description(c.oid, a.attnum), '')
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
		WHERE c.relkind IN ('r', 'p', 'v', 'm')
		  AND n.nspname NOT LIKE 'pg_%'
		  AND n.nspname <> 'information_schema'
		  AND ($1 = '' OR n.nspname = $1)
		ORDER BY n.nspname, c.relname, a.attnum`, strings.TrimSpace(schemaFilter))
	if err == nil {
		defer cRows.Close()
		for cRows.Next() {
			var sch, tbl, col, dtype, comment string
			var nullable, isPK bool
			if cRows.Scan(&sch, &tbl, &col, &dtype, &nullable, &isPK, &comment) != nil {
				continue
			}
			if idx, ok := idxByKey[schemaTableKey{schema: sch, table: tbl}]; ok {
				resp.Tables[idx].Columns = append(resp.Tables[idx].Columns, UniversalAIColumn{
					Name:         col,
					DataType:     dtype,
					Nullable:     nullable,
					IsPrimaryKey: isPK,
					Comment:      SingleLineComment(comment),
				})
			}
		}
	}

	fkRows, err := session.DB().QueryContext(ctx, `
		SELECT ln.nspname, lc.relname, con.conname, la.attname, rn.nspname, rc.relname, ra.attname
		FROM pg_catalog.pg_constraint con
		JOIN pg_catalog.pg_class lc ON lc.oid = con.conrelid
		JOIN pg_catalog.pg_namespace ln ON ln.oid = lc.relnamespace
		JOIN pg_catalog.pg_class rc ON rc.oid = con.confrelid
		JOIN pg_catalog.pg_namespace rn ON rn.oid = rc.relnamespace
		CROSS JOIN LATERAL pg_catalog.unnest(con.conkey, con.confkey) WITH ORDINALITY AS u(lnum, rnum, ord)
		JOIN pg_catalog.pg_attribute la ON la.attrelid = con.conrelid AND la.attnum = u.lnum
		JOIN pg_catalog.pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = u.rnum
		WHERE con.contype = 'f' AND ($1 = '' OR ln.nspname = $1)
		ORDER BY ln.nspname, lc.relname, con.conname, u.ord`, strings.TrimSpace(schemaFilter))
	if err == nil {
		defer fkRows.Close()
		appendScopedUniversalFKRows(&resp, idxByKey, fkRows)
	}
	return resp, nil
}

func readSQLServerUniversalAISchema(ctx context.Context, session *Session, schemaFilter string, maxTables int) (UniversalAISchemaResponse, error) {
	resp := UniversalAISchemaResponse{
		Engine:   string(session.Engine),
		Database: session.Database(),
		Tables:   []UniversalAITable{},
	}
	filter := strings.TrimSpace(schemaFilter)

	tRows, err := session.DB().QueryContext(ctx, `
		SELECT s.name, o.name,
		       CASE WHEN o.type = 'V' THEN 'VIEW' ELSE 'BASE TABLE' END,
		       COALESCE(CAST(ep.value AS NVARCHAR(512)), '')
		FROM sys.objects o
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		LEFT JOIN sys.extended_properties ep
		       ON ep.major_id = o.object_id AND ep.minor_id = 0 AND ep.class = 1 AND ep.name = 'MS_Description'
		WHERE o.type IN ('U', 'V') AND o.is_ms_shipped = 0
		  AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA')
		  AND (@p1 = '' OR s.name = @p1)
		ORDER BY s.name, o.name`, filter)
	if err != nil {
		return resp, session.WrapError(err)
	}
	defer tRows.Close()

	idxByKey := make(map[schemaTableKey]int)
	for tRows.Next() {
		var sch, name, typ, comment string
		if err := tRows.Scan(&sch, &name, &typ, &comment); err != nil {
			return resp, session.WrapError(err)
		}
		if len(resp.Tables) >= maxTables {
			resp.Truncated = true
			break
		}
		k := schemaTableKey{schema: sch, table: name}
		idxByKey[k] = len(resp.Tables)
		resp.Tables = append(resp.Tables, UniversalAITable{
			Schema:      sch,
			Name:        name,
			Type:        typ,
			Comment:     SingleLineComment(comment),
			Columns:     []UniversalAIColumn{},
			ForeignKeys: []UniversalAIForeignKey{},
		})
	}
	if len(resp.Tables) == 0 {
		return resp, nil
	}

	cRows, err := session.DB().QueryContext(ctx, `
		SELECT s.name, o.name, c.name,
		       t.name + CASE
		           WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('nvarchar', 'nchar') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length / 2 AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('decimal', 'numeric') THEN '(' + CAST(c.precision AS VARCHAR(12)) + ',' + CAST(c.scale AS VARCHAR(12)) + ')'
		           ELSE ''
		       END,
		       c.is_nullable,
		       CASE WHEN pk.column_id IS NOT NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END,
		       COALESCE(CAST(ep.value AS NVARCHAR(512)), '')
		FROM sys.columns c
		JOIN sys.objects o ON o.object_id = c.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.types t ON t.user_type_id = c.user_type_id
		LEFT JOIN (
		    SELECT ic.object_id, ic.column_id
		    FROM sys.indexes i
		    JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
		    WHERE i.is_primary_key = 1 AND i.is_disabled = 0
		) pk ON pk.object_id = c.object_id AND pk.column_id = c.column_id
		LEFT JOIN sys.extended_properties ep
		       ON ep.major_id = c.object_id AND ep.minor_id = c.column_id AND ep.class = 1 AND ep.name = 'MS_Description'
		WHERE o.type IN ('U', 'V') AND o.is_ms_shipped = 0
		  AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA')
		  AND (@p1 = '' OR s.name = @p1)
		ORDER BY s.name, o.name, c.column_id`, filter)
	if err == nil {
		defer cRows.Close()
		for cRows.Next() {
			var sch, tbl, col, dtype, comment string
			var nullable, isPK bool
			if cRows.Scan(&sch, &tbl, &col, &dtype, &nullable, &isPK, &comment) != nil {
				continue
			}
			if idx, ok := idxByKey[schemaTableKey{schema: sch, table: tbl}]; ok {
				resp.Tables[idx].Columns = append(resp.Tables[idx].Columns, UniversalAIColumn{
					Name:         col,
					DataType:     dtype,
					Nullable:     nullable,
					IsPrimaryKey: isPK,
					Comment:      SingleLineComment(comment),
				})
			}
		}
	}

	fkRows, err := session.DB().QueryContext(ctx, `
		SELECT s.name, o.name, fk.name, pc.name, rs.name, ro.name, rc.name
		FROM sys.foreign_keys fk
		JOIN sys.objects o ON o.object_id = fk.parent_object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
		JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
		JOIN sys.objects ro ON ro.object_id = fk.referenced_object_id
		JOIN sys.schemas rs ON rs.schema_id = ro.schema_id
		JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
		WHERE (@p1 = '' OR s.name = @p1)
		ORDER BY s.name, o.name, fk.name, fkc.constraint_column_id`, filter)
	if err == nil {
		defer fkRows.Close()
		appendScopedUniversalFKRows(&resp, idxByKey, fkRows)
	}
	return resp, nil
}

func readOracleUniversalAISchema(ctx context.Context, session *Session, schemaOverride string, maxTables int) (UniversalAISchemaResponse, error) {
	sch := strings.TrimSpace(schemaOverride)
	if sch == "" {
		sch = session.Database()
		if sch == "" {
			sch = session.ResolvedCatalog()
		}
	}
	resp := UniversalAISchemaResponse{
		Engine:   string(session.Engine),
		Database: sch,
		Tables:   []UniversalAITable{},
	}
	if sch == "" {
		return resp, nil
	}
	eng := session.Engine

	tQuery := eng.RebindPlaceholders(`
		SELECT o.OBJECT_NAME, o.OBJECT_TYPE, COALESCE(tc.COMMENTS, '')
		FROM ALL_OBJECTS o
		LEFT JOIN ALL_TAB_COMMENTS tc ON tc.OWNER = o.OWNER AND tc.TABLE_NAME = o.OBJECT_NAME
		WHERE o.OWNER = ?
		  AND o.OBJECT_TYPE IN ('TABLE', 'VIEW', 'MATERIALIZED VIEW')
		  AND o.OBJECT_NAME NOT LIKE 'BIN$%'
		ORDER BY o.OBJECT_NAME`)
	tRows, err := session.DB().QueryContext(ctx, tQuery, sch)
	if err != nil {
		return resp, session.WrapError(err)
	}
	defer tRows.Close()

	idxByKey := make(map[schemaTableKey]int)
	for tRows.Next() {
		var name, typ, comment string
		if err := tRows.Scan(&name, &typ, &comment); err != nil {
			return resp, session.WrapError(err)
		}
		if len(resp.Tables) >= maxTables {
			resp.Truncated = true
			break
		}
		k := schemaTableKey{schema: sch, table: name}
		idxByKey[k] = len(resp.Tables)
		resp.Tables = append(resp.Tables, UniversalAITable{
			Schema:      sch,
			Name:        name,
			Type:        typ,
			Comment:     SingleLineComment(comment),
			Columns:     []UniversalAIColumn{},
			ForeignKeys: []UniversalAIForeignKey{},
		})
	}
	if len(resp.Tables) == 0 {
		return resp, nil
	}

	pkSet := make(map[string]bool)
	pkQuery := eng.RebindPlaceholders(`
		SELECT ac.TABLE_NAME, cc.COLUMN_NAME
		FROM ALL_CONSTRAINTS ac
		JOIN ALL_CONS_COLUMNS cc ON cc.OWNER = ac.OWNER AND cc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
		WHERE ac.OWNER = ? AND ac.CONSTRAINT_TYPE = 'P'`)
	if pkRows, err := session.DB().QueryContext(ctx, pkQuery, sch); err == nil {
		defer pkRows.Close()
		for pkRows.Next() {
			var tbl, col string
			if pkRows.Scan(&tbl, &col) == nil {
				pkSet[tbl+"\x00"+col] = true
			}
		}
	}

	cQuery := eng.RebindPlaceholders(`
		SELECT c.TABLE_NAME, c.COLUMN_NAME, c.DATA_TYPE, c.NULLABLE, COALESCE(cm.COMMENTS, '')
		FROM ALL_TAB_COLUMNS c
		LEFT JOIN ALL_COL_COMMENTS cm ON cm.OWNER = c.OWNER AND cm.TABLE_NAME = c.TABLE_NAME AND cm.COLUMN_NAME = c.COLUMN_NAME
		WHERE c.OWNER = ?
		ORDER BY c.TABLE_NAME, c.COLUMN_ID`)
	if cRows, err := session.DB().QueryContext(ctx, cQuery, sch); err == nil {
		defer cRows.Close()
		for cRows.Next() {
			var tbl, col, dtype, nullable, comment string
			if cRows.Scan(&tbl, &col, &dtype, &nullable, &comment) != nil {
				continue
			}
			if idx, ok := idxByKey[schemaTableKey{schema: sch, table: tbl}]; ok {
				resp.Tables[idx].Columns = append(resp.Tables[idx].Columns, UniversalAIColumn{
					Name:         col,
					DataType:     dtype,
					Nullable:     strings.EqualFold(nullable, "Y"),
					IsPrimaryKey: pkSet[tbl+"\x00"+col],
					Comment:      SingleLineComment(comment),
				})
			}
		}
	}

	fkQuery := eng.RebindPlaceholders(`
		SELECT ac.TABLE_NAME, ac.CONSTRAINT_NAME, acc.COLUMN_NAME,
		       r_ac.OWNER, r_ac.TABLE_NAME, r_acc.COLUMN_NAME
		FROM ALL_CONSTRAINTS ac
		JOIN ALL_CONS_COLUMNS acc ON acc.OWNER = ac.OWNER AND acc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
		JOIN ALL_CONSTRAINTS r_ac ON r_ac.OWNER = ac.R_OWNER AND r_ac.CONSTRAINT_NAME = ac.R_CONSTRAINT_NAME
		JOIN ALL_CONS_COLUMNS r_acc ON r_acc.OWNER = r_ac.OWNER AND r_acc.CONSTRAINT_NAME = r_ac.CONSTRAINT_NAME AND r_acc.POSITION = acc.POSITION
		WHERE ac.OWNER = ? AND ac.CONSTRAINT_TYPE = 'R'
		ORDER BY ac.TABLE_NAME, ac.CONSTRAINT_NAME, acc.POSITION`)
	if fkRows, err := session.DB().QueryContext(ctx, fkQuery, sch); err == nil {
		defer fkRows.Close()
		appendUniversalFKRows(&resp, idxByKey, sch, fkRows)
	}
	return resp, nil
}

func appendUniversalFKRows(resp *UniversalAISchemaResponse, idxByKey map[schemaTableKey]int, fixedSchema string, rows *sql.Rows) {
	type fkKey struct {
		tableIdx int
		name     string
	}
	fkIdx := make(map[fkKey]int)
	for rows.Next() {
		var tbl, cname, col, rsch, rtbl, rcol string
		if rows.Scan(&tbl, &cname, &col, &rsch, &rtbl, &rcol) != nil {
			continue
		}
		tIdx, ok := idxByKey[schemaTableKey{schema: fixedSchema, table: tbl}]
		if !ok {
			continue
		}
		k := fkKey{tableIdx: tIdx, name: cname}
		pos, exists := fkIdx[k]
		if !exists {
			pos = len(resp.Tables[tIdx].ForeignKeys)
			fkIdx[k] = pos
			resp.Tables[tIdx].ForeignKeys = append(resp.Tables[tIdx].ForeignKeys, UniversalAIForeignKey{
				Name:       cname,
				Columns:    []string{},
				RefSchema:  rsch,
				RefTable:   rtbl,
				RefColumns: []string{},
			})
		}
		resp.Tables[tIdx].ForeignKeys[pos].Columns = append(resp.Tables[tIdx].ForeignKeys[pos].Columns, col)
		resp.Tables[tIdx].ForeignKeys[pos].RefColumns = append(resp.Tables[tIdx].ForeignKeys[pos].RefColumns, rcol)
	}
}

func appendScopedUniversalFKRows(resp *UniversalAISchemaResponse, idxByKey map[schemaTableKey]int, rows *sql.Rows) {
	type fkKey struct {
		tableIdx int
		name     string
	}
	fkIdx := make(map[fkKey]int)
	for rows.Next() {
		var sch, tbl, cname, col, rsch, rtbl, rcol string
		if rows.Scan(&sch, &tbl, &cname, &col, &rsch, &rtbl, &rcol) != nil {
			continue
		}
		tIdx, ok := idxByKey[schemaTableKey{schema: sch, table: tbl}]
		if !ok {
			continue
		}
		k := fkKey{tableIdx: tIdx, name: cname}
		pos, exists := fkIdx[k]
		if !exists {
			pos = len(resp.Tables[tIdx].ForeignKeys)
			fkIdx[k] = pos
			resp.Tables[tIdx].ForeignKeys = append(resp.Tables[tIdx].ForeignKeys, UniversalAIForeignKey{
				Name:       cname,
				Columns:    []string{},
				RefSchema:  rsch,
				RefTable:   rtbl,
				RefColumns: []string{},
			})
		}
		resp.Tables[tIdx].ForeignKeys[pos].Columns = append(resp.Tables[tIdx].ForeignKeys[pos].Columns, col)
		resp.Tables[tIdx].ForeignKeys[pos].RefColumns = append(resp.Tables[tIdx].ForeignKeys[pos].RefColumns, rcol)
	}
}

func handleAISampleUniversal(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req UniversalAISampleRequest
	if err := ReadJSONPayload(in, 32*1024, &req); err != nil {
		return err
	}
	if !validDDLIdentifier(req.Table) || len(req.Columns) == 0 || len(req.Columns) > aiColumnCap {
		return Reject(ErrInvalid)
	}
	limit := req.SampleLimit
	if limit <= 0 {
		limit = 200
	}
	if limit > 5000 {
		limit = 5000
	}

	obj := ResolveTableObject(session, req.Schema, req.Table)
	qualified := session.Engine.QualifiedName(obj)

	// Verify actual columns on the target table and filter sensitive names before constructing SQL
	qctx, cancel := session.QueryContext(ctx, 10)
	defer cancel()

	actualCols, err := readVerifiedTableColumnSet(qctx, session, obj)
	if err != nil {
		return err
	}

	var eligible []string
	var skipped []string
	seen := make(map[string]bool)
	for _, rawCol := range req.Columns {
		col := strings.TrimSpace(rawCol)
		if col == "" || seen[strings.ToLower(col)] {
			continue
		}
		seen[strings.ToLower(col)] = true
		realName, exists := actualCols[strings.ToLower(col)]
		if !exists {
			continue
		}
		if IsSensitiveAIColumn(realName) {
			skipped = append(skipped, realName)
			continue
		}
		eligible = append(eligible, realName)
	}

	resp := UniversalAISampleResponse{
		Schema:         obj.Schema,
		Table:          obj.Name,
		SampleLimit:    limit,
		SkippedColumns: skipped,
		Columns:        make(map[string]UniversalAIColumnSampleStats, len(eligible)),
	}
	if resp.Schema == "" {
		resp.Schema = obj.Catalog
	}
	if resp.SkippedColumns == nil {
		resp.SkippedColumns = []string{}
	}
	if len(eligible) == 0 {
		return WriteJSONText(body, resp)
	}

	quotedCols := make([]string, len(eligible))
	for i, name := range eligible {
		quotedCols[i] = session.Engine.QuoteIdent(name)
	}
	var sampleSQL string
	switch session.Engine {
	case EngineSQLServer:
		sampleSQL = "SELECT TOP (" + strconv.Itoa(limit) + ") " + strings.Join(quotedCols, ", ") + " FROM " + qualified
	case EngineOracle:
		sampleSQL = "SELECT " + strings.Join(quotedCols, ", ") + " FROM " + qualified + " FETCH FIRST " + strconv.Itoa(limit) + " ROWS ONLY"
	case EngineDM:
		sampleSQL = "SELECT " + strings.Join(quotedCols, ", ") + " FROM " + qualified + " WHERE ROWNUM <= " + strconv.Itoa(limit)
	default:
		sampleSQL = "SELECT " + strings.Join(quotedCols, ", ") + " FROM " + qualified + " LIMIT " + strconv.Itoa(limit)
	}

	// Execute strictly inside a read-only transaction (with immediate rollback)
	tx, err := session.DB().BeginTx(qctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		// Fallback for drivers that don't implement ReadOnly TxOptions (e.g. DM8)
		tx, err = session.DB().BeginTx(qctx, nil)
	}
	if err != nil {
		return session.WrapError(err)
	}
	defer func() { _ = tx.Rollback() }()

	rows, err := tx.QueryContext(qctx, sampleSQL)
	if err != nil {
		return session.WrapError(err)
	}
	defer rows.Close()

	raw := make([]any, len(eligible))
	ptrs := make([]any, len(eligible))
	for i := range raw {
		ptrs[i] = &raw[i]
	}

	totalRows, statsMap, err := AggregateQualitativeSample(eligible, func() ([]any, bool, error) {
		if !rows.Next() {
			return nil, false, rows.Err()
		}
		for i := range raw {
			raw[i] = nil
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, false, err
		}
		return raw, true, nil
	})
	if err != nil {
		return session.WrapError(err)
	}
	resp.TotalRows = totalRows
	resp.Columns = statsMap
	return WriteJSONText(body, resp)
}

// AggregateQualitativeSample computes strictly qualitative metrics {totalRows, nullCount, distinctCount, hasEmptyString}
// using SHA-256 digests for cardinality tracking so zero raw cell values are ever retained or serialized.
func AggregateQualitativeSample(
	colNames []string,
	nextRow func() ([]any, bool, error),
) (int64, map[string]UniversalAIColumnSampleStats, error) {
	n := len(colNames)
	nullCounts := make([]int64, n)
	hasEmpty := make([]bool, n)
	distinctDigests := make([]map[[32]byte]struct{}, n)
	for i := range distinctDigests {
		distinctDigests[i] = make(map[[32]byte]struct{})
	}

	var totalRows int64
	for {
		vals, ok, err := nextRow()
		if err != nil {
			return 0, nil, err
		}
		if !ok {
			break
		}
		totalRows++
		for i := 0; i < n && i < len(vals); i++ {
			v := vals[i]
			if v == nil {
				nullCounts[i]++
				continue
			}
			var digest [32]byte
			switch x := v.(type) {
			case []byte:
				if x == nil {
					nullCounts[i]++
					continue
				}
				if len(x) == 0 {
					hasEmpty[i] = true
				}
				digest = sha256.Sum256(x)
			case string:
				if x == "" {
					hasEmpty[i] = true
				}
				digest = sha256.Sum256([]byte(x))
			default:
				s := formatScalarString(x)
				if s == "" {
					hasEmpty[i] = true
				}
				digest = sha256.Sum256([]byte(s))
			}
			distinctDigests[i][digest] = struct{}{}
		}
	}

	out := make(map[string]UniversalAIColumnSampleStats, n)
	for i, name := range colNames {
		out[name] = UniversalAIColumnSampleStats{
			TotalRows:      totalRows,
			NullCount:      nullCounts[i],
			DistinctCount:  int64(len(distinctDigests[i])),
			HasEmptyString: hasEmpty[i],
		}
	}
	return totalRows, out, nil
}

func readVerifiedTableColumnSet(ctx context.Context, session *Session, obj ObjectRef) (map[string]string, error) {
	var (
		rows *sql.Rows
		err  error
	)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		db := obj.Catalog
		if db == "" {
			db = session.Database()
		}
		rows, err = session.DB().QueryContext(ctx, `
			SELECT COLUMN_NAME FROM information_schema.COLUMNS
			WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?`, db, obj.Name)
	case EnginePostgres, EngineKingbase:
		rows, err = session.DB().QueryContext(ctx, `
			SELECT a.attname
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
			WHERE n.nspname = $1 AND c.relname = $2`, obj.Schema, obj.Name)
	case EngineSQLServer:
		rows, err = session.DB().QueryContext(ctx, `
			SELECT c.name
			FROM sys.columns c
			JOIN sys.objects o ON o.object_id = c.object_id
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			WHERE s.name = @p1 AND o.name = @p2`, obj.Schema, obj.Name)
	case EngineOracle, EngineDM:
		q := session.Engine.RebindPlaceholders(`SELECT COLUMN_NAME FROM ALL_TAB_COLUMNS WHERE OWNER = ? AND TABLE_NAME = ?`)
		rows, err = session.DB().QueryContext(ctx, q, obj.Schema, obj.Name)
	default:
		return nil, Reject(ErrInvalid)
	}
	if err != nil {
		return nil, session.WrapError(err)
	}
	defer rows.Close()

	cols := make(map[string]string)
	for rows.Next() {
		var cname string
		if err := rows.Scan(&cname); err != nil {
			return nil, session.WrapError(err)
		}
		cols[strings.ToLower(cname)] = cname
	}
	if err := rows.Err(); err != nil {
		return nil, session.WrapError(err)
	}
	if len(cols) == 0 {
		return nil, Reject(ErrQuery)
	}
	return cols, nil
}
