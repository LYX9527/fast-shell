package sqlplugin

import (
	"context"
	"database/sql"
	"regexp"
	"sort"
	"strings"
	"unicode"

	"github.com/shopspring/decimal"
)

const aiColumnCap = 80

var (
	aiSystemDBs = map[string]bool{
		"information_schema": true,
		"performance_schema": true,
		"mysql":              true,
		"sys":                true,
	}
	aiNumericTypes = map[string]bool{
		"tinyint": true, "smallint": true, "mediumint": true, "int": true, "integer": true,
		"bigint": true, "decimal": true, "numeric": true, "float": true, "double": true, "real": true,
	}
	aiTemporalTypes = map[string]bool{
		"date": true, "datetime": true, "timestamp": true,
	}
	aiNativeTypePattern = regexp.MustCompile(`^[a-z][a-z0-9_]{0,31}$`)
	aiStatusEnumPattern = regexp.MustCompile(`^enum\('[A-Za-z0-9][A-Za-z0-9_-]{0,31}'(?:,'[A-Za-z0-9][A-Za-z0-9_-]{0,31}'){0,15}\)$`)
	aiPrivateField      = regexp.MustCompile(`(?i)password|passwd|credential|secret|token|salt|hash|key|email|phone|mobile|address|ssn|identity|passport|card|account|latitude|longitude|(^|_)id($|_)`)
)

type aiCol struct {
	name                 string
	typ                  string
	comment              string
	declaredStatusValues []string
}

type aiPair struct {
	from string
	to   string
}

type aiKey struct {
	target string
	pairs  map[int]aiPair
}

func aiValidIdentifier(name string) bool {
	if strings.TrimSpace(name) == "" || EncodedSize(name) > 132 {
		return false
	}
	for _, r := range name {
		if unicode.IsControl(r) || r == '\\' || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp) {
			return false
		}
	}
	return true
}

func aiStoredColumn(extra string) bool {
	return !strings.Contains(extra, "VIRTUAL GENERATED") &&
		!strings.Contains(extra, "STORED GENERATED") &&
		!strings.Contains(extra, "INVISIBLE")
}

func aiRequireMySQLTable(session *Session, table ObjectRef) (string, error) {
	if session.Engine != EngineMySQL {
		return "", Reject(ErrInvalid)
	}
	db := session.Database()
	if !aiValidIdentifier(db) || aiSystemDBs[strings.ToLower(db)] {
		return "", Reject(ErrInvalid)
	}
	if table.Catalog != db || table.Schema != "" || !IsBaseTable(table) || !aiValidIdentifier(table.Name) {
		return "", Reject(ErrInvalid)
	}
	return db, nil
}

