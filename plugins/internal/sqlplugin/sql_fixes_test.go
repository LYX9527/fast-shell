package sqlplugin

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// ============================================================================
// 1. DM8 TLS Non-Downgrade & Custom Multi-Cert CA Chain / Leaf Cert Pinning
// ============================================================================

type testCertChain struct {
	rootCert   *x509.Certificate
	rootPEM    []byte
	interCert  *x509.Certificate
	interPEM   []byte
	leafCert   *x509.Certificate
	leafPEM    []byte
	leafKey    *ecdsa.PrivateKey
	selfSigned *x509.Certificate
	selfPEM    []byte
	selfKey    *ecdsa.PrivateKey
}

func buildTestCertHierarchy(t *testing.T, dnsName string) testCertChain {
	t.Helper()
	now := time.Now()

	rootKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	rootTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "FastShell Test Root CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootTmpl, rootTmpl, &rootKey.PublicKey, rootKey)
	if err != nil {
		t.Fatalf("create root cert: %v", err)
	}
	rootCert, _ := x509.ParseCertificate(rootDER)

	interKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	interTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(2),
		Subject:               pkix.Name{CommonName: "FastShell Test Intermediate CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	interDER, err := x509.CreateCertificate(rand.Reader, interTmpl, rootCert, &interKey.PublicKey, rootKey)
	if err != nil {
		t.Fatalf("create intermediate cert: %v", err)
	}
	interCert, _ := x509.ParseCertificate(interDER)

	leafKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	leafTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(3),
		Subject:               pkix.Name{CommonName: dnsName},
		DNSNames:              []string{dnsName, "localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  false,
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, interCert, &leafKey.PublicKey, interKey)
	if err != nil {
		t.Fatalf("create leaf cert: %v", err)
	}
	leafCert, _ := x509.ParseCertificate(leafDER)

	selfKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	selfTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(4),
		Subject:               pkix.Name{CommonName: dnsName},
		DNSNames:              []string{dnsName, "localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  false, // Self-signed NON-CA leaf server certificate
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	selfDER, err := x509.CreateCertificate(rand.Reader, selfTmpl, selfTmpl, &selfKey.PublicKey, selfKey)
	if err != nil {
		t.Fatalf("create self-signed leaf cert: %v", err)
	}
	selfCert, _ := x509.ParseCertificate(selfDER)

	return testCertChain{
		rootCert:   rootCert,
		rootPEM:    pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootDER}),
		interCert:  interCert,
		interPEM:   pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: interDER}),
		leafCert:   leafCert,
		leafPEM:    pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
		leafKey:    leafKey,
		selfSigned: selfCert,
		selfPEM:    pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: selfDER}),
		selfKey:    selfKey,
	}
}

func TestParseCustomCACertsChainOver16KBAndSelfSignedLeaf(t *testing.T) {
	certs := buildTestCertHierarchy(t, "db.internal.corp")

	// 1. Multi-certificate PEM chain exceeding old 16 KB limit (e.g. ~24 KB PEM bundle)
	var bigBundle bytes.Buffer
	for i := 0; i < 20; i++ {
		bigBundle.Write(certs.rootPEM)
		if i%2 == 0 {
			bigBundle.Write(certs.interPEM)
		}
	}
	if bigBundle.Len() <= 16*1024 {
		t.Fatalf("expected test PEM bundle > 16KB, got %d", bigBundle.Len())
	}
	parsedChain, err := ParseCustomCACerts(bigBundle.Bytes())
	if err != nil {
		t.Fatalf("expected >16KB multi-cert PEM bundle to parse cleanly, got error: %v", err)
	}
	if len(parsedChain) != 30 {
		t.Fatalf("expected 30 parsed certificates in chain, got %d", len(parsedChain))
	}

	// 2. Concatenated multi-certificate DER chain (Root + Intermediate)
	concatDER := append(append([]byte(nil), certs.rootCert.Raw...), certs.interCert.Raw...)
	parsedDERChain, err := ParseCustomCACerts(concatDER)
	if err != nil || len(parsedDERChain) != 2 {
		t.Fatalf("expected concatenated DER chain of 2 certs to parse, err=%v len=%d", err, len(parsedDERChain))
	}

	// 3. Self-signed non-CA server leaf certificate (!cert.IsCA) via DER and PEM in WireReader
	for _, raw := range [][]byte{certs.selfSigned.Raw, certs.selfPEM} {
		var w WireWriter
		w.WriteI32(int32(len(raw)))
		w.WriteRaw(raw)
		w.WriteText("db.internal.corp")
		parsedLeafs, sni, _, _, pErr := ParseCustomCAChainAndOptions(NewWireReader(w.Bytes()), TLSVerify)
		if pErr != nil || len(parsedLeafs) != 1 || sni != "db.internal.corp" {
			t.Fatalf("expected non-CA self-signed leaf cert to be accepted, err=%v len=%d sni=%q",
				pErr, len(parsedLeafs), sni)
		}
	}
}

