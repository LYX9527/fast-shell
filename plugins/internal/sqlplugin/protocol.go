package sqlplugin

import (
	"bytes"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	Version            = 3
	HeaderSize         = 10
	RequestMax         = 512 * 1024
	ReplyMax           = 1024 * 1024
	CellMax            = 32 * 1024 * 1024
	BrowseCellMax      = 1024 * 1024
	BrowsePreviewChars = 16 * 1024
	GridReplyMax       = 48 * 1024 * 1024
	EditRequestMax     = CellMax + HeaderSize + 64
	RowMax             = 500
	ObjectMax          = 1000
	ColMax             = 2048
	TextMax            = 512
	DDLMax             = 64 * 1024
	ValueMax           = 4096
	CommentMax         = 512
	ListMax            = 16_000
	ListBytesMax       = 8 * 1024 * 1024
	SnapshotTTL        = 10 * time.Minute
)

const (
	OpConnect             = 1
	OpObjects             = 2
	OpColumns             = 3
	OpPreview             = 4
	OpExecute             = 5
	OpClose               = 6
	OpDatabases           = 7
	OpDDL                 = 8
	OpTableData           = 9
	OpPlanEdit            = 10
	OpApplyEdit           = 11
	OpPlanInsert          = 12
	OpApplyInsert         = 13
	OpPlanDelete          = 14
	OpApplyDelete         = 15
	OpObjectPage          = 16
	OpDatabasePage        = 17
	OpMySQLAISchema       = 18
	OpMySQLAIDiscover     = 19
	OpMySQLAISample       = 21
	OpCancelRequest       = 22
	OpPlanBatchEdit       = 23
	OpApplyBatchEdit      = 24
	OpPlanBatchInsert     = 25
	OpApplyBatchInsert    = 26
	OpQueryEx             = 27
	OpTxControl           = 28
	OpExportData          = 29
	OpRunSQLFile          = 30
	OpImportData          = 31
	OpTableStructure      = 32
	OpProcessList         = 33
	OpKillProcess         = 34
	OpAISchemaUniversal   = 35
	OpAISampleUniversal   = 36
	OpManageIndexOrFK     = 37
	OpFetchFullLob        = 38
	OpListExtendedObjects = 39
	OpExplainQuery        = 40
	OpDumpDatabase        = 41
	OpDiffSchemas         = 42
)

const (
	ErrInvalid             = 1
	ErrDriver              = 2
	ErrConnect             = 3
	ErrQuery               = 4
	ErrRange               = 5
	ErrTimeout             = 6
	ErrReadOnly            = 7
	ErrDDLUnsupported      = 8
	ErrCustomCA            = 9
	ErrCertificate         = 10
	ErrTLS                 = 11
	ErrAuthPublicKey       = 12
	ErrEditUnavailable     = 13
	ErrEditConflict        = 14
	ErrFilterValue         = 15
	ErrEditSnapshot        = 16
	ErrMutationUnavailable = 17
	ErrInsertRequired      = 18
	ErrGridRowSize         = 19
	ErrEditAmbiguous       = 20
	ErrEditDuplicate       = 21
	ErrBusy                = 22
	ErrLaneClosed          = 23
)

const (
	TLSVerify           = 1
	TLSLoopbackPlain    = 2
	TLSMySQLEncryptOnly = 3
	TLSAutomatic        = 4
	CAMaxBytes          = 256 * 1024
)

type RejectedError struct {
	Code       uint8
	SQLState   string
	VendorCode int32
	Detail     string
}

func (e *RejectedError) Error() string {
	if e.Detail != "" {
		return e.Detail
	}
	return "rejected"
}

func Reject(code uint8) error {
	return &RejectedError{Code: code}
}

func RejectSQL(code uint8, state string, vendor int32, detail string) error {
	return &RejectedError{Code: code, SQLState: state, VendorCode: vendor, Detail: detail}
}

func IsGridReply(op uint8) bool {
	switch op {
	case OpTableData, OpExecute, OpPreview, OpQueryEx, OpTableStructure, OpProcessList, OpAISchemaUniversal, OpAISampleUniversal, OpRunSQLFile,
		OpFetchFullLob, OpListExtendedObjects, OpExplainQuery, OpDumpDatabase, OpDiffSchemas:
		return true
	default:
		return false
	}
}

func IsLargeMutationRequest(op uint8) bool {
	switch op {
	case OpPlanEdit, OpApplyEdit, OpPlanInsert, OpApplyInsert, OpPlanBatchEdit, OpApplyBatchEdit, OpPlanBatchInsert, OpApplyBatchInsert,
		OpQueryEx, OpExportData, OpRunSQLFile, OpImportData, OpManageIndexOrFK,
		OpFetchFullLob, OpListExtendedObjects, OpExplainQuery, OpDumpDatabase, OpDiffSchemas:
		return true
	default:
		return false
	}
}