func WriteMySQLAISchema(ctx context.Context, session *Session, table ObjectRef, w *WireWriter) error {
	db, err := aiRequireMySQLTable(session, table)
	if err != nil {
		return err
	}
	qctx, cancel := session.QueryContext(ctx, 8)
	defer cancel()

	rows, err := session.DB().QueryContext(qctx, `
		SELECT c.COLUMN_NAME, LOWER(c.DATA_TYPE), COALESCE(c.EXTRA, ''), COALESCE(c.COLUMN_COMMENT, ''),
		       CASE WHEN LOWER(c.DATA_TYPE) = 'enum' AND OCTET_LENGTH(c.COLUMN_TYPE) <= 565
		                 AND (CAST(LOWER(c.COLUMN_NAME) AS BINARY) IN ('status', 'state')
		                      OR CAST(LOWER(RIGHT(c.COLUMN_NAME, 7)) AS BINARY) = '_status'
		                      OR CAST(LOWER(RIGHT(c.COLUMN_NAME, 6)) AS BINARY) = '_state')
		            THEN c.COLUMN_TYPE END
		FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
		  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
		 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
		 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
		WHERE c.TABLE_SCHEMA = ? AND c.TABLE_NAME = ?
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
		  AND t.TABLE_TYPE = 'BASE TABLE'
		ORDER BY c.ORDINAL_POSITION LIMIT 81`, db, table.Name, db, table.Name)
	if err != nil {
		return session.WrapError(err)
	}
	defer rows.Close()

	var colOrder []string
	cols := make(map[string]aiCol)
	count := 0
	for rows.Next() {
		count++
		if count > aiColumnCap {
			return Reject(ErrRange)
		}
		var name, typ, extra, comment string
		var enumDecl sql.NullString
		if err := rows.Scan(&name, &typ, &extra, &comment, &enumDecl); err != nil {
			return session.WrapError(err)
		}
		if !aiValidIdentifier(name) || !aiStoredColumn(extra) {
			continue
		}
		if !aiNativeTypePattern.MatchString(typ) {
			return Reject(ErrQuery)
		}
		suffix := name
		if idx := strings.LastIndexByte(name, '_'); idx >= 0 {
			suffix = name[idx+1:]
		}
		suffix = strings.ToLower(suffix)
		var statusVals []string
		if typ == "enum" && (suffix == "status" || suffix == "state") && enumDecl.Valid {
			statusVals = parseDeclaredStatusValues(enumDecl.String)
		}
		if _, dup := cols[name]; dup {
			return Reject(ErrRange)
		}
		cols[name] = aiCol{
			name:                 name,
			typ:                  typ,
			comment:              SingleLineComment(comment),
			declaredStatusValues: statusVals,
		}
		colOrder = append(colOrder, name)
	}
	if err := rows.Err(); err != nil {
		return session.WrapError(err)
	}
	if len(colOrder) == 0 {
		return Reject(ErrQuery)
	}

	kRows, err := session.DB().QueryContext(qctx, `
		SELECT CONSTRAINT_NAME, COLUMN_NAME, ORDINAL_POSITION, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
		FROM information_schema.KEY_COLUMN_USAGE
		WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
		  AND ((CONSTRAINT_NAME = 'PRIMARY' AND REFERENCED_TABLE_SCHEMA IS NULL)
		       OR (REFERENCED_TABLE_SCHEMA = ? AND CAST(REFERENCED_TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)))
		ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION LIMIT 129`,
		db, table.Name, db, table.Name, db, db)
	if err != nil {
		return session.WrapError(err)
	}
	defer kRows.Close()

	primary := make(map[string]int)
	var fkOrder []string
	foreign := make(map[string]*aiKey)
	unusable := make(map[string]bool)
	kCount := 0
	for kRows.Next() {
		kCount++
		if kCount > 128 {
			return Reject(ErrRange)
		}
		var constraint, from string
		var pos int
		var target, to sql.NullString
		if err := kRows.Scan(&constraint, &from, &pos, &target, &to); err != nil {
			return session.WrapError(err)
		}
		if constraint == "PRIMARY" && !target.Valid {
			if !aiValidIdentifier(from) || pos < 1 || pos > aiColumnCap {
				return Reject(ErrRange)
			}
			if _, dup := primary[from]; dup {
				return Reject(ErrRange)
			}
			primary[from] = pos
			continue
		}
		if !aiValidIdentifier(constraint) {
			continue
		}
		if _, ok := cols[from]; !ok || !target.Valid || !to.Valid || !aiValidIdentifier(target.String) ||
			!aiValidIdentifier(to.String) || pos < 1 || pos > 6 || table.Name == target.String {
			unusable[constraint] = true
			continue
		}
		entry, exists := foreign[constraint]
		if !exists {
			entry = &aiKey{target: target.String, pairs: make(map[int]aiPair)}
			foreign[constraint] = entry
			fkOrder = append(fkOrder, constraint)
		}
		if entry.target != target.String {
			unusable[constraint] = true
			continue
		}
		if _, dup := entry.pairs[pos]; dup {
			unusable[constraint] = true
			continue
		}
		entry.pairs[pos] = aiPair{from: from, to: to.String}
	}
	if err := kRows.Err(); err != nil {
		return session.WrapError(err)
	}

	var validFKs []*aiKey
	for _, cname := range fkOrder {
		if unusable[cname] {
			continue
		}
		k := foreign[cname]
		if len(k.pairs) == 0 {
			continue
		}
		contiguous := true
		for i := 1; i <= len(k.pairs); i++ {
			if _, ok := k.pairs[i]; !ok {
				contiguous = false
				break
			}
		}
		if contiguous {
			validFKs = append(validFKs, k)
		}
	}
	if len(validFKs) > 32 {
		return Reject(ErrRange)
	}

	w.WriteI32(int32(len(colOrder)))
	for _, cname := range colOrder {
		col := cols[cname]
		w.WriteText(col.name)
		w.WriteBool(aiNumericTypes[col.typ])
		w.WriteI32(int32(primary[col.name]))
		w.WriteText(col.typ)
		w.WriteText(col.comment)
		w.WriteI32(int32(len(col.declaredStatusValues)))
		for _, sv := range col.declaredStatusValues {
			w.WriteText(sv)
		}
	}
	w.WriteI32(int32(len(primary)))
	w.WriteI32(int32(len(validFKs)))
	for _, fk := range validFKs {
		w.WriteText(fk.target)
		w.WriteI32(int32(len(fk.pairs)))
		for i := 1; i <= len(fk.pairs); i++ {
			p := fk.pairs[i]
			w.WriteText(p.from)
			w.WriteText(p.to)
		}
	}
	return nil
}

