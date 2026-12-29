package sqlplugin

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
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

func isSQLIdentByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$' || b == '@'
}

func isStandaloneGOBatchLine(line string) bool {
	s := strings.TrimSpace(line)
	if len(s) < 2 || !strings.EqualFold(s[:2], "GO") {
		return false
	}
	rest := strings.TrimSpace(s[2:])
	if rest == "" {
		return true
	}
	// Strip optional trailing -- comment on GO line
	if strings.HasPrefix(rest, "--") {
		return true
	}
	// Support "GO <count>" (e.g. "GO 5")
	i := 0
	for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' {
		i++
	}
	if i == 0 {
		return false
	}
	after := strings.TrimSpace(rest[i:])
	return after == "" || strings.HasPrefix(after, "--")
}

// StreamSplitSQLStatements reads an arbitrary-sized SQL stream chunk-by-chunk and invokes emit()
// for every top-level SQL statement separated by ';' (or custom MySQL DELIMITER / T-SQL GO / PL/SQL '/'),
// properly handling quotes, escapes, '--' / '#' / '/*...*/' comments, PostgreSQL $$ / $tag$ dollar-quotes,
// and nested procedural BEGIN...END vs CASE...END / transaction BEGIN blocks.
func StreamSplitSQLStatements(r io.Reader, engine Engine, emit func(stmt string) error) error {
	br := bufio.NewReaderSize(r, 256*1024)

	// Strip optional UTF-8 BOM
	if bom, err := br.Peek(3); err == nil && len(bom) == 3 && bom[0] == 0xEF && bom[1] == 0xBB && bom[2] == 0xBF {
		_, _ = br.Discard(3)
	}

	const (
		stNormal = iota
		stSingleQuote
		stDoubleQuote
		stBacktick
		stBracket
		stLineComment
		stBlockComment
		stDollarQuote
	)

	const (
		blkBegin uint8 = iota + 1
		blkCase
		blkPackage
	)

	const (
		rtNone uint8 = iota
		rtProcOrFunc
		rtTrigger
		rtPackage
		rtPackageBody
		rtEvent
	)

	state := stNormal
	singleEscapeBackslash := false
	var dollarTag string
	delimiter := ";"

	var stmtBuf strings.Builder
	hasMeaningfulToken := false
	atLineStart := true
	var prevNormalByte byte
	var prevNonSpaceByte byte

	// Procedural & compound-block tracking state
	var wordBuf []byte
	var wordBeforeToken byte
	var blockStack []uint8
	wordCount := 0
	inCreateHeader := false
	routineKind := rtNone
	awaitPlsqlBegin := false
	declareHeaderActive := false
	declareSawCursor := false
	subRoutineHeader := false
	pendingTopBegin := false
	pendingEnd := false

	resetProceduralState := func() {
		wordBuf = wordBuf[:0]
		wordBeforeToken = 0
		blockStack = blockStack[:0]
		wordCount = 0
		inCreateHeader = false
		routineKind = rtNone
		awaitPlsqlBegin = false
		declareHeaderActive = false
		declareSawCursor = false
		subRoutineHeader = false
		pendingTopBegin = false
		pendingEnd = false
	}

	popAnyBlock := func() {
		if len(blockStack) > 0 {
			blockStack = blockStack[:len(blockStack)-1]
		}
	}

	popCaseBlock := func() {
		for idx := len(blockStack) - 1; idx >= 0; idx-- {
			if blockStack[idx] == blkCase {
				blockStack = blockStack[:idx]
				return
			}
		}
	}

	popBeginBlock := func() {
		for idx := len(blockStack) - 1; idx >= 0; idx-- {
			if blockStack[idx] == blkBegin || blockStack[idx] == blkPackage {
				blockStack = blockStack[:idx]
				return
			}
		}
	}

	isTxModifierWord := func(w string) bool {
		switch w {
		case "TRANSACTION", "TRAN", "WORK", "ISOLATION", "READ", "WRITE",
			"DEFERRABLE", "DEFERRED", "IMMEDIATE", "EXCLUSIVE", "DISTRIBUTED",
			"DIALOG", "CONVERSATION":
			return true
		default:
			return false
		}
	}

	onNormalWord := func(upper string, beforeByte byte) {
		wordCount++
		qualifiedMember := beforeByte == '.'

		if pendingTopBegin {
			pendingTopBegin = false
			if !isTxModifierWord(upper) {
				blockStack = append(blockStack, blkBegin)
			}
		}

		if pendingEnd {
			pendingEnd = false
			if !qualifiedMember {
				switch upper {
				case "IF", "LOOP", "WHILE", "REPEAT", "FOR":
					// Control-flow closer (END IF, END LOOP, etc.) — does not close BEGIN or CASE.
					return
				case "CASE":
					// END CASE closes the active CASE statement without opening a new CASE.
					popCaseBlock()
					return
				case "TRY", "CATCH":
					// T-SQL END TRY / END CATCH closes BEGIN TRY / BEGIN CATCH.
					popBeginBlock()
					return
				default:
					// Bare END followed by block/routine label or SQL keyword (e.g. END proc_name; or END AS alias).
					popAnyBlock()
				}
			} else {
				popAnyBlock()
			}
		}

		if qualifiedMember {
			return
		}

		// Detect statement-opening keywords
		if wordCount == 1 {
			switch upper {
			case "CREATE", "ALTER":
				inCreateHeader = true
				return
			case "DECLARE":
				if engine.IsOracleFamily() || engine == "" {
					declareHeaderActive = true
					awaitPlsqlBegin = true
				}
				return
			case "BEGIN":
				if len(blockStack) == 0 {
					pendingTopBegin = true
				} else {
					blockStack = append(blockStack, blkBegin)
				}
				return
			}
		}

		if declareHeaderActive && len(blockStack) == 0 {
			if strings.HasPrefix(upper, "@") {
				// T-SQL standalone DECLARE @var INT = 1;
				declareHeaderActive = false
				awaitPlsqlBegin = false
			} else if upper == "CURSOR" {
				declareSawCursor = true
			} else if declareSawCursor && upper == "FOR" && !engine.IsOracleFamily() {
				// PostgreSQL / ANSI standalone DECLARE cur CURSOR FOR SELECT ...;
				declareHeaderActive = false
				awaitPlsqlBegin = false
			}
		}

		if inCreateHeader && routineKind == rtNone {
			switch upper {
			case "OR", "REPLACE", "ALTER", "EDITIONABLE", "NONEDITIONABLE",
				"DEFINER", "ALGORITHM", "SQL", "SECURITY", "INVOKER", "DEFINER_USER",
				"AGGREGATE", "TEMP", "TEMPORARY":
				return
			case "PROCEDURE", "FUNCTION":
				routineKind = rtProcOrFunc
				inCreateHeader = false
				return
			case "TRIGGER":
				routineKind = rtTrigger
				inCreateHeader = false
				return
			case "PACKAGE":
				routineKind = rtPackage
				inCreateHeader = false
				return
			case "EVENT":
				routineKind = rtEvent
				inCreateHeader = false
				return
			case "TABLE", "VIEW", "INDEX", "UNIQUE", "DATABASE", "SCHEMA", "SEQUENCE", "USER", "ROLE", "TYPE":
				inCreateHeader = false
				return
			}
		}

		if routineKind == rtPackage && len(blockStack) == 0 && upper == "BODY" {
			routineKind = rtPackageBody
			return
		}

		// Oracle/DM CREATE PACKAGE [BODY] opens scope at IS/AS
		if (routineKind == rtPackage || routineKind == rtPackageBody) && len(blockStack) == 0 && (upper == "IS" || upper == "AS") {
			if routineKind == rtPackage {
				blockStack = append(blockStack, blkBegin)
			} else {
				blockStack = append(blockStack, blkPackage)
			}
			return
		}

		// Inside PACKAGE BODY, track nested PROCEDURE/FUNCTION headers vs forward declarations
		if len(blockStack) == 1 && blockStack[0] == blkPackage {
			if upper == "PROCEDURE" || upper == "FUNCTION" {
				subRoutineHeader = true
				return
			}
		}

		// Oracle/DM CREATE PROCEDURE/FUNCTION local declarations between IS/AS and BEGIN
		if routineKind == rtProcOrFunc && len(blockStack) == 0 && (upper == "IS" || upper == "AS") {
			if engine.IsOracleFamily() || (engine == "" && upper == "IS") {
				awaitPlsqlBegin = true
			}
			return
		}
		if awaitPlsqlBegin && routineKind == rtProcOrFunc && (upper == "LANGUAGE" || upper == "EXTERNAL" || upper == "RETURN") {
			if upper != "RETURN" || wordCount <= 8 {
				// External/Java/C/SQL-expression function without PL/SQL BEGIN...END body
				if upper == "LANGUAGE" || upper == "EXTERNAL" {
					awaitPlsqlBegin = false
				}
			}
		}

		// Oracle/DM CREATE TRIGGER ... DECLARE <vars;> BEGIN ... END;
		if routineKind == rtTrigger && len(blockStack) == 0 && upper == "DECLARE" {
			awaitPlsqlBegin = true
			return
		}

		switch upper {
		case "BEGIN":
			awaitPlsqlBegin = false
			declareHeaderActive = false
			if len(blockStack) == 1 && blockStack[0] == blkPackage && !subRoutineHeader {
				// Package body initialization BEGIN ... END pkg;
				blockStack[0] = blkBegin
			} else {
				subRoutineHeader = false
				blockStack = append(blockStack, blkBegin)
			}
		case "CASE":
			blockStack = append(blockStack, blkCase)
		case "END":
			pendingEnd = true
		}
	}

	flushPendingWord := func() {
		if len(wordBuf) > 0 {
			w := strings.ToUpper(string(wordBuf))
			b := wordBeforeToken
			wordBuf = wordBuf[:0]
			onNormalWord(w, b)
		}
	}

	onPunctOrDelimiterCheck := func(punct byte) {
		flushPendingWord()
		if pendingTopBegin {
			if punct == ';' {
				// "BEGIN;" is a transaction start, not a compound procedural block!
				pendingTopBegin = false
			} else {
				pendingTopBegin = false
				blockStack = append(blockStack, blkBegin)
			}
		}
		if pendingEnd {
			pendingEnd = false
			popAnyBlock()
		}
		if punct == ';' && len(blockStack) == 1 && blockStack[0] == blkPackage && subRoutineHeader {
			// Forward declaration "PROCEDURE foo(x NUMBER);" inside PACKAGE BODY
			subRoutineHeader = false
		}
	}

	inCompoundScope := func() bool {
		return len(blockStack) > 0 || awaitPlsqlBegin
	}

	flushStmt := func() error {
		flushPendingWord()
		if pendingEnd {
			pendingEnd = false
			popAnyBlock()
		}
		raw := strings.TrimSpace(stmtBuf.String())
		stmtBuf.Reset()
		meaningful := hasMeaningfulToken
		hasMeaningfulToken = false
		prevNormalByte = 0
		prevNonSpaceByte = 0
		resetProceduralState()
		if !meaningful || raw == "" {
			return nil
		}
		return emit(raw)
	}

	for {
		line, readErr := br.ReadString('\n')
		if len(line) > 0 {
			if state == stNormal && atLineStart {
				trimmedLine := strings.TrimSpace(line)
				// 1. MySQL DELIMITER client directive
				if len(trimmedLine) >= 10 && strings.EqualFold(trimmedLine[:9], "DELIMITER") &&
					(trimmedLine[9] == ' ' || trimmedLine[9] == '\t') {
					newDelim := strings.TrimSpace(trimmedLine[10:])
					if newDelim != "" {
						if err := flushStmt(); err != nil {
							return err
						}
						delimiter = newDelim
						if readErr == io.EOF {
							break
						}
						if readErr != nil {
							return readErr
						}
						continue
					}
				}
				// 2. T-SQL standalone GO [count] batch separator line
				if (engine == EngineSQLServer || engine == "" || !engine.IsPostgresFamily()) && isStandaloneGOBatchLine(trimmedLine) {
					if err := flushStmt(); err != nil {
						return err
					}
					if readErr == io.EOF {
						break
					}
					if readErr != nil {
						return readErr
					}
					continue
				}
				// 3. Oracle / PL/SQL standalone '/' batch terminator line
				if (engine.IsOracleFamily() || engine == "") && trimmedLine == "/" {
					if err := flushStmt(); err != nil {
						return err
					}
					if readErr == io.EOF {
						break
					}
					if readErr != nil {
						return readErr
					}
					continue
				}
			}

			i := 0
			n := len(line)
			for i < n {
				ch := line[i]
				switch state {
				case stNormal:
					// Check custom multi-char delimiter first if changed via DELIMITER
					if delimiter != ";" && strings.HasPrefix(line[i:], delimiter) {
						onPunctOrDelimiterCheck(';')
						if err := flushStmt(); err != nil {
							return err
						}
						i += len(delimiter)
						continue
					}
					if delimiter == ";" && ch == ';' {
						onPunctOrDelimiterCheck(';')
						if !inCompoundScope() {
							if err := flushStmt(); err != nil {
								return err
							}
							i++
							continue
						}
						// Inside BEGIN...END or PL/SQL DECLARE/IS header: keep ';' inside statement body!
						hasMeaningfulToken = true
						prevNormalByte = ';'
						prevNonSpaceByte = ';'
						stmtBuf.WriteByte(';')
						i++
						continue
					}
					// Line comment '--'
					if ch == '-' && i+1 < n && line[i+1] == '-' {
						flushPendingWord()
						state = stLineComment
						stmtBuf.WriteString("--")
						i += 2
						continue
					}
					// MySQL '#' line comment (also supported when engine == "" and not inside identifier like SERIAL#)
					if ch == '#' && (engine.IsMySQLFamily() || (engine == "" && !isSQLIdentByte(prevNormalByte))) {
						flushPendingWord()
						state = stLineComment
						stmtBuf.WriteByte('#')
						i++
						continue
					}
					// Block comment '/* ... */'
					if ch == '/' && i+1 < n && line[i+1] == '*' {
						flushPendingWord()
						state = stBlockComment
						if i+2 < n && line[i+2] == '!' && (engine.IsMySQLFamily() || engine == "") {
							hasMeaningfulToken = true
						}
						stmtBuf.WriteString("/*")
						i += 2
						continue
					}
					// Single quote '...'
					if ch == '\'' {
						savedPrev := prevNormalByte
						flushPendingWord()
						if pendingTopBegin {
							pendingTopBegin = false
							blockStack = append(blockStack, blkBegin)
						}
						state = stSingleQuote
						singleEscapeBackslash = engine.IsMySQLFamily() ||
							((engine.IsPostgresFamily() || engine == "") && (savedPrev == 'E' || savedPrev == 'e'))
						hasMeaningfulToken = true
						stmtBuf.WriteByte('\'')
						i++
						continue
					}
					// Double quote "..."
					if ch == '"' {
						flushPendingWord()
						state = stDoubleQuote
						hasMeaningfulToken = true
						stmtBuf.WriteByte('"')
						i++
						continue
					}
					// Backtick `...`
					if ch == '`' {
						flushPendingWord()
						state = stBacktick
						hasMeaningfulToken = true
						stmtBuf.WriteByte('`')
						i++
						continue
					}
					// SQL Server bracket identifier [...]
					if ch == '[' && (engine == EngineSQLServer || engine == "") {
						flushPendingWord()
						state = stBracket
						hasMeaningfulToken = true
						stmtBuf.WriteByte('[')
						i++
						continue
					}
					// PostgreSQL / Kingbase dollar quote $$...$$ or $tag$...$tag$
					// Ensure '$' is not part of an identifier like V$SESSION!
					if ch == '$' && (engine.IsPostgresFamily() || engine == "") && !isSQLIdentByte(prevNormalByte) {
						if tag, ok := matchDollarQuoteTag(line[i:]); ok {
							flushPendingWord()
							state = stDollarQuote
							dollarTag = tag
							hasMeaningfulToken = true
							stmtBuf.WriteString(tag)
							i += len(tag)
							continue
						}
					}

					if isSQLIdentByte(ch) {
						if len(wordBuf) == 0 {
							wordBeforeToken = prevNonSpaceByte
						}
						wordBuf = append(wordBuf, ch)
						hasMeaningfulToken = true
						prevNormalByte = ch
						prevNonSpaceByte = ch
					} else if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
						flushPendingWord()
						prevNormalByte = ' '
					} else {
						onPunctOrDelimiterCheck(ch)
						hasMeaningfulToken = true
						prevNormalByte = ch
						prevNonSpaceByte = ch
					}
					stmtBuf.WriteByte(ch)
					i++

				case stSingleQuote:
					stmtBuf.WriteByte(ch)
					if singleEscapeBackslash && ch == '\\' && i+1 < n {
						stmtBuf.WriteByte(line[i+1])
						i += 2
						continue
					}
					if ch == '\'' {
						if i+1 < n && line[i+1] == '\'' {
							stmtBuf.WriteByte('\'')
							i += 2
							continue
						}
						state = stNormal
						prevNormalByte = '\''
						prevNonSpaceByte = '\''
					}
					i++

				case stDoubleQuote:
					stmtBuf.WriteByte(ch)
					if engine.IsMySQLFamily() && ch == '\\' && i+1 < n {
						stmtBuf.WriteByte(line[i+1])
						i += 2
						continue
					}
					if ch == '"' {
						if i+1 < n && line[i+1] == '"' {
							stmtBuf.WriteByte('"')
							i += 2
							continue
						}
						state = stNormal
						prevNormalByte = '"'
						prevNonSpaceByte = '"'
					}
					i++

				case stBacktick:
					stmtBuf.WriteByte(ch)
					if ch == '`' {
						if i+1 < n && line[i+1] == '`' {
							stmtBuf.WriteByte('`')
							i += 2
							continue
						}
						state = stNormal
						prevNormalByte = '`'
						prevNonSpaceByte = '`'
					}
					i++

				case stBracket:
					stmtBuf.WriteByte(ch)
					if ch == ']' {
						if i+1 < n && line[i+1] == ']' {
							stmtBuf.WriteByte(']')
							i += 2
							continue
						}
						state = stNormal
						prevNormalByte = ']'
						prevNonSpaceByte = ']'
					}
					i++

				case stLineComment:
					stmtBuf.WriteByte(ch)
					if ch == '\n' {
						state = stNormal
						prevNormalByte = '\n'
					}
					i++

				case stBlockComment:
					if ch == '*' && i+1 < n && line[i+1] == '/' {
						stmtBuf.WriteString("*/")
						state = stNormal
						prevNormalByte = '/'
						i += 2
						continue
					}
					stmtBuf.WriteByte(ch)
					i++

				case stDollarQuote:
					if strings.HasPrefix(line[i:], dollarTag) {
						stmtBuf.WriteString(dollarTag)
						state = stNormal
						prevNormalByte = '$'
						prevNonSpaceByte = '$'
						i += len(dollarTag)
						continue
					}
					stmtBuf.WriteByte(ch)
					i++
				}
			}
			atLineStart = line[len(line)-1] == '\n'
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return readErr
		}
	}

	return flushStmt()
}

func matchDollarQuoteTag(s string) (string, bool) {
	if len(s) < 2 || s[0] != '$' {
		return "", false
	}
	if s[1] == '$' {
		return "$$", true
	}
	first := s[1]
	if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || first == '_') {
		return "", false
	}
	for i := 2; i < len(s); i++ {
		c := s[i]
		if c == '$' {
			return s[:i+1], true
		}
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
			return "", false
		}
	}
	return "", false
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
