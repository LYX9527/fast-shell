package kafkaplugin

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/twmb/franz-go/pkg/kerr"
)

const (
	MiB           = 1024 * 1024
	MaxInput      = 3 * MiB
	MaxOutput     = 8 * MiB
	MaxRows       = 10_000
	MaxBytes      = MiB
	MaxPartitions = 1_000
	MaxFetch      = 500
	MaxHeaders    = 2_048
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
	fields := strings.SplitN(raw, "\t", 16)
	if len(fields) == 0 {
		return nil, Fail("INVALID_REQUEST")
	}
	op := fields[0]
	var expectedArgs int
	switch op {
	case "health", "topics", "groups":
		expectedArgs = 0
	case "topic", "configs", "group", "deleteTopic", "deleteGroup", "schema":
		expectedArgs = 1
	case "createTopic":
		expectedArgs = 3
	case "fetch":
		expectedArgs = 5
	case "produce", "receive":
		expectedArgs = 6
	default:
		return nil, Fail("INVALID_REQUEST")
	}
	if len(fields) != 9+expectedArgs {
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
	if name == "" || name == "." || name == ".." || !topicNamePattern.MatchString(name) {
		return "", Fail("INVALID_REQUEST")
	}
	return name, nil
}

func ValidateGroupName(name string) (string, error) {
	if strings.TrimSpace(name) == "" || HasControls(name) {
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
		case kerr.NonEmptyGroup:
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
	case strings.Contains(lower, "sasl") || strings.Contains(lower, "auth"):
		return "AUTHENTICATION_FAILED"
	case strings.Contains(lower, "connection refused") || strings.Contains(lower, "no such host") || strings.Contains(lower, "unable to dial"):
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
