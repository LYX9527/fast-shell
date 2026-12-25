package sqlplugin

import (
	"context"
	"database/sql"
	"errors"
	"sync"
	"time"
)

const (
	LaneLimit        = 128
	RequestByteQuota = 64 * 1024 * 1024
	TxIdleTimeout    = 15 * time.Minute
)

type ExecQuerier interface {
	QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error)
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
}

type Session struct {
	Engine          Engine
	mu              sync.Mutex
	db              *sql.DB
	txConn          *sql.Conn
	tx              *sql.Tx
	txCancel        context.CancelFunc
	txTimer         *time.Timer
	txGen           uint64
	database        string
	resolvedCatalog string
	hasCustomCA     bool
	editsEnabled    bool
	closed          bool
}

func NewSession(engine Engine) *Session {
	return &Session{Engine: engine, editsEnabled: true}
}

func (s *Session) Connect(ctx context.Context, params ConnParams) error {
	db, resolved, err := OpenDatabase(ctx, params)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		_ = db.Close()
		return Reject(ErrLaneClosed)
	}
	s.db = db
	s.database = params.Database
	s.resolvedCatalog = resolved
	s.hasCustomCA = params.CustomCA != nil
	s.editsEnabled = true
	return nil
}

func (s *Session) Connected() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.closed && s.db != nil
}

func (s *Session) DB() *sql.DB {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.db
}

func (s *Session) ActiveExecQuerier() (ExecQuerier, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.db == nil {
		return nil, false
	}
	if s.tx != nil && s.txConn != nil {
		if s.txTimer != nil {
			s.txTimer.Reset(TxIdleTimeout)
		}
		return s.tx, true
	}
	return s.db, false
}

func (s *Session) InTransaction() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.closed && s.txConn != nil && s.tx != nil
}

func (s *Session) BeginTx(ctx context.Context) error {
	s.mu.Lock()
	if s.closed || s.db == nil {
		s.mu.Unlock()
		return Reject(ErrLaneClosed)
	}
	if s.txConn != nil || s.tx != nil {
		s.mu.Unlock()
		return RejectSQL(ErrQuery, "25001", 0, "transaction is already active on this lane")
	}
	db := s.db
	s.mu.Unlock()

	qctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	conn, err := db.Conn(qctx)
	if err != nil {
		return s.WrapError(err)
	}

	txCtx, txCancel := context.WithCancel(context.Background())
	tx, err := conn.BeginTx(txCtx, nil)
	if err != nil {
		txCancel()
		_ = conn.Close()
		return s.WrapError(err)
	}

	s.mu.Lock()
	if s.closed || s.txConn != nil {
		s.mu.Unlock()
		_ = tx.Rollback()
		txCancel()
		_ = conn.Close()
		if s.closed {
			return Reject(ErrLaneClosed)
		}
		return RejectSQL(ErrQuery, "25001", 0, "transaction is already active on this lane")
	}
	s.txConn = conn
	s.tx = tx
	s.txCancel = txCancel
	s.txGen++
	gen := s.txGen
	s.txTimer = time.AfterFunc(TxIdleTimeout, func() {
		s.rollbackOnIdleTimeout(gen)
	})
	s.mu.Unlock()
	return nil
}

func (s *Session) CommitTx(ctx context.Context) error {
	_ = ctx
	tx, conn, txCancel := s.detachTx()
	if tx == nil || conn == nil {
		return RejectSQL(ErrQuery, "25P01", 0, "no active transaction to commit")
	}
	err := tx.Commit()
	if txCancel != nil {
		txCancel()
	}
	_ = conn.Close()
	if err != nil {
		return s.WrapError(err)
	}
	return nil
}

func (s *Session) RollbackTx(ctx context.Context) error {
	_ = ctx
	tx, conn, txCancel := s.detachTx()
	if tx == nil || conn == nil {
		return nil
	}
	err := tx.Rollback()
	if txCancel != nil {
		txCancel()
	}
	_ = conn.Close()
	if err != nil && !errors.Is(err, sql.ErrTxDone) {
		return s.WrapError(err)
	}
	return nil
}

func (s *Session) detachTx() (*sql.Tx, *sql.Conn, context.CancelFunc) {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx := s.tx
	conn := s.txConn
	txCancel := s.txCancel
	if s.txTimer != nil {
		s.txTimer.Stop()
		s.txTimer = nil
	}
	s.tx = nil
	s.txConn = nil
	s.txCancel = nil
	s.txGen++
	return tx, conn, txCancel
}

