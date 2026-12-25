package sqlplugin

import (
	"context"
	"database/sql"
	"encoding/binary"
	"strings"
	"unicode"
)

type TableColumnStructure struct {
	Name            string  `json:"name"`
	DataType        string  `json:"dataType"`
	Nullable        bool    `json:"nullable"`
	IsPrimaryKey    bool    `json:"isPrimaryKey"`
	IsAutoIncrement bool    `json:"isAutoIncrement"`
	DefaultValue    *string `json:"defaultValue"`
	Comment         string  `json:"comment"`
}

type TableIndexStructure struct {
	Name    string   `json:"name"`
	Unique  bool     `json:"unique"`
	Primary bool     `json:"primary"`
	Method  string   `json:"method"`
	Columns []string `json:"columns"`
	Comment string   `json:"comment"`
}

type TableForeignKeyStructure struct {
	Name       string   `json:"name"`
	Columns    []string `json:"columns"`
	RefSchema  string   `json:"refSchema"`
	RefTable   string   `json:"refTable"`
	RefColumns []string `json:"refColumns"`
	OnUpdate   string   `json:"onUpdate"`
	OnDelete   string   `json:"onDelete"`
}

type TableStructureResponse struct {
	Catalog     string                     `json:"catalog"`
	Schema      string                     `json:"schema"`
	Table       string                     `json:"table"`
	Columns     []TableColumnStructure     `json:"columns"`
	Indexes     []TableIndexStructure      `json:"indexes"`
	ForeignKeys []TableForeignKeyStructure `json:"foreignKeys"`
}

type ManageIndexSpec struct {
	Name    string   `json:"name"`
	Unique  bool     `json:"unique"`
	Method  string   `json:"method"`
	Columns []string `json:"columns"`
}

type ManageForeignKeySpec struct {
	Name       string   `json:"name"`
	Columns    []string `json:"columns"`
	RefSchema  string   `json:"refSchema"`
	RefTable   string   `json:"refTable"`
	RefColumns []string `json:"refColumns"`
	OnUpdate   string   `json:"onUpdate"`
	OnDelete   string   `json:"onDelete"`
}

type ManageIndexOrFKRequest struct {
	Schema     string                `json:"schema"`
	Table      string                `json:"table"`
	Action     string                `json:"action"`
	Apply      bool                  `json:"apply"`
	Index      *ManageIndexSpec      `json:"index,omitempty"`
	ForeignKey *ManageForeignKeySpec `json:"foreignKey,omitempty"`
}

func (c *Catalog) resolveStructureTarget(in *WireReader) (ObjectRef, error) {
	rem := in.Remaining()
	if rem == 4 {
		handle, err := in.ReadI32()
		if err != nil {
			return ObjectRef{}, err
		}
		return c.Object(handle)
	}
	raw := in.buf[in.pos:]
	if rem >= 8 {
		len1 := int(int32(binary.BigEndian.Uint32(raw[:4])))
		if len1 >= 0 && 4+len1+4 <= rem {
			len2 := int(int32(binary.BigEndian.Uint32(raw[4+len1 : 4+len1+4])))
			if len2 >= 0 && 4+len1+4+len2 == rem {
				schema, err := in.ReadText(512, false)
				if err != nil {
					return ObjectRef{}, err
				}
				table, err := in.ReadText(512, false)
				if err != nil {
					return ObjectRef{}, err
				}
				if !validDDLIdentifier(table) {
					return ObjectRef{}, Reject(ErrInvalid)
				}
				return ResolveTableObject(c.session, schema, table), nil
			}
		}
	}
	var req struct {
		Handle *int32 `json:"handle"`
		Schema string `json:"schema"`
		Table  string `json:"table"`
	}
	if err := ReadJSONPayload(in, 16*1024, &req); err != nil {
		return ObjectRef{}, err
	}
	if req.Handle != nil {
		return c.Object(*req.Handle)
	}
	if !validDDLIdentifier(req.Table) {
		return ObjectRef{}, Reject(ErrInvalid)
	}
	return ResolveTableObject(c.session, req.Schema, req.Table), nil
}

func (c *Catalog) WriteTableStructure(ctx context.Context, in *WireReader, body *WireWriter) error {
	obj, err := c.resolveStructureTarget(in)
	if err != nil {
		return err
	}
	qctx, cancel := c.session.QueryContext(ctx, 20)
	defer cancel()

	var resp TableStructureResponse
	switch c.session.Engine {
	case EngineMySQL, EngineMariaDB:
		resp, err = c.readMySQLTableStructure(qctx, obj)
	case EnginePostgres, EngineKingbase:
		resp, err = c.readPostgresTableStructure(qctx, obj)
	case EngineSQLServer:
		resp, err = c.readSQLServerTableStructure(qctx, obj)
	case EngineOracle, EngineDM:
		resp, err = c.readOracleTableStructure(qctx, obj)
	default:
		return Reject(ErrInvalid)
	}
	if err != nil {
		return err
	}
	if resp.Columns == nil {
		resp.Columns = []TableColumnStructure{}
	}
	if resp.Indexes == nil {
		resp.Indexes = []TableIndexStructure{}
	}
	if resp.ForeignKeys == nil {
		resp.ForeignKeys = []TableForeignKeyStructure{}
	}
	return WriteJSONText(body, resp)
}

