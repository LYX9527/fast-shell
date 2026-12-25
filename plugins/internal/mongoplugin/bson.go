package mongoplugin

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

const (
	bsonTypeDouble     byte = 0x01
	bsonTypeString     byte = 0x02
	bsonTypeDoc        byte = 0x03
	bsonTypeArray      byte = 0x04
	bsonTypeBinary     byte = 0x05
	bsonTypeUndefined  byte = 0x06
	bsonTypeObjectID   byte = 0x07
	bsonTypeBoolean    byte = 0x08
	bsonTypeDateTime   byte = 0x09
	bsonTypeNull       byte = 0x0A
	bsonTypeRegex      byte = 0x0B
	bsonTypeJavaScript byte = 0x0D
	bsonTypeSymbol     byte = 0x0E
	bsonTypeInt32      byte = 0x10
	bsonTypeTimestamp  byte = 0x11
	bsonTypeInt64      byte = 0x12
	bsonTypeDecimal128 byte = 0x13
	bsonTypeMinKey     byte = 0xFF
	bsonTypeMaxKey     byte = 0x7F

	maxBSONDepth = 100
	maxBSONSize  = 64 * 1024 * 1024
)

// BSONElem represents a single ordered key-value element in a BSON document.
// Preserving exact key order is mandatory for MongoDB wire commands (where element #0 is the command name),
// compound sort specs, compound index definitions, and deterministic round-trip document edits.
type BSONElem struct {
	Key   string
	Value any
}

// BSONDoc is an ordered slice of BSON elements.
type BSONDoc []BSONElem

// BSONArray is a slice of BSON values.
type BSONArray []any

// BSONObjectID is a 12-byte MongoDB ObjectId (0x07).
type BSONObjectID [12]byte

func (id BSONObjectID) Hex() string {
	return hex.EncodeToString(id[:])
}

func ParseObjectIDHex(s string) (BSONObjectID, error) {
	var id BSONObjectID
	s = strings.TrimSpace(s)
	if len(s) != 24 {
		return id, fmt.Errorf("bson: invalid ObjectId hex length %d", len(s))
	}
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 12 {
		return id, fmt.Errorf("bson: invalid ObjectId hex %q", s)
	}
	copy(id[:], b)
	return id, nil
}

var (
	oidProcessUnique [5]byte
	oidCounter       atomic.Uint32
)

func init() {
	_, _ = rand.Read(oidProcessUnique[:])
	var seed [4]byte
	_, _ = rand.Read(seed[:])
	oidCounter.Store(binary.BigEndian.Uint32(seed[:]))
}

// NewObjectID generates a standard 12-byte MongoDB ObjectId.
func NewObjectID() BSONObjectID {
	var id BSONObjectID
	binary.BigEndian.PutUint32(id[0:4], uint32(time.Now().Unix()))
	copy(id[4:9], oidProcessUnique[:])
	c := oidCounter.Add(1)
	id[9] = byte(c >> 16)
	id[10] = byte(c >> 8)
	id[11] = byte(c)
	return id
}

// BSONBinary represents BSON Binary data (0x05).
type BSONBinary struct {
	Subtype byte
	Data    []byte
}

// BSONDateTime represents BSON UTC DateTime (0x09) in epoch milliseconds.
type BSONDateTime int64

// BSONNull represents an explicit BSON Null (0x0A). nil Go values also encode as BSON Null.
type BSONNull struct{}

// BSONUndefined represents legacy BSON Undefined (0x06).
type BSONUndefined struct{}

// BSONMinKey represents BSON MinKey (0xFF).
type BSONMinKey struct{}

// BSONMaxKey represents BSON MaxKey (0x7F).
type BSONMaxKey struct{}

// BSONCode represents BSON JavaScript code (0x0D).
type BSONCode string

// BSONRegex represents BSON Regular Expression (0x0B).
type BSONRegex struct {
	Pattern string
	Options string
}

// BSONTimestamp represents BSON Timestamp (0x11): T = seconds, I = ordinal increment.
type BSONTimestamp struct {
	T uint32
	I uint32
}

// BSONDecimal128 represents IEEE 754-2008 128-bit decimal floating-point in BID layout (0x13).
type BSONDecimal128 [16]byte

