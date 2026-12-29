package sqlplugin

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"fastshell/plugins/internal/socks5dial"

	dm "gitee.com/chunanyong/dm"
	mysql "github.com/go-sql-driver/mysql"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/stdlib"
	mssql "github.com/microsoft/go-mssqldb"
	"github.com/microsoft/go-mssqldb/msdsn"
	go_ora "github.com/sijms/go-ora/v2"
	ora_net "github.com/sijms/go-ora/v2/network"
)

var (
	mysqlTLSSeq       atomic.Uint64
	mysqlSocksDialSeq atomic.Uint64
	mysqlSocksDialers sync.Map // proxySpec -> registered mysql net name
	dmSocksDialSeq    atomic.Uint64
	dmSocksDialers    sync.Map // proxySpec -> registered dm dialName
)

func registerMySQLSocks5Network(proxySpec string) string {
	if existing, ok := mysqlSocksDialers.Load(proxySpec); ok {
		return existing.(string)
	}
	netName := fmt.Sprintf("fastshell-socks5-%d", mysqlSocksDialSeq.Add(1))
	actual, loaded := mysqlSocksDialers.LoadOrStore(proxySpec, netName)
	if !loaded {
		mysql.RegisterDialContext(netName, func(ctx context.Context, addr string) (net.Conn, error) {
			dctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			return socks5dial.DialContext(dctx, proxySpec, "tcp", addr)
		})
	}
	return actual.(string)
}

func registerDMSocks5DialName(proxySpec string) string {
	if existing, ok := dmSocksDialers.Load(proxySpec); ok {
		return existing.(string)
	}
	dialName := fmt.Sprintf("fastshell-dm-socks5-%d", dmSocksDialSeq.Add(1))
	actual, loaded := dmSocksDialers.LoadOrStore(proxySpec, dialName)
	if !loaded {
		dm.RegisterDialContext(dialName, func(ctx context.Context, addr string) (net.Conn, error) {
			dctx, cancel := context.WithTimeout(ctx, 8*time.Second)
			defer cancel()
			return socks5dial.DialContext(dctx, proxySpec, "tcp", addr)
		})
	}
	return actual.(string)
}

func parsePEMCACerts(caPEM string) ([]*x509.Certificate, error) {
	return ParseCustomCACerts([]byte(strings.TrimSpace(caPEM)))
}

func parsePEMCACert(caPEM string) (*x509.Certificate, error) {
	certs, err := parsePEMCACerts(caPEM)
	if err != nil || len(certs) == 0 {
		return nil, Reject(ErrCustomCA)
	}
	return certs[0], nil
}

func sqlValueString(v any) string {
	return fmt.Sprintf("%v", v)
}

type ConnParams struct {
	Engine        Engine
	Host          string
	Port          uint16
	Database      string
	User          string
	Password      string
	TLSMode       uint8
	CustomCA      *x509.Certificate
	CustomCAs     []*x509.Certificate
	TLSServerName string
	Socks5Proxy   string
	ReadOnly      bool
}

func (p ConnParams) effectiveCustomCAs() []*x509.Certificate {
	if len(p.CustomCAs) > 0 {
		if p.CustomCA == nil {
			return p.CustomCAs
		}
		for _, c := range p.CustomCAs {
			if c != nil && bytes.Equal(c.Raw, p.CustomCA.Raw) {
				return p.CustomCAs
			}
		}
		out := make([]*x509.Certificate, 0, len(p.CustomCAs)+1)
		out = append(out, p.CustomCA)
		out = append(out, p.CustomCAs...)
		return out
	}
	if p.CustomCA != nil {
		return []*x509.Certificate{p.CustomCA}
	}
	return nil
}

