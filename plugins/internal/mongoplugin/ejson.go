package mongoplugin

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// ============================================================================
// 2. IEEE 754-2008 Decimal128 (Binary Integer Decimal / BID) Codec
// ============================================================================

const (
	dec128ExponentBias = 6176
	dec128MaxExp       = 6111
	dec128MinExp       = -6176
	dec128MaxDigits    = 34
)

var maxDec128Coeff, _ = new(big.Int).SetString("9999999999999999999999999999999999", 10)
var tenBig = big.NewInt(10)

func FormatDecimal128(d BSONDecimal128) string {
	low := binary.LittleEndian.Uint64(d[0:8])
	high := binary.LittleEndian.Uint64(d[8:16])

	neg := (high >> 63) != 0
	signPrefix := ""
	if neg {
		signPrefix = "-"
	}

	// Check special values: bits 126..122 (high bits 62..58)
	top5 := (high >> 58) & 0x1F
	if top5 == 0x1F {
		return "NaN"
	}
	if top5 == 0x1E {
		return signPrefix + "Infinity"
	}

	var biasedExp int
	coeff := new(big.Int)

	if ((high >> 61) & 0x3) == 0x3 {
		// Implicit "100" prefix on 114-bit significand: bits 124..111 (high bits 60..47) = 14-bit exponent
		biasedExp = int((high >> 47) & 0x3FFF)
		highSig := (uint64(1) << 49) | (high & ((uint64(1) << 47) - 1))
		var b [16]byte
		binary.BigEndian.PutUint64(b[0:8], highSig)
		binary.BigEndian.PutUint64(b[8:16], low)
		coeff.SetBytes(b[:])
	} else {
		// Standard form: bits 126..113 (high bits 62..49) = 14-bit exponent, lower 113 bits = significand
		biasedExp = int((high >> 49) & 0x3FFF)
		highSig := high & ((uint64(1) << 49) - 1)
		var b [16]byte
		binary.BigEndian.PutUint64(b[0:8], highSig)
		binary.BigEndian.PutUint64(b[8:16], low)
		coeff.SetBytes(b[:])
	}

	// Per IEEE 754-2008 BID, significands > 10^34 - 1 evaluate to 0.
	if coeff.Cmp(maxDec128Coeff) > 0 {
		coeff.SetInt64(0)
	}

	exp := biasedExp - dec128ExponentBias
	digits := coeff.String()

	if coeff.Sign() == 0 && exp == 0 {
		return signPrefix + "0"
	}

	adjExp := exp + len(digits) - 1
	// MongoDB BSON Decimal128 string formatting: use non-exponential notation when exp <= 0 and adjExp >= -6
	if exp <= 0 && adjExp >= -6 {
		if exp == 0 {
			return signPrefix + digits
		}
		fracDigits := -exp
		if fracDigits < len(digits) {
			split := len(digits) - fracDigits
			return signPrefix + digits[:split] + "." + digits[split:]
		}
		return signPrefix + "0." + strings.Repeat("0", fracDigits-len(digits)) + digits
	}

	var sb strings.Builder
	sb.WriteString(signPrefix)
	sb.WriteByte(digits[0])
	if len(digits) > 1 {
		sb.WriteByte('.')
		sb.WriteString(digits[1:])
	}
	if adjExp >= 0 {
		sb.WriteString("E+")
		sb.WriteString(strconv.Itoa(adjExp))
	} else {
		sb.WriteByte('E')
		sb.WriteString(strconv.Itoa(adjExp))
	}
	return sb.String()
}

