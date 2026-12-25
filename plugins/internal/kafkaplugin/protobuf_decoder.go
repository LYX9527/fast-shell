package kafkaplugin

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	protoMaxDepth  = 28
	protoMaxFields = 65_536
)

type ProtoFieldDesc struct {
	Number   uint64
	Name     string
	TypeName string
	Repeated bool
	Nested   *ProtoMessageDesc
}

type ProtoMessageDesc struct {
	Name     string
	Fields   map[uint64]*ProtoFieldDesc
	Children []*ProtoMessageDesc
	ByName   map[string]*ProtoMessageDesc
}

type ProtoSchema struct {
	Package  string
	Messages []*ProtoMessageDesc
	ByName   map[string]*ProtoMessageDesc
}

// ResolveByName resolves a message name (e.g. "Order", "pkg.Order", or "Outer.Inner") to a ProtoMessageDesc.
// If name is empty, the first top-level message in the .proto file is returned.
func (s *ProtoSchema) ResolveByName(name string) *ProtoMessageDesc {
	if s == nil || len(s.Messages) == 0 {
		return nil
	}
	clean := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(name), "."))
	if clean == "" {
		return s.Messages[0]
	}
	if m, ok := s.ByName[clean]; ok {
		return m
	}
	if s.Package != "" && strings.HasPrefix(clean, s.Package+".") {
		stripped := strings.TrimPrefix(clean, s.Package+".")
		if m, ok := s.ByName[stripped]; ok {
			return m
		}
		clean = stripped
	}
	parts := strings.Split(clean, ".")
	if len(parts) > 1 {
		// Try nested message traversal Outer.Inner...
		for start := 0; start < len(parts); start++ {
			cur, ok := s.ByName[parts[start]]
			if !ok {
				continue
			}
			valid := true
			for _, sub := range parts[start+1:] {
				next, exists := cur.ByName[sub]
				if !exists {
					valid = false
					break
				}
				cur = next
			}
			if valid && cur != nil {
				return cur
			}
		}
		// Try final segment match in case caller prefixed an arbitrary package name
		last := parts[len(parts)-1]
		if m, ok := s.ByName[last]; ok {
			return m
		}
	}
	for k, m := range s.ByName {
		if strings.EqualFold(k, clean) {
			return m
		}
	}
	return nil
}

// ResolveByIndex resolves Confluent Schema Registry's message-index path (e.g. [0] or [0, 1]) to a ProtoMessageDesc.
func (s *ProtoSchema) ResolveByIndex(indexPath []int) *ProtoMessageDesc {
	if s == nil || len(s.Messages) == 0 {
		return nil
	}
	if len(indexPath) == 0 {
		return s.Messages[0]
	}
	first := indexPath[0]
	if first < 0 || first >= len(s.Messages) {
		return nil
	}
	cur := s.Messages[first]
	for _, sub := range indexPath[1:] {
		if cur == nil || sub < 0 || sub >= len(cur.Children) {
			return nil
		}
		cur = cur.Children[sub]
	}
	return cur
}

var protoFieldLineRegex = regexp.MustCompile(`^(?:(repeated|optional|required)\s+)?([A-Za-z0-9_.<>,\s]+?)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([0-9]+)`)

// ParseProtoSchema extracts message and field descriptors from a .proto source string returned by Schema Registry.
func ParseProtoSchema(src string) *ProtoSchema {
	cleaned := stripProtoComments(src)
	tokens := tokenizeProto(cleaned)
	pos := 0
	schema := &ProtoSchema{
		ByName: make(map[string]*ProtoMessageDesc),
	}
	for pos < len(tokens) {
		if tokens[pos] == "package" && pos+2 < len(tokens) && tokens[pos+2] == ";" {
			schema.Package = strings.TrimSpace(tokens[pos+1])
			pos += 3
			continue
		}
		if tokens[pos] == "message" && pos+2 < len(tokens) && tokens[pos+2] == "{" {
			msgName := tokens[pos+1]
			pos += 3
			msg := parseProtoMessageBlock(msgName, tokens, &pos)
			schema.Messages = append(schema.Messages, msg)
			schema.ByName[msgName] = msg
			continue
		}
		pos++
	}
	// Resolve nested message type references
	for _, m := range schema.Messages {
		linkProtoFieldTypes(m, schema.ByName)
	}
	return schema
}