// Lookup returns the value for key in doc, if present.
func (d BSONDoc) Lookup(key string) (any, bool) {
	for _, e := range d {
		if e.Key == key {
			return e.Value, true
		}
	}
	return nil, false
}

func (d BSONDoc) LookupString(key string) string {
	v, ok := d.Lookup(key)
	if !ok || v == nil {
		return ""
	}
	s, _ := v.(string)
	return s
}

func (d BSONDoc) LookupInt64(key string) int64 {
	v, ok := d.Lookup(key)
	if !ok || v == nil {
		return 0
	}
	switch x := v.(type) {
	case int32:
		return int64(x)
	case int64:
		return x
	case float64:
		return int64(x)
	case int:
		return int64(x)
	default:
		return 0
	}
}

func (d BSONDoc) LookupFloat64(key string) float64 {
	v, ok := d.Lookup(key)
	if !ok || v == nil {
		return 0
	}
	switch x := v.(type) {
	case float64:
		return x
	case int32:
		return float64(x)
	case int64:
		return float64(x)
	case int:
		return float64(x)
	default:
		return 0
	}
}

func (d BSONDoc) LookupBool(key string) bool {
	v, ok := d.Lookup(key)
	if !ok || v == nil {
		return false
	}
	switch x := v.(type) {
	case bool:
		return x
	case int32:
		return x != 0
	case int64:
		return x != 0
	case float64:
		return x != 0
	default:
		return false
	}
}

func (d BSONDoc) LookupDoc(key string) (BSONDoc, bool) {
	v, ok := d.Lookup(key)
	if !ok {
		return nil, false
	}
	sub, ok := v.(BSONDoc)
	return sub, ok
}

func (d BSONDoc) LookupArray(key string) (BSONArray, bool) {
	v, ok := d.Lookup(key)
	if !ok {
		return nil, false
	}
	arr, ok := v.(BSONArray)
	return arr, ok
}

func (d BSONDoc) WithField(key string, val any) BSONDoc {
	out := make(BSONDoc, 0, len(d)+1)
	replaced := false
	for _, e := range d {
		if e.Key == key {
			out = append(out, BSONElem{Key: key, Value: val})
			replaced = true
		} else {
			out = append(out, e)
		}
	}
	if !replaced {
		out = append(out, BSONElem{Key: key, Value: val})
	}
	return out
}

func (d BSONDoc) WithoutField(key string) BSONDoc {
	out := make(BSONDoc, 0, len(d))
	for _, e := range d {
		if e.Key != key {
			out = append(out, e)
		}
	}
	return out
}

// ============================================================================
// 1. Deterministic BSON Binary Encoder & Decoder
// ============================================================================

func EncodeBSONDoc(doc BSONDoc) ([]byte, error) {
	var buf bytes.Buffer
	if err := encodeBSONDocInto(&buf, doc, 0); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func encodeBSONDocInto(buf *bytes.Buffer, doc BSONDoc, depth int) error {
	if depth > maxBSONDepth {
		return errors.New("bson: document nesting exceeds maximum depth")
	}
	startPos := buf.Len()
	// Reserve 4 bytes for int32 document length
	buf.Write([]byte{0, 0, 0, 0})

	for _, elem := range doc {
		if strings.IndexByte(elem.Key, 0) >= 0 {
			return fmt.Errorf("bson: element key %q contains NUL byte", elem.Key)
		}
		if err := encodeBSONElement(buf, elem.Key, elem.Value, depth); err != nil {
			return err
		}
	}

	buf.WriteByte(0x00)
	docLen := buf.Len() - startPos
	if docLen > maxBSONSize {
		return errors.New("bson: encoded document exceeds 64 MiB")
	}
	raw := buf.Bytes()
	binary.LittleEndian.PutUint32(raw[startPos:startPos+4], uint32(docLen))
	return nil
}

func writeCString(buf *bytes.Buffer, s string) error {
	if strings.IndexByte(s, 0) >= 0 {
		return errors.New("bson: cstring contains NUL byte")
	}
	buf.WriteString(s)
	buf.WriteByte(0x00)
	return nil
}

func writeInt32LE(buf *bytes.Buffer, v int32) {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], uint32(v))
	buf.Write(b[:])
}

