package sqlplugin

import (
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"math"
	"math/big"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/shopspring/decimal"
)

type ObjectRef struct {
	Catalog string
	Schema  string
	Name    string
	Type    string
}

func IsBaseTable(obj ObjectRef) bool {
	return obj.Type == "TABLE" || obj.Type == "BASE TABLE"
}

type ValueType uint8

const (
	ValUnknown ValueType = iota
	ValText
	ValMySQLJSON
	ValInteger
	ValTinyIntBool
	ValBit
	ValDecimal
	ValReal
	ValDouble
	ValBoolean
	ValDate
	ValTime
	ValDateTime
	ValOffsetTimestamp
	ValUUID
)

type Column struct {
	Name                  string
	Position              int
	Type                  ValueType
	RawType               string
	PGCastType            string
	IntegerBits           int
	Unsigned              bool
	Writable              bool
	Nullable              bool
	Descriptor            string
	DefaultFingerprint    string
	GenerationFingerprint string
	GeneratedKey          bool
	SequenceDefault       bool
}

func (c Column) ValuePlaceholder(engine Engine) string {
	if c.PGCastType != "" && engine.IsPostgresFamily() {
		return "CAST(? AS " + c.PGCastType + ")"
	}
	return "?"
}

func (c Column) Omittable() bool {
	return !c.Writable || c.Nullable || c.DefaultFingerprint != "" || c.SequenceDefault || c.GeneratedKey
}

func (c Column) UsableKey() bool {
	switch c.Type {
	case ValText, ValInteger, ValTinyIntBool, ValBit, ValDecimal, ValBoolean, ValDate, ValUUID:
		return true
	default:
		return false
	}
}

type TableDetails struct {
	Identity      string
	Columns       []Column
	KeyNames      map[int]string // 1-based key sequence -> column name
	EditCapable   bool
	MutationTable bool
}

type TableShape struct {
	Object        ObjectRef
	Qualified     string
	Engine        Engine
	Identity      string
	Columns       []Column
	Key           []int
	EditCapable   bool
	MutationTable bool
	MySQLComplete *bool
}

func (s *TableShape) ColumnIdent(idx int) string {
	return s.Engine.QuoteIdent(s.Columns[idx].Name)
}

func (s *TableShape) Projection(idx int) string {
	col := s.ColumnIdent(idx)
	c := s.Columns[idx]
	if s.Engine.IsMySQLFamily() {
		if c.Type == ValTinyIntBool {
			return "CAST(" + col + " AS SIGNED) AS " + col
		}
		if c.Type == ValBit || strings.EqualFold(c.RawType, "bit") {
			return "CAST(" + col + " AS UNSIGNED) AS " + col
		}
	}
	if s.Engine.IsPostgresFamily() {
		raw := strings.ToLower(c.RawType)
		if raw == "json" || raw == "jsonb" || c.PGCastType != "" {
			return col + "::pg_catalog.text AS " + col
		}
	}
	return col
}

const browseTruncSentinel = "\x1eFS_TRUNC\x1f"