func parseProtoMessageBlock(name string, tokens []string, pos *int) *ProtoMessageDesc {
	msg := &ProtoMessageDesc{
		Name:   name,
		Fields: make(map[uint64]*ProtoFieldDesc),
		ByName: make(map[string]*ProtoMessageDesc),
	}
	var stmt []string
	braceDepth := 0
	for *pos < len(tokens) {
		tok := tokens[*pos]
		*pos++
		if braceDepth == 0 && tok == "}" {
			break
		}
		if braceDepth == 0 && tok == "message" && *pos+1 < len(tokens) && tokens[*pos+1] == "{" {
			subName := tokens[*pos]
			*pos += 2
			child := parseProtoMessageBlock(subName, tokens, pos)
			msg.Children = append(msg.Children, child)
			msg.ByName[subName] = child
			stmt = stmt[:0]
			continue
		}
		if braceDepth == 0 && tok == "enum" && *pos+1 < len(tokens) && tokens[*pos+1] == "{" {
			// Skip enum block
			*pos += 2
			ed := 1
			for *pos < len(tokens) && ed > 0 {
				if tokens[*pos] == "{" {
					ed++
				} else if tokens[*pos] == "}" {
					ed--
				}
				*pos++
			}
			stmt = stmt[:0]
			continue
		}
		if braceDepth == 0 && tok == "oneof" && *pos+1 < len(tokens) && tokens[*pos+1] == "{" {
			// Flatten oneof fields directly into parent message
			*pos += 2
			continue
		}
		if tok == "{" {
			braceDepth++
			continue
		}
		if tok == "}" {
			if braceDepth > 0 {
				braceDepth--
			}
			stmt = stmt[:0]
			continue
		}
		if braceDepth > 0 {
			continue
		}
		if tok == ";" {
			parseProtoFieldStatement(msg, strings.Join(stmt, " "))
			stmt = stmt[:0]
			continue
		}
		stmt = append(stmt, tok)
	}
	return msg
}

func parseProtoFieldStatement(msg *ProtoMessageDesc, line string) {
	line = strings.TrimSpace(line)
	if line == "" || strings.HasPrefix(line, "reserved") || strings.HasPrefix(line, "option") || strings.HasPrefix(line, "extensions") {
		return
	}
	m := protoFieldLineRegex.FindStringSubmatch(line)
	if len(m) != 5 {
		return
	}
	num, err := strconv.ParseUint(m[4], 10, 64)
	if err != nil || num == 0 {
		return
	}
	label := strings.TrimSpace(m[1])
	typeName := strings.TrimSpace(m[2])
	fieldName := strings.TrimSpace(m[3])

	repeated := label == "repeated"
	if strings.HasPrefix(typeName, "map<") || strings.HasPrefix(typeName, "map <") {
		repeated = true
	}
	msg.Fields[num] = &ProtoFieldDesc{
		Number:   num,
		Name:     fieldName,
		TypeName: typeName,
		Repeated: repeated,
	}
}

func linkProtoFieldTypes(msg *ProtoMessageDesc, global map[string]*ProtoMessageDesc) {
	for _, child := range msg.Children {
		linkProtoFieldTypes(child, global)
	}
	for _, f := range msg.Fields {
		tName := strings.TrimPrefix(f.TypeName, ".")
		if sub, ok := msg.ByName[tName]; ok {
			f.Nested = sub
		} else if sub, ok := global[tName]; ok {
			f.Nested = sub
		}
	}
}

func stripProtoComments(src string) string {
	var out strings.Builder
	out.Grow(len(src))
	inStr := false
	for i := 0; i < len(src); i++ {
		ch := src[i]
		if inStr {
			out.WriteByte(ch)
			if ch == '\\' && i+1 < len(src) {
				i++
				out.WriteByte(src[i])
			} else if ch == '"' {
				inStr = false
			}
			continue
		}
		if ch == '"' {
			inStr = true
			out.WriteByte(ch)
			continue
		}
		if ch == '/' && i+1 < len(src) && src[i+1] == '/' {
			for i < len(src) && src[i] != '\n' {
				i++
			}
			out.WriteByte('\n')
			continue
		}
		if ch == '/' && i+1 < len(src) && src[i+1] == '*' {
			i += 2
			for i+1 < len(src) && !(src[i] == '*' && src[i+1] == '/') {
				i++
			}
			i++
			out.WriteByte(' ')
			continue
		}
		out.WriteByte(ch)
	}
	return out.String()
}

