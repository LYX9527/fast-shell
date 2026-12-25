package sqlplugin

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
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

func parseMySQLExplainJSON(dialect string, rawJSON string) (ExplainQueryResponse, error) {
	var doc map[string]any
	dec := json.NewDecoder(strings.NewReader(rawJSON))
	dec.UseNumber()
	if err := dec.Decode(&doc); err != nil {
		return ExplainQueryResponse{}, err
	}
	qb, ok := doc["query_block"].(map[string]any)
	if !ok {
		return ExplainQueryResponse{}, fmt.Errorf("missing query_block")
	}

	resp := ExplainQueryResponse{
		Dialect:   dialect,
		RawText:   prettyFormatJSON(rawJSON),
		TotalCost: extractMySQLCost(qb),
		Warnings:  []string{},
		Nodes:     []ExplainPlanNode{},
	}
	seq := 0
	nodes := extractMySQLPlanNodes(qb, &seq, &resp)
	resp.Nodes = nodes
	return resp, nil
}

func extractMySQLCost(m map[string]any) float64 {
	if ci, ok := m["cost_info"].(map[string]any); ok {
		for _, k := range []string{"query_cost", "prefix_cost", "read_cost"} {
			if v := parseAnyFloat(ci[k]); v > 0 {
				if k == "read_cost" {
					v += parseAnyFloat(ci["eval_cost"])
				}
				return round2(v)
			}
		}
	}
	return 0
}

