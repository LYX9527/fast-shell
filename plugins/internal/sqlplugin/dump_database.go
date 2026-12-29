package sqlplugin

import (
	"bufio"
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type DumpDatabaseRequest struct {
	Database    string   `json:"database"`
	Schema      string   `json:"schema"`
	Tables      []string `json:"tables,omitempty"`
	IncludeDrop bool     `json:"includeDrop"`
	IncludeData bool     `json:"includeData"`
	OutputPath  string   `json:"outputPath"`
}

type DumpDatabaseResponse struct {
	TablesDumped   int    `json:"tablesDumped"`
	ViewsDumped    int    `json:"viewsDumped,omitempty"`
	RoutinesDumped int    `json:"routinesDumped,omitempty"`
	RowsDumped     int64  `json:"rowsDumped"`
	BytesWritten   int64  `json:"bytesWritten"`
	OutputPath     string `json:"outputPath"`
}

func handleDumpDatabase(ctx context.Context, session *Session, catalog *Catalog, in *WireReader, body *WireWriter) error {
	var req DumpDatabaseRequest
	if err := ReadJSONPayload(in, 256*1024, &req); err != nil {
		return err
	}
	outPath, err := validateLocalFilePath(req.OutputPath)
	if err != nil {
		return err
	}

	// Allow long multi-table dumps up to 60 minutes while remaining immediately cancellable via OpCancelRequest = 22.
	dctx, cancel := context.WithTimeout(ctx, 60*time.Minute)
	defer cancel()

	tables, err := resolveDumpTargetTables(dctx, session, req.Database, req.Schema, req.Tables)
	if err != nil {
		return err
	}

	if err := os.MkdirAll(filepath.Dir(outPath), 0o755); err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	f, err := os.Create(outPath)
	if err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	cw := &byteCountingWriter{w: f}
	bw := bufio.NewWriterSize(cw, 256*1024)

	cleanupPartial := func(dumpErr error) error {
		_ = f.Close()
		if dctx.Err() != nil {
			_ = os.Remove(outPath)
			return session.WrapError(dctx.Err())
		}
		return dumpErr
	}

	dbLabel := strings.TrimSpace(req.Database)
	if dbLabel == "" {
		dbLabel = strings.TrimSpace(req.Schema)
	}
	if dbLabel == "" {
		dbLabel = session.Database()
	}

	// 1. Dump Header & Dialect Prologue
	header := fmt.Sprintf("-- FastShell Native SQL Dump\n-- Dialect: %s\n-- Target: %s\n-- Generated: %s\n\n",
		session.Engine, dbLabel, time.Now().UTC().Format(time.RFC3339))
	if _, err := bw.WriteString(header); err != nil {
		return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
	}
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		if _, err := bw.WriteString("SET NAMES utf8mb4;\nSET FOREIGN_KEY_CHECKS = 0;\n\n"); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}
	case EnginePostgres, EngineKingbase:
		if _, err := bw.WriteString("SET client_encoding = 'UTF8';\nSET standard_conforming_strings = on;\n\n"); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}
	}

	var tablesDumped int
	var viewsDumped int
	var routinesDumped int
	var totalRowsDumped int64
	isFullScopeDump := len(req.Tables) == 0

	runner, _, unlock := session.AcquireExecQuerier()
	if runner == nil {
		return cleanupPartial(Reject(ErrLaneClosed))
	}
	defer unlock()

	// 1b. Pre-table Sequences (ensures DEFAULT nextval('...') on PostgreSQL/MariaDB/Oracle/MSSQL resolves on restore)
	if isFullScopeDump {
		if err := dumpSequencesBeforeTables(dctx, session, bw, req.Database, req.Schema, req.IncludeDrop); err != nil {
			return cleanupPartial(err)
		}
	}

	for _, obj := range tables {
		if dctx.Err() != nil {
			return cleanupPartial(session.WrapError(dctx.Err()))
		}
		qualified := session.Engine.QualifiedName(obj)

		if _, err := fmt.Fprintf(bw, "-- ----------------------------\n-- Table structure for %s\n-- ----------------------------\n", obj.Name); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}

		if req.IncludeDrop {
			dropStmt := buildDialectDropTableSQL(session.Engine, qualified)
			if _, err := bw.WriteString(dropStmt + "\n"); err != nil {
				return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
			}
		}

		ddlCtx, ddlCancel := context.WithTimeout(dctx, 20*time.Second)
		ddl, _, ddlErr := catalog.readDDL(ddlCtx, obj)
		if ddlErr != nil || strings.TrimSpace(ddl) == "" {
			if shape, sErr := catalog.FreshShape(ddlCtx, obj); sErr == nil && shape != nil {
				ddl = synthesizeShapeDDL(shape)
				ddlErr = nil
			}
		}
		ddlCancel()
		if ddlErr != nil {
			return cleanupPartial(ddlErr)
		}

		ddl = strings.TrimSpace(ddl)
		if !strings.HasSuffix(ddl, ";") {
			ddl += ";"
		}
		if _, err := bw.WriteString(ddl + "\n\n"); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}

		if req.IncludeData {
			tableRows, err := streamTableInsertsToDump(dctx, session, runner, bw, qualified)
			if err != nil {
				return cleanupPartial(err)
			}
			if tableRows > 0 {
				if _, err := bw.WriteString("\n"); err != nil {
					return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
				}
			}
			totalRowsDumped += tableRows
		}

		tablesDumped++
		if err := bw.Flush(); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}
	}

	// 3. PostgreSQL / Kingbase Sequence Current Value Restoration (`SELECT pg_catalog.setval(...)`)
	if isFullScopeDump && session.Engine.IsPostgresFamily() {
		if err := dumpPostgresSequenceSetvals(dctx, session, runner, bw, req.Schema); err != nil {
			return cleanupPartial(err)
		}
	}

	// 4. Views & Materialized Views (`VIEW` / `MATERIALIZED VIEW`)
	if isFullScopeDump {
		vCount, err := dumpViewsInScope(dctx, session, catalog, runner, bw, req.Database, req.Schema, req.IncludeDrop)
		if err != nil {
			return cleanupPartial(err)
		}
		viewsDumped = vCount
	}

	// 5. Functions, Stored Procedures, Triggers & MySQL Scheduled Events
	if isFullScopeDump {
		rCount, err := dumpProgrammableObjectsInScope(dctx, session, bw, req.Database, req.Schema, req.IncludeDrop)
		if err != nil {
			return cleanupPartial(err)
		}
		routinesDumped = rCount
	}

	if session.Engine.IsMySQLFamily() {
		if _, err := bw.WriteString("SET FOREIGN_KEY_CHECKS = 1;\n"); err != nil {
			return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
		}
	}

	if err := bw.Flush(); err != nil {
		return cleanupPartial(RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error())))
	}
	if err := f.Close(); err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}

	return WriteJSONText(body, DumpDatabaseResponse{
		TablesDumped:   tablesDumped,
		ViewsDumped:    viewsDumped,
		RoutinesDumped: routinesDumped,
		RowsDumped:     totalRowsDumped,
		BytesWritten:   cw.n,
		OutputPath:     outPath,
	})
}