func (c *Catalog) readMySQLTableStructure(ctx context.Context, obj ObjectRef) (TableStructureResponse, error) {
	dbName := obj.Catalog
	if dbName == "" {
		dbName = c.session.Database()
	}
	if dbName == "" || obj.Name == "" {
		return TableStructureResponse{}, Reject(ErrInvalid)
	}
	resp := TableStructureResponse{
		Catalog:     dbName,
		Schema:      dbName,
		Table:       obj.Name,
		Columns:     []TableColumnStructure{},
		Indexes:     []TableIndexStructure{},
		ForeignKeys: []TableForeignKeyStructure{},
	}

	colRows, err := c.session.DB().QueryContext(ctx, `
		SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COALESCE(COLUMN_KEY, ''),
		       COALESCE(EXTRA, ''), COLUMN_DEFAULT, COALESCE(COLUMN_COMMENT, '')
		FROM information_schema.COLUMNS
		WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		ORDER BY ORDINAL_POSITION`, dbName, obj.Name, dbName, obj.Name)
	if err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	defer colRows.Close()

	for colRows.Next() {
		var name, colType, isNull, colKey, extra, comment string
		var defVal sql.NullString
		if err := colRows.Scan(&name, &colType, &isNull, &colKey, &extra, &defVal, &comment); err != nil {
			return TableStructureResponse{}, c.session.WrapError(err)
		}
		var defPtr *string
		if defVal.Valid {
			v := defVal.String
			defPtr = &v
		}
		resp.Columns = append(resp.Columns, TableColumnStructure{
			Name:            name,
			DataType:        colType,
			Nullable:        strings.EqualFold(isNull, "YES"),
			IsPrimaryKey:    strings.EqualFold(colKey, "PRI"),
			IsAutoIncrement: strings.Contains(strings.ToLower(extra), "auto_increment"),
			DefaultValue:    defPtr,
			Comment:         comment,
		})
	}
	if err := colRows.Err(); err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	if len(resp.Columns) == 0 {
		return TableStructureResponse{}, Reject(ErrQuery)
	}

	idxRows, err := c.session.DB().QueryContext(ctx, `
		SELECT INDEX_NAME, NON_UNIQUE, COALESCE(INDEX_TYPE, ''), COLUMN_NAME, COALESCE(INDEX_COMMENT, '')
		FROM information_schema.STATISTICS
		WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
		  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		ORDER BY CASE WHEN INDEX_NAME = 'PRIMARY' THEN 0 ELSE 1 END, INDEX_NAME, SEQ_IN_INDEX`,
		dbName, obj.Name, dbName, obj.Name)
	if err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	defer idxRows.Close()

	var idxOrder []string
	idxMap := make(map[string]*TableIndexStructure)
	for idxRows.Next() {
		var idxName, idxType, idxComment string
		var nonUnique int
		var colName sql.NullString
		if err := idxRows.Scan(&idxName, &nonUnique, &idxType, &colName, &idxComment); err != nil {
			return TableStructureResponse{}, c.session.WrapError(err)
		}
		entry, exists := idxMap[idxName]
		if !exists {
			isPri := idxName == "PRIMARY"
			entry = &TableIndexStructure{
				Name:    idxName,
				Unique:  nonUnique == 0 || isPri,
				Primary: isPri,
				Method:  strings.ToUpper(idxType),
				Columns: []string{},
				Comment: idxComment,
			}
			idxMap[idxName] = entry
			idxOrder = append(idxOrder, idxName)
		}
		if colName.Valid && colName.String != "" {
			entry.Columns = append(entry.Columns, colName.String)
		}
	}
	for _, k := range idxOrder {
		resp.Indexes = append(resp.Indexes, *idxMap[k])
	}

	fkRows, err := c.session.DB().QueryContext(ctx, `
		SELECT kcu.CONSTRAINT_NAME, kcu.COLUMN_NAME,
		       COALESCE(kcu.REFERENCED_TABLE_SCHEMA, ''), kcu.REFERENCED_TABLE_NAME, kcu.REFERENCED_COLUMN_NAME,
		       COALESCE(rc.UPDATE_RULE, 'NO ACTION'), COALESCE(rc.DELETE_RULE, 'NO ACTION')
		FROM information_schema.KEY_COLUMN_USAGE kcu
		JOIN information_schema.REFERENTIAL_CONSTRAINTS rc
		  ON rc.CONSTRAINT_SCHEMA = kcu.CONSTRAINT_SCHEMA
		 AND rc.TABLE_NAME = kcu.TABLE_NAME
		 AND rc.CONSTRAINT_NAME = kcu.CONSTRAINT_NAME
		WHERE kcu.TABLE_SCHEMA = ? AND kcu.TABLE_NAME = ?
		  AND CAST(kcu.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
		  AND CAST(kcu.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
		  AND kcu.REFERENCED_TABLE_NAME IS NOT NULL
		ORDER BY kcu.CONSTRAINT_NAME, kcu.ORDINAL_POSITION`,
		dbName, obj.Name, dbName, obj.Name)
	if err == nil {
		defer fkRows.Close()
		var fkOrder []string
		fkMap := make(map[string]*TableForeignKeyStructure)
		for fkRows.Next() {
			var cname, col, refSch, refTbl, refCol, onUpd, onDel string
			if fkRows.Scan(&cname, &col, &refSch, &refTbl, &refCol, &onUpd, &onDel) != nil {
				continue
			}
			entry, exists := fkMap[cname]
			if !exists {
				entry = &TableForeignKeyStructure{
					Name:       cname,
					Columns:    []string{},
					RefSchema:  refSch,
					RefTable:   refTbl,
					RefColumns: []string{},
					OnUpdate:   strings.ToUpper(onUpd),
					OnDelete:   strings.ToUpper(onDel),
				}
				fkMap[cname] = entry
				fkOrder = append(fkOrder, cname)
			}
			entry.Columns = append(entry.Columns, col)
			entry.RefColumns = append(entry.RefColumns, refCol)
		}
		for _, k := range fkOrder {
			resp.ForeignKeys = append(resp.ForeignKeys, *fkMap[k])
		}
	}
	return resp, nil
}

