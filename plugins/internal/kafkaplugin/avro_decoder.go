package kafkaplugin

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"math/big"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/shopspring/decimal"
)

const (
	avroMaxDepth    = 64
	avroMaxElements = 100_000
)

type avroKind uint8

const (
	avroNull avroKind = iota
	avroBoolean
	avroInt
	avroLong
	avroFloat
	avroDouble
	avroBytes
	avroString
	avroRecord
	avroEnum
	avroArray
	avroMap
	avroUnion
	avroFixed
)

type AvroField struct {
	Name string
	Type *AvroType
}

type AvroType struct {
	Kind        avroKind
	FullName    string
	LogicalType string
	Precision   int
	Scale       int
	FixedSize   int
	Symbols     []string
	Fields      []AvroField
	Elem        *AvroType
	Branches    []*AvroType
}

// ParseAvroSchema compiles an Avro JSON schema definition into a reusable schema-driven binary decoder tree.
func ParseAvroSchema(schemaJSON string) (*AvroType, error) {
	var raw any
	dec := json.NewDecoder(strings.NewReader(schemaJSON))
	dec.UseNumber()
	if err := dec.Decode(&raw); err != nil {
		return nil, err
	}
	named := make(map[string]*AvroType)
	return compileAvroNode(raw, "", named, 0)
}

func compileAvroNode(node any, enclosingNS string, named map[string]*AvroType, depth int) (*AvroType, error) {
	if depth > avroMaxDepth {
		return nil, errors.New("avro schema nesting exceeds maximum depth")
	}

	switch v := node.(type) {
	case string:
		if prim, ok := primitiveAvroKind(v); ok {
			return &AvroType{Kind: prim}, nil
		}
		resolvedName := qualifyAvroName(v, enclosingNS)
		if t, ok := named[resolvedName]; ok {
			return t, nil
		}
		if t, ok := named[v]; ok {
			return t, nil
		}
		return nil, fmt.Errorf("unknown avro type %q", v)

	case []any:
		if len(v) == 0 {
			return nil, errors.New("empty avro union")
		}
		branches := make([]*AvroType, len(v))
		for i, item := range v {
			b, err := compileAvroNode(item, enclosingNS, named, depth+1)
			if err != nil {
				return nil, err
			}
			branches[i] = b
		}
		return &AvroType{
			Kind:     avroUnion,
			Branches: branches,
		}, nil

	case map[string]any:
		typeRaw, ok := v["type"]
		if !ok {
			return nil, errors.New("avro schema object missing 'type'")
		}
		logical, _ := v["logicalType"].(string)
		prec := jsonIntField(v, "precision")
		scale := jsonIntField(v, "scale")

		typeName, isStr := typeRaw.(string)
		if !isStr {
			// Nested type expression inside an object wrapper (with optional logicalType)
			inner, err := compileAvroNode(typeRaw, enclosingNS, named, depth+1)
			if err != nil {
				return nil, err
			}
			if logical != "" && inner.LogicalType == "" {
				cp := *inner
				cp.LogicalType = logical
				cp.Precision = prec
				cp.Scale = scale
				return &cp, nil
			}
			return inner, nil
		}

		if prim, ok := primitiveAvroKind(typeName); ok {
			return &AvroType{
				Kind:        prim,
				LogicalType: logical,
				Precision:   prec,
				Scale:       scale,
			}, nil
		}

		ns := enclosingNS
		if rawNS, hasNS := v["namespace"].(string); hasNS {
			ns = strings.TrimSpace(rawNS)
		}
		rawName, _ := v["name"].(string)
		if strings.Contains(rawName, ".") {
			idx := strings.LastIndexByte(rawName, '.')
			ns = rawName[:idx]
		}
		fullName := qualifyAvroName(rawName, ns)

		switch typeName {
		case "record", "error":
			fieldsRaw, ok := v["fields"].([]any)
			if !ok {
				return nil, errors.New("avro record missing fields array")
			}
			rec := &AvroType{
				Kind:        avroRecord,
				FullName:    fullName,
				LogicalType: logical,
			}
			if fullName != "" {
				named[fullName] = rec
				registerAvroAliases(v, ns, rec, named)
			}
			fields := make([]AvroField, 0, len(fieldsRaw))
			for _, fItem := range fieldsRaw {
				fMap, ok := fItem.(map[string]any)
				if !ok {
					return nil, errors.New("invalid avro record field")
				}
				fname, _ := fMap["name"].(string)
				if fname == "" {
					return nil, errors.New("avro record field missing name")
				}
				ft, err := compileAvroNode(fMap["type"], ns, named, depth+1)
				if err != nil {
					return nil, err
				}
				fields = append(fields, AvroField{Name: fname, Type: ft})
			}
			rec.Fields = fields
			return rec, nil

		case "enum":
			symsRaw, ok := v["symbols"].([]any)
			if !ok || len(symsRaw) == 0 {
				return nil, errors.New("avro enum missing symbols")
			}
			syms := make([]string, len(symsRaw))
			for i, s := range symsRaw {
				str, ok := s.(string)
				if !ok {
					return nil, errors.New("avro enum symbol must be string")
				}
				syms[i] = str
			}
			en := &AvroType{
				Kind:        avroEnum,
				FullName:    fullName,
				Symbols:     syms,
				LogicalType: logical,
			}
			if fullName != "" {
				named[fullName] = en
				registerAvroAliases(v, ns, en, named)
			}
			return en, nil

		case "array":
			itemsRaw, ok := v["items"]
			if !ok {
				return nil, errors.New("avro array missing items")
			}
			elem, err := compileAvroNode(itemsRaw, ns, named, depth+1)
			if err != nil {
				return nil, err
			}
			return &AvroType{
				Kind:        avroArray,
				Elem:        elem,
				LogicalType: logical,
			}, nil

		case "map":
			valsRaw, ok := v["values"]
			if !ok {
				return nil, errors.New("avro map missing values")
			}
			elem, err := compileAvroNode(valsRaw, ns, named, depth+1)
			if err != nil {
				return nil, err
			}
			return &AvroType{
				Kind:        avroMap,
				Elem:        elem,
				LogicalType: logical,
			}, nil

		case "fixed":
			sz := jsonIntField(v, "size")
			if sz <= 0 || sz > MaxBytes {
				return nil, errors.New("invalid avro fixed size")
			}
			fx := &AvroType{
				Kind:        avroFixed,
				FullName:    fullName,
				FixedSize:   sz,
				LogicalType: logical,
				Precision:   prec,
				Scale:       scale,
			}
			if fullName != "" {
				named[fullName] = fx
				registerAvroAliases(v, ns, fx, named)
			}
			return fx, nil

		default:
			resolved := qualifyAvroName(typeName, ns)
			if t, ok := named[resolved]; ok {
				return t, nil
			}
			if t, ok := named[typeName]; ok {
				return t, nil
			}
			return nil, fmt.Errorf("unsupported avro type %q", typeName)
		}

	default:
		return nil, errors.New("invalid avro schema JSON value")
	}
}