func startMockDM8Server(
	t *testing.T,
	sslEncryptMode int32,
	tlsCfg *tls.Config,
	sawPlaintextAfterStartup *atomic.Bool,
	sawEncryptedPostTLS *atomic.Bool,
) (string, uint16) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("net.Listen: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(5 * time.Second))

				// 1. Read DM8 64-byte startup request header + body
				var reqHdr [64]byte
				if _, err := io.ReadFull(c, reqHdr[:]); err != nil {
					return
				}
				cmd := int16(binary.LittleEndian.Uint16(reqHdr[4:6]))
				if cmd != 200 {
					return
				}
				reqBodyLen := int(int32(binary.LittleEndian.Uint32(reqHdr[6:10])))
				if reqBodyLen > 0 && reqBodyLen < 65536 {
					_, _ = io.ReadFull(c, make([]byte, reqBodyLen))
				}

				// 2. Build DM8 64-byte startup reply header + body (4 empty strings + serverVersion "8.1.3.100")
				const dmVer = "8.1.3.100"
				respBody := make([]byte, 16+4+len(dmVer))
				binary.LittleEndian.PutUint32(respBody[16:20], uint32(len(dmVer)))
				copy(respBody[20:], dmVer)

				var respHdr [64]byte
				binary.LittleEndian.PutUint16(respHdr[4:6], 200)                    // cmd = Dm_build_325 (200)
				binary.LittleEndian.PutUint32(respHdr[6:10], uint32(len(respBody))) // bodyLen
				binary.LittleEndian.PutUint32(respHdr[10:14], 0)                    // retCode = 0
				binary.LittleEndian.PutUint32(respHdr[20:24], uint32(sslEncryptMode))
				binary.LittleEndian.PutUint32(respHdr[28:32], 1)  // serverEncoding = UTF-8
				binary.LittleEndian.PutUint16(respHdr[47:49], 20) // Dm_build_880 = 47: MsgVersion
				var xor byte
				for i := 0; i < 19; i++ {
					xor ^= respHdr[i]
				}
				respHdr[19] = xor

				if _, err := c.Write(respHdr[:]); err != nil {
					return
				}
				if _, err := c.Write(respBody[:]); err != nil {
					return
				}

				if sslEncryptMode == 0 {
					// Check if client mistakenly sends plaintext login bytes!
					var probe [8]byte
					if n, _ := c.Read(probe[:]); n > 0 && sawPlaintextAfterStartup != nil {
						sawPlaintextAfterStartup.Store(true)
					}
					return
				}

				if (sslEncryptMode == 1 || sslEncryptMode == 4) && tlsCfg != nil {
					tlsSrv := tls.Server(c, tlsCfg)
					if err := tlsSrv.Handshake(); err != nil {
						return
					}
					// Read encrypted DM8 login packet over verified TLS!
					var loginHdr [64]byte
					if _, err := io.ReadFull(tlsSrv, loginHdr[:]); err == nil {
						if sawEncryptedPostTLS != nil {
							sawEncryptedPostTLS.Store(true)
						}
						// Return clean DM8 auth failure (-2501) with 32-byte body so dm_build_470 decodes cleanly
						var errReply [64]byte
						var errBody [32]byte
						loginCmd := binary.LittleEndian.Uint16(loginHdr[4:6])
						binary.LittleEndian.PutUint16(errReply[4:6], loginCmd)
						binary.LittleEndian.PutUint32(errReply[6:10], uint32(len(errBody)))
						ret := int32(-2501)
						binary.LittleEndian.PutUint32(errReply[10:14], uint32(ret))
						var rx byte
						for i := 0; i < 19; i++ {
							rx ^= errReply[i]
						}
						errReply[19] = rx
						_, _ = tlsSrv.Write(errReply[:])
						_, _ = tlsSrv.Write(errBody[:])
					}
				}
			}(conn)
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	p, _ := strconv.Atoi(portStr)
	return host, uint16(p)
}