func (c *Catalog) readPostgresTableStructure(ctx context.Context, obj ObjectRef) (TableStructureResponse, error) {
	sch := obj.Schema
	if sch == "" {
		sch = "public"
	}
	resp := TableStructureResponse{
		Catalog:     c.session.Database(),
		Schema:      sch,
		Table:       obj.Name,
		Columns:     []TableColumnStructure{},
		Indexes:     []TableIndexStructure{},
		ForeignKeys: []TableForeignKeyStructure{},
	}

	var oid int64
	if err := c.session.DB().QueryRowContext(ctx, `
		SELECT c.oid
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		WHERE n.nspname = $1 AND c.relname = $2`, sch, obj.Name).Scan(&oid); err != nil {
		if err == sql.ErrNoRows {
			return TableStructureResponse{}, Reject(ErrQuery)
		}
		return TableStructureResponse{}, c.session.WrapError(err)
	}

	colRows, err := c.session.DB().QueryContext(ctx, `
		SELECT a.attname,
		       pg_catalog.format_type(a.atttypid, a.atttypmod),
		       NOT a.attnotnull,
		       EXISTS (
		           SELECT 1 FROM pg_catalog.pg_index i
		           WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(i.indkey)
		       ),
		       COALESCE(a.attidentity::text, ''),
		       pg_catalog.pg_get_expr(d.adbin, d.adrelid),
		       COALESCE(pg_catalog.col_description(a.attrelid, a.attnum), '')
		FROM pg_catalog.pg_attribute a
		LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
		WHERE a.attrelid = $1 AND a.attnum > 0 AND NOT a.attisdropped
		ORDER BY a.attnum`, oid)
	if err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	defer colRows.Close()

	for colRows.Next() {
		var name, dtype, attIdent, comment string
		var nullable, isPK bool
		var defExpr sql.NullString
		if err := colRows.Scan(&name, &dtype, &nullable, &isPK, &attIdent, &defExpr, &comment); err != nil {
			return TableStructureResponse{}, c.session.WrapError(err)
		}
		identTrim := strings.TrimSpace(attIdent)
		autoInc := identTrim == "a" || identTrim == "d"
		var defPtr *string
		if defExpr.Valid {
			v := defExpr.String
			defPtr = &v
			lowerDef := strings.ToLower(strings.TrimSpace(v))
			if strings.HasPrefix(lowerDef, "nextval(") || strings.HasPrefix(lowerDef, "pg_catalog.nextval(") {
				autoInc = true
			}
		}
		resp.Columns = append(resp.Columns, TableColumnStructure{
			Name:            name,
			DataType:        dtype,
			Nullable:        nullable,
			IsPrimaryKey:    isPK,
			IsAutoIncrement: autoInc,
			DefaultValue:    defPtr,
			Comment:         comment,
		})
	}
	if err := colRows.Err(); err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}

	idxRows, err := c.session.DB().QueryContext(ctx, `
		SELECT ic.relname,
		       i.indisunique,
		       i.indisprimary,
		       UPPER(COALESCE(am.amname, 'BTREE')),
		       COALESCE(a.attname, pg_catalog.pg_get_indexdef(i.indexrelid, k.ord::int, true), ''),
		       COALESCE(pg_catalog.obj_description(ic.oid, 'pg_class'), '')
		FROM pg_catalog.pg_index i
		JOIN pg_catalog.pg_class ic ON ic.oid = i.indexrelid
		LEFT JOIN pg_catalog.pg_am am ON am.oid = ic.relam
		CROSS JOIN LATERAL pg_catalog.unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord)
		LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum AND k.attnum > 0
		WHERE i.indrelid = $1 AND k.ord <= i.indnkeyatts
		ORDER BY i.indisprimary DESC, ic.relname ASC, k.ord ASC`, oid)
	if err == nil {
		defer idxRows.Close()
		var idxOrder []string
		idxMap := make(map[string]*TableIndexStructure)
		for idxRows.Next() {
			var iname, method, colExpr, comment string
			var uniq, pri bool
			if idxRows.Scan(&iname, &uniq, &pri, &method, &colExpr, &comment) != nil {
				continue
			}
			entry, exists := idxMap[iname]
			if !exists {
				entry = &TableIndexStructure{
					Name:    iname,
					Unique:  uniq,
					Primary: pri,
					Method:  method,
					Columns: []string{},
					Comment: comment,
				}
				idxMap[iname] = entry
				idxOrder = append(idxOrder, iname)
			}
			if colExpr != "" {
				entry.Columns = append(entry.Columns, colExpr)
			}
		}
		for _, k := range idxOrder {
			resp.Indexes = append(resp.Indexes, *idxMap[k])
		}
	}

	fkRows, err := c.session.DB().QueryContext(ctx, `
		SELECT con.conname,
		       la.attname,
		       rn.nspname,
		       rc.relname,
		       ra.attname,
		       con.confupdtype::text,
		       con.confdeltype::text
		FROM pg_catalog.pg_constraint con
		JOIN pg_catalog.pg_class rc ON rc.oid = con.confrelid
		JOIN pg_catalog.pg_namespace rn ON rn.oid = rc.relnamespace
		CROSS JOIN LATERAL pg_catalog.unnest(con.conkey, con.confkey) WITH ORDINALITY AS u(lnum, rnum, ord)
		JOIN pg_catalog.pg_attribute la ON la.attrelid = con.conrelid AND la.attnum = u.lnum
		JOIN pg_catalog.pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = u.rnum
		WHERE con.conrelid = $1 AND con.contype = 'f'
		ORDER BY con.conname ASC, u.ord ASC`, oid)
	if err == nil {
		defer fkRows.Close()
		var fkOrder []string
		fkMap := make(map[string]*TableForeignKeyStructure)
		for fkRows.Next() {
			var cname, lcol, rsch, rtbl, rcol, updCode, delCode string
			if fkRows.Scan(&cname, &lcol, &rsch, &rtbl, &rcol, &updCode, &delCode) != nil {
				continue
			}
			entry, exists := fkMap[cname]
			if !exists {
				entry = &TableForeignKeyStructure{
					Name:       cname,
					Columns:    []string{},
					RefSchema:  rsch,
					RefTable:   rtbl,
					RefColumns: []string{},
					OnUpdate:   decodePostgresFKAction(updCode),
					OnDelete:   decodePostgresFKAction(delCode),
				}
				fkMap[cname] = entry
				fkOrder = append(fkOrder, cname)
			}
			entry.Columns = append(entry.Columns, lcol)
			entry.RefColumns = append(entry.RefColumns, rcol)
		}
		for _, k := range fkOrder {
			resp.ForeignKeys = append(resp.ForeignKeys, *fkMap[k])
		}
	}
	return resp, nil
}

