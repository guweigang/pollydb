module vsql

// ISO/IEC 9075-2:2016(E), 5.4, Names and identifiers
//
// Specify names.

// Identifier is used to describe a object within a schema (such as a table
// name) or a property of an object (like a column name of a table). You should
// not instantiate this directly, instead use the appropriate new_*_identifier()
// function.
//
// If you need the fully qualified (canonical) form of an identified you can use
// Connection.resolve_schema_identifier().
pub struct Identifier {
pub:
	// catalog_name is optional. If not provided, the CURRENT_CATALOG will be
	// used.
	catalog_name string
	// schema_name is optional. If not provided, it will use CURRENT_SCHEMA.
	schema_name string
	// entity_name would be the table name, sequence name, etc. Something inside
	// of a schema. It is case sensitive.
	entity_name string
	// sub_entity_name would represent a column name. It is case sensitive.
	sub_entity_name string
	// custom_id is a way to override the behavior of rendering and storage. This
	// is only used for internal identifiers.
	custom_id  string
	custom_typ Type
}

fn (e Identifier) resolve_identifiers(conn &Connection, tables map[string]Table) !Identifier {
	if e.custom_id != '' {
		return e
	}

	// If the table name is not provided we need to find it.
	if e.entity_name == '' {
		for _, table in tables {
			if column := conn.pg_resolve_column(table, e.sub_entity_name) {
				return Identifier{
					...table.name
					sub_entity_name: column.name.sub_entity_name
				}
			}
		}
	}

	// TODO(elliotchance): Need tests for table qualifier not existing.
	return conn.resolve_identifier(e)
}

fn (conn &Connection) pg_resolve_column(table Table, name string) !Column {
	return table.column(name) or {
		previous := conn.pg_previous_identifier(name)
		if previous != name {
			return table.column(previous)
		}
		return err
	}
}

// new_table_identifier is the correct way to create a new Identifier that
// represents a table. It can take several forms:
//
//   foo                   => FOO
//   "foo"                 => foo
//   schema.Bar            => SCHEMA.BAR
//   "Schema".bar          => Schema.BAR
//   "Fully"."Qualified"   => Fully.Qualified
//
// It's important to note that when a schema is not provided it will be left
// blank. You will need to use Connection.resolve_schema_identifier() to fill in
// the missing schema.
//
// An error is returned if the identifer is not valid (cannot be parsed).
//
// Even though it's valid to have a '.' in an entity name (ie. "foo.bar"),
// new_table_identifier does not correct parse this yet.
fn new_table_identifier(s string) !Identifier {
	return new_identifier2(s)
}

fn new_function_identifier(s string) !Identifier {
	return new_identifier2(s)
}

fn new_schema_identifier(s string) !Identifier {
	return new_identifier1(s)
}

fn new_identifier1(s string) !Identifier {
	parts := split_identifier_parts(s)!

	match parts.len {
		1 {
			return Identifier{
				schema_name: parts[0]
			}
		}
		2 {
			return Identifier{
				catalog_name: parts[0]
				schema_name:  parts[1]
			}
		}
		else {
			return error('invalid identifier: ${s}')
		}
	}
}

fn new_identifier2(s string) !Identifier {
	parts := split_identifier_parts(s)!

	match parts.len {
		1 {
			return Identifier{
				entity_name: parts[0]
			}
		}
		2 {
			return Identifier{
				schema_name: parts[0]
				entity_name: parts[1]
			}
		}
		3 {
			return Identifier{
				catalog_name: parts[0]
				schema_name:  parts[1]
				entity_name:  parts[2]
			}
		}
		else {
			return error('invalid identifier: ${s}')
		}
	}
}

// new_column_identifier is the correct way to create a new Identifier that
// represents a table column. It can take several forms:
//
//   col                            => COL
//   "col"                          => col
//   tbl.Bar                        => TBL.BAR
//   "Table".bar                    => Table.BAR
//   schema.tbl.Bar                 => SCHEMA.TBL.BAR
//   "Schema"."Table".bar           => Schema.Table.BAR
//   "Fully"."Qualified"."Column"   => Fully.Qualified.Column
//
// It's important to note that when a schema is not provided it will be left
// blank. You will need to use Connection.resolve_schema_identifier() to fill in
// the missing schema.
//
// An error is returned if the identifer is not valid (cannot be parsed).
//
// Even though it's valid to have a '.' in an entity name (ie. "foo.bar"),
// new_column_identifier does not correct parse this yet.
fn new_column_identifier(s string) !Identifier {
	return new_identifier3(s)
}

