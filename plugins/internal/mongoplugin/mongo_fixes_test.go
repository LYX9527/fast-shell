package mongoplugin

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestMongoSRVResolutionAndTXTPrecedence(t *testing.T) {
	origSRV := lookupMongoSRV
	origTXT := lookupMongoTXT
	t.Cleanup(func() {
		lookupMongoSRV = origSRV
		lookupMongoTXT = origTXT
	})

	lookupMongoSRV = func(service, proto, name string) (string, []*net.SRV, error) {
		if service != "mongodb" || proto != "tcp" || name != "cluster0.abcde.mongodb.net" {
			return "", nil, fmt.Errorf("unexpected SRV query: %s %s %s", service, proto, name)
		}
		return "_mongodb._tcp.cluster0.abcde.mongodb.net.", []*net.SRV{
			{Target: "cluster0-shard-00-00.abcde.mongodb.net.", Port: 27017, Priority: 0, Weight: 0},
			{Target: "cluster0-shard-00-01.abcde.mongodb.net.", Port: 27018, Priority: 0, Weight: 0},
		}, nil
	}
	lookupMongoTXT = func(name string) ([]string, error) {
		return []string{"authSource=admin&replicaSet=atlas-xyz-shard-0&readPreference=secondaryPreferred"}, nil
	}

	// 1. Standard Atlas mongodb+srv:// defaults TLS=true, DirectConnection=false, applies SRV hosts + TXT options
	cfg, err := (ConnParams{
		URI: "mongodb+srv://alice:p%40ss@cluster0.abcde.mongodb.net/analytics",
	}).Normalize()
	if err != nil {
		t.Fatalf("Normalize mongodb+srv failed: %v", err)
	}
	if !cfg.TLSEnabled {
		t.Fatalf("expected mongodb+srv:// to enable TLS by default")
	}
	if cfg.DirectConnection {
		t.Fatalf("expected mongodb+srv:// to default DirectConnection=false")
	}
	if len(cfg.Hosts) != 2 ||
		cfg.Hosts[0] != "cluster0-shard-00-00.abcde.mongodb.net:27017" ||
		cfg.Hosts[1] != "cluster0-shard-00-01.abcde.mongodb.net:27018" {
		t.Fatalf("unexpected SRV hosts: %+v", cfg.Hosts)
	}
	if cfg.Username != "alice" || cfg.Password != "p@ss" {
		t.Fatalf("unexpected credentials: user=%q pass=%q", cfg.Username, cfg.Password)
	}
	if cfg.DefaultDB != "analytics" || cfg.AuthSource != "admin" || cfg.ReplicaSet != "atlas-xyz-shard-0" {
		t.Fatalf("unexpected db/authSource/replicaSet: %+v", cfg)
	}
	if cfg.ReadPreference != "secondaryPreferred" {
		t.Fatalf("expected TXT readPreference=secondaryPreferred, got %q", cfg.ReadPreference)
	}

	// 2. Explicit URI query options override TXT options and TLS default
	cfgOverride, err := (ConnParams{
		URI: "mongodb+srv://cluster0.abcde.mongodb.net/app?authSource=app_auth&tls=false&readPreference=nearest",
	}).Normalize()
	if err != nil {
		t.Fatalf("Normalize mongodb+srv override failed: %v", err)
	}
	if cfgOverride.TLSEnabled {
		t.Fatalf("expected ?tls=false to disable TLS when ConnParams.TLSEnabled was not forced")
	}
	if cfgOverride.AuthSource != "app_auth" || cfgOverride.ReadPreference != "nearest" {
		t.Fatalf("expected URI query params to override TXT, got authSource=%q readPref=%q",
			cfgOverride.AuthSource, cfgOverride.ReadPreference)
	}

	// 3. Invalid SRV URIs (port in host or comma-separated hosts) must return INVALID_REQUEST
	if _, err := (ConnParams{URI: "mongodb+srv://cluster0.abcde.mongodb.net:27017/db"}).Normalize(); err == nil {
		t.Fatalf("expected port in mongodb+srv:// host to fail")
	}
	if _, err := (ConnParams{URI: "mongodb+srv://h1.example.com,h2.example.com/db"}).Normalize(); err == nil {
		t.Fatalf("expected multiple hosts in mongodb+srv:// to fail")
	}
}

type mockMongoServer struct {
	ln       net.Listener
	mu       sync.Mutex
	commands []BSONDoc
	handler  func(cmd BSONDoc) BSONDoc
}

func startMockMongoServer(t *testing.T, tlsCfg *tls.Config, handler func(cmd BSONDoc) BSONDoc) *mockMongoServer {
	t.Helper()
	rawLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("net.Listen: %v", err)
	}
	ln := rawLn
	if tlsCfg != nil {
		ln = tls.NewListener(rawLn, tlsCfg)
	}
	srv := &mockMongoServer{ln: ln, handler: handler}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go srv.serveConn(conn)
		}
	}()
	return srv
}