func decodePostgresFKAction(code string) string {
	switch strings.TrimSpace(code) {
	case "c":
		return "CASCADE"
	case "r":
		return "RESTRICT"
	case "n":
		return "SET NULL"
	case "d":
		return "SET DEFAULT"
	default:
		return "NO ACTION"
	}
}

func (c *Catalog) readSQLServerTableStructure(ctx context.Context, obj ObjectRef) (TableStructureResponse, error) {
	sch := obj.Schema
	if sch == "" {
		sch = "dbo"
	}
	resp := TableStructureResponse{
		Catalog:     c.session.Database(),
		Schema:      sch,
		Table:       obj.Name,
		Columns:     []TableColumnStructure{},
		Indexes:     []TableIndexStructure{},
		ForeignKeys: []TableForeignKeyStructure{},
	}

	colRows, err := c.session.DB().QueryContext(ctx, `
		SELECT c.name,
		       t.name + CASE
		           WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('nvarchar', 'nchar') THEN '(' + CASE WHEN c.max_length = -1 THEN 'MAX' ELSE CAST(c.max_length / 2 AS VARCHAR(12)) END + ')'
		           WHEN t.name IN ('decimal', 'numeric') THEN '(' + CAST(c.precision AS VARCHAR(12)) + ',' + CAST(c.scale AS VARCHAR(12)) + ')'
		           ELSE ''
		       END,
		       c.is_nullable,
		       CASE WHEN pk.column_id IS NOT NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END,
		       c.is_identity,
		       dc.definition,
		       COALESCE(CAST(ep.value AS NVARCHAR(4000)), '')
		FROM sys.columns c
		JOIN sys.objects o ON o.object_id = c.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.types t ON t.user_type_id = c.user_type_id
		LEFT JOIN sys.default_constraints dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
		LEFT JOIN (
		    SELECT ic.object_id, ic.column_id
		    FROM sys.indexes i
		    JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
		    WHERE i.is_primary_key = 1 AND i.is_disabled = 0
		) pk ON pk.object_id = c.object_id AND pk.column_id = c.column_id
		LEFT JOIN sys.extended_properties ep
		       ON ep.major_id = c.object_id AND ep.minor_id = c.column_id AND ep.class = 1 AND ep.name = 'MS_Description'
		WHERE s.name = @p1 AND o.name = @p2
		ORDER BY c.column_id`, sch, obj.Name)
	if err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	defer colRows.Close()

	for colRows.Next() {
		var name, dtype, comment string
		var nullable, isPK, isIdent bool
		var defVal sql.NullString
		if err := colRows.Scan(&name, &dtype, &nullable, &isPK, &isIdent, &defVal, &comment); err != nil {
			return TableStructureResponse{}, c.session.WrapError(err)
		}
		var defPtr *string
		if defVal.Valid {
			v := defVal.String
			defPtr = &v
		}
		resp.Columns = append(resp.Columns, TableColumnStructure{
			Name:            name,
			DataType:        dtype,
			Nullable:        nullable,
			IsPrimaryKey:    isPK,
			IsAutoIncrement: isIdent,
			DefaultValue:    defPtr,
			Comment:         comment,
		})
	}
	if err := colRows.Err(); err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	if len(resp.Columns) == 0 {
		return TableStructureResponse{}, Reject(ErrQuery)
	}

	idxRows, err := c.session.DB().QueryContext(ctx, `
		SELECT i.name, i.is_unique, i.is_primary_key, COALESCE(i.type_desc, ''), c.name,
		       COALESCE(CAST(ep.value AS NVARCHAR(1024)), '')
		FROM sys.indexes i
		JOIN sys.objects o ON o.object_id = i.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
		JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
		LEFT JOIN sys.extended_properties ep
		       ON ep.major_id = i.object_id AND ep.minor_id = i.index_id AND ep.class = 7 AND ep.name = 'MS_Description'
		WHERE s.name = @p1 AND o.name = @p2
		  AND i.type > 0 AND i.name IS NOT NULL AND i.is_hypothetical = 0
		ORDER BY i.is_primary_key DESC, i.name ASC, ic.key_ordinal ASC, ic.index_column_id ASC`,
		sch, obj.Name)
	if err == nil {
		defer idxRows.Close()
		var idxOrder []string
		idxMap := make(map[string]*TableIndexStructure)
		for idxRows.Next() {
			var iname, method, colName, comment string
			var uniq, pri bool
			if idxRows.Scan(&iname, &uniq, &pri, &method, &colName, &comment) != nil {
				continue
			}
			entry, exists := idxMap[iname]
			if !exists {
				entry = &TableIndexStructure{
					Name:    iname,
					Unique:  uniq || pri,
					Primary: pri,
					Method:  strings.ToUpper(method),
					Columns: []string{},
					Comment: comment,
				}
				idxMap[iname] = entry
				idxOrder = append(idxOrder, iname)
			}
			entry.Columns = append(entry.Columns, colName)
		}
		for _, k := range idxOrder {
			resp.Indexes = append(resp.Indexes, *idxMap[k])
		}
	}

	fkRows, err := c.session.DB().QueryContext(ctx, `
		SELECT fk.name, pc.name, rs.name, ro.name, rc.name,
		       COALESCE(fk.update_referential_action_desc, 'NO_ACTION'),
		       COALESCE(fk.delete_referential_action_desc, 'NO_ACTION')
		FROM sys.foreign_keys fk
		JOIN sys.objects o ON o.object_id = fk.parent_object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
		JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
		JOIN sys.objects ro ON ro.object_id = fk.referenced_object_id
		JOIN sys.schemas rs ON rs.schema_id = ro.schema_id
		JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
		WHERE s.name = @p1 AND o.name = @p2
		ORDER BY fk.name ASC, fkc.constraint_column_id ASC`, sch, obj.Name)
	if err == nil {
		defer fkRows.Close()
		var fkOrder []string
		fkMap := make(map[string]*TableForeignKeyStructure)
		for fkRows.Next() {
			var cname, lcol, rsch, rtbl, rcol, upd, del string
			if fkRows.Scan(&cname, &lcol, &rsch, &rtbl, &rcol, &upd, &del) != nil {
				continue
			}
			entry, exists := fkMap[cname]
			if !exists {
				entry = &TableForeignKeyStructure{
					Name:       cname,
					Columns:    []string{},
					RefSchema:  rsch,
					RefTable:   rtbl,
					RefColumns: []string{},
					OnUpdate:   strings.ReplaceAll(strings.TrimSpace(upd), "_", " "),
					OnDelete:   strings.ReplaceAll(strings.TrimSpace(del), "_", " "),
				}
				fkMap[cname] = entry
				fkOrder = append(fkOrder, cname)
			}
			entry.Columns = append(entry.Columns, lcol)
			entry.RefColumns = append(entry.RefColumns, rcol)
		}
		for _, k := range fkOrder {
			resp.ForeignKeys = append(resp.ForeignKeys, *fkMap[k])
		}
	}
	return resp, nil
}

