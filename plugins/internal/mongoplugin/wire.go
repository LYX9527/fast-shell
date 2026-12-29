package mongoplugin

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"fastshell/plugins/internal/socks5dial"
)

var (
	lookupMongoSRV = net.LookupSRV
	lookupMongoTXT = net.LookupTXT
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
	DB                 string `json:"db,omitempty"` // alias
	AuthSource         string `json:"authSource,omitempty"`
	AuthMechanism      string `json:"authMechanism,omitempty"`
	ReadPreference     string `json:"readPreference,omitempty"`
	ReplicaSet         string `json:"replicaSet,omitempty"`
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
	ReadPreference     string // "" / "primary" | "primaryPreferred" | "secondary" | "secondaryPreferred" | "nearest"
	ReplicaSet         string
	TLSEnabled         bool
	CAPEM              string
	InsecureSkipVerify bool
	TLSServerName      string
	Socks5Proxy        string
	DirectConnection   bool
}

func normalizeReadPreference(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	switch strings.ToLower(trimmed) {
	case "primary":
		return "primary", nil
	case "primarypreferred", "primary_preferred", "primary-preferred":
		return "primaryPreferred", nil
	case "secondary":
		return "secondary", nil
	case "secondarypreferred", "secondary_preferred", "secondary-preferred":
		return "secondaryPreferred", nil
	case "nearest":
		return "nearest", nil
	default:
		return "", &MongoError{
			Code:    "INVALID_REQUEST",
			Message: fmt.Sprintf("unsupported readPreference %q", raw),
		}
	}
}

