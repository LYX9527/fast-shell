package sqlplugin

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

// ============================================================================
// 3. In-Memory Stateful Transactional SQL Driver for Wide-Table, Manual Tx & Dump Tests
// ============================================================================

type memTableState struct {
	mu   sync.Mutex
	rows map[int64]string // id -> name
}

func (m *memTableState) cloneRowsLocked() map[int64]string {
	cp := make(map[int64]string, len(m.rows))
	for k, v := range m.rows {
		cp[k] = v
	}
	return cp
}

type memSQLDriver struct {
	state *memTableState
}

type memSQLConn struct {
	state       *memTableState
	inTx        bool
	txRows      map[int64]string
	savepoints  map[string]map[int64]string
	wideColTest int
}

type memSQLTx struct {
	conn *memSQLConn
}

func (t *memSQLTx) Commit() error {
	t.conn.state.mu.Lock()
	defer t.conn.state.mu.Unlock()
	if !t.conn.inTx {
		return sql.ErrTxDone
	}
	t.conn.state.rows = t.conn.txRows
	t.conn.txRows = nil
	t.conn.savepoints = nil
	t.conn.inTx = false
	return nil
}

func (t *memSQLTx) Rollback() error {
	t.conn.state.mu.Lock()
	defer t.conn.state.mu.Unlock()
	if !t.conn.inTx {
		return sql.ErrTxDone
	}
	t.conn.txRows = nil
	t.conn.savepoints = nil
	t.conn.inTx = false
	return nil
}

func (d *memSQLDriver) Open(dsn string) (driver.Conn, error) {
	wide := 0
	if strings.HasPrefix(dsn, "wide=") {
		wide, _ = strconv.Atoi(strings.TrimPrefix(dsn, "wide="))
	}
	return &memSQLConn{state: d.state, wideColTest: wide}, nil
}

func (c *memSQLConn) Prepare(query string) (driver.Stmt, error) {
	return &memSQLStmt{conn: c, query: query}, nil
}
func (c *memSQLConn) Close() error { return nil }
func (c *memSQLConn) Begin() (driver.Tx, error) {
	return c.BeginTx(context.Background(), driver.TxOptions{})
}
func (c *memSQLConn) BeginTx(_ context.Context, _ driver.TxOptions) (driver.Tx, error) {
	c.state.mu.Lock()
	defer c.state.mu.Unlock()
	if c.inTx {
		return nil, errors.New("already in tx")
	}
	c.inTx = true
	c.txRows = c.state.cloneRowsLocked()
	c.savepoints = make(map[string]map[int64]string)
	return &memSQLTx{conn: c}, nil
}

func (c *memSQLConn) visibleRowsLocked() map[int64]string {
	if c.inTx {
		return c.txRows
	}
	return c.state.rows
}

func (c *memSQLConn) ExecContext(_ context.Context, query string, args []driver.NamedValue) (driver.Result, error) {
	c.state.mu.Lock()
	defer c.state.mu.Unlock()

	upper := strings.ToUpper(strings.TrimSpace(query))
	if strings.HasPrefix(upper, "SAVEPOINT ") {
		sp := strings.TrimSpace(query[len("SAVEPOINT "):])
		if c.inTx {
			cp := make(map[int64]string, len(c.txRows))
			for k, v := range c.txRows {
				cp[k] = v
			}
			c.savepoints[sp] = cp
		}
		return driver.RowsAffected(0), nil
	}
	if strings.HasPrefix(upper, "ROLLBACK TO SAVEPOINT ") {
		sp := strings.TrimSpace(query[len("ROLLBACK TO SAVEPOINT "):])
		if c.inTx {
			if snap, ok := c.savepoints[sp]; ok {
				cp := make(map[int64]string, len(snap))
				for k, v := range snap {
					cp[k] = v
				}
				c.txRows = cp
			}
		}
		return driver.RowsAffected(0), nil
	}
	if strings.HasPrefix(upper, "RELEASE SAVEPOINT ") {
		sp := strings.TrimSpace(query[len("RELEASE SAVEPOINT "):])
		delete(c.savepoints, sp)
		return driver.RowsAffected(0), nil
	}

	target := c.visibleRowsLocked()
	switch {
	case strings.HasPrefix(upper, "UPDATE "):
		if len(args) != 2 {
			return nil, fmt.Errorf("expected 2 args for UPDATE, got %d", len(args))
		}
		newVal := fmt.Sprintf("%v", args[0].Value)
		id, _ := toInt64(args[1].Value)
		if _, ok := target[id]; !ok {
			return driver.RowsAffected(0), nil
		}
		target[id] = newVal
		return driver.RowsAffected(1), nil

	case strings.HasPrefix(upper, "INSERT INTO "):
		if len(args) != 2 {
			return nil, fmt.Errorf("expected 2 args for INSERT, got %d", len(args))
		}
		id, _ := toInt64(args[0].Value)
		val := fmt.Sprintf("%v", args[1].Value)
		if _, exists := target[id]; exists {
			return nil, errors.New("duplicate key")
		}
		target[id] = val
		return driver.RowsAffected(1), nil

	case strings.HasPrefix(upper, "DELETE FROM "):
		if len(args) != 1 {
			return nil, fmt.Errorf("expected 1 arg for DELETE, got %d", len(args))
		}
		id, _ := toInt64(args[0].Value)
		if _, exists := target[id]; !exists {
			return driver.RowsAffected(0), nil
		}
		delete(target, id)
		return driver.RowsAffected(1), nil
	}
	return driver.RowsAffected(0), nil
}