func resolveDumpTargetTables(ctx context.Context, session *Session, database, schema string, explicitTables []string) ([]ObjectRef, error) {
	if len(explicitTables) > 0 {
		out := make([]ObjectRef, 0, len(explicitTables))
		seen := make(map[string]bool, len(explicitTables))
		for _, rawName := range explicitTables {
			name := strings.TrimSpace(rawName)
			if !validDDLIdentifier(name) {
				return nil, Reject(ErrInvalid)
			}
			if seen[name] {
				continue
			}
			seen[name] = true
			out = append(out, resolveScopedTableObject(session, database, schema, name))
		}
		return out, nil
	}

	return listBaseTablesInScope(ctx, session, database, schema)
}

func listBaseTablesInScope(ctx context.Context, session *Session, database, schema string) ([]ObjectRef, error) {
	qctx, cancel := session.QueryContext(ctx, 20)
	defer cancel()

	db := strings.TrimSpace(database)
	sch := strings.TrimSpace(schema)
	var out []ObjectRef

	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		cat := db
		if cat == "" {
			cat = sch
		}
		if cat == "" {
			cat = session.Database()
		}
		if cat == "" {
			return []ObjectRef{}, nil
		}
		rows, err := session.DB().QueryContext(qctx, `
			SELECT TABLE_NAME
			FROM information_schema.TABLES
			WHERE TABLE_SCHEMA = ?
			  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			  AND TABLE_TYPE = 'BASE TABLE'
			ORDER BY TABLE_NAME`, cat, cat)
		if err != nil {
			return nil, session.WrapError(err)
		}
		defer rows.Close()
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				return nil, session.WrapError(err)
			}
			out = append(out, ObjectRef{Catalog: cat, Name: name, Type: "BASE TABLE"})
		}
		return out, rows.Err()

	case EnginePostgres, EngineKingbase:
		if sch == "" {
			sch = "public"
		}
		cat := db
		if cat == "" {
			cat = session.Database()
		}
		rows, err := session.DB().QueryContext(qctx, `
			SELECT c.relname, CASE WHEN c.relkind = 'p' THEN 'PARTITIONED TABLE' ELSE 'TABLE' END
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE n.nspname = $1 AND c.relkind IN ('r', 'p') AND NOT c.relispartition
			ORDER BY c.relname`, sch)
		if err != nil {
			return nil, session.WrapError(err)
		}
		defer rows.Close()
		for rows.Next() {
			var name, rtype string
			if err := rows.Scan(&name, &rtype); err != nil {
				return nil, session.WrapError(err)
			}
			out = append(out, ObjectRef{Catalog: cat, Schema: sch, Name: name, Type: rtype})
		}
		return out, rows.Err()

	case EngineSQLServer:
		if sch == "" {
			sch = "dbo"
		}
		cat := db
		if cat == "" {
			cat = session.Database()
		}
		rows, err := session.DB().QueryContext(qctx, `
			SELECT o.name
			FROM sys.objects o
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			WHERE s.name = @p1 AND o.type = 'U' AND o.is_ms_shipped = 0
			ORDER BY o.name`, sch)
		if err != nil {
			return nil, session.WrapError(err)
		}
		defer rows.Close()
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				return nil, session.WrapError(err)
			}
			out = append(out, ObjectRef{Catalog: cat, Schema: sch, Name: name, Type: "BASE TABLE"})
		}
		return out, rows.Err()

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
		q := session.Engine.RebindPlaceholders(`
			SELECT OBJECT_NAME
			FROM ALL_OBJECTS
			WHERE OWNER = ? AND OBJECT_TYPE = 'TABLE' AND OBJECT_NAME NOT LIKE 'BIN$%'
			ORDER BY OBJECT_NAME`)
		rows, err := session.DB().QueryContext(qctx, q, sch)
		if err != nil {
			return nil, session.WrapError(err)
		}
		defer rows.Close()
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				return nil, session.WrapError(err)
			}
			out = append(out, ObjectRef{Schema: sch, Name: name, Type: "TABLE"})
		}
		return out, rows.Err()

	default:
		return nil, Reject(ErrInvalid)
	}
}

