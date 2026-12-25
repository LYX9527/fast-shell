package sqlplugin

import (
	"context"
	"crypto/x509"
	"fmt"
	"sort"
	"strings"
	"time"
)

type DiffTargetConn struct {
	Dialect       string `json:"dialect"`
	Host          string `json:"host"`
	Port          uint16 `json:"port"`
	User          string `json:"user"`
	Password      string `json:"password"`
	Database      string `json:"database"`
	TLSMode       uint8  `json:"tlsMode"`
	CAPEM         string `json:"caPem,omitempty"`
	TLSServerName string `json:"tlsServerName,omitempty"`
	Socks5Proxy   string `json:"socks5Proxy,omitempty"`
}

type DiffSchemasRequest struct {
	SourceDatabase string          `json:"sourceDatabase"`
	SourceSchema   string          `json:"sourceSchema"`
	TargetConn     *DiffTargetConn `json:"targetConn,omitempty"`
	TargetDatabase string          `json:"targetDatabase"`
	TargetSchema   string          `json:"targetSchema"`
}

type ColumnDiffItem struct {
	Name           string  `json:"name"`
	SourceType     string  `json:"sourceType"`
	TargetType     string  `json:"targetType"`
	SourceNullable bool    `json:"sourceNullable"`
	TargetNullable bool    `json:"targetNullable"`
	SourceDefault  *string `json:"sourceDefault"`
	TargetDefault  *string `json:"targetDefault"`
}

type IndexDiffItem struct {
	Name   string              `json:"name"`
	Source TableIndexStructure `json:"source"`
	Target TableIndexStructure `json:"target"`
}

type ForeignKeyDiffItem struct {
	Name   string                   `json:"name"`
	Source TableForeignKeyStructure `json:"source"`
	Target TableForeignKeyStructure `json:"target"`
}

type ModifiedTableDiff struct {
	Table               string                     `json:"table"`
	AddedColumns        []TableColumnStructure     `json:"addedColumns"`
	RemovedColumns      []TableColumnStructure     `json:"removedColumns"`
	ModifiedColumns     []ColumnDiffItem           `json:"modifiedColumns"`
	AddedIndexes        []TableIndexStructure      `json:"addedIndexes"`
	RemovedIndexes      []TableIndexStructure      `json:"removedIndexes"`
	ModifiedIndexes     []IndexDiffItem            `json:"modifiedIndexes"`
	AddedForeignKeys    []TableForeignKeyStructure `json:"addedForeignKeys"`
	RemovedForeignKeys  []TableForeignKeyStructure `json:"removedForeignKeys"`
	ModifiedForeignKeys []ForeignKeyDiffItem       `json:"modifiedForeignKeys"`
}

type DiffSchemasResponse struct {
	SourceDialect  string              `json:"sourceDialect"`
	TargetDialect  string              `json:"targetDialect"`
	OnlyInSource   []string            `json:"onlyInSource"`
	OnlyInTarget   []string            `json:"onlyInTarget"`
	ModifiedTables []ModifiedTableDiff `json:"modifiedTables"`
	ForwardSQL     string              `json:"forwardSql"`
	RollbackSQL    string              `json:"rollbackSql"`
}

type introspectedTable struct {
	Object    ObjectRef
	Structure TableStructureResponse
	DDL       string
}

func parseFlexibleEngine(raw string, fallback Engine) (Engine, error) {
	s := strings.ToUpper(strings.TrimSpace(raw))
	if s == "" {
		return fallback, nil
	}
	switch s {
	case "POSTGRESQL", "PG":
		return EnginePostgres, nil
	case "MSSQL", "SQL_SERVER":
		return EngineSQLServer, nil
	case "DAMENG":
		return EngineDM, nil
	}
	if eng, ok := ParseEngine(s); ok {
		return eng, nil
	}
	return "", Reject(ErrInvalid)
}

