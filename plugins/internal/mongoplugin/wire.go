package mongoplugin

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"fastshell/plugins/internal/socks5dial"
)

const (
	opCodeMsg         int32  = 2013 // OP_MSG (MongoDB 3.6+)
	opMsgFlagChecksum uint32 = 1 << 0
	maxWireFrameBytes        = 64 * 1024 * 1024
)

type MongoError struct {
	Code       string `json:"code"`
	ServerCode int64  `json:"serverCode,omitempty"`
	CodeName   string `json:"codeName,omitempty"`
	Message    string `json:"message"`
}

func (e *MongoError) Error() string {
	if e.Message != "" {
		return e.Message
	}
	return e.Code
}

type ConnParams struct {
	URI                string `json:"uri,omitempty"`
	Host               string `json:"host,omitempty"`
	Port               int    `json:"port,omitempty"`
	Username           string `json:"username,omitempty"`
	User               string `json:"user,omitempty"` // alias
	Password           string `json:"password,omitempty"`
	Database           string `json:"database,omitempty"`
	AuthSource         string `json:"authSource,omitempty"`
	AuthMechanism      string `json:"authMechanism,omitempty"`
	TLSEnabled         bool   `json:"tlsEnabled,omitempty"`
	CAPEM              string `json:"caPem,omitempty"`
	InsecureSkipVerify bool   `json:"insecureSkipVerify,omitempty"`
	TLSServerName      string `json:"tlsServerName,omitempty"`
	Socks5Proxy        string `json:"socks5Proxy,omitempty"`
	DirectConnection   *bool  `json:"directConnection,omitempty"`
}

type ConnConfig struct {
	Hosts              []string
	Username           string
	Password           string
	DefaultDB          string
	AuthSource         string
	AuthMechanism      string // "" (auto) | "SCRAM-SHA-256" | "SCRAM-SHA-1"
	TLSEnabled         bool
	CAPEM              string
	InsecureSkipVerify bool
	TLSServerName      string
	Socks5Proxy        string
	DirectConnection   bool
}

func (p ConnParams) Normalize() (ConnConfig, error) {
	cfg := ConnConfig{
		Username:           p.Username,
		Password:           p.Password,
		DefaultDB:          strings.TrimSpace(p.Database),
		AuthSource:         strings.TrimSpace(p.AuthSource),
		AuthMechanism:      strings.ToUpper(strings.TrimSpace(p.AuthMechanism)),
		TLSEnabled:         p.TLSEnabled,
		CAPEM:              p.CAPEM,
		InsecureSkipVerify: p.InsecureSkipVerify,
		TLSServerName:      strings.TrimSpace(p.TLSServerName),
		Socks5Proxy:        strings.TrimSpace(p.Socks5Proxy),
	}
	if cfg.Username == "" {
		cfg.Username = p.User
	}
	if p.DirectConnection != nil {
		cfg.DirectConnection = *p.DirectConnection
	}

	rawURI := strings.TrimSpace(p.URI)
	if rawURI != "" {
		if err := applyMongoURI(&cfg, rawURI, p.DirectConnection != nil); err != nil {
			return ConnConfig{}, err
		}
	} else {
		host := strings.TrimSpace(p.Host)
		if host == "" {
			return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: "missing MongoDB host or uri"}
		}
		port := p.Port
		if port == 0 {
			port = 27017
		}
		if port < 1 || port > 65535 {
			return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: "invalid MongoDB port"}
		}
		if _, _, err := net.SplitHostPort(host); err == nil {
			cfg.Hosts = []string{host}
		} else {
			cfg.Hosts = []string{net.JoinHostPort(host, strconv.Itoa(port))}
		}
		if p.DirectConnection == nil {
			cfg.DirectConnection = true
		}
	}

	if cfg.Socks5Proxy == "" {
		cfg.Socks5Proxy = strings.TrimSpace(os.Getenv("FASTSHELL_MONGO_SOCKS5"))
	}
	if cfg.Socks5Proxy != "" {
		if _, err := socks5dial.ParseProxySpec(cfg.Socks5Proxy); err != nil {
			return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: err.Error()}
		}
	}
	if cfg.TLSServerName == "" {
		cfg.TLSServerName = strings.TrimSpace(os.Getenv("FASTSHELL_MONGO_TLS_SNI"))
	}
	if strings.TrimSpace(cfg.CAPEM) != "" {
		cfg.TLSEnabled = true
	}
	if cfg.DefaultDB == "" {
		cfg.DefaultDB = "admin"
	}
	if cfg.AuthSource == "" {
		cfg.AuthSource = "admin"
	}
	switch cfg.AuthMechanism {
	case "", MechSCRAMSHA256, MechSCRAMSHA1:
	default:
		return ConnConfig{}, &MongoError{
			Code:    "INVALID_REQUEST",
			Message: fmt.Sprintf("unsupported authMechanism %q (supported: SCRAM-SHA-256, SCRAM-SHA-1)", cfg.AuthMechanism),
		}
	}
	return cfg, nil
}