func buildDialectDropTableSQL(engine Engine, qualified string) string {
	switch engine {
	case EngineSQLServer:
		escaped := strings.ReplaceAll(qualified, "'", "''")
		return "IF OBJECT_ID(N'" + escaped + "', N'U') IS NOT NULL DROP TABLE " + qualified + ";"
	case EngineOracle:
		escaped := strings.ReplaceAll("DROP TABLE "+qualified+" CASCADE CONSTRAINTS", "'", "''")
		return "BEGIN EXECUTE IMMEDIATE '" + escaped + "'; EXCEPTION WHEN OTHERS THEN IF SQLCODE != -942 THEN RAISE; END IF; END;\n/"
	case EnginePostgres, EngineKingbase:
		return "DROP TABLE IF EXISTS " + qualified + " CASCADE;"
	default:
		return "DROP TABLE IF EXISTS " + qualified + ";"
	}
}

func streamTableInsertsToDump(
	ctx context.Context,
	session *Session,
	runner ExecQuerier,
	bw *bufio.Writer,
	qualified string,
) (int64, error) {
	rows, err := runner.QueryContext(ctx, "SELECT * FROM "+qualified)
	if err != nil {
		return 0, session.WrapError(err)
	}
	defer rows.Close()

	colNames, err := rows.Columns()
	if err != nil {
		return 0, session.WrapError(err)
	}
	if len(colNames) == 0 {
		return 0, nil
	}
	colTypes, err := rows.ColumnTypes()
	if err != nil {
		return 0, session.WrapError(err)
	}
	dbTypes := make([]string, len(colNames))
	for i := range colNames {
		if i < len(colTypes) && colTypes[i] != nil {
			dbTypes[i] = colTypes[i].DatabaseTypeName()
		}
	}

	rawVals := make([]any, len(colNames))
	ptrs := make([]any, len(colNames))
	for i := range rawVals {
		ptrs[i] = &rawVals[i]
	}

	nextRow := func() ([]any, bool, error) {
		if ctx.Err() != nil {
			return nil, false, ctx.Err()
		}
		if !rows.Next() {
			return nil, false, rows.Err()
		}
		for i := range rawVals {
			rawVals[i] = nil
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, false, err
		}
		rowCopy := make([]any, len(rawVals))
		for i, v := range rawVals {
			if b, ok := v.([]byte); ok && b != nil {
				cp := make([]byte, len(b))
				copy(cp, b)
				rowCopy[i] = cp
			} else if lob, ok := v.(*sql.RawBytes); ok && lob != nil {
				cp := make([]byte, len(*lob))
				copy(cp, *lob)
				rowCopy[i] = cp
			} else {
				rowCopy[i] = v
			}
		}
		return rowCopy, true, nil
	}

	dumped, err := exportStreamSQL(bw, session.Engine, qualified, colNames, dbTypes, nextRow)
	if err != nil {
		return dumped, session.WrapError(err)
	}
	return dumped, nil
}

