package kafkaplugin

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/twmb/franz-go/pkg/kerr"
	"github.com/twmb/franz-go/pkg/kgo"
)

const (
	MiB           = 1024 * 1024
	MaxInput      = 3 * MiB
	MaxOutput     = 8 * MiB
	MaxDaemonLine = 8 * MiB
	MaxRows       = 10_000
	MaxBytes      = MiB
	MaxPartitions = 1_000
	MaxFetch      = 500
	MaxHeaders    = 2_048
	MaxHeaderCnt  = 256
)

type Failure struct {
	Code string
}

func (f *Failure) Error() string { return f.Code }

func Fail(code string) error { return &Failure{Code: code} }

type Request struct {
	Operation string
	Data      [][]byte
}

func ReadRequest(r io.Reader) (*Request, error) {
	var line bytes.Buffer
	buf := make([]byte, 1)
	for {
		n, err := r.Read(buf)
		if n == 0 || err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		b := buf[0]
		if b == '\n' {
			break
		}
		if b != '\t' && (b < 32 || b > 126) {
			return nil, Fail("INVALID_REQUEST")
		}
		if line.Len() == MaxInput {
			return nil, Fail("LIMIT_EXCEEDED")
		}
		line.WriteByte(b)
	}

	raw := line.String()
	fields := strings.SplitN(raw, "\t", 24)
	if len(fields) == 0 {
		return nil, Fail("INVALID_REQUEST")
	}
	op := fields[0]
	var minArgs, maxArgs int
	switch op {
	case "health", "topics", "groups":
		minArgs, maxArgs = 0, 0
	case "topic", "configs", "group", "deleteTopic", "deleteGroup", "schema":
		minArgs, maxArgs = 1, 1
	case "alterTopicConfigs", "createPartitions":
		minArgs, maxArgs = 2, 2
	case "createTopic":
		minArgs, maxArgs = 3, 3
	case "resetGroupOffsets":
		minArgs, maxArgs = 4, 5
	case "fetch":
		minArgs, maxArgs = 5, 6
	case "produce", "receive":
		minArgs, maxArgs = 6, 7
	default:
		return nil, Fail("INVALID_REQUEST")
	}
	argCount := len(fields) - 9
	if argCount < minArgs || argCount > maxArgs {
		return nil, Fail("INVALID_REQUEST")
	}
	decoded := make([][]byte, len(fields)-1)
	for i := 1; i < len(fields); i++ {
		b, err := base64.StdEncoding.DecodeString(fields[i])
		if err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		decoded[i-1] = b
	}
	return &Request{Operation: op, Data: decoded}, nil
}

func (r *Request) ArgCount() int {
	if len(r.Data) <= 8 {
		return 0
	}
	return len(r.Data) - 8
}

func (r *Request) Field(i, limit int) (string, error) {
	if i < 0 || i >= len(r.Data) || len(r.Data[i]) > limit {
		return "", Fail("LIMIT_EXCEEDED")
	}
	return StrictUTF8(r.Data[i])
}

func (r *Request) Arg(i, limit int) (string, error) {
	return r.Field(8+i, limit)
}

func (r *Request) BytesArg(i int) ([]byte, error) {
	idx := 8 + i
	if idx < 0 || idx >= len(r.Data) {
		return nil, Fail("INVALID_REQUEST")
	}
	val := r.Data[idx]
	if len(val) > MaxBytes {
		return nil, Fail("RECORD_TOO_LARGE")
	}
	return val, nil
}

func StrictUTF8(b []byte) (string, error) {
	if !utf8.Valid(b) {
		return "", Fail("INVALID_REQUEST")
	}
	return string(b), nil
}

// RecordHeaderItem represents a lossless Kafka record header in responses (never truncated to 48 bytes).
type RecordHeaderItem struct {
	Key         string `json:"key"`
	ValueBase64 string `json:"valueBase64"`
	ValueUTF8   string `json:"valueUtf8"`
	IsNull      bool   `json:"isNull,omitempty"`
}