func (s *mockMongoServer) Addr() string { return s.ln.Addr().String() }

func (s *mockMongoServer) RecordedCommands() []BSONDoc {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]BSONDoc, len(s.commands))
	copy(out, s.commands)
	return out
}

func (s *mockMongoServer) serveConn(conn net.Conn) {
	defer conn.Close()
	var respSeq int32
	for {
		reqDoc, err := readOPMsgReply(conn)
		if err != nil {
			if err != io.EOF {
				return
			}
			return
		}
		s.mu.Lock()
		s.commands = append(s.commands, reqDoc)
		s.mu.Unlock()

		replyDoc := s.handler(reqDoc)
		bodyBytes, err := EncodeBSONDoc(replyDoc)
		if err != nil {
			return
		}
		respSeq++
		total := 16 + 4 + 1 + len(bodyBytes)
		frame := make([]byte, total)
		binary.LittleEndian.PutUint32(frame[0:4], uint32(total))
		binary.LittleEndian.PutUint32(frame[4:8], uint32(respSeq))
		binary.LittleEndian.PutUint32(frame[8:12], 0)
		binary.LittleEndian.PutUint32(frame[12:16], uint32(opCodeMsg))
		binary.LittleEndian.PutUint32(frame[16:20], 0)
		frame[20] = 0x00
		copy(frame[21:], bodyBytes)
		if _, err := conn.Write(frame); err != nil {
			return
		}
	}
}

func callMongoDaemonRPC(t *testing.T, d *Daemon, op string, conn ConnParams, params any) map[string]any {
	t.Helper()
	var rawParams json.RawMessage
	if params != nil {
		b, _ := json.Marshal(params)
		rawParams = b
	}
	reqBytes, _ := json.Marshal(RPCRequest{
		ID:     "rpc-1",
		Op:     op,
		Conn:   conn,
		Params: rawParams,
	})
	resp := d.executeRequestBytes(context.Background(), reqBytes)
	if !resp.OK {
		t.Fatalf("RPC %s failed: %+v", op, resp.Error)
	}
	rawRes, err := json.Marshal(resp.Result)
	if err != nil {
		t.Fatalf("marshal RPC result: %v", err)
	}
	var out map[string]any
	if err := json.Unmarshal(rawRes, &out); err != nil {
		t.Fatalf("unmarshal RPC result map (%s): %v", string(rawRes), err)
	}
	return out
}