func dumpSequencesBeforeTables(
	ctx context.Context,
	session *Session,
	bw *bufio.Writer,
	database, schema string,
	includeDrop bool,
) error {
	sctx, cancel := session.QueryContext(ctx, 20)
	defer cancel()

	mask := extendedKindMask{sequences: true}
	var seqs []ExtendedObjectItem
	switch session.Engine {
	case EnginePostgres, EngineKingbase:
		sch := strings.TrimSpace(schema)
		if sch == "" {
			sch = "public"
		}
		seqs, _ = listPostgresExtendedObjects(sctx, session, sch, mask)
	case EngineMariaDB:
		seqs, _ = listMySQLExtendedObjects(sctx, session, database, schema, mask)
	case EngineSQLServer:
		sch := strings.TrimSpace(schema)
		if sch == "" {
			sch = "dbo"
		}
		seqs, _ = listSQLServerExtendedObjects(sctx, session, sch, mask)
	case EngineOracle, EngineDM:
		seqs, _ = listOracleFamilyExtendedObjects(sctx, session, database, schema, mask)
	}
	if len(seqs) == 0 {
		return nil
	}

	for _, seq := range seqs {
		def := strings.TrimSpace(seq.Definition)
		if def == "" {
			continue
		}
		if _, err := fmt.Fprintf(bw, "-- ----------------------------\n-- Sequence structure for %s\n-- ----------------------------\n", seq.Name); err != nil {
			return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
		}
		qual := session.Engine.QuoteIdent(seq.Name)
		if seq.Schema != "" {
			qual = session.Engine.QuoteIdent(seq.Schema) + "." + qual
		}
		if includeDrop {
			switch session.Engine {
			case EnginePostgres, EngineKingbase:
				if _, err := bw.WriteString("DROP SEQUENCE IF EXISTS " + qual + " CASCADE;\n"); err != nil {
					return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
				}
			case EngineMariaDB:
				if _, err := bw.WriteString("DROP SEQUENCE IF EXISTS " + qual + ";\n"); err != nil {
					return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
				}
			case EngineSQLServer:
				esc := strings.ReplaceAll(qual, "'", "''")
				if _, err := bw.WriteString("IF OBJECT_ID(N'" + esc + "', N'SO') IS NOT NULL DROP SEQUENCE " + qual + ";\n"); err != nil {
					return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
				}
			}
		}
		if (session.Engine.IsPostgresFamily() || session.Engine == EngineMariaDB) &&
			strings.HasPrefix(strings.ToUpper(def), "CREATE SEQUENCE ") &&
			!strings.HasPrefix(strings.ToUpper(def), "CREATE SEQUENCE IF NOT EXISTS ") {
			def = "CREATE SEQUENCE IF NOT EXISTS " + def[len("CREATE SEQUENCE "):]
		}
		if !strings.HasSuffix(def, ";") {
			def += ";"
		}
		if _, err := bw.WriteString(def + "\n\n"); err != nil {
			return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
		}
	}
	return nil
}