type WireReader struct {
	buf []byte
	pos int
}

func NewWireReader(data []byte) *WireReader {
	return &WireReader{buf: data}
}

func (r *WireReader) Remaining() int {
	return len(r.buf) - r.pos
}

func (r *WireReader) ReadU8() (uint8, error) {
	if r.Remaining() < 1 {
		return 0, Reject(ErrInvalid)
	}
	v := r.buf[r.pos]
	r.pos++
	return v, nil
}

func (r *WireReader) ReadBool() (bool, error) {
	v, err := r.ReadU8()
	if err != nil {
		return false, err
	}
	if v > 1 {
		return false, Reject(ErrInvalid)
	}
	return v == 1, nil
}

func (r *WireReader) ReadU16() (uint16, error) {
	if r.Remaining() < 2 {
		return 0, Reject(ErrInvalid)
	}
	v := binary.BigEndian.Uint16(r.buf[r.pos : r.pos+2])
	r.pos += 2
	return v, nil
}

func (r *WireReader) ReadI32() (int32, error) {
	if r.Remaining() < 4 {
		return 0, Reject(ErrInvalid)
	}
	v := int32(binary.BigEndian.Uint32(r.buf[r.pos : r.pos+4]))
	r.pos += 4
	return v, nil
}

func (r *WireReader) ReadU32() (uint32, error) {
	if r.Remaining() < 4 {
		return 0, Reject(ErrInvalid)
	}
	v := binary.BigEndian.Uint32(r.buf[r.pos : r.pos+4])
	r.pos += 4
	return v, nil
}

func (r *WireReader) ReadI64() (int64, error) {
	if r.Remaining() < 8 {
		return 0, Reject(ErrInvalid)
	}
	v := int64(binary.BigEndian.Uint64(r.buf[r.pos : r.pos+8]))
	r.pos += 8
	return v, nil
}

func (r *WireReader) ReadU64() (uint64, error) {
	if r.Remaining() < 8 {
		return 0, Reject(ErrInvalid)
	}
	v := binary.BigEndian.Uint64(r.buf[r.pos : r.pos+8])
	r.pos += 8
	return v, nil
}

func (r *WireReader) ReadBytes(n int) ([]byte, error) {
	if n < 0 || r.Remaining() < n {
		return nil, Reject(ErrInvalid)
	}
	out := make([]byte, n)
	copy(out, r.buf[r.pos:r.pos+n])
	r.pos += n
	return out, nil
}

func (r *WireReader) ReadAll() []byte {
	out := make([]byte, r.Remaining())
	copy(out, r.buf[r.pos:])
	r.pos = len(r.buf)
	return out
}

func (r *WireReader) ReadText(limit int, allowNUL bool) (string, error) {
	size, err := r.ReadI32()
	if err != nil {
		return "", err
	}
	if size < 0 || int(size) > limit || int(size) > r.Remaining() {
		return "", Reject(ErrInvalid)
	}
	raw := r.buf[r.pos : r.pos+int(size)]
	r.pos += int(size)
	if !utf8.Valid(raw) {
		return "", Reject(ErrInvalid)
	}
	if !allowNUL && bytes.IndexByte(raw, 0) >= 0 {
		return "", Reject(ErrInvalid)
	}
	return string(raw), nil
}

func (r *WireReader) RequireEnd() error {
	if r.Remaining() != 0 {
		return Reject(ErrInvalid)
	}
	return nil
}

func Bounded(v, minV, maxV int) (int, error) {
	if v < minV || v > maxV {
		return 0, Reject(ErrInvalid)
	}
	return v, nil
}

type WireWriter struct {
	buf bytes.Buffer
}

func NewReplyWriter(id, session uint32, status uint8) *WireWriter {
	w := &WireWriter{}
	w.WriteU8(Version)
	w.WriteU32(id)
	w.WriteU32(session)
	w.WriteU8(status)
	return w
}

func (w *WireWriter) Bytes() []byte {
	return w.buf.Bytes()
}

func (w *WireWriter) Len() int {
	return w.buf.Len()
}

func (w *WireWriter) WriteU8(v uint8) {
	w.buf.WriteByte(v)
}

func (w *WireWriter) WriteBool(v bool) {
	if v {
		w.buf.WriteByte(1)
	} else {
		w.buf.WriteByte(0)
	}
}

