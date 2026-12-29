package sqlplugin

import (
	"context"
	"database/sql"
	"fmt"
	"sort"
	"strings"
)

type ListExtendedObjectsRequest struct {
	Database       string `json:"database"`
	Schema         string `json:"schema"`
	Kind           string `json:"kind"`           // "all" | "functions" | "procedures" | "triggers" | "sequences" | "matviews" | "events"
	RefreshMatView string `json:"refreshMatView"` // optional materialized view name to refresh
}

type ExtendedObjectItem struct {
	Name       string `json:"name"`
	Schema     string `json:"schema"`
	Kind       string `json:"kind"` // "function" | "procedure" | "trigger" | "sequence" | "matview" | "event"
	Detail     string `json:"detail"`
	Definition string `json:"definition"`
}

type ListExtendedObjectsResponse struct {
	Objects   []ExtendedObjectItem `json:"objects"`
	Refreshed string               `json:"refreshed,omitempty"`
}

type extendedKindMask struct {
	functions  bool
	procedures bool
	triggers   bool
	sequences  bool
	matviews   bool
	events     bool
}

func parseExtendedKindMask(raw string) (extendedKindMask, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "all":
		return extendedKindMask{true, true, true, true, true, true}, nil
	case "functions", "function":
		return extendedKindMask{functions: true}, nil
	case "procedures", "procedure":
		return extendedKindMask{procedures: true}, nil
	case "triggers", "trigger":
		return extendedKindMask{triggers: true}, nil
	case "sequences", "sequence":
		return extendedKindMask{sequences: true}, nil
	case "matviews", "matview", "materialized_views":
		return extendedKindMask{matviews: true}, nil
	case "events", "event":
		return extendedKindMask{events: true}, nil
	default:
		return extendedKindMask{}, Reject(ErrInvalid)
	}
}

func handleListExtendedObjects(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req ListExtendedObjectsRequest
	if in.Remaining() > 0 {
		if err := ReadJSONPayload(in, 64*1024, &req); err != nil {
			return err
		}
	}
	mask, err := parseExtendedKindMask(req.Kind)
	if err != nil {
		return err
	}

	var refreshed string
	if strings.TrimSpace(req.RefreshMatView) != "" {
		if err := executeRefreshMatView(ctx, session, req.Database, req.Schema, req.RefreshMatView); err != nil {
			return err
		}
		refreshed = strings.TrimSpace(req.RefreshMatView)
		// If caller only requested refreshMatView without specifying kind, return immediate confirmation + refreshed matviews list if requested
		if strings.TrimSpace(req.Kind) == "" {
			return WriteJSONText(body, ListExtendedObjectsResponse{
				Objects:   []ExtendedObjectItem{},
				Refreshed: refreshed,
			})
		}
	}

	qctx, cancel := session.QueryContext(ctx, 25)
	defer cancel()

	var objects []ExtendedObjectItem
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		objects, err = listMySQLExtendedObjects(qctx, session, req.Database, req.Schema, mask)
	case EnginePostgres, EngineKingbase:
		objects, err = listPostgresExtendedObjects(qctx, session, req.Schema, mask)
	case EngineSQLServer:
		objects, err = listSQLServerExtendedObjects(qctx, session, req.Schema, mask)
	case EngineOracle, EngineDM:
		objects, err = listOracleFamilyExtendedObjects(qctx, session, req.Database, req.Schema, mask)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return err
	}
	if objects == nil {
		objects = []ExtendedObjectItem{}
	}
	return WriteJSONText(body, ListExtendedObjectsResponse{
		Objects:   objects,
		Refreshed: refreshed,
	})
}

