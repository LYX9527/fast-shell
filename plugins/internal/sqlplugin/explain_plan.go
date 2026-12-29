package sqlplugin

import (
	"context"
	"database/sql"
	"fmt"
	"strconv"
	"strings"
	"time"
)

type ExplainQueryRequest struct {
	Database string `json:"database"`
	SQL      string `json:"sql"`
}

type ExplainPlanNode struct {
	ID         string            `json:"id"`
	Operation  string            `json:"operation"`
	ObjectName string            `json:"objectName"`
	ScanType   string            `json:"scanType"`
	Rows       int64             `json:"rows"`
	Cost       float64           `json:"cost"`
	Filtered   float64           `json:"filtered"`
	IsHotspot  bool              `json:"isHotspot"`
	Extra      string            `json:"extra"`
	Suggestion string            `json:"suggestion"`
	Children   []ExplainPlanNode `json:"children"`
}

type ExplainQueryResponse struct {
	Dialect          string            `json:"dialect"`
	RawText          string            `json:"rawText"`
	TotalCost        float64           `json:"totalCost"`
	HasFullTableScan bool              `json:"hasFullTableScan"`
	Warnings         []string          `json:"warnings"`
	Nodes            []ExplainPlanNode `json:"nodes"`
}

func handleExplainQuery(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	var req ExplainQueryRequest
	if err := ReadJSONPayload(in, CellMax, &req); err != nil {
		return err
	}
	sqlText := strings.TrimSpace(req.SQL)
	if sqlText == "" {
		return Reject(ErrInvalid)
	}

	qctx, cancel := session.QueryContext(ctx, 30)
	defer cancel()

	var (
		resp ExplainQueryResponse
		err  error
	)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		resp, err = explainMySQLFamily(qctx, session, sqlText)
	case EnginePostgres, EngineKingbase:
		resp, err = explainPostgresFamily(qctx, session, sqlText)
	case EngineSQLServer:
		resp, err = explainSQLServer(qctx, session, sqlText)
	case EngineOracle:
		resp, err = explainOracle(qctx, session, sqlText)
	case EngineDM:
		resp, err = explainDM(qctx, session, sqlText)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return err
	}

	resp.Dialect = string(session.Engine)
	if resp.Warnings == nil {
		resp.Warnings = []string{}
	}
	if resp.Nodes == nil {
		resp.Nodes = []ExplainPlanNode{}
	}
	markExplainHotspots(&resp)
	return WriteJSONText(body, resp)
}

func markExplainHotspots(resp *ExplainQueryResponse) {
	var maxCost float64
	var walkMax func(nodes []ExplainPlanNode)
	walkMax = func(nodes []ExplainPlanNode) {
		for i := range nodes {
			if nodes[i].Children == nil {
				nodes[i].Children = []ExplainPlanNode{}
			}
			if nodes[i].Cost > maxCost {
				maxCost = nodes[i].Cost
			}
			walkMax(nodes[i].Children)
		}
	}
	walkMax(resp.Nodes)
	if resp.TotalCost <= 0 && maxCost > 0 {
		resp.TotalCost = maxCost
	}

	var mark func(nodes []ExplainPlanNode)
	mark = func(nodes []ExplainPlanNode) {
		for i := range nodes {
			st := strings.ToUpper(nodes[i].ScanType)
			op := strings.ToUpper(nodes[i].Operation)
			isFull := st == "ALL" || st == "SEQ SCAN" || st == "FULL" || st == "TABLE SCAN" ||
				strings.Contains(op, "SEQ SCAN") || strings.Contains(op, "TABLE ACCESS FULL") ||
				strings.Contains(op, "TABLE SCAN") || strings.Contains(op, "CSCN2")
			if isFull {
				resp.HasFullTableScan = true
				if nodes[i].Rows >= 100 || resp.TotalCost == 0 {
					nodes[i].IsHotspot = true
				}
			}
			if resp.TotalCost > 0 && nodes[i].Cost >= 0.45*resp.TotalCost && len(nodes[i].Children) == 0 {
				nodes[i].IsHotspot = true
			}
			mark(nodes[i].Children)
		}
	}
	mark(resp.Nodes)
}

// ============================================================================
// 1. MySQL / MariaDB: EXPLAIN FORMAT=JSON with Tabular EXPLAIN Fallback
// ============================================================================