func (w *WireWriter) WriteI32(v int32) {
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], uint32(v))
	w.buf.Write(b[:])
}

func (w *WireWriter) WriteU32(v uint32) {
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], v)
	w.buf.Write(b[:])
}

func (w *WireWriter) WriteI64(v int64) {
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], uint64(v))
	w.buf.Write(b[:])
}

func (w *WireWriter) WriteU64(v uint64) {
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], v)
	w.buf.Write(b[:])
}

func (w *WireWriter) WriteRaw(b []byte) {
	w.buf.Write(b)
}

func (w *WireWriter) WriteText(s string) {
	w.WriteI32(int32(len(s)))
	w.buf.WriteString(s)
}

func EncodedSize(s string) int {
	return 4 + len(s)
}

// ReadTextOrRawPayload reads either a length-prefixed WireWriter.WriteText string (when the 4-byte
// big-endian length prefix matches the exact remaining payload length) or raw UTF-8 payload bytes.
func ReadTextOrRawPayload(r *WireReader, limit int) (string, error) {
	rem := r.Remaining()
	if rem == 0 {
		return "", nil
	}
	rawAll := r.buf[r.pos:]
	if rem >= 4 {
		prefixLen := int(int32(binary.BigEndian.Uint32(rawAll[:4])))
		if prefixLen >= 0 && 4+prefixLen == rem {
			return r.ReadText(limit, false)
		}
	}
	if rem > limit || !utf8.Valid(rawAll) || bytes.IndexByte(rawAll, 0) >= 0 {
		return "", Reject(ErrInvalid)
	}
	r.pos = len(r.buf)
	return string(rawAll), nil
}

// ReadJSONPayload decodes a JSON request sent either via WireWriter.WriteText(json) or as raw UTF-8 JSON bytes.
func ReadJSONPayload(r *WireReader, limit int, dst any) error {
	text, err := ReadTextOrRawPayload(r, limit)
	if err != nil {
		return err
	}
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return Reject(ErrInvalid)
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		return Reject(ErrInvalid)
	}
	return nil
}

// WriteJSONText serializes val as compact UTF-8 JSON and writes it via WireWriter.WriteText (i32 length + UTF-8 bytes).
func WriteJSONText(w *WireWriter, val any) error {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(val); err != nil {
		return Reject(ErrInvalid)
	}
	out := strings.TrimRight(buf.String(), "\n")
	w.WriteText(out)
	return nil
}

func ReadFrame(r io.Reader, maxPayload int) (reqID uint32, laneID uint32, op uint8, payload []byte, err error) {
	var lenBuf [4]byte
	if _, err = io.ReadFull(r, lenBuf[:]); err != nil {
		return 0, 0, 0, nil, err
	}
	size := int(binary.BigEndian.Uint32(lenBuf[:]))
	if size < HeaderSize || size > maxPayload {
		return 0, 0, 0, nil, errors.New("invalid frame size")
	}
	var hdr [HeaderSize]byte
	if _, err = io.ReadFull(r, hdr[:]); err != nil {
		return 0, 0, 0, nil, err
	}
	if hdr[0] != Version {
		return 0, 0, 0, nil, errors.New("unsupported wire version")
	}
	reqID = binary.BigEndian.Uint32(hdr[1:5])
	laneID = binary.BigEndian.Uint32(hdr[5:9])
	op = hdr[9]
	bodyLen := size - HeaderSize
	payload = make([]byte, bodyLen)
	if bodyLen > 0 {
		if _, err = io.ReadFull(r, payload); err != nil {
			return 0, 0, 0, nil, err
		}
	}
	return reqID, laneID, op, payload, nil
}