func (c *memSQLConn) QueryContext(_ context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	c.state.mu.Lock()
	defer c.state.mu.Unlock()

	upper := strings.ToUpper(strings.TrimSpace(query))

	// Wide-table SELECT test
	if c.wideColTest > 0 && strings.HasPrefix(upper, "SELECT WIDE") {
		cols := make([]string, c.wideColTest)
		row := make([]driver.Value, c.wideColTest)
		for i := 0; i < c.wideColTest; i++ {
			cols[i] = fmt.Sprintf("c_%04d", i+1)
			row[i] = fmt.Sprintf("v_%d", i+1)
		}
		return &memSQLRows{cols: cols, data: [][]driver.Value{row}}, nil
	}

	// Catalog object listing (Postgres dialect)
	if strings.Contains(upper, "FROM PG_CATALOG.PG_CLASS") && strings.Contains(upper, "OBJ_DESCRIPTION") {
		return &memSQLRows{
			cols: []string{"current_database", "nspname", "relname", "type", "comment"},
			data: [][]driver.Value{
				{"appdb", "public", "accounts", "TABLE", "Accounts table"},
			},
		}, nil
	}

	// Catalog inspectPostgres (23 columns matching updated inspectPostgres query!)
	if strings.Contains(upper, "PG_CATALOG.FORMAT_TYPE") && strings.Contains(upper, "T.TYPTYPE::TEXT") {
		return &memSQLRows{
			cols: []string{
				"oid", "relkind", "relpers", "hasrules", "hassub",
				"attname", "attnum", "nspname", "typname", "typtype", "typcat", "fmttype",
				"typid", "typmod", "attcoll", "notnull", "attgen", "attident",
				"pkseq", "indimm", "defmd5", "restricted", "seqdef",
			},
			data: [][]driver.Value{
				{"1001", "r", "p", false, false, "id", int64(1), "pg_catalog", "int8", "b", "N", "bigint", "20", int64(-1), "0", true, "", "", int64(1), true, "", false, false},
				{"1001", "r", "p", false, false, "name", int64(2), "pg_catalog", "text", "b", "S", "text", "25", int64(-1), "100", false, "", "", int64(0), true, "", false, false},
			},
		}, nil
	}

	// Dump / ExtendedObjects queries
	if strings.Contains(upper, "FROM INFORMATION_SCHEMA.EVENTS") {
		return &memSQLRows{
			cols: []string{"EVENT_NAME", "EVENT_TYPE", "INTERVAL_VALUE", "INTERVAL_FIELD", "EXECUTE_AT", "STATUS", "EVENT_DEFINITION"},
			data: [][]driver.Value{
				{"purge_stale_logs", "RECURRING", "1", "DAY", "", "ENABLED", "DELETE FROM logs WHERE created_at < NOW() - INTERVAL 30 DAY"},
			},
		}, nil
	}
	if strings.Contains(upper, "SHOW CREATE EVENT") {
		return &memSQLRows{
			cols: []string{"Event", "sql_mode", "time_zone", "Create Event"},
			data: [][]driver.Value{
				{"purge_stale_logs", "STRICT_TRANS_TABLES", "SYSTEM", "CREATE EVENT `purge_stale_logs` ON SCHEDULE EVERY 1 DAY DO DELETE FROM logs"},
			},
		}, nil
	}
	if strings.Contains(upper, "FROM PG_CATALOG.PG_SEQUENCES") {
		if strings.Contains(upper, "DATA_TYPE") {
			return &memSQLRows{
				cols: []string{"schemaname", "sequencename", "data_type", "start_value", "increment_by", "last_value"},
				data: [][]driver.Value{
					{"public", "accounts_id_seq", "bigint", "1", "1", "42"},
				},
			}, nil
		}
		return &memSQLRows{
			cols: []string{"schemaname", "sequencename", "start_value", "last_value"},
			data: [][]driver.Value{
				{"public", "accounts_id_seq", "1", "42"},
			},
		}, nil
	}
	if strings.Contains(upper, "PG_GET_VIEWDEF(C.OID)") && strings.Contains(upper, "AND C.RELKIND::TEXT =") {
		if len(args) >= 3 && fmt.Sprintf("%v", args[2].Value) == "v" {
			return &memSQLRows{
				cols: []string{"oid", "relpers", "partkey", "partbound", "viewdef", "pns", "pname"},
				data: [][]driver.Value{{int64(2002), "p", nil, nil, "SELECT id, name FROM public.accounts", nil, nil}},
			}, nil
		}
		return &memSQLRows{
			cols: []string{"oid", "relpers", "partkey", "partbound", "viewdef", "pns", "pname"},
			data: [][]driver.Value{{int64(1001), "p", nil, nil, nil, nil, nil}},
		}, nil
	}
	if strings.Contains(upper, "C.RELKIND IN ('R', 'P')") {
		return &memSQLRows{
			cols: []string{"relname", "rtype"},
			data: [][]driver.Value{{"accounts", "TABLE"}},
		}, nil
	}
	if strings.Contains(upper, "C.RELKIND IN ('V', 'M')") {
		return &memSQLRows{
			cols: []string{"relname", "vtype"},
			data: [][]driver.Value{{"active_accounts_v", "VIEW"}},
		}, nil
	}
	if strings.Contains(upper, "FROM PG_CATALOG.PG_ATTRIBUTE A") && strings.Contains(upper, "PG_GET_EXPR") {
		return &memSQLRows{
			cols: []string{"attname", "fmttype", "notnull", "expr", "ident", "gen", "collns", "collname"},
			data: [][]driver.Value{
				{"id", "bigint", true, "nextval('accounts_id_seq'::regclass)", "", "", nil, nil},
				{"name", "text", false, nil, "", "", nil, nil},
			},
		}, nil
	}
	if strings.Contains(upper, "FROM PG_CATALOG.PG_CONSTRAINT") || strings.Contains(upper, "FROM PG_CATALOG.PG_INDEXES") {
		return &memSQLRows{cols: []string{"a", "b"}, data: nil}, nil
	}
	if strings.Contains(upper, "FROM PG_CATALOG.PG_PROC P") {
		return &memSQLRows{
			cols: []string{"nspname", "proname", "prokind", "args", "ret", "def"},
			data: [][]driver.Value{
				{"public", "normalize_account_name", "f", "v text", "text", "CREATE OR REPLACE FUNCTION public.normalize_account_name(v text) RETURNS text LANGUAGE sql AS $$ SELECT trim(v); $$"},
			},
		}, nil
	}
	if strings.Contains(upper, "FROM PG_CATALOG.PG_TRIGGER T") {
		return &memSQLRows{
			cols: []string{"nspname", "tgname", "relname", "def"},
			data: [][]driver.Value{
				{"public", "trg_accounts_audit", "accounts", "CREATE TRIGGER trg_accounts_audit AFTER INSERT ON public.accounts FOR EACH ROW EXECUTE FUNCTION public.audit_fn()"},
			},
		}, nil
	}

	// Data queries against "public"."accounts"
	target := c.visibleRowsLocked()
	if strings.Contains(upper, `"ACCOUNTS"`) {
		if strings.Contains(upper, "WHERE") && len(args) == 1 {
			id, _ := toInt64(args[0].Value)
			val, ok := target[id]
			if !ok {
				return &memSQLRows{cols: []string{"name"}, data: nil}, nil
			}
			if strings.Contains(upper, "XMIN::PG_CATALOG.TEXT") {
				return &memSQLRows{
					cols: []string{"deltok", "id", "name"},
					data: [][]driver.Value{{"1:1", id, val}},
				}, nil
			}
			whereIdx := strings.Index(upper, "WHERE")
			selectClause := upper[:whereIdx]
			if strings.Contains(selectClause, `"ID"`) && strings.Contains(selectClause, `"NAME"`) {
				return &memSQLRows{
					cols: []string{"id", "name"},
					data: [][]driver.Value{{id, val}},
				}, nil
			}
			return &memSQLRows{
				cols: []string{"name"},
				data: [][]driver.Value{{val}},
			}, nil
		}

		// Full table scan (sorted by id)
		var ids []int64
		for id := range target {
			ids = append(ids, id)
		}
		for i := 0; i < len(ids); i++ {
			for j := i + 1; j < len(ids); j++ {
				if ids[j] < ids[i] {
					ids[i], ids[j] = ids[j], ids[i]
				}
			}
		}
		withTok := strings.Contains(upper, "XMIN::PG_CATALOG.TEXT")
		var cols []string
		if withTok {
			cols = []string{"deltok", "id", "name"}
		} else {
			cols = []string{"id", "name"}
		}
		var rows [][]driver.Value
		for _, id := range ids {
			if withTok {
				rows = append(rows, []driver.Value{fmt.Sprintf("tx:%d", id), id, target[id]})
			} else {
				rows = append(rows, []driver.Value{id, target[id]})
			}
		}
		return &memSQLRows{cols: cols, data: rows}, nil
	}

	return &memSQLRows{cols: []string{"ok"}, data: [][]driver.Value{{int64(1)}}}, nil
}