func (p ConnParams) sessionGroupFingerprint() string {
	h := sha256.New()
	for _, s := range []string{
		string(p.Engine),
		strings.ToLower(strings.TrimSpace(p.Host)),
		strconv.Itoa(int(p.Port)),
		strings.TrimSpace(p.Database),
		p.User,
		p.Password,
		strconv.Itoa(int(p.TLSMode)),
		strings.TrimSpace(p.TLSServerName),
		strings.TrimSpace(p.Socks5Proxy),
	} {
		h.Write([]byte(s))
		h.Write([]byte{0})
	}
	for _, c := range p.effectiveCustomCAs() {
		if c != nil {
			h.Write(c.Raw)
			h.Write([]byte{0})
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

func OpenDatabase(ctx context.Context, p ConnParams) (*sql.DB, string, error) {
	p.Socks5Proxy = strings.TrimSpace(p.Socks5Proxy)
	if p.Socks5Proxy == "" {
		p.Socks5Proxy = strings.TrimSpace(os.Getenv("FASTSHELL_SQL_SOCKS5"))
	}
	if p.Socks5Proxy != "" {
		if len(p.Socks5Proxy) > 1024 || hasControlChars(p.Socks5Proxy) {
			return nil, "", Reject(ErrInvalid)
		}
		if _, err := socks5dial.ParseProxySpec(p.Socks5Proxy); err != nil {
			return nil, "", Reject(ErrInvalid)
		}
	}

	if p.TLSMode == TLSMySQLEncryptOnly && !p.Engine.IsMySQLFamily() && p.Engine != EngineDM {
		return nil, "", Reject(ErrInvalid)
	}
	if p.Port == 0 || strings.TrimSpace(p.User) == "" || !validHost(p.Host) {
		return nil, "", Reject(ErrInvalid)
	}
	if p.TLSMode != TLSVerify && p.TLSMode != TLSLoopbackPlain && p.TLSMode != TLSMySQLEncryptOnly && p.TLSMode != TLSAutomatic {
		return nil, "", Reject(ErrInvalid)
	}
	if p.TLSMode == TLSLoopbackPlain && p.Socks5Proxy == "" && p.Host != "127.0.0.1" && p.Host != "::1" {
		return nil, "", Reject(ErrInvalid)
	}
	if hasControlChars(p.User) || hasControlChars(p.Database) || len(p.Database) > 512 {
		return nil, "", Reject(ErrInvalid)
	}
	customCAs := p.effectiveCustomCAs()
	if len(customCAs) > 0 && p.TLSMode != TLSVerify {
		return nil, "", Reject(ErrCustomCA)
	}
	p.CustomCAs = customCAs
	if p.CustomCA == nil && len(customCAs) > 0 {
		p.CustomCA = customCAs[0]
	}
	serverName := p.Host
	if p.TLSServerName != "" {
		serverName = p.TLSServerName
	}

	connectCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	var (
		db          *sql.DB
		resolvedCat string
		err         error
	)
	switch p.Engine {
	case EnginePostgres, EngineKingbase:
		db, resolvedCat, err = openPostgresFamily(connectCtx, p, serverName)
	case EngineMySQL, EngineMariaDB:
		db, resolvedCat, err = openMySQLFamily(connectCtx, p, serverName)
	case EngineSQLServer:
		db, resolvedCat, err = openSQLServer(connectCtx, p, serverName)
	case EngineOracle:
		db, resolvedCat, err = openOracle(connectCtx, p, serverName)
	case EngineDM:
		db, resolvedCat, err = openDM(connectCtx, p, serverName)
	default:
		return nil, "", Reject(ErrDriver)
	}
	if err != nil {
		return nil, "", ClassifySQLError(p.Engine, err, true, len(customCAs) > 0)
	}
	db.SetMaxOpenConns(4)
	db.SetMaxIdleConns(2)
	db.SetConnMaxLifetime(15 * time.Minute)
	return db, resolvedCat, nil
}

func buildTLSConfig(mode uint8, serverName string, customCAs []*x509.Certificate) (*tls.Config, error) {
	switch mode {
	case TLSLoopbackPlain:
		return nil, nil
	case TLSMySQLEncryptOnly, TLSAutomatic:
		return &tls.Config{
			ServerName:         serverName,
			InsecureSkipVerify: true,
			MinVersion:         tls.VersionTLS12,
		}, nil
	case TLSVerify:
		cfg := &tls.Config{
			ServerName: serverName,
			MinVersion: tls.VersionTLS12,
		}
		if len(customCAs) > 0 {
			pool := x509.NewCertPool()
			hasNonCALeaf := false
			for _, c := range customCAs {
				if c != nil {
					pool.AddCert(c)
					if !c.IsCA {
						hasNonCALeaf = true
					}
				}
			}
			cfg.RootCAs = pool
			if hasNonCALeaf {
				pinned := append([]*x509.Certificate(nil), customCAs...)
				expectedSNI := serverName
				cfg.InsecureSkipVerify = true
				cfg.VerifyPeerCertificate = func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
					if len(rawCerts) == 0 {
						return errors.New("x509: server presented no certificates")
					}
					parsed := make([]*x509.Certificate, len(rawCerts))
					for i, raw := range rawCerts {
						c, err := x509.ParseCertificate(raw)
						if err != nil {
							return err
						}
						parsed[i] = c
					}
					inter := x509.NewCertPool()
					for _, ic := range parsed[1:] {
						inter.AddCert(ic)
					}
					opts := x509.VerifyOptions{
						DNSName:       expectedSNI,
						Roots:         pool,
						Intermediates: inter,
					}
					if _, verifyErr := parsed[0].Verify(opts); verifyErr == nil {
						return nil
					} else {
						now := time.Now()
						if now.Before(parsed[0].NotBefore) || now.After(parsed[0].NotAfter) {
							return verifyErr
						}
						if expectedSNI != "" {
							if hostErr := parsed[0].VerifyHostname(expectedSNI); hostErr != nil {
								return hostErr
							}
						}
						for _, p := range pinned {
							if p != nil && bytes.Equal(parsed[0].Raw, p.Raw) {
								return nil
							}
						}
						return verifyErr
					}
				}
			}
		}
		return cfg, nil
	default:
		return nil, Reject(ErrInvalid)
	}
}

func openPostgresFamily(ctx context.Context, p ConnParams, serverName string) (*sql.DB, string, error) {
	candidates := []string{p.Database}
	if p.Database == "" {
		if p.Engine == EngineKingbase {
			candidates = []string{"kingbase", "security", "test", "postgres", p.User}
		} else {
			candidates = []string{"postgres"}
		}
	}
	tlsCfg, err := buildTLSConfig(p.TLSMode, serverName, p.effectiveCustomCAs())
	if err != nil {
		return nil, "", err
	}

	var lastErr error
	for _, dbName := range candidates {
		if dbName == "" {
			continue
		}
		db, err := tryOpenPGX(ctx, p, dbName, tlsCfg)
		if err == nil {
			return db, dbName, nil
		}
		// In automatic mode, fall back to plaintext ONLY if the server explicitly rejected SSL negotiation,
		// never on certificate or authentication failure.
		if p.TLSMode == TLSAutomatic && tlsCfg != nil && isPGNoSSL(err) {
			db, err = tryOpenPGX(ctx, p, dbName, nil)
			if err == nil {
				return db, dbName, nil
			}
		}
		lastErr = err
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "3D000" && len(candidates) > 1 {
			continue
		}
		break
	}
	return nil, "", lastErr
}

func tryOpenPGX(ctx context.Context, p ConnParams, dbName string, tlsCfg *tls.Config) (*sql.DB, error) {
	cfg, err := pgx.ParseConfig("")
	if err != nil {
		return nil, err
	}
	cfg.Host = p.Host
	cfg.Port = p.Port
	cfg.Database = dbName
	cfg.User = p.User
	cfg.Password = p.Password
	cfg.ConnectTimeout = 8 * time.Second
	cfg.TLSConfig = tlsCfg
	cfg.Fallbacks = nil
	if cfg.RuntimeParams == nil {
		cfg.RuntimeParams = make(map[string]string)
	}
	cfg.RuntimeParams["application_name"] = "FastShell"
	cfg.RuntimeParams["client_encoding"] = "UTF8"
	if p.Socks5Proxy != "" {
		proxySpec := p.Socks5Proxy
		// Skip local DNS lookup so private VPC hostnames resolve remotely via SOCKS5 ATYP=0x03.
		cfg.LookupFunc = func(_ context.Context, host string) ([]string, error) {
			return []string{host}, nil
		}
		cfg.DialFunc = func(dctx context.Context, network, addr string) (net.Conn, error) {
			tctx, cancel := context.WithTimeout(dctx, 8*time.Second)
			defer cancel()
			return socks5dial.DialContext(tctx, proxySpec, network, addr)
		}
	}
	db := stdlib.OpenDB(*cfg)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	return db, nil
}

func isPGNoSSL(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "server refused tls") || strings.Contains(msg, "ssl is not enabled") ||
		strings.Contains(msg, "does not support ssl")
}

func openMySQLFamily(ctx context.Context, p ConnParams, serverName string) (*sql.DB, string, error) {
	cfg := mysql.NewConfig()
	cfg.User = p.User
	cfg.Passwd = p.Password
	cfg.Net = "tcp"
	if p.Socks5Proxy != "" {
		cfg.Net = registerMySQLSocks5Network(p.Socks5Proxy)
	}
	cfg.Addr = FormatEndpoint(p.Host, p.Port)
	cfg.DBName = p.Database
	cfg.Timeout = 10 * time.Second
	cfg.ReadTimeout = 65 * time.Second
	cfg.WriteTimeout = 30 * time.Second
	cfg.AllowNativePasswords = true
	cfg.AllowCleartextPasswords = false
	cfg.AllowOldPasswords = false
	cfg.MultiStatements = false
	cfg.InterpolateParams = false
	cfg.ParseTime = false

	switch p.TLSMode {
	case TLSLoopbackPlain:
		cfg.TLSConfig = "false"
	case TLSAutomatic:
		cfg.TLSConfig = "preferred"
	case TLSMySQLEncryptOnly:
		cfg.TLSConfig = "skip-verify"
	case TLSVerify:
		tlsCfg, err := buildTLSConfig(TLSVerify, serverName, p.effectiveCustomCAs())
		if err != nil {
			return nil, "", err
		}
		key := fmt.Sprintf("fastshell-ca-%d", mysqlTLSSeq.Add(1))
		if err := mysql.RegisterTLSConfig(key, tlsCfg); err != nil {
			return nil, "", Reject(ErrCustomCA)
		}
		cfg.TLSConfig = key
	}

	connector, err := mysql.NewConnector(cfg)
	if err != nil {
		return nil, "", err
	}
	db := sql.OpenDB(connector)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, "", err
	}
	return db, p.Database, nil
}

