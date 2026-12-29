package mongoplugin

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	maxMongoRequestLine   = 16 * 1024 * 1024
	mongoPoolIdleTTL      = 3 * time.Minute
	mongoMaxConcurrent    = 32
	mongoMaxFindLimit     = 10_000
	mongoDefaultBatchSize = 500
)

type RPCRequest struct {
	ID     string          `json:"id"`
	Op     string          `json:"op"`
	Conn   ConnParams      `json:"conn"`
	Params json.RawMessage `json:"params,omitempty"`
}

type RPCResponse struct {
	ID     string      `json:"id"`
	OK     bool        `json:"ok"`
	Result any         `json:"result,omitempty"`
	Error  *MongoError `json:"error,omitempty"`
}

// ============================================================================
// Authenticated WireConn Pool (Keyed by Connection Hash, 3-Min Idle Eviction)
// ============================================================================

type connPoolBucket struct {
	idle []*WireConn
}

type ConnPool struct {
	mu      sync.Mutex
	idleTTL time.Duration
	buckets map[string]*connPoolBucket
	closed  bool
}

func NewConnPool(idleTTL time.Duration) *ConnPool {
	if idleTTL <= 0 {
		idleTTL = mongoPoolIdleTTL
	}
	return &ConnPool{
		idleTTL: idleTTL,
		buckets: make(map[string]*connPoolBucket),
	}
}

func (p *ConnPool) Acquire(ctx context.Context, cfg ConnConfig) (*WireConn, func(), error) {
	hash := cfg.HashKey()

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, nil, &MongoError{Code: "CONNECTION_CLOSED", Message: "MongoDB daemon pool is shutting down"}
	}
	var reused *WireConn
	if b, ok := p.buckets[hash]; ok {
		for len(b.idle) > 0 {
			idx := len(b.idle) - 1
			cand := b.idle[idx]
			b.idle = b.idle[:idx]
			if !cand.Broken() {
				reused = cand
				break
			}
			_ = cand.Close()
		}
	}
	p.mu.Unlock()

	if reused != nil {
		return reused, func() { p.release(hash, reused) }, nil
	}

	wc, err := DialAndAuthenticate(ctx, cfg)
	if err != nil {
		return nil, nil, err
	}
	return wc, func() { p.release(hash, wc) }, nil
}

func (p *ConnPool) release(hash string, wc *WireConn) {
	if wc == nil {
		return
	}
	if wc.Broken() {
		_ = wc.Close()
		return
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		_ = wc.Close()
		return
	}
	b, ok := p.buckets[hash]
	if !ok {
		b = &connPoolBucket{}
		p.buckets[hash] = b
	}
	if len(b.idle) >= 6 {
		p.mu.Unlock()
		_ = wc.Close()
		return
	}
	wc.lastUsed = time.Now()
	b.idle = append(b.idle, wc)
	p.mu.Unlock()
}

func (p *ConnPool) EvictIdle() {
	now := time.Now()
	var stale []*WireConn

	p.mu.Lock()
	for hash, b := range p.buckets {
		kept := b.idle[:0]
		for _, wc := range b.idle {
			if wc.Broken() || now.Sub(wc.lastUsed) >= p.idleTTL {
				stale = append(stale, wc)
			} else {
				kept = append(kept, wc)
			}
		}
		if len(kept) == 0 {
			delete(p.buckets, hash)
		} else {
			b.idle = kept
		}
	}
	p.mu.Unlock()

	for _, wc := range stale {
		_ = wc.Close()
	}
}

func (p *ConnPool) CloseAll() {
	var all []*WireConn
	p.mu.Lock()
	p.closed = true
	for hash, b := range p.buckets {
		all = append(all, b.idle...)
		delete(p.buckets, hash)
	}
	p.mu.Unlock()

	for _, wc := range all {
		_ = wc.Close()
	}
}

// ============================================================================
// Daemon & Single-Shot JSON Runners
// ============================================================================