func TestMongoGetMoreOver500KillCursorsAndParameterAliases(t *testing.T) {
	var (
		mu             sync.Mutex
		getMoreCalls   int
		killedCursors  []int64
		lastUpdateCmd  BSONDoc
		lastDroppedIdx string
	)

	totalDocsInColl := 1500
	makeBatch := func(start, count int) BSONArray {
		arr := make(BSONArray, 0, count)
		for i := 0; i < count && start+i < totalDocsInColl; i++ {
			idx := start + i
			arr = append(arr, BSONDoc{
				{Key: "_id", Value: int64(idx)},
				{Key: "label", Value: fmt.Sprintf("item-%04d", idx)},
			})
		}
		return arr
	}

	var nextOffset int
	srv := startMockMongoServer(t, nil, func(cmd BSONDoc) BSONDoc {
		if len(cmd) == 0 {
			return BSONDoc{{Key: "ok", Value: float64(0)}}
		}
		cmdName := cmd[0].Key
		dbName := cmd.LookupString("$db")

		switch cmdName {
		case "hello", "ismaster":
			return BSONDoc{
				{Key: "isWritablePrimary", Value: true},
				{Key: "maxWireVersion", Value: int32(17)},
				{Key: "ok", Value: float64(1)},
			}

		case "find":
			coll := cmd.LookupString("find")
			bs := int(cmd.LookupInt64("batchSize"))
			if bs <= 0 {
				bs = 500
			}
			mu.Lock()
			first := makeBatch(0, bs)
			nextOffset = len(first)
			var curID int64
			if nextOffset < totalDocsInColl {
				curID = 424242
			}
			mu.Unlock()
			return BSONDoc{
				{Key: "cursor", Value: BSONDoc{
					{Key: "id", Value: curID},
					{Key: "ns", Value: dbName + "." + coll},
					{Key: "firstBatch", Value: first},
				}},
				{Key: "ok", Value: float64(1)},
			}

		case "getMore":
			coll := cmd.LookupString("collection")
			bs := int(cmd.LookupInt64("batchSize"))
			if bs <= 0 {
				bs = 500
			}
			mu.Lock()
			getMoreCalls++
			batch := makeBatch(nextOffset, bs)
			nextOffset += len(batch)
			var curID int64 = 424242
			if nextOffset >= totalDocsInColl {
				curID = 0
			}
			mu.Unlock()
			return BSONDoc{
				{Key: "cursor", Value: BSONDoc{
					{Key: "id", Value: curID},
					{Key: "ns", Value: dbName + "." + coll},
					{Key: "nextBatch", Value: batch},
				}},
				{Key: "ok", Value: float64(1)},
			}

		case "killCursors":
			mu.Lock()
			if arr, ok := cmd.LookupArray("cursors"); ok {
				for _, v := range arr {
					if id, ok := v.(int64); ok {
						killedCursors = append(killedCursors, id)
					}
				}
			}
			mu.Unlock()
			return BSONDoc{
				{Key: "cursorsKilled", Value: BSONArray{int64(424242)}},
				{Key: "ok", Value: float64(1)},
			}

		case "count":
			return BSONDoc{
				{Key: "n", Value: int64(totalDocsInColl)},
				{Key: "ok", Value: float64(1)},
			}

		case "update":
			mu.Lock()
			lastUpdateCmd = cmd
			mu.Unlock()
			return BSONDoc{
				{Key: "n", Value: int64(1)},
				{Key: "nModified", Value: int64(1)},
				{Key: "ok", Value: float64(1)},
			}

		case "dropIndexes":
			mu.Lock()
			lastDroppedIdx = cmd.LookupString("index")
			mu.Unlock()
			return BSONDoc{
				{Key: "nIndexesWas", Value: int64(2)},
				{Key: "ok", Value: float64(1)},
			}

		default:
			return BSONDoc{{Key: "ok", Value: float64(1)}}
		}
	})

	d := &Daemon{pool: NewConnPool(time.Minute), out: nil}
	defer d.pool.CloseAll()

	host, portStr, _ := net.SplitHostPort(srv.Addr())
	var port int
	_, _ = fmt.Sscanf(portStr, "%d", &port)
	conn := ConnParams{Host: host, Port: port}

	// 1. Test find with limit=1200 (exceeding old 500 cap!) + "database" alias (instead of "db")
	findRes := callMongoDaemonRPC(t, d, "find", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"limit":      1200,
	})
	if findRes["db"] != "commerce" {
		t.Fatalf("expected database alias 'commerce' to resolve db, got %v", findRes["db"])
	}
	docs, ok := findRes["documents"].([]any)
	if !ok || len(docs) != 1200 {
		t.Fatalf("expected 1200 documents via getMore cursor draining, got %d", len(docs))
	}
	mu.Lock()
	gmCount := getMoreCalls
	killedCount := len(killedCursors)
	mu.Unlock()
	if gmCount != 2 {
		t.Fatalf("expected 2 getMore batches (500 + 500 + 200), got %d", gmCount)
	}
	if killedCount != 1 || killedCursors[0] != 424242 {
		t.Fatalf("expected leftover open cursor 424242 to be cleaned up via killCursors, got %+v", killedCursors)
	}

	// 2. Test explicit keepCursor=true + op="getMore" + op="killCursors"
	curOpen := callMongoDaemonRPC(t, d, "find", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"batchSize":  200,
		"limit":      600,
		"keepCursor": true,
	})
	firstDocs := curOpen["documents"].([]any)
	if len(firstDocs) != 200 || curOpen["hasMore"] != true {
		t.Fatalf("expected 200 firstBatch docs with hasMore=true, got len=%d hasMore=%v", len(firstDocs), curOpen["hasMore"])
	}
	gmRes := callMongoDaemonRPC(t, d, "getMore", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"cursorId":   int64(424242),
		"batchSize":  250,
	})
	if len(gmRes["documents"].([]any)) != 250 {
		t.Fatalf("expected 250 docs from explicit getMore, got %d", len(gmRes["documents"].([]any)))
	}
	killRes := callMongoDaemonRPC(t, d, "killCursors", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"cursorId":   int64(424242),
	})
	if len(killRes["cursorsKilled"].([]any)) != 1 {
		t.Fatalf("expected 1 cursor killed, got %+v", killRes)
	}

	// 3. Test updateOne with Tauri's "database" + "document" alias (stripping _id on replacement)
	updRes := callMongoDaemonRPC(t, d, "updateOne", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"filter":     map[string]any{"_id": 1},
		"document":   map[string]any{"_id": 1, "label": "updated-item", "qty": 5},
	})
	if updRes["modifiedCount"] != float64(1) {
		t.Fatalf("unexpected updateOne result: %+v", updRes)
	}
	mu.Lock()
	uCmd := lastUpdateCmd
	mu.Unlock()
	if uCmd.LookupString("$db") != "commerce" {
		t.Fatalf("expected updateOne $db=commerce, got %q", uCmd.LookupString("$db"))
	}
	updatesArr, _ := uCmd.LookupArray("updates")
	uDoc, _ := updatesArr[0].(BSONDoc).LookupDoc("u")
	if _, hasID := uDoc.Lookup("_id"); hasID {
		t.Fatalf("expected _id to be stripped from replacement document, got %+v", uDoc)
	}
	if uDoc.LookupString("label") != "updated-item" {
		t.Fatalf("expected label='updated-item', got %+v", uDoc)
	}

	// 4. Test dropIndex with Tauri's "database" + "indexName" alias
	dropRes := callMongoDaemonRPC(t, d, "dropIndex", conn, map[string]any{
		"database":   "commerce",
		"collection": "orders",
		"indexName":  "idx_label_1",
	})
	if dropRes["dropped"] != "idx_label_1" {
		t.Fatalf("unexpected dropIndex response: %+v", dropRes)
	}
	mu.Lock()
	dropped := lastDroppedIdx
	mu.Unlock()
	if dropped != "idx_label_1" {
		t.Fatalf("expected server dropIndexes index='idx_label_1', got %q", dropped)
	}
}