fn new_identifier3(s string) !Identifier {
	parts := split_identifier_parts(s)!

	match parts.len {
		1 {
			return Identifier{
				sub_entity_name: parts[0]
			}
		}
		2 {
			return Identifier{
				entity_name:     parts[0]
				sub_entity_name: parts[1]
			}
		}
		3 {
			return Identifier{
				schema_name:     parts[0]
				entity_name:     parts[1]
				sub_entity_name: parts[2]
			}
		}
		4 {
			return Identifier{
				catalog_name:    parts[0]
				schema_name:     parts[1]
				entity_name:     parts[2]
				sub_entity_name: parts[3]
			}
		}
		else {
			return error('invalid identifier: ${s}')
		}
	}
}

// decode_identifier is only for internal use. It is the opposite of
// Identifier.storage_id().
fn decode_identifier(s string) Identifier {
	parts := split_identifier_parts(s) or { panic('cannot parse identifier: ${s}') }

	return Identifier{
		schema_name: parts[0]
		entity_name: parts[1]
	}
}

fn split_identifier_parts(s string) ![]string {
	if s == '' {
		return error('cannot use empty string for identifier')
	}

	mut parts := []string{}
	mut s2 := s
	for s2 != '' {
		if s2[0] == `"` {
			runes := s2.runes()
			word, next := read_delimited_sql(runes, 0, `"`)!
			parts << word
			s2 = runes[next..].string()
		} else {
			mut index := s2.index('.') or { -1 }
			if index < 0 {
				parts << s2.to_upper()
				break
			}
			if index > 0 {
				parts << s2[..index].to_upper()
			}
			s2 = s2[index + 1..]
		}
	}

	return parts
}

fn requote_identifier(s string) string {
	if s.starts_with('$') && s.len > 1 && s[1..].bytes().all(it >= `0` && it <= `9`) {
		return s
	}
	if s.len > 0 && s.to_upper() == s && s.runes().all(is_identifier_char(it, true))
		&& is_identifier_char(s.runes()[0], false) {
		return s
	}

	return '"${s.replace('"', '""')}"'
}

