package sqlplugin

import (
	"context"
	"database/sql"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

type sqlServerDDLExtras struct {
	defaults     map[string]string
	identities   map[string]string
	pkConstraint string
	uqDefs       []string
	fkDefs       []string
	indexStmts   []string
}

func (c *Catalog) synthesizeSQLServerDDL(ctx context.Context, shape *TableShape) string {
	sch := shape.Object.Schema
	if sch == "" {
		sch = "dbo"
	}
	tbl := shape.Object.Name
	extras := sqlServerDDLExtras{
		defaults:   make(map[string]string),
		identities: make(map[string]string),
	}

	// 1. Default constraints & identity seed/increment
	if dcRows, err := c.session.DB().QueryContext(ctx, `
		SELECT col.name, dc.definition
		FROM sys.default_constraints dc
		JOIN sys.objects o ON o.object_id = dc.parent_object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.columns col ON col.object_id = o.object_id AND col.column_id = dc.parent_column_id
		WHERE s.name = @p1 AND o.name = @p2`, sch, tbl); err == nil {
		defer dcRows.Close()
		for dcRows.Next() {
			var cname, def string
			if dcRows.Scan(&cname, &def) == nil && strings.TrimSpace(def) != "" {
				extras.defaults[cname] = strings.TrimSpace(def)
			}
		}
	}
	if idRows, err := c.session.DB().QueryContext(ctx, `
		SELECT ic.name, CAST(ic.seed_value AS VARCHAR(32)), CAST(ic.increment_value AS VARCHAR(32))
		FROM sys.identity_columns ic
		JOIN sys.objects o ON o.object_id = ic.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		WHERE s.name = @p1 AND o.name = @p2`, sch, tbl); err == nil {
		defer idRows.Close()
		for idRows.Next() {
			var cname, seed, inc sql.NullString
			if idRows.Scan(&cname, &seed, &inc) == nil && cname.Valid {
				sv, iv := "1", "1"
				if seed.Valid && seed.String != "" {
					sv = seed.String
				}
				if inc.Valid && inc.String != "" {
					iv = inc.String
				}
				extras.identities[cname.String] = "IDENTITY(" + sv + "," + iv + ")"
			}
		}
	}

	// 2. Primary key name, unique constraints, and secondary non-primary indexes
	type mssqlIdx struct {
		name      string
		unique    bool
		isPK      bool
		isUQConst bool
		typeDesc  string
		keyCols   []string
		incCols   []string
	}
	if idxRows, err := c.session.DB().QueryContext(ctx, `
		SELECT i.name, i.is_unique, i.is_primary_key, i.is_unique_constraint, COALESCE(i.type_desc, ''),
		       col.name, ic.is_descending_key, ic.is_included_column
		FROM sys.indexes i
		JOIN sys.objects o ON o.object_id = i.object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
		JOIN sys.columns col ON col.object_id = ic.object_id AND col.column_id = ic.column_id
		WHERE s.name = @p1 AND o.name = @p2
		  AND i.type > 0 AND i.name IS NOT NULL AND i.is_hypothetical = 0 AND i.is_disabled = 0
		ORDER BY i.is_primary_key DESC, i.name ASC, ic.is_included_column ASC, ic.key_ordinal ASC, ic.index_column_id ASC`,
		sch, tbl); err == nil {
		defer idxRows.Close()
		var order []string
		byName := make(map[string]*mssqlIdx)
		for idxRows.Next() {
			var iname, typeDesc, colName string
			var isUniq, isPK, isUQ, isDesc, isInc bool
			if idxRows.Scan(&iname, &isUniq, &isPK, &isUQ, &typeDesc, &colName, &isDesc, &isInc) != nil {
				continue
			}
			item, ok := byName[iname]
			if !ok {
				item = &mssqlIdx{
					name:      iname,
					unique:    isUniq,
					isPK:      isPK,
					isUQConst: isUQ,
					typeDesc:  strings.ToUpper(strings.TrimSpace(typeDesc)),
				}
				byName[iname] = item
				order = append(order, iname)
			}
			qcol := shape.Engine.QuoteIdent(colName)
			if isInc {
				item.incCols = append(item.incCols, qcol)
			} else {
				if isDesc {
					qcol += " DESC"
				}
				item.keyCols = append(item.keyCols, qcol)
			}
		}
		for _, iname := range order {
			item := byName[iname]
			if len(item.keyCols) == 0 {
				continue
			}
			if item.isPK {
				extras.pkConstraint = "CONSTRAINT " + shape.Engine.QuoteIdent(item.name) + " PRIMARY KEY (" + strings.Join(item.keyCols, ", ") + ")"
			} else if item.isUQConst {
				extras.uqDefs = append(extras.uqDefs, "CONSTRAINT "+shape.Engine.QuoteIdent(item.name)+" UNIQUE ("+strings.Join(item.keyCols, ", ")+")")
			} else {
				var ib strings.Builder
				ib.WriteString("CREATE ")
				if item.unique {
					ib.WriteString("UNIQUE ")
				}
				if item.typeDesc == "CLUSTERED" || item.typeDesc == "NONCLUSTERED" {
					ib.WriteString(item.typeDesc)
					ib.WriteByte(' ')
				}
				ib.WriteString("INDEX ")
				ib.WriteString(shape.Engine.QuoteIdent(item.name))
				ib.WriteString(" ON ")
				ib.WriteString(shape.Qualified)
				ib.WriteString(" (")
				ib.WriteString(strings.Join(item.keyCols, ", "))
				ib.WriteByte(')')
				if len(item.incCols) > 0 {
					ib.WriteString(" INCLUDE (")
					ib.WriteString(strings.Join(item.incCols, ", "))
					ib.WriteByte(')')
				}
				ib.WriteByte(';')
				extras.indexStmts = append(extras.indexStmts, ib.String())
			}
		}
	}

	// 3. Foreign keys
	type mssqlFK struct {
		name      string
		cols      []string
		refSchema string
		refTable  string
		refCols   []string
		onDelete  string
		onUpdate  string
	}
	if fkRows, err := c.session.DB().QueryContext(ctx, `
		SELECT fk.name, pc.name, rs.name, ro.name, rc.name,
		       COALESCE(fk.delete_referential_action_desc, 'NO_ACTION'),
		       COALESCE(fk.update_referential_action_desc, 'NO_ACTION')
		FROM sys.foreign_keys fk
		JOIN sys.objects o ON o.object_id = fk.parent_object_id
		JOIN sys.schemas s ON s.schema_id = o.schema_id
		JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
		JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
		JOIN sys.objects ro ON ro.object_id = fk.referenced_object_id
		JOIN sys.schemas rs ON rs.schema_id = ro.schema_id
		JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
		WHERE s.name = @p1 AND o.name = @p2
		ORDER BY fk.name ASC, fkc.constraint_column_id ASC`, sch, tbl); err == nil {
		defer fkRows.Close()
		var fkOrder []string
		fks := make(map[string]*mssqlFK)
		for fkRows.Next() {
			var fkName, pCol, rSch, rTbl, rCol, delAct, updAct string
			if fkRows.Scan(&fkName, &pCol, &rSch, &rTbl, &rCol, &delAct, &updAct) != nil {
				continue
			}
			item, ok := fks[fkName]
			if !ok {
				item = &mssqlFK{
					name:      fkName,
					refSchema: rSch,
					refTable:  rTbl,
					onDelete:  strings.ReplaceAll(strings.TrimSpace(delAct), "_", " "),
					onUpdate:  strings.ReplaceAll(strings.TrimSpace(updAct), "_", " "),
				}
				fks[fkName] = item
				fkOrder = append(fkOrder, fkName)
			}
			item.cols = append(item.cols, shape.Engine.QuoteIdent(pCol))
			item.refCols = append(item.refCols, shape.Engine.QuoteIdent(rCol))
		}
		for _, name := range fkOrder {
			fk := fks[name]
			if len(fk.cols) == 0 || len(fk.cols) != len(fk.refCols) {
				continue
			}
			refQual := shape.Engine.QuoteIdent(fk.refTable)
			if fk.refSchema != "" {
				refQual = shape.Engine.QuoteIdent(fk.refSchema) + "." + refQual
			}
			var fb strings.Builder
			fb.WriteString("CONSTRAINT ")
			fb.WriteString(shape.Engine.QuoteIdent(fk.name))
			fb.WriteString(" FOREIGN KEY (")
			fb.WriteString(strings.Join(fk.cols, ", "))
			fb.WriteString(") REFERENCES ")
			fb.WriteString(refQual)
			fb.WriteString(" (")
			fb.WriteString(strings.Join(fk.refCols, ", "))
			fb.WriteByte(')')
			if fk.onDelete != "" && fk.onDelete != "NO ACTION" {
				fb.WriteString(" ON DELETE ")
				fb.WriteString(fk.onDelete)
			}
			if fk.onUpdate != "" && fk.onUpdate != "NO ACTION" {
				fb.WriteString(" ON UPDATE ")
				fb.WriteString(fk.onUpdate)
			}
			extras.fkDefs = append(extras.fkDefs, fb.String())
		}
	}

	return synthesizeShapeDDLWithExtras(shape, &extras)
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

func (c *Catalog) queryRunner() (ExecQuerier, error) {
	runner, _ := c.session.ActiveExecQuerier()
	if runner == nil {
		return nil, Reject(ErrLaneClosed)
	}
	return runner, nil
}

func (c *Catalog) inspectPostgres(ctx context.Context, obj ObjectRef) (TableDetails, error) {
	runner, rErr := c.queryRunner()
	if rErr != nil {
		return TableDetails{}, rErr
	}
	rows, err := runner.QueryContext(ctx, `
		SELECT c.oid::text, c.relkind::text, c.relpersistence::text, c.relhasrules, c.relhassubclass,
		       a.attname, a.attnum, tn.nspname, t.typname, t.typtype::text, t.typcategory::text,
		       pg_catalog.format_type(a.atttypid, a.atttypmod),
		       a.atttypid::text, a.atttypmod, a.attcollation::text,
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
			oid, relkind, relpers, attname, typns, typname, typtype, typcat, fmtType, typid, attcoll, attgen, attident, defMD5 string
			hasRules, hasSub, notNull, indImm, restricted, seqDef                                                              bool
			attnum, typmod, pkSeq                                                                                              int
		)
		if err := rows.Scan(&oid, &relkind, &relpers, &hasRules, &hasSub, &attname, &attnum,
			&typns, &typname, &typtype, &typcat, &fmtType, &typid, &typmod, &attcoll, &notNull, &attgen, &attident,
			&pkSeq, &indImm, &defMD5, &restricted, &seqDef); err != nil {
			return TableDetails{}, c.session.WrapError(err)
		}
		identity = oid + ":" + relkind + ":" + relpers
		editCapable = IsBaseTable(obj) && strings.TrimSpace(relkind) == "r" && strings.TrimSpace(relpers) != "t" && !hasRules && !hasSub
		vt, pgCast := classifyPostgresColumnType(typns, typname, typtype, typcat, fmtType)
		g := strings.TrimSpace(attgen)
		idCol := strings.TrimSpace(attident)
		mutationRestricted = restricted
		err := appendCheckedColumn(&cols, Column{
			Name:               attname,
			Position:           attnum,
			Type:               vt,
			RawType:            strings.ToLower(typname),
			PGCastType:         pgCast,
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

func classifyPostgresColumnType(typns, typname, typtype, typcat, fmtType string) (ValueType, string) {
	lower := strings.ToLower(strings.TrimSpace(typname))
	if lower == "bytea" || lower == "_bytea" {
		return ValUnknown, ""
	}
	if typns == "pg_catalog" || typns == "sys_catalog" {
		if vt := postgresValueType(lower); vt != ValUnknown {
			return vt, ""
		}
	}
	tt := strings.ToLower(strings.TrimSpace(typtype))
	tc := strings.ToUpper(strings.TrimSpace(typcat))
	castTarget := strings.TrimSpace(fmtType)
	if castTarget == "" && typns != "" && typname != "" {
		castTarget = `"` + strings.ReplaceAll(typns, `"`, `""`) + `"."` + strings.ReplaceAll(typname, `"`, `""`) + `"`
	}
	// PG custom ENUMs ('e'), arrays (typcategory 'A' or leading '_'), domains ('d'),
	// ranges/multiranges ('r'/'m'), composites ('c'), and text-castable base types ('b' excluding pseudo 'p').
	if tt == "e" || tt == "d" || tt == "r" || tt == "m" || tt == "c" || tc == "A" || strings.HasPrefix(lower, "_") {
		if castTarget != "" {
			return ValText, castTarget
		}
		return ValText, ""
	}
	if tt == "b" && castTarget != "" {
		return ValText, castTarget
	}
	return ValUnknown, ""
}

func postgresValueType(name string) ValueType {
	switch strings.ToLower(name) {
	case "text", "varchar", "bpchar", "name", "char":
		return ValText
	case "json", "jsonb":
		return ValMySQLJSON
	case "int2", "int4", "int8", "oid":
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
	runner, rErr := c.queryRunner()
	if rErr != nil {
		return TableDetails{}, rErr
	}
	cat := obj.Catalog
	if cat == "" {
		cat = c.session.Database()
	}
	rows, err := runner.QueryContext(ctx, `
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
		vt := mysqlValueType(c.session.Engine, dataType, colType)
		intBits := IntegerBits(dataType)
		unsigned := strings.Contains(strings.ToLower(colType), "unsigned")
		switch strings.ToLower(dataType) {
		case "bit":
			intBits = mysqlBitWidth(colType)
			unsigned = true
		case "year":
			intBits = 16
			unsigned = true
		}
		err := appendCheckedColumn(&cols, Column{
			Name:                  name,
			Position:              pos,
			Type:                  vt,
			RawType:               strings.ToLower(dataType),
			IntegerBits:           intBits,
			Unsigned:              unsigned,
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
		idxRows, err := runner.QueryContext(ctx, `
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

func mysqlBitWidth(colType string) int {
	s := strings.ToLower(strings.TrimSpace(colType))
	if strings.HasPrefix(s, "bit(") && strings.HasSuffix(s, ")") {
		if n, err := strconv.Atoi(strings.TrimSpace(s[4 : len(s)-1])); err == nil && n >= 1 && n <= 64 {
			return n
		}
	}
	return 64
}

func mysqlValueType(engine Engine, dataType, colType string) ValueType {
	switch strings.ToLower(dataType) {
	case "char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set":
		return ValText
	case "json":
		if engine == EngineMySQL {
			return ValMySQLJSON
		}
		return ValText
	case "tinyint", "bool", "boolean":
		if strings.EqualFold(colType, "tinyint(1)") || strings.EqualFold(dataType, "bool") || strings.EqualFold(dataType, "boolean") {
			return ValTinyIntBool
		}
		return ValInteger
	case "smallint", "mediumint", "int", "integer", "bigint", "year":
		return ValInteger
	case "bit":
		return ValBit
	case "decimal", "numeric", "dec", "fixed":
		return ValDecimal
	case "float":
		return ValReal
	case "double", "real":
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
	runner, rErr := c.queryRunner()
	if rErr != nil {
		return false
	}
	qctx, cancel := c.session.QueryContext(ctx, 5)
	defer cancel()
	for i, col := range shape.Columns {
		if col.Position != i+1 {
			return false
		}
	}
	var quoted int
	if err := runner.QueryRowContext(qctx, "SELECT @@session.sql_quote_show_create").Scan(&quoted); err != nil || quoted == 0 {
		return false
	}
	rows, err := runner.QueryContext(qctx, "SHOW CREATE TABLE "+shape.Qualified)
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
	runner, rErr := c.queryRunner()
	if rErr != nil {
		return TableDetails{}, rErr
	}
	rows, err := runner.QueryContext(ctx, `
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
	runner, rErr := c.queryRunner()
	if rErr != nil {
		return TableDetails{}, rErr
	}
	var (
		rows *sql.Rows
		err  error
	)
	if c.session.Engine == EngineOracle {
		rows, err = runner.QueryContext(ctx, `
			SELECT c.COLUMN_NAME, c.COLUMN_ID, c.DATA_TYPE, c.DATA_PRECISION, c.DATA_SCALE, c.CHAR_LENGTH,
			       c.NULLABLE, COALESCE(c.VIRTUAL_COLUMN, 'NO'), COALESCE(c.IDENTITY_COLUMN, 'NO'),
			       CASE WHEN c.DATA_DEFAULT IS NOT NULL THEN 'default' ELSE '' END
			FROM ALL_TAB_COLS c
			WHERE c.OWNER = :1 AND c.TABLE_NAME = :2 AND COALESCE(c.HIDDEN_COLUMN, 'NO') = 'NO'
			ORDER BY c.COLUMN_ID`, obj.Schema, obj.Name)
	} else {
		rows, err = runner.QueryContext(ctx, `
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