func dumpPostgresSequenceSetvals(
	ctx context.Context,
	session *Session,
	runner ExecQuerier,
	bw *bufio.Writer,
	schema string,
) error {
	sch := strings.TrimSpace(schema)
	if sch == "" {
		sch = "public"
	}
	sctx, cancel := session.QueryContext(ctx, 20)
	defer cancel()

	rows, err := runner.QueryContext(sctx, `
		SELECT schemaname, sequencename, COALESCE(start_value::text, '1'), last_value::text
		FROM pg_catalog.pg_sequences
		WHERE schemaname = $1
		ORDER BY sequencename`, sch)
	if err != nil {
		return nil
	}
	defer rows.Close()

	type seqValItem struct {
		schema   string
		name     string
		val      string
		isCalled bool
	}
	var items []seqValItem
	for rows.Next() {
		var sName, seqName, startVal string
		var lastVal sql.NullString
		if rows.Scan(&sName, &seqName, &startVal, &lastVal) != nil {
			continue
		}
		if lastVal.Valid && strings.TrimSpace(lastVal.String) != "" {
			items = append(items, seqValItem{
				schema:   sName,
				name:     seqName,
				val:      strings.TrimSpace(lastVal.String),
				isCalled: true,
			})
		} else if strings.TrimSpace(startVal) != "" {
			items = append(items, seqValItem{
				schema:   sName,
				name:     seqName,
				val:      strings.TrimSpace(startVal),
				isCalled: false,
			})
		}
	}
	if len(items) == 0 {
		return nil
	}

	if _, err := bw.WriteString("-- ----------------------------\n-- Sequence current values (setval)\n-- ----------------------------\n"); err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	for _, it := range items {
		qualIdent := session.Engine.QuoteIdent(it.schema) + "." + session.Engine.QuoteIdent(it.name)
		regLiteral := "'" + strings.ReplaceAll(qualIdent, "'", "''") + "'"
		calledStr := "false"
		if it.isCalled {
			calledStr = "true"
		}
		stmt := fmt.Sprintf("SELECT pg_catalog.setval(%s, %s, %s);\n", regLiteral, it.val, calledStr)
		if _, err := bw.WriteString(stmt); err != nil {
			return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
		}
	}
	if _, err := bw.WriteString("\n"); err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	return nil
}