func tokenizeProto(s string) []string {
	var tokens []string
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, cur.String())
			cur.Reset()
		}
	}
	inBracket := 0
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if ch == '[' {
			flush()
			inBracket++
			continue
		}
		if ch == ']' && inBracket > 0 {
			inBracket--
			continue
		}
		if inBracket > 0 {
			continue
		}
		switch ch {
		case ' ', '\t', '\r', '\n':
			flush()
		case '{', '}', ';', '=':
			flush()
			tokens = append(tokens, string(ch))
		default:
			cur.WriteByte(ch)
		}
	}
	flush()
	return tokens
}

// StripConfluentProtobufIndex strips Confluent Schema Registry's ZigZag varint message-index array
// that immediately follows the 5-byte (0x00 + 4-byte schemaID) Confluent header for PROTOBUF records.
func StripConfluentProtobufIndex(payload []byte) (indexPath []int, wireBody []byte, err error) {
	pos := 0
	count, n, err := readZigZagVarintAt(payload, pos)
	if err != nil {
		return nil, nil, err
	}
	pos += n
	if count == 0 {
		return []int{0}, payload[pos:], nil
	}
	if count < 0 || count > 32 {
		return nil, nil, errors.New("invalid confluent protobuf message index count")
	}
	path := make([]int, int(count))
	for i := 0; i < int(count); i++ {
		idx, m, err := readZigZagVarintAt(payload, pos)
		if err != nil || idx < 0 || idx > 10_000 {
			return nil, nil, errors.New("invalid confluent protobuf message index entry")
		}
		pos += m
		path[i] = int(idx)
	}
	return path, payload[pos:], nil
}

func readZigZagVarintAt(buf []byte, start int) (int64, int, error) {
	u, n, err := readUVarintAt(buf, start)
	if err != nil {
		return 0, 0, err
	}
	return int64(u>>1) ^ -int64(u&1), n, nil
}

func readUVarintAt(buf []byte, start int) (uint64, int, error) {
	var u uint64
	var shift uint
	for i := 0; i < 10; i++ {
		if start+i >= len(buf) {
			return 0, 0, errors.New("unexpected EOF in varint")
		}
		b := buf[start+i]
		if i == 9 && b > 1 {
			return 0, 0, errors.New("varint64 overflow")
		}
		u |= uint64(b&0x7f) << shift
		if (b & 0x80) == 0 {
			return u, i + 1, nil
		}
		shift += 7
	}
	return 0, 0, errors.New("varint64 too long")
}

// DecodeProtobufWireToJSON decodes a Protobuf Wire Format byte slice (with optional ProtoMessageDesc)
// into a readable JSON string {"1": ..., "2": ...} (or {"fieldName": ...} when msgDesc is provided).
func DecodeProtobufWireToJSON(data []byte, msgDesc *ProtoMessageDesc) (string, error) {
	obj, err := decodeProtobufWireObject(data, msgDesc, 0)
	if err != nil {
		return "", err
	}
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(obj); err != nil {
		return "", err
	}
	return strings.TrimRight(out.String(), "\n"), nil
}