func handleDiffSchemas(ctx context.Context, sourceSession *Session, sourceCatalog *Catalog, in *WireReader, body *WireWriter) error {
	var req DiffSchemasRequest
	if err := ReadJSONPayload(in, 256*1024, &req); err != nil {
		return err
	}

	targetSession := sourceSession
	targetCatalog := sourceCatalog
	var closeTarget func()

	if req.TargetConn != nil && strings.TrimSpace(req.TargetConn.Host) != "" {
		tc := req.TargetConn
		targetEngine, err := parseFlexibleEngine(tc.Dialect, sourceSession.Engine)
		if err != nil {
			return err
		}
		tlsMode := tc.TLSMode
		if tlsMode == 0 {
			if tc.Host == "127.0.0.1" || tc.Host == "::1" || strings.TrimSpace(tc.Socks5Proxy) != "" {
				tlsMode = TLSLoopbackPlain
			} else {
				tlsMode = TLSAutomatic
			}
		}
		var caCert *x509.Certificate
		if strings.TrimSpace(tc.CAPEM) != "" {
			parsedCA, err := parsePEMCACert(tc.CAPEM)
			if err != nil {
				return err
			}
			caCert = parsedCA
			if tc.TLSMode == 0 {
				tlsMode = TLSVerify
			}
		}
		targetDB := strings.TrimSpace(req.TargetDatabase)
		if targetDB == "" {
			targetDB = strings.TrimSpace(tc.Database)
		}
		ts := NewSession(targetEngine)
		if err := ts.Connect(ctx, ConnParams{
			Engine:        targetEngine,
			Host:          strings.TrimSpace(tc.Host),
			Port:          tc.Port,
			Database:      targetDB,
			User:          tc.User,
			Password:      tc.Password,
			TLSMode:       tlsMode,
			CustomCA:      caCert,
			TLSServerName: strings.TrimSpace(tc.TLSServerName),
			Socks5Proxy:   strings.TrimSpace(tc.Socks5Proxy),
		}); err != nil {
			return err
		}
		targetSession = ts
		targetCatalog = NewCatalog(ts, &RetainedMemory{})
		closeTarget = func() {
			targetCatalog.Clear()
			ts.Close()
		}
	}
	if closeTarget != nil {
		defer closeTarget()
	}

	dctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()

	srcTables, err := introspectSchemaTables(dctx, sourceSession, sourceCatalog, req.SourceDatabase, req.SourceSchema)
	if err != nil {
		return err
	}
	tgtDB := req.TargetDatabase
	if tgtDB == "" && req.TargetConn != nil {
		tgtDB = req.TargetConn.Database
	}
	tgtTables, err := introspectSchemaTables(dctx, targetSession, targetCatalog, tgtDB, req.TargetSchema)
	if err != nil {
		return err
	}

	resp := ComputeSchemaDiffAndMigrationSQL(
		sourceSession.Engine,
		targetSession.Engine,
		resolveEffectiveSchemaForDDL(targetSession, tgtDB, req.TargetSchema),
		srcTables,
		tgtTables,
	)
	return WriteJSONText(body, resp)
}

func resolveEffectiveSchemaForDDL(session *Session, database, schema string) string {
	sch := strings.TrimSpace(schema)
	db := strings.TrimSpace(database)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		if db != "" {
			return db
		}
		if sch != "" {
			return sch
		}
		return session.Database()
	case EngineSQLServer:
		if sch != "" {
			return sch
		}
		return "dbo"
	case EngineOracle, EngineDM:
		if sch != "" {
			return sch
		}
		if db != "" {
			return db
		}
		if session.Database() != "" {
			return session.Database()
		}
		return session.ResolvedCatalog()
	default:
		if sch != "" {
			return sch
		}
		return "public"
	}
}

func introspectSchemaTables(
	ctx context.Context,
	session *Session,
	catalog *Catalog,
	database string,
	schema string,
) (map[string]introspectedTable, error) {
	objs, err := listBaseTablesInScope(ctx, session, database, schema)
	if err != nil {
		return nil, err
	}
	out := make(map[string]introspectedTable, len(objs))
	for _, obj := range objs {
		if ctx.Err() != nil {
			return nil, session.WrapError(ctx.Err())
		}
		st, err := readTableStructureForObject(ctx, catalog, obj)
		if err != nil {
			return nil, err
		}
		out[obj.Name] = introspectedTable{
			Object:    obj,
			Structure: st,
		}
	}

	// Fetch exact CREATE TABLE DDLs for all discovered tables (bounded cleanly by context)
	for name, entry := range out {
		tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		if ddl, _, err := catalog.readDDL(tctx, entry.Object); err == nil && strings.TrimSpace(ddl) != "" {
			entry.DDL = strings.TrimSpace(ddl)
			out[name] = entry
		}
		cancel()
	}
	return out, nil
}

