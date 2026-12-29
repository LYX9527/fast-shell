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
)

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

var mssqlObjectRegex = regexp.MustCompile(`OBJECT:\(([^)]+)\)`)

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