func (s *Session) rollbackOnIdleTimeout(gen uint64) {
	s.mu.Lock()
	if s.closed || s.txGen != gen || s.tx == nil {
		s.mu.Unlock()
		return
	}
	tx := s.tx
	conn := s.txConn
	txCancel := s.txCancel
	s.txTimer = nil
	s.tx = nil
	s.txConn = nil
	s.txCancel = nil
	s.txGen++
	s.mu.Unlock()

	_ = tx.Rollback()
	if txCancel != nil {
		txCancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
}

func (s *Session) Database() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.database
}

func (s *Session) ResolvedCatalog() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.resolvedCatalog
}

func (s *Session) DisableEdits() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.editsEnabled = false
}

func (s *Session) EditContext() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.closed && s.db != nil && s.editsEnabled
}

func (s *Session) QueryContext(parent context.Context, seconds int) (context.Context, context.CancelFunc) {
	return context.WithTimeout(parent, time.Duration(seconds)*time.Second)
}

func (s *Session) WrapError(err error) error {
	s.mu.Lock()
	ca := s.hasCustomCA
	db := s.db
	closed := s.closed
	s.mu.Unlock()

	classified := ClassifySQLError(s.Engine, err, false, ca)
	if !closed && IsConnectionLostError(s.Engine, err) {
		dead := db == nil
		if !dead {
			pctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
			if pingErr := db.PingContext(pctx); pingErr != nil {
				dead = true
			}
			cancel()
		}
		if dead {
			s.Close()
			detail := sanitizeSQLDetail(err.Error())
			var rej *RejectedError
			if errors.As(classified, &rej) && rej.Detail != "" {
				detail = rej.Detail
			}
			return RejectSQL(ErrLaneClosed, "", 0, detail)
		}
	}
	return classified
}

func (s *Session) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	tx := s.tx
	conn := s.txConn
	txCancel := s.txCancel
	if s.txTimer != nil {
		s.txTimer.Stop()
		s.txTimer = nil
	}
	s.tx = nil
	s.txConn = nil
	s.txCancel = nil
	s.txGen++
	db := s.db
	s.db = nil
	s.mu.Unlock()

	if tx != nil {
		_ = tx.Rollback()
	}
	if txCancel != nil {
		txCancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
	if db != nil {
		_ = db.Close()
	}
}

type Worker struct {
	session     *Session
	catalog     *Catalog
	snapshots   *Snapshots
	rules       *MutationRules
	grid        *Grid
	mutations   *Mutations
	aiReads     int
	executedSQL bool
}

func NewWorker(engine Engine, mem *RetainedMemory) *Worker {
	sess := NewSession(engine)
	cat := NewCatalog(sess, mem)
	snaps := NewSnapshots(mem)
	rules := NewMutationRules(sess)
	grid := NewGrid(sess, cat, snaps, rules)
	muts := NewMutations(sess, cat, snaps, rules)
	return &Worker{
		session:   sess,
		catalog:   cat,
		snapshots: snaps,
		rules:     rules,
		grid:      grid,
		mutations: muts,
	}
}

func (w *Worker) Cleanup() {
	w.mutations.ClearBrowseState()
	w.catalog.Clear()
	w.session.Close()
}

func (w *Worker) Handle(ctx context.Context, reqID, laneID uint32, op uint8, payload []byte) []byte {
	out, err := w.dispatch(ctx, reqID, laneID, op, payload)
	if err == nil {
		return out
	}
	var rej *RejectedError
	if !errors.As(err, &rej) {
		wrapped := w.session.WrapError(err)
		if !errors.As(wrapped, &rej) {
			code := uint8(ErrQuery)
			if op == OpConnect {
				code = ErrConnect
			}
			rej = &RejectedError{Code: code}
		}
	}
	rep := NewReplyWriter(reqID, laneID, rej.Code)
	if rej.Code == ErrConnect || rej.Code == ErrQuery {
		rep.WriteText(rej.SQLState)
		rep.WriteI32(rej.VendorCode)
		if rej.Detail != "" {
			rep.WriteText(rej.Detail)
		}
	} else if rej.Code == ErrLaneClosed && rej.Detail != "" {
		rep.WriteText(rej.Detail)
	}
	return rep.Bytes()
}

