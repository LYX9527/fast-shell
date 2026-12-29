package sqlplugin

import (
	"context"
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