func applyMongoURI(cfg *ConnConfig, rawURI string, explicitDirect bool) error {
	const prefix = "mongodb://"
	if !strings.HasPrefix(strings.ToLower(rawURI), prefix) {
		return &MongoError{Code: "INVALID_REQUEST", Message: "MongoDB URI must start with mongodb://"}
	}
	rest := rawURI[len(prefix):]

	var queryPart string
	if qIdx := strings.IndexByte(rest, '?'); qIdx >= 0 {
		queryPart = rest[qIdx+1:]
		rest = rest[:qIdx]
	}

	var pathDB string
	if slashIdx := strings.IndexByte(rest, '/'); slashIdx >= 0 {
		pathDB = strings.TrimSpace(rest[slashIdx+1:])
		rest = rest[:slashIdx]
	}

	if atIdx := strings.LastIndexByte(rest, '@'); atIdx >= 0 {
		userinfo := rest[:atIdx]
		rest = rest[atIdx+1:]
		uEnc, pEnc, hasPass := strings.Cut(userinfo, ":")
		uDec, err := url.QueryUnescape(uEnc)
		if err != nil {
			return &MongoError{Code: "INVALID_REQUEST", Message: "invalid percent-encoding in URI username"}
		}
		if cfg.Username == "" {
			cfg.Username = uDec
		}
		if hasPass && cfg.Password == "" {
			pDec, err := url.QueryUnescape(pEnc)
			if err != nil {
				return &MongoError{Code: "INVALID_REQUEST", Message: "invalid percent-encoding in URI password"}
			}
			cfg.Password = pDec
		}
	}

	var hosts []string
	for _, hPart := range strings.Split(rest, ",") {
		hPart = strings.TrimSpace(hPart)
		if hPart == "" {
			continue
		}
		if _, pStr, err := net.SplitHostPort(hPart); err == nil {
			pNum, pErr := strconv.Atoi(pStr)
			if pErr != nil || pNum < 1 || pNum > 65535 {
				return &MongoError{Code: "INVALID_REQUEST", Message: "invalid port in MongoDB URI"}
			}
			hosts = append(hosts, hPart)
		} else {
			hosts = append(hosts, net.JoinHostPort(strings.Trim(hPart, "[]"), "27017"))
		}
	}
	if len(hosts) == 0 {
		return &MongoError{Code: "INVALID_REQUEST", Message: "missing host in MongoDB URI"}
	}
	cfg.Hosts = hosts

	if pathDB != "" && cfg.DefaultDB == "" {
		dbDec, err := url.PathUnescape(pathDB)
		if err == nil && dbDec != "" {
			cfg.DefaultDB = dbDec
		}
	}

	hasURIAUthSource := false
	if queryPart != "" {
		qVals, err := url.ParseQuery(queryPart)
		if err != nil {
			return &MongoError{Code: "INVALID_REQUEST", Message: "invalid query string in MongoDB URI"}
		}
		for k, vals := range qVals {
			if len(vals) == 0 {
				continue
			}
			v := strings.TrimSpace(vals[len(vals)-1])
			switch strings.ToLower(k) {
			case "authsource":
				hasURIAUthSource = true
				if cfg.AuthSource == "" {
					cfg.AuthSource = v
				}
			case "authmechanism":
				if cfg.AuthMechanism == "" {
					cfg.AuthMechanism = strings.ToUpper(v)
				}
			case "tls", "ssl":
				if strings.EqualFold(v, "true") || v == "1" {
					cfg.TLSEnabled = true
				}
			case "tlsinsecure", "tlsallowinvalidcertificates":
				if strings.EqualFold(v, "true") || v == "1" {
					cfg.InsecureSkipVerify = true
				}
			case "directconnection":
				if !explicitDirect {
					cfg.DirectConnection = strings.EqualFold(v, "true") || v == "1"
				}
			}
		}
	}

	// Per MongoDB URI spec: if URI specifies /db and no authSource query param, authSource defaults to /db when credentials exist,
	// with automatic fallback to "admin" handled if needed, or "admin" when /db is omitted.
	if !hasURIAUthSource && cfg.AuthSource == "" && pathDB != "" {
		cfg.AuthSource = cfg.DefaultDB
	}
	if !explicitDirect && len(cfg.Hosts) == 1 {
		cfg.DirectConnection = true
	}
	return nil
}