func TestMongoReplicaSetSecondaryPreferredAndSelfSignedLeafTLS(t *testing.T) {
	// Generate a self-signed NON-CA leaf server certificate (!IsCA) for localhost / 127.0.0.1
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("ecdsa.GenerateKey: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(7),
		Subject:               pkix.Name{CommonName: "mongo-rs.local"},
		DNSNames:              []string{"mongo-rs.local", "localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  false, // Non-CA leaf cert!
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatalf("CreateCertificate: %v", err)
	}
	leafPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	srvTLSCfg := &tls.Config{
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}},
	}

	var (
		secondaryAddr string
		mu            sync.Mutex
		secReadPref   string
	)

	secondarySrv := startMockMongoServer(t, srvTLSCfg, func(cmd BSONDoc) BSONDoc {
		switch cmd[0].Key {
		case "hello", "ismaster":
			return BSONDoc{
				{Key: "setName", Value: "rs0"},
				{Key: "isWritablePrimary", Value: false},
				{Key: "secondary", Value: true},
				{Key: "maxWireVersion", Value: int32(17)},
				{Key: "ok", Value: float64(1)},
			}
		case "find":
			if rpDoc, ok := cmd.LookupDoc("$readPreference"); ok {
				mu.Lock()
				secReadPref = rpDoc.LookupString("mode")
				mu.Unlock()
			}
			return BSONDoc{
				{Key: "cursor", Value: BSONDoc{
					{Key: "id", Value: int64(0)},
					{Key: "ns", Value: "analytics.events"},
					{Key: "firstBatch", Value: BSONArray{
						BSONDoc{{Key: "_id", Value: int64(1)}, {Key: "source", Value: "secondary-node"}},
					}},
				}},
				{Key: "ok", Value: float64(1)},
			}
		default:
			return BSONDoc{{Key: "n", Value: int64(1)}, {Key: "ok", Value: float64(1)}}
		}
	})
	secondaryAddr = secondarySrv.Addr()

	primarySrv := startMockMongoServer(t, srvTLSCfg, func(cmd BSONDoc) BSONDoc {
		return BSONDoc{
			{Key: "setName", Value: "rs0"},
			{Key: "isWritablePrimary", Value: true},
			{Key: "secondary", Value: false},
			{Key: "primary", Value: "primary-placeholder"},
			{Key: "hosts", Value: BSONArray{secondaryAddr}},
			{Key: "maxWireVersion", Value: int32(17)},
			{Key: "ok", Value: float64(1)},
		}
	})

	d := &Daemon{pool: NewConnPool(time.Minute)}
	defer d.pool.CloseAll()

	directFalse := false
	conn := ConnParams{
		URI:              "mongodb://" + primarySrv.Addr() + "/analytics?readPreference=secondaryPreferred",
		TLSEnabled:       true,
		CAPEM:            leafPEM,
		TLSServerName:    "mongo-rs.local",
		DirectConnection: &directFalse,
	}
	res := callMongoDaemonRPC(t, d, "find", conn, map[string]any{
		"collection": "events",
	})
	docs := res["documents"].([]any)
	if len(docs) != 1 {
		t.Fatalf("expected 1 doc from secondary, got %+v", docs)
	}
	docBytes, _ := json.Marshal(docs[0])
	if !strings.Contains(string(docBytes), "secondary-node") {
		t.Fatalf("expected query to execute on replicaSet secondary node, got %s", string(docBytes))
	}
	mu.Lock()
	rpMode := secReadPref
	mu.Unlock()
	if rpMode != "secondaryPreferred" {
		t.Fatalf("expected OP_MSG $readPreference.mode='secondaryPreferred' on secondary, got %q", rpMode)
	}
	_ = bytes.Equal
}
