package kafkaplugin

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"fastshell/plugins/internal/socks5dial"
)

const (
	maxCachedSchemas     = 1024
	maxDecompressedBytes = 4 * MiB
)

type SchemaRegistryConfig struct {
	URL         string
	Username    string
	Password    string
	BearerToken string
	CAPEM       string
	Socks5Proxy string
}

func (c SchemaRegistryConfig) Configured() bool {
	return strings.TrimSpace(c.URL) != ""
}

type CachedSchema struct {
	ID         int64
	RawJSON    []byte
	SchemaType string // "AVRO" | "PROTOBUF" | "JSON"
	SchemaText string
	Avro       *AvroType
	Proto      *ProtoSchema
	FetchedAt  time.Time
}

type schemaCacheKey struct {
	baseURL string
	authSig string
	id      int64
}

var globalSchemaCache = &schemaRegistryCache{
	entries: make(map[schemaCacheKey]*CachedSchema),
}

type schemaRegistryCache struct {
	mu      sync.RWMutex
	entries map[schemaCacheKey]*CachedSchema
	order   []schemaCacheKey
}

func (c *schemaRegistryCache) get(k schemaCacheKey) (*CachedSchema, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	v, ok := c.entries[k]
	return v, ok
}

func (c *schemaRegistryCache) put(k schemaCacheKey, val *CachedSchema) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, exists := c.entries[k]; !exists {
		if len(c.order) >= maxCachedSchemas {
			evict := c.order[0]
			c.order = c.order[1:]
			delete(c.entries, evict)
		}
		c.order = append(c.order, k)
	}
	c.entries[k] = val
}

// ParseSchemaRegistryField parses the 8th connection field in single-line mode:
// either a plain URL ("https://sr.example.com"), a URL with embedded Basic Auth ("https://user:pass@sr.example.com"),
// or a JSON config object `{"url":"...","username":"...","password":"...","bearerToken":"..."}`.
func ParseSchemaRegistryField(rawField string, caPEM string) (SchemaRegistryConfig, error) {
	trimmed := strings.TrimSpace(rawField)
	if trimmed == "" {
		return SchemaRegistryConfig{CAPEM: caPEM}, nil
	}
	if strings.HasPrefix(trimmed, "{") {
		var obj struct {
			URL         string `json:"url"`
			BasicAuth   string `json:"basicAuth"` // optional "user:pass"
			Username    string `json:"username"`
			Password    string `json:"password"`
			BearerToken string `json:"bearerToken"`
			Token       string `json:"token"`
		}
		if err := json.Unmarshal([]byte(trimmed), &obj); err != nil {
			return SchemaRegistryConfig{}, Fail("REGISTRY_INVALID_URL")
		}
		user, pass := obj.Username, obj.Password
		if user == "" && pass == "" && obj.BasicAuth != "" {
			if u, p, ok := strings.Cut(obj.BasicAuth, ":"); ok {
				user, pass = u, p
			} else {
				user = obj.BasicAuth
			}
		}
		tok := obj.BearerToken
		if tok == "" {
			tok = obj.Token
		}
		return NormalizeSchemaRegistryConfig(SchemaRegistryConfig{
			URL:         obj.URL,
			Username:    user,
			Password:    pass,
			BearerToken: tok,
			CAPEM:       caPEM,
		})
	}
	return NormalizeSchemaRegistryConfig(SchemaRegistryConfig{
		URL:   trimmed,
		CAPEM: caPEM,
	})
}