// BrowseProjection returns values <= BrowseCellMax (1 MiB) 100% verbatim during paginated grid browsing,
// and for multi-megabyte LOB / JSON / Spatial cells (> 1 MiB) projects a real UTF-8 text prefix tagged with
// browseTruncSentinel so the grid always displays actual content while marking the cell non-overwritable.
func (s *TableShape) BrowseProjection(idx int) string {
	col := s.ColumnIdent(idx)
	c := s.Columns[idx]
	raw := strings.ToLower(c.RawType)
	switch {
	case s.Engine.IsMySQLFamily():
		if c.Type == ValTinyIntBool {
			return "CAST(" + col + " AS SIGNED) AS " + col
		}
		if c.Type == ValBit || raw == "bit" {
			return "CAST(" + col + " AS UNSIGNED) AS " + col
		}
		switch raw {
		case "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection", "geomcollection":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN OCTET_LENGTH(" + col + ") > 262144 THEN CONCAT(CHAR(30), 'FS_TRUNC', CHAR(31), LEFT(ST_AsText(" + col + "), 16384)) ELSE ST_AsText(" + col + ") END AS " + col
		case "blob", "mediumblob", "longblob":
			return "SUBSTRING(" + col + ", 1, 65537) AS " + col
		case "json":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN OCTET_LENGTH(" + col + ") > 1048576 THEN CONCAT(CHAR(30), 'FS_TRUNC', CHAR(31), LEFT(CAST(" + col + " AS CHAR), 16384)) ELSE CAST(" + col + " AS CHAR) END AS " + col
		case "text", "mediumtext", "longtext":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN OCTET_LENGTH(" + col + ") > 1048576 THEN CONCAT(CHAR(30), 'FS_TRUNC', CHAR(31), LEFT(" + col + ", 16384)) ELSE " + col + " END AS " + col
		}
	case s.Engine.IsPostgresFamily():
		switch raw {
		case "bytea":
			return "pg_catalog.substr(" + col + ", 1, 65537) AS " + col
		case "text", "varchar", "bpchar":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN pg_catalog.octet_length(" + col + ") > 1048576 THEN pg_catalog.chr(30) || 'FS_TRUNC' || pg_catalog.chr(31) || pg_catalog.left(" + col + ", 16384) ELSE " + col + " END AS " + col
		case "json", "jsonb":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN pg_catalog.octet_length(" + col + "::pg_catalog.text) > 1048576 THEN pg_catalog.chr(30) || 'FS_TRUNC' || pg_catalog.chr(31) || pg_catalog.left(" + col + "::pg_catalog.text, 16384) ELSE " + col + "::pg_catalog.text END AS " + col
		case "geometry", "geography", "xml":
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN pg_catalog.pg_column_size(" + col + ") > 1048576 THEN pg_catalog.chr(30) || 'FS_TRUNC' || pg_catalog.chr(31) || pg_catalog.left(" + col + "::pg_catalog.text, 16384) ELSE " + col + "::pg_catalog.text END AS " + col
		}
		if c.PGCastType != "" {
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN pg_catalog.octet_length(" + col + "::pg_catalog.text) > 1048576 THEN pg_catalog.chr(30) || 'FS_TRUNC' || pg_catalog.chr(31) || pg_catalog.left(" + col + "::pg_catalog.text, 16384) ELSE " + col + "::pg_catalog.text END AS " + col
		}
	case s.Engine == EngineSQLServer:
		upperDesc := strings.ToUpper(c.Descriptor)
		switch {
		case raw == "image" || strings.Contains(upperDesc, "VARBINARY(MAX)"):
			return "SUBSTRING(" + col + ", 1, 65537) AS " + col
		case raw == "text" || raw == "ntext" || raw == "xml" || strings.Contains(upperDesc, "VARCHAR(MAX)"):
			return "CASE WHEN " + col + " IS NULL THEN NULL WHEN DATALENGTH(" + col + ") > 1048576 THEN CHAR(30) + 'FS_TRUNC' + CHAR(31) + LEFT(CAST(" + col + " AS NVARCHAR(MAX)), 16384) ELSE " + col + " END AS " + col
		}
	}
	return col
}

func (s *TableShape) Equals(other *TableShape) bool {
	if other == nil || s.Object != other.Object || s.Qualified != other.Qualified ||
		s.Engine != other.Engine || s.Identity != other.Identity ||
		s.EditCapable != other.EditCapable || s.MutationTable != other.MutationTable ||
		len(s.Columns) != len(other.Columns) || len(s.Key) != len(other.Key) {
		return false
	}
	for i := range s.Columns {
		if s.Columns[i] != other.Columns[i] {
			return false
		}
	}
	for i := range s.Key {
		if s.Key[i] != other.Key[i] {
			return false
		}
	}
	return true
}

