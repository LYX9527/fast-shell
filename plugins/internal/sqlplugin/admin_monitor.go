package sqlplugin

import (
	"context"
	"database/sql"
	"regexp"
	"strconv"
	"strings"
)

type ProcessItem struct {
	ID          string `json:"id"`
	User        string `json:"user"`
	Host        string `json:"host"`
	Database    string `json:"database"`
	Command     string `json:"command"`
	State       string `json:"state"`
	TimeSeconds int64  `json:"timeSeconds"`
	SQL         string `json:"sql"`
}

type KillProcessRequest struct {
	ID        string `json:"id"`
	QueryOnly bool   `json:"queryOnly"`
}

type KillProcessResponse struct {
	OK        bool   `json:"ok"`
	ID        string `json:"id"`
	QueryOnly bool   `json:"queryOnly"`
}

var (
	strictPositiveIntID = regexp.MustCompile(`^[1-9][0-9]{0,18}$`)
	strictOracleSidSer  = regexp.MustCompile(`^[0-9]{1,10},[0-9]{1,10}$`)
)

func handleProcessList(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	if in.Remaining() > 0 {
		// Drain optional empty JSON "{}" or empty text if sent
		if _, err := ReadTextOrRawPayload(in, 1024); err != nil {
			return err
		}
	}
	qctx, cancel := session.QueryContext(ctx, 15)
	defer cancel()

	var (
		items []ProcessItem
		err   error
	)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		items, err = readMySQLProcessList(qctx, session)
	case EnginePostgres, EngineKingbase:
		items, err = readPostgresProcessList(qctx, session)
	case EngineSQLServer:
		items, err = readSQLServerProcessList(qctx, session)
	case EngineOracle:
		items, err = readOracleProcessList(qctx, session)
	case EngineDM:
		items, err = readDMProcessList(qctx, session)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return err
	}
	if items == nil {
		items = []ProcessItem{}
	}
	return WriteJSONText(body, items)
}