func (c ConnConfig) HashKey() string {
	h := sha256.New()
	for _, s := range []string{
		strings.Join(c.Hosts, ","),
		c.Username,
		c.Password,
		c.DefaultDB,
		c.AuthSource,
		c.AuthMechanism,
		strconv.FormatBool(c.TLSEnabled),
		c.CAPEM,
		strconv.FormatBool(c.InsecureSkipVerify),
		c.TLSServerName,
		c.Socks5Proxy,
		strconv.FormatBool(c.DirectConnection),
	} {
		h.Write([]byte(s))
		h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

type ServerHelloInfo struct {
	Host              string
	Topology          string // "standalone" | "replicaSet" | "mongos"
	SetName           string
	Primary           string
	IsWritablePrimary bool
	MaxWireVersion    int32
	SASLMechs         []string
}

type WireConn struct {
	mu       sync.Mutex
	conn     net.Conn
	cfg      ConnConfig
	hello    ServerHelloInfo
	reqSeq   atomic.Int32
	broken   bool
	lastUsed time.Time
}

func DialAndAuthenticate(ctx context.Context, cfg ConnConfig) (*WireConn, error) {
	var lastErr error
	for _, hostAddr := range cfg.Hosts {
		wc, err := dialSingleNode(ctx, cfg, hostAddr)
		if err != nil {
			lastErr = err
			continue
		}
		// If multi-host replica set discovery found a different primary and directConnection is false, hop to primary
		if !cfg.DirectConnection && !wc.hello.IsWritablePrimary && wc.hello.Primary != "" && wc.hello.Primary != hostAddr {
			if primaryWC, pErr := dialSingleNode(ctx, cfg, wc.hello.Primary); pErr == nil {
				_ = wc.Close()
				return primaryWC, nil
			}
		}
		return wc, nil
	}
	if lastErr == nil {
		lastErr = &MongoError{Code: "CONNECT_FAILED", Message: "no reachable MongoDB hosts"}
	}
	return nil, lastErr
}

func dialSingleNode(ctx context.Context, cfg ConnConfig, hostAddr string) (*WireConn, error) {
	dctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var (
		rawConn net.Conn
		err     error
	)
	if cfg.Socks5Proxy != "" {
		rawConn, err = socks5dial.DialContext(dctx, cfg.Socks5Proxy, "tcp", hostAddr)
	} else {
		nd := &net.Dialer{Timeout: 8 * time.Second}
		rawConn, err = nd.DialContext(dctx, "tcp", hostAddr)
	}
	if err != nil {
		return nil, classifyWireError(err)
	}

	netConn := rawConn
	if cfg.TLSEnabled {
		tlsCfg := &tls.Config{
			MinVersion:         tls.VersionTLS12,
			InsecureSkipVerify: cfg.InsecureSkipVerify,
		}
		if cfg.TLSServerName != "" {
			tlsCfg.ServerName = cfg.TLSServerName
		} else if h, _, splitErr := net.SplitHostPort(hostAddr); splitErr == nil && h != "" {
			tlsCfg.ServerName = h
		}
		if strings.TrimSpace(cfg.CAPEM) != "" {
			pool := x509.NewCertPool()
			if !pool.AppendCertsFromPEM([]byte(cfg.CAPEM)) {
				_ = rawConn.Close()
				return nil, &MongoError{Code: "TLS_FAILED", Message: "invalid CA certificate PEM"}
			}
			tlsCfg.RootCAs = pool
		}
		tlsConn := tls.Client(rawConn, tlsCfg)
		if err := tlsConn.HandshakeContext(dctx); err != nil {
			_ = rawConn.Close()
			return nil, classifyWireError(err)
		}
		netConn = tlsConn
	}

	wc := &WireConn{
		conn:     netConn,
		cfg:      cfg,
		lastUsed: time.Now(),
	}

	if err := wc.performHelloAndAuth(dctx, hostAddr); err != nil {
		_ = wc.Close()
		return nil, err
	}
	return wc, nil
}

func (wc *WireConn) performHelloAndAuth(ctx context.Context, hostAddr string) error {
	clientMeta := BSONDoc{
		{Key: "application", Value: BSONDoc{{Key: "name", Value: "FastShell"}}},
		{Key: "driver", Value: BSONDoc{{Key: "name", Value: "fastshell-mongo-native"}, {Key: "version", Value: "1.0.0"}}},
		{Key: "os", Value: BSONDoc{{Key: "type", Value: runtime.GOOS}, {Key: "architecture", Value: runtime.GOARCH}}},
	}

	helloCmd := BSONDoc{
		{Key: "hello", Value: int32(1)},
		{Key: "client", Value: clientMeta},
	}
	if wc.cfg.Username != "" && wc.cfg.AuthMechanism == "" {
		helloCmd = append(helloCmd, BSONElem{
			Key:   "saslSupportedMechs",
			Value: wc.cfg.AuthSource + "." + wc.cfg.Username,
		})
	}

	reply, err := wc.runCommandUnlocked(ctx, wc.cfg.AuthSource, helloCmd)
	if err != nil {
		// Fallback to legacy "ismaster" for MongoDB 3.6 / 4.0
		ismasterCmd := BSONDoc{
			{Key: "ismaster", Value: int32(1)},
			{Key: "client", Value: clientMeta},
		}
		if wc.cfg.Username != "" && wc.cfg.AuthMechanism == "" {
			ismasterCmd = append(ismasterCmd, BSONElem{
				Key:   "saslSupportedMechs",
				Value: wc.cfg.AuthSource + "." + wc.cfg.Username,
			})
		}
		reply, err = wc.runCommandUnlocked(ctx, wc.cfg.AuthSource, ismasterCmd)
		if err != nil {
			return err
		}
	}

	info := ServerHelloInfo{
		Host:              hostAddr,
		SetName:           reply.LookupString("setName"),
		Primary:           reply.LookupString("primary"),
		IsWritablePrimary: reply.LookupBool("isWritablePrimary") || reply.LookupBool("ismaster"),
		MaxWireVersion:    int32(reply.LookupInt64("maxWireVersion")),
	}
	if reply.LookupString("msg") == "isdbgrid" {
		info.Topology = "mongos"
	} else if info.SetName != "" {
		info.Topology = "replicaSet"
	} else {
		info.Topology = "standalone"
	}
	if mechs, ok := reply.LookupArray("saslSupportedMechs"); ok {
		for _, m := range mechs {
			if s, ok := m.(string); ok {
				info.SASLMechs = append(info.SASLMechs, strings.ToUpper(s))
			}
		}
	}
	wc.hello = info

	if wc.cfg.Username == "" {
		return nil
	}

	mech := wc.cfg.AuthMechanism
	if mech == "" {
		for _, m := range info.SASLMechs {
			if m == MechSCRAMSHA256 {
				mech = MechSCRAMSHA256
				break
			}
		}
		if mech == "" {
			for _, m := range info.SASLMechs {
				if m == MechSCRAMSHA1 {
					mech = MechSCRAMSHA1
					break
				}
			}
		}
	}

	if mech != "" {
		return authenticateSCRAM(ctx, wc, mech, wc.cfg.Username, wc.cfg.Password, wc.cfg.AuthSource)
	}

	// If server did not advertise saslSupportedMechs, try SCRAM-SHA-256 first then fallback to SCRAM-SHA-1.
	if err := authenticateSCRAM(ctx, wc, MechSCRAMSHA256, wc.cfg.Username, wc.cfg.Password, wc.cfg.AuthSource); err == nil {
		return nil
	}
	return authenticateSCRAM(ctx, wc, MechSCRAMSHA1, wc.cfg.Username, wc.cfg.Password, wc.cfg.AuthSource)
}

func (wc *WireConn) RunCommand(ctx context.Context, dbName string, cmd BSONDoc) (BSONDoc, error) {
	wc.mu.Lock()
	defer wc.mu.Unlock()
	return wc.runCommandUnlocked(ctx, dbName, cmd)
}

func (wc *WireConn) runCommandUnlocked(ctx context.Context, dbName string, cmd BSONDoc) (BSONDoc, error) {
	if wc.broken || wc.conn == nil {
		return nil, &MongoError{Code: "CONNECTION_CLOSED", Message: "MongoDB socket is closed"}
	}
	if len(cmd) == 0 {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "empty MongoDB command document"}
	}
	if strings.TrimSpace(dbName) == "" {
		dbName = wc.cfg.DefaultDB
	}
	fullCmd := cmd
	if _, hasDB := fullCmd.Lookup("$db"); !hasDB {
		fullCmd = append(make(BSONDoc, 0, len(cmd)+1), cmd...)
		fullCmd = append(fullCmd, BSONElem{Key: "$db", Value: dbName})
	}

	bodyBSON, err := EncodeBSONDoc(fullCmd)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: err.Error()}
	}

	reqID := wc.reqSeq.Add(1)
	// OP_MSG frame: [16-byte MsgHeader][4-byte flagBits=0][1-byte sectionKind=0][BSON body]
	totalLen := 16 + 4 + 1 + len(bodyBSON)
	frame := make([]byte, totalLen)
	binary.LittleEndian.PutUint32(frame[0:4], uint32(totalLen))
	binary.LittleEndian.PutUint32(frame[4:8], uint32(reqID))
	binary.LittleEndian.PutUint32(frame[8:12], 0)
	binary.LittleEndian.PutUint32(frame[12:16], uint32(opCodeMsg))
	binary.LittleEndian.PutUint32(frame[16:20], 0) // flagBits = 0
	frame[20] = 0x00                               // Section Kind 0 (Body)
	copy(frame[21:], bodyBSON)

	deadline := time.Now().Add(20 * time.Second)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = wc.conn.SetDeadline(deadline)
	cancelDone := make(chan struct{})
	go func() {
		select {
		case <-cancelDone:
		case <-ctx.Done():
			_ = wc.conn.SetDeadline(time.Unix(1, 0))
		}
	}()

	_, wErr := writeAllBytes(wc.conn, frame)
	if wErr != nil {
		close(cancelDone)
		wc.broken = true
		return nil, classifyWireError(wErr)
	}

	replyDoc, rErr := readOPMsgReply(wc.conn)
	close(cancelDone)
	_ = wc.conn.SetDeadline(time.Time{})
	if rErr != nil {
		wc.broken = true
		if ctx.Err() != nil {
			return nil, classifyWireError(ctx.Err())
		}
		return nil, classifyWireError(rErr)
	}
	wc.lastUsed = time.Now()

	// Check command status ok field
	if !replyDoc.LookupBool("ok") {
		errMsg := replyDoc.LookupString("errmsg")
		codeName := replyDoc.LookupString("codeName")
		srvCode := replyDoc.LookupInt64("code")
		errCode := "COMMAND_FAILED"
		if srvCode == 18 || strings.EqualFold(codeName, "AuthenticationFailed") {
			errCode = "AUTHENTICATION_FAILED"
		} else if srvCode == 13 || strings.EqualFold(codeName, "Unauthorized") {
			errCode = "AUTHORIZATION_FAILED"
		} else if srvCode == 26 || strings.EqualFold(codeName, "NamespaceNotFound") {
			errCode = "NAMESPACE_NOT_FOUND"
		} else if srvCode == 11000 {
			errCode = "DUPLICATE_KEY"
		}
		if errMsg == "" {
			errMsg = fmt.Sprintf("MongoDB command %q failed (code %d)", cmd[0].Key, srvCode)
		}
		return replyDoc, &MongoError{
			Code:       errCode,
			ServerCode: srvCode,
			CodeName:   codeName,
			Message:    errMsg,
		}
	}
	return replyDoc, nil
}

