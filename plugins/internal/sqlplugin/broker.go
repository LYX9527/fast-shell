package sqlplugin

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

const (
	LaneLimit        = 128
	RequestByteQuota = 12 * 1024 * 1024
)

type Session struct {
	Engine          Engine
	mu              sync.Mutex
	db              *sql.DB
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
	s.mu.Unlock()
	return ClassifySQLError(s.Engine, err, false, ca)
}

func (s *Session) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	db := s.db
	s.db = nil
	s.mu.Unlock()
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
		if rej.Code == ErrQuery && rej.Detail != "" {
			rep.WriteText(rej.Detail)
		}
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
		host, err := in.ReadText(1024, false)
		if err != nil {
			return nil, err
		}
		port, err := in.ReadU16()
		if err != nil {
			return nil, err
		}
		database, err := in.ReadText(4096, false)
		if err != nil {
			return nil, err
		}
		user, err := in.ReadText(512, false)
		if err != nil {
			return nil, err
		}
		password, err := in.ReadText(4096, false)
		if err != nil {
			return nil, err
		}
		tlsMode, err := in.ReadU8()
		if err != nil {
			return nil, err
		}
		caCert, sni, err := ParseCustomCAAndSNI(in, tlsMode)
		if err != nil {
			return nil, err
		}
		if err := w.session.Connect(ctx, ConnParams{
			Engine:        w.session.Engine,
			Host:          host,
			Port:          port,
			Database:      database,
			User:          user,
			Password:      password,
			TLSMode:       tlsMode,
			CustomCA:      caCert,
			TLSServerName: sni,
		}); err != nil {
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

type activeJob struct {
	reqID  uint32
	cancel context.CancelFunc
}

type laneState struct {
	id         uint32
	worker     *Worker
	ctx        context.Context
	cancelLane context.CancelFunc
	active     *activeJob
	closing    bool
}

type replyEnvelope struct {
	lane    *laneState
	bytes   []byte
	written chan struct{}
}

type Broker struct {
	engine   Engine
	out      *bufio.Writer
	mu       sync.Mutex
	lanes    map[uint32]*laneState
	memory   *RetainedMemory
	reqBytes atomic.Int64
	replies  chan replyEnvelope
	stopping atomic.Bool
	done     chan struct{}
}

func NewBroker(engine Engine, out io.Writer) *Broker {
	return &Broker{
		engine:  engine,
		out:     bufio.NewWriterSize(out, 64*1024),
		lanes:   make(map[uint32]*laneState),
		memory:  &RetainedMemory{},
		replies: make(chan replyEnvelope, LaneLimit+32),
		done:    make(chan struct{}),
	}
}

func (b *Broker) Run(in io.Reader) {
	initialPPID := os.Getppid()
	go b.writeReplies()
	go func() {
		ticker := time.NewTicker(300 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-b.done:
				return
			case <-ticker.C:
				if os.Getppid() != initialPPID || os.Getppid() == 1 {
					b.Shutdown()
					return
				}
			}
		}
	}()

	reader := bufio.NewReaderSize(in, 64*1024)
	for !b.stopping.Load() {
		reqID, laneID, op, payload, err := ReadFrame(reader, EditRequestMax)
		if err != nil {
			break
		}
		if op == OpClose || op == OpCancelRequest || reqID == 0 || laneID == 0 {
			if op == OpClose && reqID == 0 && laneID != 0 && len(payload) == 0 {
				b.closeLane(laneID)
			} else if op == OpCancelRequest && reqID == 0 && laneID != 0 && len(payload) == 4 {
				targetReq := binary.BigEndian.Uint32(payload)
				b.cancelRequest(laneID, targetReq)
			} else if reqID != 0 && laneID != 0 {
				b.enqueueError(reqID, laneID, ErrInvalid)
			}
			continue
		}
		if !IsLargeMutationRequest(op) && HeaderSize+len(payload) > RequestMax {
			b.enqueueError(reqID, laneID, ErrInvalid)
			continue
		}
		pLen := int64(len(payload))
		if b.reqBytes.Add(pLen) > RequestByteQuota {
			b.reqBytes.Add(-pLen)
			b.enqueueError(reqID, laneID, ErrBusy)
			continue
		}
		if code := b.dispatch(reqID, laneID, op, payload); code != 0 {
			b.reqBytes.Add(-pLen)
			b.enqueueError(reqID, laneID, code)
		}
	}
	b.Shutdown()
}