func assertRejectedCode(t *testing.T, err error, expectedCode uint8) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected RejectedError code %d, got nil", expectedCode)
	}
	var rej *RejectedError
	if !errors.As(err, &rej) {
		t.Fatalf("expected *RejectedError code %d, got %T: %v", expectedCode, err, err)
	}
	if rej.Code != expectedCode {
		t.Fatalf("expected RejectedError code %d, got code %d (detail=%q)", expectedCode, rej.Code, rej.Detail)
	}
}

func TestDM8TLSNeverDowngradesToPlaintextAndVerifiesCertChain(t *testing.T) {
	certs := buildTestCertHierarchy(t, "dm8.internal.corp")

	// 1. P0 Security Check: DM8 server with ENABLE_ENCRYPT=0 MUST be blocked under TLSVerify & TLSMySQLEncryptOnly
	// BEFORE sending any plaintext credentials!
	var leakedPlaintext atomic.Bool
	plainHost, plainPort := startMockDM8Server(t, 0, nil, &leakedPlaintext, nil)

	for _, mode := range []uint8{TLSVerify, TLSMySQLEncryptOnly} {
		var cas []*x509.Certificate
		if mode == TLSVerify {
			cas = []*x509.Certificate{certs.rootCert}
		}
		_, _, err := OpenDatabase(context.Background(), ConnParams{
			Engine:        EngineDM,
			Host:          plainHost,
			Port:          plainPort,
			User:          "SYSDBA",
			Password:      "TopSecretPassword!",
			TLSMode:       mode,
			CustomCAs:     cas,
			TLSServerName: "dm8.internal.corp",
		})
		assertRejectedCode(t, err, ErrTLS)
		if leakedPlaintext.Load() {
			t.Fatalf("SECURITY FAILURE: DM8 client transmitted plaintext bytes after ENABLE_ENCRYPT=0 under TLSMode=%d!", mode)
		}
	}

	// 2. DM8 server with ENABLE_ENCRYPT=1 presenting untrusted cert MUST fail with ErrCertificate under TLSVerify
	chainSrvTLS := &tls.Config{
		Certificates: []tls.Certificate{{
			// Server only sends leaf cert; client must trust Root+Intermediate chain from CustomCAs!
			Certificate: [][]byte{certs.leafCert.Raw},
			PrivateKey:  certs.leafKey,
		}},
	}
	var sawEncryptedChain atomic.Bool
	tlsHost, tlsPort := startMockDM8Server(t, 1, chainSrvTLS, nil, &sawEncryptedChain)

	_, _, err := OpenDatabase(context.Background(), ConnParams{
		Engine:        EngineDM,
		Host:          tlsHost,
		Port:          tlsPort,
		User:          "SYSDBA",
		Password:      "SYSDBA",
		TLSMode:       TLSVerify,
		TLSServerName: "dm8.internal.corp",
	})
	assertRejectedCode(t, err, ErrCertificate)
	if sawEncryptedChain.Load() {
		t.Fatalf("untrusted DM8 server should have failed TLS handshake before login packet")
	}

	// 3. Passing CustomCAs [RootCA, IntermediateCA] + TLSServerName verifies the full chain and sends login inside TLS!
	_, _, err = OpenDatabase(context.Background(), ConnParams{
		Engine:        EngineDM,
		Host:          tlsHost,
		Port:          tlsPort,
		User:          "SYSDBA",
		Password:      "SYSDBA",
		TLSMode:       TLSVerify,
		CustomCAs:     []*x509.Certificate{certs.rootCert, certs.interCert},
		TLSServerName: "dm8.internal.corp",
	})
	if !sawEncryptedChain.Load() {
		t.Fatalf("expected DM8 TLS handshake with Root+Intermediate CustomCAs to succeed and transmit encrypted login, got err=%v", err)
	}

	// 4. Self-signed non-CA server leaf certificate (!IsCA) trusted via CustomCAs
	selfSrvTLS := &tls.Config{
		Certificates: []tls.Certificate{{
			Certificate: [][]byte{certs.selfSigned.Raw},
			PrivateKey:  certs.selfKey,
		}},
	}
	var sawEncryptedSelf atomic.Bool
	selfHost, selfPort := startMockDM8Server(t, 1, selfSrvTLS, nil, &sawEncryptedSelf)
	_, _, err = OpenDatabase(context.Background(), ConnParams{
		Engine:        EngineDM,
		Host:          selfHost,
		Port:          selfPort,
		User:          "SYSDBA",
		Password:      "SYSDBA",
		TLSMode:       TLSVerify,
		CustomCAs:     []*x509.Certificate{certs.selfSigned},
		TLSServerName: "dm8.internal.corp",
	})
	if !sawEncryptedSelf.Load() {
		t.Fatalf("expected DM8 TLS handshake with pinned self-signed non-CA leaf cert to succeed, got err=%v", err)
	}
}