type mssqlSocks5Dialer struct {
	proxySpec string
	host      string
	timeout   time.Duration
}

func (d *mssqlSocks5Dialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	dctx, cancel := context.WithTimeout(ctx, d.timeout)
	defer cancel()
	return socks5dial.DialContext(dctx, d.proxySpec, network, addr)
}

// HostName implements mssql.HostDialer so go-mssqldb skips local net.LookupIP and passes private hostnames to SOCKS5.
func (d *mssqlSocks5Dialer) HostName() string {
	return d.host
}

func openSQLServer(ctx context.Context, p ConnParams, serverName string) (*sql.DB, string, error) {
	cfg := msdsn.Config{
		Host:        p.Host,
		Port:        uint64(p.Port),
		Database:    p.Database,
		User:        p.User,
		Password:    p.Password,
		AppName:     "FastShell",
		DialTimeout: 8 * time.Second,
		ConnTimeout: 20 * time.Second,
	}
	switch p.TLSMode {
	case TLSLoopbackPlain:
		cfg.Encryption = msdsn.EncryptionDisabled
	case TLSAutomatic:
		cfg.Encryption = msdsn.EncryptionOff
		cfg.TrustServerCertificate = true
	case TLSVerify:
		cfg.Encryption = msdsn.EncryptionRequired
		tlsCfg, err := buildTLSConfig(TLSVerify, serverName, p.effectiveCustomCAs())
		if err != nil {
			return nil, "", err
		}
		cfg.TLSConfig = tlsCfg
	default:
		return nil, "", Reject(ErrInvalid)
	}
	connector := mssql.NewConnectorConfig(cfg)
	if p.Socks5Proxy != "" {
		connector.Dialer = &mssqlSocks5Dialer{
			proxySpec: p.Socks5Proxy,
			host:      p.Host,
			timeout:   8 * time.Second,
		}
	}
	db := sql.OpenDB(connector)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, "", err
	}
	return db, p.Database, nil
}