type Daemon struct {
	pool  *ConnPool
	outMu sync.Mutex
	out   *bufio.Writer
}

func RunSingleShot(ctx context.Context, in io.Reader, out io.Writer) {
	raw, err := io.ReadAll(io.LimitReader(in, maxMongoRequestLine+1))
	bw := bufio.NewWriter(out)
	d := &Daemon{
		pool: NewConnPool(mongoPoolIdleTTL),
		out:  bw,
	}
	defer d.pool.CloseAll()

	if err != nil {
		d.writeResponse(RPCResponse{
			OK:    false,
			Error: &MongoError{Code: "INVALID_REQUEST", Message: "failed to read stdin request"},
		})
		return
	}
	if len(raw) > maxMongoRequestLine {
		d.writeResponse(RPCResponse{
			OK:    false,
			Error: &MongoError{Code: "LIMIT_EXCEEDED", Message: "request exceeds 16 MiB limit"},
		})
		return
	}
	resp := d.executeRequestBytes(ctx, raw)
	d.writeResponse(resp)
}

func RunDaemon(in io.Reader, out io.Writer) {
	ctx, cancel := context.WithCancel(context.Background())
	d := &Daemon{
		pool: NewConnPool(mongoPoolIdleTTL),
		out:  bufio.NewWriterSize(out, 64*1024),
	}

	initialPPID := os.Getppid()
	done := make(chan struct{})

	go func() {
		evictTicker := time.NewTicker(30 * time.Second)
		ppidTicker := time.NewTicker(500 * time.Millisecond)
		defer evictTicker.Stop()
		defer ppidTicker.Stop()
		for {
			select {
			case <-done:
				return
			case <-evictTicker.C:
				d.pool.EvictIdle()
			case <-ppidTicker.C:
				if os.Getppid() != initialPPID || os.Getppid() == 1 {
					cancel()
					return
				}
			}
		}
	}()

	sem := make(chan struct{}, mongoMaxConcurrent)
	var wg sync.WaitGroup
	reader := bufio.NewReaderSize(in, 64*1024)

	for ctx.Err() == nil {
		line, tooLong, err := readBoundedNDJSONLine(reader, maxMongoRequestLine)
		if tooLong {
			d.writeResponse(RPCResponse{
				OK:    false,
				Error: &MongoError{Code: "LIMIT_EXCEEDED", Message: "request line exceeds 16 MiB limit"},
			})
			continue
		}
		if len(bytes.TrimSpace(line)) > 0 {
			cp := make([]byte, len(line))
			copy(cp, line)
			sem <- struct{}{}
			wg.Add(1)
			go func(raw []byte) {
				defer wg.Done()
				defer func() { <-sem }()
				resp := d.executeRequestBytes(ctx, raw)
				d.writeResponse(resp)
			}(cp)
		}
		if err != nil {
			break
		}
	}

	cancel()
	close(done)
	wg.Wait()
	d.pool.CloseAll()
}

func readBoundedNDJSONLine(r *bufio.Reader, maxBytes int) ([]byte, bool, error) {
	var buf bytes.Buffer
	for {
		frag, err := r.ReadSlice('\n')
		if buf.Len()+len(frag) > maxBytes {
			for errors.Is(err, bufio.ErrBufferFull) {
				_, err = r.ReadSlice('\n')
			}
			return nil, true, err
		}
		buf.Write(frag)
		if !errors.Is(err, bufio.ErrBufferFull) {
			return buf.Bytes(), false, err
		}
	}
}

func (d *Daemon) writeResponse(resp RPCResponse) {
	var line bytes.Buffer
	enc := json.NewEncoder(&line)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(resp); err != nil {
		return
	}
	d.outMu.Lock()
	defer d.outMu.Unlock()
	_, _ = d.out.Write(line.Bytes())
	_ = d.out.Flush()
}