func (w *Worker) dispatch(ctx context.Context, reqID, laneID uint32, op uint8, payload []byte) ([]byte, error) {
	if ctx.Err() != nil {
		return nil, Reject(ErrLaneClosed)
	}
	if op != OpConnect && !w.session.Connected() {
		return nil, Reject(ErrInvalid)
	}
	in := NewWireReader(payload)
	body := NewReplyWriter(reqID, laneID, 0)

	switch op {
	case OpConnect:
		connParams, err := parseOpConnectPayload(w.session.Engine, in)
		if err != nil {
			return nil, err
		}
		if err := w.session.Connect(ctx, connParams); err != nil {
			return nil, err
		}

	case OpObjects, OpObjectPage:
		paging := op == OpObjectPage
		var cursor int64
		if paging {
			if in.Remaining() != 8 {
				return nil, Reject(ErrInvalid)
			}
			var err error
			cursor, err = in.ReadI64()
			if err != nil {
				return nil, err
			}
		}
		comments := paging
		if !paging && in.Remaining() > 0 {
			var err error
			comments, err = in.ReadBool()
			if err != nil {
				return nil, err
			}
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		if err := w.catalog.WriteObjects(ctx, body, comments, cursor, paging); err != nil {
			return nil, err
		}
		if cursor == 0 {
			w.mutations.ClearBrowseState()
		}

	case OpColumns, OpDDL:
		if in.Remaining() < 4 || in.Remaining() > 5 {
			return nil, Reject(ErrInvalid)
		}
		handle, err := in.ReadI32()
		if err != nil {
			return nil, err
		}
		preserve := false
		if in.Remaining() > 0 {
			preserve, err = in.ReadBool()
			if err != nil {
				return nil, err
			}
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		if !preserve {
			w.mutations.ClearBrowseState()
		}
		obj, err := w.catalog.Object(handle)
		if err != nil {
			return nil, err
		}
		if op == OpColumns {
			if err := w.catalog.WriteColumns(ctx, body, obj); err != nil {
				return nil, err
			}
		} else {
			if err := w.catalog.WriteDDL(ctx, body, obj); err != nil {
				return nil, err
			}
		}

	case OpMySQLAISchema:
		handle, err := in.ReadI32()
		if err != nil {
			return nil, err
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		obj, err := w.catalog.Object(handle)
		if err != nil {
			return nil, err
		}
		if err := WriteMySQLAISchema(ctx, w.session, obj, body); err != nil {
			return nil, err
		}

	case OpMySQLAIDiscover:
		tCountRaw, err := in.ReadU8()
		if err != nil {
			return nil, err
		}
		tCount, err := Bounded(int(tCountRaw), 0, 12)
		if err != nil {
			return nil, err
		}
		tables := make([]ObjectRef, 0, tCount)
		for i := 0; i < tCount; i++ {
			h, err := in.ReadI32()
			if err != nil {
				return nil, err
			}
			obj, err := w.catalog.Object(h)
			if err != nil {
				return nil, err
			}
			tables = append(tables, obj)
		}
		termCountRaw, err := in.ReadU8()
		if err != nil {
			return nil, err
		}
		termCount, err := Bounded(int(termCountRaw), 0, 8)
		if err != nil {
			return nil, err
		}
		terms := make([]string, 0, termCount)
		for i := 0; i < termCount; i++ {
			term, err := in.ReadText(60, false)
			if err != nil {
				return nil, err
			}
			terms = append(terms, term)
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		if err := DiscoverMySQLAI(ctx, w.session, tables, terms, body); err != nil {
			return nil, err
		}

	case OpMySQLAISample:
		if w.session.Engine != EngineMySQL || w.executedSQL || w.aiReads >= 24 {
			return nil, Reject(ErrInvalid)
		}
		handle, err := in.ReadI32()
		if err != nil {
			return nil, err
		}
		obj, err := w.catalog.Object(handle)
		if err != nil {
			return nil, err
		}
		rowLimitRaw, err := in.ReadU16()
		if err != nil {
			return nil, err
		}
		rowLimit, err := Bounded(int(rowLimitRaw), 0, 4096)
		if err != nil {
			return nil, err
		}
		cCountRaw, err := in.ReadU8()
		if err != nil {
			return nil, err
		}
		cCount, err := Bounded(int(cCountRaw), 1, aiColumnCap)
		if err != nil {
			return nil, err
		}
		cols := make([]string, 0, cCount)
		for i := 0; i < cCount; i++ {
			cname, err := in.ReadText(128, false)
			if err != nil {
				return nil, err
			}
			cols = append(cols, cname)
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		w.aiReads++
		if err := SampleMySQLAI(ctx, w.session, obj, cols, rowLimit, body); err != nil {
			return nil, err
		}

	case OpPreview:
		handle, err := in.ReadI32()
		if err != nil {
			return nil, err
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		obj, err := w.catalog.Object(handle)
		if err != nil {
			return nil, err
		}
		res, err := w.grid.Preview(ctx, obj)
		if err != nil {
			return nil, err
		}
		WriteResult(body, res)

	case OpExecute:
		sqlText, err := in.ReadText(64*1024, false)
		if err != nil {
			return nil, err
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		w.executedSQL = true
		w.mutations.ClearBrowseState()
		w.session.DisableEdits()
		res, err := w.grid.Execute(ctx, sqlText, false)
		if err != nil {
			return nil, err
		}
		WriteResult(body, res)

	case OpDatabases, OpDatabasePage:
		paging := op == OpDatabasePage
		var cursor int64
		if paging {
			if in.Remaining() != 8 {
				return nil, Reject(ErrInvalid)
			}
			var err error
			cursor, err = in.ReadI64()
			if err != nil {
				return nil, err
			}
		}
		if err := in.RequireEnd(); err != nil {
			return nil, err
		}
		if err := w.catalog.WriteDatabases(ctx, body, cursor, paging); err != nil {
			return nil, err
		}
		if cursor == 0 {
			w.mutations.ClearBrowseState()
		}

	case OpTableData:
		w.mutations.ClearPlan()
		if err := w.grid.TableData(ctx, in, body); err != nil {
			return nil, err
		}

	case OpPlanEdit, OpApplyEdit:
		w.mutations.ClearPlan()
		if err := w.mutations.Edit(ctx, in, body, op == OpApplyEdit); err != nil {
			return nil, err
		}

	case OpPlanInsert, OpApplyInsert, OpPlanDelete, OpApplyDelete:
		if err := w.mutations.Mutate(ctx, in, body, op); err != nil {
			return nil, err
		}

	case OpPlanBatchEdit, OpApplyBatchEdit:
		w.mutations.ClearPlan()
		if err := w.mutations.BatchEdit(ctx, in, body, op == OpApplyBatchEdit); err != nil {
			return nil, err
		}

	case OpPlanBatchInsert, OpApplyBatchInsert:
		w.mutations.ClearPlan()
		if err := w.mutations.BatchInsert(ctx, in, body, op == OpApplyBatchInsert); err != nil {
			return nil, err
		}

	case OpQueryEx:
		sqlText, maxRows, offset, err := parseQueryExRequest(in)
		if err != nil {
			return nil, err
		}
		w.executedSQL = true
		res, err := w.grid.QueryEx(ctx, sqlText, maxRows, offset)
		if err != nil {
			return nil, err
		}
		WriteResult(body, res)

	case OpTxControl:
		if err := handleTxControl(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpExportData:
		if err := handleExportData(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpRunSQLFile:
		w.executedSQL = true
		w.mutations.ClearBrowseState()
		if err := handleRunSQLFile(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpImportData:
		w.mutations.ClearBrowseState()
		if err := handleImportData(ctx, w.session, w.catalog, in, body); err != nil {
			return nil, err
		}

	case OpTableStructure:
		if err := w.catalog.WriteTableStructure(ctx, in, body); err != nil {
			return nil, err
		}

	case OpProcessList:
		if err := handleProcessList(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpKillProcess:
		if err := handleKillProcess(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpAISchemaUniversal:
		if err := handleAISchemaUniversal(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpAISampleUniversal:
		if err := handleAISampleUniversal(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpManageIndexOrFK:
		w.mutations.ClearBrowseState()
		if err := w.catalog.ManageIndexOrFK(ctx, in, body); err != nil {
			return nil, err
		}

	case OpFetchFullLob:
		if err := handleFetchFullLob(ctx, w.session, w.catalog, in, body); err != nil {
			return nil, err
		}

	case OpListExtendedObjects:
		if err := handleListExtendedObjects(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpExplainQuery:
		if err := handleExplainQuery(ctx, w.session, in, body); err != nil {
			return nil, err
		}

	case OpDumpDatabase:
		if err := handleDumpDatabase(ctx, w.session, w.catalog, in, body); err != nil {
			return nil, err
		}

	case OpDiffSchemas:
		if err := handleDiffSchemas(ctx, w.session, w.catalog, in, body); err != nil {
			return nil, err
		}

	default:
		return nil, Reject(ErrInvalid)
	}

	limit := ReplyMax
	if IsGridReply(op) {
		limit = GridReplyMax
	}
	if body.Len() > limit {
		return nil, Reject(ErrRange)
	}
	return body.Bytes(), nil
}