func executeRefreshMatView(ctx context.Context, session *Session, database, schema, mvName string) error {
	if session.ReadOnly() {
		return Reject(ErrReadOnly)
	}
	mvName = strings.TrimSpace(mvName)
	sch := strings.TrimSpace(schema)
	if dot := strings.IndexByte(mvName, '.'); dot > 0 && sch == "" {
		sch = strings.Trim(mvName[:dot], "`\"[] ")
		mvName = strings.Trim(mvName[dot+1:], "`\"[] ")
	}
	if !validDDLIdentifier(mvName) || (sch != "" && !validDDLIdentifier(sch)) {
		return Reject(ErrInvalid)
	}

	qctx, cancel := session.QueryContext(ctx, 120)
	defer cancel()

	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}

	switch session.Engine {
	case EnginePostgres, EngineKingbase:
		if sch == "" {
			sch = "public"
		}
		qual := session.Engine.QuoteIdent(sch) + "." + session.Engine.QuoteIdent(mvName)
		if _, err := runner.ExecContext(qctx, "REFRESH MATERIALIZED VIEW "+qual); err != nil {
			return session.WrapError(err)
		}
		return nil

	case EngineOracle:
		if sch == "" {
			sch = strings.TrimSpace(database)
			if sch == "" {
				sch = session.Database()
				if sch == "" {
					sch = session.ResolvedCatalog()
				}
			}
		}
		qual := session.Engine.QuoteIdent(mvName)
		if sch != "" {
			qual = session.Engine.QuoteIdent(sch) + "." + qual
		}
		if _, err := runner.ExecContext(qctx, "BEGIN DBMS_MVIEW.REFRESH(:1); END;", qual); err != nil {
			return session.WrapError(err)
		}
		return nil

	case EngineDM:
		if sch == "" {
			sch = strings.TrimSpace(database)
			if sch == "" {
				sch = session.Database()
				if sch == "" {
					sch = session.ResolvedCatalog()
				}
			}
		}
		qual := session.Engine.QuoteIdent(mvName)
		if sch != "" {
			qual = session.Engine.QuoteIdent(sch) + "." + qual
		}
		if _, err := runner.ExecContext(qctx, "REFRESH MATERIALIZED VIEW "+qual); err != nil {
			if _, err2 := runner.ExecContext(qctx, "CALL DBMS_MVIEW.REFRESH(?)", qual); err2 != nil {
				return session.WrapError(err)
			}
		}
		return nil

	default:
		return RejectSQL(ErrDDLUnsupported, "", 0, "materialized view refresh is not supported on "+string(session.Engine))
	}
}