type oracleNetDialer struct {
	proxySpec string
	tlsCfg    *tls.Config
	timeout   time.Duration
}

func (d *oracleNetDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	dctx, cancel := context.WithTimeout(ctx, d.timeout)
	defer cancel()

	var (
		raw net.Conn
		err error
	)
	if d.proxySpec != "" {
		raw, err = socks5dial.DialContext(dctx, d.proxySpec, network, address)
	} else {
		nd := &net.Dialer{Timeout: d.timeout}
		raw, err = nd.DialContext(dctx, network, address)
	}
	if err != nil {
		return nil, err
	}
	if d.tlsCfg == nil {
		return raw, nil
	}
	tlsConn := tls.Client(raw, d.tlsCfg.Clone())
	if err := tlsConn.HandshakeContext(dctx); err != nil {
		_ = raw.Close()
		return nil, err
	}
	return tlsConn, nil
}

func (d *oracleNetDialer) Dial(network, address string) (net.Conn, error) {
	return d.DialContext(context.Background(), network, address)
}

func openOracle(ctx context.Context, p ConnParams, serverName string) (*sql.DB, string, error) {
	if strings.TrimSpace(p.Database) == "" {
		return nil, "", Reject(ErrInvalid)
	}
	opts := map[string]string{
		"CONNECTION TIMEOUT": "8",
	}
	// Notice: Oracle default port 1521 uses plain TCP unless TLS_VERIFY is chosen (usually port 2484 TCPS).
	if p.TLSMode == TLSVerify {
		opts["SSL"] = "enable"
		opts["SSL Verify"] = "true"
	}
	connStr := go_ora.BuildUrl(p.Host, int(p.Port), p.Database, p.User, p.Password, opts)
	connector := go_ora.NewConnector(connStr)
	if oraConn, ok := connector.(*go_ora.OracleConnector); ok && (p.TLSMode == TLSVerify || p.Socks5Proxy != "") {
		var tlsCfg *tls.Config
		if p.TLSMode == TLSVerify {
			var err error
			tlsCfg, err = buildTLSConfig(TLSVerify, serverName, p.effectiveCustomCAs())
			if err != nil {
				return nil, "", err
			}
		}
		oraConn.Dialer(&oracleNetDialer{
			proxySpec: p.Socks5Proxy,
			tlsCfg:    tlsCfg,
			timeout:   8 * time.Second,
		})
	}
	db := sql.OpenDB(connector)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, "", err
	}
	var currentSchema string
	_ = db.QueryRowContext(ctx, "SELECT SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA') FROM DUAL").Scan(&currentSchema)
	if currentSchema == "" {
		currentSchema = strings.ToUpper(p.User)
	}
	return db, currentSchema, nil
}