func readOPMsgReply(r io.Reader) (BSONDoc, error) {
	var hdr [16]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	msgLen := int(int32(binary.LittleEndian.Uint32(hdr[0:4])))
	opCode := int32(binary.LittleEndian.Uint32(hdr[12:16]))
	if msgLen < 21 || msgLen > maxWireFrameBytes {
		return nil, fmt.Errorf("mongo wire: invalid message length %d", msgLen)
	}
	payloadLen := msgLen - 16
	payload := make([]byte, payloadLen)
	if _, err := io.ReadFull(r, payload); err != nil {
		return nil, err
	}
	if opCode != opCodeMsg {
		return nil, fmt.Errorf("mongo wire: unexpected reply opCode %d (expected OP_MSG 2013)", opCode)
	}

	flagBits := binary.LittleEndian.Uint32(payload[0:4])
	end := len(payload)
	if (flagBits & opMsgFlagChecksum) != 0 {
		if end < 9 {
			return nil, errors.New("mongo wire: truncated OP_MSG checksum")
		}
		end -= 4
	}

	pos := 4
	var bodyDoc BSONDoc
	hasBody := false
	seqArrays := make(map[string]BSONArray)

	for pos < end {
		kind := payload[pos]
		pos++
		switch kind {
		case 0x00: // Body section: single BSON document
			doc, n, err := decodeBSONDocAt(payload[pos:end], 0)
			if err != nil {
				return nil, err
			}
			bodyDoc = doc
			hasBody = true
			pos += n

		case 0x01: // Document Sequence section: [int32 size][cstring ident][BSON docs...]
			if pos+4 > end {
				return nil, errors.New("mongo wire: truncated OP_MSG section 1 size")
			}
			secSize := int(int32(binary.LittleEndian.Uint32(payload[pos : pos+4])))
			if secSize < 5 || pos+secSize > end {
				return nil, errors.New("mongo wire: invalid OP_MSG section 1 size")
			}
			secEnd := pos + secSize
			ident, docPos, err := readCStringAt(payload, pos+4, secEnd)
			if err != nil {
				return nil, err
			}
			arr := seqArrays[ident]
			for docPos < secEnd {
				d, n, err := decodeBSONDocAt(payload[docPos:secEnd], 0)
				if err != nil {
					return nil, err
				}
				arr = append(arr, d)
				docPos += n
			}
			seqArrays[ident] = arr
			pos = secEnd

		default:
			return nil, fmt.Errorf("mongo wire: unknown OP_MSG section kind 0x%02x", kind)
		}
	}

	if !hasBody {
		return nil, errors.New("mongo wire: OP_MSG missing section 0 body")
	}
	for ident, arr := range seqArrays {
		bodyDoc = bodyDoc.WithField(ident, arr)
	}
	return bodyDoc, nil
}