fn (e Identifier) compile(mut c Compiler) !CompileResult {
	if c.check_expression {
		column := e.scoped_column(c.tables, c.conn)!
		c.check_columns[column.name.sub_entity_name] = true
		return e.compile_scoped_column(c.tables, c.conn)
	}
	// There are lots of ways to reoslve an identifer...
	//
	// 1. custom_id is used as a hack to wrap aggregate functions. This should be
	// removed in the future.
	if e.custom_id != '' {
		return CompileResult{
			run:          fn [e] (mut conn Connection, data Row, params map[string]Value) !Value {
				return data.data[e.id()] or { return sqlstate_42601('unknown column: ${e}') }
			}
			typ:          e.custom_typ
			contains_agg: false
		}
	}

	if c.conn.strict_column_scope || c.unqualified_table != '' {
		if e.entity_name == '' && c.unqualified_table != '' {
			table := c.tables[c.unqualified_table] or {
				return sqlstate_42703(e.str())
			}
			return e.compile_scoped_column({
				c.unqualified_table: table
			}, c.conn)
		}
		return e.compile_scoped_column(c.tables, c.conn) or {
			if err.code() == sqlstate_to_int('42703') && !e.qualifies_local_table(c.tables) {
				if scope := c.conn.scalar_scope {
					return scope.compile_column(e, c.conn)
				}
			}
			return err
		}
	}

	// 2. A qualified field in a subquery table.
	if table := c.tables[e.entity_name] {
		if column := c.conn.pg_resolve_column(table, e.sub_entity_name) {
			key := Identifier{ ...e, sub_entity_name: column.name.sub_entity_name }
			return CompileResult{
				run:          fn [key] (mut conn Connection, data Row, params map[string]Value) !Value {
					return data.data[key.id()] or { return sqlstate_42601('unknown column: ${key}') }
				}
				typ:          column.typ
				contains_agg: false
			}
		}
	}

	// 3. Try to use the context.
	mut ident := c.conn.resolve_identifier(Identifier{
		catalog_name:    if c.context.catalog_name != '' {
			c.context.catalog_name
		} else {
			e.catalog_name
		}
		schema_name:     if c.context.schema_name != '' {
			c.context.schema_name
		} else {
			e.schema_name
		}
		entity_name:     if c.context.entity_name != '' {
			c.context.entity_name
		} else {
			e.entity_name
		}
		sub_entity_name: e.sub_entity_name
	})
	mut catalog := c.conn.catalogs[ident.catalog_name] or {
		return sqlstate_3d000(ident.catalog_name)
	}
	mut catalog_tables := []Table{}
	mut catalog_tables_loaded := false
	if ident.entity_name != '' {
		catalog_tables = catalog.catalog_tables()!
		catalog_tables_loaded = true
		for table in catalog_tables {
			if table.name.schema_name == ident.schema_name
				&& table.name.entity_name == ident.entity_name {
				if column := c.conn.pg_resolve_column(table, ident.sub_entity_name) {
					ident = Identifier{ ...ident, sub_entity_name: column.name.sub_entity_name }
					return CompileResult{
						run:          fn [ident] (mut conn Connection, data Row, params map[string]Value) !Value {
							return data.data[ident.id()] or {
								return sqlstate_42601('unknown column: ${ident}')
							}
						}
						typ:          column.typ
						contains_agg: false
					}
				}
			}
		}
	}

	// 3. An bare field in a subquery tables.
	ident = c.conn.resolve_identifier(e)
	for _, table in c.tables {
		if column := c.conn.pg_resolve_column(table, e.sub_entity_name) {
			ident = column.name

			return CompileResult{
				run:          fn [ident] (mut conn Connection, data Row, params map[string]Value) !Value {
					return data.data[ident.id()] or {
						return sqlstate_42601('unknown column: ${ident}')
					}
				}
				typ:          column.typ
				contains_agg: false
			}
		}
	}

	if !catalog_tables_loaded {
		catalog_tables = catalog.catalog_tables()!
	}

	// 4. A qualified table field.
	if e.entity_name != '' {
		for table in catalog_tables {
			if table.name.schema_name == ident.schema_name
				&& table.name.entity_name == ident.entity_name {
				if column := c.conn.pg_resolve_column(table, ident.sub_entity_name) {
					ident = Identifier{ ...ident, sub_entity_name: column.name.sub_entity_name }
					return CompileResult{
						run:          fn [ident] (mut conn Connection, data Row, params map[string]Value) !Value {
							return data.data[ident.id()] or {
								return sqlstate_42601('unknown column: ${ident}')
							}
						}
						typ:          column.typ
						contains_agg: false
					}
				}
			}
		}
	}

	// 5. A bare table field.
	//
	// TODO(elliotchance): Check for ambiguous field name.
	for table in catalog_tables {
		if table.name.schema_name == ident.schema_name {
			if column := c.conn.pg_resolve_column(table, ident.sub_entity_name) {
				ident = column.name

				return CompileResult{
					run:          fn [ident] (mut conn Connection, data Row, params map[string]Value) !Value {
						return data.data[ident.id()] or {
							return sqlstate_42601('unknown column: ${ident}')
						}
					}
					typ:          column.typ
					contains_agg: false
				}
			}
		}
	}

	return if c.conn.pg_identifiers {
		sqlstate_42703(ident.str())
	} else {
		sqlstate_42601('unknown column: ${ident}')
	}
}

fn (identifier Identifier) qualifies_local_table(tables map[string]Table) bool {
	if identifier.entity_name == '' {
		return false
	}
	for _, table in tables {
		name := table.name
		if (identifier.entity_name == name.entity_name || identifier.entity_name == name.id())
			&& (identifier.schema_name == '' || identifier.schema_name == name.schema_name)
			&& (identifier.catalog_name == '' || identifier.catalog_name == name.catalog_name) {
			return true
		}
	}
	return false
}