func ParseDecimal128(s string) (BSONDecimal128, error) {
	var out BSONDecimal128
	s = strings.TrimSpace(s)
	if s == "" {
		return out, errors.New("decimal128: empty string")
	}

	neg := false
	if s[0] == '+' || s[0] == '-' {
		neg = s[0] == '-'
		s = s[1:]
		if s == "" {
			return out, errors.New("decimal128: missing digits after sign")
		}
	}

	lower := strings.ToLower(s)
	switch lower {
	case "nan", "snan":
		high := uint64(0x7C00000000000000)
		if neg {
			high |= uint64(1) << 63
		}
		binary.LittleEndian.PutUint64(out[8:16], high)
		return out, nil
	case "inf", "infinity":
		high := uint64(0x7800000000000000)
		if neg {
			high |= uint64(1) << 63
		}
		binary.LittleEndian.PutUint64(out[8:16], high)
		return out, nil
	}

	exp := 0
	if eIdx := strings.IndexAny(s, "eE"); eIdx >= 0 {
		parsedExp, err := strconv.Atoi(s[eIdx+1:])
		if err != nil {
			return out, fmt.Errorf("decimal128: invalid exponent in %q", s)
		}
		exp = parsedExp
		s = s[:eIdx]
	}

	var sigDigits strings.Builder
	seenDot := false
	hasAnyDigit := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '.' {
			if seenDot {
				return out, errors.New("decimal128: multiple decimal points")
			}
			seenDot = true
			continue
		}
		if c < '0' || c > '9' {
			return out, fmt.Errorf("decimal128: unexpected character %q", c)
		}
		hasAnyDigit = true
		if seenDot {
			exp--
		}
		sigDigits.WriteByte(c)
	}
	if !hasAnyDigit {
		return out, errors.New("decimal128: no digits")
	}

	dStr := strings.TrimLeft(sigDigits.String(), "0")
	if dStr == "" {
		dStr = "0"
	}

	// Trim trailing zeros if over 34 digits or exponent below min
	for len(dStr) > dec128MaxDigits && dStr[len(dStr)-1] == '0' {
		dStr = dStr[:len(dStr)-1]
		exp++
	}
	for exp < dec128MinExp && len(dStr) > 1 && dStr[len(dStr)-1] == '0' {
		dStr = dStr[:len(dStr)-1]
		exp++
	}
	// Shift left with zeros if exponent exceeds max and digits < 34
	for exp > dec128MaxExp && len(dStr) < dec128MaxDigits {
		dStr += "0"
		exp--
	}

	if len(dStr) > dec128MaxDigits || exp < dec128MinExp || exp > dec128MaxExp {
		return out, fmt.Errorf("decimal128: value out of exact Decimal128 range (digits=%d, exp=%d)", len(dStr), exp)
	}

	coeff, ok := new(big.Int).SetString(dStr, 10)
	if !ok {
		return out, errors.New("decimal128: failed to parse significand")
	}

	var b [16]byte
	rawBytes := coeff.Bytes()
	if len(rawBytes) > 16 {
		return out, errors.New("decimal128: significand overflow")
	}
	copy(b[16-len(rawBytes):], rawBytes)
	highSig := binary.BigEndian.Uint64(b[0:8])
	lowSig := binary.BigEndian.Uint64(b[8:16])

	biased := uint64(exp + dec128ExponentBias)
	var highWord uint64
	if (highSig & (uint64(1) << 49)) != 0 {
		// 114-bit significand form: prefix 0b11, 14-bit biased exponent at bits 60..47, lower 47 bits of highSig
		highWord = (uint64(0x3) << 61) | ((biased & 0x3FFF) << 47) | (highSig & ((uint64(1) << 47) - 1))
	} else {
		highWord = ((biased & 0x3FFF) << 49) | (highSig & ((uint64(1) << 49) - 1))
	}
	if neg {
		highWord |= uint64(1) << 63
	}

	binary.LittleEndian.PutUint64(out[0:8], lowSig)
	binary.LittleEndian.PutUint64(out[8:16], highWord)
	return out, nil
}

// ============================================================================
// 3. Relaxed Extended JSON (EJSON) Ordered Parser & Serializer
// ============================================================================

// ParseFlexibleEJSONDoc accepts either a JSON object `{"a": 1}`, a JSON-encoded string `"{\"a\": 1}"`,
// or empty/null (returning an empty BSONDoc{}).
func ParseFlexibleEJSONDoc(raw json.RawMessage) (BSONDoc, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return BSONDoc{}, nil
	}
	if trimmed[0] == '"' {
		var inner string
		if err := json.Unmarshal(trimmed, &inner); err != nil {
			return nil, err
		}
		trimmed = bytes.TrimSpace([]byte(inner))
		if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
			return BSONDoc{}, nil
		}
	}
	return ParseEJSONDoc(trimmed)
}