// dmStartTLSConn intercepts DM8's initial 64-byte startup negotiation packet (cmd = 200) so we can:
// 1. Strictly enforce TLS encryption when requireTLS is true (TLSVerify / TLSMySQLEncryptOnly),
//    closing the socket BEFORE any credentials/login packets are transmitted if the DM8 server
//    reports ENABLE_ENCRYPT=0 (sslEncrypt=0) or auth-only unencrypted data mode (sslEncrypt=2);
// 2. Perform a real Go crypto/tls handshake with full X.509 CA chain, self-signed leaf pinning,
//    and SNI hostname verification (replacing gitee.com/chunanyong/dm's hardcoded InsecureSkipVerify: true!).
type dmStartTLSConn struct {
	mu          sync.Mutex
	raw         net.Conn
	tlsConn     *tls.Conn
	tlsCfg      *tls.Config
	requireTLS  bool
	handshakeOK bool
	stage       int // 0 = awaiting startup reply header, 1 = reading startup reply body, 2 = active
	hdrBuf      bytes.Buffer
	outBuf      bytes.Buffer
	remBody     int
	lastErr     *atomic.Value
}

const (
	dmPacketHeaderSize = 64
	dmStartupCmdCode   = 200
)

func (c *dmStartTLSConn) activeConn() net.Conn {
	if c.tlsConn != nil {
		return c.tlsConn
	}
	return c.raw
}

func (c *dmStartTLSConn) recordErr(err error) error {
	if err != nil && c.lastErr != nil {
		c.lastErr.Store(err)
	}
	return err
}