func listMySQLExtendedObjects(ctx context.Context, session *Session, database, schema string, mask extendedKindMask) ([]ExtendedObjectItem, error) {
	dbName := strings.TrimSpace(database)
	if dbName == "" {
		dbName = strings.TrimSpace(schema)
	}
	if dbName == "" {
		dbName = session.Database()
	}
	if dbName == "" {
		return []ExtendedObjectItem{}, nil
	}

	var out []ExtendedObjectItem

	if mask.functions || mask.procedures {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT ROUTINE_NAME, UPPER(ROUTINE_TYPE), COALESCE(DTD_IDENTIFIER, ''), COALESCE(ROUTINE_DEFINITION, '')
			FROM information_schema.ROUTINES
			WHERE ROUTINE_SCHEMA = ?
			  AND CAST(ROUTINE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			ORDER BY ROUTINE_TYPE, ROUTINE_NAME`, dbName, dbName)
		if err != nil {
			return nil, session.WrapError(err)
		}
		for rows.Next() {
			var name, rtype, dtd, def string
			if err := rows.Scan(&name, &rtype, &dtd, &def); err != nil {
				rows.Close()
				return nil, session.WrapError(err)
			}
			kind := "procedure"
			detail := "PROCEDURE"
			if rtype == "FUNCTION" {
				if !mask.functions {
					continue
				}
				kind = "function"
				if dtd != "" {
					detail = "RETURNS " + dtd
				} else {
					detail = "FUNCTION"
				}
			} else if !mask.procedures {
				continue
			}
			out = append(out, ExtendedObjectItem{
				Name:       name,
				Schema:     dbName,
				Kind:       kind,
				Detail:     detail,
				Definition: def,
			})
		}
		rows.Close()

		// Populate full SHOW CREATE definition when information_schema.ROUTINE_DEFINITION was empty/redacted
		if len(out) <= 100 {
			for i := range out {
				if strings.TrimSpace(out[i].Definition) != "" {
					continue
				}
				kw := "PROCEDURE"
				if out[i].Kind == "function" {
					kw = "FUNCTION"
				}
				qual := session.Engine.QuoteIdent(dbName) + "." + session.Engine.QuoteIdent(out[i].Name)
				if sRows, err := session.DB().QueryContext(ctx, "SHOW CREATE "+kw+" "+qual); err == nil {
					if cols, cErr := sRows.Columns(); cErr == nil && len(cols) >= 3 && sRows.Next() {
						vals := make([]any, len(cols))
						ptrs := make([]any, len(cols))
						for j := range vals {
							ptrs[j] = &vals[j]
						}
						if sRows.Scan(ptrs...) == nil && vals[2] != nil {
							out[i].Definition = formatScalarString(vals[2])
						}
					}
					sRows.Close()
				}
			}
		}
	}

	if mask.triggers {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT TRIGGER_NAME, COALESCE(ACTION_TIMING, ''), COALESCE(EVENT_MANIPULATION, ''),
			       COALESCE(EVENT_OBJECT_TABLE, ''), COALESCE(ACTION_STATEMENT, '')
			FROM information_schema.TRIGGERS
			WHERE TRIGGER_SCHEMA = ?
			  AND CAST(TRIGGER_SCHEMA AS BINARY) = CAST(? AS BINARY)
			ORDER BY TRIGGER_NAME`, dbName, dbName)
		if err != nil {
			return nil, session.WrapError(err)
		}
		for rows.Next() {
			var name, timing, event, tbl, body string
			if err := rows.Scan(&name, &timing, &event, &tbl, &body); err != nil {
				rows.Close()
				return nil, session.WrapError(err)
			}
			detail := strings.TrimSpace(timing + " " + event + " ON " + tbl)
			def := fmt.Sprintf("CREATE TRIGGER %s %s %s ON %s FOR EACH ROW %s",
				session.Engine.QuoteIdent(name), timing, event, session.Engine.QuoteIdent(tbl), body)
			out = append(out, ExtendedObjectItem{
				Name:       name,
				Schema:     dbName,
				Kind:       "trigger",
				Detail:     detail,
				Definition: def,
			})
		}
		rows.Close()
	}

	if mask.sequences && session.Engine == EngineMariaDB {
		if rows, err := session.DB().QueryContext(ctx, `
			SELECT TABLE_NAME
			FROM information_schema.TABLES
			WHERE TABLE_SCHEMA = ? AND TABLE_TYPE = 'SEQUENCE'
			ORDER BY TABLE_NAME`, dbName); err == nil {
			for rows.Next() {
				var name string
				if rows.Scan(&name) == nil {
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     dbName,
						Kind:       "sequence",
						Detail:     "SEQUENCE",
						Definition: "CREATE SEQUENCE " + session.Engine.QuoteIdent(dbName) + "." + session.Engine.QuoteIdent(name) + ";",
					})
				}
			}
			rows.Close()
		}
	}

	if mask.events {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT EVENT_NAME, COALESCE(EVENT_TYPE, ''), COALESCE(INTERVAL_VALUE, ''),
			       COALESCE(INTERVAL_FIELD, ''), COALESCE(CAST(EXECUTE_AT AS CHAR), ''),
			       COALESCE(STATUS, ''), COALESCE(EVENT_DEFINITION, '')
			FROM information_schema.EVENTS
			WHERE EVENT_SCHEMA = ?
			  AND CAST(EVENT_SCHEMA AS BINARY) = CAST(? AS BINARY)
			ORDER BY EVENT_NAME`, dbName, dbName)
		if err == nil {
			startIdx := len(out)
			for rows.Next() {
				var name, evType, intVal, intField, execAt, status, bodyDef string
				if err := rows.Scan(&name, &evType, &intVal, &intField, &execAt, &status, &bodyDef); err != nil {
					continue
				}
				var detail string
				if strings.EqualFold(evType, "RECURRING") && strings.TrimSpace(intVal) != "" {
					detail = strings.TrimSpace(fmt.Sprintf("EVERY %s %s", strings.TrimSpace(intVal), strings.TrimSpace(intField)))
				} else if strings.TrimSpace(execAt) != "" {
					detail = "AT " + strings.TrimSpace(execAt)
				} else {
					detail = strings.TrimSpace(evType)
				}
				if strings.TrimSpace(status) != "" {
					if detail != "" {
						detail += " [" + strings.TrimSpace(status) + "]"
					} else {
						detail = "[" + strings.TrimSpace(status) + "]"
					}
				}
				schedClause := "ON SCHEDULE EVERY 1 DAY"
				if strings.EqualFold(evType, "RECURRING") && strings.TrimSpace(intVal) != "" && strings.TrimSpace(intField) != "" {
					schedClause = fmt.Sprintf("ON SCHEDULE EVERY %s %s", strings.TrimSpace(intVal), strings.TrimSpace(intField))
				} else if strings.TrimSpace(execAt) != "" {
					schedClause = fmt.Sprintf("ON SCHEDULE AT '%s'", strings.ReplaceAll(strings.TrimSpace(execAt), "'", "''"))
				}
				synthDef := fmt.Sprintf("CREATE EVENT %s %s DO %s",
					session.Engine.QuoteIdent(name), schedClause, strings.TrimSpace(bodyDef))
				out = append(out, ExtendedObjectItem{
					Name:       name,
					Schema:     dbName,
					Kind:       "event",
					Detail:     detail,
					Definition: synthDef,
				})
			}
			rows.Close()

			// Populate full SHOW CREATE EVENT DDL when available (within <= 100 events)
			if len(out)-startIdx <= 100 {
				for i := startIdx; i < len(out); i++ {
					qual := session.Engine.QuoteIdent(dbName) + "." + session.Engine.QuoteIdent(out[i].Name)
					if sRows, sErr := session.DB().QueryContext(ctx, "SHOW CREATE EVENT "+qual); sErr == nil {
						if cols, cErr := sRows.Columns(); cErr == nil && len(cols) >= 4 && sRows.Next() {
							vals := make([]any, len(cols))
							ptrs := make([]any, len(cols))
							for j := range vals {
								ptrs[j] = &vals[j]
							}
							if sRows.Scan(ptrs...) == nil && vals[3] != nil {
								if fullDDL := strings.TrimSpace(formatScalarString(vals[3])); fullDDL != "" {
									out[i].Definition = fullDDL
								}
							}
						}
						sRows.Close()
					}
				}
			}
		}
	}

	return out, nil
}

func listPostgresExtendedObjects(ctx context.Context, session *Session, schema string, mask extendedKindMask) ([]ExtendedObjectItem, error) {
	schFilter := strings.TrimSpace(schema)
	var out []ExtendedObjectItem

	if mask.functions || mask.procedures {
		const pg11Routines = `
			SELECT n.nspname, p.proname, p.prokind::text,
			       COALESCE(pg_catalog.pg_get_function_identity_arguments(p.oid), ''),
			       COALESCE(pg_catalog.pg_get_function_result(p.oid), ''),
			       CASE WHEN l.lanname IN ('c', 'internal') THEN '' ELSE COALESCE(pg_catalog.pg_get_functiondef(p.oid), '') END
			FROM pg_catalog.pg_proc p
			JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
			JOIN pg_catalog.pg_language l ON l.oid = p.prolang
			WHERE p.prokind IN ('f', 'p')
			  AND n.nspname NOT LIKE 'pg_%'
			  AND n.nspname <> 'information_schema'
			  AND n.nspname NOT LIKE 'sys_%'
			  AND n.nspname NOT IN ('sys', 'sysaudit', 'sysmac', 'anon', 'wm_catalog')
			  AND ($1 = '' OR n.nspname = $1)
			ORDER BY n.nspname, p.proname
			LIMIT 500`

		const pgLegacyRoutines = `
			SELECT n.nspname, p.proname, 'f',
			       COALESCE(pg_catalog.pg_get_function_identity_arguments(p.oid), ''),
			       COALESCE(pg_catalog.pg_get_function_result(p.oid), ''),
			       CASE WHEN l.lanname IN ('c', 'internal') THEN '' ELSE COALESCE(pg_catalog.pg_get_functiondef(p.oid), '') END
			FROM pg_catalog.pg_proc p
			JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
			JOIN pg_catalog.pg_language l ON l.oid = p.prolang
			WHERE NOT p.proisagg
			  AND n.nspname NOT LIKE 'pg_%'
			  AND n.nspname <> 'information_schema'
			  AND ($1 = '' OR n.nspname = $1)
			ORDER BY n.nspname, p.proname
			LIMIT 500`

		rows, err := session.DB().QueryContext(ctx, pg11Routines, schFilter)
		if err != nil {
			rows, err = session.DB().QueryContext(ctx, pgLegacyRoutines, schFilter)
		}
		if err != nil {
			return nil, session.WrapError(err)
		}
		for rows.Next() {
			var sch, name, prokind, args, ret, def string
			if err := rows.Scan(&sch, &name, &prokind, &args, &ret, &def); err != nil {
				rows.Close()
				return nil, session.WrapError(err)
			}
			isProc := strings.TrimSpace(prokind) == "p"
			if isProc && !mask.procedures {
				continue
			}
			if !isProc && !mask.functions {
				continue
			}
			kind := "function"
			detail := "(" + args + ")"
			if isProc {
				kind = "procedure"
			} else if ret != "" {
				detail += " -> " + ret
			}
			out = append(out, ExtendedObjectItem{
				Name:       name,
				Schema:     sch,
				Kind:       kind,
				Detail:     detail,
				Definition: strings.TrimSpace(def),
			})
		}
		rows.Close()
	}

	if mask.triggers {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT n.nspname, t.tgname, c.relname, COALESCE(pg_catalog.pg_get_triggerdef(t.oid, true), '')
			FROM pg_catalog.pg_trigger t
			JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE NOT t.tgisinternal
			  AND n.nspname NOT LIKE 'pg_%'
			  AND n.nspname <> 'information_schema'
			  AND ($1 = '' OR n.nspname = $1)
			ORDER BY n.nspname, t.tgname
			LIMIT 500`, schFilter)
		if err == nil {
			for rows.Next() {
				var sch, name, tbl, def string
				if rows.Scan(&sch, &name, &tbl, &def) == nil {
					if def != "" && !strings.HasSuffix(def, ";") {
						def += ";"
					}
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "trigger",
						Detail:     "ON " + tbl,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	if mask.sequences {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT schemaname, sequencename,
			       COALESCE(data_type::text, 'bigint'),
			       COALESCE(start_value::text, '1'),
			       COALESCE(increment_by::text, '1'),
			       COALESCE(last_value::text, '')
			FROM pg_catalog.pg_sequences
			WHERE schemaname NOT LIKE 'pg_%'
			  AND schemaname <> 'information_schema'
			  AND ($1 = '' OR schemaname = $1)
			ORDER BY schemaname, sequencename
			LIMIT 500`, schFilter)
		if err == nil {
			for rows.Next() {
				var sch, name, dtype, startV, incV, lastV string
				if rows.Scan(&sch, &name, &dtype, &startV, &incV, &lastV) == nil {
					detail := dtype + " (start " + startV + ", inc " + incV
					if lastV != "" {
						detail += ", last " + lastV
					}
					detail += ")"
					def := fmt.Sprintf("CREATE SEQUENCE %s.%s AS %s START WITH %s INCREMENT BY %s;",
						session.Engine.QuoteIdent(sch), session.Engine.QuoteIdent(name), dtype, startV, incV)
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "sequence",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		} else {
			// Fallback via pg_class relkind = 'S' for older PG / Kingbase
			if cRows, err2 := session.DB().QueryContext(ctx, `
				SELECT n.nspname, c.relname
				FROM pg_catalog.pg_class c
				JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
				WHERE c.relkind = 'S'
				  AND n.nspname NOT LIKE 'pg_%' AND n.nspname <> 'information_schema'
				  AND ($1 = '' OR n.nspname = $1)
				ORDER BY n.nspname, c.relname`, schFilter); err2 == nil {
				for cRows.Next() {
					var sch, name string
					if cRows.Scan(&sch, &name) == nil {
						out = append(out, ExtendedObjectItem{
							Name:       name,
							Schema:     sch,
							Kind:       "sequence",
							Detail:     "SEQUENCE",
							Definition: "CREATE SEQUENCE " + session.Engine.QuoteIdent(sch) + "." + session.Engine.QuoteIdent(name) + ";",
						})
					}
				}
				cRows.Close()
			}
		}
	}

	if mask.matviews {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT n.nspname, c.relname, c.relispopulated, COALESCE(pg_catalog.pg_get_viewdef(c.oid, true), '')
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE c.relkind = 'm'
			  AND n.nspname NOT LIKE 'pg_%'
			  AND n.nspname <> 'information_schema'
			  AND ($1 = '' OR n.nspname = $1)
			ORDER BY n.nspname, c.relname
			LIMIT 500`, schFilter)
		if err == nil {
			for rows.Next() {
				var sch, name, vdef string
				var populated bool
				if rows.Scan(&sch, &name, &populated, &vdef) == nil {
					detail := "populated"
					if !populated {
						detail = "unpopulated"
					}
					qual := session.Engine.QuoteIdent(sch) + "." + session.Engine.QuoteIdent(name)
					def := "CREATE MATERIALIZED VIEW " + qual + " AS\n" + strings.TrimRight(vdef, "; \t\r\n") + ";"
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "matview",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	return out, nil
}

func listSQLServerExtendedObjects(ctx context.Context, session *Session, schema string, mask extendedKindMask) ([]ExtendedObjectItem, error) {
	schFilter := strings.TrimSpace(schema)
	var out []ExtendedObjectItem

	if mask.functions || mask.procedures || mask.triggers {
		rows, err := session.DB().QueryContext(ctx, `
			SELECT s.name, o.name, RTRIM(o.type), COALESCE(o.type_desc, ''),
			       COALESCE(po.name, ''), COALESCE(m.definition, '')
			FROM sys.objects o
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			LEFT JOIN sys.sql_modules m ON m.object_id = o.object_id
			LEFT JOIN sys.objects po ON po.object_id = o.parent_object_id
			WHERE o.is_ms_shipped = 0
			  AND o.type IN ('FN', 'IF', 'TF', 'P', 'TR')
			  AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA')
			  AND (@p1 = '' OR s.name = @p1)
			ORDER BY s.name, o.type, o.name`, schFilter)
		if err != nil {
			return nil, session.WrapError(err)
		}
		for rows.Next() {
			var sch, name, otype, desc, parentTbl, def string
			if err := rows.Scan(&sch, &name, &otype, &desc, &parentTbl, &def); err != nil {
				rows.Close()
				return nil, session.WrapError(err)
			}
			var kind, detail string
			switch otype {
			case "FN", "IF", "TF":
				if !mask.functions {
					continue
				}
				kind = "function"
				detail = desc
			case "P":
				if !mask.procedures {
					continue
				}
				kind = "procedure"
				detail = desc
			case "TR":
				if !mask.triggers {
					continue
				}
				kind = "trigger"
				if parentTbl != "" {
					detail = "ON " + parentTbl
				} else {
					detail = desc
				}
			default:
				continue
			}
			out = append(out, ExtendedObjectItem{
				Name:       name,
				Schema:     sch,
				Kind:       kind,
				Detail:     detail,
				Definition: strings.TrimSpace(def),
			})
		}
		rows.Close()
	}

	if mask.sequences {
		if rows, err := session.DB().QueryContext(ctx, `
			SELECT s.name, seq.name, COALESCE(t.name, 'bigint'),
			       CAST(seq.start_value AS VARCHAR(64)),
			       CAST(seq.increment AS VARCHAR(64)),
			       CAST(seq.current_value AS VARCHAR(64))
			FROM sys.sequences seq
			JOIN sys.schemas s ON s.schema_id = seq.schema_id
			LEFT JOIN sys.types t ON t.user_type_id = seq.user_type_id
			WHERE (@p1 = '' OR s.name = @p1)
			ORDER BY s.name, seq.name`, schFilter); err == nil {
			for rows.Next() {
				var sch, name, dtype, startV, incV, curV string
				if rows.Scan(&sch, &name, &dtype, &startV, &incV, &curV) == nil {
					detail := fmt.Sprintf("%s (start %s, inc %s, current %s)", dtype, startV, incV, curV)
					def := fmt.Sprintf("CREATE SEQUENCE %s.%s AS %s START WITH %s INCREMENT BY %s;",
						session.Engine.QuoteIdent(sch), session.Engine.QuoteIdent(name), dtype, startV, incV)
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "sequence",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	if mask.matviews {
		// SQL Server indexed views act as materialized views
		if rows, err := session.DB().QueryContext(ctx, `
			SELECT s.name, v.name, i.name, COALESCE(m.definition, '')
			FROM sys.views v
			JOIN sys.schemas s ON s.schema_id = v.schema_id
			JOIN sys.indexes i ON i.object_id = v.object_id AND i.index_id = 1
			LEFT JOIN sys.sql_modules m ON m.object_id = v.object_id
			WHERE v.is_ms_shipped = 0 AND (@p1 = '' OR s.name = @p1)
			ORDER BY s.name, v.name`, schFilter); err == nil {
			for rows.Next() {
				var sch, name, idxName, def string
				if rows.Scan(&sch, &name, &idxName, &def) == nil {
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "matview",
						Detail:     "INDEXED VIEW (" + idxName + ")",
						Definition: strings.TrimSpace(def),
					})
				}
			}
			rows.Close()
		}
	}

	return out, nil
}

func listOracleFamilyExtendedObjects(ctx context.Context, session *Session, database, schema string, mask extendedKindMask) ([]ExtendedObjectItem, error) {
	sch := strings.TrimSpace(schema)
	if sch == "" {
		sch = strings.TrimSpace(database)
	}
	if sch == "" {
		sch = session.Database()
		if sch == "" {
			sch = session.ResolvedCatalog()
		}
	}
	if sch == "" {
		return []ExtendedObjectItem{}, nil
	}
	eng := session.Engine
	var out []ExtendedObjectItem

	// Batch-load PL/SQL source text from ALL_SOURCE for functions, procedures, triggers
	sourceMap := make(map[string]*strings.Builder)
	if mask.functions || mask.procedures || mask.triggers {
		srcQuery := eng.RebindPlaceholders(`
			SELECT TYPE, NAME, TEXT
			FROM ALL_SOURCE
			WHERE OWNER = ? AND TYPE IN ('FUNCTION', 'PROCEDURE', 'TRIGGER')
			ORDER BY TYPE, NAME, LINE`)
		if sRows, err := session.DB().QueryContext(ctx, srcQuery, sch); err == nil {
			for sRows.Next() {
				var stype, sname, stext sql.NullString
				if sRows.Scan(&stype, &sname, &stext) == nil && stype.Valid && sname.Valid {
					k := strings.ToUpper(strings.TrimSpace(stype.String)) + "\x00" + sname.String
					sb, exists := sourceMap[k]
					if !exists {
						sb = &strings.Builder{}
						sb.WriteString("CREATE OR REPLACE ")
						sourceMap[k] = sb
					}
					sb.WriteString(stext.String)
				}
			}
			sRows.Close()
		}
	}

	if mask.functions || mask.procedures {
		objQuery := eng.RebindPlaceholders(`
			SELECT OBJECT_NAME, OBJECT_TYPE, COALESCE(STATUS, 'VALID')
			FROM ALL_OBJECTS
			WHERE OWNER = ? AND OBJECT_TYPE IN ('FUNCTION', 'PROCEDURE')
			ORDER BY OBJECT_TYPE, OBJECT_NAME`)
		rows, err := session.DB().QueryContext(ctx, objQuery, sch)
		if err != nil {
			return nil, session.WrapError(err)
		}
		for rows.Next() {
			var name, otype, status string
			if err := rows.Scan(&name, &otype, &status); err != nil {
				rows.Close()
				return nil, session.WrapError(err)
			}
			upperType := strings.ToUpper(strings.TrimSpace(otype))
			if upperType == "FUNCTION" && !mask.functions {
				continue
			}
			if upperType == "PROCEDURE" && !mask.procedures {
				continue
			}
			kind := "procedure"
			if upperType == "FUNCTION" {
				kind = "function"
			}
			def := ""
			if sb, ok := sourceMap[upperType+"\x00"+name]; ok {
				def = strings.TrimSpace(sb.String())
			}
			out = append(out, ExtendedObjectItem{
				Name:       name,
				Schema:     sch,
				Kind:       kind,
				Detail:     status,
				Definition: def,
			})
		}
		rows.Close()
	}

	if mask.triggers {
		trgQuery := eng.RebindPlaceholders(`
			SELECT TRIGGER_NAME, COALESCE(TRIGGER_TYPE, ''), COALESCE(TRIGGERING_EVENT, ''),
			       COALESCE(TABLE_NAME, ''), COALESCE(STATUS, ''), TRIGGER_BODY
			FROM ALL_TRIGGERS
			WHERE OWNER = ?
			ORDER BY TRIGGER_NAME`)
		if rows, err := session.DB().QueryContext(ctx, trgQuery, sch); err == nil {
			for rows.Next() {
				var name, ttype, tevent, tbl, status string
				var body sql.NullString
				if rows.Scan(&name, &ttype, &tevent, &tbl, &status, &body) == nil {
					detail := strings.TrimSpace(ttype + " " + tevent + " ON " + tbl + " [" + status + "]")
					def := ""
					if sb, ok := sourceMap["TRIGGER\x00"+name]; ok {
						def = strings.TrimSpace(sb.String())
					} else if body.Valid {
						def = strings.TrimSpace(body.String)
					}
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "trigger",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	if mask.sequences {
		seqQuery := eng.RebindPlaceholders(`
			SELECT SEQUENCE_NAME, INCREMENT_BY, LAST_NUMBER, COALESCE(CACHE_SIZE, 0), COALESCE(CYCLE_FLAG, 'N')
			FROM ALL_SEQUENCES
			WHERE SEQUENCE_OWNER = ?
			ORDER BY SEQUENCE_NAME`)
		if rows, err := session.DB().QueryContext(ctx, seqQuery, sch); err == nil {
			for rows.Next() {
				var name, incV, lastV, cacheV, cycleFlag sql.NullString
				if rows.Scan(&name, &incV, &lastV, &cacheV, &cycleFlag) == nil && name.Valid {
					detail := fmt.Sprintf("inc %s, last %s, cache %s", incV.String, lastV.String, cacheV.String)
					def := fmt.Sprintf("CREATE SEQUENCE %s.%s INCREMENT BY %s START WITH %s",
						eng.QuoteIdent(sch), eng.QuoteIdent(name.String),
						nonEmptyOr(incV.String, "1"), nonEmptyOr(lastV.String, "1"))
					if strings.EqualFold(cycleFlag.String, "Y") {
						def += " CYCLE"
					}
					def += ";"
					out = append(out, ExtendedObjectItem{
						Name:       name.String,
						Schema:     sch,
						Kind:       "sequence",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	if mask.matviews {
		mvQuery := eng.RebindPlaceholders(`
			SELECT MVIEW_NAME, COALESCE(REFRESH_MODE, ''), COALESCE(REFRESH_METHOD, ''), QUERY
			FROM ALL_MVIEWS
			WHERE OWNER = ?
			ORDER BY MVIEW_NAME`)
		if rows, err := session.DB().QueryContext(ctx, mvQuery, sch); err == nil {
			for rows.Next() {
				var name, rmode, rmethod string
				var queryBody sql.NullString
				if rows.Scan(&name, &rmode, &rmethod, &queryBody) == nil {
					detail := strings.TrimSpace(rmode + " " + rmethod)
					def := fmt.Sprintf("CREATE MATERIALIZED VIEW %s.%s AS\n%s;",
						eng.QuoteIdent(sch), eng.QuoteIdent(name), strings.TrimSpace(queryBody.String))
					out = append(out, ExtendedObjectItem{
						Name:       name,
						Schema:     sch,
						Kind:       "matview",
						Detail:     detail,
						Definition: def,
					})
				}
			}
			rows.Close()
		}
	}

	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Kind != out[j].Kind {
			return out[i].Kind < out[j].Kind
		}
		return out[i].Name < out[j].Name
	})
	return out, nil
}

func nonEmptyOr(s, fallback string) string {
	if strings.TrimSpace(s) == "" {
		return fallback
	}
	return strings.TrimSpace(s)
}