// ParseFlexibleEJSONArray accepts either a JSON array `[...]` or a JSON-encoded string `"[...]"`.
func ParseFlexibleEJSONArray(raw json.RawMessage) ([]BSONDoc, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return []BSONDoc{}, nil
	}
	if trimmed[0] == '"' {
		var inner string
		if err := json.Unmarshal(trimmed, &inner); err != nil {
			return nil, err
		}
		trimmed = bytes.TrimSpace([]byte(inner))
	}
	val, err := ParseEJSONValue(trimmed)
	if err != nil {
		return nil, err
	}
	arr, ok := val.(BSONArray)
	if !ok {
		return nil, errors.New("ejson: expected JSON array")
	}
	docs := make([]BSONDoc, len(arr))
	for i, item := range arr {
		d, ok := item.(BSONDoc)
		if !ok {
			return nil, fmt.Errorf("ejson: array element %d is not a document", i)
		}
		docs[i] = d
	}
	return docs, nil
}

func ParseEJSONDoc(raw []byte) (BSONDoc, error) {
	val, err := ParseEJSONValue(raw)
	if err != nil {
		return nil, err
	}
	doc, ok := val.(BSONDoc)
	if !ok {
		return nil, errors.New("ejson: top-level value must be a JSON object")
	}
	return doc, nil
}

func ParseEJSONValue(raw []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	val, err := readNextEJSONTokenValue(dec, 0)
	if err != nil {
		return nil, err
	}
	if _, extraErr := dec.Token(); extraErr != io.EOF {
		return nil, errors.New("ejson: unexpected trailing JSON tokens")
	}
	return val, nil
}

func readNextEJSONTokenValue(dec *json.Decoder, depth int) (any, error) {
	if depth > maxBSONDepth {
		return nil, errors.New("ejson: nesting exceeds maximum depth")
	}
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	return decodeEJSONFromFirstToken(dec, tok, depth)
}

func decodeEJSONFromFirstToken(dec *json.Decoder, tok json.Token, depth int) (any, error) {
	switch t := tok.(type) {
	case nil:
		return BSONNull{}, nil
	case bool:
		return t, nil
	case string:
		return t, nil
	case json.Number:
		s := t.String()
		if !strings.ContainsAny(s, ".eE") {
			if i64, err := strconv.ParseInt(s, 10, 64); err == nil {
				if i64 >= math.MinInt32 && i64 <= math.MaxInt32 {
					return int32(i64), nil
				}
				return i64, nil
			}
		}
		f64, err := strconv.ParseFloat(s, 64)
		if err != nil {
			return nil, fmt.Errorf("ejson: invalid number %q: %w", s, err)
		}
		return f64, nil

	case json.Delim:
		switch t {
		case '[':
			arr := BSONArray{}
			for dec.More() {
				elem, err := readNextEJSONTokenValue(dec, depth+1)
				if err != nil {
					return nil, err
				}
				arr = append(arr, elem)
			}
			endTok, err := dec.Token()
			if err != nil || endTok != json.Delim(']') {
				return nil, errors.New("ejson: expected closing ']'")
			}
			return arr, nil

		case '{':
			doc := BSONDoc{}
			for dec.More() {
				kTok, err := dec.Token()
				if err != nil {
					return nil, err
				}
				key, ok := kTok.(string)
				if !ok {
					return nil, errors.New("ejson: expected string object key")
				}
				val, err := readNextEJSONTokenValue(dec, depth+1)
				if err != nil {
					return nil, err
				}
				doc = append(doc, BSONElem{Key: key, Value: val})
			}
			endTok, err := dec.Token()
			if err != nil || endTok != json.Delim('}') {
				return nil, errors.New("ejson: expected closing '}'")
			}
			if converted, ok, err := tryConvertEJSONWrapper(doc); err != nil {
				return nil, err
			} else if ok {
				return converted, nil
			}
			return doc, nil
		}
	}
	return nil, fmt.Errorf("ejson: unexpected token %v", tok)
}

