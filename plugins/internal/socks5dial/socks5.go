package socks5dial

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const (
	socks5Version = 0x05

	authNone         = 0x00
	authUserPass     = 0x02
	authNoAcceptable = 0xFF
	userPassVersion  = 0x01

	cmdConnect = 0x01

	atypIPv4   = 0x01
	atypDomain = 0x03
	atypIPv6   = 0x04

	defaultHandshakeTimeout = 10 * time.Second
)

// ProxyConfig holds a parsed SOCKS5 proxy endpoint and optional RFC 1929 credentials.
type ProxyConfig struct {
	Addr     string
	Username string
	Password string
}

// ParseProxySpec parses either a "host:port" address (e.g. "127.0.0.1:55123" or "[::1]:1080")
// or a SOCKS5 URI (e.g. "socks5://user:pass@127.0.0.1:55123" or "socks5h://127.0.0.1:55123").
func ParseProxySpec(raw string) (ProxyConfig, error) {
	spec := strings.TrimSpace(raw)
	if spec == "" {
		return ProxyConfig{}, errors.New("socks5: empty proxy address")
	}
	for _, r := range spec {
		if unicode.IsControl(r) {
			return ProxyConfig{}, errors.New("socks5: control characters in proxy address")
		}
	}

	if strings.Contains(spec, "://") {
		u, err := url.Parse(spec)
		if err != nil {
			return ProxyConfig{}, fmt.Errorf("socks5: invalid proxy URI: %w", err)
		}
		scheme := strings.ToLower(u.Scheme)
		if scheme != "socks5" && scheme != "socks5h" && scheme != "socks" {
			return ProxyConfig{}, fmt.Errorf("socks5: unsupported proxy scheme %q", u.Scheme)
		}
		if u.Host == "" || (u.Path != "" && u.Path != "/") {
			return ProxyConfig{}, errors.New("socks5: invalid proxy URI host")
		}
		host, portNum, err := splitAndValidateHostPort(u.Host)
		if err != nil {
			return ProxyConfig{}, err
		}
		var user, pass string
		if u.User != nil {
			user = u.User.Username()
			pass, _ = u.User.Password()
		}
		if len(user) > 255 || len(pass) > 255 {
			return ProxyConfig{}, errors.New("socks5: credentials exceed 255 bytes")
		}
		return ProxyConfig{
			Addr:     net.JoinHostPort(host, strconv.Itoa(portNum)),
			Username: user,
			Password: pass,
		}, nil
	}

	host, portNum, err := splitAndValidateHostPort(spec)
	if err != nil {
		return ProxyConfig{}, err
	}
	return ProxyConfig{
		Addr: net.JoinHostPort(host, strconv.Itoa(portNum)),
	}, nil
}

// DialContext connects to targetAddr through the SOCKS5 proxy at proxySpec using RFC 1928
// (and RFC 1929 username/password auth if proxySpec contains socks5://user:pass@host:port).
// Domain targets use ATYP = 0x03 so DNS resolution occurs on the remote SOCKS5 server / SSH bastion.
func DialContext(ctx context.Context, proxySpec, network, targetAddr string) (net.Conn, error) {
	cfg, err := ParseProxySpec(proxySpec)
	if err != nil {
		return nil, err
	}
	return DialWithConfigContext(ctx, cfg, network, targetAddr)
}

// DialWithAuthContext connects to targetAddr through proxyAddr with explicit optional RFC 1929 credentials.
func DialWithAuthContext(ctx context.Context, proxyAddr, username, password, network, targetAddr string) (net.Conn, error) {
	cfg, err := ParseProxySpec(proxyAddr)
	if err != nil {
		return nil, err
	}
	if username != "" || password != "" {
		if len(username) > 255 || len(password) > 255 {
			return nil, errors.New("socks5: credentials exceed 255 bytes")
		}
		cfg.Username = username
		cfg.Password = password
	}
	return DialWithConfigContext(ctx, cfg, network, targetAddr)
}