func IntegerBits(typeName string) int {
	switch strings.ToLower(typeName) {
	case "tinyint":
		return 8
	case "smallint", "int2", "year":
		return 16
	case "mediumint":
		return 24
	case "int", "integer", "int4":
		return 32
	default:
		return 64
	}
}

type Cell struct {
	Kind  uint8 // 0=text, 1=number, 2=null, 3=blob(hex), 4=oversized
	Value string
}

var OversizedCell = Cell{Kind: 4, Value: ""}
var NullCell = Cell{Kind: 2, Value: ""}

type QueryResult struct {
	Columns []string
	Rows    [][]Cell
	More    bool
	Updates int64
}

func WriteResult(w *WireWriter, res QueryResult) {
	w.WriteBool(res.More)
	w.WriteI64(res.Updates)
	w.WriteI32(int32(len(res.Columns)))
	for _, c := range res.Columns {
		w.WriteText(c)
	}
	w.WriteI32(int32(len(res.Rows)))
	for _, row := range res.Rows {
		for _, cell := range row {
			w.WriteU8(cell.Kind)
			w.WriteText(cell.Value)
		}
	}
}

type Snapshot struct {
	Shape        *TableShape
	Rows         [][]Cell
	Eligible     [][]bool
	Deletable    []bool
	DeleteTokens []string
	CreatedAt    time.Time
	Retained     int64
}

type Snapshots struct {
	mu      sync.Mutex
	memory  *RetainedMemory
	nextID  uint32
	entries map[uint32]*Snapshot
}

func NewSnapshots(mem *RetainedMemory) *Snapshots {
	return &Snapshots{
		memory:  mem,
		entries: make(map[uint32]*Snapshot),
	}
}

func (s *Snapshots) Clear() {
	s.mu.Lock()
	defer s.mu.Unlock()
	var total int64
	for k, v := range s.entries {
		total += v.Retained
		delete(s.entries, k)
	}
	s.memory.Release(total)
}

func (s *Snapshots) Remove(id uint32) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if snap, ok := s.entries[id]; ok {
		delete(s.entries, id)
		s.memory.Release(snap.Retained)
	}
}

func (s *Snapshots) Get(id uint32) *Snapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.entries[id]
}