func (d *Daemon) executeRequestBytes(parentCtx context.Context, raw []byte) RPCResponse {
	var req RPCRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		return RPCResponse{
			OK:    false,
			Error: &MongoError{Code: "INVALID_REQUEST", Message: "invalid JSON request"},
		}
	}

	timeout := 20 * time.Second
	if strings.TrimSpace(req.Op) == "aggregate" {
		timeout = 45 * time.Second
	}
	rctx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()

	res, err := d.dispatch(rctx, req)
	if err != nil {
		var me *MongoError
		if !errors.As(err, &me) {
			wrapped := classifyWireError(err)
			if !errors.As(wrapped, &me) {
				me = &MongoError{Code: "MONGO_ERROR", Message: err.Error()}
			}
		}
		return RPCResponse{
			ID:    req.ID,
			OK:    false,
			Error: me,
		}
	}
	return RPCResponse{
		ID:     req.ID,
		OK:     true,
		Result: res,
	}
}

func decodeParams(raw json.RawMessage, dst any) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		return &MongoError{Code: "INVALID_REQUEST", Message: "invalid operation params: " + err.Error()}
	}
	return nil
}

// runWithPooledConn acquires a pooled connection and automatically retries once on a stale broken idle socket
// for idempotent read/metadata operations.
func (d *Daemon) runWithPooledConn(
	ctx context.Context,
	cfg ConnConfig,
	allowStaleRetry bool,
	fn func(wc *WireConn) (any, error),
) (any, error) {
	wc, release, err := d.pool.Acquire(ctx, cfg)
	if err != nil {
		return nil, err
	}
	res, err := fn(wc)
	BrokenAfter := wc.Broken()
	release()
	if err != nil && allowStaleRetry && BrokenAfter && ctx.Err() == nil {
		wc2, release2, err2 := d.pool.Acquire(ctx, cfg)
		if err2 == nil {
			defer release2()
			return fn(wc2)
		}
	}
	return res, err
}

// ============================================================================
// MongoDB Operations Dispatcher
// ============================================================================

func (d *Daemon) dispatch(ctx context.Context, req RPCRequest) (any, error) {
	op := strings.TrimSpace(req.Op)

	// Allow daemon health ping without MongoDB connection when conn.host & conn.uri are both empty
	if op == "daemonPing" || (op == "ping" && strings.TrimSpace(req.Conn.Host) == "" && strings.TrimSpace(req.Conn.URI) == "") {
		return map[string]any{"pong": true}, nil
	}

	cfg, err := req.Conn.Normalize()
	if err != nil {
		return nil, err
	}

	isReadOp := false
	switch op {
	case "ping", "serverStatus", "listDatabases", "listCollections", "find", "listIndexes":
		isReadOp = true
	}

	return d.runWithPooledConn(ctx, cfg, isReadOp, func(wc *WireConn) (any, error) {
		switch op {
		case "ping":
			return execPing(ctx, wc, cfg)
		case "serverStatus":
			return execServerStatus(ctx, wc, cfg)
		case "listDatabases":
			return execListDatabases(ctx, wc, cfg)
		case "listCollections":
			return execListCollections(ctx, wc, cfg, req.Params)
		case "find":
			return execFind(ctx, wc, cfg, req.Params)
		case "getMore":
			return execGetMore(ctx, wc, cfg, req.Params)
		case "killCursors":
			return execKillCursors(ctx, wc, cfg, req.Params)
		case "insertOne":
			return execInsertOne(ctx, wc, cfg, req.Params)
		case "insertMany":
			return execInsertMany(ctx, wc, cfg, req.Params)
		case "updateOne":
			return execUpdateOne(ctx, wc, cfg, req.Params)
		case "deleteMany":
			return execDelete(ctx, wc, cfg, req.Params, 0)
		case "deleteOne":
			return execDelete(ctx, wc, cfg, req.Params, 1)
		case "aggregate":
			return execAggregate(ctx, wc, cfg, req.Params)
		case "listIndexes":
			return execListIndexes(ctx, wc, cfg, req.Params)
		case "createIndex":
			return execCreateIndex(ctx, wc, cfg, req.Params)
		case "dropIndex":
			return execDropIndex(ctx, wc, cfg, req.Params)
		case "runCommand":
			return execRunCommand(ctx, wc, cfg, req.Params)
		default:
			return nil, &MongoError{Code: "INVALID_REQUEST", Message: fmt.Sprintf("unknown operation %q", op)}
		}
	})
}