func writeInt64LE(buf *bytes.Buffer, v int64) {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], uint64(v))
	buf.Write(b[:])
}

func encodeBSONElement(buf *bytes.Buffer, key string, val any, depth int) error {
	switch v := val.(type) {
	case nil, BSONNull:
		buf.WriteByte(bsonTypeNull)
		return writeCString(buf, key)

	case BSONUndefined:
		buf.WriteByte(bsonTypeUndefined)
		return writeCString(buf, key)

	case BSONMinKey:
		buf.WriteByte(bsonTypeMinKey)
		return writeCString(buf, key)

	case BSONMaxKey:
		buf.WriteByte(bsonTypeMaxKey)
		return writeCString(buf, key)

	case float64:
		buf.WriteByte(bsonTypeDouble)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		var b [8]byte
		binary.LittleEndian.PutUint64(b[:], math.Float64bits(v))
		buf.Write(b[:])
		return nil

	case float32:
		buf.WriteByte(bsonTypeDouble)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		var b [8]byte
		binary.LittleEndian.PutUint64(b[:], math.Float64bits(float64(v)))
		buf.Write(b[:])
		return nil

	case string:
		buf.WriteByte(bsonTypeString)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt32LE(buf, int32(len(v)+1))
		buf.WriteString(v)
		buf.WriteByte(0x00)
		return nil

	case BSONCode:
		buf.WriteByte(bsonTypeJavaScript)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt32LE(buf, int32(len(v)+1))
		buf.WriteString(string(v))
		buf.WriteByte(0x00)
		return nil

	case BSONDoc:
		buf.WriteByte(bsonTypeDoc)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		return encodeBSONDocInto(buf, v, depth+1)

	case BSONArray:
		buf.WriteByte(bsonTypeArray)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		arrDoc := make(BSONDoc, len(v))
		for i, item := range v {
			arrDoc[i] = BSONElem{Key: strconv.Itoa(i), Value: item}
		}
		return encodeBSONDocInto(buf, arrDoc, depth+1)

	case []any:
		return encodeBSONElement(buf, key, BSONArray(v), depth)

	case BSONBinary:
		buf.WriteByte(bsonTypeBinary)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt32LE(buf, int32(len(v.Data)))
		buf.WriteByte(v.Subtype)
		buf.Write(v.Data)
		return nil

	case []byte:
		return encodeBSONElement(buf, key, BSONBinary{Subtype: 0x00, Data: v}, depth)

	case BSONObjectID:
		buf.WriteByte(bsonTypeObjectID)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		buf.Write(v[:])
		return nil

	case bool:
		buf.WriteByte(bsonTypeBoolean)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		if v {
			buf.WriteByte(0x01)
		} else {
			buf.WriteByte(0x00)
		}
		return nil

	case BSONDateTime:
		buf.WriteByte(bsonTypeDateTime)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt64LE(buf, int64(v))
		return nil

	case time.Time:
		return encodeBSONElement(buf, key, BSONDateTime(v.UnixMilli()), depth)

	case BSONRegex:
		buf.WriteByte(bsonTypeRegex)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		if err := writeCString(buf, v.Pattern); err != nil {
			return err
		}
		return writeCString(buf, canonicalizeRegexOptions(v.Options))

	case int32:
		buf.WriteByte(bsonTypeInt32)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt32LE(buf, v)
		return nil

	case int:
		if v >= math.MinInt32 && v <= math.MaxInt32 {
			return encodeBSONElement(buf, key, int32(v), depth)
		}
		return encodeBSONElement(buf, key, int64(v), depth)

	case BSONTimestamp:
		buf.WriteByte(bsonTypeTimestamp)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		// BSON spec: first 4 bytes are increment (I), second 4 bytes are timestamp seconds (T).
		writeInt32LE(buf, int32(v.I))
		writeInt32LE(buf, int32(v.T))
		return nil

	case int64:
		buf.WriteByte(bsonTypeInt64)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		writeInt64LE(buf, v)
		return nil

	case BSONDecimal128:
		buf.WriteByte(bsonTypeDecimal128)
		if err := writeCString(buf, key); err != nil {
			return err
		}
		buf.Write(v[:])
		return nil

	default:
		return fmt.Errorf("bson: unsupported Go value type %T for key %q", val, key)
	}
}