func (c *dmStartTLSConn) Read(b []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.outBuf.Len() > 0 {
		n, err := c.outBuf.Read(b)
		if c.outBuf.Len() == 0 && c.stage == 1 && c.remBody == 0 {
			if upgErr := c.finishStartupAndUpgradeTLS(); upgErr != nil {
				_ = c.raw.Close()
				return 0, c.recordErr(upgErr)
			}
		}
		return n, err
	}

	if c.stage == 2 {
		return c.activeConn().Read(b)
	}

	if c.stage == 0 {
		var tmp [dmPacketHeaderSize]byte
		for c.hdrBuf.Len() < dmPacketHeaderSize {
			need := dmPacketHeaderSize - c.hdrBuf.Len()
			n, err := c.raw.Read(tmp[:need])
			if n > 0 {
				c.hdrBuf.Write(tmp[:n])
			}
			if err != nil {
				return 0, err
			}
		}
		hdr := append([]byte(nil), c.hdrBuf.Bytes()...)
		c.hdrBuf.Reset()

		cmd := int16(binary.LittleEndian.Uint16(hdr[4:6]))
		bodyLen := int(int32(binary.LittleEndian.Uint32(hdr[6:10])))
		retCode := int32(binary.LittleEndian.Uint32(hdr[10:14]))
		sslEncrypt := int32(binary.LittleEndian.Uint32(hdr[20:24]))

		if cmd != dmStartupCmdCode || bodyLen < 0 || bodyLen > 1024*1024 {
			if c.requireTLS {
				_ = c.raw.Close()
				return 0, c.recordErr(errors.New("tls: unexpected non-DM8 or TLS-wrapped startup response"))
			}
			c.stage = 2
			c.outBuf.Write(hdr)
			return c.outBuf.Read(b)
		}

		if retCode >= 0 {
			switch sslEncrypt {
			case 0:
				if c.requireTLS {
					_ = c.raw.Close()
					return 0, c.recordErr(errors.New("tls: DM8 server refused SSL/TLS encryption (ENABLE_ENCRYPT=0); refusing plaintext downgrade"))
				}
				c.stage = 2
				c.outBuf.Write(hdr)
				return c.outBuf.Read(b)

			case 2:
				if c.requireTLS {
					_ = c.raw.Close()
					return 0, c.recordErr(errors.New("tls: DM8 server ENABLE_ENCRYPT=2 leaves SQL session traffic unencrypted and requires mTLS client keypair"))
				}
				c.stage = 2
				c.outBuf.Write(hdr)
				return c.outBuf.Read(b)

			case 1, 4:
				if c.tlsCfg == nil {
					_ = c.raw.Close()
					return 0, c.recordErr(errors.New("tls: DM8 server requires SSL/TLS encryption, but connection TLS mode is plaintext"))
				}
				// Zero sslEncrypt in the header delivered to gitee.com/chunanyong/dm so it uses our
				// verified *tls.Conn directly instead of wrapping a second unverified InsecureSkipVerify layer.
				// (Header byte 19 XOR checksum only covers bytes 0..18, so bytes 20..23 do not affect it.)
				binary.LittleEndian.PutUint32(hdr[20:24], 0)
				c.remBody = bodyLen
				c.stage = 1
				c.outBuf.Write(hdr)
				if c.remBody == 0 {
					if upgErr := c.finishStartupAndUpgradeTLS(); upgErr != nil {
						_ = c.raw.Close()
						return 0, c.recordErr(upgErr)
					}
				}
				return c.outBuf.Read(b)

			default:
				if c.requireTLS {
					_ = c.raw.Close()
					return 0, c.recordErr(fmt.Errorf("tls: unsupported DM8 sslEncrypt mode %d", sslEncrypt))
				}
				c.stage = 2
				c.outBuf.Write(hdr)
				return c.outBuf.Read(b)
			}
		}

		c.stage = 2
		c.outBuf.Write(hdr)
		return c.outBuf.Read(b)
	}

	// stage == 1: read exact remaining body bytes of startup response before TLS ClientHello
	if c.remBody > 0 {
		limit := len(b)
		if limit > c.remBody {
			limit = c.remBody
		}
		n, err := c.raw.Read(b[:limit])
		c.remBody -= n
		if err != nil {
			return n, err
		}
		if c.remBody == 0 {
			if upgErr := c.finishStartupAndUpgradeTLS(); upgErr != nil {
				_ = c.raw.Close()
				return 0, c.recordErr(upgErr)
			}
		}
		return n, nil
	}

	if upgErr := c.finishStartupAndUpgradeTLS(); upgErr != nil {
		_ = c.raw.Close()
		return 0, c.recordErr(upgErr)
	}
	return c.activeConn().Read(b)
}

func (c *dmStartTLSConn) finishStartupAndUpgradeTLS() error {
	if c.stage == 2 {
		return nil
	}
	hctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	tc := tls.Client(c.raw, c.tlsCfg.Clone())
	if err := tc.HandshakeContext(hctx); err != nil {
		return err
	}
	c.tlsConn = tc
	c.handshakeOK = true
	c.stage = 2
	return nil
}

func (c *dmStartTLSConn) Write(b []byte) (int, error) {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.Write(b)
}

func (c *dmStartTLSConn) Close() error {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.Close()
}

func (c *dmStartTLSConn) LocalAddr() net.Addr {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.LocalAddr()
}

func (c *dmStartTLSConn) RemoteAddr() net.Addr {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.RemoteAddr()
}

func (c *dmStartTLSConn) SetDeadline(t time.Time) error {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.SetDeadline(t)
}

func (c *dmStartTLSConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.SetReadDeadline(t)
}

func (c *dmStartTLSConn) SetWriteDeadline(t time.Time) error {
	c.mu.Lock()
	conn := c.activeConn()
	c.mu.Unlock()
	return conn.SetWriteDeadline(t)
}