func toInt64(v any) (int64, bool) {
	switch x := v.(type) {
	case int64:
		return x, true
	case int:
		return int64(x), true
	case string:
		n, err := strconv.ParseInt(x, 10, 64)
		return n, err == nil
	default:
		return 0, false
	}
}

type memSQLStmt struct {
	conn  *memSQLConn
	query string
}

func (s *memSQLStmt) Close() error  { return nil }
func (s *memSQLStmt) NumInput() int { return -1 }
func (s *memSQLStmt) Exec(args []driver.Value) (driver.Result, error) {
	nv := make([]driver.NamedValue, len(args))
	for i, a := range args {
		nv[i] = driver.NamedValue{Ordinal: i + 1, Value: a}
	}
	return s.conn.ExecContext(context.Background(), s.query, nv)
}
func (s *memSQLStmt) Query(args []driver.Value) (driver.Rows, error) {
	nv := make([]driver.NamedValue, len(args))
	for i, a := range args {
		nv[i] = driver.NamedValue{Ordinal: i + 1, Value: a}
	}
	return s.conn.QueryContext(context.Background(), s.query, nv)
}

type memSQLRows struct {
	cols []string
	data [][]driver.Value
	idx  int
}

func (r *memSQLRows) Columns() []string { return r.cols }
func (r *memSQLRows) Close() error      { return nil }
func (r *memSQLRows) Next(dest []driver.Value) error {
	if r.idx >= len(r.data) {
		return io.EOF
	}
	copy(dest, r.data[r.idx])
	r.idx++
	return nil
}

