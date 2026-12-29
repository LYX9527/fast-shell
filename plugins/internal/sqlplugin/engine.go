package sqlplugin

import (
	"fmt"
	"strconv"
	"strings"
)

type Engine string

const (
	EnginePostgres  Engine = "POSTGRES"
	EngineMySQL     Engine = "MYSQL"
	EngineMariaDB   Engine = "MARIADB"
	EngineSQLServer Engine = "SQLSERVER"
	EngineOracle    Engine = "ORACLE"
	EngineDM        Engine = "DM"
	EngineKingbase  Engine = "KINGBASE"
)

func ParseEngine(raw string) (Engine, bool) {
	switch Engine(strings.ToUpper(strings.TrimSpace(raw))) {
	case EnginePostgres:
		return EnginePostgres, true
	case EngineMySQL:
		return EngineMySQL, true
	case EngineMariaDB:
		return EngineMariaDB, true
	case EngineSQLServer:
		return EngineSQLServer, true
	case EngineOracle:
		return EngineOracle, true
	case EngineDM:
		return EngineDM, true
	case EngineKingbase:
		return EngineKingbase, true
	default:
		return "", false
	}
}

func (e Engine) IsMySQLFamily() bool {
	return e == EngineMySQL || e == EngineMariaDB
}

func (e Engine) IsPostgresFamily() bool {
	return e == EnginePostgres || e == EngineKingbase
}

func (e Engine) IsOracleFamily() bool {
	return e == EngineOracle || e == EngineDM
}

func (e Engine) SupportsGridWrites() bool {
	return true
}

func (e Engine) ApproximateDDL() bool {
	return false
}

func (e Engine) IdentifierQuote() string {
	switch e {
	case EngineSQLServer:
		return "["
	case EngineMySQL, EngineMariaDB:
		return "`"
	default:
		return `"`
	}
}

func (e Engine) QuoteIdent(name string) string {
	q := e.IdentifierQuote()
	if q == "[" {
		return "[" + strings.ReplaceAll(name, "]", "]]") + "]"
	}
	return q + strings.ReplaceAll(name, q, q+q) + q
}

func (e Engine) Placeholder(index int) string {
	switch e {
	case EnginePostgres, EngineKingbase:
		return "$" + strconv.Itoa(index)
	case EngineSQLServer:
		return "@p" + strconv.Itoa(index)
	case EngineOracle:
		return ":" + strconv.Itoa(index)
	default:
		return "?"
	}
}

func (e Engine) QualifiedName(obj ObjectRef) string {
	switch e {
	case EngineMySQL, EngineMariaDB:
		if obj.Catalog != "" {
			return e.QuoteIdent(obj.Catalog) + "." + e.QuoteIdent(obj.Name)
		}
		return e.QuoteIdent(obj.Name)
	case EngineSQLServer:
		var parts []string
		if obj.Catalog != "" {
			parts = append(parts, e.QuoteIdent(obj.Catalog))
		}
		if obj.Schema != "" {
			parts = append(parts, e.QuoteIdent(obj.Schema))
		} else if obj.Catalog != "" {
			parts = append(parts, "[dbo]")
		}
		parts = append(parts, e.QuoteIdent(obj.Name))
		return strings.Join(parts, ".")
	default:
		if obj.Schema != "" {
			return e.QuoteIdent(obj.Schema) + "." + e.QuoteIdent(obj.Name)
		}
		return e.QuoteIdent(obj.Name)
	}
}

func (e Engine) EditSource(shape *TableShape) string {
	if e == EnginePostgres && shape.EditCapable {
		return "ONLY " + shape.Qualified
	}
	return shape.Qualified
}

func (e Engine) SavepointSQL(name string) string {
	if e == EngineSQLServer {
		return "SAVE TRANSACTION " + name
	}
	return "SAVEPOINT " + name
}

func (e Engine) RollbackToSavepointSQL(name string) string {
	if e == EngineSQLServer {
		return "ROLLBACK TRANSACTION " + name
	}
	return "ROLLBACK TO SAVEPOINT " + name
}

func (e Engine) ReleaseSavepointSQL(name string) string {
	switch e {
	case EnginePostgres, EngineKingbase, EngineMySQL, EngineMariaDB:
		return "RELEASE SAVEPOINT " + name
	default:
		// Oracle, DM, and SQL Server do not use RELEASE SAVEPOINT
		return ""
	}
}

// RebindPlaceholders converts '?' placeholders outside string/identifier literals to the engine's native parameter syntax.
func (e Engine) RebindPlaceholders(query string) string {
	switch e {
	case EngineMySQL, EngineMariaDB, EngineDM:
		return query
	}
	var out strings.Builder
	out.Grow(len(query) + 16)
	idx := 1
	inSingle := false
	inDouble := false
	inBracket := false
	for i := 0; i < len(query); i++ {
		ch := query[i]
		if inSingle {
			out.WriteByte(ch)
			if ch == '\'' {
				if i+1 < len(query) && query[i+1] == '\'' {
					out.WriteByte('\'')
					i++
				} else {
					inSingle = false
				}
			}
			continue
		}
		if inDouble {
			out.WriteByte(ch)
			if ch == '"' {
				if i+1 < len(query) && query[i+1] == '"' {
					out.WriteByte('"')
					i++
				} else {
					inDouble = false
				}
			}
			continue
		}
		if inBracket {
			out.WriteByte(ch)
			if ch == ']' {
				if i+1 < len(query) && query[i+1] == ']' {
					out.WriteByte(']')
					i++
				} else {
					inBracket = false
				}
			}
			continue
		}
		switch ch {
		case '\'':
			inSingle = true
			out.WriteByte(ch)
		case '"':
			inDouble = true
			out.WriteByte(ch)
		case '[':
			if e == EngineSQLServer {
				inBracket = true
			}
			out.WriteByte(ch)
		case '?':
			out.WriteString(e.Placeholder(idx))
			idx++
		default:
			out.WriteByte(ch)
		}
	}
	return out.String()
}

func FormatEndpoint(host string, port uint16) string {
	if strings.Contains(host, ":") {
		return fmt.Sprintf("[%s]:%d", host, port)
	}
	return fmt.Sprintf("%s:%d", host, port)
}

// ResolveTableObject constructs an ObjectRef from (schema, table) according to the active engine's catalog/schema conventions.
func ResolveTableObject(session *Session, schema, table string) ObjectRef {
	schema = strings.TrimSpace(schema)
	table = strings.TrimSpace(table)
	switch session.Engine {
	case EngineMySQL, EngineMariaDB:
		cat := schema
		if cat == "" {
			cat = session.Database()
		}
		return ObjectRef{
			Catalog: cat,
			Schema:  "",
			Name:    table,
			Type:    "BASE TABLE",
		}
	case EngineSQLServer:
		sch := schema
		if sch == "" {
			sch = "dbo"
		}
		return ObjectRef{
			Catalog: session.Database(),
			Schema:  sch,
			Name:    table,
			Type:    "BASE TABLE",
		}
	case EngineOracle, EngineDM:
		sch := schema
		if sch == "" {
			sch = session.Database()
			if sch == "" {
				sch = session.ResolvedCatalog()
			}
		}
		return ObjectRef{
			Catalog: "",
			Schema:  sch,
			Name:    table,
			Type:    "TABLE",
		}
	default:
		sch := schema
		if sch == "" {
			sch = "public"
		}
		cat := session.Database()
		if cat == "" {
			cat = session.ResolvedCatalog()
		}
		return ObjectRef{
			Catalog: cat,
			Schema:  sch,
			Name:    table,
			Type:    "TABLE",
		}
	}
}