func listViewsInScope(ctx context.Context, session *Session, runner ExecQuerier, database, schema string) ([]ObjectRef, error) {
	qctx, cancel := session.QueryContext(ctx, 20)
	defer cancel()

	db := strings.TrimSpace(database)
	sch := strings.TrimSpace(schema)
	var out []ObjectRef

	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		cat := db
		if cat == "" {
			cat = sch
		}
		if cat == "" {
			cat = session.Database()
		}
		if cat == "" {
			return nil, nil
		}
		rows, err := runner.QueryContext(qctx, `
			SELECT TABLE_NAME
			FROM information_schema.TABLES
			WHERE TABLE_SCHEMA = ?
			  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			  AND TABLE_TYPE = 'VIEW'
			ORDER BY TABLE_NAME`, cat, cat)
		if err != nil {
			return nil, nil
		}
		defer rows.Close()
		for rows.Next() {
			var name string
			if rows.Scan(&name) == nil && name != "" {
				out = append(out, ObjectRef{Catalog: cat, Name: name, Type: "VIEW"})
			}
		}
		return out, nil

	case EnginePostgres, EngineKingbase:
		if sch == "" {
			sch = "public"
		}
		cat := db
		if cat == "" {
			cat = session.Database()
		}
		rows, err := runner.QueryContext(qctx, `
			SELECT c.relname, CASE WHEN c.relkind = 'm' THEN 'MATERIALIZED VIEW' ELSE 'VIEW' END
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE n.nspname = $1 AND c.relkind IN ('v', 'm')
			ORDER BY CASE WHEN c.relkind = 'v' THEN 0 ELSE 1 END, c.relname`, sch)
		if err != nil {
			return nil, nil
		}
		defer rows.Close()
		for rows.Next() {
			var name, vtype string
			if rows.Scan(&name, &vtype) == nil && name != "" {
				out = append(out, ObjectRef{Catalog: cat, Schema: sch, Name: name, Type: vtype})
			}
		}
		return out, nil

	case EngineSQLServer:
		if sch == "" {
			sch = "dbo"
		}
		cat := db
		if cat == "" {
			cat = session.Database()
		}
		rows, err := runner.QueryContext(qctx, `
			SELECT o.name
			FROM sys.objects o
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			WHERE s.name = @p1 AND o.type = 'V' AND o.is_ms_shipped = 0
			ORDER BY o.name`, sch)
		if err != nil {
			return nil, nil
		}
		defer rows.Close()
		for rows.Next() {
			var name string
			if rows.Scan(&name) == nil && name != "" {
				out = append(out, ObjectRef{Catalog: cat, Schema: sch, Name: name, Type: "VIEW"})
			}
		}
		return out, nil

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
		if sch == "" {
			return nil, nil
		}
		q := session.Engine.RebindPlaceholders(`
			SELECT OBJECT_NAME, OBJECT_TYPE
			FROM ALL_OBJECTS
			WHERE OWNER = ? AND OBJECT_TYPE IN ('VIEW', 'MATERIALIZED VIEW') AND OBJECT_NAME NOT LIKE 'BIN$%'
			ORDER BY OBJECT_TYPE DESC, OBJECT_NAME`)
		rows, err := runner.QueryContext(qctx, q, sch)
		if err != nil {
			return nil, nil
		}
		defer rows.Close()
		for rows.Next() {
			var name, vtype string
			if rows.Scan(&name, &vtype) == nil && name != "" {
				out = append(out, ObjectRef{Schema: sch, Name: name, Type: strings.TrimSpace(vtype)})
			}
		}
		return out, nil
	}
	return nil, nil
}