func readTableStructureForObject(ctx context.Context, catalog *Catalog, obj ObjectRef) (TableStructureResponse, error) {
	switch catalog.session.Engine {
	case EngineMySQL, EngineMariaDB:
		return catalog.readMySQLTableStructure(ctx, obj)
	case EnginePostgres, EngineKingbase:
		return catalog.readPostgresTableStructure(ctx, obj)
	case EngineSQLServer:
		return catalog.readSQLServerTableStructure(ctx, obj)
	case EngineOracle, EngineDM:
		return catalog.readOracleTableStructure(ctx, obj)
	default:
		return TableStructureResponse{}, Reject(ErrInvalid)
	}
}

// ComputeSchemaDiffAndMigrationSQL computes structural differences between Source and Target
// schemas and generates dependency-ordered forwardSql (Target -> Source) and rollbackSql (Source -> Target).
func ComputeSchemaDiffAndMigrationSQL(
	sourceEngine Engine,
	targetEngine Engine,
	targetSchema string,
	srcTables map[string]introspectedTable,
	tgtTables map[string]introspectedTable,
) DiffSchemasResponse {
	// Match table names case-sensitively with deterministic sorted order
	allNamesSet := make(map[string]bool, len(srcTables)+len(tgtTables))
	for k := range srcTables {
		allNamesSet[k] = true
	}
	for k := range tgtTables {
		allNamesSet[k] = true
	}
	allNames := make([]string, 0, len(allNamesSet))
	for k := range allNamesSet {
		allNames = append(allNames, k)
	}
	sort.Strings(allNames)

	onlyInSource := []string{}
	onlyInTarget := []string{}
	modifiedTables := []ModifiedTableDiff{}

	for _, tblName := range allNames {
		src, inSrc := srcTables[tblName]
		tgt, inTgt := tgtTables[tblName]
		if inSrc && !inTgt {
			onlyInSource = append(onlyInSource, tblName)
			continue
		}
		if !inSrc && inTgt {
			onlyInTarget = append(onlyInTarget, tblName)
			continue
		}
		if diff, changed := diffSingleTable(tblName, src.Structure, tgt.Structure); changed {
			modifiedTables = append(modifiedTables, diff)
		}
	}

	forwardSQL := buildMigrationScript(
		targetEngine,
		targetSchema,
		"Forward Migration (Sync Target -> Source)",
		onlyInSource,
		onlyInTarget,
		srcTables,
		tgtTables,
		modifiedTables,
		false,
	)
	rollbackSQL := buildMigrationScript(
		targetEngine,
		targetSchema,
		"Rollback Migration (Restore Target)",
		onlyInTarget,
		onlyInSource,
		tgtTables,
		srcTables,
		modifiedTables,
		true,
	)

	return DiffSchemasResponse{
		SourceDialect:  string(sourceEngine),
		TargetDialect:  string(targetEngine),
		OnlyInSource:   onlyInSource,
		OnlyInTarget:   onlyInTarget,
		ModifiedTables: modifiedTables,
		ForwardSQL:     forwardSQL,
		RollbackSQL:    rollbackSQL,
	}
}