// DialWithConfigContext executes the TCP dial to the SOCKS5 server and completes the RFC 1928/1929 CONNECT handshake.
func DialWithConfigContext(ctx context.Context, proxy ProxyConfig, network, targetAddr string) (net.Conn, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	switch strings.ToLower(strings.TrimSpace(network)) {
	case "", "tcp", "tcp4", "tcp6":
	default:
		return nil, fmt.Errorf("socks5: unsupported network %q", network)
	}
	if strings.TrimSpace(proxy.Addr) == "" {
		return nil, errors.New("socks5: empty proxy address")
	}
	if len(proxy.Username) > 255 || len(proxy.Password) > 255 {
		return nil, errors.New("socks5: credentials exceed 255 bytes")
	}

	targetHost, targetPort, err := splitAndValidateHostPort(targetAddr)
	if err != nil {
		return nil, fmt.Errorf("socks5: invalid target address %q: %w", targetAddr, err)
	}

	connectReq, err := buildConnectRequest(targetHost, uint16(targetPort))
	if err != nil {
		return nil, err
	}

	dialer := &net.Dialer{Timeout: defaultHandshakeTimeout}
	conn, err := dialer.DialContext(ctx, "tcp", proxy.Addr)
	if err != nil {
		return nil, fmt.Errorf("socks5: dial proxy %s: %w", proxy.Addr, err)
	}

	// Ensure context cancellation or timeout unblocks blocking socket reads/writes during handshake.
	handshakeDeadline := time.Now().Add(defaultHandshakeTimeout)
	if dl, ok := ctx.Deadline(); ok && dl.Before(handshakeDeadline) {
		handshakeDeadline = dl
	}
	_ = conn.SetDeadline(handshakeDeadline)

	handshakeDone := make(chan struct{})
	var closeOnCancel bool
	go func() {
		select {
		case <-handshakeDone:
		case <-ctx.Done():
			_ = conn.SetDeadline(time.Unix(1, 0))
		}
	}()

	err = performHandshake(conn, proxy, connectReq)
	close(handshakeDone)
	if err != nil {
		_ = conn.Close()
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		_ = closeOnCancel
		return nil, err
	}
	if ctxErr := ctx.Err(); ctxErr != nil {
		_ = conn.Close()
		return nil, ctxErr
	}

	// Clear handshake deadline before handing net.Conn to caller.
	if err := conn.SetDeadline(time.Time{}); err != nil {
		_ = conn.Close()
		return nil, err
	}
	return conn, nil
}

func performHandshake(conn net.Conn, proxy ProxyConfig, connectReq []byte) error {
	hasCreds := proxy.Username != "" || proxy.Password != ""
	var greeting []byte
	if hasCreds {
		greeting = []byte{socks5Version, 0x02, authNone, authUserPass}
	} else {
		greeting = []byte{socks5Version, 0x01, authNone}
	}
	if _, err := writeFull(conn, greeting); err != nil {
		return fmt.Errorf("socks5: write greeting: %w", err)
	}

	var methodRep [2]byte
	if _, err := io.ReadFull(conn, methodRep[:]); err != nil {
		return fmt.Errorf("socks5: read method selection: %w", err)
	}
	if methodRep[0] != socks5Version {
		return fmt.Errorf("socks5: unexpected protocol version 0x%02x", methodRep[0])
	}

	switch methodRep[1] {
	case authNone:
		// Proceed directly to CONNECT
	case authUserPass:
		if !hasCreds {
			return errors.New("socks5: proxy requires username/password authentication")
		}
		uLen := len(proxy.Username)
		pLen := len(proxy.Password)
		authReq := make([]byte, 3+uLen+pLen)
		authReq[0] = userPassVersion
		authReq[1] = byte(uLen)
		copy(authReq[2:2+uLen], proxy.Username)
		authReq[2+uLen] = byte(pLen)
		copy(authReq[3+uLen:], proxy.Password)

		if _, err := writeFull(conn, authReq); err != nil {
			return fmt.Errorf("socks5: write auth request: %w", err)
		}
		var authRep [2]byte
		if _, err := io.ReadFull(conn, authRep[:]); err != nil {
			return fmt.Errorf("socks5: read auth response: %w", err)
		}
		if authRep[0] != userPassVersion {
			return fmt.Errorf("socks5: unexpected auth subnegotiation version 0x%02x", authRep[0])
		}
		if authRep[1] != 0x00 {
			return errors.New("socks5: username/password authentication failed")
		}
	case authNoAcceptable:
		return errors.New("socks5: no acceptable authentication methods")
	default:
		return fmt.Errorf("socks5: unsupported auth method 0x%02x", methodRep[1])
	}

	// Send RFC 1928 CONNECT request
	if _, err := writeFull(conn, connectReq); err != nil {
		return fmt.Errorf("socks5: write connect request: %w", err)
	}

	var hdr [4]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return fmt.Errorf("socks5: read connect reply header: %w", err)
	}
	if hdr[0] != socks5Version {
		return fmt.Errorf("socks5: unexpected connect reply version 0x%02x", hdr[0])
	}
	repCode := hdr[1]
	atyp := hdr[3]

	// Always drain BND.ADDR + BND.PORT cleanly even on failure if available, or before returning success.
	var addrPortLen int
	switch atyp {
	case atypIPv4:
		addrPortLen = 4 + 2
	case atypIPv6:
		addrPortLen = 16 + 2
	case atypDomain:
		var dlen [1]byte
		if _, err := io.ReadFull(conn, dlen[:]); err != nil {
			if repCode != 0x00 {
				return replyCodeError(repCode)
			}
			return fmt.Errorf("socks5: read bound domain length: %w", err)
		}
		addrPortLen = int(dlen[0]) + 2
	default:
		if repCode != 0x00 {
			return replyCodeError(repCode)
		}
		return fmt.Errorf("socks5: unknown bound address type 0x%02x", atyp)
	}

	discard := make([]byte, addrPortLen)
	if _, err := io.ReadFull(conn, discard); err != nil {
		if repCode != 0x00 {
			return replyCodeError(repCode)
		}
		return fmt.Errorf("socks5: read bound address: %w", err)
	}

	if repCode != 0x00 {
		return replyCodeError(repCode)
	}
	return nil
}

