package mongoplugin

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"runtime"
	"strings"
	"time"

	"fastshell/plugins/internal/socks5dial"
)

const (
	opCodeMsg         int32  = 2013 // OP_MSG (MongoDB 3.6+)
	opMsgFlagChecksum uint32 = 1 << 0
	maxWireFrameBytes        = 64 * 1024 * 1024
)

func DialAndAuthenticate(ctx context.Context, cfg ConnConfig) (*WireConn, error) {
	rp := cfg.ReadPreference
	preferSecondary := rp == "secondary" || rp == "secondaryPreferred"

	var lastErr error
	for _, hostAddr := range cfg.Hosts {
		wc, err := dialSingleNode(ctx, cfg, hostAddr)
		if err != nil {
			lastErr = err
			continue
		}
		if cfg.DirectConnection || wc.hello.Topology != "replicaSet" {
			return wc, nil
		}

		if preferSecondary {
			if wc.hello.Secondary && !wc.hello.IsWritablePrimary {
				return wc, nil
			}
			// Landed on Primary or Arbiter; probe replica set peers for a Secondary
			seen := map[string]bool{hostAddr: true}
			var candidates []string
			for _, h := range wc.hello.Hosts {
				if h != "" && !seen[h] {
					seen[h] = true
					candidates = append(candidates, h)
				}
			}
			for _, h := range cfg.Hosts {
				if h != "" && !seen[h] {
					seen[h] = true
					candidates = append(candidates, h)
				}
			}
			for _, candAddr := range candidates {
				if secWC, sErr := dialSingleNode(ctx, cfg, candAddr); sErr == nil {
					if secWC.hello.Secondary && !secWC.hello.IsWritablePrimary {
						_ = wc.Close()
						return secWC, nil
					}
					_ = secWC.Close()
				}
			}
			if rp == "secondary" {
				_ = wc.Close()
				lastErr = &MongoError{Code: "CONNECT_FAILED", Message: "no reachable MongoDB secondary found for readPreference=secondary"}
				continue
			}
			// secondaryPreferred falls back to primary wc
			return wc, nil
		}

		// Primary / primaryPreferred / nearest: hop to writable primary if discovered
		if !wc.hello.IsWritablePrimary && wc.hello.Primary != "" && wc.hello.Primary != hostAddr {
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
			certs, parseErr := parseMongoPEMCerts(cfg.CAPEM)
			if parseErr != nil {
				_ = rawConn.Close()
				return nil, &MongoError{Code: "TLS_FAILED", Message: "invalid CA certificate PEM"}
			}
			applyMongoCustomCerts(tlsCfg, certs)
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
		Secondary:         reply.LookupBool("secondary"),
		MaxWireVersion:    int32(reply.LookupInt64("maxWireVersion")),
	}
	for _, field := range []string{"hosts", "passives"} {
		if arr, ok := reply.LookupArray(field); ok {
			for _, item := range arr {
				if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
					info.Hosts = append(info.Hosts, strings.TrimSpace(s))
				}
			}
		}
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

func isMongoReadPrefCommand(cmdName string) bool {
	switch strings.ToLower(strings.TrimSpace(cmdName)) {
	case "find", "aggregate", "count", "distinct", "listcollections", "listindexes", "collstats", "dbstats":
		return true
	default:
		return false
	}
}

func (wc *WireConn) RunCommandWithReadPref(ctx context.Context, dbName string, readPrefOverride string, cmd BSONDoc) (BSONDoc, error) {
	rp := strings.TrimSpace(readPrefOverride)
	if rp != "" {
		norm, err := normalizeReadPreference(rp)
		if err != nil {
			return nil, err
		}
		rp = norm
	}
	wc.mu.Lock()
	defer wc.mu.Unlock()
	if rp != "" && len(cmd) > 0 {
		if _, hasRP := cmd.Lookup("$readPreference"); !hasRP && isMongoReadPrefCommand(cmd[0].Key) && rp != "primary" {
			withRP := make(BSONDoc, 0, len(cmd)+1)
			withRP = append(withRP, cmd...)
			withRP = append(withRP, BSONElem{
				Key:   "$readPreference",
				Value: BSONDoc{{Key: "mode", Value: rp}},
			})
			cmd = withRP
		}
	}
	return wc.runCommandUnlocked(ctx, dbName, cmd)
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
		fullCmd = append(make(BSONDoc, 0, len(cmd)+2), cmd...)
		fullCmd = append(fullCmd, BSONElem{Key: "$db", Value: dbName})
	}
	if _, hasRP := fullCmd.Lookup("$readPreference"); !hasRP && isMongoReadPrefCommand(cmd[0].Key) {
		rp := wc.cfg.ReadPreference
		if (rp == "" || rp == "primary") && wc.hello.Topology == "replicaSet" && !wc.hello.IsWritablePrimary {
			// Direct or fallback connection to a replicaSet secondary requires non-primary $readPreference in OP_MSG
			rp = "secondaryPreferred"
		}
		if rp != "" && rp != "primary" && wc.hello.Topology != "standalone" {
			if len(fullCmd) == len(cmd) {
				fullCmd = append(make(BSONDoc, 0, len(cmd)+1), cmd...)
			}
			fullCmd = append(fullCmd, BSONElem{
				Key:   "$readPreference",
				Value: BSONDoc{{Key: "mode", Value: rp}},
			})
		}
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