func diffSingleTable(tableName string, src, tgt TableStructureResponse) (ModifiedTableDiff, bool) {
	diff := ModifiedTableDiff{
		Table:               tableName,
		AddedColumns:        []TableColumnStructure{},
		RemovedColumns:      []TableColumnStructure{},
		ModifiedColumns:     []ColumnDiffItem{},
		AddedIndexes:        []TableIndexStructure{},
		RemovedIndexes:      []TableIndexStructure{},
		ModifiedIndexes:     []IndexDiffItem{},
		AddedForeignKeys:    []TableForeignKeyStructure{},
		RemovedForeignKeys:  []TableForeignKeyStructure{},
		ModifiedForeignKeys: []ForeignKeyDiffItem{},
	}

	// 1. Columns
	tgtColMap := make(map[string]TableColumnStructure, len(tgt.Columns))
	for _, c := range tgt.Columns {
		tgtColMap[strings.ToLower(c.Name)] = c
	}
	srcColSeen := make(map[string]bool, len(src.Columns))
	for _, sc := range src.Columns {
		key := strings.ToLower(sc.Name)
		srcColSeen[key] = true
		tc, exists := tgtColMap[key]
		if !exists {
			diff.AddedColumns = append(diff.AddedColumns, sc)
			continue
		}
		if !columnsStructurallyEqual(sc, tc) {
			diff.ModifiedColumns = append(diff.ModifiedColumns, ColumnDiffItem{
				Name:           sc.Name,
				SourceType:     sc.DataType,
				TargetType:     tc.DataType,
				SourceNullable: sc.Nullable,
				TargetNullable: tc.Nullable,
				SourceDefault:  sc.DefaultValue,
				TargetDefault:  tc.DefaultValue,
			})
		}
	}
	for _, tc := range tgt.Columns {
		if !srcColSeen[strings.ToLower(tc.Name)] {
			diff.RemovedColumns = append(diff.RemovedColumns, tc)
		}
	}

	// 2. Non-primary Indexes
	tgtIdxMap := make(map[string]TableIndexStructure)
	for _, ix := range tgt.Indexes {
		if ix.Primary {
			continue
		}
		tgtIdxMap[strings.ToLower(ix.Name)] = ix
	}
	srcIdxSeen := make(map[string]bool)
	for _, six := range src.Indexes {
		if six.Primary {
			continue
		}
		key := strings.ToLower(six.Name)
		srcIdxSeen[key] = true
		tix, exists := tgtIdxMap[key]
		if !exists {
			diff.AddedIndexes = append(diff.AddedIndexes, six)
			continue
		}
		if !indexesStructurallyEqual(six, tix) {
			diff.ModifiedIndexes = append(diff.ModifiedIndexes, IndexDiffItem{
				Name:   six.Name,
				Source: six,
				Target: tix,
			})
		}
	}
	for _, tix := range tgt.Indexes {
		if tix.Primary {
			continue
		}
		if !srcIdxSeen[strings.ToLower(tix.Name)] {
			diff.RemovedIndexes = append(diff.RemovedIndexes, tix)
		}
	}

	// 3. Foreign Keys
	tgtFKMap := make(map[string]TableForeignKeyStructure)
	for _, fk := range tgt.ForeignKeys {
		tgtFKMap[strings.ToLower(fk.Name)] = fk
	}
	srcFKSeen := make(map[string]bool)
	for _, sfk := range src.ForeignKeys {
		key := strings.ToLower(sfk.Name)
		srcFKSeen[key] = true
		tfk, exists := tgtFKMap[key]
		if !exists {
			diff.AddedForeignKeys = append(diff.AddedForeignKeys, sfk)
			continue
		}
		if !fksStructurallyEqual(sfk, tfk) {
			diff.ModifiedForeignKeys = append(diff.ModifiedForeignKeys, ForeignKeyDiffItem{
				Name:   sfk.Name,
				Source: sfk,
				Target: tfk,
			})
		}
	}
	for _, tfk := range tgt.ForeignKeys {
		if !srcFKSeen[strings.ToLower(tfk.Name)] {
			diff.RemovedForeignKeys = append(diff.RemovedForeignKeys, tfk)
		}
	}

	changed := len(diff.AddedColumns) > 0 || len(diff.RemovedColumns) > 0 || len(diff.ModifiedColumns) > 0 ||
		len(diff.AddedIndexes) > 0 || len(diff.RemovedIndexes) > 0 || len(diff.ModifiedIndexes) > 0 ||
		len(diff.AddedForeignKeys) > 0 || len(diff.RemovedForeignKeys) > 0 || len(diff.ModifiedForeignKeys) > 0
	return diff, changed
}

func columnsStructurallyEqual(a, b TableColumnStructure) bool {
	if !strings.EqualFold(strings.TrimSpace(a.DataType), strings.TrimSpace(b.DataType)) {
		return false
	}
	if a.Nullable != b.Nullable || a.IsAutoIncrement != b.IsAutoIncrement {
		return false
	}
	da, db := "", ""
	if a.DefaultValue != nil {
		da = strings.TrimSpace(*a.DefaultValue)
	}
	if b.DefaultValue != nil {
		db = strings.TrimSpace(*b.DefaultValue)
	}
	return da == db
}

func indexesStructurallyEqual(a, b TableIndexStructure) bool {
	if a.Unique != b.Unique || len(a.Columns) != len(b.Columns) {
		return false
	}
	for i := range a.Columns {
		if !strings.EqualFold(a.Columns[i], b.Columns[i]) {
			return false
		}
	}
	return true
}