var memDriverSeq atomic.Uint64

func openStatefulMemDB(t *testing.T, initial map[int64]string, dsn string) (*sql.DB, *memTableState) {
	t.Helper()
	st := &memTableState{rows: make(map[int64]string, len(initial))}
	for k, v := range initial {
		st.rows[k] = v
	}
	drvName := fmt.Sprintf("fastshell_mem_sql_%d", memDriverSeq.Add(1))
	sql.Register(drvName, &memSQLDriver{state: st})
	db, err := sql.Open(drvName, dsn)
	if err != nil {
		t.Fatalf("sql.Open mem driver: %v", err)
	}
	db.SetMaxOpenConns(8)
	t.Cleanup(func() { _ = db.Close() })
	return db, st
}

func attachTestSessionDB(w *Worker, db *sql.DB, dbName, groupKey string) {
	w.session.mu.Lock()
	w.session.db = db
	w.session.database = dbName
	w.session.resolvedCatalog = dbName
	w.session.groupKey = groupKey
	w.session.editsEnabled = true
	w.session.mu.Unlock()
}

func decodeTableDataSnapshotID(t *testing.T, frame []byte) uint32 {
	t.Helper()
	if len(frame) < HeaderSize || frame[9] != 0 {
		t.Fatalf("unexpected non-OK frame status=%d len=%d", frame[9], len(frame))
	}
	r := NewWireReader(frame[HeaderSize:])
	snapID, err := r.ReadU32()
	if err != nil || snapID == 0 {
		t.Fatalf("expected non-zero snapshotID, got %d err=%v", snapID, err)
	}
	return snapID
}

