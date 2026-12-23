package sqlplugin

import (
	"context"
	"database/sql"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

const PageHeaderBytes = HeaderSize + 1 + 8 + 4

type relationEntry struct {
	Object  ObjectRef
	Comment string
}

type sizedItem[T any] struct {
	Item  T
	Bytes int
}

type listing[T any] struct {
	Rows    []sizedItem[T]
	Limited bool
	Bytes   int
	Emitted int
	Next    int64
}

func (l *listing[T]) retainedBytes() int64 {
	return int64(2*l.Bytes) + int64(240*len(l.Rows))
}

func (l *listing[T]) add(item T, size int) error {
	if size > ReplyMax-PageHeaderBytes {
		return Reject(ErrRange)
	}
	if len(l.Rows) == ListMax || size > ListBytesMax-l.Bytes {
		l.Limited = true
		return errListingCap
	}
	l.Rows = append(l.Rows, sizedItem[T]{Item: item, Bytes: size})
	l.Bytes += size
	return nil
}

type errStopListing struct{}

func (errStopListing) Error() string { return "stop" }

var errListingCap error = errStopListing{}

type Catalog struct {
	session        *Session
	memory         *RetainedMemory
	databases      listing[string]
	objects        listing[relationEntry]
	shapeCache     map[ObjectRef]*TableShape
	firstHandle    int64
	nextHandle     int64
	lastCursor     int64
	objectComments bool
}

func NewCatalog(session *Session, mem *RetainedMemory) *Catalog {
	return &Catalog{
		session:    session,
		memory:     mem,
		shapeCache: make(map[ObjectRef]*TableShape),
	}
}

func (c *Catalog) Clear() {
	c.memory.Release(c.databases.retainedBytes() + c.objects.retainedBytes())
	c.databases = listing[string]{}
	c.objects = listing[relationEntry]{}
	c.shapeCache = make(map[ObjectRef]*TableShape)
}

func (c *Catalog) ClearShapeCache() {
	c.shapeCache = make(map[ObjectRef]*TableShape)
}

func (c *Catalog) Object(handle int32) (ObjectRef, error) {
	idx := int64(handle) - c.firstHandle
	if idx < 0 || idx >= int64(c.objects.Emitted) {
		return ObjectRef{}, Reject(ErrInvalid)
	}
	return c.objects.Rows[idx].Item.Object, nil
}

func (c *Catalog) WriteDatabases(ctx context.Context, w *WireWriter, cursor int64, paging bool) error {
	if cursor == 0 {
		list, err := c.readDatabases(ctx)
		if err != nil {
			return err
		}
		if err := c.memory.Replace(c.databases.retainedBytes(), list.retainedBytes()); err != nil {
			return err
		}
		c.databases = list
	}
	return writeListingPage(w, &c.databases, &c.lastCursor, cursor, paging, func(name string, _ int) {
		w.WriteText(name)
	})
}

func (c *Catalog) WriteObjects(ctx context.Context, w *WireWriter, includeComments bool, cursor int64, paging bool) error {
	if cursor == 0 {
		list, err := c.readObjects(ctx, includeComments)
		if err != nil {
			return err
		}
		if c.nextHandle+int64(len(list.Rows)) > int64(1<<31) {
			return Reject(ErrRange)
		}
		if err := c.memory.Replace(c.objects.retainedBytes(), list.retainedBytes()); err != nil {
			return err
		}
		c.firstHandle = c.nextHandle
		c.nextHandle += int64(len(list.Rows))
		c.objects = list
		c.objectComments = includeComments
		c.shapeCache = make(map[ObjectRef]*TableShape)
	} else if includeComments != c.objectComments {
		return Reject(ErrInvalid)
	}
	return writeListingPage(w, &c.objects, &c.lastCursor, cursor, paging, func(rel relationEntry, index int) {
		w.WriteI32(int32(c.firstHandle + int64(index)))
		w.WriteText(rel.Object.Catalog)
		w.WriteText(rel.Object.Schema)
		w.WriteText(rel.Object.Name)
		w.WriteText(rel.Object.Type)
		if includeComments {
			w.WriteText(rel.Comment)
		}
	})
}

func writeListingPage[T any](w *WireWriter, list *listing[T], lastCursor *int64, cursor int64, paging bool, emit func(T, int)) error {
	if cursor != 0 && cursor != list.Next {
		return Reject(ErrInvalid)
	}
	start := list.Emitted
	end := start
	bytesUsed := PageHeaderBytes
	for end < len(list.Rows) && end-start < ObjectMax {
		if bytesUsed+list.Rows[end].Bytes > ReplyMax {
			break
		}
		bytesUsed += list.Rows[end].Bytes
		end++
	}
	more := end < len(list.Rows)
	if paging && more {
		if *lastCursor == (1<<63 - 1) {
			return Reject(ErrRange)
		}
		*lastCursor++
		list.Next = *lastCursor
	} else {
		list.Next = 0
	}
	if paging {
		w.WriteBool(!more && list.Limited)
		w.WriteI64(list.Next)
	} else {
		w.WriteBool(more || list.Limited)
	}
	w.WriteI32(int32(end - start))
	for i := start; i < end; i++ {
		emit(list.Rows[i].Item, i)
	}
	list.Emitted = end
	return nil
}

func (c *Catalog) readDatabases(ctx context.Context) (listing[string], error) {
	qctx, cancel := c.session.QueryContext(ctx, 15)
	defer cancel()

	var query string
	switch c.session.Engine {
	case EnginePostgres, EngineKingbase:
		query = `SELECT datname FROM pg_catalog.pg_database
			WHERE NOT datistemplate AND datallowconn
			  AND pg_catalog.has_database_privilege(oid, 'CONNECT')
			ORDER BY datname`
	case EngineMySQL, EngineMariaDB:
		query = `SHOW DATABASES`
	case EngineSQLServer:
		query = `SELECT name FROM sys.databases WHERE state = 0 AND HAS_DBACCESS(name) = 1 ORDER BY name`
	case EngineOracle:
		query = `SELECT USERNAME FROM ALL_USERS ORDER BY USERNAME`
	case EngineDM:
		query = `SELECT DISTINCT OBJECT_NAME FROM ALL_OBJECTS WHERE OBJECT_TYPE = 'SCH' ORDER BY OBJECT_NAME`
	default:
		return listing[string]{}, Reject(ErrInvalid)
	}

	rows, err := c.session.DB().QueryContext(qctx, query)
	if err != nil && c.session.Engine == EngineDM {
		rows, err = c.session.DB().QueryContext(qctx, `SELECT DISTINCT OWNER FROM ALL_OBJECTS ORDER BY OWNER`)
	}
	if err != nil {
		return listing[string]{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var list listing[string]
	seen := make(map[string]bool)
	for rows.Next() {
		var name sql.NullString
		if err := rows.Scan(&name); err != nil {
			return listing[string]{}, c.session.WrapError(err)
		}
		if !name.Valid || name.String == "" || seen[name.String] {
			continue
		}
		seen[name.String] = true
		err := list.add(name.String, EncodedSize(name.String))
		if err == errListingCap {
			break
		}
		if err != nil {
			return listing[string]{}, err
		}
	}
	if err := rows.Err(); err != nil {
		return listing[string]{}, c.session.WrapError(err)
	}
	return list, nil
}

func (c *Catalog) readObjects(ctx context.Context, includeComments bool) (listing[relationEntry], error) {
	qctx, cancel := c.session.QueryContext(ctx, 15)
	defer cancel()

	var (
		rows *sql.Rows
		err  error
	)
	dbName := c.session.Database()
	switch c.session.Engine {
	case EnginePostgres, EngineKingbase:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT current_database(), n.nspname, c.relname,
			       CASE c.relkind
			           WHEN 'r' THEN 'TABLE'
			           WHEN 'p' THEN 'PARTITIONED TABLE'
			           WHEN 'v' THEN 'VIEW'
			           WHEN 'm' THEN 'MATERIALIZED VIEW'
			           WHEN 'f' THEN 'FOREIGN TABLE'
			           ELSE 'TABLE'
			       END,
			       COALESCE(pg_catalog.obj_description(c.oid, 'pg_class'), '')
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
			  AND n.nspname NOT LIKE 'pg_%'
			  AND n.nspname <> 'information_schema'
			  AND n.nspname NOT LIKE 'sys_%'
			  AND n.nspname NOT IN ('sys', 'sysaudit', 'sysmac', 'anon', 'wm_catalog')
			ORDER BY n.nspname, c.relname`)
	case EngineMySQL, EngineMariaDB:
		if dbName == "" {
			return listing[relationEntry]{}, nil
		}
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT TABLE_SCHEMA, '', TABLE_NAME, TABLE_TYPE, COALESCE(TABLE_COMMENT, '')
			FROM information_schema.TABLES
			WHERE TABLE_SCHEMA = ?
			  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			  AND TABLE_TYPE IN ('BASE TABLE', 'VIEW')
			ORDER BY TABLE_NAME`, dbName, dbName)
	case EngineSQLServer:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT COALESCE(DB_NAME(), ''), s.name, o.name,
			       CASE WHEN o.type = 'V' THEN 'VIEW' ELSE 'BASE TABLE' END,
			       COALESCE(CAST(ep.value AS NVARCHAR(512)), '')
			FROM sys.objects o
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			LEFT JOIN sys.extended_properties ep
			       ON ep.major_id = o.object_id AND ep.minor_id = 0 AND ep.class = 1 AND ep.name = 'MS_Description'
			WHERE o.type IN ('U', 'V') AND o.is_ms_shipped = 0
			  AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA')
			ORDER BY s.name, o.name`)
	case EngineOracle:
		schema := dbName
		if schema == "" {
			schema = c.session.ResolvedCatalog()
		}
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT '', o.OWNER, o.OBJECT_NAME, o.OBJECT_TYPE, COALESCE(tc.COMMENTS, '')
			FROM ALL_OBJECTS o
			LEFT JOIN ALL_TAB_COMMENTS tc ON tc.OWNER = o.OWNER AND tc.TABLE_NAME = o.OBJECT_NAME
			WHERE o.OWNER = :1
			  AND o.OBJECT_TYPE IN ('TABLE', 'VIEW', 'MATERIALIZED VIEW')
			  AND o.OBJECT_NAME NOT LIKE 'BIN$%'
			ORDER BY o.OBJECT_NAME`, schema)
	case EngineDM:
		schema := dbName
		if schema == "" {
			schema = c.session.ResolvedCatalog()
		}
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT '', o.OWNER, o.OBJECT_NAME, o.OBJECT_TYPE, COALESCE(tc.COMMENTS, '')
			FROM ALL_OBJECTS o
			LEFT JOIN ALL_TAB_COMMENTS tc ON tc.OWNER = o.OWNER AND tc.TABLE_NAME = o.OBJECT_NAME
			WHERE o.OWNER = ?
			  AND o.OBJECT_TYPE IN ('TABLE', 'VIEW', 'MATERIALIZED VIEW')
			ORDER BY o.OBJECT_NAME`, schema)
	default:
		return listing[relationEntry]{}, Reject(ErrInvalid)
	}
	if err != nil {
		return listing[relationEntry]{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var list listing[relationEntry]
	seen := make(map[ObjectRef]bool)
	for rows.Next() {
		var cat, sch, name, typ, rem sql.NullString
		if err := rows.Scan(&cat, &sch, &name, &typ, &rem); err != nil {
			return listing[relationEntry]{}, c.session.WrapError(err)
		}
		if !name.Valid || name.String == "" || !typ.Valid || typ.String == "" {
			continue
		}
		obj := ObjectRef{
			Catalog: cat.String,
			Schema:  sch.String,
			Name:    name.String,
			Type:    typ.String,
		}
		if seen[obj] {
			continue
		}
		seen[obj] = true
		comment := ""
		if includeComments {
			comment = SingleLineComment(rem.String)
		}
		sz := 4 + EncodedSize(obj.Catalog) + EncodedSize(obj.Schema) + EncodedSize(obj.Name) + EncodedSize(obj.Type)
		if includeComments {
			sz += EncodedSize(comment)
		}
		err := list.add(relationEntry{Object: obj, Comment: comment}, sz)
		if err == errListingCap {
			break
		}
		if err != nil {
			return listing[relationEntry]{}, err
		}
	}
	if err := rows.Err(); err != nil {
		return listing[relationEntry]{}, c.session.WrapError(err)
	}
	return list, nil
}

func SingleLineComment(value string) string {
	if value == "" {
		return ""
	}
	var out strings.Builder
	space := false
	bytesUsed := 0
	for _, r := range value {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			space = out.Len() > 0
			continue
		}
		rl := utf8.RuneLen(r)
		if rl < 0 {
			continue
		}
		add := rl
		if space {
			add++
		}
		if bytesUsed+add > CommentMax {
			break
		}
		if space {
			out.WriteByte(' ')
		}
		out.WriteRune(r)
		bytesUsed += add
		space = false
	}
	return out.String()
}

func (c *Catalog) WriteColumns(ctx context.Context, w *WireWriter, obj ObjectRef) error {
	qctx, cancel := c.session.QueryContext(ctx, 15)
	defer cancel()

	var (
		rows *sql.Rows
		err  error
	)
	switch c.session.Engine {
	case EnginePostgres, EngineKingbase:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT a.attname,
			       pg_catalog.format_type(a.atttypid, a.atttypmod),
			       CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END,
			       a.attnum,
			       COALESCE(pg_catalog.col_description(c.oid, a.attnum), '')
			FROM pg_catalog.pg_class c
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
			WHERE n.nspname = $1 AND c.relname = $2
			ORDER BY a.attnum`, obj.Schema, obj.Name)
	case EngineMySQL, EngineMariaDB:
		cat := obj.Catalog
		if cat == "" {
			cat = c.session.Database()
		}
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, ORDINAL_POSITION, COALESCE(COLUMN_COMMENT, '')
			FROM information_schema.COLUMNS
			WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
			  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
			ORDER BY ORDINAL_POSITION`, cat, obj.Name, cat, obj.Name)
	case EngineSQLServer:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT c.name,
			       t.name + CASE
			           WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length AS VARCHAR(12)) END + ')'
			           WHEN t.name IN ('nvarchar', 'nchar') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length / 2 AS VARCHAR(12)) END + ')'
			           WHEN t.name IN ('decimal', 'numeric') THEN '(' + CAST(c.precision AS VARCHAR(12)) + ',' + CAST(c.scale AS VARCHAR(12)) + ')'
			           ELSE ''
			       END,
			       CASE WHEN c.is_nullable = 1 THEN 'YES' ELSE 'NO' END,
			       c.column_id,
			       COALESCE(CAST(ep.value AS NVARCHAR(4000)), '')
			FROM sys.columns c
			JOIN sys.objects o ON o.object_id = c.object_id
			JOIN sys.schemas s ON s.schema_id = o.schema_id
			JOIN sys.types t ON t.user_type_id = c.user_type_id
			LEFT JOIN sys.extended_properties ep
			       ON ep.major_id = c.object_id AND ep.minor_id = c.column_id AND ep.class = 1 AND ep.name = 'MS_Description'
			WHERE s.name = @p1 AND o.name = @p2
			ORDER BY c.column_id`, obj.Schema, obj.Name)
	case EngineOracle:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT c.COLUMN_NAME,
			       c.DATA_TYPE || CASE
			           WHEN c.DATA_TYPE IN ('VARCHAR2', 'NVARCHAR2', 'CHAR', 'NCHAR', 'RAW') AND c.CHAR_LENGTH > 0 THEN '(' || c.CHAR_LENGTH || ')'
			           WHEN c.DATA_TYPE = 'NUMBER' AND c.DATA_PRECISION IS NOT NULL THEN '(' || c.DATA_PRECISION || ',' || COALESCE(c.DATA_SCALE, 0) || ')'
			           ELSE ''
			       END,
			       CASE WHEN c.NULLABLE = 'Y' THEN 'YES' ELSE 'NO' END,
			       c.COLUMN_ID,
			       COALESCE(cm.COMMENTS, '')
			FROM ALL_TAB_COLUMNS c
			LEFT JOIN ALL_COL_COMMENTS cm ON cm.OWNER = c.OWNER AND cm.TABLE_NAME = c.TABLE_NAME AND cm.COLUMN_NAME = c.COLUMN_NAME
			WHERE c.OWNER = :1 AND c.TABLE_NAME = :2
			ORDER BY c.COLUMN_ID`, obj.Schema, obj.Name)
	case EngineDM:
		rows, err = c.session.DB().QueryContext(qctx, `
			SELECT c.COLUMN_NAME,
			       c.DATA_TYPE || CASE
			           WHEN c.DATA_TYPE IN ('VARCHAR', 'VARCHAR2', 'CHAR', 'CHARACTER') AND c.DATA_LENGTH > 0 THEN '(' || c.DATA_LENGTH || ')'
			           WHEN c.DATA_TYPE IN ('NUMBER', 'NUMERIC', 'DECIMAL', 'DEC') AND c.DATA_PRECISION IS NOT NULL THEN '(' || c.DATA_PRECISION || ',' || COALESCE(c.DATA_SCALE, 0) || ')'
			           ELSE ''
			       END,
			       CASE WHEN c.NULLABLE = 'Y' THEN 'YES' ELSE 'NO' END,
			       c.COLUMN_ID,
			       COALESCE(cm.COMMENTS, '')
			FROM ALL_TAB_COLUMNS c
			LEFT JOIN ALL_COL_COMMENTS cm ON cm.OWNER = c.OWNER AND cm.TABLE_NAME = c.TABLE_NAME AND cm.COLUMN_NAME = c.COLUMN_NAME
			WHERE c.OWNER = ? AND c.TABLE_NAME = ?
			ORDER BY c.COLUMN_ID`, obj.Schema, obj.Name)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return c.session.WrapError(err)
	}
	defer rows.Close()

	headings := []string{"Name", "Type", "Nullable", "Position", "Comment"}
	bytesUsed := 6 + 1 + 8 + 4 + 4
	for _, h := range headings {
		bytesUsed += EncodedSize(h)
	}

	var outRows [][]Cell
	more := false
	for rows.Next() {
		if len(outRows) == RowMax {
			more = true
			break
		}
		var name, typ, nullable, comment sql.NullString
		var pos sql.NullInt64
		if err := rows.Scan(&name, &typ, &nullable, &pos, &comment); err != nil {
			return c.session.WrapError(err)
		}
		commentCell := Cell{Kind: 0, Value: comment.String}
		if !comment.Valid {
			commentCell = NullCell
		} else if EncodedSize(comment.String) > ValueMax+4 {
			commentCell = OversizedCell
		}
		posCell := NullCell
		if pos.Valid {
			posCell = Cell{Kind: 1, Value: strconv.FormatInt(pos.Int64, 10)}
		}
		row := []Cell{
			{Kind: 0, Value: name.String},
			{Kind: 0, Value: typ.String},
			{Kind: 0, Value: nullable.String},
			posCell,
			commentCell,
		}
		for _, f := range row {
			bytesUsed += 1 + EncodedSize(f.Value)
		}
		if bytesUsed > ReplyMax {
			more = true
			break
		}
		outRows = append(outRows, row)
	}
	if err := rows.Err(); err != nil {
		return c.session.WrapError(err)
	}
	WriteResult(w, QueryResult{
		Columns: headings,
		Rows:    outRows,
		More:    more,
		Updates: -1,
	})
	return nil
}

func (c *Catalog) WriteDDL(ctx context.Context, w *WireWriter, obj ObjectRef) error {
	qctx, cancel := c.session.QueryContext(ctx, 15)
	defer cancel()

	ddlText, approximate, err := c.readDDL(qctx, obj)
	if err != nil {
		return err
	}
	if strings.TrimSpace(ddlText) == "" {
		return Reject(ErrQuery)
	}
	raw := []byte(ddlText)
	truncated := false
	if len(raw) > DDLMax {
		truncated = true
		length := DDLMax
		for length > 0 && (raw[length]&0xc0) == 0x80 {
			length--
		}
		raw = raw[:length]
	}
	w.WriteBool(approximate)
	w.WriteBool(truncated)
	w.WriteI32(int32(len(raw)))
	w.WriteRaw(raw)
	return nil
}

func (c *Catalog) readDDL(ctx context.Context, obj ObjectRef) (string, bool, error) {
	switch c.session.Engine {
	case EngineMySQL, EngineMariaDB:
		var cmd string
		switch obj.Type {
		case "TABLE", "BASE TABLE":
			cmd = "SHOW CREATE TABLE "
		case "VIEW":
			cmd = "SHOW CREATE VIEW "
		default:
			return "", false, Reject(ErrDDLUnsupported)
		}
		rows, err := c.session.DB().QueryContext(ctx, cmd+c.session.Engine.QualifiedName(obj))
		if err != nil {
			return "", false, c.session.WrapError(err)
		}
		defer rows.Close()
		cols, err := rows.Columns()
		if err != nil || len(cols) < 2 || !rows.Next() {
			return "", false, Reject(ErrQuery)
		}
		vals := make([]any, len(cols))
		ptrs := make([]any, len(cols))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			return "", false, c.session.WrapError(err)
		}
		return formatScalarString(vals[1]), false, nil

	case EnginePostgres, EngineKingbase:
		ddl, err := c.readPostgresDDL(ctx, obj)
		return ddl, true, err

	case EngineOracle, EngineDM:
		return c.readOracleFamilyDDL(ctx, obj)

	case EngineSQLServer:
		ddl, err := c.readSQLServerDDL(ctx, obj)
		return ddl, obj.Type != "VIEW", err

	default:
		return "", false, Reject(ErrDDLUnsupported)
	}
}

func (c *Catalog) readPostgresDDL(ctx context.Context, obj ObjectRef) (string, error) {
	var kind string
	switch obj.Type {
	case "TABLE", "BASE TABLE":
		kind = "r"
	case "PARTITIONED TABLE":
		kind = "p"
	case "VIEW":
		kind = "v"
	case "MATERIALIZED VIEW":
		kind = "m"
	default:
		return "", Reject(ErrDDLUnsupported)
	}
	qualified := c.session.Engine.QualifiedName(obj)

	var (
		oid            int64
		relpersistence sql.NullString
		partKey        sql.NullString
		partBound      sql.NullString
		viewDef        sql.NullString
		parentSchema   sql.NullString
		parentName     sql.NullString
	)
	err := c.session.DB().QueryRowContext(ctx, `
		SELECT c.oid, c.relpersistence::text,
		       CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END,
		       CASE WHEN c.relispartition THEN pg_catalog.pg_get_expr(c.relpartbound, c.oid) END,
		       CASE WHEN c.relkind IN ('v', 'm') THEN pg_catalog.pg_get_viewdef(c.oid) END,
		       pn.nspname, p.relname
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		LEFT JOIN pg_catalog.pg_inherits i ON c.relispartition AND i.inhrelid = c.oid
		LEFT JOIN pg_catalog.pg_class p ON p.oid = i.inhparent
		LEFT JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace
		WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind::text = $3`,
		obj.Schema, obj.Name, kind).Scan(&oid, &relpersistence, &partKey, &partBound, &viewDef, &parentSchema, &parentName)
	if err != nil {
		if err == sql.ErrNoRows {
			return "", Reject(ErrQuery)
		}
		return "", c.session.WrapError(err)
	}
	if kind == "v" || kind == "m" {
		if !viewDef.Valid {
			return "", Reject(ErrQuery)
		}
		prefix := "CREATE VIEW "
		if kind == "m" {
			prefix = "CREATE MATERIALIZED VIEW "
		}
		def := viewDef.String
		if !strings.HasSuffix(strings.TrimRight(def, " \t\r\n"), ";") {
			def += ";"
		}
		return prefix + qualified + " AS\n" + def, nil
	}

	var b strings.Builder
	if relpersistence.String == "u" {
		b.WriteString("CREATE UNLOGGED TABLE ")
	} else {
		b.WriteString("CREATE TABLE ")
	}
	b.WriteString(qualified)
	if partBound.Valid && partBound.String != "" {
		if !parentSchema.Valid || !parentName.Valid {
			return "", Reject(ErrQuery)
		}
		b.WriteString(" PARTITION OF ")
		b.WriteString(c.session.Engine.QuoteIdent(parentSchema.String) + "." + c.session.Engine.QuoteIdent(parentName.String))
		b.WriteByte(' ')
		b.WriteString(partBound.String)
		if partKey.Valid && partKey.String != "" {
			b.WriteString(" PARTITION BY ")
			b.WriteString(partKey.String)
		}
		b.WriteByte(';')
		return b.String(), nil
	}

	b.WriteString(" (")
	first := true
	colRows, err := c.session.DB().QueryContext(ctx, `
		SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
		       pg_catalog.pg_get_expr(d.adbin, d.adrelid), COALESCE(a.attidentity::text, ''), COALESCE(a.attgenerated::text, ''),
		       cn.nspname, col.collname
		FROM pg_catalog.pg_attribute a
		JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
		LEFT JOIN pg_catalog.pg_collation col ON col.oid = a.attcollation AND a.attcollation <> t.typcollation
		LEFT JOIN pg_catalog.pg_namespace cn ON cn.oid = col.collnamespace
		LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
		WHERE a.attrelid = $1 AND a.attnum > 0 AND NOT a.attisdropped
		ORDER BY a.attnum`, oid)
	if err != nil {
		return "", c.session.WrapError(err)
	}
	defer colRows.Close()
	for colRows.Next() {
		var attName, fmtType, attIdentity, attGen string
		var notNull bool
		var expr, collNS, collName sql.NullString
		if err := colRows.Scan(&attName, &fmtType, &notNull, &expr, &attIdentity, &attGen, &collNS, &collName); err != nil {
			return "", c.session.WrapError(err)
		}
		if first {
			b.WriteString("\n  ")
			first = false
		} else {
			b.WriteString(",\n  ")
		}
		b.WriteString(c.session.Engine.QuoteIdent(attName) + " " + fmtType)
		if collName.Valid && collName.String != "" && collNS.Valid {
			b.WriteString(" COLLATE " + c.session.Engine.QuoteIdent(collNS.String) + "." + c.session.Engine.QuoteIdent(collName.String))
		}
		switch strings.TrimSpace(attIdentity) {
		case "a":
			b.WriteString(" GENERATED ALWAYS AS IDENTITY")
		case "d":
			b.WriteString(" GENERATED BY DEFAULT AS IDENTITY")
		default:
			g := strings.TrimSpace(attGen)
			if g == "s" || g == "v" {
				if expr.Valid {
					b.WriteString(" GENERATED ALWAYS AS (" + expr.String + ") ")
					if g == "v" {
						b.WriteString("VIRTUAL")
					} else {
						b.WriteString("STORED")
					}
				}
			} else if expr.Valid && expr.String != "" {
				b.WriteString(" DEFAULT " + expr.String)
			}
		}
		if notNull {
			b.WriteString(" NOT NULL")
		}
	}

	conRows, err := c.session.DB().QueryContext(ctx, `
		SELECT conname, pg_catalog.pg_get_constraintdef(oid)
		FROM pg_catalog.pg_constraint
		WHERE conrelid = $1 AND contype IN ('c', 'f', 'p', 'u', 'x')
		ORDER BY conname`, oid)
	if err == nil {
		defer conRows.Close()
		for conRows.Next() {
			var cname, cdef string
			if err := conRows.Scan(&cname, &cdef); err == nil {
				if first {
					b.WriteString("\n  ")
					first = false
				} else {
					b.WriteString(",\n  ")
				}
				b.WriteString("CONSTRAINT " + c.session.Engine.QuoteIdent(cname) + " " + cdef)
			}
		}
	}
	if first {
		b.WriteString(")")
	} else {
		b.WriteString("\n)")
	}
	if partKey.Valid && partKey.String != "" {
		b.WriteString(" PARTITION BY " + partKey.String)
	}
	b.WriteByte(';')
	return b.String(), nil
}

func (c *Catalog) readOracleFamilyDDL(ctx context.Context, obj ObjectRef) (string, bool, error) {
	var kind string
	switch obj.Type {
	case "TABLE", "BASE TABLE":
		kind = "TABLE"
	case "VIEW":
		kind = "VIEW"
	case "MATERIALIZED VIEW":
		kind = "MATERIALIZED_VIEW"
	default:
		return "", false, Reject(ErrDDLUnsupported)
	}
	var ddl sql.NullString
	var err error
	if c.session.Engine == EngineOracle {
		err = c.session.DB().QueryRowContext(ctx,
			`SELECT DBMS_METADATA.GET_DDL(:1, :2, :3) FROM DUAL`, kind, obj.Name, obj.Schema).Scan(&ddl)
	} else {
		err = c.session.DB().QueryRowContext(ctx,
			`SELECT DBMS_METADATA.GET_DDL(?, ?, ?) FROM DUAL`, kind, obj.Name, obj.Schema).Scan(&ddl)
	}
	if err == nil && ddl.Valid && strings.TrimSpace(ddl.String) != "" {
		return strings.TrimSpace(ddl.String), false, nil
	}
	// Fallback structural DDL when DBMS_METADATA privileges are unavailable
	if kind != "TABLE" {
		return "", false, Reject(ErrDDLUnsupported)
	}
	shape, err := c.Shape(ctx, obj)
	if err != nil {
		return "", true, err
	}
	return synthesizeShapeDDL(shape), true, nil
}

func (c *Catalog) readSQLServerDDL(ctx context.Context, obj ObjectRef) (string, error) {
	if obj.Type == "VIEW" {
		var def sql.NullString
		err := c.session.DB().QueryRowContext(ctx, `
			SELECT OBJECT_DEFINITION(o.object_id)
			FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
			WHERE s.name = @p1 AND o.name = @p2 AND o.type = 'V'`, obj.Schema, obj.Name).Scan(&def)
		if err != nil {
			return "", c.session.WrapError(err)
		}
		return strings.TrimSpace(def.String), nil
	}
	if !IsBaseTable(obj) {
		return "", Reject(ErrDDLUnsupported)
	}
	shape, err := c.Shape(ctx, obj)
	if err != nil {
		return "", err
	}
	return synthesizeShapeDDL(shape), nil
}

func synthesizeShapeDDL(shape *TableShape) string {
	var b strings.Builder
	b.WriteString("CREATE TABLE ")
	b.WriteString(shape.Qualified)
	b.WriteString(" (\n")
	for i, col := range shape.Columns {
		if i > 0 {
			b.WriteString(",\n")
		}
		b.WriteString("  ")
		b.WriteString(shape.Engine.QuoteIdent(col.Name))
		b.WriteByte(' ')
		typeDesc := strings.SplitN(col.Descriptor, ":", 2)[0]
		if typeDesc == "" {
			typeDesc = "VARCHAR(255)"
		}
		b.WriteString(typeDesc)
		if !col.Nullable {
			b.WriteString(" NOT NULL")
		}
	}
	if len(shape.Key) > 0 {
		b.WriteString(",\n  PRIMARY KEY (")
		for i, k := range shape.Key {
			if i > 0 {
				b.WriteString(", ")
			}
			b.WriteString(shape.ColumnIdent(k))
		}
		b.WriteByte(')')
	}
	b.WriteString("\n);")
	return b.String()
}

func (c *Catalog) Shape(ctx context.Context, obj ObjectRef) (*TableShape, error) {
	if cached, ok := c.shapeCache[obj]; ok {
		return cached, nil
	}
	shape, err := c.FreshShape(ctx, obj)
	if err != nil {
		return nil, err
	}
	if len(c.shapeCache) >= 64 {
		c.shapeCache = make(map[ObjectRef]*TableShape)
	}
	c.shapeCache[obj] = shape
	return shape, nil
}

func (c *Catalog) FreshShape(ctx context.Context, obj ObjectRef) (*TableShape, error) {
	qctx, cancel := c.session.QueryContext(ctx, 15)
	defer cancel()

	qualified := c.session.Engine.QualifiedName(obj)
	var (
		details TableDetails
		err     error
	)
	switch c.session.Engine {
	case EnginePostgres, EngineKingbase:
		details, err = c.inspectPostgres(qctx, obj)
	case EngineMySQL, EngineMariaDB:
		details, err = c.inspectMySQL(qctx, obj, qualified)
	case EngineSQLServer:
		details, err = c.inspectSQLServer(qctx, obj)
	case EngineOracle, EngineDM:
		details, err = c.inspectOracleFamily(qctx, obj)
	default:
		return nil, Reject(ErrInvalid)
	}
	if err != nil {
		return nil, err
	}
	if len(details.Columns) == 0 {
		return nil, Reject(ErrQuery)
	}
	byName := make(map[string]int, len(details.Columns))
	for i, col := range details.Columns {
		byName[col.Name] = i
	}
	var keys []int
	if len(details.KeyNames) > 0 {
		seqs := make([]int, 0, len(details.KeyNames))
		for seq := range details.KeyNames {
			seqs = append(seqs, seq)
		}
		sort.Ints(seqs)
		valid := true
		seenIdx := make(map[int]bool)
		for i, seq := range seqs {
			idx, ok := byName[details.KeyNames[seq]]
			if !ok || seq != i+1 || seenIdx[idx] {
				valid = false
				break
			}
			seenIdx[idx] = true
			keys = append(keys, idx)
		}
		if !valid {
			keys = nil
		}
	}
	editCapable := details.EditCapable && len(keys) > 0
	for _, k := range keys {
		if !details.Columns[k].UsableKey() {
			editCapable = false
			break
		}
	}
	return &TableShape{
		Object:        obj,
		Qualified:     qualified,
		Engine:        c.session.Engine,
		Identity:      details.Identity,
		Columns:       details.Columns,
		Key:           keys,
		EditCapable:   editCapable,
		MutationTable: details.MutationTable,
	}, nil
}

func appendCheckedColumn(cols *[]Column, col Column) error {
	if len(*cols) == ColMax || col.Name == "" || EncodedSize(col.Name) > ValueMax || col.Position <= 0 {
		return Reject(ErrRange)
	}
	if len(*cols) > 0 && col.Position <= (*cols)[len(*cols)-1].Position {
		return Reject(ErrRange)
	}
	*cols = append(*cols, col)
	return nil
}

func (c *Catalog) inspectPostgres(ctx context.Context, obj ObjectRef) (TableDetails, error) {
	rows, err := c.session.DB().QueryContext(ctx, `
		SELECT c.oid::text, c.relkind::text, c.relpersistence::text, c.relhasrules, c.relhassubclass,
		       a.attname, a.attnum, tn.nspname, t.typname, a.atttypid::text, a.atttypmod, a.attcollation::text,
		       a.attnotnull, COALESCE(a.attgenerated::text, ''), COALESCE(a.attidentity::text, ''),
		       COALESCE(pk.seq, 0), COALESCE(pk.indimmediate, true),
		       COALESCE(pg_catalog.md5(defaults.expression), ''),
		       c.relrowsecurity OR NOT pg_catalog.has_table_privilege(c.oid, 'SELECT'),
		       COALESCE(pg_catalog.starts_with(defaults.expression, 'nextval(')
		                OR pg_catalog.starts_with(defaults.expression, 'pg_catalog.nextval('), false)
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
		JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
		JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace
		LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
		LEFT JOIN LATERAL (SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS expression) defaults ON true
		LEFT JOIN LATERAL (
		    SELECT k.seq::int AS seq, i.indimmediate
		    FROM pg_catalog.pg_index i,
		         pg_catalog.unnest(i.indkey) WITH ORDINALITY AS k(attnum, seq)
		    WHERE i.indrelid = c.oid AND i.indisprimary AND i.indisvalid
		      AND k.seq <= i.indnkeyatts AND k.attnum = a.attnum
		) pk ON true
		WHERE n.nspname = $1 AND c.relname = $2
		ORDER BY a.attnum`, obj.Schema, obj.Name)
	if err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var cols []Column
	keyNames := make(map[int]string)
	identity := ""
	editCapable := false
	mutationRestricted := false
	immediateKey := true

	for rows.Next() {
		var (
			oid, relkind, relpers, attname, typns, typname, typid, attcoll, attgen, attident, defMD5 string
			hasRules, hasSub, notNull, indImm, restricted, seqDef                                     bool
			attnum, typmod, pkSeq                                                                     int
		)
		if err := rows.Scan(&oid, &relkind, &relpers, &hasRules, &hasSub, &attname, &attnum,
			&typns, &typname, &typid, &typmod, &attcoll, &notNull, &attgen, &attident,
			&pkSeq, &indImm, &defMD5, &restricted, &seqDef); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		identity = oid + ":" + relkind + ":" + relpers
		editCapable = IsBaseTable(obj) && strings.TrimSpace(relkind) == "r" && strings.TrimSpace(relpers) != "t" && !hasRules && !hasSub
		vt := ValUnknown
		if typns == "pg_catalog" || typns == "sys_catalog" {
			vt = postgresValueType(typname)
		}
		g := strings.TrimSpace(attgen)
		idCol := strings.TrimSpace(attident)
		mutationRestricted = restricted
		err := appendCheckedColumn(&cols, Column{
			Name:               attname,
			Position:           attnum,
			Type:               vt,
			RawType:            strings.ToLower(typname),
			IntegerBits:        IntegerBits(typname),
			Writable:           g == "" && idCol == "",
			Nullable:           !notNull,
			Descriptor:         fmt.Sprintf("%s:%d:%s:%s:%s", typid, typmod, attcoll, g, idCol),
			DefaultFingerprint: defMD5,
			SequenceDefault:    seqDef,
		})
		if err != nil {
			return TableDetails{}, err
		}
		if pkSeq > 0 {
			keyNames[pkSeq] = attname
			immediateKey = immediateKey && indImm
		}
	}
	if err := rows.Err(); err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	editCapable = editCapable && immediateKey
	return TableDetails{
		Identity:      identity,
		Columns:       cols,
		KeyNames:      keyNames,
		EditCapable:   editCapable,
		MutationTable: editCapable && !mutationRestricted,
	}, nil
}

func postgresValueType(name string) ValueType {
	switch strings.ToLower(name) {
	case "text", "varchar", "bpchar":
		return ValText
	case "json", "jsonb":
		return ValMySQLJSON
	case "int2", "int4", "int8":
		return ValInteger
	case "numeric":
		return ValDecimal
	case "float4":
		return ValReal
	case "float8":
		return ValDouble
	case "bool":
		return ValBoolean
	case "date":
		return ValDate
	case "time":
		return ValTime
	case "timestamp":
		return ValDateTime
	case "timestamptz":
		return ValOffsetTimestamp
	case "uuid":
		return ValUUID
	default:
		return ValUnknown
	}
}

var mysqlDDLColPattern = regexp.MustCompile("^  (`(?:``|[^`]){0,128}`|\"(?:\"\"|[^\"]){0,128}\") ")

func (c *Catalog) inspectMySQL(ctx context.Context, obj ObjectRef, qualified string) (TableDetails, error) {
	cat := obj.Catalog
	if cat == "" {
		cat = c.session.Database()
	}
	rows, err := c.session.DB().QueryContext(ctx, `
		SELECT t.TABLE_TYPE, COALESCE(t.ENGINE, ''),
		       c.COLUMN_NAME, c.ORDINAL_POSITION, LOWER(c.DATA_TYPE), c.COLUMN_TYPE,
		       COALESCE(c.COLLATION_NAME, ''), c.IS_NULLABLE, COALESCE(c.EXTRA, ''),
		       COALESCE(c.GENERATION_EXPRESSION, '') <> '',
		       COALESCE(MD5(c.COLUMN_DEFAULT), ''), COALESCE(MD5(c.GENERATION_EXPRESSION), '')
		FROM information_schema.COLUMNS c
		JOIN information_schema.TABLES t
		  ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
		 AND CAST(t.TABLE_SCHEMA AS BINARY) = CAST(c.TABLE_SCHEMA AS BINARY)
		 AND CAST(t.TABLE_NAME AS BINARY) = CAST(c.TABLE_NAME AS BINARY)
		WHERE c.TABLE_SCHEMA = ? AND c.TABLE_NAME = ?
		  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(c.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		ORDER BY c.ORDINAL_POSITION`, cat, obj.Name, cat, obj.Name)
	if err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var cols []Column
	keyNames := make(map[int]string)
	identity := ""
	editCapable := false

	for rows.Next() {
		var (
			kind, storage, name, dataType, colType, collation, isNull, extra, defMD5, genMD5 string
			pos                                                                              int
			hasGen                                                                           bool
		)
		if err := rows.Scan(&kind, &storage, &name, &pos, &dataType, &colType, &collation, &isNull, &extra, &hasGen, &defMD5, &genMD5); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		identity = kind + ":" + storage
		editCapable = cat != "" && IsBaseTable(obj) && kind == "BASE TABLE" && strings.EqualFold(storage, "InnoDB")
		lowerExtra := strings.ToLower(extra)
		autoInc := strings.Contains(lowerExtra, "auto_increment")
		writable := !hasGen && !autoInc && !strings.Contains(lowerExtra, "generated always") &&
			!strings.Contains(lowerExtra, "virtual generated") && !strings.Contains(lowerExtra, "stored generated")
		err := appendCheckedColumn(&cols, Column{
			Name:                  name,
			Position:              pos,
			Type:                  mysqlValueType(c.session.Engine, dataType, colType),
			RawType:               strings.ToLower(dataType),
			IntegerBits:           IntegerBits(dataType),
			Unsigned:              strings.Contains(strings.ToLower(colType), "unsigned"),
			Writable:              writable,
			Nullable:              isNull == "YES",
			Descriptor:            colType + ":" + collation + ":" + lowerExtra,
			DefaultFingerprint:    defMD5,
			GenerationFingerprint: genMD5,
			GeneratedKey:          autoInc,
		})
		if err != nil {
			return TableDetails{}, err
		}
	}
	if err := rows.Err(); err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}

	if IsBaseTable(obj) && len(cols) > 0 && cat != "" {
		idxRows, err := c.session.DB().QueryContext(ctx, `
			SELECT SEQ_IN_INDEX, COLUMN_NAME, SUB_PART
			FROM information_schema.STATISTICS
			WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
			  AND INDEX_NAME = 'PRIMARY'
			  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
			  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
			ORDER BY SEQ_IN_INDEX`, cat, obj.Name, cat, obj.Name)
		if err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		defer idxRows.Close()
		for idxRows.Next() {
			var seq int
			var cname string
			var subPart sql.NullInt64
			if err := idxRows.Scan(&seq, &cname, &subPart); err != nil {
				return TableDetails{}, c.session.WrapError(err)
			}
			if seq <= 0 || seq > ColMax || cname == "" || keyNames[seq] != "" || subPart.Valid {
				keyNames = make(map[int]string)
				break
			}
			keyNames[seq] = cname
		}
		if err := idxRows.Err(); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
	}
	_ = qualified
	return TableDetails{
		Identity:      identity,
		Columns:       cols,
		KeyNames:      keyNames,
		EditCapable:   editCapable,
		MutationTable: editCapable,
	}, nil
}

func mysqlValueType(engine Engine, dataType, colType string) ValueType {
	switch strings.ToLower(dataType) {
	case "char", "varchar", "tinytext", "text", "mediumtext", "longtext":
		return ValText
	case "json":
		if engine == EngineMySQL {
			return ValMySQLJSON
		}
		return ValText
	case "tinyint":
		if strings.EqualFold(colType, "tinyint(1)") {
			return ValTinyIntBool
		}
		return ValInteger
	case "smallint", "mediumint", "int", "bigint":
		return ValInteger
	case "decimal":
		return ValDecimal
	case "float":
		return ValReal
	case "double":
		return ValDouble
	case "date":
		return ValDate
	case "time":
		return ValTime
	case "datetime", "timestamp":
		return ValDateTime
	default:
		return ValUnknown
	}
}

func (c *Catalog) CompleteMySQLMutationShape(ctx context.Context, shape *TableShape) bool {
	if !c.session.Engine.IsMySQLFamily() {
		return true
	}
	if shape.MySQLComplete != nil {
		return *shape.MySQLComplete
	}
	ok := c.checkMySQLMutationShape(ctx, shape)
	shape.MySQLComplete = &ok
	return ok
}

func (c *Catalog) checkMySQLMutationShape(ctx context.Context, shape *TableShape) bool {
	qctx, cancel := c.session.QueryContext(ctx, 5)
	defer cancel()
	for i, col := range shape.Columns {
		if col.Position != i+1 {
			return false
		}
	}
	var quoted int
	if err := c.session.DB().QueryRowContext(qctx, "SELECT @@session.sql_quote_show_create").Scan(&quoted); err != nil || quoted == 0 {
		return false
	}
	rows, err := c.session.DB().QueryContext(qctx, "SHOW CREATE TABLE "+shape.Qualified)
	if err != nil {
		return false
	}
	defer rows.Close()
	cols, err := rows.Columns()
	if err != nil || len(cols) < 2 || !rows.Next() {
		return false
	}
	vals := make([]any, len(cols))
	ptrs := make([]any, len(cols))
	for i := range vals {
		ptrs[i] = &vals[i]
	}
	if err := rows.Scan(ptrs...); err != nil {
		return false
	}
	ddl := formatScalarString(vals[1])
	if ddl == "" || len(ddl) > DDLMax || !strings.HasPrefix(ddl, "CREATE TABLE ") {
		return false
	}
	idx := 0
	for _, line := range strings.Split(ddl, "\n") {
		if !strings.HasPrefix(line, "  `") && !strings.HasPrefix(line, "  \"") {
			continue
		}
		m := mysqlDDLColPattern.FindStringSubmatch(line)
		if idx >= len(shape.Columns) || len(m) < 2 {
			return false
		}
		token := m[1]
		q := token[:1]
		expected := q + strings.ReplaceAll(shape.Columns[idx].Name, q, q+q) + q
		if token != expected {
			return false
		}
		idx++
	}
	return idx == len(shape.Columns)
}

func (c *Catalog) inspectSQLServer(ctx context.Context, obj ObjectRef) (TableDetails, error) {
	rows, err := c.session.DB().QueryContext(ctx, `
		SELECT CAST(o.object_id AS VARCHAR(32)), o.type, c.name, c.column_id,
		       LOWER(t.name),
		       UPPER(t.name) + CASE
		           WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('nvarchar', 'nchar') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length / 2 AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('decimal', 'numeric') THEN '(' + CAST(c.precision AS VARCHAR(12)) + ',' + CAST(c.scale AS VARCHAR(12)) + ')'
		           ELSE ''
		       END,
		       c.is_nullable, c.is_identity, c.is_computed,
		       CASE WHEN dc.object_id IS NOT NULL THEN 'default' ELSE '' END,
		       COALESCE(pk.key_ordinal, 0)
		FROM sys.columns c
		JOIN sys.objects o ON o.object_id = c.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.types t ON t.user_type_id = c.user_type_id
		LEFT JOIN sys.default_constraints dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
		LEFT JOIN (
		    SELECT ic.object_id, ic.column_id, ic.key_ordinal
		    FROM sys.indexes i
		    JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
		    WHERE i.is_primary_key = 1 AND i.is_disabled = 0
		) pk ON pk.object_id = c.object_id AND pk.column_id = c.column_id
		WHERE s.name = @p1 AND o.name = @p2
		ORDER BY c.column_id`, obj.Schema, obj.Name)
	if err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var cols []Column
	keyNames := make(map[int]string)
	identity := ""
	editCapable := false

	for rows.Next() {
		var (
			objID, objType, name, baseType, fullType, hasDef string
			colID, pkOrd                                     int
			isNullable, isIdent, isComp                      bool
		)
		if err := rows.Scan(&objID, &objType, &name, &colID, &baseType, &fullType, &isNullable, &isIdent, &isComp, &hasDef, &pkOrd); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		identity = objID + ":" + strings.TrimSpace(objType)
		editCapable = IsBaseTable(obj) && strings.TrimSpace(objType) == "U"
		err := appendCheckedColumn(&cols, Column{
			Name:               name,
			Position:           colID,
			Type:               sqlServerValueType(baseType),
			RawType:            strings.ToLower(baseType),
			IntegerBits:        IntegerBits(baseType),
			Unsigned:           baseType == "tinyint",
			Writable:           !isIdent && !isComp && baseType != "timestamp" && baseType != "rowversion",
			Nullable:           isNullable,
			Descriptor:         fullType,
			DefaultFingerprint: hasDef,
			SequenceDefault:    isIdent,
		})
		if err != nil {
			return TableDetails{}, err
		}
		if pkOrd > 0 {
			keyNames[pkOrd] = name
		}
	}
	if err := rows.Err(); err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	return TableDetails{
		Identity:      identity,
		Columns:       cols,
		KeyNames:      keyNames,
		EditCapable:   editCapable,
		MutationTable: editCapable,
	}, nil
}

func sqlServerValueType(baseType string) ValueType {
	switch baseType {
	case "varchar", "nvarchar", "char", "nchar", "text", "ntext", "xml":
		return ValText
	case "tinyint", "smallint", "int", "bigint":
		return ValInteger
	case "decimal", "numeric", "money", "smallmoney":
		return ValDecimal
	case "real":
		return ValReal
	case "float":
		return ValDouble
	case "bit":
		return ValBoolean
	case "date":
		return ValDate
	case "time":
		return ValTime
	case "datetime", "datetime2", "smalldatetime":
		return ValDateTime
	case "datetimeoffset":
		return ValOffsetTimestamp
	case "uniqueidentifier":
		return ValUUID
	default:
		return ValUnknown
	}
}

func (c *Catalog) inspectOracleFamily(ctx context.Context, obj ObjectRef) (TableDetails, error) {
	var (
		rows *sql.Rows
		err  error
	)
	if c.session.Engine == EngineOracle {
		rows, err = c.session.DB().QueryContext(ctx, `
			SELECT c.COLUMN_NAME, c.COLUMN_ID, c.DATA_TYPE, c.DATA_PRECISION, c.DATA_SCALE, c.CHAR_LENGTH,
			       c.NULLABLE, COALESCE(c.VIRTUAL_COLUMN, 'NO'), COALESCE(c.IDENTITY_COLUMN, 'NO'),
			       CASE WHEN c.DATA_DEFAULT IS NOT NULL THEN 'default' ELSE '' END
			FROM ALL_TAB_COLS c
			WHERE c.OWNER = :1 AND c.TABLE_NAME = :2 AND COALESCE(c.HIDDEN_COLUMN, 'NO') = 'NO'
			ORDER BY c.COLUMN_ID`, obj.Schema, obj.Name)
	} else {
		rows, err = c.session.DB().QueryContext(ctx, `
			SELECT c.COLUMN_NAME, c.COLUMN_ID, c.DATA_TYPE, c.DATA_PRECISION, c.DATA_SCALE, c.DATA_LENGTH,
			       c.NULLABLE, 'NO', 'NO',
			       CASE WHEN c.DATA_DEFAULT IS NOT NULL THEN 'default' ELSE '' END
			FROM ALL_TAB_COLUMNS c
			WHERE c.OWNER = ? AND c.TABLE_NAME = ?
			ORDER BY c.COLUMN_ID`, obj.Schema, obj.Name)
	}
	if err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}
	defer rows.Close()

	var cols []Column
	for rows.Next() {
		var (
			name, dataType, nullable, virt, ident, hasDef string
			colID                                         int
			prec, scale, length                           sql.NullInt64
		)
		if err := rows.Scan(&name, &colID, &dataType, &prec, &scale, &length, &nullable, &virt, &ident, &hasDef); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		if colID <= 0 {
			colID = len(cols) + 1
		}
		desc := dataType
		if prec.Valid {
			desc = fmt.Sprintf("%s(%d,%d)", dataType, prec.Int64, scale.Int64)
		} else if length.Valid && length.Int64 > 0 && strings.Contains(strings.ToUpper(dataType), "CHAR") {
			desc = fmt.Sprintf("%s(%d)", dataType, length.Int64)
		}
		isIdent := strings.EqualFold(ident, "YES")
		isVirt := strings.EqualFold(virt, "YES")
		err := appendCheckedColumn(&cols, Column{
			Name:               name,
			Position:           colID,
			Type:               oracleValueType(dataType, prec, scale),
			RawType:            strings.ToLower(strings.TrimSpace(dataType)),
			IntegerBits:        64,
			Writable:           !isVirt && !isIdent,
			Nullable:           strings.EqualFold(nullable, "Y"),
			Descriptor:         desc,
			DefaultFingerprint: hasDef,
			SequenceDefault:    isIdent,
		})
		if err != nil {
			return TableDetails{}, err
		}
	}
	if err := rows.Err(); err != nil {
		return TableDetails{}, c.session.WrapError(err)
	}

	keyNames := make(map[int]string)
	if IsBaseTable(obj) && len(cols) > 0 {
		var pkRows *sql.Rows
		if c.session.Engine == EngineOracle {
			pkRows, err = c.session.DB().QueryContext(ctx, `
				SELECT cc.POSITION, cc.COLUMN_NAME
				FROM ALL_CONSTRAINTS ac
				JOIN ALL_CONS_COLUMNS cc ON cc.OWNER = ac.OWNER AND cc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
				WHERE ac.OWNER = :1 AND ac.TABLE_NAME = :2 AND ac.CONSTRAINT_TYPE = 'P' AND ac.STATUS = 'ENABLED'
				ORDER BY cc.POSITION`, obj.Schema, obj.Name)
		} else {
			pkRows, err = c.session.DB().QueryContext(ctx, `
				SELECT cc.POSITION, cc.COLUMN_NAME
				FROM ALL_CONSTRAINTS ac
				JOIN ALL_CONS_COLUMNS cc ON cc.OWNER = ac.OWNER AND cc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
				WHERE ac.OWNER = ? AND ac.TABLE_NAME = ? AND ac.CONSTRAINT_TYPE = 'P'
				ORDER BY cc.POSITION`, obj.Schema, obj.Name)
		}
		if err == nil {
			defer pkRows.Close()
			for pkRows.Next() {
				var pos sql.NullInt64
				var cname sql.NullString
				if pkRows.Scan(&pos, &cname) == nil && pos.Valid && pos.Int64 > 0 && cname.Valid {
					keyNames[int(pos.Int64)] = cname.String
				}
			}
		}
	}
	editCapable := IsBaseTable(obj)
	return TableDetails{
		Identity:      obj.Schema + "." + obj.Name + ":" + obj.Type,
		Columns:       cols,
		KeyNames:      keyNames,
		EditCapable:   editCapable,
		MutationTable: editCapable,
	}, nil
}