// ParseCustomCACerts parses one or more X.509 certificates from either a PEM bundle
// (multi-certificate chain) or single/concatenated DER bytes. Both CA certificates (IsCA=true)
// and pinned/self-signed server leaf certificates (!IsCA) are accepted as long as they are
// structurally valid and currently within their validity period.
func ParseCustomCACerts(raw []byte) ([]*x509.Certificate, error) {
	if len(raw) == 0 || len(raw) > CAMaxBytes {
		return nil, Reject(ErrCustomCA)
	}
	now := time.Now()
	validateCert := func(c *x509.Certificate, der []byte) error {
		if c == nil || !hasDefiniteDERLengths(der) || !bytes.Equal(c.Raw, der) {
			return Reject(ErrCustomCA)
		}
		if now.Before(c.NotBefore) || now.After(c.NotAfter) {
			return Reject(ErrCustomCA)
		}
		// If the certificate explicitly asserts BasicConstraints CA:TRUE with KeyUsage set,
		// it must include KeyUsageCertSign. Leaf certificates (!c.IsCA) are allowed so users
		// can pin self-signed or server leaf certificates directly.
		if c.BasicConstraintsValid && c.IsCA && c.KeyUsage != 0 && (c.KeyUsage&x509.KeyUsageCertSign) == 0 {
			return Reject(ErrCustomCA)
		}
		return nil
	}

	trimmed := bytes.TrimSpace(raw)
	if bytes.Contains(trimmed, []byte("-----BEGIN")) {
		var certs []*x509.Certificate
		rest := trimmed
		for len(rest) > 0 {
			var blk *pem.Block
			blk, rest = pem.Decode(rest)
			if blk == nil {
				if len(bytes.TrimSpace(rest)) > 0 && len(certs) == 0 {
					return nil, Reject(ErrCustomCA)
				}
				break
			}
			if strings.Contains(strings.ToUpper(blk.Type), "PRIVATE KEY") {
				return nil, Reject(ErrCustomCA)
			}
			if blk.Type != "CERTIFICATE" {
				continue
			}
			c, err := x509.ParseCertificate(blk.Bytes)
			if err != nil {
				return nil, Reject(ErrCustomCA)
			}
			if err := validateCert(c, blk.Bytes); err != nil {
				return nil, err
			}
			certs = append(certs, c)
			if len(certs) > 32 {
				return nil, Reject(ErrCustomCA)
			}
		}
		if len(certs) == 0 {
			return nil, Reject(ErrCustomCA)
		}
		return certs, nil
	}

	// Single or concatenated DER certificates
	var certs []*x509.Certificate
	rest := raw
	for len(rest) > 0 {
		elemLen, ok := firstDERElementLength(rest)
		if !ok || elemLen <= 0 || elemLen > len(rest) {
			return nil, Reject(ErrCustomCA)
		}
		oneDER := rest[:elemLen]
		c, err := x509.ParseCertificate(oneDER)
		if err != nil {
			return nil, Reject(ErrCustomCA)
		}
		if err := validateCert(c, oneDER); err != nil {
			return nil, err
		}
		certs = append(certs, c)
		if len(certs) > 32 {
			return nil, Reject(ErrCustomCA)
		}
		rest = rest[elemLen:]
	}
	if len(certs) == 0 {
		return nil, Reject(ErrCustomCA)
	}
	return certs, nil
}

func firstDERElementLength(encoded []byte) (int, bool) {
	if len(encoded) < 2 || encoded[0] != 0x30 {
		return 0, false
	}
	offset := 1
	length := int(encoded[offset])
	offset++
	if length >= 128 {
		count := length & 0x7f
		if count == 0 || count > 3 || count > len(encoded)-offset || encoded[offset] == 0 {
			return 0, false
		}
		length = 0
		for i := 0; i < count; i++ {
			length = (length << 8) | int(encoded[offset])
			offset++
		}
		if length < 128 {
			return 0, false
		}
	}
	total := offset + length
	if total > len(encoded) {
		return 0, false
	}
	return total, true
}

// ParseCustomCAAndSNI parses optional custom CA DER/PEM bytes and optional TLS ServerName override
// (used when connecting through an SSH local port forward bound to 127.0.0.1).
func ParseCustomCAAndSNI(r *WireReader, tlsMode uint8) (*x509.Certificate, string, error) {
	cert, sni, _, err := ParseCustomCAAndOptions(r, tlsMode)
	return cert, sni, err
}

// ParseCustomCAAndOptions parses optional custom CA DER/PEM bytes, optional TLS ServerName override,
// and optional SOCKS5 proxy address (either as a trailing text field or JSON options object).
func ParseCustomCAAndOptions(r *WireReader, tlsMode uint8) (*x509.Certificate, string, string, error) {
	certs, sni, socks5Proxy, _, err := ParseCustomCAChainAndOptions(r, tlsMode)
	if err != nil {
		return nil, "", "", err
	}
	var first *x509.Certificate
	if len(certs) > 0 {
		first = certs[0]
	}
	return first, sni, socks5Proxy, nil
}