func (c *Catalog) readOracleTableStructure(ctx context.Context, obj ObjectRef) (TableStructureResponse, error) {
	sch := obj.Schema
	if sch == "" {
		sch = c.session.Database()
		if sch == "" {
			sch = c.session.ResolvedCatalog()
		}
	}
	resp := TableStructureResponse{
		Catalog:     "",
		Schema:      sch,
		Table:       obj.Name,
		Columns:     []TableColumnStructure{},
		Indexes:     []TableIndexStructure{},
		ForeignKeys: []TableForeignKeyStructure{},
	}
	eng := c.session.Engine

	// Primary key columns & backing index/constraint names
	pkCols := make(map[string]bool)
	pkIndexNames := make(map[string]bool)
	pkQuery := eng.RebindPlaceholders(`
		SELECT ac.CONSTRAINT_NAME, COALESCE(ac.INDEX_NAME, ac.CONSTRAINT_NAME), cc.COLUMN_NAME
		FROM ALL_CONSTRAINTS ac
		JOIN ALL_CONS_COLUMNS cc ON cc.OWNER = ac.OWNER AND cc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
		WHERE ac.OWNER = ? AND ac.TABLE_NAME = ? AND ac.CONSTRAINT_TYPE = 'P'
		ORDER BY cc.POSITION`)
	if pkRows, err := c.session.DB().QueryContext(ctx, pkQuery, sch, obj.Name); err == nil {
		defer pkRows.Close()
		for pkRows.Next() {
			var conName, idxName, colName sql.NullString
			if pkRows.Scan(&conName, &idxName, &colName) == nil {
				if colName.Valid {
					pkCols[colName.String] = true
				}
				if conName.Valid && conName.String != "" {
					pkIndexNames[conName.String] = true
				}
				if idxName.Valid && idxName.String != "" {
					pkIndexNames[idxName.String] = true
				}
			}
		}
	}

	var colQuery string
	if eng == EngineOracle {
		// Note: DATA_DEFAULT is LONG in Oracle; select it bare without SQL string functions to avoid ORA-00932.
		colQuery = `
			SELECT c.COLUMN_NAME,
			       c.DATA_TYPE || CASE
			           WHEN c.DATA_TYPE IN ('VARCHAR2', 'NVARCHAR2', 'CHAR', 'NCHAR', 'RAW') AND c.CHAR_LENGTH > 0 THEN '(' || c.CHAR_LENGTH || ')'
			           WHEN c.DATA_TYPE = 'NUMBER' AND c.DATA_PRECISION IS NOT NULL THEN '(' || c.DATA_PRECISION || ',' || COALESCE(c.DATA_SCALE, 0) || ')'
			           ELSE ''
			       END,
			       c.NULLABLE,
			       COALESCE(c.IDENTITY_COLUMN, 'NO'),
			       c.DATA_DEFAULT,
			       COALESCE(cm.COMMENTS, '')
			FROM ALL_TAB_COLS c
			LEFT JOIN ALL_COL_COMMENTS cm ON cm.OWNER = c.OWNER AND cm.TABLE_NAME = c.TABLE_NAME AND cm.COLUMN_NAME = c.COLUMN_NAME
			WHERE c.OWNER = :1 AND c.TABLE_NAME = :2 AND COALESCE(c.HIDDEN_COLUMN, 'NO') = 'NO'
			ORDER BY c.COLUMN_ID`
	} else {
		colQuery = `
			SELECT c.COLUMN_NAME,
			       c.DATA_TYPE || CASE
			           WHEN c.DATA_TYPE IN ('VARCHAR', 'VARCHAR2', 'CHAR', 'CHARACTER') AND c.DATA_LENGTH > 0 THEN '(' || c.DATA_LENGTH || ')'
			           WHEN c.DATA_TYPE IN ('NUMBER', 'NUMERIC', 'DECIMAL', 'DEC') AND c.DATA_PRECISION IS NOT NULL THEN '(' || c.DATA_PRECISION || ',' || COALESCE(c.DATA_SCALE, 0) || ')'
			           ELSE ''
			       END,
			       c.NULLABLE,
			       'NO',
			       c.DATA_DEFAULT,
			       COALESCE(cm.COMMENTS, '')
			FROM ALL_TAB_COLUMNS c
			LEFT JOIN ALL_COL_COMMENTS cm ON cm.OWNER = c.OWNER AND cm.TABLE_NAME = c.TABLE_NAME AND cm.COLUMN_NAME = c.COLUMN_NAME
			WHERE c.OWNER = ? AND c.TABLE_NAME = ?
			ORDER BY c.COLUMN_ID`
	}

	colRows, err := c.session.DB().QueryContext(ctx, colQuery, sch, obj.Name)
	if err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	defer colRows.Close()

	for colRows.Next() {
		var name, dtype, nullable, ident, comment string
		var defVal sql.NullString
		if err := colRows.Scan(&name, &dtype, &nullable, &ident, &defVal, &comment); err != nil {
			return TableStructureResponse{}, c.session.WrapError(err)
		}
		var defPtr *string
		if defVal.Valid {
			trimmed := strings.TrimSpace(defVal.String)
			if trimmed != "" {
				defPtr = &trimmed
			}
		}
		resp.Columns = append(resp.Columns, TableColumnStructure{
			Name:            name,
			DataType:        dtype,
			Nullable:        strings.EqualFold(nullable, "Y"),
			IsPrimaryKey:    pkCols[name],
			IsAutoIncrement: strings.EqualFold(ident, "YES"),
			DefaultValue:    defPtr,
			Comment:         comment,
		})
	}
	if err := colRows.Err(); err != nil {
		return TableStructureResponse{}, c.session.WrapError(err)
	}
	if len(resp.Columns) == 0 {
		return TableStructureResponse{}, Reject(ErrQuery)
	}

	idxQuery := eng.RebindPlaceholders(`
		SELECT ai.INDEX_NAME, COALESCE(ai.UNIQUENESS, ''), COALESCE(ai.INDEX_TYPE, 'NORMAL'), aic.COLUMN_NAME
		FROM ALL_INDEXES ai
		JOIN ALL_IND_COLUMNS aic ON aic.INDEX_OWNER = ai.OWNER AND aic.INDEX_NAME = ai.INDEX_NAME
		WHERE ai.TABLE_OWNER = ? AND ai.TABLE_NAME = ?
		ORDER BY ai.INDEX_NAME ASC, aic.COLUMN_POSITION ASC`)
	if idxRows, err := c.session.DB().QueryContext(ctx, idxQuery, sch, obj.Name); err == nil {
		defer idxRows.Close()
		var idxOrder []string
		idxMap := make(map[string]*TableIndexStructure)
		for idxRows.Next() {
			var iname, uniqStr, idxType, colName string
			if idxRows.Scan(&iname, &uniqStr, &idxType, &colName) != nil {
				continue
			}
			entry, exists := idxMap[iname]
			if !exists {
				isPri := pkIndexNames[iname]
				method := strings.ToUpper(strings.TrimSpace(idxType))
				if method == "NORMAL" {
					method = "BTREE"
				}
				entry = &TableIndexStructure{
					Name:    iname,
					Unique:  strings.EqualFold(uniqStr, "UNIQUE") || isPri,
					Primary: isPri,
					Method:  method,
					Columns: []string{},
					Comment: "",
				}
				idxMap[iname] = entry
				idxOrder = append(idxOrder, iname)
			}
			entry.Columns = append(entry.Columns, colName)
		}
		for _, k := range idxOrder {
			resp.Indexes = append(resp.Indexes, *idxMap[k])
		}
	}

	fkQuery := eng.RebindPlaceholders(`
		SELECT ac.CONSTRAINT_NAME,
		       acc.COLUMN_NAME,
		       r_ac.OWNER,
		       r_ac.TABLE_NAME,
		       r_acc.COLUMN_NAME,
		       COALESCE(ac.DELETE_RULE, 'NO ACTION')
		FROM ALL_CONSTRAINTS ac
		JOIN ALL_CONS_COLUMNS acc
		  ON acc.OWNER = ac.OWNER AND acc.CONSTRAINT_NAME = ac.CONSTRAINT_NAME
		JOIN ALL_CONSTRAINTS r_ac
		  ON r_ac.OWNER = ac.R_OWNER AND r_ac.CONSTRAINT_NAME = ac.R_CONSTRAINT_NAME
		JOIN ALL_CONS_COLUMNS r_acc
		  ON r_acc.OWNER = r_ac.OWNER AND r_acc.CONSTRAINT_NAME = r_ac.CONSTRAINT_NAME
		 AND r_acc.POSITION = acc.POSITION
		WHERE ac.OWNER = ? AND ac.TABLE_NAME = ? AND ac.CONSTRAINT_TYPE = 'R'
		ORDER BY ac.CONSTRAINT_NAME ASC, acc.POSITION ASC`)
	if fkRows, err := c.session.DB().QueryContext(ctx, fkQuery, sch, obj.Name); err == nil {
		defer fkRows.Close()
		var fkOrder []string
		fkMap := make(map[string]*TableForeignKeyStructure)
		for fkRows.Next() {
			var cname, lcol, rsch, rtbl, rcol, delRule string
			if fkRows.Scan(&cname, &lcol, &rsch, &rtbl, &rcol, &delRule) != nil {
				continue
			}
			entry, exists := fkMap[cname]
			if !exists {
				entry = &TableForeignKeyStructure{
					Name:       cname,
					Columns:    []string{},
					RefSchema:  rsch,
					RefTable:   rtbl,
					RefColumns: []string{},
					OnUpdate:   "NO ACTION",
					OnDelete:   strings.ToUpper(strings.TrimSpace(delRule)),
				}
				fkMap[cname] = entry
				fkOrder = append(fkOrder, cname)
			}
			entry.Columns = append(entry.Columns, lcol)
			entry.RefColumns = append(entry.RefColumns, rcol)
		}
		for _, k := range fkOrder {
			resp.ForeignKeys = append(resp.ForeignKeys, *fkMap[k])
		}
	}
	return resp, nil
}