// BuildLosslessHeaders converts kgo.RecordHeader slice into lossless JSON-serializable RecordHeaderItem entries.
func BuildLosslessHeaders(headers []kgo.RecordHeader) []RecordHeaderItem {
	if len(headers) == 0 {
		return []RecordHeaderItem{}
	}
	out := make([]RecordHeaderItem, len(headers))
	for i, h := range headers {
		if h.Value == nil {
			out[i] = RecordHeaderItem{
				Key:         h.Key,
				ValueBase64: "",
				ValueUTF8:   "",
				IsNull:      true,
			}
			continue
		}
		utf8Val := ""
		if utf8.Valid(h.Value) {
			utf8Val = string(h.Value)
		} else {
			utf8Val = strings.ToValidUTF8(string(h.Value), "\uFFFD")
		}
		out[i] = RecordHeaderItem{
			Key:         h.Key,
			ValueBase64: base64.StdEncoding.EncodeToString(h.Value),
			ValueUTF8:   utf8Val,
		}
	}
	return out
}

// HeaderInput represents a user-supplied custom header when producing a Kafka record.
type HeaderInput struct {
	Key         string  `json:"key"`
	Value       *string `json:"value,omitempty"`
	ValueBase64 *string `json:"valueBase64,omitempty"`
	Encoding    string  `json:"encoding,omitempty"` // "utf-8" (default) | "base64" | "hex" | "null"
}

func ParseHeaderInputs(items []HeaderInput) ([]kgo.RecordHeader, error) {
	if len(items) == 0 {
		return nil, nil
	}
	if len(items) > MaxHeaderCnt {
		return nil, Fail("LIMIT_EXCEEDED")
	}
	out := make([]kgo.RecordHeader, 0, len(items))
	var totalBytes int
	for _, item := range items {
		if len(item.Key) > 4096 {
			return nil, Fail("INVALID_REQUEST")
		}
		enc := strings.ToLower(strings.TrimSpace(item.Encoding))
		var valBytes []byte
		switch {
		case enc == "null":
			valBytes = nil
		case item.ValueBase64 != nil && (enc == "" || enc == "base64" || enc == "b64"):
			decoded, err := DecodePayloadString(*item.ValueBase64, "base64")
			if err != nil {
				return nil, err
			}
			valBytes = decoded
		case item.Value == nil:
			valBytes = nil
		default:
			decoded, err := DecodePayloadString(*item.Value, enc)
			if err != nil {
				return nil, err
			}
			valBytes = decoded
		}
		totalBytes += len(item.Key) + len(valBytes)
		if totalBytes > MaxBytes {
			return nil, Fail("RECORD_TOO_LARGE")
		}
		out = append(out, kgo.RecordHeader{
			Key:   item.Key,
			Value: valBytes,
		})
	}
	return out, nil
}

func ParseHeadersJSON(rawJSON string) ([]kgo.RecordHeader, error) {
	trimmed := strings.TrimSpace(rawJSON)
	if trimmed == "" || trimmed == "[]" || trimmed == "null" {
		return nil, nil
	}
	var items []HeaderInput
	if err := json.Unmarshal([]byte(trimmed), &items); err != nil {
		return nil, Fail("INVALID_REQUEST")
	}
	return ParseHeaderInputs(items)
}

func DecodePayloadString(raw string, encoding string) ([]byte, error) {
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "", "utf-8", "utf8", "text", "json":
		if len(raw) > MaxBytes {
			return nil, Fail("RECORD_TOO_LARGE")
		}
		return []byte(raw), nil
	case "base64", "b64":
		var clean strings.Builder
		clean.Grow(len(raw))
		for i := 0; i < len(raw); i++ {
			c := raw[i]
			if c != ' ' && c != '\n' && c != '\r' && c != '\t' {
				clean.WriteByte(c)
			}
		}
		s := clean.String()
		b, err := base64.StdEncoding.DecodeString(s)
		if err != nil {
			b, err = base64.RawStdEncoding.DecodeString(s)
		}
		if err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		if len(b) > MaxBytes {
			return nil, Fail("RECORD_TOO_LARGE")
		}
		return b, nil
	case "hex":
		s := strings.TrimSpace(raw)
		s = strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
		var clean strings.Builder
		clean.Grow(len(s))
		for i := 0; i < len(s); i++ {
			c := s[i]
			if c != ' ' && c != '\n' && c != '\r' && c != '\t' && c != ':' && c != '-' {
				clean.WriteByte(c)
			}
		}
		b, err := hex.DecodeString(clean.String())
		if err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		if len(b) > MaxBytes {
			return nil, Fail("RECORD_TOO_LARGE")
		}
		return b, nil
	default:
		return nil, Fail("INVALID_REQUEST")
	}
}