func registerAvroAliases(obj map[string]any, ns string, target *AvroType, named map[string]*AvroType) {
	aliases, ok := obj["aliases"].([]any)
	if !ok {
		return
	}
	for _, a := range aliases {
		if s, ok := a.(string); ok && s != "" {
			q := qualifyAvroName(s, ns)
			if _, exists := named[q]; !exists {
				named[q] = target
			}
		}
	}
}

func primitiveAvroKind(name string) (avroKind, bool) {
	switch name {
	case "null":
		return avroNull, true
	case "boolean":
		return avroBoolean, true
	case "int":
		return avroInt, true
	case "long":
		return avroLong, true
	case "float":
		return avroFloat, true
	case "double":
		return avroDouble, true
	case "bytes":
		return avroBytes, true
	case "string":
		return avroString, true
	default:
		return 0, false
	}
}

func qualifyAvroName(name, ns string) string {
	name = strings.TrimSpace(name)
	if name == "" || strings.Contains(name, ".") || ns == "" {
		return name
	}
	return ns + "." + name
}

func jsonIntField(m map[string]any, key string) int {
	raw, ok := m[key]
	if !ok {
		return 0
	}
	switch v := raw.(type) {
	case json.Number:
		n, _ := v.Int64()
		return int(n)
	case float64:
		return int(v)
	case int:
		return v
	default:
		return 0
	}
}

// DecodeAvroBinary decodes an Avro binary payload (after stripping any 5-byte Confluent magic+schemaID prefix)
// using the compiled AvroType and returns compact UTF-8 JSON.
func DecodeAvroBinary(schema *AvroType, payload []byte) (string, error) {
	if schema == nil {
		return "", errors.New("nil avro schema")
	}
	r := &avroBinaryReader{buf: payload}
	val, err := r.decodeValue(schema, 0)
	if err != nil {
		return "", err
	}
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(val); err != nil {
		return "", err
	}
	return strings.TrimRight(out.String(), "\n"), nil
}