func (c *Catalog) ManageIndexOrFK(ctx context.Context, in *WireReader, body *WireWriter) error {
	var req ManageIndexOrFKRequest
	if err := ReadJSONPayload(in, 64*1024, &req); err != nil {
		return err
	}
	execDDL, displayDDL, err := BuildManageIndexOrFKDDL(
		c.session.Engine,
		c.session.Database(),
		c.session.ResolvedCatalog(),
		req,
	)
	if err != nil {
		return err
	}
	if !req.Apply {
		body.WriteText(displayDDL)
		return nil
	}

	qctx, cancel := c.session.QueryContext(ctx, 45)
	defer cancel()
	runner, _ := c.session.ActiveExecQuerier()
	if runner == nil {
		return Reject(ErrLaneClosed)
	}
	if _, err := runner.ExecContext(qctx, execDDL); err != nil {
		return c.session.WrapError(err)
	}
	c.ClearShapeCache()
	body.WriteText(displayDDL)
	return nil
}

func BuildManageIndexOrFKDDL(engine Engine, currentDB, resolvedCatalog string, req ManageIndexOrFKRequest) (execDDL string, displayDDL string, err error) {
	if !validDDLIdentifier(req.Table) {
		return "", "", Reject(ErrInvalid)
	}
	schema := strings.TrimSpace(req.Schema)
	if schema != "" && !validDDLIdentifier(schema) {
		return "", "", Reject(ErrInvalid)
	}
	tableObj := buildObjectRefForEngine(engine, currentDB, resolvedCatalog, schema, req.Table)
	qualifiedTable := engine.QualifiedName(tableObj)

	switch strings.TrimSpace(req.Action) {
	case "createIndex":
		if req.Index == nil || !validDDLIdentifier(req.Index.Name) || len(req.Index.Columns) == 0 || len(req.Index.Columns) > ColMax {
			return "", "", Reject(ErrInvalid)
		}
		quotedCols := make([]string, len(req.Index.Columns))
		for i, col := range req.Index.Columns {
			if !validDDLIdentifier(col) {
				return "", "", Reject(ErrInvalid)
			}
			quotedCols[i] = engine.QuoteIdent(col)
		}
		method := strings.ToUpper(strings.TrimSpace(req.Index.Method))
		idxIdent := engine.QuoteIdent(req.Index.Name)

		var b strings.Builder
		switch engine {
		case EngineMySQL, EngineMariaDB:
			b.WriteString("CREATE ")
			if req.Index.Unique {
				b.WriteString("UNIQUE ")
			} else if method == "FULLTEXT" || method == "SPATIAL" {
				b.WriteString(method)
				b.WriteByte(' ')
			}
			b.WriteString("INDEX ")
			b.WriteString(idxIdent)
			if method == "BTREE" || method == "HASH" {
				b.WriteString(" USING ")
				b.WriteString(method)
			}
			b.WriteString(" ON ")
			b.WriteString(qualifiedTable)
			b.WriteString(" (")
			b.WriteString(strings.Join(quotedCols, ", "))
			b.WriteByte(')')

		case EnginePostgres, EngineKingbase:
			b.WriteString("CREATE ")
			if req.Index.Unique {
				b.WriteString("UNIQUE ")
			}
			b.WriteString("INDEX ")
			b.WriteString(idxIdent)
			b.WriteString(" ON ")
			b.WriteString(qualifiedTable)
			switch method {
			case "BTREE", "HASH", "GIN", "GIST", "BRIN", "SPGIST":
				b.WriteString(" USING ")
				b.WriteString(strings.ToLower(method))
			}
			b.WriteString(" (")
			b.WriteString(strings.Join(quotedCols, ", "))
			b.WriteByte(')')

		case EngineSQLServer:
			b.WriteString("CREATE ")
			if req.Index.Unique {
				b.WriteString("UNIQUE ")
			}
			if method == "CLUSTERED" || method == "NONCLUSTERED" {
				b.WriteString(method)
				b.WriteByte(' ')
			}
			b.WriteString("INDEX ")
			b.WriteString(idxIdent)
			b.WriteString(" ON ")
			b.WriteString(qualifiedTable)
			b.WriteString(" (")
			b.WriteString(strings.Join(quotedCols, ", "))
			b.WriteByte(')')

		case EngineOracle, EngineDM:
			b.WriteString("CREATE ")
			if req.Index.Unique {
				b.WriteString("UNIQUE ")
			} else if method == "BITMAP" {
				b.WriteString("BITMAP ")
			}
			b.WriteString("INDEX ")
			if tableObj.Schema != "" {
				b.WriteString(engine.QuoteIdent(tableObj.Schema))
				b.WriteByte('.')
			}
			b.WriteString(idxIdent)
			b.WriteString(" ON ")
			b.WriteString(qualifiedTable)
			b.WriteString(" (")
			b.WriteString(strings.Join(quotedCols, ", "))
			b.WriteByte(')')

		default:
			return "", "", Reject(ErrInvalid)
		}
		execDDL = b.String()
		return execDDL, execDDL + ";", nil

	case "dropIndex":
		if req.Index == nil || !validDDLIdentifier(req.Index.Name) {
			return "", "", Reject(ErrInvalid)
		}
		idxIdent := engine.QuoteIdent(req.Index.Name)
		switch engine {
		case EngineMySQL, EngineMariaDB, EngineSQLServer:
			execDDL = "DROP INDEX " + idxIdent + " ON " + qualifiedTable
		case EnginePostgres, EngineKingbase, EngineOracle, EngineDM:
			if tableObj.Schema != "" {
				execDDL = "DROP INDEX " + engine.QuoteIdent(tableObj.Schema) + "." + idxIdent
			} else {
				execDDL = "DROP INDEX " + idxIdent
			}
		default:
			return "", "", Reject(ErrInvalid)
		}
		return execDDL, execDDL + ";", nil

	case "createForeignKey":
		fk := req.ForeignKey
		if fk == nil || !validDDLIdentifier(fk.Name) || !validDDLIdentifier(fk.RefTable) ||
			len(fk.Columns) == 0 || len(fk.Columns) > ColMax || len(fk.Columns) != len(fk.RefColumns) {
			return "", "", Reject(ErrInvalid)
		}
		refSchema := strings.TrimSpace(fk.RefSchema)
		if refSchema == "" {
			refSchema = schema
		} else if !validDDLIdentifier(refSchema) {
			return "", "", Reject(ErrInvalid)
		}
		onDelete, err := normalizeReferentialAction(fk.OnDelete)
		if err != nil {
			return "", "", err
		}
		onUpdate, err := normalizeReferentialAction(fk.OnUpdate)
		if err != nil {
			return "", "", err
		}
		if engine == EngineOracle && onUpdate != "" && onUpdate != "NO ACTION" {
			return "", "", RejectSQL(ErrQuery, "", 0, "Oracle does not support ON UPDATE referential actions")
		}

		localCols := make([]string, len(fk.Columns))
		refCols := make([]string, len(fk.RefColumns))
		for i := range fk.Columns {
			if !validDDLIdentifier(fk.Columns[i]) || !validDDLIdentifier(fk.RefColumns[i]) {
				return "", "", Reject(ErrInvalid)
			}
			localCols[i] = engine.QuoteIdent(fk.Columns[i])
			refCols[i] = engine.QuoteIdent(fk.RefColumns[i])
		}
		refObj := buildObjectRefForEngine(engine, currentDB, resolvedCatalog, refSchema, fk.RefTable)
		refQualified := engine.QualifiedName(refObj)

		var b strings.Builder
		b.WriteString("ALTER TABLE ")
		b.WriteString(qualifiedTable)
		b.WriteString(" ADD CONSTRAINT ")
		b.WriteString(engine.QuoteIdent(fk.Name))
		b.WriteString(" FOREIGN KEY (")
		b.WriteString(strings.Join(localCols, ", "))
		b.WriteString(") REFERENCES ")
		b.WriteString(refQualified)
		b.WriteString(" (")
		b.WriteString(strings.Join(refCols, ", "))
		b.WriteByte(')')
		if onDelete != "" && onDelete != "NO ACTION" {
			b.WriteString(" ON DELETE ")
			b.WriteString(onDelete)
		}
		if engine != EngineOracle && onUpdate != "" && onUpdate != "NO ACTION" {
			b.WriteString(" ON UPDATE ")
			b.WriteString(onUpdate)
		}
		execDDL = b.String()
		return execDDL, execDDL + ";", nil

	case "dropForeignKey":
		if req.ForeignKey == nil || !validDDLIdentifier(req.ForeignKey.Name) {
			return "", "", Reject(ErrInvalid)
		}
		fkIdent := engine.QuoteIdent(req.ForeignKey.Name)
		switch engine {
		case EngineMySQL, EngineMariaDB:
			execDDL = "ALTER TABLE " + qualifiedTable + " DROP FOREIGN KEY " + fkIdent
		case EnginePostgres, EngineKingbase, EngineSQLServer, EngineOracle, EngineDM:
			execDDL = "ALTER TABLE " + qualifiedTable + " DROP CONSTRAINT " + fkIdent
		default:
			return "", "", Reject(ErrInvalid)
		}
		return execDDL, execDDL + ";", nil

	default:
		return "", "", Reject(ErrInvalid)
	}
}