func NormalizeSchemaRegistryConfig(cfg SchemaRegistryConfig) (SchemaRegistryConfig, error) {
	rawURL := strings.TrimSpace(cfg.URL)
	if rawURL == "" {
		return SchemaRegistryConfig{}, nil
	}
	if HasControls(rawURL) || HasControls(cfg.Username) || HasControls(cfg.Password) || HasControls(cfg.BearerToken) {
		return SchemaRegistryConfig{}, Fail("REGISTRY_INVALID_URL")
	}
	u, err := url.Parse(rawURL)
	if err != nil || u.Host == "" || u.RawQuery != "" || u.Fragment != "" {
		return SchemaRegistryConfig{}, Fail("REGISTRY_INVALID_URL")
	}
	if portStr := u.Port(); portStr != "" {
		p, err := strconv.Atoi(portStr)
		if err != nil || p <= 0 || p > 65535 {
			return SchemaRegistryConfig{}, Fail("REGISTRY_INVALID_URL")
		}
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return SchemaRegistryConfig{}, Fail("REGISTRY_INVALID_URL")
	}
	// Extract URL-embedded Basic Auth credentials ("https://user:pass@host") and strip them from the clean URL
	if u.User != nil {
		urlUser := u.User.Username()
		urlPass, _ := u.User.Password()
		if cfg.Username == "" && cfg.Password == "" {
			cfg.Username = urlUser
			cfg.Password = urlPass
		}
		u.User = nil
	}
	proxy := strings.TrimSpace(cfg.Socks5Proxy)
	if proxy == "" {
		proxy = strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_SOCKS5"))
	}
	if proxy != "" {
		if _, err := socks5dial.ParseProxySpec(proxy); err != nil {
			return SchemaRegistryConfig{}, Fail("INVALID_REQUEST")
		}
	}
	cfg.Socks5Proxy = proxy
	cfg.URL = strings.TrimRight(u.String(), "/")
	return cfg, nil
}

func FetchCachedSchema(ctx context.Context, cfg SchemaRegistryConfig, id int64) (*CachedSchema, error) {
	norm, err := NormalizeSchemaRegistryConfig(cfg)
	if err != nil {
		return nil, err
	}
	if !norm.Configured() || id < 0 {
		return nil, Fail("REGISTRY_INVALID_URL")
	}

	h := sha256.Sum256([]byte(norm.Username + "\x00" + norm.Password + "\x00" + norm.BearerToken))
	key := schemaCacheKey{
		baseURL: norm.URL,
		authSig: hex.EncodeToString(h[:8]),
		id:      id,
	}
	if cached, ok := globalSchemaCache.get(key); ok {
		return cached, nil
	}

	endpoint := norm.URL + "/schemas/ids/" + strconv.FormatInt(id, 10)

	var tlsCfg *tls.Config
	if strings.HasPrefix(strings.ToLower(norm.URL), "https://") {
		tlsCfg = &tls.Config{MinVersion: tls.VersionTLS12}
		if strings.TrimSpace(norm.CAPEM) != "" {
			pool, err := x509.SystemCertPool()
			if err != nil || pool == nil {
				pool = x509.NewCertPool()
			}
			pool.AppendCertsFromPEM([]byte(norm.CAPEM))
			tlsCfg.RootCAs = pool
		}
	}

	dialCtx := (&net.Dialer{
		Timeout: 3 * time.Second,
	}).DialContext
	if norm.Socks5Proxy != "" {
		proxySpec := norm.Socks5Proxy
		dialCtx = func(ctx context.Context, network, addr string) (net.Conn, error) {
			dctx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			return socks5dial.DialContext(dctx, proxySpec, network, addr)
		}
	}

	transport := &http.Transport{
		Proxy:               nil,
		DialContext:         dialCtx,
		TLSHandshakeTimeout: 3 * time.Second,
		TLSClientConfig:     tlsCfg,
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   5 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	hctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	httpReq, err := http.NewRequestWithContext(hctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, Fail("REGISTRY_INVALID_URL")
	}
	httpReq.Header.Set("Accept", "application/vnd.schemaregistry.v1+json, application/json")
	if strings.TrimSpace(norm.BearerToken) != "" {
		tok := strings.TrimSpace(norm.BearerToken)
		if strings.HasPrefix(strings.ToLower(tok), "bearer ") {
			httpReq.Header.Set("Authorization", tok)
		} else {
			httpReq.Header.Set("Authorization", "Bearer "+tok)
		}
	} else if norm.Username != "" || norm.Password != "" {
		httpReq.SetBasicAuth(norm.Username, norm.Password)
	}

	resp, err := client.Do(httpReq)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, Fail("TIMEOUT")
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return nil, Fail("TIMEOUT")
		}
		return nil, Fail("REGISTRY_FAILED")
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotFound {
		return nil, Fail("REGISTRY_NOT_FOUND")
	}
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return nil, Fail("AUTHENTICATION_FAILED")
	}
	if resp.StatusCode != http.StatusOK {
		return nil, Fail("REGISTRY_FAILED")
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, MiB+1))
	if err != nil {
		return nil, Fail("REGISTRY_FAILED")
	}
	if len(body) > MiB {
		return nil, Fail("LIMIT_EXCEEDED")
	}
	jsonText, err := StrictUTF8(body)
	if err != nil {
		return nil, Fail("REGISTRY_FAILED")
	}
	trimmed := strings.TrimSpace(jsonText)
	if !strings.HasPrefix(trimmed, "{") || !strings.HasSuffix(trimmed, "}") {
		return nil, Fail("REGISTRY_FAILED")
	}

	var envelope struct {
		Schema     string `json:"schema"`
		SchemaType string `json:"schemaType"`
	}
	_ = json.Unmarshal(body, &envelope)
	sType := strings.ToUpper(strings.TrimSpace(envelope.SchemaType))
	if sType == "" {
		sType = "AVRO"
	}

	entry := &CachedSchema{
		ID:         id,
		RawJSON:    body,
		SchemaType: sType,
		SchemaText: envelope.Schema,
		FetchedAt:  time.Now(),
	}
	switch sType {
	case "AVRO":
		if envelope.Schema != "" {
			if compiled, err := ParseAvroSchema(envelope.Schema); err == nil {
				entry.Avro = compiled
			}
		}
	case "PROTOBUF":
		if envelope.Schema != "" {
			entry.Proto = ParseProtoSchema(envelope.Schema)
		}
	}

	globalSchemaCache.put(key, entry)
	return entry, nil
}

