package sqlplugin

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"database/sql"
	"database/sql/driver"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode"

	"fastshell/plugins/internal/socks5dial"

	mysql "github.com/go-sql-driver/mysql"
	"github.com/jackc/pgx/v5/pgconn"
	mssql "github.com/microsoft/go-mssqldb"
	ora_net "github.com/sijms/go-ora/v2/network"
)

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