func (s *Snapshots) Cache(shape *TableShape, rows [][]Cell, eligible [][]bool, deletable []bool, tokens []string) uint32 {
	var size int64 = 512
	for _, r := range rows {
		size += 64
		for _, c := range r {
			size += 32 + int64(len(c.Value))
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// Keep at most 8 live snapshots per session lane to bound memory.
	if len(s.entries) >= 8 {
		var oldestID uint32
		var oldestTime time.Time
		for id, snap := range s.entries {
			if oldestID == 0 || snap.CreatedAt.Before(oldestTime) {
				oldestID = id
				oldestTime = snap.CreatedAt
			}
		}
		if oldestID != 0 {
			s.memory.Release(s.entries[oldestID].Retained)
			delete(s.entries, oldestID)
		}
	}
	if !s.memory.TryReserve(size) {
		return 0
	}
	s.nextID++
	if s.nextID == 0 {
		s.nextID = 1
	}
	id := s.nextID
	s.entries[id] = &Snapshot{
		Shape:        shape,
		Rows:         rows,
		Eligible:     eligible,
		Deletable:    deletable,
		DeleteTokens: tokens,
		CreatedAt:    time.Now(),
		Retained:     size,
	}
	return id
}

var intPattern = regexp.MustCompile(`^[+-]?[0-9]{1,20}$`)
var tzShortOffset = regexp.MustCompile(`([+-][0-9]{2})$`)

type TypedValue struct {
	Kind    ValueType
	Raw     any
	Decimal decimal.Decimal
	TimeVal time.Time
}

func ParseTypedValue(engine Engine, col Column, text string) (TypedValue, error) {
	switch col.Type {
	case ValText, ValMySQLJSON:
		return TypedValue{Kind: col.Type, Raw: text}, nil
	case ValInteger:
		n, err := parseInteger(col, text)
		if err != nil {
			return TypedValue{}, err
		}
		return makeIntValue(col.Type, n), nil
	case ValTinyIntBool:
		switch strings.ToLower(text) {
		case "true", "t":
			return TypedValue{Kind: col.Type, Raw: int64(1), Decimal: decimal.NewFromInt(1)}, nil
		case "false", "f":
			return TypedValue{Kind: col.Type, Raw: int64(0), Decimal: decimal.NewFromInt(0)}, nil
		default:
			n, err := parseInteger(col, text)
			if err != nil {
				return TypedValue{}, err
			}
			return makeIntValue(col.Type, n), nil
		}
	case ValBit:
		u, err := parseBitUnsigned(col, text)
		if err != nil {
			return TypedValue{}, err
		}
		n := new(big.Int).SetUint64(u)
		return makeIntValue(ValBit, n), nil
	case ValDecimal:
		d, err := parseDecimalChecked(text)
		if err != nil {
			return TypedValue{}, err
		}
		if col.Unsigned && d.Sign() < 0 {
			return TypedValue{}, Reject(ErrFilterValue)
		}
		return TypedValue{Kind: ValDecimal, Raw: d.String(), Decimal: d}, nil
	case ValReal:
		d, err := parseDecimalChecked(text)
		if err != nil {
			return TypedValue{}, err
		}
		f, _ := d.Float64()
		f32 := float32(f)
		if math.IsNaN(float64(f32)) || math.IsInf(float64(f32), 0) || (col.Unsigned && f32 < 0) {
			return TypedValue{}, Reject(ErrFilterValue)
		}
		return TypedValue{Kind: ValReal, Raw: float64(f32)}, nil
	case ValDouble:
		d, err := parseDecimalChecked(text)
		if err != nil {
			return TypedValue{}, err
		}
		f, _ := d.Float64()
		if math.IsNaN(f) || math.IsInf(f, 0) || (col.Unsigned && f < 0) {
			return TypedValue{}, Reject(ErrFilterValue)
		}
		return TypedValue{Kind: ValDouble, Raw: f}, nil
	case ValBoolean:
		switch strings.ToLower(text) {
		case "true", "t", "1":
			if engine.IsOracleFamily() || engine == EngineSQLServer {
				return TypedValue{Kind: ValBoolean, Raw: int64(1)}, nil
			}
			return TypedValue{Kind: ValBoolean, Raw: true}, nil
		case "false", "f", "0":
			if engine.IsOracleFamily() || engine == EngineSQLServer {
				return TypedValue{Kind: ValBoolean, Raw: int64(0)}, nil
			}
			return TypedValue{Kind: ValBoolean, Raw: false}, nil
		default:
			return TypedValue{}, Reject(ErrFilterValue)
		}
	case ValDate:
		t, err := time.Parse("2006-01-02", strings.TrimSpace(text))
		if err != nil {
			return TypedValue{}, Reject(ErrFilterValue)
		}
		return TypedValue{Kind: ValDate, Raw: t.Format("2006-01-02"), TimeVal: t}, nil
	case ValTime:
		s := strings.TrimSpace(text)
		for _, layout := range []string{"15:04:05.999999999", "15:04:05", "15:04"} {
			if t, err := time.Parse(layout, s); err == nil {
				formatted := s
				if len(s) == 5 {
					formatted = s + ":00"
				}
				return TypedValue{Kind: ValTime, Raw: formatted, TimeVal: t}, nil
			}
		}
		return TypedValue{}, Reject(ErrFilterValue)
	case ValDateTime:
		s := strings.Replace(strings.TrimSpace(text), " ", "T", 1)
		for _, layout := range []string{"2006-01-02T15:04:05.999999999", "2006-01-02T15:04:05", "2006-01-02T15:04"} {
			if t, err := time.Parse(layout, s); err == nil {
				if engine.IsOracleFamily() {
					return TypedValue{Kind: ValDateTime, Raw: t, TimeVal: t}, nil
				}
				return TypedValue{Kind: ValDateTime, Raw: t.Format("2006-01-02 15:04:05.999999999"), TimeVal: t}, nil
			}
		}
		return TypedValue{}, Reject(ErrFilterValue)
	case ValOffsetTimestamp:
		s := strings.Replace(strings.TrimSpace(text), " ", "T", 1)
		s = tzShortOffset.ReplaceAllString(s, "${1}:00")
		for _, layout := range []string{time.RFC3339Nano, "2006-01-02T15:04:05.999999999Z07:00", "2006-01-02T15:04:05Z07:00"} {
			if t, err := time.Parse(layout, s); err == nil {
				return TypedValue{Kind: ValOffsetTimestamp, Raw: t, TimeVal: t}, nil
			}
		}
		return TypedValue{}, Reject(ErrFilterValue)
	case ValUUID:
		u, err := uuid.Parse(text)
		if err != nil || !strings.EqualFold(u.String(), text) {
			return TypedValue{}, Reject(ErrFilterValue)
		}
		return TypedValue{Kind: ValUUID, Raw: u.String()}, nil
	default:
		return TypedValue{}, Reject(ErrFilterValue)
	}
}

func parseBitUnsigned(col Column, text string) (uint64, error) {
	s := strings.TrimSpace(text)
	if s == "" {
		return 0, Reject(ErrFilterValue)
	}
	var (
		u   uint64
		err error
	)
	lower := strings.ToLower(s)
	switch {
	case lower == "true" || lower == "t":
		u = 1
	case lower == "false" || lower == "f":
		u = 0
	case strings.HasPrefix(lower, "b'") && strings.HasSuffix(lower, "'") && len(s) >= 3:
		u, err = strconv.ParseUint(s[2:len(s)-1], 2, 64)
	case strings.HasPrefix(lower, "0b") && len(s) >= 3:
		u, err = strconv.ParseUint(s[2:], 2, 64)
	case strings.HasPrefix(lower, "0x") && len(s) >= 3:
		u, err = strconv.ParseUint(s[2:], 16, 64)
	default:
		u, err = strconv.ParseUint(s, 10, 64)
	}
	if err != nil {
		return 0, Reject(ErrFilterValue)
	}
	bits := col.IntegerBits
	if bits <= 0 || bits > 64 {
		bits = 64
	}
	if bits < 64 && (u>>uint(bits)) != 0 {
		return 0, Reject(ErrFilterValue)
	}
	return u, nil
}

func makeIntValue(kind ValueType, n *big.Int) TypedValue {
	if n.IsInt64() {
		return TypedValue{Kind: kind, Raw: n.Int64(), Decimal: decimal.NewFromBigInt(n, 0)}
	}
	if n.IsUint64() {
		return TypedValue{Kind: kind, Raw: n.Uint64(), Decimal: decimal.NewFromBigInt(n, 0)}
	}
	return TypedValue{Kind: kind, Raw: n.String(), Decimal: decimal.NewFromBigInt(n, 0)}
}

func parseInteger(col Column, text string) (*big.Int, error) {
	if !intPattern.MatchString(text) {
		return nil, Reject(ErrFilterValue)
	}
	v, ok := new(big.Int).SetString(text, 10)
	if !ok {
		return nil, Reject(ErrFilterValue)
	}
	bits := col.IntegerBits
	if bits <= 0 {
		bits = 64
	}
	if col.Unsigned {
		if v.Sign() < 0 || v.BitLen() > bits {
			return nil, Reject(ErrFilterValue)
		}
	} else {
		minVal := new(big.Int).Neg(new(big.Int).Lsh(big.NewInt(1), uint(bits-1)))
		maxVal := new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), uint(bits-1)), big.NewInt(1))
		if v.Cmp(minVal) < 0 || v.Cmp(maxVal) > 0 {
			return nil, Reject(ErrFilterValue)
		}
	}
	return v, nil
}