func buildDialectDropViewSQL(engine Engine, qualified string, isMatView bool) string {
	kw := "VIEW"
	if isMatView {
		kw = "MATERIALIZED VIEW"
	}
	switch engine {
	case EngineSQLServer:
		escaped := strings.ReplaceAll(qualified, "'", "''")
		return "IF OBJECT_ID(N'" + escaped + "', N'V') IS NOT NULL DROP VIEW " + qualified + ";\nGO"
	case EngineOracle:
		errCode := "-942"
		if isMatView {
			errCode = "-12003"
		}
		escaped := strings.ReplaceAll("DROP "+kw+" "+qualified, "'", "''")
		return "BEGIN EXECUTE IMMEDIATE '" + escaped + "'; EXCEPTION WHEN OTHERS THEN IF SQLCODE != " + errCode + " THEN RAISE; END IF; END;\n/"
	case EnginePostgres, EngineKingbase:
		return "DROP " + kw + " IF EXISTS " + qualified + " CASCADE;"
	default:
		return "DROP " + kw + " IF EXISTS " + qualified + ";"
	}
}

func dumpViewsInScope(
	ctx context.Context,
	session *Session,
	catalog *Catalog,
	runner ExecQuerier,
	bw *bufio.Writer,
	database, schema string,
	includeDrop bool,
) (int, error) {
	views, err := listViewsInScope(ctx, session, runner, database, schema)
	if err != nil || len(views) == 0 {
		return 0, err
	}

	dumped := 0
	for _, vObj := range views {
		if ctx.Err() != nil {
			return dumped, session.WrapError(ctx.Err())
		}
		qualified := session.Engine.QualifiedName(vObj)
		isMat := vObj.Type == "MATERIALIZED VIEW"

		ddlCtx, ddlCancel := context.WithTimeout(ctx, 15*time.Second)
		ddl, _, ddlErr := catalog.readDDL(ddlCtx, vObj)
		if (ddlErr != nil || strings.TrimSpace(ddl) == "") && session.Engine.IsMySQLFamily() {
			var vDef sql.NullString
			_ = runner.QueryRowContext(ddlCtx, `
				SELECT VIEW_DEFINITION
				FROM information_schema.VIEWS
				WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?`, vObj.Catalog, vObj.Name).Scan(&vDef)
			if vDef.Valid && strings.TrimSpace(vDef.String) != "" {
				ddl = "CREATE OR REPLACE VIEW " + qualified + " AS " + strings.TrimSpace(vDef.String)
				ddlErr = nil
			}
		}
		ddlCancel()
		if ddlErr != nil || strings.TrimSpace(ddl) == "" {
			continue
		}

		if _, err := fmt.Fprintf(bw, "-- ----------------------------\n-- View structure for %s\n-- ----------------------------\n", vObj.Name); err != nil {
			return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
		}
		if includeDrop {
			if _, err := bw.WriteString(buildDialectDropViewSQL(session.Engine, qualified, isMat) + "\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}
		}
		ddl = strings.TrimSpace(ddl)
		if session.Engine == EngineSQLServer {
			if _, err := bw.WriteString(ddl + "\nGO\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}
		} else {
			if !strings.HasSuffix(ddl, ";") {
				ddl += ";"
			}
			if _, err := bw.WriteString(ddl + "\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}
		}
		dumped++
	}
	return dumped, nil
}

func dumpProgrammableObjectsInScope(
	ctx context.Context,
	session *Session,
	bw *bufio.Writer,
	database, schema string,
	includeDrop bool,
) (int, error) {
	pctx, cancel := session.QueryContext(ctx, 25)
	defer cancel()

	mask := extendedKindMask{
		functions:  true,
		procedures: true,
		triggers:   true,
		events:     true,
	}

	var items []ExtendedObjectItem
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		items, _ = listMySQLExtendedObjects(pctx, session, database, schema, mask)
	case EnginePostgres, EngineKingbase:
		sch := strings.TrimSpace(schema)
		if sch == "" {
			sch = "public"
		}
		items, _ = listPostgresExtendedObjects(pctx, session, sch, mask)
	case EngineSQLServer:
		sch := strings.TrimSpace(schema)
		if sch == "" {
			sch = "dbo"
		}
		items, _ = listSQLServerExtendedObjects(pctx, session, sch, mask)
	case EngineOracle, EngineDM:
		items, _ = listOracleFamilyExtendedObjects(pctx, session, database, schema, mask)
	}
	if len(items) == 0 {
		return 0, nil
	}

	// Emit routines (functions, procedures) before triggers and events
	orderRank := func(kind string) int {
		switch kind {
		case "function":
			return 0
		case "procedure":
			return 1
		case "trigger":
			return 2
		case "event":
			return 3
		default:
			return 4
		}
	}
	ordered := make([]ExtendedObjectItem, 0, len(items))
	for _, rank := range []int{0, 1, 2, 3} {
		for _, it := range items {
			if orderRank(it.Kind) == rank && strings.TrimSpace(it.Definition) != "" {
				ordered = append(ordered, it)
			}
		}
	}

	dumped := 0
	for _, it := range ordered {
		def := strings.TrimSpace(it.Definition)
		if def == "" {
			continue
		}
		qual := session.Engine.QuoteIdent(it.Name)
		if it.Schema != "" {
			qual = session.Engine.QuoteIdent(it.Schema) + "." + qual
		}
		label := strings.ToUpper(it.Kind[:1]) + it.Kind[1:]
		if _, err := fmt.Fprintf(bw, "-- ----------------------------\n-- %s structure for %s\n-- ----------------------------\n", label, it.Name); err != nil {
			return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
		}

		switch session.Engine {
		case EngineMySQL, EngineMariaDB:
			if includeDrop {
				kw := strings.ToUpper(it.Kind)
				if _, err := bw.WriteString("DROP " + kw + " IF EXISTS " + qual + ";\n"); err != nil {
					return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
				}
			}
			defTrim := strings.TrimRight(def, "; \t\r\n")
			// If MySQL routine definition from ROUTINE_DEFINITION was body-only (missing CREATE header), only wrap full CREATE statements
			if !strings.HasPrefix(strings.ToUpper(defTrim), "CREATE ") {
				continue
			}
			if _, err := bw.WriteString("DELIMITER ;;\n" + defTrim + ";;\nDELIMITER ;\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}

		case EnginePostgres, EngineKingbase:
			if includeDrop && it.Kind == "trigger" && strings.HasPrefix(strings.ToUpper(it.Detail), "ON ") {
				tblName := strings.TrimSpace(it.Detail[3:])
				if tblName != "" {
					tblQual := session.Engine.QuoteIdent(tblName)
					if it.Schema != "" {
						tblQual = session.Engine.QuoteIdent(it.Schema) + "." + tblQual
					}
					if _, err := fmt.Fprintf(bw, "DROP TRIGGER IF EXISTS %s ON %s;\n", session.Engine.QuoteIdent(it.Name), tblQual); err != nil {
						return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
					}
				}
			}
			if !strings.HasSuffix(def, ";") {
				def += ";"
			}
			if _, err := bw.WriteString(def + "\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}

		case EngineSQLServer:
			if includeDrop {
				objType := "P"
				kw := "PROCEDURE"
				switch it.Kind {
				case "function":
					kw = "FUNCTION"
					objType = ""
				case "trigger":
					kw = "TRIGGER"
					objType = "TR"
				}
				esc := strings.ReplaceAll(qual, "'", "''")
				var dropSQL string
				if objType == "" {
					dropSQL = "IF OBJECT_ID(N'" + esc + "') IS NOT NULL DROP " + kw + " " + qual + ";\nGO\n"
				} else {
					dropSQL = "IF OBJECT_ID(N'" + esc + "', N'" + objType + "') IS NOT NULL DROP " + kw + " " + qual + ";\nGO\n"
				}
				if _, err := bw.WriteString(dropSQL); err != nil {
					return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
				}
			}
			if _, err := bw.WriteString(def + "\nGO\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}

		case EngineOracle, EngineDM:
			defTrim := strings.TrimRight(def, "/ \t\r\n")
			if !strings.HasSuffix(defTrim, ";") {
				defTrim += ";"
			}
			if _, err := bw.WriteString(defTrim + "\n/\n\n"); err != nil {
				return dumped, RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
			}
		}
		dumped++
	}
	return dumped, nil
}