func extractMySQLPlanNodes(m map[string]any, seq *int, resp *ExplainQueryResponse) []ExplainPlanNode {
	var out []ExplainPlanNode

	// Wrapper operations (ordering_operation, grouping_operation, duplicates_removal, materialization)
	for _, opKey := range []string{"ordering_operation", "grouping_operation", "duplicates_removal"} {
		if sub, ok := m[opKey].(map[string]any); ok {
			*seq++
			id := strconv.Itoa(*seq)
			usingFilesort, _ := sub["using_filesort"].(bool)
			usingTemp, _ := sub["using_temporary_table"].(bool)
			var extras []string
			var suggestion string
			if usingFilesort {
				extras = append(extras, "using_filesort=true")
				resp.Warnings = append(resp.Warnings, opKey+" uses filesort")
				suggestion = "Consider adding a composite index matching the ORDER BY / GROUP BY columns."
			}
			if usingTemp {
				extras = append(extras, "using_temporary_table=true")
				resp.Warnings = append(resp.Warnings, opKey+" creates a temporary table")
			}
			children := extractMySQLPlanNodes(sub, seq, resp)
			out = append(out, ExplainPlanNode{
				ID:         id,
				Operation:  strings.ToUpper(strings.ReplaceAll(opKey, "_", " ")),
				ScanType:   "OPERATION",
				Cost:       extractMySQLCost(sub),
				Filtered:   100,
				IsHotspot:  usingFilesort || usingTemp,
				Extra:      strings.Join(extras, "; "),
				Suggestion: suggestion,
				Children:   children,
			})
			return out
		}
	}

	if nl, ok := m["nested_loop"].([]any); ok {
		for _, item := range nl {
			if elemMap, ok := item.(map[string]any); ok {
				out = append(out, extractMySQLPlanNodes(elemMap, seq, resp)...)
			}
		}
	}

	if tblMap, ok := m["table"].(map[string]any); ok {
		*seq++
		id := strconv.Itoa(*seq)
		tblName, _ := tblMap["table_name"].(string)
		accessType, _ := tblMap["access_type"].(string)
		keyUsed, _ := tblMap["key"].(string)
		rows := parseAnyInt64(tblMap["rows_examined_per_scan"])
		if rows == 0 {
			rows = parseAnyInt64(tblMap["rows"])
		}
		filtered := parseAnyFloat(tblMap["filtered"])
		if filtered == 0 {
			filtered = 100
		}
		cost := extractMySQLCost(tblMap)
		cond, _ := tblMap["attached_condition"].(string)

		var extras []string
		if keyUsed != "" {
			extras = append(extras, "key="+keyUsed)
		}
		if cond != "" {
			extras = append(extras, "cond="+cond)
		}

		var suggestion string
		if strings.EqualFold(accessType, "ALL") {
			resp.HasFullTableScan = true
			resp.Warnings = append(resp.Warnings, fmt.Sprintf("Full table scan (ALL) on %q (~%d rows)", tblName, rows))
			suggestion = fmt.Sprintf("Full table scan on %q; add an index for predicates (%s).", tblName, nonEmptyOr(cond, "WHERE/JOIN"))
		}

		var children []ExplainPlanNode
		if mat, ok := tblMap["materialized_from_subquery"].(map[string]any); ok {
			if subQB, ok := mat["query_block"].(map[string]any); ok {
				children = extractMySQLPlanNodes(subQB, seq, resp)
			}
		}
		if children == nil {
			children = []ExplainPlanNode{}
		}

		out = append(out, ExplainPlanNode{
			ID:         id,
			Operation:  "TABLE SCAN (" + nonEmptyOr(accessType, "SCAN") + ")",
			ObjectName: tblName,
			ScanType:   accessType,
			Rows:       rows,
			Cost:       cost,
			Filtered:   round2(filtered),
			IsHotspot:  strings.EqualFold(accessType, "ALL"),
			Extra:      strings.Join(extras, "; "),
			Suggestion: suggestion,
			Children:   children,
		})
	}

	if ur, ok := m["union_result"].(map[string]any); ok {
		*seq++
		id := strconv.Itoa(*seq)
		var children []ExplainPlanNode
		if specs, ok := ur["query_specifications"].([]any); ok {
			for _, sp := range specs {
				if spMap, ok := sp.(map[string]any); ok {
					if subQB, ok := spMap["query_block"].(map[string]any); ok {
						children = append(children, extractMySQLPlanNodes(subQB, seq, resp)...)
					}
				}
			}
		}
		if children == nil {
			children = []ExplainPlanNode{}
		}
		out = append(out, ExplainPlanNode{
			ID:        id,
			Operation: "UNION RESULT",
			ScanType:  "UNION",
			Filtered:  100,
			Children:  children,
		})
	}

	return out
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

func parsePostgresExplainJSON(dialect string, rawJSON string) (ExplainQueryResponse, error) {
	var arr []map[string]any
	dec := json.NewDecoder(strings.NewReader(rawJSON))
	dec.UseNumber()
	if err := dec.Decode(&arr); err != nil || len(arr) == 0 {
		return ExplainQueryResponse{}, RejectSQL(ErrQuery, "", 0, "failed to parse PostgreSQL EXPLAIN JSON")
	}
	rootPlan, ok := arr[0]["Plan"].(map[string]any)
	if !ok {
		return ExplainQueryResponse{}, RejectSQL(ErrQuery, "", 0, "missing Plan root in PostgreSQL EXPLAIN JSON")
	}

	resp := ExplainQueryResponse{
		Dialect:  dialect,
		RawText:  prettyFormatJSON(rawJSON),
		Warnings: []string{},
	}
	seq := 0
	rootNode := convertPostgresPlanNode(rootPlan, &seq, &resp)
	resp.TotalCost = rootNode.Cost
	resp.Nodes = []ExplainPlanNode{rootNode}
	return resp, nil
}

func convertPostgresPlanNode(p map[string]any, seq *int, resp *ExplainQueryResponse) ExplainPlanNode {
	*seq++
	id := strconv.Itoa(*seq)
	nodeType, _ := p["Node Type"].(string)
	relName, _ := p["Relation Name"].(string)
	idxName, _ := p["Index Name"].(string)
	schema, _ := p["Schema"].(string)
	if schema != "" && relName != "" && schema != "public" {
		relName = schema + "." + relName
	}
	objName := relName
	if objName == "" {
		objName = idxName
	}

	totalCost := round2(parseAnyFloat(p["Total Cost"]))
	planRows := parseAnyInt64(p["Plan Rows"])
	filter, _ := p["Filter"].(string)
	indexCond, _ := p["Index Cond"].(string)
	hashCond, _ := p["Hash Cond"].(string)
	sortKey := ""
	if sk, ok := p["Sort Key"].([]any); ok {
		parts := make([]string, 0, len(sk))
		for _, item := range sk {
			parts = append(parts, fmt.Sprintf("%v", item))
		}
		sortKey = strings.Join(parts, ", ")
	}

	var extras []string
	if idxName != "" && relName != "" {
		extras = append(extras, "index="+idxName)
	}
	if indexCond != "" {
		extras = append(extras, "index_cond="+indexCond)
	}
	if filter != "" {
		extras = append(extras, "filter="+filter)
	}
	if hashCond != "" {
		extras = append(extras, "hash_cond="+hashCond)
	}
	if sortKey != "" {
		extras = append(extras, "sort_key="+sortKey)
	}

	var suggestion string
	if strings.EqualFold(nodeType, "Seq Scan") {
		resp.HasFullTableScan = true
		resp.Warnings = append(resp.Warnings, fmt.Sprintf("Seq Scan on %q (~%d rows, cost %.2f)", objName, planRows, totalCost))
		if filter != "" {
			suggestion = fmt.Sprintf("Sequential scan with filter %s; consider creating a B-Tree/GIN index on %q.", filter, objName)
		} else {
			suggestion = fmt.Sprintf("Sequential scan reads entire relation %q.", objName)
		}
	}

	var children []ExplainPlanNode
	if subPlans, ok := p["Plans"].([]any); ok {
		for _, sp := range subPlans {
			if spMap, ok := sp.(map[string]any); ok {
				children = append(children, convertPostgresPlanNode(spMap, seq, resp))
			}
		}
	}
	if children == nil {
		children = []ExplainPlanNode{}
	}

	return ExplainPlanNode{
		ID:         id,
		Operation:  nodeType,
		ObjectName: objName,
		ScanType:   nodeType,
		Rows:       planRows,
		Cost:       totalCost,
		Filtered:   100,
		IsHotspot:  strings.EqualFold(nodeType, "Seq Scan") && planRows >= 100,
		Extra:      strings.Join(extras, "; "),
		Suggestion: suggestion,
		Children:   children,
	}
}

// ============================================================================
// 3. SQL Server: Isolated Connection SET SHOWPLAN_ALL ON / SET SHOWPLAN_TEXT ON
// ============================================================================

var mssqlObjectRegex = regexp.MustCompile(`OBJECT:\(([^)]+)\)`)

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

func parseMSSQLShowplanAllRows(rows *sql.Rows, session *Session) (ExplainQueryResponse, error) {
	type rawNode struct {
		nodeID   int
		parentID int
		node     ExplainPlanNode
	}

	var allRaw []rawNode
	var rawLines []string
	var warnings []string
	hasFull := false
	var totalCost float64

	for {
		cols, err := rows.Columns()
		if err != nil {
			break
		}
		if len(cols) > 0 {
			vals := make([]any, len(cols))
			ptrs := make([]any, len(cols))
			for i := range vals {
				ptrs[i] = &vals[i]
			}
			for rows.Next() {
				for i := range vals {
					vals[i] = nil
				}
				if err := rows.Scan(ptrs...); err != nil {
					return ExplainQueryResponse{}, session.WrapError(err)
				}
				m := make(map[string]string, len(cols))
				for i, c := range cols {
					if vals[i] != nil {
						m[strings.ToLower(c)] = formatScalarString(vals[i])
					}
				}
				stmtText := m["stmttext"]
				if stmtText != "" {
					rawLines = append(rawLines, stmtText)
				}
				nid, _ := strconv.Atoi(strings.TrimSpace(m["nodeid"]))
				pid, _ := strconv.Atoi(strings.TrimSpace(m["parent"]))
				physOp := m["physicalop"]
				logOp := m["logicalop"]
				arg := m["argument"]
				estRows := int64(math.Round(parseAnyFloat(m["estimaterows"])))
				cost := round2(parseAnyFloat(m["totalsubtreecost"]))
				if cost > totalCost {
					totalCost = cost
				}
				opLabel := strings.TrimSpace(physOp)
				if opLabel == "" {
					opLabel = strings.TrimSpace(stmtText)
				} else if logOp != "" && !strings.EqualFold(physOp, logOp) {
					opLabel = physOp + " (" + logOp + ")"
				}
				var objName string
				if match := mssqlObjectRegex.FindStringSubmatch(arg); len(match) == 2 {
					objName = match[1]
				}
				isFull := strings.EqualFold(physOp, "Table Scan") ||
					(strings.EqualFold(physOp, "Clustered Index Scan") && !strings.Contains(strings.ToUpper(arg), "SEEK"))
				var suggestion string
				if isFull {
					hasFull = true
					warnings = append(warnings, fmt.Sprintf("%s on %s (~%d rows)", physOp, nonEmptyOr(objName, "table"), estRows))
					suggestion = "Full table/clustered index scan detected; consider an index supporting seek predicates."
				}
				if w := strings.TrimSpace(m["warnings"]); w != "" {
					warnings = append(warnings, w)
				}

				allRaw = append(allRaw, rawNode{
					nodeID:   nid,
					parentID: pid,
					node: ExplainPlanNode{
						ID:         strconv.Itoa(len(allRaw) + 1),
						Operation:  opLabel,
						ObjectName: objName,
						ScanType:   nonEmptyOr(physOp, "BATCH"),
						Rows:       estRows,
						Cost:       cost,
						Filtered:   100,
						IsHotspot:  isFull,
						Extra:      arg,
						Suggestion: suggestion,
						Children:   []ExplainPlanNode{},
					},
				})
			}
		}
		if !rows.NextResultSet() {
			break
		}
	}

	// Build parent-child tree by nodeID/parentID
	byID := make(map[int]*ExplainPlanNode, len(allRaw))
	childrenOf := make(map[int][]int)
	var roots []int
	for i := range allRaw {
		id := allRaw[i].nodeID
		p := allRaw[i].parentID
		if id > 0 {
			cp := allRaw[i].node
			cp.ID = strconv.Itoa(id)
			byID[id] = &cp
			if p > 0 && p != id {
				childrenOf[p] = append(childrenOf[p], id)
			} else {
				roots = append(roots, id)
			}
		}
	}

	var attach func(id int) ExplainPlanNode
	attach = func(id int) ExplainPlanNode {
		n := *byID[id]
		for _, cid := range childrenOf[id] {
			if _, ok := byID[cid]; ok {
				n.Children = append(n.Children, attach(cid))
			}
		}
		return n
	}

	var tree []ExplainPlanNode
	if len(byID) > 0 && len(roots) > 0 {
		for _, rid := range roots {
			tree = append(tree, attach(rid))
		}
	} else {
		for _, r := range allRaw {
			tree = append(tree, r.node)
		}
	}

	return ExplainQueryResponse{
		Dialect:          string(EngineSQLServer),
		RawText:          strings.Join(rawLines, "\n"),
		TotalCost:        totalCost,
		HasFullTableScan: hasFull,
		Warnings:         warnings,
		Nodes:            tree,
	}, nil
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

func buildOraclePlanTableTree(ctx context.Context, conn *sql.Conn, session *Session, stmtID string, xplanText string) (ExplainQueryResponse, error) {
	q := session.Engine.RebindPlaceholders(`
		SELECT ID, COALESCE(PARENT_ID, -1), COALESCE(OPERATION, ''), COALESCE(OPTIONS, ''),
		       COALESCE(OBJECT_NAME, ''), COALESCE(CARDINALITY, 0), COALESCE(COST, 0),
		       COALESCE(ACCESS_PREDICATES, ''), COALESCE(FILTER_PREDICATES, '')
		FROM PLAN_TABLE
		WHERE STATEMENT_ID = ?
		ORDER BY ID`)
	rows, err := conn.QueryContext(ctx, q, stmtID)
	if err != nil {
		if xplanText != "" {
			return ExplainQueryResponse{
				Dialect:  string(session.Engine),
				RawText:  xplanText,
				Warnings: []string{},
				Nodes:    []ExplainPlanNode{},
			}, nil
		}
		return ExplainQueryResponse{}, session.WrapError(err)
	}
	defer rows.Close()

	byID := make(map[int]*ExplainPlanNode)
	childrenOf := make(map[int][]int)
	var roots []int
	var warnings []string
	var fallbackLines []string
	hasFull := false
	var totalCost float64

	for rows.Next() {
		var id, parentID int
		var op, opts, obj, accessPred, filterPred string
		var card int64
		var cost float64
		if err := rows.Scan(&id, &parentID, &op, &opts, &obj, &card, &cost, &accessPred, &filterPred); err != nil {
			continue
		}
		fullOp := strings.TrimSpace(op + " " + opts)
		if cost > totalCost {
			totalCost = cost
		}
		isFull := strings.EqualFold(op, "TABLE ACCESS") && strings.EqualFold(opts, "FULL")
		var extras []string
		if accessPred != "" {
			extras = append(extras, "access="+accessPred)
		}
		if filterPred != "" {
			extras = append(extras, "filter="+filterPred)
		}
		var suggestion string
		if isFull {
			hasFull = true
			warnings = append(warnings, fmt.Sprintf("TABLE ACCESS FULL on %q (~%d rows, cost %.0f)", obj, card, cost))
			suggestion = fmt.Sprintf("Full table scan on %q; consider indexing filter predicates.", obj)
		}
		fallbackLines = append(fallbackLines, fmt.Sprintf("%2d | %-28s | %-20s | rows=%d | cost=%.0f", id, fullOp, obj, card, cost))

		byID[id] = &ExplainPlanNode{
			ID:         strconv.Itoa(id),
			Operation:  fullOp,
			ObjectName: obj,
			ScanType:   nonEmptyOr(opts, op),
			Rows:       card,
			Cost:       cost,
			Filtered:   100,
			IsHotspot:  isFull,
			Extra:      strings.Join(extras, "; "),
			Suggestion: suggestion,
			Children:   []ExplainPlanNode{},
		}
		if parentID >= 0 && parentID != id {
			childrenOf[parentID] = append(childrenOf[parentID], id)
		} else {
			roots = append(roots, id)
		}
	}

	var attach func(id int) ExplainPlanNode
	attach = func(id int) ExplainPlanNode {
		n := *byID[id]
		for _, cid := range childrenOf[id] {
			if _, ok := byID[cid]; ok {
				n.Children = append(n.Children, attach(cid))
			}
		}
		return n
	}

	var tree []ExplainPlanNode
	for _, rid := range roots {
		if _, ok := byID[rid]; ok {
			tree = append(tree, attach(rid))
		}
	}
	if xplanText == "" {
		xplanText = strings.Join(fallbackLines, "\n")
	}

	return ExplainQueryResponse{
		Dialect:          string(session.Engine),
		RawText:          xplanText,
		TotalCost:        totalCost,
		HasFullTableScan: hasFull,
		Warnings:         warnings,
		Nodes:            tree,
	}, nil
}

func parseAnyFloat(v any) float64 {
	switch x := v.(type) {
	case nil:
		return 0
	case float64:
		return x
	case json.Number:
		f, _ := x.Float64()
		return f
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(x), 64)
		return f
	case int64:
		return float64(x)
	case int:
		return float64(x)
	default:
		f, _ := strconv.ParseFloat(strings.TrimSpace(fmt.Sprintf("%v", v)), 64)
		return f
	}
}

func parseAnyInt64(v any) int64 {
	switch x := v.(type) {
	case nil:
		return 0
	case int64:
		return x
	case json.Number:
		if i, err := x.Int64(); err == nil {
			return i
		}
		f, _ := x.Float64()
		return int64(math.Round(f))
	case float64:
		return int64(math.Round(x))
	case string:
		if i, err := strconv.ParseInt(strings.TrimSpace(x), 10, 64); err == nil {
			return i
		}
		f, _ := strconv.ParseFloat(strings.TrimSpace(x), 64)
		return int64(math.Round(f))
	default:
		return 0
	}
}

func round2(f float64) float64 {
	return math.Round(f*100) / 100
}

func prettyFormatJSON(raw string) string {
	var out bytes.Buffer
	if err := json.Indent(&out, []byte(strings.TrimSpace(raw)), "", "  "); err == nil {
		return out.String()
	}
	return raw
}
