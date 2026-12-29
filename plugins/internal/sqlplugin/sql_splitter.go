package sqlplugin

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

type RunSQLFileRequest struct {
	FilePath        string `json:"filePath"`
	ContinueOnError bool   `json:"continueOnError"`
}

type RunSQLFileResponse struct {
	TotalStatements int      `json:"totalStatements"`
	Succeeded       int      `json:"succeeded"`
	Failed          int      `json:"failed"`
	DurationMs      int64    `json:"durationMs"`
	Errors          []string `json:"errors"`
}

// ============================================================================
// 2. OpRunSQLFile — Streaming Lexical SQL Statement Splitter & Executor
// ============================================================================

func handleRunSQLFile(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	if session.ReadOnly() {
		return Reject(ErrReadOnly)
	}
	var req RunSQLFileRequest
	if err := ReadJSONPayload(in, 64*1024, &req); err != nil {
		return err
	}
	filePath, err := validateLocalFilePath(req.FilePath)
	if err != nil {
		return err
	}
	f, err := os.Open(filePath)
	if err != nil {
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(err.Error()))
	}
	defer f.Close()

	runner, _ := session.ActiveExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}

	start := time.Now()
	resp := RunSQLFileResponse{
		Errors: []string{},
	}

	errStop := errors.New("stop_on_error")
	splitErr := StreamSplitSQLStatements(f, session.Engine, func(stmt string) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		resp.TotalStatements++
		stmtIdx := resp.TotalStatements

		execSQL := stmt
		if session.Engine == EngineOracle {
			trimmed := strings.TrimRight(execSQL, " \t\r\n")
			if isOraclePLSQLStatement(trimmed) {
				if !strings.HasSuffix(trimmed, ";") {
					execSQL = trimmed + ";"
				} else {
					execSQL = trimmed
				}
			} else if strings.HasSuffix(trimmed, ";") {
				execSQL = strings.TrimSuffix(trimmed, ";")
			}
		}

		sctx, cancel := context.WithTimeout(ctx, 120*time.Second)
		_, execErr := runner.ExecContext(sctx, execSQL)
		cancel()

		if execErr != nil {
			resp.Failed++
			if len(resp.Errors) < 20 {
				resp.Errors = append(resp.Errors, fmt.Sprintf("Stmt #%d: %s", stmtIdx, sanitizeSQLDetail(execErr.Error())))
			}
			if !req.ContinueOnError {
				return errStop
			}
			return nil
		}
		resp.Succeeded++
		return nil
	})
	if splitErr != nil && !errors.Is(splitErr, errStop) {
		if errors.Is(splitErr, context.Canceled) || errors.Is(splitErr, context.DeadlineExceeded) {
			return session.WrapError(splitErr)
		}
		return RejectSQL(ErrQuery, "", 0, sanitizeSQLDetail(splitErr.Error()))
	}

	resp.DurationMs = time.Since(start).Milliseconds()
	return WriteJSONText(body, resp)
}

// splitSQLStatements splits a multi-statement SQL script into top-level executable statements,
// preserving triggers, stored procedures, functions, packages, dollar-quoted bodies, custom
// DELIMITER blocks, T-SQL GO batches, and nested BEGIN...END / CASE...END blocks intact.
func splitSQLStatements(sqlText string, engine Engine) []string {
	stmts, _ := SplitSQLStatements(sqlText, engine)
	return stmts
}

// SplitSQLStatements splits sqlText into top-level statements using StreamSplitSQLStatements.
func SplitSQLStatements(sqlText string, engine Engine) ([]string, error) {
	var out []string
	err := StreamSplitSQLStatements(strings.NewReader(sqlText), engine, func(stmt string) error {
		out = append(out, stmt)
		return nil
	})
	if out == nil {
		out = []string{}
	}
	return out, err
}

func isOraclePLSQLStatement(sqlText string) bool {
	words := extractLeadingSQLKeywords(sqlText, 6)
	if len(words) == 0 {
		return false
	}
	switch words[0] {
	case "BEGIN", "DECLARE":
		return true
	case "CREATE":
		for i := 1; i < len(words); i++ {
			switch words[i] {
			case "OR", "REPLACE", "EDITIONABLE", "NONEDITIONABLE":
				continue
			case "PROCEDURE", "FUNCTION", "TRIGGER", "PACKAGE", "TYPE":
				return true
			default:
				return false
			}
		}
	}
	return false
}