func TestMariaDBEncryptOnlyNotRejectedAsErrInvalid(t *testing.T) {
	// Start and immediately close a listener to get an unused loopback port; MariaDB with TLSMySQLEncryptOnly
	// must pass protocol validation and attempt actual connection (ErrConnect), NOT reject with ErrInvalid (code 1)!
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("net.Listen: %v", err)
	}
	_, portStr, _ := net.SplitHostPort(ln.Addr().String())
	port, _ := strconv.Atoi(portStr)
	_ = ln.Close()

	_, _, err = OpenDatabase(context.Background(), ConnParams{
		Engine:   EngineMariaDB,
		Host:     "127.0.0.1",
		Port:     uint16(port),
		Database: "test",
		User:     "root",
		Password: "pw",
		TLSMode:  TLSMySQLEncryptOnly,
	})
	if err == nil {
		t.Fatalf("expected connection error on closed port")
	}
	var rej *RejectedError
	if !errors.As(err, &rej) || rej.Code == ErrInvalid {
		t.Fatalf("MariaDB TLSMySQLEncryptOnly must NOT be rejected with ErrInvalid (got %+v)", err)
	}
}

// ============================================================================
// 2. Wide Table (ColMax=2048), MySQL ENUM/SET/YEAR/BIT & PG Custom ENUM/Arrays
// ============================================================================