func openDM(ctx context.Context, p ConnParams, serverName string) (*sql.DB, string, error) {
	tlsCfg, err := buildTLSConfig(p.TLSMode, serverName, p.effectiveCustomCAs())
	if err != nil {
		return nil, "", err
	}
	requireTLS := p.TLSMode == TLSVerify || p.TLSMode == TLSMySQLEncryptOnly

	tryOpenWithMode := func(directTLS bool) (*sql.DB, *atomic.Value, error) {
		var dialErrBox atomic.Value
		dialName := fmt.Sprintf("fastshell-dm-dial-%d", dmSocksDialSeq.Add(1))
		proxySpec := p.Socks5Proxy
		dm.RegisterDialContext(dialName, func(dctx context.Context, addr string) (net.Conn, error) {
			tctx, cancel := context.WithTimeout(dctx, 8*time.Second)
			defer cancel()

			var (
				rawConn net.Conn
				dErr    error
			)
			if proxySpec != "" {
				rawConn, dErr = socks5dial.DialContext(tctx, proxySpec, "tcp", addr)
			} else {
				nd := &net.Dialer{Timeout: 8 * time.Second}
				rawConn, dErr = nd.DialContext(tctx, "tcp", addr)
			}
			if dErr != nil {
				dialErrBox.Store(dErr)
				return nil, dErr
			}

			if directTLS {
				tc := tls.Client(rawConn, tlsCfg.Clone())
				if hErr := tc.HandshakeContext(tctx); hErr != nil {
					_ = rawConn.Close()
					dialErrBox.Store(hErr)
					return nil, hErr
				}
				// Wrap direct TLS connection in dmStartTLSConn with stage=0? No, inside a TLS-terminating proxy
				// the backend DM8 server typically has ENABLE_ENCRYPT=0; if DM8 also negotiates inner STARTTLS,
				// stage=2 passes bytes straight over the verified outer TLS tunnel.
				return tc, nil
			}

			return &dmStartTLSConn{
				raw:        rawConn,
				tlsCfg:     tlsCfg,
				requireTLS: requireTLS,
				lastErr:    &dialErrBox,
			}, nil
		})

		query := url.Values{}
		query.Set("connectTimeout", "8000")
		query.Set("socketTimeout", "20000")
		query.Set("dialName", dialName)
		if p.Database != "" {
			query.Set("schema", p.Database)
		}
		u := &url.URL{
			Scheme:   "dm",
			User:     url.UserPassword(p.User, p.Password),
			Host:     FormatEndpoint(p.Host, p.Port),
			RawQuery: query.Encode(),
		}
		db, openErr := sql.Open("dm", u.String())
		if openErr != nil {
			return nil, &dialErrBox, openErr
		}
		if pingErr := db.PingContext(ctx); pingErr != nil {
			_ = db.Close()
			if stored := dialErrBox.Load(); stored != nil {
				if realErr, ok := stored.(error); ok && realErr != nil {
					return nil, &dialErrBox, realErr
				}
			}
			return nil, &dialErrBox, pingErr
		}
		return db, &dialErrBox, nil
	}

	db, errBox, err := tryOpenWithMode(false)
	if err != nil && requireTLS && tlsCfg != nil {
		// If STARTTLS failed before DM8 returned an explicit ENABLE_ENCRYPT=0/2 header or x509 cert error
		// (for instance, DM8 is behind an external TLS-terminating proxy expecting ClientHello on byte 0),
		// probe direct TLS-on-connect once while still enforcing strict certificate/CA verification!
		lower := strings.ToLower(err.Error())
		explicitDowngradeOrCert := strings.Contains(lower, "enable_encrypt=") ||
			strings.Contains(lower, "x509:") ||
			strings.Contains(lower, "certificate")
		if !explicitDowngradeOrCert {
			if directDB, _, directErr := tryOpenWithMode(true); directErr == nil {
				db = directDB
				err = nil
			} else if strings.Contains(strings.ToLower(directErr.Error()), "x509:") ||
				strings.Contains(strings.ToLower(directErr.Error()), "certificate") {
				err = directErr
			}
		}
		_ = errBox
	}
	if err != nil {
		return nil, "", err
	}

	schema := p.Database
	if schema == "" {
		_ = db.QueryRowContext(ctx, "SELECT SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA') FROM DUAL").Scan(&schema)
		if schema == "" {
			schema = strings.ToUpper(p.User)
		}
	}
	return db, schema, nil
}