type avroBinaryReader struct {
	buf      []byte
	pos      int
	elements int
}

func (r *avroBinaryReader) remaining() int {
	return len(r.buf) - r.pos
}

func (r *avroBinaryReader) readByte() (byte, error) {
	if r.pos >= len(r.buf) {
		return 0, errors.New("unexpected EOF in avro payload")
	}
	b := r.buf[r.pos]
	r.pos++
	return b, nil
}

func (r *avroBinaryReader) readN(n int) ([]byte, error) {
	if n < 0 || n > r.remaining() {
		return nil, errors.New("avro byte slice exceeds payload bounds")
	}
	s := r.buf[r.pos : r.pos+n]
	r.pos += n
	return s, nil
}

func (r *avroBinaryReader) readZigZagLong() (int64, error) {
	var u uint64
	var shift uint
	for i := 0; i < 10; i++ {
		b, err := r.readByte()
		if err != nil {
			return 0, err
		}
		if i == 9 && b > 1 {
			return 0, errors.New("avro varint64 overflow")
		}
		u |= uint64(b&0x7f) << shift
		if (b & 0x80) == 0 {
			return int64(u>>1) ^ -int64(u&1), nil
		}
		shift += 7
	}
	return 0, errors.New("avro varint64 too long")
}

func (r *avroBinaryReader) readZigZagInt() (int32, error) {
	v, err := r.readZigZagLong()
	if err != nil {
		return 0, err
	}
	if v < math.MinInt32 || v > math.MaxInt32 {
		return 0, errors.New("avro int32 overflow")
	}
	return int32(v), nil
}

func (r *avroBinaryReader) decodeValue(t *AvroType, depth int) (any, error) {
	if depth > avroMaxDepth {
		return nil, errors.New("avro value nesting exceeds maximum depth")
	}
	r.elements++
	if r.elements > avroMaxElements {
		return nil, errors.New("avro element count exceeds maximum limit")
	}

	switch t.Kind {
	case avroNull:
		return nil, nil

	case avroBoolean:
		b, err := r.readByte()
		if err != nil {
			return nil, err
		}
		if b > 1 {
			return nil, errors.New("invalid avro boolean byte")
		}
		return b == 1, nil

	case avroInt:
		v, err := r.readZigZagInt()
		if err != nil {
			return nil, err
		}
		switch t.LogicalType {
		case "date":
			tm := time.Unix(int64(v)*86400, 0).UTC()
			return tm.Format("2006-01-02"), nil
		case "time-millis":
			return formatMillisOfDay(int64(v)), nil
		default:
			return v, nil
		}

	case avroLong:
		v, err := r.readZigZagLong()
		if err != nil {
			return nil, err
		}
		switch t.LogicalType {
		case "timestamp-millis", "local-timestamp-millis":
			return time.UnixMilli(v).UTC().Format("2006-01-02T15:04:05.000Z"), nil
		case "timestamp-micros", "local-timestamp-micros":
			return time.UnixMicro(v).UTC().Format("2006-01-02T15:04:05.000000Z"), nil
		case "time-micros":
			return formatMicrosOfDay(v), nil
		default:
			return v, nil
		}

	case avroFloat:
		raw, err := r.readN(4)
		if err != nil {
			return nil, err
		}
		f := math.Float32frombits(binary.LittleEndian.Uint32(raw))
		if math.IsNaN(float64(f)) || math.IsInf(float64(f), 0) {
			return fmt.Sprintf("%v", f), nil
		}
		return f, nil

	case avroDouble:
		raw, err := r.readN(8)
		if err != nil {
			return nil, err
		}
		f := math.Float64frombits(binary.LittleEndian.Uint64(raw))
		if math.IsNaN(f) || math.IsInf(f, 0) {
			return fmt.Sprintf("%v", f), nil
		}
		return f, nil

	case avroBytes:
		n, err := r.readZigZagLong()
		if err != nil {
			return nil, err
		}
		if n < 0 || n > int64(r.remaining()) {
			return nil, errors.New("invalid avro bytes length")
		}
		raw, err := r.readN(int(n))
		if err != nil {
			return nil, err
		}
		return formatAvroBinaryLogical(raw, t), nil

	case avroString:
		n, err := r.readZigZagLong()
		if err != nil {
			return nil, err
		}
		if n < 0 || n > int64(r.remaining()) {
			return nil, errors.New("invalid avro string length")
		}
		raw, err := r.readN(int(n))
		if err != nil {
			return nil, err
		}
		return string(raw), nil

	case avroFixed:
		raw, err := r.readN(t.FixedSize)
		if err != nil {
			return nil, err
		}
		return formatAvroBinaryLogical(raw, t), nil

	case avroEnum:
		idx, err := r.readZigZagInt()
		if err != nil {
			return nil, err
		}
		if idx < 0 || int(idx) >= len(t.Symbols) {
			return nil, errors.New("avro enum index out of range")
		}
		return t.Symbols[idx], nil

	case avroArray:
		out := make([]any, 0)
		for {
			cnt, err := r.readZigZagLong()
			if err != nil {
				return nil, err
			}
			if cnt == 0 {
				break
			}
			if cnt < 0 {
				cnt = -cnt
				// Negative block count indicates a following block byte-size varint
				if _, err := r.readZigZagLong(); err != nil {
					return nil, err
				}
			}
			if cnt > avroMaxElements || (t.Elem.Kind != avroNull && cnt > int64(r.remaining())) {
				return nil, errors.New("avro array block count exceeds bounds")
			}
			for i := int64(0); i < cnt; i++ {
				item, err := r.decodeValue(t.Elem, depth+1)
				if err != nil {
					return nil, err
				}
				out = append(out, item)
			}
		}
		return out, nil

	case avroMap:
		out := make(map[string]any)
		for {
			cnt, err := r.readZigZagLong()
			if err != nil {
				return nil, err
			}
			if cnt == 0 {
				break
			}
			if cnt < 0 {
				cnt = -cnt
				if _, err := r.readZigZagLong(); err != nil {
					return nil, err
				}
			}
			if cnt > avroMaxElements || cnt > int64(r.remaining()) {
				return nil, errors.New("avro map block count exceeds bounds")
			}
			for i := int64(0); i < cnt; i++ {
				kLen, err := r.readZigZagLong()
				if err != nil {
					return nil, err
				}
				if kLen < 0 || kLen > int64(r.remaining()) {
					return nil, errors.New("invalid avro map key length")
				}
				kBytes, err := r.readN(int(kLen))
				if err != nil {
					return nil, err
				}
				val, err := r.decodeValue(t.Elem, depth+1)
				if err != nil {
					return nil, err
				}
				out[string(kBytes)] = val
			}
		}
		return out, nil

	case avroUnion:
		branchIdx, err := r.readZigZagLong()
		if err != nil {
			return nil, err
		}
		if branchIdx < 0 || branchIdx >= int64(len(t.Branches)) {
			return nil, errors.New("avro union branch index out of range")
		}
		return r.decodeValue(t.Branches[branchIdx], depth+1)

	case avroRecord:
		out := make(map[string]any, len(t.Fields))
		for _, f := range t.Fields {
			val, err := r.decodeValue(f.Type, depth+1)
			if err != nil {
				return nil, err
			}
			out[f.Name] = val
		}
		return out, nil

	default:
		return nil, errors.New("unsupported avro runtime kind")
	}
}