func TestColMax2048AndMySQLPGTypeMappings(t *testing.T) {
	if ColMax != 2048 {
		t.Fatalf("expected ColMax=2048, got %d", ColMax)
	}

	// Verify 1,600-column wide table passes appendCheckedColumn without ErrRange
	var wideCols []Column
	for i := 1; i <= 1600; i++ {
		err := appendCheckedColumn(&wideCols, Column{
			Name:     fmt.Sprintf("col_%04d", i),
			Position: i,
			Type:     ValText,
			RawType:  "varchar",
			Writable: true,
			Nullable: true,
		})
		if err != nil {
			t.Fatalf("appendCheckedColumn failed at column %d: %v", i, err)
		}
	}
	if len(wideCols) != 1600 {
		t.Fatalf("expected 1600 wide columns, got %d", len(wideCols))
	}

	// Verify MySQL ENUM, SET, YEAR, BIT type mapping & NOT NULL table insertability
	mysqlSession := NewSession(EngineMySQL)
	mysqlRules := NewMutationRules(mysqlSession)
	mysqlShape := &TableShape{
		Object:        ObjectRef{Catalog: "erp", Name: "orders", Type: "BASE TABLE"},
		Qualified:     "`erp`.`orders`",
		Engine:        EngineMySQL,
		Columns: []Column{
			{Name: "id", Position: 1, Type: mysqlValueType(EngineMySQL, "bigint", "bigint"), RawType: "bigint", IntegerBits: 64, Writable: false, GeneratedKey: true},
			{Name: "status", Position: 2, Type: mysqlValueType(EngineMySQL, "enum", "enum('NEW','PAID')"), RawType: "enum", Writable: true, Nullable: false},
			{Name: "flags", Position: 3, Type: mysqlValueType(EngineMySQL, "set", "set('VIP','RUSH')"), RawType: "set", Writable: true, Nullable: false},
			{Name: "fiscal_year", Position: 4, Type: mysqlValueType(EngineMySQL, "year", "year(4)"), RawType: "year", IntegerBits: 16, Unsigned: true, Writable: true, Nullable: false},
			{Name: "archived", Position: 5, Type: mysqlValueType(EngineMySQL, "bit", "bit(1)"), RawType: "bit", IntegerBits: mysqlBitWidth("bit(1)"), Unsigned: true, Writable: true, Nullable: false},
		},
		Key:           []int{0},
		EditCapable:   true,
		MutationTable: true,
	}
	for colIdx := 1; colIdx < len(mysqlShape.Columns); colIdx++ {
		if mysqlShape.Columns[colIdx].Type == ValUnknown {
			t.Fatalf("MySQL column %q mapped to ValUnknown", mysqlShape.Columns[colIdx].Name)
		}
		if !mysqlRules.Writable(mysqlShape, colIdx) {
			t.Fatalf("expected MySQL column %q to be writable", mysqlShape.Columns[colIdx].Name)
		}
	}
	insFlags := mysqlRules.InsertColumns(mysqlShape)
	if len(insFlags) != 5 {
		t.Fatalf("expected MySQL table with NOT NULL ENUM/SET/YEAR/BIT to allow row insertion, got nil InsertColumns")
	}
	if mysqlShape.BrowseProjection(4) != "CAST(`archived` AS UNSIGNED) AS `archived`" {
		t.Fatalf("unexpected MySQL BIT BrowseProjection: %s", mysqlShape.BrowseProjection(4))
	}

	// Verify BIT parsing (decimal, bool, binary literal b'...', 0b..., hex, and bit(1) overflow rejection)
	bit1Col := mysqlShape.Columns[4]
	for _, validInput := range []string{"0", "1", "true", "false", "b'1'", "0b0"} {
		if _, err := ParseTypedValue(EngineMySQL, bit1Col, validInput); err != nil {
			t.Fatalf("expected BIT(1) to accept %q, got %v", validInput, err)
		}
	}
	if _, err := ParseTypedValue(EngineMySQL, bit1Col, "2"); err == nil {
		t.Fatalf("expected BIT(1) to reject out-of-range value '2'")
	}

	// Verify raw MySQL BIT []byte{0x01} scans as numeric "1" instead of control character "\x01"
	bitCell, err := convertScannedCell([]byte{0x01}, "BIT", CellMax)
	if err != nil || bitCell.Value != "1" {
		t.Fatalf("expected raw BIT []byte{0x01} to convert to '1', got %+v err=%v", bitCell, err)
	}

	// Verify PostgreSQL custom ENUM (public.order_status, typtype='e') and Arrays (integer[], text[], typcategory='A')
	pgSession := NewSession(EnginePostgres)
	pgRules := NewMutationRules(pgSession)
	enumVT, enumCast := classifyPostgresColumnType("public", "order_status", "e", "E", "order_status")
	intArrVT, intArrCast := classifyPostgresColumnType("pg_catalog", "_int4", "b", "A", "integer[]")
	textArrVT, textArrCast := classifyPostgresColumnType("pg_catalog", "_text", "b", "A", "text[]")
	if enumVT != ValText || enumCast != "order_status" {
		t.Fatalf("unexpected PG custom enum classification: vt=%v cast=%q", enumVT, enumCast)
	}
	if intArrVT != ValText || intArrCast != "integer[]" || textArrVT != ValText || textArrCast != "text[]" {
		t.Fatalf("unexpected PG array classification: int=(%v,%q) text=(%v,%q)", intArrVT, intArrCast, textArrVT, textArrCast)
	}

	pgShape := &TableShape{
		Object:        ObjectRef{Catalog: "app", Schema: "public", Name: "tasks", Type: "TABLE"},
		Qualified:     `"public"."tasks"`,
		Engine:        EnginePostgres,
		Columns: []Column{
			{Name: "id", Position: 1, Type: ValInteger, RawType: "int4", IntegerBits: 32, Writable: true, SequenceDefault: true},
			{Name: "status", Position: 2, Type: enumVT, RawType: "order_status", PGCastType: enumCast, Writable: true, Nullable: false},
			{Name: "scores", Position: 3, Type: intArrVT, RawType: "_int4", PGCastType: intArrCast, Writable: true, Nullable: false},
		},
		Key:           []int{0},
		EditCapable:   true,
		MutationTable: true,
	}
	if pgIns := pgRules.InsertColumns(pgShape); len(pgIns) != 3 {
		t.Fatalf("expected PG table with NOT NULL custom ENUM & integer[] to allow row insertion, got nil")
	}
	if pgShape.Columns[2].ValuePlaceholder(EnginePostgres) != "CAST(? AS integer[])" {
		t.Fatalf("unexpected PG array ValuePlaceholder: %s", pgShape.Columns[2].ValuePlaceholder(EnginePostgres))
	}
}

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