func resolveDBName(explicit string, cfg ConnConfig) string {
	db := strings.TrimSpace(explicit)
	if db == "" {
		db = cfg.DefaultDB
	}
	if db == "" {
		db = "admin"
	}
	return db
}

func requireCollectionName(name string) (string, error) {
	c := strings.TrimSpace(name)
	if c == "" || strings.IndexByte(c, 0) >= 0 {
		return "", &MongoError{Code: "INVALID_REQUEST", Message: "missing or invalid collection name"}
	}
	return c, nil
}

// 1. ping
func execPing(ctx context.Context, wc *WireConn, cfg ConnConfig) (any, error) {
	start := time.Now()
	_, err := wc.RunCommand(ctx, cfg.DefaultDB, BSONDoc{{Key: "ping", Value: int32(1)}})
	if err != nil {
		return nil, err
	}
	latency := time.Since(start).Milliseconds()

	version := ""
	if bi, biErr := wc.RunCommand(ctx, cfg.DefaultDB, BSONDoc{{Key: "buildInfo", Value: int32(1)}}); biErr == nil {
		version = bi.LookupString("version")
	}

	return map[string]any{
		"ok":                true,
		"latencyMs":         latency,
		"version":           version,
		"topology":          wc.hello.Topology,
		"setName":           wc.hello.SetName,
		"host":              wc.hello.Host,
		"isWritablePrimary": wc.hello.IsWritablePrimary,
	}, nil
}

// 2. serverStatus
func execServerStatus(ctx context.Context, wc *WireConn, cfg ConnConfig) (any, error) {
	statusDoc, err := wc.RunCommand(ctx, "admin", BSONDoc{{Key: "serverStatus", Value: int32(1)}})
	if err != nil {
		// Graceful fallback when user lacks clusterMonitor role (e.g. restricted DB user)
		bi, biErr := wc.RunCommand(ctx, cfg.DefaultDB, BSONDoc{{Key: "buildInfo", Value: int32(1)}})
		if biErr != nil {
			return nil, err
		}
		return map[string]any{
			"version":           bi.LookupString("version"),
			"topology":          wc.hello.Topology,
			"setName":           wc.hello.SetName,
			"host":              wc.hello.Host,
			"isWritablePrimary": wc.hello.IsWritablePrimary,
			"uptimeSeconds":     int64(0),
			"connections":       map[string]any{"current": 0, "available": 0, "totalCreated": 0},
			"memory":            map[string]any{"residentMb": 0, "virtualMb": 0},
		}, nil
	}

	connMap := map[string]any{"current": int64(0), "available": int64(0), "totalCreated": int64(0)}
	if cDoc, ok := statusDoc.LookupDoc("connections"); ok {
		connMap["current"] = cDoc.LookupInt64("current")
		connMap["available"] = cDoc.LookupInt64("available")
		connMap["totalCreated"] = cDoc.LookupInt64("totalCreated")
	}

	memMap := map[string]any{"residentMb": int64(0), "virtualMb": int64(0)}
	if mDoc, ok := statusDoc.LookupDoc("mem"); ok {
		memMap["residentMb"] = mDoc.LookupInt64("resident")
		memMap["virtualMb"] = mDoc.LookupInt64("virtual")
	}

	return map[string]any{
		"version":           statusDoc.LookupString("version"),
		"topology":          wc.hello.Topology,
		"setName":           wc.hello.SetName,
		"host":              nonEmptyStr(statusDoc.LookupString("host"), wc.hello.Host),
		"isWritablePrimary": wc.hello.IsWritablePrimary,
		"uptimeSeconds":     statusDoc.LookupInt64("uptime"),
		"connections":       connMap,
		"memory":            memMap,
	}, nil
}