type DecodedPayloadInfo struct {
	DecodedJSON       string
	SchemaID          *int64
	SchemaFormat      string
	Compression       string
	DecompressedValue string
	decompressedBytes []byte
}

// CompiledLocalSchema holds a pre-parsed inline .proto or .avsc schema supplied by a daemon caller.
type CompiledLocalSchema struct {
	Kind        string // "protobuf" | "avro"
	Proto       *ProtoSchema
	ProtoMsg    *ProtoMessageDesc
	HasExplicit bool
	Avro        *AvroType
}

// CompileLocalSchema compiles an optional inline .proto or .avsc schema definition once per request.
func CompileLocalSchema(kind, schemaText, protobufMessageType string) (*CompiledLocalSchema, error) {
	k := strings.ToLower(strings.TrimSpace(kind))
	txt := strings.TrimSpace(schemaText)
	if k == "" && txt == "" {
		return nil, nil
	}
	if txt == "" || len(txt) > MiB {
		return nil, Fail("INVALID_REQUEST")
	}
	switch k {
	case "protobuf", "proto":
		ps := ParseProtoSchema(txt)
		if ps == nil || len(ps.Messages) == 0 {
			return nil, Fail("INVALID_REQUEST")
		}
		msgType := strings.TrimSpace(protobufMessageType)
		msgDesc := ps.ResolveByName(msgType)
		if msgType != "" && msgDesc == nil {
			return nil, Fail("INVALID_REQUEST")
		}
		return &CompiledLocalSchema{
			Kind:        "protobuf",
			Proto:       ps,
			ProtoMsg:    msgDesc,
			HasExplicit: msgType != "",
		}, nil

	case "avro", "avsc":
		av, err := ParseAvroSchema(txt)
		if err != nil || av == nil {
			return nil, Fail("INVALID_REQUEST")
		}
		return &CompiledLocalSchema{
			Kind: "avro",
			Avro: av,
		}, nil

	default:
		return nil, Fail("INVALID_REQUEST")
	}
}