// ParseCustomCAChainAndOptions parses optional custom CA DER/PEM certificate chain, optional TLS ServerName override,
// optional SOCKS5 proxy address, and optional readOnly session flag.
func ParseCustomCAChainAndOptions(r *WireReader, tlsMode uint8) ([]*x509.Certificate, string, string, bool, error) {
	if r.Remaining() == 0 {
		return nil, "", "", false, nil
	}
	caLen, err := r.ReadI32()
	if err != nil {
		return nil, "", "", false, Reject(ErrCustomCA)
	}
	var certs []*x509.Certificate
	if caLen > 0 {
		if tlsMode != TLSVerify || caLen > CAMaxBytes || int(caLen) > r.Remaining() {
			return nil, "", "", false, Reject(ErrCustomCA)
		}
		caBytes, err := r.ReadBytes(int(caLen))
		if err != nil {
			return nil, "", "", false, Reject(ErrCustomCA)
		}
		parsedCerts, err := ParseCustomCACerts(caBytes)
		if err != nil {
			return nil, "", "", false, err
		}
		certs = parsedCerts
	} else if caLen < 0 {
		return nil, "", "", false, Reject(ErrCustomCA)
	}
	var sni, socks5Proxy string
	var readOnly bool
	if r.Remaining() > 0 {
		firstOpt, err := r.ReadText(4096, false)
		if err != nil {
			return nil, "", "", false, Reject(ErrInvalid)
		}
		trimmed := strings.TrimSpace(firstOpt)
		if strings.HasPrefix(trimmed, "{") {
			var opts struct {
				TLSServerName string `json:"tlsServerName"`
				SNI           string `json:"sni"`
				Socks5Proxy   string `json:"socks5Proxy"`
				ReadOnly      bool   `json:"readOnly"`
			}
			if err := json.Unmarshal([]byte(trimmed), &opts); err != nil {
				return nil, "", "", false, Reject(ErrInvalid)
			}
			sni = strings.TrimSpace(opts.TLSServerName)
			if sni == "" {
				sni = strings.TrimSpace(opts.SNI)
			}
			socks5Proxy = strings.TrimSpace(opts.Socks5Proxy)
			readOnly = opts.ReadOnly
		} else {
			if len(firstOpt) > 1024 {
				return nil, "", "", false, Reject(ErrInvalid)
			}
			sni = firstOpt
		}
	}
	if r.Remaining() > 0 {
		secondOpt, err := r.ReadText(4096, false)
		if err != nil {
			return nil, "", "", false, Reject(ErrInvalid)
		}
		trimmed := strings.TrimSpace(secondOpt)
		if strings.HasPrefix(trimmed, "{") {
			var opts struct {
				TLSServerName string `json:"tlsServerName"`
				Socks5Proxy   string `json:"socks5Proxy"`
				ReadOnly      bool   `json:"readOnly"`
			}
			if err := json.Unmarshal([]byte(trimmed), &opts); err != nil {
				return nil, "", "", false, Reject(ErrInvalid)
			}
			if opts.TLSServerName != "" && sni == "" {
				sni = strings.TrimSpace(opts.TLSServerName)
			}
			if opts.Socks5Proxy != "" {
				socks5Proxy = strings.TrimSpace(opts.Socks5Proxy)
			}
			if opts.ReadOnly {
				readOnly = true
			}
		} else {
			if len(secondOpt) > 1024 {
				return nil, "", "", false, Reject(ErrInvalid)
			}
			socks5Proxy = strings.TrimSpace(secondOpt)
		}
	}
	if err := r.RequireEnd(); err != nil {
		return nil, "", "", false, Reject(ErrCustomCA)
	}
	return certs, sni, socks5Proxy, readOnly, nil
}

func hasDefiniteDERLengths(encoded []byte) bool {
	if len(encoded) < 2 || encoded[0] != 0x30 {
		return false
	}
	stack := []int{len(encoded)}
	offset := 0
	for len(stack) > 0 {
		end := stack[len(stack)-1]
		if offset == end {
			stack = stack[:len(stack)-1]
			continue
		}
		if offset >= end {
			return false
		}
		tag := int(encoded[offset])
		offset++
		if tag == 0 || offset == end {
			return false
		}
		if (tag & 0x1f) == 0x1f {
			first := int(encoded[offset])
			if first < 31 || first == 0x80 {
				return false
			}
			for offset < end && (encoded[offset]&0x80) != 0 {
				offset++
			}
			offset++
			if offset >= end {
				return false
			}
		}
		length := int(encoded[offset])
		offset++
		if length >= 128 {
			count := length & 0x7f
			if count == 0 || count > 3 || count > end-offset || encoded[offset] == 0 {
				return false
			}
			length = 0
			for i := 0; i < count; i++ {
				length = (length << 8) | int(encoded[offset])
				offset++
			}
			if length < 128 {
				return false
			}
		}
		if length > end-offset {
			return false
		}
		if (tag & 0x20) != 0 {
			stack = append(stack, offset+length)
		} else {
			offset += length
		}
	}
	return true
}