func fksStructurallyEqual(a, b TableForeignKeyStructure) bool {
	if !strings.EqualFold(a.RefTable, b.RefTable) ||
		!strings.EqualFold(a.OnUpdate, b.OnUpdate) ||
		!strings.EqualFold(a.OnDelete, b.OnDelete) ||
		len(a.Columns) != len(b.Columns) ||
		len(a.RefColumns) != len(b.RefColumns) {
		return false
	}
	for i := range a.Columns {
		if !strings.EqualFold(a.Columns[i], b.Columns[i]) {
			return false
		}
	}
	for i := range a.RefColumns {
		if !strings.EqualFold(a.RefColumns[i], b.RefColumns[i]) {
			return false
		}
	}
	return true
}

func buildMigrationScript(
	engine Engine,
	targetSchema string,
	banner string,
	tablesToCreate []string,
	tablesToDrop []string,
	createCatalog map[string]introspectedTable,
	existingCatalog map[string]introspectedTable,
	modified []ModifiedTableDiff,
	invertModified bool,
) string {
	var dropFKStmts []string
	var dropIdxStmts []string
	var createTableStmts []string
	var alterColStmts []string
	var createIdxStmts []string
	var dropTableStmts []string
	var createFKStmts []string

	qualTable := func(tbl string) string {
		obj := buildObjectRefForEngine(engine, targetSchema, targetSchema, targetSchema, tbl)
		return engine.QualifiedName(obj)
	}

	// 1. Create missing tables
	for _, tbl := range tablesToCreate {
		entry := createCatalog[tbl]
		ddl := strings.TrimSpace(entry.DDL)
		if ddl == "" {
			ddl = synthesizeCreateTableFromStructure(engine, qualTable(tbl), entry.Structure)
		}
		if !strings.HasSuffix(ddl, ";") {
			ddl += ";"
		}
		createTableStmts = append(createTableStmts, ddl)
	}

	// 2. Modified tables (ordered: drop FKs -> drop indexes -> alter columns -> create indexes -> create FKs)
	for _, mt := range modified {
		qt := qualTable(mt.Table)

		addedCols := mt.AddedColumns
		removedCols := mt.RemovedColumns
		addedIdxs := mt.AddedIndexes
		removedIdxs := mt.RemovedIndexes
		addedFKs := mt.AddedForeignKeys
		removedFKs := mt.RemovedForeignKeys
		if invertModified {
			addedCols, removedCols = removedCols, addedCols
			addedIdxs, removedIdxs = removedIdxs, addedIdxs
			addedFKs, removedFKs = removedFKs, addedFKs
		}

		// Drop removed + modified FKs
		for _, fk := range removedFKs {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema:     targetSchema,
				Table:      mt.Table,
				Action:     "dropForeignKey",
				ForeignKey: &ManageForeignKeySpec{Name: fk.Name},
			}); err == nil {
				dropFKStmts = append(dropFKStmts, disp)
			}
		}
		for _, mfk := range mt.ModifiedForeignKeys {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema:     targetSchema,
				Table:      mt.Table,
				Action:     "dropForeignKey",
				ForeignKey: &ManageForeignKeySpec{Name: mfk.Name},
			}); err == nil {
				dropFKStmts = append(dropFKStmts, disp)
			}
		}

		// Drop removed + modified Indexes
		for _, ix := range removedIdxs {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "dropIndex",
				Index:  &ManageIndexSpec{Name: ix.Name},
			}); err == nil {
				dropIdxStmts = append(dropIdxStmts, disp)
			}
		}
		for _, mix := range mt.ModifiedIndexes {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "dropIndex",
				Index:  &ManageIndexSpec{Name: mix.Name},
			}); err == nil {
				dropIdxStmts = append(dropIdxStmts, disp)
			}
		}

		// Add columns
		for _, col := range addedCols {
			alterColStmts = append(alterColStmts, buildAddColumnDDL(engine, qt, col))
		}

		// Modify columns
		for _, mc := range mt.ModifiedColumns {
			desiredType := mc.SourceType
			desiredNullable := mc.SourceNullable
			desiredDefault := mc.SourceDefault
			prevNullable := mc.TargetNullable
			if invertModified {
				desiredType = mc.TargetType
				desiredNullable = mc.TargetNullable
				desiredDefault = mc.TargetDefault
				prevNullable = mc.SourceNullable
			}
			alterColStmts = append(alterColStmts, buildModifyColumnDDLs(engine, qt, mc.Name, desiredType, desiredNullable, prevNullable, desiredDefault)...)
		}

		// Drop columns
		for _, col := range removedCols {
			alterColStmts = append(alterColStmts, fmt.Sprintf("ALTER TABLE %s DROP COLUMN %s;", qt, engine.QuoteIdent(col.Name)))
		}

		// Create added + modified Indexes
		for _, ix := range addedIdxs {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "createIndex",
				Index: &ManageIndexSpec{
					Name:    ix.Name,
					Unique:  ix.Unique,
					Method:  ix.Method,
					Columns: ix.Columns,
				},
			}); err == nil {
				createIdxStmts = append(createIdxStmts, disp)
			}
		}
		for _, mix := range mt.ModifiedIndexes {
			desired := mix.Source
			if invertModified {
				desired = mix.Target
			}
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "createIndex",
				Index: &ManageIndexSpec{
					Name:    desired.Name,
					Unique:  desired.Unique,
					Method:  desired.Method,
					Columns: desired.Columns,
				},
			}); err == nil {
				createIdxStmts = append(createIdxStmts, disp)
			}
		}

		// Create added + modified FKs
		for _, fk := range addedFKs {
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "createForeignKey",
				ForeignKey: &ManageForeignKeySpec{
					Name:       fk.Name,
					Columns:    fk.Columns,
					RefSchema:  targetSchema,
					RefTable:   fk.RefTable,
					RefColumns: fk.RefColumns,
					OnUpdate:   fk.OnUpdate,
					OnDelete:   fk.OnDelete,
				},
			}); err == nil {
				createFKStmts = append(createFKStmts, disp)
			}
		}
		for _, mfk := range mt.ModifiedForeignKeys {
			desired := mfk.Source
			if invertModified {
				desired = mfk.Target
			}
			if _, disp, err := BuildManageIndexOrFKDDL(engine, targetSchema, targetSchema, ManageIndexOrFKRequest{
				Schema: targetSchema,
				Table:  mt.Table,
				Action: "createForeignKey",
				ForeignKey: &ManageForeignKeySpec{
					Name:       desired.Name,
					Columns:    desired.Columns,
					RefSchema:  targetSchema,
					RefTable:   desired.RefTable,
					RefColumns: desired.RefColumns,
					OnUpdate:   desired.OnUpdate,
					OnDelete:   desired.OnDelete,
				},
			}); err == nil {
				createFKStmts = append(createFKStmts, disp)
			}
		}
	}

	// 3. Drop extra tables
	_ = existingCatalog
	for _, tbl := range tablesToDrop {
		dropTableStmts = append(dropTableStmts, buildDialectDropTableSQL(engine, qualTable(tbl)))
	}

	var sections []string
	for _, group := range [][]string{
		dropFKStmts,
		dropIdxStmts,
		createTableStmts,
		alterColStmts,
		createIdxStmts,
		dropTableStmts,
		createFKStmts,
	} {
		if len(group) > 0 {
			sections = append(sections, strings.Join(group, "\n"))
		}
	}
	if len(sections) == 0 {
		return "-- " + banner + "\n-- Schemas are identical; no DDL changes required.\n"
	}
	return "-- " + banner + "\n\n" + strings.Join(sections, "\n\n") + "\n"
}