func canonicalizeRegexOptions(opts string) string {
	// MongoDB BSON spec requires regex option flags sorted alphabetically without NUL bytes.
	if len(opts) <= 1 {
		return opts
	}
	b := []byte(opts)
	for i := 0; i < len(b); i++ {
		for j := i + 1; j < len(b); j++ {
			if b[j] < b[i] {
				b[i], b[j] = b[j], b[i]
			}
		}
	}
	return string(b)
}

func DecodeBSONDoc(raw []byte) (BSONDoc, error) {
	doc, consumed, err := decodeBSONDocAt(raw, 0)
	if err != nil {
		return nil, err
	}
	if consumed != len(raw) {
		return nil, fmt.Errorf("bson: trailing bytes after document (%d != %d)", consumed, len(raw))
	}
	return doc, nil
}

func decodeBSONDocAt(raw []byte, depth int) (BSONDoc, int, error) {
	if depth > maxBSONDepth {
		return nil, 0, errors.New("bson: document nesting exceeds maximum depth")
	}
	if len(raw) < 5 {
		return nil, 0, errors.New("bson: buffer too short for document header")
	}
	docLen := int(int32(binary.LittleEndian.Uint32(raw[0:4])))
	if docLen < 5 || docLen > len(raw) || docLen > maxBSONSize {
		return nil, 0, fmt.Errorf("bson: invalid document byte length %d (avail %d)", docLen, len(raw))
	}
	if raw[docLen-1] != 0x00 {
		return nil, 0, errors.New("bson: missing terminating 0x00 byte")
	}

	doc := BSONDoc{}
	pos := 4
	end := docLen - 1

	for pos < end {
		elemType := raw[pos]
		pos++
		key, nextPos, err := readCStringAt(raw, pos, end)
		if err != nil {
			return nil, 0, err
		}
		pos = nextPos

		val, nextPos, err := decodeBSONValueAt(elemType, raw, pos, end, depth)
		if err != nil {
			return nil, 0, err
		}
		pos = nextPos
		doc = append(doc, BSONElem{Key: key, Value: val})
	}
	return doc, docLen, nil
}

func readCStringAt(raw []byte, start, limit int) (string, int, error) {
	idx := bytes.IndexByte(raw[start:limit], 0x00)
	if idx < 0 {
		return "", 0, errors.New("bson: unterminated cstring")
	}
	return string(raw[start : start+idx]), start + idx + 1, nil
}