func (b *Broker) dispatch(reqID, laneID uint32, op uint8, payload []byte) uint8 {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.stopping.Load() {
		return ErrBusy
	}
	lane := b.lanes[laneID]
	if op == OpConnect {
		if lane != nil {
			return ErrInvalid
		}
		if len(b.lanes) >= LaneLimit {
			return ErrBusy
		}
		lctx, lcancel := context.WithCancel(context.Background())
		lane = &laneState{
			id:         laneID,
			worker:     NewWorker(b.engine, b.memory),
			ctx:        lctx,
			cancelLane: lcancel,
		}
		b.lanes[laneID] = lane
	} else if lane == nil || lane.closing {
		return ErrLaneClosed
	} else if lane.active != nil {
		return ErrInvalid
	}

	jctx, jcancel := context.WithCancel(lane.ctx)
	lane.active = &activeJob{reqID: reqID, cancel: jcancel}
	go b.runJob(lane, jctx, jcancel, reqID, op, payload)
	return 0
}

func (b *Broker) runJob(lane *laneState, ctx context.Context, cancel context.CancelFunc, reqID uint32, op uint8, payload []byte) {
	defer cancel()
	pLen := int64(len(payload))
	result := lane.worker.Handle(ctx, reqID, lane.id, op, payload)
	b.reqBytes.Add(-pLen)

	retire := !lane.worker.session.Connected()
	if retire && op != OpConnect && ctx.Err() == nil {
		result = NewReplyWriter(reqID, lane.id, ErrLaneClosed).Bytes()
	}

	written := make(chan struct{})
	queued := false
	var cleanupWorker *Worker

	b.mu.Lock()
	lane.active = nil
	if !b.stopping.Load() && !lane.closing && result != nil {
		targetLane := lane
		if retire {
			targetLane = nil
		}
		select {
		case b.replies <- replyEnvelope{lane: targetLane, bytes: result, written: written}:
			queued = true
		default:
			go b.Shutdown()
		}
	}
	if retire && !lane.closing {
		lane.closing = true
		lane.cancelLane()
		delete(b.lanes, lane.id)
		cleanupWorker = lane.worker
	} else if lane.closing {
		delete(b.lanes, lane.id)
		cleanupWorker = lane.worker
	}
	b.mu.Unlock()

	if cleanupWorker != nil {
		go cleanupWorker.Cleanup()
	}
	if queued {
		select {
		case <-written:
		case <-b.done:
		}
	}
}

func (b *Broker) cancelRequest(laneID, targetReq uint32) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if lane := b.lanes[laneID]; lane != nil && !lane.closing && lane.active != nil && lane.active.reqID == targetReq {
		lane.active.cancel()
	}
}

func (b *Broker) closeLane(laneID uint32) {
	var cleanupWorker *Worker
	b.mu.Lock()
	if lane := b.lanes[laneID]; lane != nil && !lane.closing {
		lane.closing = true
		lane.cancelLane()
		if lane.active != nil {
			lane.active.cancel()
		} else {
			delete(b.lanes, laneID)
			cleanupWorker = lane.worker
		}
	}
	b.mu.Unlock()
	if cleanupWorker != nil {
		go cleanupWorker.Cleanup()
	}
}

func (b *Broker) enqueueError(reqID, laneID uint32, status uint8) {
	if b.stopping.Load() {
		return
	}
	select {
	case b.replies <- replyEnvelope{bytes: NewReplyWriter(reqID, laneID, status).Bytes()}:
	default:
		b.Shutdown()
	}
}

func (b *Broker) writeReplies() {
	var lenBuf [4]byte
	for {
		select {
		case <-b.done:
			return
		case rep := <-b.replies:
			func() {
				if rep.written != nil {
					defer close(rep.written)
				}
				if b.stopping.Load() {
					return
				}
				b.mu.Lock()
				closing := rep.lane != nil && rep.lane.closing
				b.mu.Unlock()
				if closing {
					return
				}
				binary.BigEndian.PutUint32(lenBuf[:], uint32(len(rep.bytes)))
				if _, err := b.out.Write(lenBuf[:]); err != nil {
					b.Shutdown()
					return
				}
				if _, err := b.out.Write(rep.bytes); err != nil {
					b.Shutdown()
					return
				}
				if err := b.out.Flush(); err != nil {
					b.Shutdown()
					return
				}
			}()
		}
	}
}

func (b *Broker) Shutdown() {
	if !b.stopping.CompareAndSwap(false, true) {
		return
	}
	close(b.done)
	b.mu.Lock()
	var workers []*Worker
	for id, lane := range b.lanes {
		lane.closing = true
		lane.cancelLane()
		if lane.active != nil {
			lane.active.cancel()
		}
		workers = append(workers, lane.worker)
		delete(b.lanes, id)
	}
	b.mu.Unlock()
	for _, w := range workers {
		w.Cleanup()
	}
}