func buildConnectRequest(host string, port uint16) ([]byte, error) {
	// Strip IPv6 zone identifier if present (e.g. "fe80::1%en0")
	cleanHost := host
	if pct := strings.IndexByte(cleanHost, '%'); pct >= 0 {
		cleanHost = cleanHost[:pct]
	}

	if ip := net.ParseIP(cleanHost); ip != nil {
		if ip4 := ip.To4(); ip4 != nil {
			req := make([]byte, 4+4+2)
			req[0] = socks5Version
			req[1] = cmdConnect
			req[2] = 0x00
			req[3] = atypIPv4
			copy(req[4:8], ip4)
			binary.BigEndian.PutUint16(req[8:10], port)
			return req, nil
		}
		ip16 := ip.To16()
		if ip16 == nil {
			return nil, fmt.Errorf("socks5: invalid IP address %q", host)
		}
		req := make([]byte, 4+16+2)
		req[0] = socks5Version
		req[1] = cmdConnect
		req[2] = 0x00
		req[3] = atypIPv6
		copy(req[4:20], ip16)
		binary.BigEndian.PutUint16(req[20:22], port)
		return req, nil
	}

	// Domain name: ATYP = 0x03 (remote DNS resolution on SOCKS5 server / SSH bastion!)
	if len(host) == 0 || len(host) > 255 {
		return nil, fmt.Errorf("socks5: domain name length %d out of range (1..255)", len(host))
	}
	for _, r := range host {
		if unicode.IsControl(r) || r == ' ' {
			return nil, fmt.Errorf("socks5: invalid characters in domain name %q", host)
		}
	}
	req := make([]byte, 4+1+len(host)+2)
	req[0] = socks5Version
	req[1] = cmdConnect
	req[2] = 0x00
	req[3] = atypDomain
	req[4] = byte(len(host))
	copy(req[5:5+len(host)], host)
	binary.BigEndian.PutUint16(req[5+len(host):], port)
	return req, nil
}

func splitAndValidateHostPort(addr string) (string, int, error) {
	host, portStr, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil {
		return "", 0, err
	}
	host = strings.TrimSpace(host)
	if host == "" {
		return "", 0, errors.New("empty host")
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum <= 0 || portNum > 65535 {
		return "", 0, fmt.Errorf("invalid port %q", portStr)
	}
	return host, portNum, nil
}

func writeFull(w io.Writer, buf []byte) (int, error) {
	total := 0
	for total < len(buf) {
		n, err := w.Write(buf[total:])
		total += n
		if err != nil {
			return total, err
		}
		if n == 0 {
			return total, io.ErrShortWrite
		}
	}
	return total, nil
}

func replyCodeError(code byte) error {
	switch code {
	case 0x01:
		return errors.New("socks5: general SOCKS server failure")
	case 0x02:
		return errors.New("socks5: connection not allowed by ruleset")
	case 0x03:
		return errors.New("socks5: network unreachable")
	case 0x04:
		return errors.New("socks5: host unreachable")
	case 0x05:
		return errors.New("socks5: connection refused")
	case 0x06:
		return errors.New("socks5: TTL expired")
	case 0x07:
		return errors.New("socks5: command not supported")
	case 0x08:
		return errors.New("socks5: address type not supported")
	default:
		return fmt.Errorf("socks5: connect failed with reply code 0x%02x", code)
	}
}