func decodeBSONValueAt(elemType byte, raw []byte, pos, limit, depth int) (any, int, error) {
	switch elemType {
	case bsonTypeDouble:
		if pos+8 > limit {
			return nil, 0, errors.New("bson: truncated double")
		}
		bits := binary.LittleEndian.Uint64(raw[pos : pos+8])
		return math.Float64frombits(bits), pos + 8, nil

	case bsonTypeString, bsonTypeSymbol:
		if pos+4 > limit {
			return nil, 0, errors.New("bson: truncated string length")
		}
		sLen := int(int32(binary.LittleEndian.Uint32(raw[pos : pos+4])))
		pos += 4
		if sLen < 1 || pos+sLen > limit || raw[pos+sLen-1] != 0x00 {
			return nil, 0, errors.New("bson: invalid string length or terminator")
		}
		return string(raw[pos : pos+sLen-1]), pos + sLen, nil

	case bsonTypeJavaScript:
		if pos+4 > limit {
			return nil, 0, errors.New("bson: truncated javascript length")
		}
		sLen := int(int32(binary.LittleEndian.Uint32(raw[pos : pos+4])))
		pos += 4
		if sLen < 1 || pos+sLen > limit || raw[pos+sLen-1] != 0x00 {
			return nil, 0, errors.New("bson: invalid javascript string")
		}
		return BSONCode(raw[pos : pos+sLen-1]), pos + sLen, nil

	case bsonTypeDoc:
		sub, n, err := decodeBSONDocAt(raw[pos:limit], depth+1)
		if err != nil {
			return nil, 0, err
		}
		return sub, pos + n, nil

	case bsonTypeArray:
		sub, n, err := decodeBSONDocAt(raw[pos:limit], depth+1)
		if err != nil {
			return nil, 0, err
		}
		arr := make(BSONArray, len(sub))
		for i, e := range sub {
			arr[i] = e.Value
		}
		return arr, pos + n, nil

	case bsonTypeBinary:
		if pos+5 > limit {
			return nil, 0, errors.New("bson: truncated binary header")
		}
		bLen := int(int32(binary.LittleEndian.Uint32(raw[pos : pos+4])))
		subtype := raw[pos+4]
		pos += 5
		if bLen < 0 || pos+bLen > limit {
			return nil, 0, errors.New("bson: invalid binary length")
		}
		payload := raw[pos : pos+bLen]
		// Legacy subtype 0x02 had an extra 4-byte inner length prefix
		if subtype == 0x02 && len(payload) >= 4 {
			inner := int(int32(binary.LittleEndian.Uint32(payload[0:4])))
			if inner == len(payload)-4 {
				payload = payload[4:]
			}
		}
		cp := make([]byte, len(payload))
		copy(cp, payload)
		return BSONBinary{Subtype: subtype, Data: cp}, pos + bLen, nil

	case bsonTypeUndefined:
		return BSONUndefined{}, pos, nil

	case bsonTypeObjectID:
		if pos+12 > limit {
			return nil, 0, errors.New("bson: truncated ObjectId")
		}
		var oid BSONObjectID
		copy(oid[:], raw[pos:pos+12])
		return oid, pos + 12, nil

	case bsonTypeBoolean:
		if pos+1 > limit {
			return nil, 0, errors.New("bson: truncated boolean")
		}
		b := raw[pos]
		if b > 1 {
			return nil, 0, fmt.Errorf("bson: invalid boolean byte 0x%02x", b)
		}
		return b == 1, pos + 1, nil

	case bsonTypeDateTime:
		if pos+8 > limit {
			return nil, 0, errors.New("bson: truncated datetime")
		}
		ms := int64(binary.LittleEndian.Uint64(raw[pos : pos+8]))
		return BSONDateTime(ms), pos + 8, nil

	case bsonTypeNull:
		return BSONNull{}, pos, nil

	case bsonTypeRegex:
		pattern, nextPos, err := readCStringAt(raw, pos, limit)
		if err != nil {
			return nil, 0, err
		}
		opts, nextPos2, err := readCStringAt(raw, nextPos, limit)
		if err != nil {
			return nil, 0, err
		}
		return BSONRegex{Pattern: pattern, Options: opts}, nextPos2, nil

	case bsonTypeInt32:
		if pos+4 > limit {
			return nil, 0, errors.New("bson: truncated int32")
		}
		v := int32(binary.LittleEndian.Uint32(raw[pos : pos+4]))
		return v, pos + 4, nil

	case bsonTypeTimestamp:
		if pos+8 > limit {
			return nil, 0, errors.New("bson: truncated timestamp")
		}
		inc := binary.LittleEndian.Uint32(raw[pos : pos+4])
		ts := binary.LittleEndian.Uint32(raw[pos+4 : pos+8])
		return BSONTimestamp{T: ts, I: inc}, pos + 8, nil

	case bsonTypeInt64:
		if pos+8 > limit {
			return nil, 0, errors.New("bson: truncated int64")
		}
		v := int64(binary.LittleEndian.Uint64(raw[pos : pos+8]))
		return v, pos + 8, nil

	case bsonTypeDecimal128:
		if pos+16 > limit {
			return nil, 0, errors.New("bson: truncated decimal128")
		}
		var d BSONDecimal128
		copy(d[:], raw[pos:pos+16])
		return d, pos + 16, nil

	case bsonTypeMinKey:
		return BSONMinKey{}, pos, nil

	case bsonTypeMaxKey:
		return BSONMaxKey{}, pos, nil

	default:
		return nil, 0, fmt.Errorf("bson: unsupported element type 0x%02x", elemType)
	}
}