func formatAvroBinaryLogical(raw []byte, t *AvroType) any {
	switch t.LogicalType {
	case "decimal":
		bi := decodeTwosComplementBigInt(raw)
		d := decimal.NewFromBigInt(bi, -int32(t.Scale))
		return json.Number(d.String())
	case "uuid":
		if len(raw) == 16 {
			if u, err := uuid.FromBytes(raw); err == nil {
				return u.String()
			}
		}
	}
	return base64.StdEncoding.EncodeToString(raw)
}

func decodeTwosComplementBigInt(b []byte) *big.Int {
	if len(b) == 0 {
		return big.NewInt(0)
	}
	v := new(big.Int).SetBytes(b)
	if (b[0] & 0x80) != 0 {
		twoPow := new(big.Int).Lsh(big.NewInt(1), uint(len(b)*8))
		v.Sub(v, twoPow)
	}
	return v
}

func formatMillisOfDay(ms int64) string {
	if ms < 0 {
		ms = 0
	}
	sec := ms / 1000
	remMs := ms % 1000
	h := (sec / 3600) % 24
	m := (sec % 3600) / 60
	s := sec % 60
	return fmt.Sprintf("%02d:%02d:%02d.%03d", h, m, s, remMs)
}

func formatMicrosOfDay(us int64) string {
	if us < 0 {
		us = 0
	}
	sec := us / 1_000_000
	remUs := us % 1_000_000
	h := (sec / 3600) % 24
	m := (sec % 3600) / 60
	s := sec % 60
	return fmt.Sprintf("%02d:%02d:%02d.%06d", h, m, s, remUs)
}