func decodeProtobufWireObject(data []byte, msgDesc *ProtoMessageDesc, depth int) (map[string]any, error) {
	if depth > protoMaxDepth {
		return nil, errors.New("protobuf nesting exceeds maximum depth")
	}
	out := make(map[string]any)
	repeatedSet := make(map[string]bool)
	if msgDesc != nil {
		for _, f := range msgDesc.Fields {
			if f.Repeated {
				repeatedSet[f.Name] = true
			}
		}
	}

	pos := 0
	fieldCount := 0
	for pos < len(data) {
		fieldCount++
		if fieldCount > protoMaxFields {
			return nil, errors.New("protobuf field count exceeds limit")
		}
		tag, n, err := readUVarintAt(data, pos)
		if err != nil {
			return nil, err
		}
		pos += n
		fieldNum := tag >> 3
		wireType := tag & 0x07
		if fieldNum == 0 || fieldNum > (1<<29-1) {
			return nil, errors.New("invalid protobuf field number")
		}

		var fDesc *ProtoFieldDesc
		key := strconv.FormatUint(fieldNum, 10)
		if msgDesc != nil {
			if fd, ok := msgDesc.Fields[fieldNum]; ok && fd.Name != "" {
				fDesc = fd
				key = fd.Name
			}
		}

		var val any
		isPackedSlice := false

		switch wireType {
		case 0: // Varint
			u, m, err := readUVarintAt(data, pos)
			if err != nil {
				return nil, err
			}
			pos += m
			val = convertProtoVarint(u, fDesc)

		case 1: // 64-bit
			if pos+8 > len(data) {
				return nil, errors.New("unexpected EOF in protobuf 64-bit field")
			}
			bits := binary.LittleEndian.Uint64(data[pos : pos+8])
			pos += 8
			val = convertProtoFixed64(bits, fDesc)

		case 5: // 32-bit
			if pos+4 > len(data) {
				return nil, errors.New("unexpected EOF in protobuf 32-bit field")
			}
			bits := binary.LittleEndian.Uint32(data[pos : pos+4])
			pos += 4
			val = convertProtoFixed32(bits, fDesc)

		case 2: // Length-delimited
			l, m, err := readUVarintAt(data, pos)
			if err != nil {
				return nil, err
			}
			pos += m
			if l > uint64(len(data)-pos) {
				return nil, errors.New("protobuf length-delimited field exceeds buffer")
			}
			sub := data[pos : pos+int(l)]
			pos += int(l)
			val, isPackedSlice, err = decodeProtoLengthDelimited(sub, fDesc, depth)
			if err != nil {
				return nil, err
			}

		case 3: // Start group (deprecated)
			groupBytes, nextPos, err := extractProtoGroup(data, pos, fieldNum)
			if err != nil {
				return nil, err
			}
			pos = nextPos
			var nestedDesc *ProtoMessageDesc
			if fDesc != nil {
				nestedDesc = fDesc.Nested
			}
			nestedObj, err := decodeProtobufWireObject(groupBytes, nestedDesc, depth+1)
			if err != nil {
				return nil, err
			}
			val = nestedObj

		default:
			return nil, fmt.Errorf("invalid protobuf wire type %d", wireType)
		}

		appendProtoFieldValue(out, key, val, repeatedSet[key], isPackedSlice)
	}
	return out, nil
}

func appendProtoFieldValue(out map[string]any, key string, val any, forceSlice bool, valIsPackedSlice bool) {
	existing, exists := out[key]
	if valIsPackedSlice {
		packed, _ := val.([]any)
		if !exists {
			out[key] = packed
			return
		}
		if curSlice, ok := existing.([]any); ok {
			out[key] = append(curSlice, packed...)
		} else {
			combined := make([]any, 0, 1+len(packed))
			combined = append(combined, existing)
			combined = append(combined, packed...)
			out[key] = combined
		}
		return
	}
	if !exists {
		if forceSlice {
			out[key] = []any{val}
		} else {
			out[key] = val
		}
		return
	}
	if curSlice, ok := existing.([]any); ok {
		out[key] = append(curSlice, val)
	} else {
		out[key] = []any{existing, val}
	}
}

func convertProtoVarint(u uint64, fDesc *ProtoFieldDesc) any {
	if fDesc != nil {
		switch fDesc.TypeName {
		case "bool":
			return u != 0
		case "sint32":
			v := int32(uint32(u)>>1) ^ -int32(uint32(u)&1)
			return v
		case "sint64":
			v := int64(u>>1) ^ -int64(u&1)
			return v
		case "int32":
			return int32(u)
		case "int64":
			return int64(u)
		case "uint32":
			return uint32(u)
		case "uint64":
			return u
		}
	}
	if u <= math.MaxInt64 {
		return int64(u)
	}
	return u
}

func convertProtoFixed64(bits uint64, fDesc *ProtoFieldDesc) any {
	if fDesc != nil {
		switch fDesc.TypeName {
		case "double":
			f := math.Float64frombits(bits)
			if math.IsNaN(f) || math.IsInf(f, 0) {
				return fmt.Sprintf("%v", f)
			}
			return f
		case "sfixed64":
			return int64(bits)
		}
	}
	return bits
}

func convertProtoFixed32(bits uint32, fDesc *ProtoFieldDesc) any {
	if fDesc != nil {
		switch fDesc.TypeName {
		case "float":
			f := math.Float32frombits(bits)
			if math.IsNaN(float64(f)) || math.IsInf(float64(f), 0) {
				return fmt.Sprintf("%v", f)
			}
			return f
		case "sfixed32":
			return int32(bits)
		}
	}
	return bits
}