type aiClue struct {
	table  string
	column string
	typ    string
	key    uint8
}

func DiscoverMySQLAI(ctx context.Context, session *Session, fallback []ObjectRef, terms []string, w *WireWriter) error {
	if session.Engine != EngineMySQL {
		return Reject(ErrInvalid)
	}
	db := session.Database()
	if !aiValidIdentifier(db) || aiSystemDBs[strings.ToLower(db)] {
		return Reject(ErrInvalid)
	}
	tables := make([]string, 0, len(fallback))
	for _, t := range fallback {
		if _, err := aiRequireMySQLTable(session, t); err != nil {
			return err
		}
		tables = append(tables, t.Name)
	}
	for _, term := range terms {
		if !aiValidIdentifier(term) || EncodedSize(term) > 64 {
			return Reject(ErrInvalid)
		}
	}

	qctx, cancel := session.QueryContext(ctx, 5)
	defer cancel()

	var clues []aiClue
	seen := make(map[aiClue]bool)
	limited := false

	if len(tables) > 0 {
		ph := make([]string, len(tables))
		for i := range ph {
			ph[i] = "?"
		}
		lim, err := readAIClues(qctx, session, db, "c.TABLE_NAME IN ("+strings.Join(ph, ",")+")", tables, &clues, seen, 192)
		if err != nil {
			return err
		}
		limited = limited || lim
	}
	if len(terms) > 0 {
		conds := make([]string, len(terms))
		for i := range conds {
			conds[i] = "LOCATE(?, LOWER(c.COLUMN_NAME)) > 0"
		}
		lim, err := readAIClues(qctx, session, db, "("+strings.Join(conds, " OR ")+")", terms, &clues, seen, 160)
		if err != nil {
			return err
		}
		limited = limited || lim
	}

	w.WriteBool(limited)
	w.WriteI32(int32(len(clues)))
	for _, c := range clues {
		w.WriteText(c.table)
		w.WriteText(c.column)
		w.WriteText(c.typ)
		w.WriteU8(c.key)
	}
	return nil
}

func readAIClues(ctx context.Context, session *Session, db, predicate string, inputs []string, clues *[]aiClue, seen map[aiClue]bool, capCount int) (bool, error) {
	query := `SELECT /*+ MAX_EXECUTION_TIME(1300) */ c.TABLE_NAME, c.COLUMN_NAME, LOWER(c.DATA_TYPE), COALESCE(c.COLUMN_KEY, ''), COALESCE(c.EXTRA, '')
		FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
		  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
		 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
		 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
		WHERE c.TABLE_SCHEMA = ? AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY) AND t.TABLE_TYPE = 'BASE TABLE'
		  AND ` + predicate + " LIMIT " + sqlValueString(capCount+1)
	args := make([]any, 0, 2+len(inputs))
	args = append(args, db, db)
	for _, in := range inputs {
		args = append(args, in)
	}
	rows, err := session.DB().QueryContext(ctx, query, args...)
	if err != nil {
		return false, session.WrapError(err)
	}
	defer rows.Close()
	count := 0
	for rows.Next() {
		count++
		if count > capCount {
			return true, nil
		}
		var tbl, col, typ, key, extra string
		if err := rows.Scan(&tbl, &col, &typ, &key, &extra); err != nil {
			return false, session.WrapError(err)
		}
		if !aiValidIdentifier(tbl) || !aiValidIdentifier(col) || !aiNativeTypePattern.MatchString(typ) || !aiStoredColumn(extra) {
			continue
		}
		var k uint8
		if key == "PRI" {
			k = 1
		} else if key == "UNI" || key == "MUL" {
			k = 2
		}
		cl := aiClue{table: tbl, column: col, typ: typ, key: k}
		if !seen[cl] {
			seen[cl] = true
			*clues = append(*clues, cl)
		}
	}
	return false, session.WrapError(rows.Err())
}