func TestReadRowsWideTable2048Columns(t *testing.T) {
	db, _ := openStatefulMemDB(t, nil, "wide=2048")
	rows, err := db.Query("SELECT WIDE")
	if err != nil {
		t.Fatalf("wide query failed: %v", err)
	}
	defer rows.Close()

	res, _, _, err := ReadRowsWithOffset(rows, 0, 100, 0, CellMax, false, false)
	if err != nil {
		t.Fatalf("ReadRowsWithOffset failed on 2048-column wide table: %v", err)
	}
	if len(res.Columns) != 2048 || len(res.Rows) != 1 || len(res.Rows[0]) != 2048 {
		t.Fatalf("expected 2048 columns and 1 row, got cols=%d rows=%d", len(res.Columns), len(res.Rows))
	}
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
		pw.WriteI32(0)   // handle 0
		pw.WriteI32(0)   // offset
		pw.WriteI32(50)  // size
		pw.WriteBool(false)
		pw.WriteI32(0)   // filters
		pw.WriteI32(0)   // sorts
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

// ============================================================================
// 4. Writable CTE Read-Only Guard, MySQL EVENTS & Full Database Dump (View/Routine/Trigger/PG setval)
// ============================================================================

func TestWritableCTEReadOnlyGuard(t *testing.T) {
	blockedQueries := []string{
		`WITH d AS (DELETE FROM users WHERE id = 1 RETURNING *) SELECT * FROM d;`,
		`WITH u AS MATERIALIZED (UPDATE accounts SET balance = 0 RETURNING id) SELECT * FROM u`,
		`WITH ins AS (INSERT INTO audit_log VALUES (1)) SELECT 1`,
		`WITH src AS (SELECT 1 AS id) INSERT INTO users (id) SELECT id FROM src`,
		`WITH src AS (SELECT 1 AS id) MERGE INTO users t USING src ON t.id = src.id WHEN NOT MATCHED THEN INSERT (id) VALUES (src.id)`,
		`SELECT * INTO backup_users FROM users`,
		`SELECT * FROM users FOR UPDATE`,
		`EXPLAIN ANALYZE DELETE FROM users WHERE id = 1`,
		`/*!50000 DELETE FROM users */`,
	}
	for _, q := range blockedQueries {
		if IsReadOnlySQL(q, EnginePostgres) || IsReadOnlySQL(q, EngineMySQL) {
			t.Fatalf("SECURITY FAILURE: writable query passed IsReadOnlySQL: %s", q)
		}
	}

	allowedQueries := []string{
		`SELECT id, name FROM users WHERE status = 'DELETE'`,
		`WITH active_users AS (SELECT id, name FROM users WHERE active = true) SELECT * FROM active_users`,
		`EXPLAIN SELECT * FROM users`,
		`SHOW VARIABLES LIKE 'version%'`,
	}
	for _, q := range allowedQueries {
		if !IsReadOnlySQL(q, EnginePostgres) {
			t.Fatalf("expected read-only query to be allowed: %s", q)
		}
	}

	// Verify Worker in ReadOnly mode & OpExportData block writable CTEs with ErrReadOnly (code 7)
	db, _ := openStatefulMemDB(t, map[int64]string{1: "Alice"}, "")
	w := NewWorker(EnginePostgres, &RetainedMemory{})
	attachTestSessionDB(w, db, "appdb", "ro-group")
	w.session.SetReadOnly(true)

	var qReq WireWriter
	qReq.WriteText(`WITH d AS (DELETE FROM accounts RETURNING *) SELECT * FROM d`)
	qReq.WriteU32(100)
	qReq.WriteU32(0)
	rep := w.Handle(context.Background(), 1, 1, OpQueryEx, qReq.Bytes())
	if rep[9] != ErrReadOnly {
		t.Fatalf("expected ErrReadOnly (%d) on writable CTE in read-only session, got status %d", ErrReadOnly, rep[9])
	}

	// Even on a read-write session, OpExportData with a writable CTE must be blocked with ErrReadOnly!
	w.session.SetReadOnly(false)
	expJSON, _ := json.Marshal(ExportDataRequest{
		DestPath: filepath.Join(t.TempDir(), "out.csv"),
		Format:   "csv",
		SQL:      `WITH d AS (DELETE FROM accounts RETURNING *) SELECT * FROM d`,
	})
	var expReq WireWriter
	expReq.WriteText(string(expJSON))
	expRep := w.Handle(context.Background(), 2, 1, OpExportData, expReq.Bytes())
	if expRep[9] != ErrReadOnly {
		t.Fatalf("expected ErrReadOnly (%d) on writable CTE in OpExportData, got status %d", ErrReadOnly, expRep[9])
	}
}

func TestMySQLEventsAndFullDatabaseDumpWithViewsRoutinesTriggersAndSetval(t *testing.T) {
	db, _ := openStatefulMemDB(t, map[int64]string{1: "Alice"}, "")

	// 1. Verify MySQL OpListExtendedObjects returns information_schema.EVENTS
	mysqlWorker := NewWorker(EngineMySQL, &RetainedMemory{})
	attachTestSessionDB(mysqlWorker, db, "shopdb", "mysql-1")

	var evReq WireWriter
	evReq.WriteText(`{"database":"shopdb","kind":"events"}`)
	evFrame := mysqlWorker.Handle(context.Background(), 1, 1, OpListExtendedObjects, evReq.Bytes())
	if evFrame[9] != 0 {
		t.Fatalf("OpListExtendedObjects(events) failed with status %d", evFrame[9])
	}
	evJSON, err := NewWireReader(evFrame[HeaderSize:]).ReadText(ReplyMax, false)
	if err != nil {
		t.Fatalf("read extended objects JSON: %v", err)
	}
	var evResp ListExtendedObjectsResponse
	if err := json.Unmarshal([]byte(evJSON), &evResp); err != nil {
		t.Fatalf("unmarshal extended objects: %v", err)
	}
	if len(evResp.Objects) != 1 || evResp.Objects[0].Kind != "event" || evResp.Objects[0].Name != "purge_stale_logs" {
		t.Fatalf("expected MySQL event 'purge_stale_logs', got %+v", evResp.Objects)
	}
	if !strings.Contains(evResp.Objects[0].Definition, "CREATE EVENT") {
		t.Fatalf("expected full CREATE EVENT DDL, got %q", evResp.Objects[0].Definition)
	}

	// 2. Verify PostgreSQL OpDumpDatabase exports SEQUENCE + TABLE + INSERT + setval + VIEW + FUNCTION + TRIGGER
	pgWorker := NewWorker(EnginePostgres, &RetainedMemory{})
	attachTestSessionDB(pgWorker, db, "appdb", "pg-dump-1")

	dumpPath := filepath.Join(t.TempDir(), "full_backup.sql")
	dumpPayload, _ := json.Marshal(DumpDatabaseRequest{
		Database:    "appdb",
		Schema:      "public",
		IncludeDrop: true,
		IncludeData: true,
		OutputPath:  dumpPath,
	})
	var dumpReq WireWriter
	dumpReq.WriteText(string(dumpPayload))
	dumpFrame := pgWorker.Handle(context.Background(), 2, 1, OpDumpDatabase, dumpReq.Bytes())
	if dumpFrame[9] != 0 {
		t.Fatalf("OpDumpDatabase failed with status %d", dumpFrame[9])
	}

	sqlBytes, err := os.ReadFile(dumpPath)
	if err != nil {
		t.Fatalf("read dump file: %v", err)
	}
	dumpSQL := string(sqlBytes)
	for _, mustContain := range []string{
		`CREATE SEQUENCE IF NOT EXISTS "public"."accounts_id_seq"`,
		`CREATE TABLE "public"."accounts"`,
		`INSERT INTO "public"."accounts"`,
		`SELECT pg_catalog.setval('"public"."accounts_id_seq"', 42, true);`,
		`CREATE VIEW "public"."active_accounts_v" AS`,
		`CREATE OR REPLACE FUNCTION public.normalize_account_name`,
		`CREATE TRIGGER trg_accounts_audit`,
	} {
		if !strings.Contains(dumpSQL, mustContain) {
			t.Fatalf("expected dump SQL to contain %q, full dump:\n%s", mustContain, dumpSQL)
		}
	}
}