func explainMySQLFamily(ctx context.Context, session *Session, sqlText string) (ExplainQueryResponse, error) {
	cleanSQL := strings.TrimRight(sqlText, "; \t\r\n")
	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return ExplainQueryResponse{}, Reject(ErrLaneClosed)
	}

	// 1. Attempt EXPLAIN FORMAT=JSON
	var jsonRaw string
	if err := runner.QueryRowContext(ctx, "EXPLAIN FORMAT=JSON "+cleanSQL).Scan(&jsonRaw); err == nil && strings.TrimSpace(jsonRaw) != "" {
		if parsed, pErr := parseMySQLExplainJSON(string(session.Engine), jsonRaw); pErr == nil && len(parsed.Nodes) > 0 {
			return parsed, nil
		}
	}

	// 2. Fallback to tabular EXPLAIN
	rows, err := runner.QueryContext(ctx, "EXPLAIN "+cleanSQL)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer rows.Close()

	cols, err := rows.Columns()
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	rawVals := make([]any, len(cols))
	ptrs := make([]any, len(cols))
	for i := range rawVals {
		ptrs[i] = &rawVals[i]
	}

	var rawLines []string
	rawLines = append(rawLines, strings.Join(cols, "\t"))
	var nodes []ExplainPlanNode
	var warnings []string
	hasFull := false
	idx := 0

	for rows.Next() {
		idx++
		for i := range rawVals {
			rawVals[i] = nil
		}
		if err := rows.Scan(ptrs...); err != nil {
			return ExplainQueryResponse{}, session.WrapError(err)
		}
		colMap := make(map[string]string, len(cols))
		lineParts := make([]string, len(cols))
		for i, c := range cols {
			v := ""
			if rawVals[i] != nil {
				v = formatScalarString(rawVals[i])
			}
			colMap[strings.ToLower(c)] = v
			lineParts[i] = v
		}
		rawLines = append(rawLines, strings.Join(lineParts, "\t"))

		id := colMap["id"]
		if id == "" {
			id = strconv.Itoa(idx)
		} else {
			id = fmt.Sprintf("%s.%d", id, idx)
		}
		selType := nonEmptyOr(colMap["select_type"], "SIMPLE")
		tbl := colMap["table"]
		accessType := colMap["type"]
		keyUsed := colMap["key"]
		possibleKeys := colMap["possible_keys"]
		rowEst, _ := strconv.ParseInt(strings.TrimSpace(colMap["rows"]), 10, 64)
		filtered, _ := strconv.ParseFloat(strings.TrimSpace(colMap["filtered"]), 64)
		if filtered == 0 {
			filtered = 100.0
		}
		extra := colMap["extra"]
		var extraParts []string
		if keyUsed != "" {
			extraParts = append(extraParts, "key="+keyUsed)
		} else if possibleKeys != "" {
			extraParts = append(extraParts, "possible_keys="+possibleKeys)
		}
		if extra != "" {
			extraParts = append(extraParts, extra)
		}

		var suggestion string
		if strings.EqualFold(accessType, "ALL") {
			hasFull = true
			suggestion = fmt.Sprintf("Full table scan on %q; add an index covering WHERE/JOIN columns.", tbl)
			warnings = append(warnings, fmt.Sprintf("Full table scan (type=ALL) on table %q (~%d rows)", tbl, rowEst))
		} else if strings.EqualFold(accessType, "index") {
			suggestion = fmt.Sprintf("Full index scan on %q (%s); consider a more selective leading index column.", tbl, keyUsed)
		}
		if strings.Contains(strings.ToLower(extra), "using filesort") {
			warnings = append(warnings, fmt.Sprintf("Using filesort on %q", tbl))
			if suggestion == "" {
				suggestion = "Query triggers external/memory filesort; consider aligning ORDER BY with index column order."
			}
		}
		if strings.Contains(strings.ToLower(extra), "using temporary") {
			warnings = append(warnings, fmt.Sprintf("Using temporary table on %q", tbl))
			if suggestion == "" {
				suggestion = "Query materializes an intermediate temporary table for GROUP BY / DISTINCT."
			}
		}

		nodes = append(nodes, ExplainPlanNode{
			ID:         id,
			Operation:  selType + " (" + nonEmptyOr(accessType, "SCAN") + ")",
			ObjectName: tbl,
			ScanType:   accessType,
			Rows:       rowEst,
			Cost:       0,
			Filtered:   filtered,
			IsHotspot:  strings.EqualFold(accessType, "ALL"),
			Extra:      strings.Join(extraParts, "; "),
			Suggestion: suggestion,
			Children:   []ExplainPlanNode{},
		})
	}
	if err := rows.Err(); err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}

	return ExplainQueryResponse{
		Dialect:          string(session.Engine),
		RawText:          strings.Join(rawLines, "\n"),
		HasFullTableScan: hasFull,
		Warnings:         warnings,
		Nodes:            nodes,
	}, nil
}