type sampleCol struct {
	name string
	typ  string
}

func SampleMySQLAI(ctx context.Context, session *Session, table ObjectRef, columns []string, rowLimit int, w *WireWriter) error {
	db, err := aiRequireMySQLTable(session, table)
	if err != nil {
		return err
	}
	seen := make(map[string]int, len(columns))
	for i, c := range columns {
		if !aiValidIdentifier(c) {
			return Reject(ErrInvalid)
		}
		if _, dup := seen[c]; dup {
			return Reject(ErrInvalid)
		}
		seen[c] = i
	}

	qctx, cancel := session.QueryContext(ctx, 5)
	defer cancel()

	tx, err := session.DB().BeginTx(qctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return session.WrapError(err)
	}
	defer func() { _ = tx.Rollback() }()

	eligible, err := readEligibleSampleColumns(qctx, tx, db, table.Name, seen)
	if err != nil {
		return session.WrapError(err)
	}
	if len(eligible) == 0 {
		w.WriteI64(0)
		w.WriteBool(false)
		w.WriteU8(0)
		return nil
	}

	qualified := session.Engine.QuoteIdent(db) + "." + session.Engine.QuoteIdent(table.Name)
	lockRows, err := tx.QueryContext(qctx, "SELECT /*+ MAX_EXECUTION_TIME(1200) */ 1 FROM "+qualified+" LIMIT 0")
	if err != nil {
		return session.WrapError(err)
	}
	_ = lockRows.Close()

	recheck, err := readEligibleSampleColumns(qctx, tx, db, table.Name, seen)
	if err != nil || len(recheck) != len(eligible) {
		return Reject(ErrQuery)
	}
	for i := range eligible {
		if eligible[i] != recheck[i] {
			return Reject(ErrQuery)
		}
	}

	projections := make([]string, len(eligible))
	for i, col := range eligible {
		qname := session.Engine.QuoteIdent(col.name)
		if aiTemporalTypes[col.typ] {
			projections[i] = "CASE WHEN " + qname + " IS NOT NULL THEN COALESCE(TO_DAYS(" + qname + "),0) END"
		} else if col.typ == "enum" {
			projections[i] = "(" + qname + "+0)"
		} else {
			projections[i] = qname
		}
	}

	if rowLimit == 0 {
		exprs := make([]string, 0, 1+3*len(eligible))
		exprs = append(exprs, "COUNT(*)")
		for i, col := range eligible {
			p := projections[i]
			exprs = append(exprs, "COUNT(*) - COUNT("+p+")")
			exprs = append(exprs, "COUNT(DISTINCT "+p+")")
			if aiNumericTypes[col.typ] {
				exprs = append(exprs, "COALESCE(MAX(("+p+") < 0),0) + 2*COALESCE(MAX(("+p+") = 0),0) + 4*COALESCE(MAX(("+p+") > 0),0)")
			} else {
				exprs = append(exprs, "0")
			}
		}
		vals := make([]int64, len(exprs))
		ptrs := make([]any, len(exprs))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := tx.QueryRowContext(qctx, "SELECT /*+ MAX_EXECUTION_TIME(1200) */ "+strings.Join(exprs, ",")+" FROM "+qualified).Scan(ptrs...); err != nil {
			return session.WrapError(err)
		}
		w.WriteI64(vals[0])
		w.WriteBool(false)
		w.WriteU8(uint8(len(eligible)))
		for i, col := range eligible {
			w.WriteU8(uint8(seen[col.name]))
			w.WriteI64(vals[1+i*3])
			w.WriteI64(vals[2+i*3])
			w.WriteU8(uint8(vals[3+i*3]))
		}
		return nil
	}

	rows, err := tx.QueryContext(qctx, "SELECT /*+ MAX_EXECUTION_TIME(1200) */ "+strings.Join(projections, ",")+" FROM "+qualified+" LIMIT "+sqlValueString(rowLimit+1))
	if err != nil {
		return session.WrapError(err)
	}
	defer rows.Close()

	nulls := make([]int64, len(eligible))
	signs := make([]uint8, len(eligible))
	distinct := make([]map[string]bool, len(eligible))
	for i := range distinct {
		distinct[i] = make(map[string]bool)
	}
	raw := make([]sql.NullString, len(eligible))
	ptrs := make([]any, len(eligible))
	for i := range raw {
		ptrs[i] = &raw[i]
	}

	count := 0
	hasMore := false
	for rows.Next() {
		if count == rowLimit {
			hasMore = true
			break
		}
		if err := rows.Scan(ptrs...); err != nil {
			return session.WrapError(err)
		}
		count++
		for i, v := range raw {
			if !v.Valid {
				nulls[i]++
				continue
			}
			d, err := decimal.NewFromString(v.String)
			key := v.String
			if err == nil {
				key = d.String()
				if aiNumericTypes[eligible[i].typ] {
					signs[i] |= 1 << uint(d.Sign()+1)
				}
			}
			distinct[i][key] = true
		}
	}
	if err := rows.Err(); err != nil {
		return session.WrapError(err)
	}

	w.WriteI64(int64(count))
	w.WriteBool(hasMore)
	w.WriteU8(uint8(len(eligible)))
	for i, col := range eligible {
		w.WriteU8(uint8(seen[col.name]))
		w.WriteI64(nulls[i])
		w.WriteI64(int64(len(distinct[i])))
		w.WriteU8(signs[i])
	}
	return nil
}