func ClassifySQLError(engine Engine, err error, isConnect bool, hasCustomCA bool) error {
	if err == nil {
		return nil
	}
	var rej *RejectedError
	if errors.As(err, &rej) {
		return rej
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return Reject(ErrTimeout)
	}
	if errors.Is(err, context.Canceled) {
		return Reject(ErrLaneClosed)
	}

	// Certificate / x509 failures
	var certInvalid x509.CertificateInvalidError
	var hostErr x509.HostnameError
	var unknownAuth x509.UnknownAuthorityError
	var sysRootsErr x509.SystemRootsError
	if errors.As(err, &certInvalid) || errors.As(err, &hostErr) || errors.As(err, &unknownAuth) || errors.As(err, &sysRootsErr) {
		return Reject(ErrCertificate)
	}
	var tlsRecordErr tls.RecordHeaderError
	var tlsAlertErr *tls.CertificateVerificationError
	if errors.As(err, &tlsAlertErr) {
		return Reject(ErrCertificate)
	}
	if errors.As(err, &tlsRecordErr) {
		return Reject(ErrTLS)
	}

	msg := err.Error()
	lower := strings.ToLower(msg)
	if strings.Contains(lower, "x509:") || strings.Contains(lower, "certificate") {
		if hasCustomCA && strings.Contains(lower, "parse") {
			return Reject(ErrCustomCA)
		}
		return Reject(ErrCertificate)
	}
	if isConnect && (strings.Contains(lower, "tls:") || strings.Contains(lower, "ssl") || strings.Contains(lower, "handshake")) {
		return Reject(ErrTLS)
	}
	if engine == EngineMySQL && strings.Contains(lower, "public key retrieval is not allowed") {
		return Reject(ErrAuthPublicKey)
	}
	if strings.Contains(lower, "i/o timeout") || strings.Contains(lower, "timeout") {
		if !isConnect {
			return Reject(ErrTimeout)
		}
	}

	code := uint8(ErrQuery)
	if isConnect {
		code = ErrConnect
	}

	var myErr *mysql.MySQLError
	if errors.As(err, &myErr) {
		state := string(myErr.SQLState[:])
		if myErr.Number == 1045 && (state == "" || state == "\x00\x00\x00\x00\x00") {
			state = "28000"
		}
		detail := sanitizeSQLDetail(myErr.Message)
		return RejectSQL(code, cleanSQLState(state), int32(myErr.Number), detail)
	}

	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		detail := sanitizeSQLDetail(pgErr.Message)
		return RejectSQL(code, cleanSQLState(pgErr.Code), 0, detail)
	}

	var msErr mssql.Error
	if errors.As(err, &msErr) {
		state := ""
		if msErr.Number == 18456 {
			state = "28000"
		}
		detail := sanitizeSQLDetail(msErr.Message)
		return RejectSQL(code, state, msErr.Number, detail)
	}

	var oraErr *ora_net.OracleError
	if errors.As(err, &oraErr) {
		state := ""
		if oraErr.ErrCode == 1017 {
			state = "28000"
		}
		detail := sanitizeSQLDetail(oraErr.ErrMsg)
		return RejectSQL(code, state, int32(oraErr.ErrCode), detail)
	}

	if isConnect && (strings.Contains(lower, "authentication") || strings.Contains(lower, "password") || strings.Contains(lower, "login failed") || strings.Contains(lower, "ora-01017")) {
		return RejectSQL(ErrConnect, "28000", 0, sanitizeSQLDetail(msg))
	}

	detail := sanitizeSQLDetail(msg)
	return RejectSQL(code, "", 0, detail)
}

// IsConnectionLostError reports whether an error on an established session indicates a broken
// network socket or terminated database server connection.
func IsConnectionLostError(engine Engine, err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, driver.ErrBadConn) || errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, net.ErrClosed) {
		return true
	}
	var myErr *mysql.MySQLError
	if errors.As(err, &myErr) {
		switch myErr.Number {
		case 1053, 2002, 2003, 2006, 2013:
			return true
		}
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		if strings.HasPrefix(pgErr.Code, "08") || pgErr.Code == "57P01" || pgErr.Code == "57P02" || pgErr.Code == "57P03" {
			return true
		}
	}
	var oraErr *ora_net.OracleError
	if errors.As(err, &oraErr) {
		switch oraErr.ErrCode {
		case 3113, 3114, 3135, 12541, 12545:
			return true
		}
	}
	lower := strings.ToLower(err.Error())
	for _, needle := range []string{
		"invalid connection",
		"bad connection",
		"connection reset",
		"broken pipe",
		"connection refused",
		"no route to host",
		"network is unreachable",
		"host is down",
		"server has gone away",
		"server closed the connection",
		"terminating connection",
		"closed network connection",
		"connection closed",
		"communication link failure",
		"unexpected eof",
	} {
		if strings.Contains(lower, needle) {
			return true
		}
	}
	if lower == "eof" || strings.HasSuffix(lower, ": eof") {
		return true
	}
	return false
}

func cleanSQLState(s string) string {
	if len(s) != 5 {
		return ""
	}
	for i := 0; i < 5; i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z')) {
			return ""
		}
	}
	return s
}

func sanitizeSQLDetail(msg string) string {
	msg = strings.TrimSpace(msg)
	if msg == "" {
		return ""
	}
	var b strings.Builder
	for _, r := range msg {
		if r == '\n' || r == '\r' || r == '\t' {
			b.WriteByte(' ')
		} else if !unicode.IsControl(r) {
			b.WriteRune(r)
		}
		if b.Len() >= 320 {
			break
		}
	}
	return strings.TrimSpace(b.String())
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func validHost(host string) bool {
	if host == "" || len(host) > 255 {
		return false
	}
	if strings.Contains(host, ":") {
		ip := net.ParseIP(host)
		return ip != nil
	}
	for _, r := range host {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '.' || r == '_') {
			return false
		}
	}
	return true
}