func TestManualTransactionNoSplitBrainSingleAndDualLane(t *testing.T) {
	db, state := openStatefulMemDB(t, map[int64]string{
		1: "Alice",
		2: "Bob",
	}, "")

	// Simulate Tauri / Swift dual-lane Broker setup: browse_lane (1) + query_lane (2) sharing groupKey
	broker := NewBroker(EnginePostgres, io.Discard)
	defer broker.Shutdown()

	browseWorker := NewWorker(EnginePostgres, broker.memory)
	queryWorker := NewWorker(EnginePostgres, broker.memory)
	attachTestSessionDB(browseWorker, db, "appdb", "pg-group-1")
	attachTestSessionDB(queryWorker, db, "appdb", "pg-group-1")

	broker.mu.Lock()
	broker.lanes[1] = &laneState{id: 1, worker: browseWorker, ctx: context.Background(), cancelLane: func() {}}
	broker.lanes[2] = &laneState{id: 2, worker: queryWorker, ctx: context.Background(), cancelLane: func() {}}
	broker.mu.Unlock()

	browseWorker.session.SetTxHooks(
		func() *Session { return broker.findPeerTxSession(1, "pg-group-1") },
		func() { broker.invalidateSiblingSnapshots(1, "pg-group-1") },
	)
	queryWorker.session.SetTxHooks(
		func() *Session { return broker.findPeerTxSession(2, "pg-group-1") },
		func() { broker.invalidateSiblingSnapshots(2, "pg-group-1") },
	)

	ctx := context.Background()

	// 1. Load catalog object handle 0 ("public"."accounts") on browse_lane
	var objReq WireWriter
	objReq.WriteI64(0)
	objRep := browseWorker.Handle(ctx, 1, 1, OpObjectPage, objReq.Bytes())
	if objRep[9] != 0 {
		t.Fatalf("OpObjectPage failed with status %d", objRep[9])
	}

	// 2. Start manual transaction on query_lane (via SQL "BEGIN;" in OpQueryEx!)
	var beginReq WireWriter
	beginReq.WriteText("BEGIN;")
	beginReq.WriteU32(100)
	beginReq.WriteU32(0)
	beginRep := queryWorker.Handle(ctx, 2, 2, OpQueryEx, beginReq.Bytes())
	if beginRep[9] != 0 || !queryWorker.session.HasOwnTransaction() || !browseWorker.session.InTransaction() {
		t.Fatalf("expected BEGIN on query_lane to activate manual transaction across paired browse_lane")
	}

	// 3. Browse table on browse_lane -> get snapshotID
	buildPagePayload := func() []byte {
		var pw WireWriter
		pw.WriteI32(0)  // handle 0
		pw.WriteI32(0)  // offset
		pw.WriteI32(50) // size
		pw.WriteBool(false)
		pw.WriteI32(0) // filters
		pw.WriteI32(0) // sorts
		pw.WriteBool(true)
		pw.WriteBool(true)
		pw.WriteBool(true)
		return pw.Bytes()
	}
	snap1 := decodeTableDataSnapshotID(t, browseWorker.Handle(ctx, 3, 1, OpTableData, buildPagePayload()))

	// 4. Perform grid cell edit (OpApplyEdit) AND row insert (OpApplyInsert) AND batch edit (OpApplyBatchEdit) on browse_lane!
	var editReq WireWriter
	editReq.WriteU32(snap1)
	editReq.WriteI32(0) // row 0 (id=1, Alice)
	editReq.WriteI32(1) // col 1 (name)
	editReq.WriteBool(false)
	editReq.WriteText("Alice-Uncommitted")
	editRep := browseWorker.Handle(ctx, 4, 1, OpApplyEdit, editReq.Bytes())
	if editRep[9] != 0 {
		t.Fatalf("OpApplyEdit inside manual tx failed with status %d", editRep[9])
	}

	var insReq WireWriter
	insReq.WriteI32(0) // handle 0
	insReq.WriteI32(2) // 2 columns
	insReq.WriteI32(0)
	insReq.WriteBool(false)
	insReq.WriteText("3")
	insReq.WriteI32(1)
	insReq.WriteBool(false)
	insReq.WriteText("Charlie-Uncommitted")
	insRep := browseWorker.Handle(ctx, 5, 1, OpApplyInsert, insReq.Bytes())
	if insRep[9] != 0 {
		t.Fatalf("OpApplyInsert inside manual tx failed with status %d", insRep[9])
	}

	snap2 := decodeTableDataSnapshotID(t, browseWorker.Handle(ctx, 6, 1, OpTableData, buildPagePayload()))
	var batchEditReq WireWriter
	batchEditReq.WriteU32(snap2)
	batchEditReq.WriteI32(1)
	batchEditReq.WriteI32(1) // row 1 (id=2, Bob)
	batchEditReq.WriteI32(1) // col 1 (name)
	batchEditReq.WriteBool(false)
	batchEditReq.WriteText("Bob-Uncommitted")
	if rep := browseWorker.Handle(ctx, 7, 1, OpApplyBatchEdit, batchEditReq.Bytes()); rep[9] != 0 {
		t.Fatalf("OpApplyBatchEdit inside manual tx failed with status %d", rep[9])
	}

	// CRITICAL ASSERTION A: Global committed table state MUST STILL BE UNCHANGED (not auto-committed!)
	state.mu.Lock()
	if len(state.rows) != 2 || state.rows[1] != "Alice" || state.rows[2] != "Bob" {
		state.mu.Unlock()
		t.Fatalf("SPLIT-BRAIN BUG: grid mutations auto-committed outside active manual transaction! state=%+v", state.rows)
	}
	state.mu.Unlock()

	// 5. Rollback manual transaction on query_lane -> ALL browse_lane grid edits/inserts MUST vanish!
	var rbReq WireWriter
	rbReq.WriteText("rollback")
	if rep := queryWorker.Handle(ctx, 8, 2, OpTxControl, rbReq.Bytes()); rep[9] != 0 {
		t.Fatalf("OpTxControl rollback failed: status %d", rep[9])
	}
	state.mu.Lock()
	if len(state.rows) != 2 || state.rows[1] != "Alice" || state.rows[2] != "Bob" {
		state.mu.Unlock()
		t.Fatalf("expected state after ROLLBACK to remain {1:Alice, 2:Bob}, got %+v", state.rows)
	}
	state.mu.Unlock()

	// 6. Now test COMMIT flow: Begin -> Grid Edit -> Commit -> Committed!
	var beginTxReq WireWriter
	beginTxReq.WriteText("begin")
	if rep := queryWorker.Handle(ctx, 9, 2, OpTxControl, beginTxReq.Bytes()); rep[9] != 0 {
		t.Fatalf("OpTxControl begin failed")
	}
	snap3 := decodeTableDataSnapshotID(t, browseWorker.Handle(ctx, 10, 1, OpTableData, buildPagePayload()))
	var editReq2 WireWriter
	editReq2.WriteU32(snap3)
	editReq2.WriteI32(0)
	editReq2.WriteI32(1)
	editReq2.WriteBool(false)
	editReq2.WriteText("Alice-Committed")
	if rep := browseWorker.Handle(ctx, 11, 1, OpApplyEdit, editReq2.Bytes()); rep[9] != 0 {
		t.Fatalf("OpApplyEdit failed")
	}
	var commitReq WireWriter
	commitReq.WriteText("commit")
	if rep := queryWorker.Handle(ctx, 12, 2, OpTxControl, commitReq.Bytes()); rep[9] != 0 {
		t.Fatalf("OpTxControl commit failed")
	}
	state.mu.Lock()
	finalAlice := state.rows[1]
	state.mu.Unlock()
	if finalAlice != "Alice-Committed" {
		t.Fatalf("expected COMMIT to persist grid edit 'Alice-Committed', got %q", finalAlice)
	}
}