func readEligibleSampleColumns(ctx context.Context, tx *sql.Tx, db, table string, requested map[string]int) ([]sampleCol, error) {
	rows, err := tx.QueryContext(ctx, `
		SELECT /*+ MAX_EXECUTION_TIME(1200) */ c.COLUMN_NAME, LOWER(c.DATA_TYPE), COALESCE(c.EXTRA, ''), COALESCE(c.COLUMN_KEY, ''),
		       EXISTS (
		           SELECT 1 FROM information_schema.STATISTICS s
		           WHERE s.TABLE_SCHEMA = c.TABLE_SCHEMA AND s.TABLE_NAME = c.TABLE_NAME
		             AND CAST(s.TABLE_SCHEMA AS BINARY) = CAST(c.TABLE_SCHEMA AS BINARY)
		             AND CAST(s.TABLE_NAME AS BINARY) = CAST(c.TABLE_NAME AS BINARY)
		             AND CAST(s.COLUMN_NAME AS BINARY) = CAST(c.COLUMN_NAME AS BINARY)
		       )
		FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
		  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
		 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
		 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
		WHERE c.TABLE_SCHEMA = ? AND c.TABLE_NAME = ?
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
		  AND t.TABLE_TYPE = 'BASE TABLE' AND UPPER(COALESCE(t.ENGINE, '')) = 'INNODB'
		ORDER BY c.ORDINAL_POSITION LIMIT 81`, db, table, db, table)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var found []sampleCol
	count := 0
	for rows.Next() {
		count++
		if count > aiColumnCap {
			return nil, Reject(ErrRange)
		}
		var name, typ, extra, colKey string
		var indexed bool
		if err := rows.Scan(&name, &typ, &extra, &colKey, &indexed); err != nil {
			return nil, err
		}
		if _, ok := requested[name]; !ok || !aiValidIdentifier(name) || !aiStoredColumn(extra) ||
			colKey != "" || indexed || aiPrivateField.MatchString(name) {
			continue
		}
		if aiNumericTypes[typ] || aiTemporalTypes[typ] || typ == "enum" {
			found = append(found, sampleCol{name: name, typ: typ})
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	sort.Slice(found, func(i, j int) bool {
		return requested[found[i].name] < requested[found[j].name]
	})
	return found, nil
}

func parseDeclaredStatusValues(decl string) []string {
	if len(decl) > 565 || !aiStatusEnumPattern.MatchString(decl) {
		return nil
	}
	inner := decl[len("enum('") : len(decl)-len("')")]
	parts := strings.Split(inner, "','")
	seen := make(map[string]bool, len(parts))
	for _, p := range parts {
		if seen[p] {
			return nil
		}
		seen[p] = true
	}
	return parts
}