func oracleValueType(dataType string, prec, scale sql.NullInt64) ValueType {
	upper := strings.ToUpper(strings.TrimSpace(dataType))
	switch {
	case strings.Contains(upper, "CHAR") || upper == "CLOB" || upper == "NCLOB" || upper == "TEXT":
		return ValText
	case upper == "INTEGER" || upper == "INT" || upper == "BIGINT" || upper == "SMALLINT" || upper == "TINYINT":
		return ValInteger
	case upper == "NUMBER" || upper == "NUMERIC" || upper == "DECIMAL" || upper == "DEC":
		if prec.Valid && prec.Int64 <= 18 && (!scale.Valid || scale.Int64 == 0) {
			return ValInteger
		}
		return ValDecimal
	case upper == "BINARY_FLOAT" || upper == "REAL":
		return ValReal
	case upper == "BINARY_DOUBLE" || upper == "FLOAT" || upper == "DOUBLE":
		return ValDouble
	case upper == "DATE" || (strings.HasPrefix(upper, "TIMESTAMP") && !strings.Contains(upper, "TIME ZONE")):
		return ValDateTime
	case strings.HasPrefix(upper, "TIMESTAMP") && strings.Contains(upper, "TIME ZONE"):
		return ValOffsetTimestamp
	default:
		return ValUnknown
	}
}