func tryConvertEJSONWrapper(doc BSONDoc) (any, bool, error) {
	if len(doc) == 0 {
		return nil, false, nil
	}

	if len(doc) == 1 {
		key := doc[0].Key
		val := doc[0].Value
		switch key {
		case "$oid":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $oid must be a 24-char hex string")
			}
			oid, err := ParseObjectIDHex(s)
			if err != nil {
				return nil, false, err
			}
			return oid, true, nil

		case "$numberInt":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $numberInt must be a string")
			}
			n, err := strconv.ParseInt(strings.TrimSpace(s), 10, 32)
			if err != nil {
				return nil, false, err
			}
			return int32(n), true, nil

		case "$numberLong":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $numberLong must be a string")
			}
			n, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
			if err != nil {
				return nil, false, err
			}
			return n, true, nil

		case "$numberDouble":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $numberDouble must be a string")
			}
			switch strings.TrimSpace(s) {
			case "Infinity", "+Infinity":
				return math.Inf(1), true, nil
			case "-Infinity":
				return math.Inf(-1), true, nil
			case "NaN", "-NaN":
				return math.NaN(), true, nil
			default:
				f, err := strconv.ParseFloat(strings.TrimSpace(s), 64)
				if err != nil {
					return nil, false, err
				}
				return f, true, nil
			}

		case "$numberDecimal":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $numberDecimal must be a string")
			}
			d128, err := ParseDecimal128(s)
			if err != nil {
				return nil, false, err
			}
			return d128, true, nil

		case "$date":
			switch dv := val.(type) {
			case string:
				tm, err := parseEJSONDateString(dv)
				if err != nil {
					return nil, false, err
				}
				return BSONDateTime(tm.UnixMilli()), true, nil
			case int64:
				return BSONDateTime(dv), true, nil
			case int32:
				return BSONDateTime(int64(dv)), true, nil
			case float64:
				return BSONDateTime(int64(dv)), true, nil
			case BSONDoc:
				if nl, ok := dv.Lookup("$numberLong"); ok {
					if s, ok := nl.(string); ok {
						ms, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
						if err != nil {
							return nil, false, err
						}
						return BSONDateTime(ms), true, nil
					}
				}
				return nil, false, errors.New("ejson: invalid $date object")
			default:
				return nil, false, errors.New("ejson: invalid $date value")
			}

		case "$binary":
			sub, ok := val.(BSONDoc)
			if !ok {
				return nil, false, errors.New("ejson: $binary must be an object")
			}
			b64, _ := sub.Lookup("base64")
			st, _ := sub.Lookup("subType")
			b64Str, ok1 := b64.(string)
			stStr, ok2 := st.(string)
			if !ok1 || !ok2 {
				return nil, false, errors.New("ejson: $binary requires base64 and subType strings")
			}
			data, err := base64.StdEncoding.DecodeString(b64Str)
			if err != nil {
				return nil, false, err
			}
			stBytes, err := hex.DecodeString(strings.TrimPrefix(stStr, "0x"))
			if err != nil || len(stBytes) == 0 {
				stUint, pErr := strconv.ParseUint(stStr, 16, 8)
				if pErr != nil {
					return nil, false, errors.New("ejson: invalid $binary subType")
				}
				return BSONBinary{Subtype: byte(stUint), Data: data}, true, nil
			}
			return BSONBinary{Subtype: stBytes[len(stBytes)-1], Data: data}, true, nil

		case "$uuid":
			s, ok := val.(string)
			if !ok {
				return nil, false, errors.New("ejson: $uuid must be a string")
			}
			cleanHex := strings.ReplaceAll(strings.TrimSpace(s), "-", "")
			if len(cleanHex) != 32 {
				return nil, false, errors.New("ejson: invalid $uuid string")
			}
			rawUUID, err := hex.DecodeString(cleanHex)
			if err != nil {
				return nil, false, err
			}
			return BSONBinary{Subtype: 0x04, Data: rawUUID}, true, nil

		case "$regularExpression":
			sub, ok := val.(BSONDoc)
			if !ok {
				return nil, false, errors.New("ejson: $regularExpression must be an object")
			}
			pat := sub.LookupString("pattern")
			opts := sub.LookupString("options")
			return BSONRegex{Pattern: pat, Options: opts}, true, nil

		case "$timestamp":
			sub, ok := val.(BSONDoc)
			if !ok {
				return nil, false, errors.New("ejson: $timestamp must be an object")
			}
			tVal := uint32(sub.LookupInt64("t"))
			iVal := uint32(sub.LookupInt64("i"))
			return BSONTimestamp{T: tVal, I: iVal}, true, nil

		case "$minKey":
			return BSONMinKey{}, true, nil

		case "$maxKey":
			return BSONMaxKey{}, true, nil

		case "$undefined":
			return BSONUndefined{}, true, nil

		case "$code":
			if s, ok := val.(string); ok {
				return BSONCode(s), true, nil
			}
		}
	}

	// Legacy 2-key regex syntax {"$regex": "pattern", "$options": "i"}
	if len(doc) == 2 {
		vReg, hasReg := doc.Lookup("$regex")
		vOpt, hasOpt := doc.Lookup("$options")
		if hasReg && hasOpt {
			if pat, ok1 := vReg.(string); ok1 {
				if opts, ok2 := vOpt.(string); ok2 {
					return BSONRegex{Pattern: pat, Options: opts}, true, nil
				}
			}
		}
	}

	return nil, false, nil
}