func parseDecimalChecked(text string) (decimal.Decimal, error) {
	d, err := decimal.NewFromString(text)
	if err != nil {
		return decimal.Decimal{}, Reject(ErrFilterValue)
	}
	exp := int64(d.Exponent())
	if exp < -16383 || exp > 16383 {
		return decimal.Decimal{}, Reject(ErrFilterValue)
	}
	if len(d.Coefficient().String()) > ValueMax {
		return decimal.Decimal{}, Reject(ErrFilterValue)
	}
	return d, nil
}

func SameTypedValue(a, b *TypedValue) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	switch a.Kind {
	case ValDecimal, ValInteger, ValTinyIntBool, ValBit:
		if !a.Decimal.IsZero() || !b.Decimal.IsZero() {
			da, errA := decimal.NewFromString(toDecimalString(a))
			db, errB := decimal.NewFromString(toDecimalString(b))
			if errA == nil && errB == nil {
				return da.Equal(db)
			}
		}
	case ValOffsetTimestamp, ValDateTime, ValDate, ValTime:
		if !a.TimeVal.IsZero() && !b.TimeVal.IsZero() {
			return a.TimeVal.Equal(b.TimeVal)
		}
	}
	return a.Raw == b.Raw
}

func toDecimalString(v *TypedValue) string {
	switch x := v.Raw.(type) {
	case string:
		return x
	default:
		return v.Decimal.String()
	}
}