var (
	digitsOnlyPattern = regexp.MustCompile(`^[0-9]+$`)
	topicNamePattern  = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)
)

func ParseNumber(val string, minV, maxV int64) (int64, error) {
	if !digitsOnlyPattern.MatchString(val) {
		return 0, Fail("INVALID_REQUEST")
	}
	n, err := strconv.ParseInt(val, 10, 64)
	if err != nil || n < minV || n > maxV {
		return 0, Fail("INVALID_REQUEST")
	}
	return n, nil
}

func ParseBool(val string) (bool, error) {
	switch val {
	case "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, Fail("INVALID_REQUEST")
	}
}

func CheckSize(count, maxV int) error {
	if count > maxV {
		return Fail("LIMIT_EXCEEDED")
	}
	return nil
}

func HasControls(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func ValidateTopicName(name string) (string, error) {
	if name == "" || name == "." || name == ".." || len(name) > 249 || !topicNamePattern.MatchString(name) {
		return "", Fail("INVALID_REQUEST")
	}
	return name, nil
}

func ValidateGroupName(name string) (string, error) {
	if strings.TrimSpace(name) == "" || len(name) > 512 || HasControls(name) {
		return "", Fail("INVALID_REQUEST")
	}
	return name, nil
}

func ParseOptionalPartition(val string) (*int32, error) {
	if val == "" {
		return nil, nil
	}
	n, err := ParseNumber(val, 0, int64(1<<31-1))
	if err != nil {
		return nil, err
	}
	p := int32(n)
	return &p, nil
}

func ParsePartitionCSV(csvStr string) ([]int32, error) {
	trimmed := strings.TrimSpace(csvStr)
	if trimmed == "" {
		return nil, nil
	}
	parts := strings.Split(trimmed, ",")
	if err := CheckSize(len(parts), MaxPartitions); err != nil {
		return nil, err
	}
	seen := make(map[int32]bool, len(parts))
	out := make([]int32, 0, len(parts))
	for _, raw := range parts {
		pStr := strings.TrimSpace(raw)
		n, err := ParseNumber(pStr, 0, int64(1<<31-1))
		if err != nil {
			return nil, err
		}
		p := int32(n)
		if !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	return out, nil
}

type Reply struct {
	buf   bytes.Buffer
	count int
}

func EncodedRowSize(kind string, fields ...[]byte) int64 {
	size := int64(len(kind)) + 1
	for _, f := range fields {
		size += 1 + 4*((int64(len(f))+2)/3)
	}
	return size
}

func (r *Reply) RowStrings(kind string, fields ...string) error {
	raw := make([][]byte, len(fields))
	for i, s := range fields {
		raw[i] = []byte(s)
	}
	if !r.TryRow(0, kind, raw...) {
		return Fail("LIMIT_EXCEEDED")
	}
	return nil
}

func (r *Reply) TryRow(reservedBytes int64, kind string, fields ...[]byte) bool {
	if r.count == MaxRows || int64(r.buf.Len())+EncodedRowSize(kind, fields...)+reservedBytes+3 > MaxOutput {
		return false
	}
	r.count++
	r.buf.WriteString(kind)
	for _, f := range fields {
		r.buf.WriteByte('\t')
		r.buf.WriteString(base64.StdEncoding.EncodeToString(f))
	}
	r.buf.WriteByte('\n')
	return true
}

func (r *Reply) Finish() []byte {
	r.buf.WriteString("OK\n")
	return r.buf.Bytes()
}

func FormatErrorLine(code string) []byte {
	return []byte("ERROR\t" + base64.StdEncoding.EncodeToString([]byte(code)) + "\n")
}

func ClassifyError(err error, writing bool) string {
	if err == nil {
		return "KAFKA_ERROR"
	}
	var fail *Failure
	if errors.As(err, &fail) {
		return fail.Code
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		if writing {
			return "WRITE_OUTCOME_UNKNOWN"
		}
		return "TIMEOUT"
	}

	var certInvalid x509.CertificateInvalidError
	var hostErr x509.HostnameError
	var unknownAuth x509.UnknownAuthorityError
	var sysRootsErr x509.SystemRootsError
	var tlsVerErr *tls.CertificateVerificationError
	var tlsRecErr tls.RecordHeaderError
	if errors.As(err, &certInvalid) || errors.As(err, &hostErr) || errors.As(err, &unknownAuth) ||
		errors.As(err, &sysRootsErr) || errors.As(err, &tlsVerErr) || errors.As(err, &tlsRecErr) {
		return "TLS_FAILED"
	}

	var ke *kerr.Error
	if errors.As(err, &ke) {
		switch ke {
		case kerr.SaslAuthenticationFailed, kerr.UnsupportedSaslMechanism, kerr.IllegalSaslState:
			return "AUTHENTICATION_FAILED"
		case kerr.TopicAuthorizationFailed, kerr.GroupAuthorizationFailed, kerr.ClusterAuthorizationFailed, kerr.TransactionalIDAuthorizationFailed:
			return "AUTHORIZATION_FAILED"
		case kerr.UnknownTopicOrPartition, kerr.UnknownTopicID:
			return "TOPIC_NOT_FOUND"
		case kerr.TopicAlreadyExists:
			return "TOPIC_EXISTS"
		case kerr.GroupIDNotFound:
			return "GROUP_NOT_FOUND"
		case kerr.NonEmptyGroup, kerr.UnknownMemberID:
			return "GROUP_NOT_EMPTY"
		case kerr.InvalidConfig, kerr.InvalidPartitions, kerr.InvalidReplicationFactor, kerr.PolicyViolation,
			kerr.InvalidTopicException, kerr.InvalidGroupID, kerr.InvalidRequest:
			return "INVALID_CONFIGURATION"
		case kerr.MessageTooLarge, kerr.RecordListTooLarge:
			return "RECORD_TOO_LARGE"
		case kerr.OffsetOutOfRange:
			return "OFFSET_OUT_OF_RANGE"
		case kerr.BrokerNotAvailable, kerr.LeaderNotAvailable, kerr.NotLeaderForPartition,
			kerr.CoordinatorNotAvailable, kerr.NotEnoughReplicas:
			return "BROKER_UNAVAILABLE"
		case kerr.NotEnoughReplicasAfterAppend, kerr.RequestTimedOut:
			if writing {
				return "WRITE_OUTCOME_UNKNOWN"
			}
			return "TIMEOUT"
		}
	}

	var netErr net.Error
	if errors.As(err, &netErr) {
		if netErr.Timeout() {
			if writing {
				return "WRITE_OUTCOME_UNKNOWN"
			}
			return "TIMEOUT"
		}
	}

	lower := strings.ToLower(err.Error())
	switch {
	case strings.Contains(lower, "x509:") || strings.Contains(lower, "tls:") || strings.Contains(lower, "certificate"):
		return "TLS_FAILED"
	case strings.Contains(lower, "socks5:"):
		return "BROKER_UNAVAILABLE"
	case strings.Contains(lower, "sasl") || strings.Contains(lower, "auth"):
		return "AUTHENTICATION_FAILED"
	case strings.Contains(lower, "connection refused") || strings.Contains(lower, "no such host") || strings.Contains(lower, "unable to dial") || strings.Contains(lower, "unreachable"):
		return "BROKER_UNAVAILABLE"
	case strings.Contains(lower, "timeout") || strings.Contains(lower, "deadline"):
		if writing {
			return "WRITE_OUTCOME_UNKNOWN"
		}
		return "TIMEOUT"
	}
	if writing {
		return "WRITE_OUTCOME_UNKNOWN"
	}
	return "KAFKA_ERROR"
}