// 3. listDatabases
type DatabaseSummary struct {
	Name       string `json:"name"`
	SizeOnDisk int64  `json:"sizeOnDisk"`
	Empty      bool   `json:"empty"`
}

func execListDatabases(ctx context.Context, wc *WireConn, cfg ConnConfig) (any, error) {
	reply, err := wc.RunCommand(ctx, "admin", BSONDoc{{Key: "listDatabases", Value: int32(1)}})
	if err != nil {
		// If user only has privileges on a single database, fall back to dbStats on cfg.DefaultDB
		if stats, sErr := wc.RunCommand(ctx, cfg.DefaultDB, BSONDoc{{Key: "dbStats", Value: int32(1)}}); sErr == nil {
			sz := stats.LookupInt64("storageSize")
			return map[string]any{
				"totalSize": sz,
				"databases": []DatabaseSummary{{
					Name:       cfg.DefaultDB,
					SizeOnDisk: sz,
					Empty:      stats.LookupInt64("collections") == 0,
				}},
			}, nil
		}
		return nil, err
	}

	arr, _ := reply.LookupArray("databases")
	out := make([]DatabaseSummary, 0, len(arr))
	for _, item := range arr {
		d, ok := item.(BSONDoc)
		if !ok {
			continue
		}
		out = append(out, DatabaseSummary{
			Name:       d.LookupString("name"),
			SizeOnDisk: d.LookupInt64("sizeOnDisk"),
			Empty:      d.LookupBool("empty"),
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return map[string]any{
		"totalSize": reply.LookupInt64("totalSize"),
		"databases": out,
	}, nil
}

// 4. listCollections
type CollectionSummary struct {
	Name        string `json:"name"`
	Type        string `json:"type"`
	Count       int64  `json:"count"`
	Size        int64  `json:"size"`
	AvgObjSize  int64  `json:"avgObjSize"`
	StorageSize int64  `json:"storageSize"`
	NIndexes    int64  `json:"nindexes"`
}

func execListCollections(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB             string `json:"db"`
		Database       string `json:"database"`
		ReadPreference string `json:"readPreference,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)

	reply, err := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, BSONDoc{{Key: "listCollections", Value: int32(1)}})
	if err != nil {
		return nil, err
	}
	collDocs, err := drainCursorDocs(ctx, wc, db, reply, 2000)
	if err != nil {
		return nil, err
	}

	out := make([]CollectionSummary, 0, len(collDocs))
	for _, cd := range collDocs {
		name := cd.LookupString("name")
		if name == "" {
			continue
		}
		cType := nonEmptyStr(cd.LookupString("type"), "collection")
		summary := CollectionSummary{
			Name: name,
			Type: cType,
		}
		if cType != "view" {
			if st, sErr := wc.RunCommand(ctx, db, BSONDoc{{Key: "collStats", Value: name}}); sErr == nil {
				summary.Count = st.LookupInt64("count")
				summary.Size = st.LookupInt64("size")
				summary.AvgObjSize = st.LookupInt64("avgObjSize")
				summary.StorageSize = st.LookupInt64("storageSize")
				summary.NIndexes = st.LookupInt64("nindexes")
			}
		}
		out = append(out, summary)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return map[string]any{
		"db":          db,
		"collections": out,
	}, nil
}

// 5. find
func execFind(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB             string          `json:"db"`
		Database       string          `json:"database"`
		Collection     string          `json:"collection"`
		Filter         json.RawMessage `json:"filter,omitempty"`
		Query          json.RawMessage `json:"query,omitempty"`
		Projection     json.RawMessage `json:"projection,omitempty"`
		Sort           json.RawMessage `json:"sort,omitempty"`
		Skip           int64           `json:"skip,omitempty"`
		Limit          int             `json:"limit,omitempty"`
		BatchSize      int             `json:"batchSize,omitempty"`
		ReadPreference string          `json:"readPreference,omitempty"`
		KeepCursor     bool            `json:"keepCursor,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	rawFilter := p.Filter
	if isNullOrEmptyJSON(rawFilter) {
		rawFilter = p.Query
	}
	filterDoc, err := ParseFlexibleEJSONDoc(rawFilter)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_FILTER", Message: "invalid filter EJSON: " + err.Error()}
	}
	projDoc, err := ParseFlexibleEJSONDoc(p.Projection)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "invalid projection EJSON: " + err.Error()}
	}
	sortDoc, err := ParseFlexibleEJSONDoc(p.Sort)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "invalid sort EJSON: " + err.Error()}
	}

	limit := p.Limit
	if limit <= 0 {
		limit = 50
	}
	if limit > mongoMaxFindLimit {
		limit = mongoMaxFindLimit
	}
	if p.Skip < 0 {
		p.Skip = 0
	}
	batchSize := p.BatchSize
	if batchSize <= 0 || batchSize > limit {
		batchSize = limit
		if batchSize > mongoDefaultBatchSize {
			batchSize = mongoDefaultBatchSize
		}
	}

	findCmd := BSONDoc{
		{Key: "find", Value: coll},
		{Key: "filter", Value: filterDoc},
		{Key: "batchSize", Value: int32(batchSize)},
	}
	if !p.KeepCursor {
		findCmd = append(findCmd, BSONElem{Key: "limit", Value: int64(limit)})
	} else if p.Limit > 0 {
		findCmd = append(findCmd, BSONElem{Key: "limit", Value: int64(limit)})
	}
	if p.Skip > 0 {
		findCmd = append(findCmd, BSONElem{Key: "skip", Value: p.Skip})
	}
	if len(projDoc) > 0 {
		findCmd = append(findCmd, BSONElem{Key: "projection", Value: projDoc})
	}
	if len(sortDoc) > 0 {
		findCmd = append(findCmd, BSONElem{Key: "sort", Value: sortDoc})
	}

	reply, err := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, findCmd)
	if err != nil {
		return nil, err
	}

	var (
		docs     []BSONDoc
		cursorID int64
	)
	if p.KeepCursor {
		docs, cursorID = extractSingleCursorBatch(reply, "firstBatch", limit)
	} else {
		docs, err = drainCursorDocsWithReadPref(ctx, wc, db, p.ReadPreference, reply, limit, batchSize)
		if err != nil {
			return nil, err
		}
	}

	ejsonDocs := make([]json.RawMessage, len(docs))
	for i, d := range docs {
		rawDoc, mErr := MarshalRelaxedEJSONDoc(d)
		if mErr != nil {
			return nil, &MongoError{Code: "SERIALIZE_ERROR", Message: mErr.Error()}
		}
		ejsonDocs[i] = rawDoc
	}
	columns := ExtractFlattenedColumns(docs)

	// Fetch totalCount via count command
	totalCount := int64(len(docs)) + p.Skip
	countCmd := BSONDoc{
		{Key: "count", Value: coll},
	}
	if len(filterDoc) > 0 {
		countCmd = append(countCmd, BSONElem{Key: "query", Value: filterDoc})
	}
	if cReply, cErr := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, countCmd); cErr == nil {
		totalCount = cReply.LookupInt64("n")
	}

	out := map[string]any{
		"db":         db,
		"database":   db,
		"collection": coll,
		"documents":  ejsonDocs,
		"columns":    columns,
		"totalCount": totalCount,
		"skip":       p.Skip,
		"limit":      limit,
	}
	if p.KeepCursor || cursorID != 0 {
		out["cursorId"] = cursorID
		out["hasMore"] = cursorID != 0
	}
	return out, nil
}