func synthesizeCreateTableFromStructure(engine Engine, qualified string, st TableStructureResponse) string {
	var lines []string
	var pkCols []string
	for _, c := range st.Columns {
		def := "  " + engine.QuoteIdent(c.Name) + " " + c.DataType
		if c.DefaultValue != nil && strings.TrimSpace(*c.DefaultValue) != "" {
			def += " DEFAULT " + formatColumnDefaultExpr(engine, *c.DefaultValue, c.DataType)
		}
		if !c.Nullable {
			def += " NOT NULL"
		}
		if c.IsAutoIncrement && engine.IsMySQLFamily() {
			def += " AUTO_INCREMENT"
		}
		lines = append(lines, def)
		if c.IsPrimaryKey {
			pkCols = append(pkCols, engine.QuoteIdent(c.Name))
		}
	}
	if len(pkCols) > 0 {
		lines = append(lines, "  PRIMARY KEY ("+strings.Join(pkCols, ", ")+")")
	}
	return "CREATE TABLE " + qualified + " (\n" + strings.Join(lines, ",\n") + "\n);"
}

func buildAddColumnDDL(engine Engine, qualifiedTable string, col TableColumnStructure) string {
	colSpec := engine.QuoteIdent(col.Name) + " " + col.DataType
	if col.DefaultValue != nil && strings.TrimSpace(*col.DefaultValue) != "" {
		colSpec += " DEFAULT " + formatColumnDefaultExpr(engine, *col.DefaultValue, col.DataType)
	}
	if !col.Nullable {
		colSpec += " NOT NULL"
	}
	switch engine {
	case EngineSQLServer:
		return "ALTER TABLE " + qualifiedTable + " ADD " + colSpec + ";"
	case EngineOracle, EngineDM:
		return "ALTER TABLE " + qualifiedTable + " ADD (" + colSpec + ");"
	default:
		return "ALTER TABLE " + qualifiedTable + " ADD COLUMN " + colSpec + ";"
	}
}