func readMySQLProcessList(ctx context.Context, session *Session) ([]ProcessItem, error) {
	rows, err := session.DB().QueryContext(ctx, "SHOW FULL PROCESSLIST")
	if err != nil {
		return nil, session.WrapError(err)
	}
	defer rows.Close()

	cols, err := rows.Columns()
	if err != nil {
		return nil, session.WrapError(err)
	}
	raw := make([]any, len(cols))
	ptrs := make([]any, len(cols))
	for i := range raw {
		ptrs[i] = &raw[i]
	}

	items := []ProcessItem{}
	for rows.Next() {
		if len(items) >= 500 {
			break
		}
		for i := range raw {
			raw[i] = nil
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, session.WrapError(err)
		}
		var p ProcessItem
		for i, c := range cols {
			if raw[i] == nil {
				continue
			}
			val := formatScalarString(raw[i])
			switch strings.ToLower(c) {
			case "id":
				p.ID = val
			case "user":
				p.User = val
			case "host":
				p.Host = val
			case "db":
				p.Database = val
			case "command":
				p.Command = val
			case "time":
				if sec, err := strconv.ParseInt(strings.TrimSpace(val), 10, 64); err == nil && sec > 0 {
					p.TimeSeconds = sec
				}
			case "state":
				p.State = val
			case "info":
				p.SQL = val
			}
		}
		if p.ID != "" {
			items = append(items, p)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, session.WrapError(err)
	}
	return items, nil
}

func readPostgresProcessList(ctx context.Context, session *Session) ([]ProcessItem, error) {
	const pg10Query = `
		SELECT pid::text,
		       COALESCE(usename, ''),
		       COALESCE(client_addr::text, 'local'),
		       COALESCE(datname, ''),
		       COALESCE(backend_type, 'client'),
		       COALESCE(state, ''),
		       COALESCE(EXTRACT(EPOCH FROM (now() - query_start))::bigint, 0),
		       COALESCE(query, '')
		FROM pg_stat_activity
		WHERE pid <> pg_backend_pid()
		ORDER BY query_start ASC NULLS LAST
		LIMIT 200`

	const pgLegacyQuery = `
		SELECT pid::text,
		       COALESCE(usename, ''),
		       COALESCE(client_addr::text, 'local'),
		       COALESCE(datname, ''),
		       'client',
		       COALESCE(state, ''),
		       COALESCE(EXTRACT(EPOCH FROM (now() - query_start))::bigint, 0),
		       COALESCE(query, '')
		FROM pg_stat_activity
		WHERE pid <> pg_backend_pid()
		ORDER BY query_start ASC NULLS LAST
		LIMIT 200`

	rows, err := session.DB().QueryContext(ctx, pg10Query)
	if err != nil {
		rows, err = session.DB().QueryContext(ctx, pgLegacyQuery)
	}
	if err != nil {
		return nil, session.WrapError(err)
	}
	defer rows.Close()

	return scanStandardProcessRows(rows, session)
}

func readSQLServerProcessList(ctx context.Context, session *Session) ([]ProcessItem, error) {
	rows, err := session.DB().QueryContext(ctx, `
		SELECT TOP (200)
		       CAST(s.session_id AS VARCHAR(32)),
		       COALESCE(s.login_name, ''),
		       COALESCE(s.host_name, ''),
		       COALESCE(DB_NAME(COALESCE(r.database_id, s.database_id)), ''),
		       COALESCE(r.command, 'AWAITING COMMAND'),
		       COALESCE(r.status, s.status, ''),
		       CAST(COALESCE(r.total_elapsed_time / 1000, DATEDIFF(SECOND, s.last_request_start_time, GETDATE()), 0) AS BIGINT),
		       COALESCE(t.text, '')
		FROM sys.dm_exec_sessions s
		LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
		OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
		WHERE s.is_user_process = 1 AND s.session_id <> @@SPID
		ORDER BY COALESCE(r.total_elapsed_time, 0) DESC, s.session_id ASC`)
	if err != nil {
		lower := strings.ToLower(err.Error())
		if strings.Contains(lower, "view server state") || strings.Contains(lower, "permission") {
			return nil, RejectSQL(ErrQuery, "42501", 297, "Insufficient privileges: VIEW SERVER STATE permission is required to inspect SQL Server sessions")
		}
		return nil, session.WrapError(err)
	}
	defer rows.Close()
	return scanStandardProcessRows(rows, session)
}

func readOracleProcessList(ctx context.Context, session *Session) ([]ProcessItem, error) {
	rows, err := session.DB().QueryContext(ctx, `
		SELECT s.SID || ',' || s.SERIAL#,
		       COALESCE(s.USERNAME, ''),
		       COALESCE(s.MACHINE, ''),
		       COALESCE(s.SCHEMANAME, ''),
		       COALESCE(s.PROGRAM, 'SESSION'),
		       COALESCE(s.STATUS, ''),
		       COALESCE(s.LAST_CALL_ET, 0),
		       COALESCE(q.SQL_TEXT, '')
		FROM V$SESSION s
		LEFT JOIN V$SQL q ON q.SQL_ID = s.SQL_ID AND q.CHILD_NUMBER = COALESCE(s.SQL_CHILD_NUMBER, 0)
		WHERE s.TYPE = 'USER' AND s.AUDSID <> USERENV('SESSIONID')
		ORDER BY s.LAST_CALL_ET DESC
		FETCH FIRST 200 ROWS ONLY`)
	if err != nil {
		// Fallback without V$SQL join in case user only has SELECT on V$SESSION
		rows, err = session.DB().QueryContext(ctx, `
			SELECT s.SID || ',' || s.SERIAL#,
			       COALESCE(s.USERNAME, ''),
			       COALESCE(s.MACHINE, ''),
			       COALESCE(s.SCHEMANAME, ''),
			       COALESCE(s.PROGRAM, 'SESSION'),
			       COALESCE(s.STATUS, ''),
			       COALESCE(s.LAST_CALL_ET, 0),
			       COALESCE(s.SQL_ID, '')
			FROM V$SESSION s
			WHERE s.TYPE = 'USER'
			  AND ROWNUM <= 200`)
	}
	if err != nil {
		lower := strings.ToLower(err.Error())
		if strings.Contains(lower, "ora-00942") || strings.Contains(lower, "ora-01031") || strings.Contains(lower, "privilege") {
			return nil, RejectSQL(ErrQuery, "42501", 942, "Insufficient privileges to query V$SESSION (grant SELECT_CATALOG_ROLE or SELECT ON V_$SESSION)")
		}
		return nil, session.WrapError(err)
	}
	defer rows.Close()
	return scanStandardProcessRows(rows, session)
}

func readDMProcessList(ctx context.Context, session *Session) ([]ProcessItem, error) {
	// DM8 provides V$SESSIONS natively as well as Oracle-compatible V$SESSION
	rows, err := session.DB().QueryContext(ctx, `
		SELECT CAST(SESS_ID AS VARCHAR(32)),
		       COALESCE(USER_NAME, ''),
		       COALESCE(CLNT_HOST, ''),
		       COALESCE(CURR_SCH, ''),
		       COALESCE(APPNAME, 'SESSION'),
		       COALESCE(STATE, ''),
		       COALESCE(USED_TIME / 1000, 0),
		       COALESCE(SQL_TEXT, '')
		FROM V$SESSIONS
		WHERE SESS_ID <> SESSID()
		LIMIT 200`)
	if err != nil {
		rows, err = session.DB().QueryContext(ctx, `
			SELECT SID || ',' || SERIAL#,
			       COALESCE(USERNAME, ''),
			       COALESCE(MACHINE, ''),
			       COALESCE(SCHEMANAME, ''),
			       COALESCE(PROGRAM, 'SESSION'),
			       COALESCE(STATUS, ''),
			       COALESCE(LAST_CALL_ET, 0),
			       ''
			FROM V$SESSION
			WHERE ROWNUM <= 200`)
	}
	if err != nil {
		lower := strings.ToLower(err.Error())
		if strings.Contains(lower, "privilege") || strings.Contains(lower, "对象") || strings.Contains(lower, "not exist") || strings.Contains(lower, "权限") {
			return nil, RejectSQL(ErrQuery, "42501", 0, "Insufficient privileges to query V$SESSIONS / V$SESSION (DBA or VTI privilege required)")
		}
		return nil, session.WrapError(err)
	}
	defer rows.Close()
	return scanStandardProcessRows(rows, session)
}

func scanStandardProcessRows(rows *sql.Rows, session *Session) ([]ProcessItem, error) {
	items := []ProcessItem{}
	for rows.Next() {
		var id, user, host, db, cmd, state, sqlText sql.NullString
		var secs sql.NullInt64
		if err := rows.Scan(&id, &user, &host, &db, &cmd, &state, &secs, &sqlText); err != nil {
			return nil, session.WrapError(err)
		}
		t := secs.Int64
		if t < 0 {
			t = 0
		}
		items = append(items, ProcessItem{
			ID:          id.String,
			User:        user.String,
			Host:        host.String,
			Database:    db.String,
			Command:     cmd.String,
			State:       state.String,
			TimeSeconds: t,
			SQL:         sqlText.String,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, session.WrapError(err)
	}
	return items, nil
}

func handleKillProcess(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req KillProcessRequest
	if err := ReadJSONPayload(in, 4096, &req); err != nil {
		return err
	}
	req.ID = strings.TrimSpace(req.ID)
	sqlStmt, args, isSelectBool, err := BuildKillProcessSQL(session.Engine, req.ID, req.QueryOnly)
	if err != nil {
		return err
	}

	qctx, cancel := session.QueryContext(ctx, 15)
	defer cancel()

	if isSelectBool {
		var ok bool
		if err := session.DB().QueryRowContext(qctx, sqlStmt, args...).Scan(&ok); err != nil {
			return session.WrapError(err)
		}
		return WriteJSONText(body, KillProcessResponse{
			OK:        ok,
			ID:        req.ID,
			QueryOnly: req.QueryOnly,
		})
	}

	if _, err := session.DB().ExecContext(qctx, sqlStmt, args...); err != nil {
		return session.WrapError(err)
	}
	return WriteJSONText(body, KillProcessResponse{
		OK:        true,
		ID:        req.ID,
		QueryOnly: req.QueryOnly,
	})
}

func BuildKillProcessSQL(engine Engine, id string, queryOnly bool) (sqlStmt string, args []any, isSelectBool bool, err error) {
	id = strings.TrimSpace(id)
	switch engine {
	case EngineMySQL, EngineMariaDB:
		if !strictPositiveIntID.MatchString(id) {
			return "", nil, false, Reject(ErrInvalid)
		}
		if _, err := strconv.ParseUint(id, 10, 64); err != nil {
			return "", nil, false, Reject(ErrInvalid)
		}
		if queryOnly {
			return "KILL QUERY " + id, nil, false, nil
		}
		return "KILL " + id, nil, false, nil

	case EnginePostgres, EngineKingbase:
		if !strictPositiveIntID.MatchString(id) {
			return "", nil, false, Reject(ErrInvalid)
		}
		pid, err := strconv.ParseInt(id, 10, 32)
		if err != nil || pid <= 0 {
			return "", nil, false, Reject(ErrInvalid)
		}
		if queryOnly {
			return "SELECT pg_catalog.pg_cancel_backend($1)", []any{int32(pid)}, true, nil
		}
		return "SELECT pg_catalog.pg_terminate_backend($1)", []any{int32(pid)}, true, nil

	case EngineSQLServer:
		if !strictPositiveIntID.MatchString(id) {
			return "", nil, false, Reject(ErrInvalid)
		}
		if _, err := strconv.ParseInt(id, 10, 32); err != nil {
			return "", nil, false, Reject(ErrInvalid)
		}
		return "KILL " + id, nil, false, nil

	case EngineOracle:
		if !strictOracleSidSer.MatchString(id) {
			return "", nil, false, Reject(ErrInvalid)
		}
		if queryOnly {
			return "ALTER SYSTEM CANCEL SQL '" + id + "'", nil, false, nil
		}
		return "ALTER SYSTEM KILL SESSION '" + id + "' IMMEDIATE", nil, false, nil

	case EngineDM:
		if strictOracleSidSer.MatchString(id) {
			return "ALTER SYSTEM KILL SESSION '" + id + "' IMMEDIATE", nil, false, nil
		}
		if strictPositiveIntID.MatchString(id) {
			if _, err := strconv.ParseInt(id, 10, 64); err != nil {
				return "", nil, false, Reject(ErrInvalid)
			}
			return "SP_CLOSE_SESSION(" + id + ")", nil, false, nil
		}
		return "", nil, false, Reject(ErrInvalid)

	default:
		return "", nil, false, Reject(ErrInvalid)
	}
}