func ExtractRowKeys(engine Engine, shape *TableShape, row []Cell) ([]any, error) {
	keys := make([]any, 0, len(shape.Key))
	for _, idx := range shape.Key {
		if idx < 0 || idx >= len(row) {
			return nil, Reject(ErrEditUnavailable)
		}
		c := row[idx]
		if (c.Kind != 0 && c.Kind != 1) || len(c.Value) > TextMax {
			return nil, Reject(ErrEditUnavailable)
		}
		tv, err := ParseTypedValue(engine, shape.Columns[idx], c.Value)
		if err != nil {
			return nil, Reject(ErrEditUnavailable)
		}
		keys = append(keys, tv.Raw)
	}
	return keys, nil
}

func ReadRows(rows *sql.Rows, limit int, reserved int, cellLimit int, withComplete bool, withDeleteToken bool) (QueryResult, [][]bool, []string, error) {
	return ReadRowsWithOffset(rows, 0, limit, reserved, cellLimit, withComplete, withDeleteToken)
}

func ReadRowsWithOffset(rows *sql.Rows, offset int, limit int, reserved int, cellLimit int, withComplete bool, withDeleteToken bool) (QueryResult, [][]bool, []string, error) {
	if cellLimit <= 0 {
		cellLimit = CellMax
	}
	if offset < 0 {
		offset = 0
	}
	colTypes, err := rows.ColumnTypes()
	if err != nil {
		return QueryResult{}, nil, nil, err
	}
	colNames, err := rows.Columns()
	if err != nil {
		return QueryResult{}, nil, nil, err
	}
	hidden := 0
	if withDeleteToken {
		hidden = 1
	}
	count := len(colNames) - hidden
	if count < 0 || count > ColMax {
		return QueryResult{}, nil, nil, Reject(ErrRange)
	}
	budget := GridReplyMax - 32 - reserved
	columns := make([]string, count)
	for i := 0; i < count; i++ {
		name := colNames[i+hidden]
		columns[i] = name
		budget -= 4 + len(name)
		if budget < 0 {
			return QueryResult{}, nil, nil, Reject(ErrGridRowSize)
		}
	}

	skipped := 0
	for skipped < offset {
		if !rows.Next() {
			if err := rows.Err(); err != nil {
				return QueryResult{}, nil, nil, err
			}
			return QueryResult{
				Columns: columns,
				Rows:    [][]Cell{},
				More:    false,
				Updates: -1,
			}, nil, nil, nil
		}
		skipped++
	}

	rawVals := make([]any, len(colNames))
	scanPtrs := make([]any, len(colNames))
	for i := range rawVals {
		scanPtrs[i] = &rawVals[i]
	}

	var resultRows [][]Cell
	var completeCells [][]bool
	var deleteTokens []string
	more := false

	for rows.Next() {
		if len(resultRows) == limit {
			more = true
			break
		}
		if err := rows.Scan(scanPtrs...); err != nil {
			return QueryResult{}, nil, nil, err
		}
		var token string
		if withDeleteToken {
			if rawVals[0] != nil {
				token = formatScalarString(rawVals[0])
			}
		}
		row := make([]Cell, 0, count)
		var complete []bool
		if withComplete {
			complete = make([]bool, count)
		}
		for i := 0; i < count; i++ {
			ct := colTypes[i+hidden]
			cell, err := convertScannedCell(rawVals[i+hidden], ct.DatabaseTypeName(), cellLimit)
			if err != nil {
				return QueryResult{}, nil, nil, err
			}
			cost := 5 + len(cell.Value)
			if budget-cost < 0 {
				previewCap := 4096
				if budget > 5*(count-i)+64 {
					avail := budget - 5*(count-i)
					if avail < previewCap {
						previewCap = avail
					}
					if cell.Kind != 2 {
						cell = Cell{Kind: 4, Value: utf8SafePrefix(cell.Value, previewCap)}
						cost = 5 + len(cell.Value)
					}
				}
			}
			if budget-cost < 0 {
				if len(resultRows) == 0 && budget >= 5*(count-i) {
					// Degrade oversized cell on the first row instead of failing to open the table.
					cell = OversizedCell
					cost = 5
				} else if len(resultRows) == 0 {
					return QueryResult{}, nil, nil, Reject(ErrGridRowSize)
				} else {
					more = true
					break
				}
			}
			budget -= cost
			if withComplete && cell.Kind != 4 {
				complete[i] = true
			}
			row = append(row, cell)
		}
		if more {
			break
		}
		if withComplete {
			completeCells = append(completeCells, complete)
		}
		if withDeleteToken {
			deleteTokens = append(deleteTokens, token)
		}
		resultRows = append(resultRows, row)
	}
	if err := rows.Err(); err != nil {
		return QueryResult{}, nil, nil, err
	}
	return QueryResult{
		Columns: columns,
		Rows:    resultRows,
		More:    more,
		Updates: -1,
	}, completeCells, deleteTokens, nil
}