func (wc *WireConn) Broken() bool {
	wc.mu.Lock()
	defer wc.mu.Unlock()
	return wc.broken
}

func (wc *WireConn) Close() error {
	wc.mu.Lock()
	defer wc.mu.Unlock()
	wc.broken = true
	if wc.conn != nil {
		err := wc.conn.Close()
		wc.conn = nil
		return err
	}
	return nil
}

func writeAllBytes(w io.Writer, b []byte) (int, error) {
	written := 0
	for written < len(b) {
		n, err := w.Write(b[written:])
		written += n
		if err != nil {
			return written, err
		}
		if n == 0 {
			return written, io.ErrShortWrite
		}
	}
	return written, nil
}

func classifyWireError(err error) error {
	if err == nil {
		return nil
	}
	var me *MongoError
	if errors.As(err, &me) {
		return me
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return &MongoError{Code: "TIMEOUT", Message: err.Error()}
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return &MongoError{Code: "TIMEOUT", Message: err.Error()}
	}
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "x509:") || strings.Contains(lower, "tls:") || strings.Contains(lower, "certificate") {
		return &MongoError{Code: "TLS_FAILED", Message: err.Error()}
	}
	if bytes.Contains([]byte(lower), []byte("socks5:")) {
		return &MongoError{Code: "PROXY_FAILED", Message: err.Error()}
	}
	return &MongoError{Code: "CONNECT_FAILED", Message: err.Error()}
}