// TryDecompressPayload auto-detects Gzip (0x1f 0x8b) and RFC 1950 Zlib payloads, verifying
// framing and checksums while guarding against zip bombs (bounded to 4 MiB).
func TryDecompressPayload(payload []byte) (compression string, raw []byte, utf8Preview string) {
	if len(payload) < 2 {
		return "", nil, ""
	}
	// 1. Gzip magic: 0x1f 0x8b
	if payload[0] == 0x1f && payload[1] == 0x8b {
		gr, err := gzip.NewReader(bytes.NewReader(payload))
		if err == nil {
			out, rErr := io.ReadAll(io.LimitReader(gr, maxDecompressedBytes+1))
			cErr := gr.Close()
			if rErr == nil && cErr == nil && len(out) <= maxDecompressedBytes {
				return "gzip", out, toLossyUTF8(out)
			}
		}
	}
	// 2. Zlib (RFC 1950): CM=8 (deflate), CINFO<=7 (<=32K window), and (CMF*256 + FLG) % 31 == 0
	cmf := payload[0]
	flg := payload[1]
	if len(payload) >= 6 && (cmf&0x0f) == 8 && (cmf>>4) <= 7 && ((uint16(cmf)<<8)|uint16(flg))%31 == 0 {
		zr, err := zlib.NewReader(bytes.NewReader(payload))
		if err == nil {
			out, rErr := io.ReadAll(io.LimitReader(zr, maxDecompressedBytes+1))
			cErr := zr.Close()
			if rErr == nil && cErr == nil && len(out) <= maxDecompressedBytes {
				return "zlib", out, toLossyUTF8(out)
			}
		}
	}
	return "", nil, ""
}

func toLossyUTF8(b []byte) string {
	if utf8.Valid(b) {
		return string(b)
	}
	return strings.ToValidUTF8(string(b), "\uFFFD")
}

func tryDecodeLocalSchemaBytes(local *CompiledLocalSchema, data []byte) (DecodedPayloadInfo, bool) {
	if local == nil || len(data) == 0 {
		return DecodedPayloadInfo{}, false
	}
	switch local.Kind {
	case "protobuf":
		// Check Confluent-framed Protobuf first (0x00 is never a valid raw Protobuf tag since field 0 is illegal).
		if len(data) >= 5 && data[0] == 0x00 {
			rawID := int32(binary.BigEndian.Uint32(data[1:5]))
			if rawID >= 0 {
				id64 := int64(rawID)
				if idxPath, wireBody, err := StripConfluentProtobufIndex(data[5:]); err == nil {
					desc := local.ProtoMsg
					if !local.HasExplicit && local.Proto != nil {
						if resolved := local.Proto.ResolveByIndex(idxPath); resolved != nil {
							desc = resolved
						}
					}
					if decoded, err := DecodeProtobufWireToJSON(wireBody, desc); err == nil {
						return DecodedPayloadInfo{
							DecodedJSON:  decoded,
							SchemaID:     &id64,
							SchemaFormat: "PROTOBUF",
						}, true
					}
				}
			}
		}
		if decoded, err := DecodeProtobufWireToJSON(data, local.ProtoMsg); err == nil {
			return DecodedPayloadInfo{
				DecodedJSON:  decoded,
				SchemaFormat: "PROTOBUF",
			}, true
		}

	case "avro":
		if len(data) >= 5 && data[0] == 0x00 {
			rawID := int32(binary.BigEndian.Uint32(data[1:5]))
			if rawID >= 0 {
				id64 := int64(rawID)
				if decoded, err := DecodeAvroBinary(local.Avro, data[5:]); err == nil {
					return DecodedPayloadInfo{
						DecodedJSON:  decoded,
						SchemaID:     &id64,
						SchemaFormat: "AVRO",
					}, true
				}
			}
		}
		if decoded, err := DecodeAvroBinary(local.Avro, data); err == nil {
			return DecodedPayloadInfo{
				DecodedJSON:  decoded,
				SchemaFormat: "AVRO",
			}, true
		}
	}
	return DecodedPayloadInfo{}, false
}