func buildModifyColumnDDLs(
	engine Engine,
	qualifiedTable string,
	colName string,
	dataType string,
	nullable bool,
	prevNullable bool,
	defVal *string,
) []string {
	qCol := engine.QuoteIdent(colName)
	switch engine {
	case EnginePostgres, EngineKingbase:
		stmts := []string{
			fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s TYPE %s;", qualifiedTable, qCol, dataType),
		}
		if nullable != prevNullable {
			if nullable {
				stmts = append(stmts, fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s DROP NOT NULL;", qualifiedTable, qCol))
			} else {
				stmts = append(stmts, fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s SET NOT NULL;", qualifiedTable, qCol))
			}
		}
		if defVal != nil && strings.TrimSpace(*defVal) != "" {
			stmts = append(stmts, fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s SET DEFAULT %s;", qualifiedTable, qCol, strings.TrimSpace(*defVal)))
		} else {
			stmts = append(stmts, fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s DROP DEFAULT;", qualifiedTable, qCol))
		}
		return stmts

	case EngineSQLServer:
		nullSpec := "NULL"
		if !nullable {
			nullSpec = "NOT NULL"
		}
		return []string{fmt.Sprintf("ALTER TABLE %s ALTER COLUMN %s %s %s;", qualifiedTable, qCol, dataType, nullSpec)}

	case EngineOracle, EngineDM:
		spec := qCol + " " + dataType
		if defVal != nil && strings.TrimSpace(*defVal) != "" {
			spec += " DEFAULT " + strings.TrimSpace(*defVal)
		}
		if nullable != prevNullable {
			if nullable {
				spec += " NULL"
			} else {
				spec += " NOT NULL"
			}
		}
		return []string{fmt.Sprintf("ALTER TABLE %s MODIFY (%s);", qualifiedTable, spec)}

	default: // MySQL & MariaDB
		spec := qCol + " " + dataType
		if nullable {
			spec += " NULL"
		} else {
			spec += " NOT NULL"
		}
		if defVal != nil && strings.TrimSpace(*defVal) != "" {
			spec += " DEFAULT " + formatColumnDefaultExpr(engine, *defVal, dataType)
		}
		return []string{fmt.Sprintf("ALTER TABLE %s MODIFY COLUMN %s;", qualifiedTable, spec)}
	}
}

func formatColumnDefaultExpr(engine Engine, rawDef string, dataType string) string {
	d := strings.TrimSpace(rawDef)
	if !engine.IsMySQLFamily() {
		return d
	}
	// MySQL information_schema.COLUMNS stores string defaults unquoted unless CURRENT_TIMESTAMP / expression
	upper := strings.ToUpper(d)
	if strings.HasPrefix(d, "'") || strings.HasPrefix(d, "(") || upper == "NULL" ||
		strings.HasPrefix(upper, "CURRENT_TIMESTAMP") || strings.HasPrefix(upper, "NOW(") ||
		isValidJSONNumber(d) {
		return d
	}
	lowerType := strings.ToLower(dataType)
	if strings.Contains(lowerType, "char") || strings.Contains(lowerType, "text") || strings.Contains(lowerType, "enum") {
		return "'" + strings.ReplaceAll(d, "'", "''") + "'"
	}
	return d
}