func extractLeadingSQLKeywords(s string, maxWords int) []string {
	var words []string
	i := 0
	n := len(s)
	for i < n && len(words) < maxWords {
		ch := s[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i++
			continue
		}
		if ch == '-' && i+1 < n && s[i+1] == '-' {
			for i < n && s[i] != '\n' {
				i++
			}
			continue
		}
		if ch == '/' && i+1 < n && s[i+1] == '*' {
			i += 2
			for i+1 < n && !(s[i] == '*' && s[i+1] == '/') {
				i++
			}
			i += 2
			continue
		}
		if isSQLIdentByte(ch) {
			start := i
			for i < n && isSQLIdentByte(s[i]) {
				i++
			}
			words = append(words, strings.ToUpper(s[start:i]))
			continue
		}
		break
	}
	return words
}

type sqlLexToken struct {
	word  string // uppercase identifier/keyword, or "" for punctuation
	punct byte   // '(' | ')' | ',' | ';' | '.' etc. when word == ""
	depth int    // parenthesis nesting depth at the moment token occurred
}

// scanSQLTokens lexically tokenizes a single SQL statement while skipping comments,
// single/double/backtick/bracket quotes, and PostgreSQL dollar-quoted literals.
func scanSQLTokens(sqlText string, engine Engine) []sqlLexToken {
	var out []sqlLexToken
	n := len(sqlText)
	i := 0
	depth := 0
	var prevIdent bool

	for i < n {
		ch := sqlText[i]
		// Whitespace
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			prevIdent = false
			i++
			continue
		}
		// '--' line comment
		if ch == '-' && i+1 < n && sqlText[i+1] == '-' {
			prevIdent = false
			i += 2
			for i < n && sqlText[i] != '\n' {
				i++
			}
			continue
		}
		// MySQL '#' line comment
		if ch == '#' && (engine.IsMySQLFamily() || (engine == "" && !prevIdent)) {
			prevIdent = false
			i++
			for i < n && sqlText[i] != '\n' {
				i++
			}
			continue
		}
		// '/* ... */' block comment (Note: MySQL conditional execution comments /*!...*/ ARE executable SQL!)
		if ch == '/' && i+1 < n && sqlText[i+1] == '*' {
			prevIdent = false
			if i+2 < n && sqlText[i+2] == '!' {
				// Step into MySQL conditional comment body so /*!50000 DELETE ... */ cannot bypass guards!
				i += 3
				for i < n && sqlText[i] >= '0' && sqlText[i] <= '9' {
					i++
				}
				continue
			}
			i += 2
			for i+1 < n && !(sqlText[i] == '*' && sqlText[i+1] == '/') {
				i++
			}
			i += 2
			continue
		}
		if ch == '*' && i+1 < n && sqlText[i+1] == '/' {
			prevIdent = false
			i += 2
			continue
		}
		// Single-quoted string literal
		if ch == '\'' {
			escapeBackslash := engine.IsMySQLFamily() || ((engine.IsPostgresFamily() || engine == "") && prevIdent)
			prevIdent = false
			i++
			for i < n {
				if escapeBackslash && sqlText[i] == '\\' && i+1 < n {
					i += 2
					continue
				}
				if sqlText[i] == '\'' {
					if i+1 < n && sqlText[i+1] == '\'' {
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		// Double-quoted identifier/string
		if ch == '"' {
			prevIdent = false
			i++
			for i < n {
				if engine.IsMySQLFamily() && sqlText[i] == '\\' && i+1 < n {
					i += 2
					continue
				}
				if sqlText[i] == '"' {
					if i+1 < n && sqlText[i+1] == '"' {
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		// Backtick identifier
		if ch == '`' {
			prevIdent = false
			i++
			for i < n {
				if sqlText[i] == '`' {
					if i+1 < n && sqlText[i+1] == '`' {
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		// Bracket identifier
		if ch == '[' && (engine == EngineSQLServer || engine == "") {
			prevIdent = false
			i++
			for i < n {
				if sqlText[i] == ']' {
					if i+1 < n && sqlText[i+1] == ']' {
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		// PostgreSQL dollar-quoted literal
		if ch == '$' && (engine.IsPostgresFamily() || engine == "") && !prevIdent {
			if tag, ok := matchDollarQuoteTag(sqlText[i:]); ok {
				i += len(tag)
				endIdx := strings.Index(sqlText[i:], tag)
				if endIdx >= 0 {
					i += endIdx + len(tag)
				} else {
					i = n
				}
				prevIdent = false
				continue
			}
		}

		if isSQLIdentByte(ch) {
			start := i
			for i < n && isSQLIdentByte(sqlText[i]) {
				i++
			}
			out = append(out, sqlLexToken{
				word:  strings.ToUpper(sqlText[start:i]),
				depth: depth,
			})
			prevIdent = true
			continue
		}

		prevIdent = false
		if ch == '(' {
			out = append(out, sqlLexToken{punct: '(', depth: depth})
			depth++
		} else if ch == ')' {
			if depth > 0 {
				depth--
			}
			out = append(out, sqlLexToken{punct: ')', depth: depth})
		} else {
			out = append(out, sqlLexToken{punct: ch, depth: depth})
		}
		i++
	}
	return out
}

func isDMLOrDDLWriteKeyword(word string) bool {
	switch word {
	case "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "UPSERT",
		"CREATE", "ALTER", "DROP", "TRUNCATE", "RENAME",
		"GRANT", "REVOKE", "CALL", "EXEC", "EXECUTE",
		"COPY", "LOAD", "IMPORT", "DO", "LOCK", "VACUUM",
		"REFRESH", "REINDEX", "CLUSTER", "COMMENT":
		return true
	default:
		return false
	}
}

// HasWritableCTE reports whether sqlText contains a writable CTE (such as
// `WITH d AS (DELETE FROM ...)` or `WITH src AS (SELECT ...) INSERT/UPDATE/DELETE/MERGE ...`).
func HasWritableCTE(sqlText string, engine Engine) bool {
	stmts, err := SplitSQLStatements(sqlText, engine)
	if err != nil || len(stmts) == 0 {
		stmts = []string{sqlText}
	}
	for _, stmt := range stmts {
		tokens := scanSQLTokens(stmt, engine)
		if len(tokens) == 0 || tokens[0].word != "WITH" {
			continue
		}
		if hasWritableCTETokens(tokens) {
			return true
		}
	}
	return false
}

func hasWritableCTETokens(tokens []sqlLexToken) bool {
	if len(tokens) == 0 || tokens[0].word != "WITH" {
		return false
	}
	for idx, tok := range tokens {
		if tok.word == "" {
			continue
		}
		// Avoid false positive when a column/alias is named after a keyword following '.' or 'AS'
		if idx > 0 && (tokens[idx-1].punct == '.' || tokens[idx-1].word == "AS") {
			continue
		}
		switch tok.word {
		case "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "UPSERT":
			// Allow `FOR UPDATE` check separately; `FOR UPDATE` has previous word "FOR"
			if tok.word == "UPDATE" && idx > 0 && tokens[idx-1].word == "FOR" {
				continue
			}
			// Also ignore `ON UPDATE` / `ON DELETE` if somehow inside type/constraint, though invalid in SELECT
			if idx > 0 && tokens[idx-1].word == "ON" {
				continue
			}
			return true
		}
	}
	return false
}

// IsReadOnlySQL strictly verifies that every statement in sqlText is a pure read-only query
// (SELECT / read-only WITH ... SELECT / SHOW / DESCRIBE / EXPLAIN without ANALYZE-write / VALUES / TABLE / PRAGMA read),
// blocking all DML, DDL, procedural calls, SELECT ... INTO, FOR UPDATE locking, and writable CTEs
// (`WITH d AS (DELETE/UPDATE/INSERT/MERGE ...) SELECT ...` or `WITH s AS (...) INSERT/UPDATE/DELETE/MERGE ...`).
func IsReadOnlySQL(sqlText string, engine Engine) bool {
	trimmed := strings.TrimSpace(sqlText)
	if trimmed == "" {
		return false
	}
	stmts, err := SplitSQLStatements(trimmed, engine)
	if err != nil || len(stmts) == 0 {
		return false
	}
	for _, stmt := range stmts {
		if !isSingleStmtReadOnly(stmt, engine) {
			return false
		}
	}
	return true
}

func isSingleStmtReadOnly(stmt string, engine Engine) bool {
	tokens := scanSQLTokens(stmt, engine)
	if len(tokens) == 0 {
		return true
	}
	first := tokens[0].word
	switch first {
	case "SELECT", "WITH", "VALUES", "TABLE":
		if first == "WITH" && hasWritableCTETokens(tokens) {
			return false
		}
		for idx, tok := range tokens {
			if tok.word == "" {
				continue
			}
			if idx > 0 && (tokens[idx-1].punct == '.' || tokens[idx-1].word == "AS") {
				continue
			}
			// Block any embedded DML/DDL keyword (including writable CTE subqueries or trailing DML)
			if tok.word == "UPDATE" && idx > 0 && tokens[idx-1].word == "FOR" {
				// Block locking SELECT ... FOR UPDATE in read-only mode
				return false
			}
			if tok.word == "SHARE" && idx > 0 && tokens[idx-1].word == "FOR" {
				return false
			}
			if isDMLOrDDLWriteKeyword(tok.word) {
				return false
			}
			// Block top-level SELECT ... INTO <new_table>
			if tok.word == "INTO" && tok.depth == 0 {
				return false
			}
		}
		return true

	case "SHOW", "DESC", "DESCRIBE":
		return true

	case "EXPLAIN":
		// Block `EXPLAIN ANALYZE INSERT/UPDATE/DELETE/MERGE/CREATE...` because EXPLAIN ANALYZE actually executes the statement!
		hasAnalyze := false
		for idx := 1; idx < len(tokens); idx++ {
			w := tokens[idx].word
			if w == "" {
				continue
			}
			if w == "ANALYZE" || w == "ANALYSE" {
				hasAnalyze = true
				continue
			}
			if idx > 0 && (tokens[idx-1].punct == '.' || tokens[idx-1].word == "AS") {
				continue
			}
			if hasAnalyze {
				if isDMLOrDDLWriteKeyword(w) || (w == "INTO" && tokens[idx].depth == 0) {
					return false
				}
			}
		}
		return true

	default:
		return false
	}
}

// IsResultSetReturningSQL determines whether executing stmt via QueryContext returns a tabular result set
// (as opposed to a pure row-count mutation like `WITH cte AS (...) INSERT/UPDATE/DELETE/MERGE` without `RETURNING`).
func IsResultSetReturningSQL(stmt string, engine Engine) bool {
	tokens := scanSQLTokens(stmt, engine)
	if len(tokens) == 0 {
		return false
	}
	hasReturning := false
	for idx, tok := range tokens {
		if tok.word == "RETURNING" && (idx == 0 || tokens[idx-1].punct != '.') {
			hasReturning = true
			break
		}
		// T-SQL OUTPUT clause (`INSERT/UPDATE/DELETE ... OUTPUT INSERTED.*`)
		if engine == EngineSQLServer && tok.word == "OUTPUT" && tok.depth == 0 && idx > 0 && tokens[idx-1].punct != '.' {
			hasReturning = true
			break
		}
	}

	switch tokens[0].word {
	case "SELECT", "SHOW", "DESC", "DESCRIBE", "EXPLAIN", "PRAGMA", "VALUES", "TABLE":
		// Note: SELECT ... INTO <table_name> in PostgreSQL / SQL Server creates a table and returns 0 columns
		if tokens[0].word == "SELECT" {
			for _, tok := range tokens[1:] {
				if tok.word == "INTO" && tok.depth == 0 {
					return false
				}
			}
		}
		return true
	case "WITH":
		if hasReturning {
			return true
		}
		// Find the main top-level query keyword after WITH ctes (`WITH a AS (...), b AS (...) <MAIN_KW>`)
		for idx := 1; idx < len(tokens); idx++ {
			tok := tokens[idx]
			if tok.depth != 0 || tok.word == "" {
				continue
			}
			switch tok.word {
			case "SELECT", "VALUES", "TABLE":
				return true
			case "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE":
				return false
			}
		}
		return true
	default:
		return hasReturning
	}
}
