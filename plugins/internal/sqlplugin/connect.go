package sqlplugin

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"database/sql"
	"errors"
	"fmt"
	"net"
	"net/url"
	"strings"
	"sync/atomic"
	"time"
	"unicode"

	_ "gitee.com/chunanyong/dm"
	mysql "github.com/go-sql-driver/mysql"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/stdlib"
	mssql "github.com/microsoft/go-mssqldb"
	"github.com/microsoft/go-mssqldb/msdsn"
	go_ora "github.com/sijms/go-ora/v2"
	ora_net "github.com/sijms/go-ora/v2/network"
)

var mysqlTLSSeq atomic.Uint64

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
	TLSServerName string
}

func OpenDatabase(ctx context.Context, p ConnParams) (*sql.DB, string, error) {
	if p.TLSMode == TLSMySQLEncryptOnly && p.Engine != EngineMySQL {
		return nil, "", Reject(ErrInvalid)
	}
	if p.Port == 0 || strings.TrimSpace(p.User) == "" || !validHost(p.Host) {
		return nil, "", Reject(ErrInvalid)
	}
	if p.TLSMode != TLSVerify && p.TLSMode != TLSLoopbackPlain && p.TLSMode != TLSMySQLEncryptOnly && p.TLSMode != TLSAutomatic {
		return nil, "", Reject(ErrInvalid)
	}
	if p.TLSMode == TLSLoopbackPlain && p.Host != "127.0.0.1" && p.Host != "::1" {
		return nil, "", Reject(ErrInvalid)
	}
	if hasControlChars(p.User) || hasControlChars(p.Database) || len(p.Database) > 512 {
		return nil, "", Reject(ErrInvalid)
	}
	if p.CustomCA != nil && p.TLSMode != TLSVerify {
		return nil, "", Reject(ErrCustomCA)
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
		db, resolvedCat, err = openDM(connectCtx, p)
	default:
		return nil, "", Reject(ErrDriver)
	}
	if err != nil {
		return nil, "", ClassifySQLError(p.Engine, err, true, p.CustomCA != nil)
	}
	db.SetMaxOpenConns(2)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(15 * time.Minute)
	return db, resolvedCat, nil
}

func buildTLSConfig(mode uint8, serverName string, customCA *x509.Certificate) (*tls.Config, error) {
	switch mode {
	case TLSLoopbackPlain:
		return nil, nil
	case TLSMySQLEncryptOnly, TLSAutomatic:
		return &tls.Config{
			InsecureSkipVerify: true,
			MinVersion:         tls.VersionTLS12,
		}, nil
	case TLSVerify:
		cfg := &tls.Config{
			ServerName: serverName,
			MinVersion: tls.VersionTLS12,
		}
		if customCA != nil {
			pool := x509.NewCertPool()
			pool.AddCert(customCA)
			cfg.RootCAs = pool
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
	tlsCfg, err := buildTLSConfig(p.TLSMode, serverName, p.CustomCA)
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
		tlsCfg, err := buildTLSConfig(TLSVerify, serverName, p.CustomCA)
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
		tlsCfg, err := buildTLSConfig(TLSVerify, serverName, p.CustomCA)
		if err != nil {
			return nil, "", err
		}
		cfg.TLSConfig = tlsCfg
	default:
		return nil, "", Reject(ErrInvalid)
	}
	connector := mssql.NewConnectorConfig(cfg)
	db := sql.OpenDB(connector)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, "", err
	}
	return db, p.Database, nil
}

type oracleTLSDialer struct {
	tlsCfg  *tls.Config
	timeout time.Duration
}

func (d *oracleTLSDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	nd := &net.Dialer{Timeout: d.timeout}
	raw, err := nd.DialContext(ctx, network, address)
	if err != nil {
		return nil, err
	}
	tlsConn := tls.Client(raw, d.tlsCfg.Clone())
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		_ = raw.Close()
		return nil, err
	}
	return tlsConn, nil
}

func (d *oracleTLSDialer) Dial(network, address string) (net.Conn, error) {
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
	if oraConn, ok := connector.(*go_ora.OracleConnector); ok && p.TLSMode == TLSVerify {
		tlsCfg, err := buildTLSConfig(TLSVerify, serverName, p.CustomCA)
		if err != nil {
			return nil, "", err
		}
		oraConn.Dialer(&oracleTLSDialer{tlsCfg: tlsCfg, timeout: 8 * time.Second})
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

func openDM(ctx context.Context, p ConnParams) (*sql.DB, string, error) {
	query := url.Values{}
	query.Set("connectTimeout", "8000")
	query.Set("socketTimeout", "20000")
	if p.Database != "" {
		query.Set("schema", p.Database)
	}
	u := &url.URL{
		Scheme:   "dm",
		User:     url.UserPassword(p.User, p.Password),
		Host:     FormatEndpoint(p.Host, p.Port),
		RawQuery: query.Encode(),
	}
	db, err := sql.Open("dm", u.String())
	if err != nil {
		return nil, "", err
	}
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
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
		detail := ""
		if !isConnect {
			detail = sanitizeSQLDetail(myErr.Message)
		}
		return RejectSQL(code, cleanSQLState(state), int32(myErr.Number), detail)
	}

	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		detail := ""
		if !isConnect {
			detail = sanitizeSQLDetail(pgErr.Message)
		}
		return RejectSQL(code, cleanSQLState(pgErr.Code), 0, detail)
	}

	var msErr mssql.Error
	if errors.As(err, &msErr) {
		state := ""
		if msErr.Number == 18456 {
			state = "28000"
		}
		detail := ""
		if !isConnect {
			detail = sanitizeSQLDetail(msErr.Message)
		}
		return RejectSQL(code, state, msErr.Number, detail)
	}

	var oraErr *ora_net.OracleError
	if errors.As(err, &oraErr) {
		state := ""
		if oraErr.ErrCode == 1017 {
			state = "28000"
		}
		detail := ""
		if !isConnect {
			detail = sanitizeSQLDetail(oraErr.ErrMsg)
		}
		return RejectSQL(code, state, int32(oraErr.ErrCode), detail)
	}

	if isConnect && (strings.Contains(lower, "authentication") || strings.Contains(lower, "password") || strings.Contains(lower, "login failed") || strings.Contains(lower, "ora-01017")) {
		return RejectSQL(ErrConnect, "28000", 0, "")
	}

	detail := ""
	if !isConnect {
		detail = sanitizeSQLDetail(msg)
	}
	return RejectSQL(code, "", 0, detail)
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