func parseEJSONDateString(s string) (time.Time, error) {
	s = strings.TrimSpace(s)
	for _, layout := range []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02T15:04:05.000-0700",
		"2006-01-02T15:04:05-0700",
		"2006-01-02",
	} {
		if tm, err := time.Parse(layout, s); err == nil {
			return tm.UTC(), nil
		}
	}
	return time.Time{}, fmt.Errorf("ejson: invalid $date ISO-8601 string %q", s)
}

// MarshalRelaxedEJSONDoc serializes an ordered BSONDoc into Relaxed Extended JSON preserving field order.
func MarshalRelaxedEJSONDoc(doc BSONDoc) (json.RawMessage, error) {
	b, err := MarshalRelaxedEJSON(doc)
	if err != nil {
		return nil, err
	}
	return json.RawMessage(b), nil
}

func MarshalRelaxedEJSON(val any) ([]byte, error) {
	var buf bytes.Buffer
	if err := writeRelaxedEJSON(&buf, val); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func writeJSONQuoted(buf *bytes.Buffer, s string) {
	if !utf8.ValidString(s) {
		s = strings.ToValidUTF8(s, "\uFFFD")
	}
	var tmp bytes.Buffer
	enc := json.NewEncoder(&tmp)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(s)
	b := tmp.Bytes()
	if len(b) > 0 && b[len(b)-1] == '\n' {
		b = b[:len(b)-1]
	}
	buf.Write(b)
}

func writeRelaxedEJSON(buf *bytes.Buffer, val any) error {
	switch v := val.(type) {
	case nil, BSONNull:
		buf.WriteString("null")
		return nil

	case BSONUndefined:
		buf.WriteString(`{"$undefined":true}`)
		return nil

	case BSONMinKey:
		buf.WriteString(`{"$minKey":1}`)
		return nil

	case BSONMaxKey:
		buf.WriteString(`{"$maxKey":1}`)
		return nil

	case bool:
		if v {
			buf.WriteString("true")
		} else {
			buf.WriteString("false")
		}
		return nil

	case int32:
		buf.WriteString(strconv.FormatInt(int64(v), 10))
		return nil

	case int:
		buf.WriteString(strconv.Itoa(v))
		return nil

	case int64:
		buf.WriteString(strconv.FormatInt(v, 10))
		return nil

	case float64:
		switch {
		case math.IsNaN(v):
			buf.WriteString(`{"$numberDouble":"NaN"}`)
		case math.IsInf(v, 1):
			buf.WriteString(`{"$numberDouble":"Infinity"}`)
		case math.IsInf(v, -1):
			buf.WriteString(`{"$numberDouble":"-Infinity"}`)
		default:
			s := strconv.FormatFloat(v, 'g', -1, 64)
			if !strings.ContainsAny(s, ".eE") {
				s += ".0"
			}
			buf.WriteString(s)
		}
		return nil

	case string:
		writeJSONQuoted(buf, v)
		return nil

	case BSONCode:
		buf.WriteString(`{"$code":`)
		writeJSONQuoted(buf, string(v))
		buf.WriteByte('}')
		return nil

	case BSONObjectID:
		buf.WriteString(`{"$oid":"`)
		buf.WriteString(v.Hex())
		buf.WriteString(`"}`)
		return nil

	case BSONDateTime:
		ms := int64(v)
		tm := time.UnixMilli(ms).UTC()
		yr := tm.Year()
		if yr >= 1970 && yr <= 9999 {
			buf.WriteString(`{"$date":"`)
			buf.WriteString(tm.Format("2006-01-02T15:04:05.000Z"))
			buf.WriteString(`"}`)
		} else {
			buf.WriteString(`{"$date":{"$numberLong":"`)
			buf.WriteString(strconv.FormatInt(ms, 10))
			buf.WriteString(`"}}`)
		}
		return nil

	case BSONBinary:
		buf.WriteString(`{"$binary":{"base64":"`)
		buf.WriteString(base64.StdEncoding.EncodeToString(v.Data))
		buf.WriteString(`","subType":"`)
		buf.WriteString(fmt.Sprintf("%02x", v.Subtype))
		buf.WriteString(`"}}`)
		return nil

	case BSONRegex:
		buf.WriteString(`{"$regularExpression":{"pattern":`)
		writeJSONQuoted(buf, v.Pattern)
		buf.WriteString(`,"options":`)
		writeJSONQuoted(buf, v.Options)
		buf.WriteString(`}}`)
		return nil

	case BSONTimestamp:
		buf.WriteString(`{"$timestamp":{"t":`)
		buf.WriteString(strconv.FormatUint(uint64(v.T), 10))
		buf.WriteString(`,"i":`)
		buf.WriteString(strconv.FormatUint(uint64(v.I), 10))
		buf.WriteString(`}}`)
		return nil

	case BSONDecimal128:
		buf.WriteString(`{"$numberDecimal":"`)
		buf.WriteString(FormatDecimal128(v))
		buf.WriteString(`"}`)
		return nil

	case BSONArray:
		buf.WriteByte('[')
		for i, item := range v {
			if i > 0 {
				buf.WriteByte(',')
			}
			if err := writeRelaxedEJSON(buf, item); err != nil {
				return err
			}
		}
		buf.WriteByte(']')
		return nil

	case []any:
		return writeRelaxedEJSON(buf, BSONArray(v))

	case BSONDoc:
		buf.WriteByte('{')
		for i, elem := range v {
			if i > 0 {
				buf.WriteByte(',')
			}
			writeJSONQuoted(buf, elem.Key)
			buf.WriteByte(':')
			if err := writeRelaxedEJSON(buf, elem.Value); err != nil {
				return err
			}
		}
		buf.WriteByte('}')
		return nil

	default:
		return fmt.Errorf("ejson: unsupported value type %T", val)
	}
}

// ExtractFlattenedColumns computes deterministic table/grid column headers across a batch of BSONDocs,
// keeping "_id" first and dot-flattening embedded BSONDocs up to depth 2 while never splitting
// primitive BSON types ($oid, $date, $numberDecimal, $binary, $timestamp, $regularExpression).
func ExtractFlattenedColumns(docs []BSONDoc) []string {
	seen := make(map[string]bool)
	var cols []string
	hasID := false
	for _, d := range docs {
		if _, ok := d.Lookup("_id"); ok {
			hasID = true
			break
		}
	}
	if hasID {
		seen["_id"] = true
		cols = append(cols, "_id")
	}

	var collect func(prefix string, doc BSONDoc, depth int)
	collect = func(prefix string, doc BSONDoc, depth int) {
		for _, e := range doc {
			full := e.Key
			if prefix != "" {
				full = prefix + "." + e.Key
			}
			if sub, isSub := e.Value.(BSONDoc); isSub && len(sub) > 0 && depth < 1 {
				collect(full, sub, depth+1)
				continue
			}
			if !seen[full] {
				seen[full] = true
				cols = append(cols, full)
			}
		}
	}

	for _, d := range docs {
		collect("", d, 0)
	}
	if cols == nil {
		cols = []string{}
	}
	return cols
}