fn (identifier Identifier) compile_scoped_column(tables map[string]Table, conn &Connection) !CompileResult {
	column := identifier.scoped_column(tables, conn)!
	key := column.name.id()
	return CompileResult{
		run:          fn [key] (mut conn Connection, data Row, params map[string]Value) !Value {
			return data.data[key] or { return sqlstate_42703(key) }
		}
		typ:          column.typ
		contains_agg: false
	}
}

fn (identifier Identifier) scoped_column(tables map[string]Table, conn &Connection) !Column {
	mut found := ?Column(none)
	for _, table in tables {
		name := table.name
		if identifier.catalog_name != '' && identifier.catalog_name != name.catalog_name {
			continue
		}
		if identifier.schema_name != '' && identifier.schema_name != name.schema_name {
			continue
		}
		if identifier.entity_name != '' && identifier.entity_name != name.entity_name
			&& identifier.entity_name != name.id() {
			continue
		}
		column := conn.pg_resolve_column(table, identifier.sub_entity_name) or { continue }
		if found != none {
			return error_with_code('ambiguous column: ${identifier}', sqlstate_to_int('42702'))
		}
		found = column
	}
	return found or { return sqlstate_42703(identifier.str()) }
}

// id is the internal canonical name. How it is represented in memory during
// processing. As opposed to str() which is the human readable form.
fn (e Identifier) id() string {
	if e.custom_id != '' {
		return e.custom_id
	}

	mut parts := []string{}

	if e.catalog_name != '' {
		parts << e.catalog_name
	}

	if e.schema_name != '' {
		parts << e.schema_name
	}

	if e.entity_name != '' {
		parts << e.entity_name
	}

	if e.sub_entity_name != '' {
		parts << e.sub_entity_name
	}

	return parts.map(if it.contains('.') || it.contains('"') {
		requote_identifier(it)
	} else {
		it
	}).join('.')
}

// storage_id returns the canonical name within a catalog.
fn (e Identifier) storage_id() string {
	if e.custom_id != '' {
		return e.custom_id
	}

	mut parts := []string{}

	// Note: The catalog name is not included here because its registered
	// virtually on the connection to the storage.

	if e.schema_name != '' {
		parts << e.schema_name
	}

	if e.entity_name != '' {
		parts << e.entity_name
	}

	if e.sub_entity_name != '' {
		parts << e.sub_entity_name
	}

	return parts.join('.')
}

fn (e Identifier) pstr(params map[string]Value) string {
	return e.str()
}

pub fn (e Identifier) str() string {
	if e.custom_id != '' {
		return e.custom_id
	}

	mut parts := []string{}

	if e.catalog_name != '' {
		parts << requote_identifier(e.catalog_name)
	}

	if e.schema_name != '' {
		parts << requote_identifier(e.schema_name)
	}

	if e.entity_name != '' {
		parts << requote_identifier(e.entity_name)
	}

	if e.sub_entity_name != '' {
		parts << requote_identifier(e.sub_entity_name)
	}

	return parts.join('.')
}

// HostParameterName is :foo. The colon is not included in the name. Parameters
// are case sensitive.
struct HostParameterName {
	name string
}

fn (e HostParameterName) pstr(params map[string]Value) string {
	p := params[e.name]

	if p.typ.typ != .is_numeric && (p.typ.uses_string() || p.typ.uses_time()) {
		return "'${p.str()}'"
	}

	return p.str()
}

fn (e HostParameterName) compile(mut c Compiler) !CompileResult {
	if c.check_expression {
		return sqlstate_42601('CHECK does not allow parameters')
	}
	p := c.params[e.name] or { return sqlstate_42p02(e.name) }

	return CompileResult{
		run:            fn [p] (mut conn Connection, data Row, params map[string]Value) !Value {
			return p
		}
		typ:            p.typ
		contains_agg:   false
		parameter_name: e.name
	}
}
