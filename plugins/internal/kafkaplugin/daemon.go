package kafkaplugin

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/twmb/franz-go/pkg/kgo"
	"io"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	DaemonClientIdleTTL = 3 * time.Minute
	daemonMaxConcurrent = 32
)

type DaemonSchemaRegistryAuth struct {
	BasicAuth   string `json:"basicAuth,omitempty"`
	Username    string `json:"username,omitempty"`
	Password    string `json:"password,omitempty"`
	BearerToken string `json:"bearerToken,omitempty"`
	Token       string `json:"token,omitempty"`
}

type DaemonConnParams struct {
	Bootstrap                 string                    `json:"bootstrap"`
	Protocol                  string                    `json:"protocol"`
	Mechanism                 string                    `json:"mechanism,omitempty"`
	Username                  string                    `json:"username,omitempty"`
	Password                  string                    `json:"password,omitempty"`
	CAPEM                     string                    `json:"caPem,omitempty"`
	PKCS12Path                string                    `json:"pkcs12Path,omitempty"`
	PKCS12Password            string                    `json:"pkcs12Password,omitempty"`
	Socks5Proxy               string                    `json:"socks5Proxy,omitempty"`
	TLSServerName             string                    `json:"tlsServerName,omitempty"`
	SchemaRegistryURL         string                    `json:"schemaRegistryUrl,omitempty"`
	SchemaRegistry            string                    `json:"schemaRegistry,omitempty"` // alias
	SchemaRegistryAuth        *DaemonSchemaRegistryAuth `json:"schemaRegistryAuth,omitempty"`
	SchemaRegistryUsername    string                    `json:"schemaRegistryUsername,omitempty"`
	SchemaRegistryPassword    string                    `json:"schemaRegistryPassword,omitempty"`
	SchemaRegistryBearerToken string                    `json:"schemaRegistryBearerToken,omitempty"`
	KafkaSchemaRegistryUser   string                    `json:"kafkaSchemaRegistryUser,omitempty"`
	KafkaSchemaRegistrySecret string                    `json:"kafkaSchemaRegistrySecret,omitempty"`
}

func (p DaemonConnParams) ToConnConfig() (ConnConfig, error) {
	socks5Proxy := strings.TrimSpace(p.Socks5Proxy)
	if socks5Proxy == "" {
		socks5Proxy = strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_SOCKS5"))
	}
	tlsServerName := strings.TrimSpace(p.TLSServerName)
	if tlsServerName == "" {
		tlsServerName = strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_TLS_SNI"))
	}

	srURL := strings.TrimSpace(p.SchemaRegistryURL)
	if srURL == "" {
		srURL = strings.TrimSpace(p.SchemaRegistry)
	}
	var srCfg SchemaRegistryConfig
	if srURL != "" {
		parsed, err := ParseSchemaRegistryField(srURL, p.CAPEM)
		if err != nil {
			return ConnConfig{}, err
		}
		srCfg = parsed
		srCfg.Socks5Proxy = socks5Proxy
		if p.SchemaRegistryAuth != nil {
			u := p.SchemaRegistryAuth.Username
			pw := p.SchemaRegistryAuth.Password
			if u == "" && pw == "" && p.SchemaRegistryAuth.BasicAuth != "" {
				if bu, bp, ok := strings.Cut(p.SchemaRegistryAuth.BasicAuth, ":"); ok {
					u, pw = bu, bp
				} else {
					u = p.SchemaRegistryAuth.BasicAuth
				}
			}
			if u != "" || pw != "" {
				srCfg.Username = u
				srCfg.Password = pw
			}
			tok := p.SchemaRegistryAuth.BearerToken
			if tok == "" {
				tok = p.SchemaRegistryAuth.Token
			}
			if tok != "" {
				srCfg.BearerToken = tok
			}
		}
		if p.KafkaSchemaRegistryUser != "" || p.KafkaSchemaRegistrySecret != "" {
			if srCfg.Username == "" && srCfg.Password == "" {
				srCfg.Username = p.KafkaSchemaRegistryUser
				srCfg.Password = p.KafkaSchemaRegistrySecret
			}
		}
		if p.SchemaRegistryUsername != "" || p.SchemaRegistryPassword != "" {
			srCfg.Username = p.SchemaRegistryUsername
			srCfg.Password = p.SchemaRegistryPassword
		}
		if p.SchemaRegistryBearerToken != "" {
			srCfg.BearerToken = p.SchemaRegistryBearerToken
		}
		var errNorm error
		srCfg, errNorm = NormalizeSchemaRegistryConfig(srCfg)
		if errNorm != nil {
			return ConnConfig{}, errNorm
		}
	}

	proto := strings.TrimSpace(p.Protocol)
	if proto == "" {
		proto = "PLAINTEXT"
	}
	return ConnConfig{
		Bootstrap:      p.Bootstrap,
		Protocol:       proto,
		Mechanism:      p.Mechanism,
		Username:       p.Username,
		Password:       p.Password,
		CAPEM:          p.CAPEM,
		PKCS12Path:     p.PKCS12Path,
		PKCS12Password: p.PKCS12Password,
		Socks5Proxy:    socks5Proxy,
		TLSServerName:  tlsServerName,
		SchemaRegistry: srCfg,
	}, nil
}