func buildObjectRefForEngine(engine Engine, currentDB, resolvedCatalog, schema, table string) ObjectRef {
	schema = strings.TrimSpace(schema)
	table = strings.TrimSpace(table)
	switch engine {
	case EngineMySQL, EngineMariaDB:
		cat := schema
		if cat == "" {
			cat = currentDB
		}
		return ObjectRef{Catalog: cat, Name: table, Type: "BASE TABLE"}
	case EngineSQLServer:
		sch := schema
		if sch == "" {
			sch = "dbo"
		}
		// Avoid 3-part catalog.schema.table inside DDL like CREATE INDEX ON [db].[dbo].[tbl] when db matches currentDB
		return ObjectRef{Schema: sch, Name: table, Type: "BASE TABLE"}
	case EngineOracle, EngineDM:
		sch := schema
		if sch == "" {
			sch = currentDB
			if sch == "" {
				sch = resolvedCatalog
			}
		}
		return ObjectRef{Schema: sch, Name: table, Type: "TABLE"}
	default:
		sch := schema
		if sch == "" {
			sch = "public"
		}
		return ObjectRef{Schema: sch, Name: table, Type: "TABLE"}
	}
}

func validDDLIdentifier(name string) bool {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" || len(name) > 128 {
		return false
	}
	for _, r := range name {
		if unicode.IsControl(r) || r == 0 {
			return false
		}
	}
	return true
}

func normalizeReferentialAction(raw string) (string, error) {
	s := strings.ToUpper(strings.TrimSpace(strings.ReplaceAll(raw, "_", " ")))
	switch s {
	case "", "NO ACTION":
		return "NO ACTION", nil
	case "RESTRICT", "CASCADE", "SET NULL", "SET DEFAULT":
		return s, nil
	default:
		return "", Reject(ErrInvalid)
	}
}
