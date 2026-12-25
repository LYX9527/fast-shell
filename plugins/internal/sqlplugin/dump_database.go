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
	TablesDumped int    `json:"tablesDumped"`
	RowsDumped   int64  `json:"rowsDumped"`
	BytesWritten int64  `json:"bytesWritten"`
	OutputPath   string `json:"outputPath"`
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
	var totalRowsDumped int64

	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return cleanupPartial(Reject(ErrLaneClosed))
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
		TablesDumped: tablesDumped,
		RowsDumped:   totalRowsDumped,
		BytesWritten: cw.n,
		OutputPath:   outPath,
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