func (p ConnParams) Normalize() (ConnConfig, error) {
	defaultDB := strings.TrimSpace(p.Database)
	if defaultDB == "" {
		defaultDB = strings.TrimSpace(p.DB)
	}
	rp, err := normalizeReadPreference(p.ReadPreference)
	if err != nil {
		return ConnConfig{}, err
	}
	cfg := ConnConfig{
		Username:           p.Username,
		Password:           p.Password,
		DefaultDB:          defaultDB,
		AuthSource:         strings.TrimSpace(p.AuthSource),
		AuthMechanism:      strings.ToUpper(strings.TrimSpace(p.AuthMechanism)),
		ReadPreference:     rp,
		ReplicaSet:         strings.TrimSpace(p.ReplicaSet),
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
		if err := applyMongoURI(&cfg, rawURI, p.DirectConnection != nil, p.TLSEnabled); err != nil {
			return ConnConfig{}, err
		}
	} else {
		host := strings.TrimSpace(p.Host)
		if host == "" {
			return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: "missing MongoDB host or uri"}
		}
		// Tolerate full mongodb:// or mongodb+srv:// URI passed in the Host field
		lowerHost := strings.ToLower(host)
		if strings.HasPrefix(lowerHost, "mongodb://") || strings.HasPrefix(lowerHost, "mongodb+srv://") {
			if err := applyMongoURI(&cfg, host, p.DirectConnection != nil, p.TLSEnabled); err != nil {
				return ConnConfig{}, err
			}
		} else {
			port := p.Port
			if port == 0 {
				port = 27017
			}
			if port < 1 || port > 65535 {
				return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: "invalid MongoDB port"}
			}
			var hosts []string
			for _, part := range strings.Split(host, ",") {
				part = strings.TrimSpace(part)
				if part == "" {
					continue
				}
				if _, _, err := net.SplitHostPort(part); err == nil {
					hosts = append(hosts, part)
				} else {
					hosts = append(hosts, net.JoinHostPort(strings.Trim(part, "[]"), strconv.Itoa(port)))
				}
			}
			if len(hosts) == 0 {
				return ConnConfig{}, &MongoError{Code: "INVALID_REQUEST", Message: "missing MongoDB host or uri"}
			}
			cfg.Hosts = hosts
			if p.DirectConnection == nil && len(cfg.Hosts) == 1 && cfg.ReplicaSet == "" &&
				(cfg.ReadPreference == "" || cfg.ReadPreference == "primary") {
				cfg.DirectConnection = true
			}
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

func applyMongoURI(cfg *ConnConfig, rawURI string, explicitDirect bool, explicitTLS bool) error {
	const (
		prefixStd = "mongodb://"
		prefixSRV = "mongodb+srv://"
	)
	lowerURI := strings.ToLower(rawURI)
	isSRV := false
	var rest string
	switch {
	case strings.HasPrefix(lowerURI, prefixSRV):
		isSRV = true
		rest = rawURI[len(prefixSRV):]
		cfg.TLSEnabled = true
	case strings.HasPrefix(lowerURI, prefixStd):
		rest = rawURI[len(prefixStd):]
	default:
		return &MongoError{Code: "INVALID_REQUEST", Message: "MongoDB URI must start with mongodb:// or mongodb+srv://"}
	}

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

	explicitAuthSource := cfg.AuthSource != ""
	explicitAuthMech := cfg.AuthMechanism != ""
	explicitReadPref := cfg.ReadPreference != ""
	explicitReplicaSet := cfg.ReplicaSet != ""
	hasQueryAuthSource := false
	hasQueryDirectConn := false

	applyQueryOptions := func(rawQ string, fromTXT bool) error {
		qVals, err := url.ParseQuery(rawQ)
		if err != nil {
			if fromTXT {
				return &MongoError{Code: "CONNECT_FAILED", Message: "invalid MongoDB TXT record options"}
			}
			return &MongoError{Code: "INVALID_REQUEST", Message: "invalid query string in MongoDB URI"}
		}
		for k, vals := range qVals {
			if len(vals) == 0 {
				continue
			}
			v := strings.TrimSpace(vals[len(vals)-1])
			lowerK := strings.ToLower(k)
			if fromTXT {
				switch lowerK {
				case "authsource", "replicaset", "tls", "ssl", "loadbalanced", "readpreference":
				default:
					continue
				}
			}
			switch lowerK {
			case "authsource":
				hasQueryAuthSource = true
				if !explicitAuthSource {
					cfg.AuthSource = v
				}
			case "authmechanism":
				if !explicitAuthMech {
					cfg.AuthMechanism = strings.ToUpper(v)
				}
			case "replicaset":
				if !explicitReplicaSet {
					cfg.ReplicaSet = v
				}
			case "readpreference":
				if !explicitReadPref {
					rp, rpErr := normalizeReadPreference(v)
					if rpErr != nil {
						return rpErr
					}
					cfg.ReadPreference = rp
				}
			case "tls", "ssl":
				if strings.EqualFold(v, "true") || v == "1" {
					cfg.TLSEnabled = true
				} else if (strings.EqualFold(v, "false") || v == "0") && !explicitTLS {
					cfg.TLSEnabled = false
				}
			case "tlsinsecure", "tlsallowinvalidcertificates":
				if strings.EqualFold(v, "true") || v == "1" {
					cfg.InsecureSkipVerify = true
				}
			case "directconnection":
				hasQueryDirectConn = true
				if !explicitDirect {
					cfg.DirectConnection = strings.EqualFold(v, "true") || v == "1"
				}
			}
		}
		return nil
	}

	if isSRV {
		srvHost := strings.TrimSpace(rest)
		if srvHost == "" {
			return &MongoError{Code: "INVALID_REQUEST", Message: "missing host in mongodb+srv:// URI"}
		}
		if strings.Contains(srvHost, ",") {
			return &MongoError{Code: "INVALID_REQUEST", Message: "mongodb+srv:// URI cannot contain multiple hosts"}
		}
		if _, _, err := net.SplitHostPort(srvHost); err == nil {
			return &MongoError{Code: "INVALID_REQUEST", Message: "mongodb+srv:// URI cannot include a port number"}
		}
		srvHost = strings.TrimSuffix(strings.Trim(srvHost, "[]"), ".")
		_, srvRecords, err := lookupMongoSRV("mongodb", "tcp", srvHost)
		if err != nil || len(srvRecords) == 0 {
			msg := fmt.Sprintf("failed to resolve DNS SRV _mongodb._tcp.%s", srvHost)
			if err != nil {
				msg += ": " + err.Error()
			}
			return &MongoError{Code: "CONNECT_FAILED", Message: msg}
		}
		hosts := make([]string, 0, len(srvRecords))
		for _, rec := range srvRecords {
			if rec == nil {
				continue
			}
			target := strings.TrimSuffix(strings.TrimSpace(rec.Target), ".")
			if target == "" || rec.Port == 0 {
				continue
			}
			hosts = append(hosts, net.JoinHostPort(target, strconv.Itoa(int(rec.Port))))
		}
		if len(hosts) == 0 {
			return &MongoError{Code: "CONNECT_FAILED", Message: fmt.Sprintf("DNS SRV _mongodb._tcp.%s returned no valid targets", srvHost)}
		}
		cfg.Hosts = hosts

		if txtRecords, txtErr := lookupMongoTXT(srvHost); txtErr == nil && len(txtRecords) > 0 {
			// Per MongoDB Initial DNS Seedlist Discovery spec, concatenate TXT strings (if split across records/chunks)
			joinedTXT := strings.TrimSpace(strings.Join(txtRecords, "&"))
			if joinedTXT != "" {
				if err := applyQueryOptions(joinedTXT, true); err != nil {
					return err
				}
			}
		}
	} else {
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
	}

	if pathDB != "" && cfg.DefaultDB == "" {
		dbDec, err := url.PathUnescape(pathDB)
		if err == nil && dbDec != "" {
			cfg.DefaultDB = dbDec
		}
	}

	if queryPart != "" {
		if err := applyQueryOptions(queryPart, false); err != nil {
			return err
		}
	}

	// Per MongoDB URI spec: if URI specifies /db and no authSource query/TXT param, authSource defaults to /db
	if !hasQueryAuthSource && cfg.AuthSource == "" && pathDB != "" {
		cfg.AuthSource = cfg.DefaultDB
	}
	if !explicitDirect && !hasQueryDirectConn {
		if isSRV {
			cfg.DirectConnection = false
		} else if len(cfg.Hosts) == 1 && cfg.ReplicaSet == "" &&
			(cfg.ReadPreference == "" || cfg.ReadPreference == "primary") {
			cfg.DirectConnection = true
		}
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
		c.ReadPreference,
		c.ReplicaSet,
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
	Hosts             []string
	IsWritablePrimary bool
	Secondary         bool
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

func applyMongoCustomCerts(tlsCfg *tls.Config, certs []*x509.Certificate) {
	pool := x509.NewCertPool()
	hasNonCALeaf := false
	for _, c := range certs {
		pool.AddCert(c)
		if !c.IsCA {
			hasNonCALeaf = true
		}
	}
	tlsCfg.RootCAs = pool
	if hasNonCALeaf && !tlsCfg.InsecureSkipVerify {
		serverName := tlsCfg.ServerName
		pinned := append([]*x509.Certificate(nil), certs...)
		tlsCfg.InsecureSkipVerify = true
		tlsCfg.VerifyPeerCertificate = func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("tls: server presented no certificates")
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
				DNSName:       serverName,
				Roots:         pool,
				Intermediates: inter,
			}
			verifyErr := func() error {
				_, err := parsed[0].Verify(opts)
				return err
			}()
			if verifyErr == nil {
				return nil
			}
			now := time.Now()
			if now.Before(parsed[0].NotBefore) || now.After(parsed[0].NotAfter) {
				return verifyErr
			}
			if serverName != "" {
				if err := parsed[0].VerifyHostname(serverName); err != nil {
					return err
				}
			}
			for _, p := range pinned {
				if bytes.Equal(parsed[0].Raw, p.Raw) {
					return nil
				}
			}
			return verifyErr
		}
	}
}

func parseMongoPEMCerts(caPEM string) ([]*x509.Certificate, error) {
	rest := []byte(strings.TrimSpace(caPEM))
	var certs []*x509.Certificate
	for len(rest) > 0 {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			break
		}
		if blk.Type != "CERTIFICATE" {
			continue
		}
		c, err := x509.ParseCertificate(blk.Bytes)
		if err != nil {
			return nil, err
		}
		certs = append(certs, c)
	}
	if len(certs) == 0 {
		return nil, errors.New("no PEM certificates found")
	}
	return certs, nil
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