// ============================================================================
// 2. PostgreSQL / Kingbase: EXPLAIN (FORMAT JSON)
// ============================================================================

func explainPostgresFamily(ctx context.Context, session *Session, sqlText string) (ExplainQueryResponse, error) {
	cleanSQL := strings.TrimRight(sqlText, "; \t\r\n")
	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return ExplainQueryResponse{}, Reject(ErrLaneClosed)
	}

	rows, err := runner.QueryContext(ctx, "EXPLAIN (FORMAT JSON) "+cleanSQL)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer rows.Close()

	var buf strings.Builder
	for rows.Next() {
		var chunk string
		if err := rows.Scan(&chunk); err != nil {
			return ExplainQueryResponse{}, session.WrapError(err)
		}
		buf.WriteString(chunk)
	}
	if err := rows.Err(); err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}

	return parsePostgresExplainJSON(string(session.Engine), buf.String())
}

// ============================================================================
// 3. SQL Server: Isolated Connection SET SHOWPLAN_ALL ON / SET SHOWPLAN_TEXT ON
// ============================================================================

func explainSQLServer(ctx context.Context, session *Session, sqlText string) (ExplainQueryResponse, error) {
	conn, err := session.DB().Conn(ctx)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer conn.Close()

	// Try SET SHOWPLAN_ALL ON first for structured NodeId / Parent / EstimateRows / TotalSubtreeCost
	if _, err := conn.ExecContext(ctx, "SET SHOWPLAN_ALL ON"); err == nil {
		defer func() {
			resetCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			_, _ = conn.ExecContext(resetCtx, "SET SHOWPLAN_ALL OFF")
			cancel()
		}()

		rows, qErr := conn.QueryContext(ctx, sqlText)
		if qErr != nil {
			return ExplainQueryResponse{}, session.WrapError(qErr)
		}
		defer rows.Close()

		return parseMSSQLShowplanAllRows(rows, session)
	}

	// Fallback to SET SHOWPLAN_TEXT ON
	if _, err := conn.ExecContext(ctx, "SET SHOWPLAN_TEXT ON"); err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer func() {
		resetCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_, _ = conn.ExecContext(resetCtx, "SET SHOWPLAN_TEXT OFF")
		cancel()
	}()

	rows, err := conn.QueryContext(ctx, sqlText)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer rows.Close()

	var lines []string
	for {
		for rows.Next() {
			var line sql.NullString
			if rows.Scan(&line) == nil && line.Valid {
				lines = append(lines, line.String)
			}
		}
		if !rows.NextResultSet() {
			break
		}
	}

	resp := ExplainQueryResponse{
		Dialect:  string(EngineSQLServer),
		RawText:  strings.Join(lines, "\n"),
		Warnings: []string{},
		Nodes:    []ExplainPlanNode{},
	}
	for i, l := range lines {
		trimmed := strings.TrimSpace(strings.TrimLeft(l, " |-"))
		if trimmed == "" {
			continue
		}
		isScan := strings.Contains(trimmed, "Table Scan") || strings.Contains(trimmed, "Clustered Index Scan")
		var obj string
		if m := mssqlObjectRegex.FindStringSubmatch(trimmed); len(m) == 2 {
			obj = m[1]
		}
		var suggestion string
		if isScan {
			resp.HasFullTableScan = true
			resp.Warnings = append(resp.Warnings, "Full scan operator: "+trimmed)
			suggestion = "Scan reads full table/clustered index; consider adding a nonclustered covering index."
		}
		resp.Nodes = append(resp.Nodes, ExplainPlanNode{
			ID:         strconv.Itoa(i + 1),
			Operation:  trimmed,
			ObjectName: obj,
			ScanType:   "SHOWPLAN",
			Filtered:   100,
			IsHotspot:  isScan,
			Suggestion: suggestion,
			Children:   []ExplainPlanNode{},
		})
	}
	return resp, nil
}