// TryDecodeWithOptions performs Gzip/Zlib auto-decompression, inline local .proto/.avsc decoding,
// and Confluent Schema Registry / raw Protobuf wire decoding.
func TryDecodeWithOptions(
	ctx context.Context,
	srCfg SchemaRegistryConfig,
	payload []byte,
	decodeFormat string,
	local *CompiledLocalSchema,
) DecodedPayloadInfo {
	if len(payload) == 0 {
		return DecodedPayloadInfo{}
	}
	comp, decompBytes, decompUTF8 := TryDecompressPayload(payload)

	var out DecodedPayloadInfo
	if local != nil {
		if info, ok := tryDecodeLocalSchemaBytes(local, payload); ok {
			out = info
		} else if len(decompBytes) > 0 {
			if info, ok := tryDecodeLocalSchemaBytes(local, decompBytes); ok {
				out = info
			}
		}
	}
	if out.DecodedJSON == "" {
		out = TryDecodeRecordPayload(ctx, srCfg, payload, decodeFormat)
		if out.DecodedJSON == "" && len(decompBytes) > 0 {
			out = TryDecodeRecordPayload(ctx, srCfg, decompBytes, decodeFormat)
		}
	}

	out.Compression = comp
	out.DecompressedValue = decompUTF8
	out.decompressedBytes = decompBytes
	return out
}

// TryDecodeRecordPayload automatically decodes Confluent Wire Format (0x00 + 4-byte schemaID) payloads
// via Schema Registry (Avro / Protobuf / JSON) or raw Wire-Protobuf when decodeFormat == "protobuf".
func TryDecodeRecordPayload(ctx context.Context, srCfg SchemaRegistryConfig, payload []byte, decodeFormat string) DecodedPayloadInfo {
	mode := strings.ToLower(strings.TrimSpace(decodeFormat))
	if mode == "none" || len(payload) == 0 {
		return DecodedPayloadInfo{}
	}

	// 1. Confluent Wire Format: [0x00][4-byte big-endian schemaID][encoded payload]
	if len(payload) >= 5 && payload[0] == 0x00 {
		rawID := int32(binary.BigEndian.Uint32(payload[1:5]))
		if rawID >= 0 {
			id64 := int64(rawID)
			rest := payload[5:]

			if srCfg.Configured() {
				if schema, err := FetchCachedSchema(ctx, srCfg, id64); err == nil && schema != nil {
					switch schema.SchemaType {
					case "AVRO":
						if schema.Avro != nil {
							if decoded, err := DecodeAvroBinary(schema.Avro, rest); err == nil {
								return DecodedPayloadInfo{
									DecodedJSON:  decoded,
									SchemaID:     &id64,
									SchemaFormat: "AVRO",
								}
							}
						}
					case "PROTOBUF":
						idxPath, wireBody, err := StripConfluentProtobufIndex(rest)
						if err == nil {
							var msgDesc *ProtoMessageDesc
							if schema.Proto != nil {
								msgDesc = schema.Proto.ResolveByIndex(idxPath)
							}
							if decoded, err := DecodeProtobufWireToJSON(wireBody, msgDesc); err == nil {
								return DecodedPayloadInfo{
									DecodedJSON:  decoded,
									SchemaID:     &id64,
									SchemaFormat: "PROTOBUF",
								}
							}
						}
					case "JSON":
						if json.Valid(rest) {
							var compact bytes.Buffer
							if json.Compact(&compact, rest) == nil {
								return DecodedPayloadInfo{
									DecodedJSON:  compact.String(),
									SchemaID:     &id64,
									SchemaFormat: "JSON",
								}
							}
						}
					}
				}
			}

			// If Schema Registry is unconfigured/unreachable but user explicitly requested Protobuf wire decode,
			// handle Confluent-framed Protobuf by stripping the ZigZag index array!
			if mode == "protobuf" {
				if _, wireBody, err := StripConfluentProtobufIndex(rest); err == nil {
					if decoded, err := DecodeProtobufWireToJSON(wireBody, nil); err == nil {
						return DecodedPayloadInfo{
							DecodedJSON:  decoded,
							SchemaID:     &id64,
							SchemaFormat: "PROTOBUF_WIRE",
						}
					}
				}
			}
		}
	}

	// 2. Explicit raw Protobuf Wire Format decode without Schema Registry
	if mode == "protobuf" {
		if decoded, err := DecodeProtobufWireToJSON(payload, nil); err == nil {
			return DecodedPayloadInfo{
				DecodedJSON:  decoded,
				SchemaFormat: "PROTOBUF_WIRE",
			}
		}
	}

	return DecodedPayloadInfo{}
}