type DaemonRequest struct {
	ID     string           `json:"id"`
	Op     string           `json:"op"`
	Conn   DaemonConnParams `json:"conn"`
	Params json.RawMessage  `json:"params,omitempty"`
}

type DaemonError struct {
	Code    string `json:"code"`
	Message string `json:"message,omitempty"`
}

type DaemonResponse struct {
	ID    string       `json:"id"`
	OK    bool         `json:"ok"`
	Data  any          `json:"data,omitempty"`
	Error *DaemonError `json:"error,omitempty"`
}

// ============================================================================
// Connection-Hashed *kgo.Client Pool with 3-Minute Idle Eviction
// ============================================================================

type sharedPoolEntry struct {
	client   *kgo.Client
	inUse    int32
	lastUsed time.Time
}

type consumerPoolBucket struct {
	idle []*idleConsumerClient
}

type idleConsumerClient struct {
	client   *kgo.Client
	lastUsed time.Time
}

type ClientPool struct {
	mu        sync.Mutex
	idleTTL   time.Duration
	shared    map[string]*sharedPoolEntry // key = connHash + ":" + role ("shared" | "manual-prod")
	consumers map[string]*consumerPoolBucket
	closed    bool
}

func NewClientPool(idleTTL time.Duration) *ClientPool {
	if idleTTL <= 0 {
		idleTTL = DaemonClientIdleTTL
	}
	return &ClientPool{
		idleTTL:   idleTTL,
		shared:    make(map[string]*sharedPoolEntry),
		consumers: make(map[string]*consumerPoolBucket),
	}
}

func connHashKey(cfg ConnConfig) string {
	var p12Stamp string
	if cfg.PKCS12Path != "" {
		if st, err := os.Stat(cfg.PKCS12Path); err == nil {
			p12Stamp = fmt.Sprintf("%d:%d", st.Size(), st.ModTime().UnixNano())
		}
	}
	h := sha256.New()
	for _, field := range []string{
		strings.TrimSpace(cfg.Bootstrap),
		strings.ToUpper(strings.TrimSpace(cfg.Protocol)),
		strings.ToUpper(strings.TrimSpace(cfg.Mechanism)),
		cfg.Username,
		cfg.Password,
		cfg.CAPEM,
		cfg.PKCS12Path,
		cfg.PKCS12Password,
		p12Stamp,
		strings.TrimSpace(cfg.Socks5Proxy),
		strings.TrimSpace(cfg.TLSServerName),
	} {
		h.Write([]byte(field))
		h.Write([]byte{0})
	}
	sum := h.Sum(nil)
	return hex.EncodeToString(sum)
}