// ============================================================================
// 4. Oracle & Dameng (DM): EXPLAIN PLAN FOR + DBMS_XPLAN.DISPLAY / PLAN_TABLE
// ============================================================================

func explainOracle(ctx context.Context, session *Session, sqlText string) (ExplainQueryResponse, error) {
	cleanSQL := strings.TrimRight(sqlText, "; \t\r\n")
	conn, err := session.DB().Conn(ctx)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer conn.Close()

	stmtID := fmt.Sprintf("FS_%d", time.Now().UnixNano()%1_000_000_000)
	if _, err := conn.ExecContext(ctx, "EXPLAIN PLAN SET STATEMENT_ID = '"+stmtID+"' FOR "+cleanSQL); err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer func() {
		cctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_, _ = conn.ExecContext(cctx, "DELETE FROM PLAN_TABLE WHERE STATEMENT_ID = :1", stmtID)
		cancel()
	}()

	var rawLines []string
	if xRows, err := conn.QueryContext(ctx, "SELECT PLAN_TABLE_OUTPUT FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, :1, 'TYPICAL'))", stmtID); err == nil {
		for xRows.Next() {
			var line sql.NullString
			if xRows.Scan(&line) == nil && line.Valid {
				rawLines = append(rawLines, line.String)
			}
		}
		xRows.Close()
	}

	return buildOraclePlanTableTree(ctx, conn, session, stmtID, strings.Join(rawLines, "\n"))
}

func explainDM(ctx context.Context, session *Session, sqlText string) (ExplainQueryResponse, error) {
	cleanSQL := strings.TrimRight(sqlText, "; \t\r\n")
	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return ExplainQueryResponse{}, Reject(ErrLaneClosed)
	}

	// DM8 supports direct "EXPLAIN <sql>" returning plan text lines natively
	if rows, err := runner.QueryContext(ctx, "EXPLAIN "+cleanSQL); err == nil {
		defer rows.Close()
		var lines []string
		var nodes []ExplainPlanNode
		var warnings []string
		hasFull := false
		idx := 0
		for rows.Next() {
			var line sql.NullString
			if rows.Scan(&line) == nil && line.Valid {
				lines = append(lines, line.String)
				trimmed := strings.TrimSpace(line.String)
				if trimmed == "" {
					continue
				}
				idx++
				isFull := strings.Contains(trimmed, "CSCN2") || strings.Contains(strings.ToUpper(trimmed), "TABLE ACCESS FULL")
				var suggestion string
				if isFull {
					hasFull = true
					warnings = append(warnings, "Full cluster/table scan (CSCN2): "+trimmed)
					suggestion = "Full cluster index scan (CSCN2) detected; consider adding a secondary index."
				}
				nodes = append(nodes, ExplainPlanNode{
					ID:         strconv.Itoa(idx),
					Operation:  trimmed,
					ScanType:   "DM_PLAN",
					Filtered:   100,
					IsHotspot:  isFull,
					Suggestion: suggestion,
					Children:   []ExplainPlanNode{},
				})
			}
		}
		if len(lines) > 0 {
			return ExplainQueryResponse{
				Dialect:          string(EngineDM),
				RawText:          strings.Join(lines, "\n"),
				HasFullTableScan: hasFull,
				Warnings:         warnings,
				Nodes:            nodes,
			}, nil
		}
	}

	// Fallback to Oracle-compatible EXPLAIN PLAN FOR + PLAN_TABLE
	conn, err := session.DB().Conn(ctx)
	if err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer conn.Close()

	stmtID := fmt.Sprintf("FS_%d", time.Now().UnixNano()%1_000_000_000)
	if _, err := conn.ExecContext(ctx, "EXPLAIN PLAN SET STATEMENT_ID = '"+stmtID+"' FOR "+cleanSQL); err != nil {
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	return buildOraclePlanTableTree(ctx, conn, session, stmtID, "")
}