func decodeProtoLengthDelimited(sub []byte, fDesc *ProtoFieldDesc, depth int) (any, bool, error) {
	if fDesc != nil {
		switch fDesc.TypeName {
		case "string":
			return string(sub), false, nil
		case "bytes":
			return "b64:" + base64.StdEncoding.EncodeToString(sub), false, nil
		}
		if fDesc.Nested != nil {
			nested, err := decodeProtobufWireObject(sub, fDesc.Nested, depth+1)
			if err == nil {
				return nested, false, nil
			}
		}
		if fDesc.Repeated {
			if packed, ok := tryUnpackProtoRepeatedScalar(sub, fDesc); ok {
				return packed, true, nil
			}
		}
	}

	// Schema-less raw Wire Format heuristic (matching protoc --decode_raw):
	if len(sub) == 0 {
		return "", false, nil
	}
	// 1. If pure printable UTF-8 text (no binary control characters), emit string directly
	//    so short ASCII strings whose bytes happen to look like varints aren't misread as submessages.
	if isPrintableUTF8(sub) {
		return string(sub), false, nil
	}
	// 2. Try decoding as an embedded Protobuf message if 100% of bytes form valid non-empty wire fields.
	if depth < protoMaxDepth {
		if nested, err := decodeProtobufWireObject(sub, nil, depth+1); err == nil && len(nested) > 0 {
			return nested, false, nil
		}
	}
	// 3. Fallback to valid UTF-8 or Base64 bytes.
	if utf8.Valid(sub) {
		return string(sub), false, nil
	}
	return "b64:" + base64.StdEncoding.EncodeToString(sub), false, nil
}

func tryUnpackProtoRepeatedScalar(sub []byte, fDesc *ProtoFieldDesc) ([]any, bool) {
	switch fDesc.TypeName {
	case "int32", "int64", "uint32", "uint64", "sint32", "sint64", "bool":
		var items []any
		pos := 0
		for pos < len(sub) {
			u, n, err := readUVarintAt(sub, pos)
			if err != nil {
				return nil, false
			}
			pos += n
			items = append(items, convertProtoVarint(u, fDesc))
		}
		return items, true
	case "fixed32", "sfixed32", "float":
		if len(sub)%4 != 0 {
			return nil, false
		}
		items := make([]any, 0, len(sub)/4)
		for pos := 0; pos < len(sub); pos += 4 {
			bits := binary.LittleEndian.Uint32(sub[pos : pos+4])
			items = append(items, convertProtoFixed32(bits, fDesc))
		}
		return items, true
	case "fixed64", "sfixed64", "double":
		if len(sub)%8 != 0 {
			return nil, false
		}
		items := make([]any, 0, len(sub)/8)
		for pos := 0; pos < len(sub); pos += 8 {
			bits := binary.LittleEndian.Uint64(sub[pos : pos+8])
			items = append(items, convertProtoFixed64(bits, fDesc))
		}
		return items, true
	default:
		return nil, false
	}
}

func isPrintableUTF8(b []byte) bool {
	if !utf8.Valid(b) {
		return false
	}
	for i := 0; i < len(b); {
		r, width := utf8.DecodeRune(b[i:])
		if r == utf8.RuneError && width == 1 {
			return false
		}
		if r != '\n' && r != '\r' && r != '\t' && (unicode.IsControl(r) || !unicode.IsPrint(r)) {
			return false
		}
		i += width
	}
	return true
}

func extractProtoGroup(data []byte, start int, expectedField uint64) ([]byte, int, error) {
	pos := start
	for pos < len(data) {
		tagStart := pos
		tag, n, err := readUVarintAt(data, pos)
		if err != nil {
			return nil, 0, err
		}
		pos += n
		fn := tag >> 3
		wt := tag & 0x07
		if wt == 4 {
			if fn != expectedField {
				return nil, 0, errors.New("mismatched protobuf end-group field number")
			}
			return data[start:tagStart], pos, nil
		}
		switch wt {
		case 0:
			_, m, err := readUVarintAt(data, pos)
			if err != nil {
				return nil, 0, err
			}
			pos += m
		case 1:
			if pos+8 > len(data) {
				return nil, 0, errors.New("EOF in group fixed64")
			}
			pos += 8
		case 5:
			if pos+4 > len(data) {
				return nil, 0, errors.New("EOF in group fixed32")
			}
			pos += 4
		case 2:
			l, m, err := readUVarintAt(data, pos)
			if err != nil || l > uint64(len(data)-(pos+m)) {
				return nil, 0, errors.New("EOF in group bytes")
			}
			pos += m + int(l)
		case 3:
			_, next, err := extractProtoGroup(data, pos, fn)
			if err != nil {
				return nil, 0, err
			}
			pos = next
		default:
			return nil, 0, errors.New("invalid wire type in group")
		}
	}
	return nil, 0, errors.New("unclosed protobuf group")
}