func utf8SafePrefix(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

func convertTextWithLimit(s string, isNumericType bool, limit int) Cell {
	if strings.HasPrefix(s, browseTruncSentinel) {
		rest := strings.TrimPrefix(s, browseTruncSentinel)
		previewLimit := limit
		if previewLimit > 65536 {
			previewLimit = 65536
		}
		return Cell{Kind: 4, Value: utf8SafePrefix(rest, previewLimit)}
	}
	if len(s) > limit {
		previewLimit := limit
		if previewLimit > 65536 {
			previewLimit = 65536
		}
		return Cell{Kind: 4, Value: utf8SafePrefix(s, previewLimit)}
	}
	kind := uint8(0)
	if isNumericType {
		kind = 1
	}
	return Cell{Kind: kind, Value: s}
}

func convertBinaryWithLimit(v []byte, limit int) Cell {
	if len(v) > limit/2 {
		head := 2048
		if len(v) < head {
			head = len(v)
		}
		return Cell{Kind: 4, Value: "0x" + hex.EncodeToString(v[:head]) + "…"}
	}
	return Cell{Kind: 3, Value: hex.EncodeToString(v)}
}

func convertScannedCell(val any, dbType string, limit int) (Cell, error) {
	if val == nil {
		return NullCell, nil
	}
	upperType := strings.ToUpper(dbType)
	isBinaryType := strings.Contains(upperType, "BLOB") ||
		strings.Contains(upperType, "BINARY") ||
		strings.Contains(upperType, "BYTEA") ||
		upperType == "RAW" || upperType == "LONG RAW" || upperType == "BFILE" ||
		upperType == "IMAGE" || upperType == "ROWVERSION"

	isNumericType := strings.Contains(upperType, "INT") ||
		strings.Contains(upperType, "DEC") ||
		strings.Contains(upperType, "NUM") ||
		strings.Contains(upperType, "FLOAT") ||
		strings.Contains(upperType, "DOUBLE") ||
		strings.Contains(upperType, "REAL") ||
		strings.Contains(upperType, "MONEY") ||
		upperType == "NUMBER" ||
		upperType == "YEAR"

	switch v := val.(type) {
	case []byte:
		if v == nil {
			return NullCell, nil
		}
		if upperType == "BIT" && len(v) >= 1 && len(v) <= 8 {
			allASCIIBitDigits := true
			for _, b := range v {
				if b != '0' && b != '1' {
					allASCIIBitDigits = false
					break
				}
			}
			if !allASCIIBitDigits {
				var padded [8]byte
				copy(padded[8-len(v):], v)
				u := binary.BigEndian.Uint64(padded[:])
				return Cell{Kind: 1, Value: strconv.FormatUint(u, 10)}, nil
			}
		}
		if isBinaryType {
			return convertBinaryWithLimit(v, limit), nil
		}
		// Some drivers return VARCHAR/DECIMAL/JSON/UUID as []byte.
		if !utf8.Valid(v) {
			return convertBinaryWithLimit(v, limit), nil
		}
		return convertTextWithLimit(string(v), isNumericType, limit), nil
	case int64, int32, int16, int8, int, uint64, uint32, uint16, uint8, uint, float64, float32:
		s := formatScalarString(v)
		if len(s) > limit {
			return Cell{Kind: 4, Value: utf8SafePrefix(s, 65536)}, nil
		}
		return Cell{Kind: 1, Value: s}, nil
	case bool:
		if v {
			return Cell{Kind: 0, Value: "true"}, nil
		}
		return Cell{Kind: 0, Value: "false"}, nil
	case time.Time:
		s := formatTimeValue(v, upperType)
		if len(s) > limit {
			return Cell{Kind: 4, Value: utf8SafePrefix(s, 65536)}, nil
		}
		return Cell{Kind: 0, Value: s}, nil
	case string:
		if !utf8.ValidString(v) {
			return convertBinaryWithLimit([]byte(v), limit), nil
		}
		return convertTextWithLimit(v, isNumericType, limit), nil
	default:
		s := formatScalarString(v)
		if !utf8.ValidString(s) {
			return convertBinaryWithLimit([]byte(s), limit), nil
		}
		return convertTextWithLimit(s, isNumericType, limit), nil
	}
}

func formatTimeValue(t time.Time, upperType string) string {
	switch {
	case upperType == "DATE":
		return t.Format("2006-01-02")
	case upperType == "TIME":
		return t.Format("15:04:05.999999999")
	case strings.Contains(upperType, "TZ") || strings.Contains(upperType, "OFFSET") || strings.Contains(upperType, "WITH TIME ZONE"):
		return t.Format("2006-01-02 15:04:05.999999999-07:00")
	default:
		return t.Format("2006-01-02 15:04:05.999999999")
	}
}

func formatScalarString(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case []byte:
		return string(x)
	case time.Time:
		return x.Format("2006-01-02 15:04:05.999999999")
	default:
		return strings.TrimSpace(sqlValueString(x))
	}
}