func (p *ClientPool) AcquireShared(cfg ConnConfig, manualPartitioner bool) (*kgo.Client, func(), error) {
	role := "shared"
	if manualPartitioner {
		role = "manual-prod"
	}
	key := connHashKey(cfg) + ":" + role

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, nil, Fail("BROKER_UNAVAILABLE")
	}
	if entry, ok := p.shared[key]; ok {
		entry.inUse++
		entry.lastUsed = time.Now()
		cl := entry.client
		p.mu.Unlock()
		return cl, func() { p.releaseShared(key) }, nil
	}
	p.mu.Unlock()

	extra := []kgo.Opt{
		kgo.RequestRetries(2),
		kgo.RequiredAcks(kgo.AllISRAcks()),
		kgo.DisableIdempotentWrite(),
		kgo.ProducerBatchMaxBytes(int32(3*MaxBytes + 32*1024)),
		kgo.ProduceRequestTimeout(7 * time.Second),
	}
	if manualPartitioner {
		extra = append(extra, kgo.RecordPartitioner(kgo.ManualPartitioner()))
	}
	co, err := BuildClientOptionsFromConfig(cfg, extra...)
	if err != nil {
		return nil, nil, err
	}
	cl, err := kgo.NewClient(co.Opts...)
	if err != nil {
		return nil, nil, err
	}

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		cl.Close()
		return nil, nil, Fail("BROKER_UNAVAILABLE")
	}
	if existing, ok := p.shared[key]; ok {
		existing.inUse++
		existing.lastUsed = time.Now()
		winner := existing.client
		p.mu.Unlock()
		cl.Close()
		return winner, func() { p.releaseShared(key) }, nil
	}
	p.shared[key] = &sharedPoolEntry{
		client:   cl,
		inUse:    1,
		lastUsed: time.Now(),
	}
	p.mu.Unlock()

	return cl, func() { p.releaseShared(key) }, nil
}

func (p *ClientPool) releaseShared(key string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if entry, ok := p.shared[key]; ok {
		entry.inUse--
		entry.lastUsed = time.Now()
	}
}

func (p *ClientPool) AcquireConsumer(cfg ConnConfig, topic string, assign map[int32]kgo.Offset) (*kgo.Client, func(), error) {
	hash := connHashKey(cfg)

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, nil, Fail("BROKER_UNAVAILABLE")
	}
	var reused *kgo.Client
	if bucket, ok := p.consumers[hash]; ok && len(bucket.idle) > 0 {
		lastIdx := len(bucket.idle) - 1
		reused = bucket.idle[lastIdx].client
		bucket.idle = bucket.idle[:lastIdx]
	}
	p.mu.Unlock()

	if reused != nil {
		reused.PurgeTopicsFromConsuming(topic)
		reused.AddConsumePartitions(map[string]map[int32]kgo.Offset{topic: assign})
		parts := make([]int32, 0, len(assign))
		for part := range assign {
			parts = append(parts, part)
		}
		reused.ResumeFetchPartitions(map[string][]int32{topic: parts})
		return reused, func() {
			reused.PurgeTopicsFromConsuming(topic)
			p.returnConsumer(hash, reused)
		}, nil
	}

	co, err := BuildClientOptionsFromConfig(cfg,
		kgo.ConsumePartitions(map[string]map[int32]kgo.Offset{topic: assign}),
		kgo.FetchIsolationLevel(kgo.ReadCommitted()),
		kgo.FetchMaxBytes(4*MiB),
		kgo.FetchMaxPartitionBytes(2*MiB),
	)
	if err != nil {
		return nil, nil, err
	}
	cl, err := kgo.NewClient(co.Opts...)
	if err != nil {
		return nil, nil, err
	}
	return cl, func() {
		cl.PurgeTopicsFromConsuming(topic)
		p.returnConsumer(hash, cl)
	}, nil
}

func (p *ClientPool) returnConsumer(hash string, cl *kgo.Client) {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		cl.Close()
		return
	}
	bucket, ok := p.consumers[hash]
	if !ok {
		bucket = &consumerPoolBucket{}
		p.consumers[hash] = bucket
	}
	// Cap idle consumers per connection hash at 4
	if len(bucket.idle) >= 4 {
		p.mu.Unlock()
		cl.Close()
		return
	}
	bucket.idle = append(bucket.idle, &idleConsumerClient{
		client:   cl,
		lastUsed: time.Now(),
	})
	p.mu.Unlock()
}

