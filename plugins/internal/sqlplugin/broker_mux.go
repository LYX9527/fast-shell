package sqlplugin

import (
	"bufio"
	"context"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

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
		worker := NewWorker(b.engine, b.memory)
		worker.session.SetTxHooks(
			func() *Session {
				return b.findPeerTxSession(laneID, worker.session.GroupKey())
			},
			func() {
				b.invalidateSiblingSnapshots(laneID, worker.session.GroupKey())
			},
		)
		lane = &laneState{
			id:         laneID,
			worker:     worker,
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
	if retire && op != OpConnect && ctx.Err() == nil && len(result) >= HeaderSize && result[9] == 0 {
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

func (b *Broker) findPeerTxSession(selfLaneID uint32, groupKey string) *Session {
	if groupKey == "" || b.stopping.Load() {
		return nil
	}
	b.mu.Lock()
	var candidates []*laneState
	for id, l := range b.lanes {
		if id != selfLaneID && l != nil && !l.closing {
			candidates = append(candidates, l)
		}
	}
	b.mu.Unlock()

	var best *Session
	var bestDist uint32 = ^uint32(0)
	for _, cand := range candidates {
		sess := cand.worker.session
		if sess.GroupKey() != groupKey || !sess.HasOwnTransaction() {
			continue
		}
		var dist uint32
		if cand.id > selfLaneID {
			dist = cand.id - selfLaneID
		} else {
			dist = selfLaneID - cand.id
		}
		if best == nil || dist < bestDist {
			best = sess
			bestDist = dist
		}
	}
	return best
}

func (b *Broker) invalidateSiblingSnapshots(selfLaneID uint32, groupKey string) {
	if groupKey == "" || b.stopping.Load() {
		return
	}
	b.mu.Lock()
	var siblings []*Worker
	for id, l := range b.lanes {
		if id != selfLaneID && l != nil && !l.closing {
			siblings = append(siblings, l.worker)
		}
	}
	b.mu.Unlock()

	for _, w := range siblings {
		if w.session.GroupKey() == groupKey {
			w.snapshots.Clear()
			w.catalog.ClearShapeCache()
		}
	}
}

type queryExJSONRequest struct {
	SQL      string `json:"sql"`
	MaxRows  uint32 `json:"maxRows"`
	Offset   uint32 `json:"offset"`
	ReadOnly bool   `json:"readOnly,omitempty"`
}

func parseQueryExRequest(in *WireReader) (sqlText string, maxRows int, offset int, err error) {
	sqlText, maxRows, offset, _, err = parseQueryExRequestWithOpts(in)
	return
}

func parseQueryExRequestWithOpts(in *WireReader) (sqlText string, maxRows int, offset int, readOnly bool, err error) {
	rem := in.Remaining()
	if rem == 0 {
		return "", 0, 0, false, Reject(ErrInvalid)
	}
	raw := in.buf[in.pos:]
	if rem >= 4 {
		firstLen := int(int32(binary.BigEndian.Uint32(raw[:4])))
		// Binary wire encoding: [Text sql][u32 maxRows][u32 offset]
		if firstLen >= 0 && 4+firstLen+8 == rem {
			s, err := in.ReadText(CellMax, false)
			if err != nil {
				return "", 0, 0, false, err
			}
			mr, err := in.ReadU32()
			if err != nil {
				return "", 0, 0, false, err
			}
			off, err := in.ReadU32()
			if err != nil {
				return "", 0, 0, false, err
			}
			effectiveMax := int(mr)
			if effectiveMax == 0 {
				effectiveMax = 1000
			}
			if effectiveMax < 1 || effectiveMax > 10_000 || off > 10_000_000 {
				return "", 0, 0, false, Reject(ErrInvalid)
			}
			return s, effectiveMax, int(off), false, nil
		}
		if firstLen >= 0 && 4+firstLen+4 == rem {
			s, err := in.ReadText(CellMax, false)
			if err != nil {
				return "", 0, 0, false, err
			}
			mr, err := in.ReadU32()
			if err != nil {
				return "", 0, 0, false, err
			}
			effectiveMax := int(mr)
			if effectiveMax == 0 {
				effectiveMax = 1000
			}
			if effectiveMax < 1 || effectiveMax > 10_000 {
				return "", 0, 0, false, Reject(ErrInvalid)
			}
			return s, effectiveMax, 0, false, nil
		}
	}

	// JSON wire encoding (either WriteText(json) or raw UTF-8 JSON bytes)
	text, err := ReadTextOrRawPayload(in, CellMax)
	if err != nil {
		return "", 0, 0, false, err
	}
	trimmed := strings.TrimSpace(text)
	if strings.HasPrefix(trimmed, "{") {
		var req queryExJSONRequest
		if err := json.Unmarshal([]byte(trimmed), &req); err != nil {
			return "", 0, 0, false, Reject(ErrInvalid)
		}
		effectiveMax := int(req.MaxRows)
		if effectiveMax == 0 {
			effectiveMax = 1000
		}
		if effectiveMax < 1 || effectiveMax > 10_000 || req.Offset > 10_000_000 {
			return "", 0, 0, false, Reject(ErrInvalid)
		}
		return req.SQL, effectiveMax, int(req.Offset), req.ReadOnly, nil
	}
	// Bare WriteText(sql) fallback with defaults maxRows=1000, offset=0
	return text, 1000, 0, false, nil
}

func parseOpConnectPayload(engine Engine, in *WireReader) (ConnParams, error) {
	rem := in.Remaining()
	if rem == 0 {
		return ConnParams{}, Reject(ErrInvalid)
	}
	raw := in.buf[in.pos:]
	isJSON := raw[0] == '{'
	if !isJSON && rem >= 5 {
		prefixLen := int(int32(binary.BigEndian.Uint32(raw[:4])))
		if prefixLen > 0 && 4+prefixLen == rem && raw[4] == '{' {
			isJSON = true
		}
	}
	if isJSON {
		var jreq struct {
			Host          string `json:"host"`
			Port          uint16 `json:"port"`
			Database      string `json:"database"`
			User          string `json:"user"`
			Password      string `json:"password"`
			TLSMode       uint8  `json:"tlsMode"`
			CAPEM         string `json:"caPem,omitempty"`
			TLSServerName string `json:"tlsServerName,omitempty"`
			Socks5Proxy   string `json:"socks5Proxy,omitempty"`
			ReadOnly      bool   `json:"readOnly,omitempty"`
		}
		if err := ReadJSONPayload(in, RequestMax, &jreq); err != nil {
			return ConnParams{}, err
		}
		tlsMode := jreq.TLSMode
		if tlsMode == 0 {
			tlsMode = TLSAutomatic
		}
		var caCerts []*x509.Certificate
		var firstCA *x509.Certificate
		if strings.TrimSpace(jreq.CAPEM) != "" {
			parsedCAs, err := parsePEMCACerts(jreq.CAPEM)
			if err != nil {
				return ConnParams{}, err
			}
			caCerts = parsedCAs
			if len(caCerts) > 0 {
				firstCA = caCerts[0]
			}
		}
		return ConnParams{
			Engine:        engine,
			Host:          jreq.Host,
			Port:          jreq.Port,
			Database:      jreq.Database,
			User:          jreq.User,
			Password:      jreq.Password,
			TLSMode:       tlsMode,
			CustomCA:      firstCA,
			CustomCAs:     caCerts,
			TLSServerName: strings.TrimSpace(jreq.TLSServerName),
			Socks5Proxy:   strings.TrimSpace(jreq.Socks5Proxy),
			ReadOnly:      jreq.ReadOnly,
		}, nil
	}

	host, err := in.ReadText(1024, false)
	if err != nil {
		return ConnParams{}, err
	}
	port, err := in.ReadU16()
	if err != nil {
		return ConnParams{}, err
	}
	database, err := in.ReadText(4096, false)
	if err != nil {
		return ConnParams{}, err
	}
	user, err := in.ReadText(512, false)
	if err != nil {
		return ConnParams{}, err
	}
	password, err := in.ReadText(4096, false)
	if err != nil {
		return ConnParams{}, err
	}
	tlsMode, err := in.ReadU8()
	if err != nil {
		return ConnParams{}, err
	}
	caCerts, sni, socks5Proxy, readOnly, err := ParseCustomCAChainAndOptions(in, tlsMode)
	if err != nil {
		return ConnParams{}, err
	}
	var firstCA *x509.Certificate
	if len(caCerts) > 0 {
		firstCA = caCerts[0]
	}
	return ConnParams{
		Engine:        engine,
		Host:          host,
		Port:          port,
		Database:      database,
		User:          user,
		Password:      password,
		TLSMode:       tlsMode,
		CustomCA:      firstCA,
		CustomCAs:     caCerts,
		TLSServerName: sni,
		Socks5Proxy:   socks5Proxy,
		ReadOnly:      readOnly,
	}, nil
}

func handleTxControl(ctx context.Context, session *Session, in *WireReader, body *WireWriter) error {
	text, err := ReadTextOrRawPayload(in, 1024)
	if err != nil {
		return err
	}
	action := strings.ToLower(strings.TrimSpace(text))
	if strings.HasPrefix(action, "{") {
		var obj struct {
			Action   string `json:"action"`
			Command  string `json:"command"`
			ReadOnly *bool  `json:"readOnly,omitempty"`
		}
		if err := json.Unmarshal([]byte(text), &obj); err != nil {
			return Reject(ErrInvalid)
		}
		if obj.ReadOnly != nil {
			session.SetReadOnly(*obj.ReadOnly)
		}
		if obj.Action != "" {
			action = strings.ToLower(strings.TrimSpace(obj.Action))
		} else {
			action = strings.ToLower(strings.TrimSpace(obj.Command))
		}
	}

	switch action {
	case "begin":
		if err := session.BeginTx(ctx); err != nil {
			return err
		}
	case "commit":
		if err := session.CommitTx(ctx); err != nil {
			return err
		}
	case "rollback":
		if err := session.RollbackTx(ctx); err != nil {
			return err
		}
	case "readonly_on", "readonly":
		session.SetReadOnly(true)
	case "readonly_off", "readwrite":
		session.SetReadOnly(false)
	case "status", "":
		// Just inspect current state below
	default:
		return Reject(ErrInvalid)
	}

	return WriteJSONText(body, struct {
		InTransaction bool `json:"inTransaction"`
		ReadOnly      bool `json:"readOnly,omitempty"`
	}{
		InTransaction: session.InTransaction(),
		ReadOnly:      session.ReadOnly(),
	})
}