func (p *ClientPool) EvictIdle() {
	now := time.Now()
	var toClose []*kgo.Client

	p.mu.Lock()
	for k, entry := range p.shared {
		if entry.inUse <= 0 && now.Sub(entry.lastUsed) >= p.idleTTL {
			toClose = append(toClose, entry.client)
			delete(p.shared, k)
		}
	}
	for hash, bucket := range p.consumers {
		kept := bucket.idle[:0]
		for _, item := range bucket.idle {
			if now.Sub(item.lastUsed) >= p.idleTTL {
				toClose = append(toClose, item.client)
			} else {
				kept = append(kept, item)
			}
		}
		if len(kept) == 0 {
			delete(p.consumers, hash)
		} else {
			bucket.idle = kept
		}
	}
	p.mu.Unlock()

	for _, cl := range toClose {
		cl.Close()
	}
}

func (p *ClientPool) CloseAll() {
	var toClose []*kgo.Client
	p.mu.Lock()
	p.closed = true
	for k, entry := range p.shared {
		toClose = append(toClose, entry.client)
		delete(p.shared, k)
	}
	for hash, bucket := range p.consumers {
		for _, item := range bucket.idle {
			toClose = append(toClose, item.client)
		}
		delete(p.consumers, hash)
	}
	p.mu.Unlock()

	for _, cl := range toClose {
		cl.Close()
	}
}

// ============================================================================
// Persistent --daemon Multiplexed JSON-Lines Runner
// ============================================================================

type Daemon struct {
	pool    *ClientPool
	outMu   sync.Mutex
	out     *bufio.Writer
	rootCtx context.Context
	cancel  context.CancelFunc
}

func RunDaemon(in io.Reader, out io.Writer) {
	ctx, cancel := context.WithCancel(context.Background())
	d := &Daemon{
		pool:    NewClientPool(DaemonClientIdleTTL),
		out:     bufio.NewWriterSize(out, 64*1024),
		rootCtx: ctx,
		cancel:  cancel,
	}

	initialPPID := os.Getppid()
	done := make(chan struct{})

	// Background janitor for 3-minute idle client eviction & parent-process orphan protection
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

	sem := make(chan struct{}, daemonMaxConcurrent)
	var wg sync.WaitGroup
	reader := bufio.NewReaderSize(in, 64*1024)

	for ctx.Err() == nil {
		line, tooLong, err := readBoundedLine(reader, MaxDaemonLine)
		if tooLong {
			d.writeResponse(DaemonResponse{
				ID:    "",
				OK:    false,
				Error: &DaemonError{Code: "LIMIT_EXCEEDED", Message: "request line exceeds 8 MiB limit"},
			})
			continue
		}
		if len(bytes.TrimSpace(line)) > 0 {
			lineCopy := make([]byte, len(line))
			copy(lineCopy, line)
			sem <- struct{}{}
			wg.Add(1)
			go func(raw []byte) {
				defer wg.Done()
				defer func() { <-sem }()
				resp := d.executeLine(ctx, raw)
				d.writeResponse(resp)
			}(lineCopy)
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

func readBoundedLine(r *bufio.Reader, maxBytes int) ([]byte, bool, error) {
	var buf bytes.Buffer
	for {
		frag, err := r.ReadSlice('\n')
		if buf.Len()+len(frag) > maxBytes {
			// Drain remainder of oversized line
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

func (d *Daemon) writeResponse(resp DaemonResponse) {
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

func (d *Daemon) executeLine(parentCtx context.Context, raw []byte) DaemonResponse {
	var req DaemonRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		return DaemonResponse{
			ID:    "",
			OK:    false,
			Error: &DaemonError{Code: "INVALID_REQUEST", Message: "invalid JSON request"},
		}
	}

	var writeStarted atomic.Bool
	timeout := 18 * time.Second
	if strings.TrimSpace(req.Op) == "searchRecords" {
		timeout = 60 * time.Second
	}
	rctx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()

	data, err := d.dispatch(rctx, req, &writeStarted)
	if err != nil {
		code := ClassifyError(err, writeStarted.Load())
		return DaemonResponse{
			ID: req.ID,
			OK: false,
			Error: &DaemonError{
				Code:    code,
				Message: err.Error(),
			},
		}
	}
	return DaemonResponse{
		ID:   req.ID,
		OK:   true,
		Data: data,
	}
}

func decodeDaemonParams(raw json.RawMessage, dst any) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		return Fail("INVALID_REQUEST")
	}
	return nil
}
