module pollypg

import vsql

enum PgBrowserMetadata {
	enum_labels
	array_types
	columns
	column_defaults
	column_ddl
	foreign_keys
	schemas
}

struct PgBrowserProbe {
	kind   PgBrowserMetadata
	schema string
	table  ?string
}

struct PgBrowserColumn {
	relation    string
	name        string
	type_name   string
	declared    string
	udt         string
	not_null    bool
	primary_key bool
	default_sql ?string
}

struct PgBrowserCatalog {
mut:
	columns map[string][]PgBrowserColumn
}

// These catalog projections use PollyDB's table and constraint metadata to
// answer PostgreSQL queries that depend on catalog arrays and physical types.
fn pg_browser_probe(statement string) ?PgBrowserProbe {
	source := pg_browser_normalize(statement)
	q := source.to_lower_ascii()
	if q == "select schema_name from information_schema.schemata where schema_name not like 'pg!_%' escape '!' and schema_name <> 'information_schema' order by schema_name" {
		return PgBrowserProbe{ kind: .schemas }
	}
	if q.starts_with('select src_cl.relname as table_name, con.conname, src_col.attname,')
		&& q.contains('pg_catalog.generate_subscripts(c.conkey, 1) as ord')
		&& q.ends_with('order by src_cl.relname, con.conname, con.ord') {
		schema := pg_browser_literal(source, q, ' and ns.nspname = ') or { return none }
		return PgBrowserProbe{ kind: .foreign_keys, schema: schema }
	}
	if q.starts_with('with used as ( select a.atttypid as oid from pg_catalog.pg_attribute a ')
		&& q.contains('left join pg_catalog.pg_enum e on e.enumtypid = t.oid')
		&& q.ends_with('order by n.nspname, t.typname, e.enumsortorder') {
		return PgBrowserProbe{ kind: .enum_labels }
	}
	if q.starts_with('select n.nspname, arr.typname, el.typname, el.typtype from pg_catalog.pg_type arr ')
		&& q.contains('arr.typelem <> 0 and el.typarray = arr.oid')
		&& q.contains('from pg_catalog.pg_attribute a join pg_catalog.pg_class c on c.oid = a.attrelid') {
		return PgBrowserProbe{ kind: .array_types }
	}
	if q.starts_with('select cols.')
		&& q.contains('from information_schema.columns c')
		&& q.contains('pka.attnum = any (con.conkey)')
		&& q.contains('cols.declared_type, cols.domain_name')
		&& q.ends_with('cols.ordinal_position') {
		schema := pg_browser_literal(source, q, 'where c.table_schema = ') or { return none }
		table := pg_browser_literal(source, q, ' and c.table_name = ')
		if !q.starts_with('select cols.table_name,') && table == none {
			return none
		}
		return PgBrowserProbe{ kind: .columns, schema: schema, table: table }
	}
	mut kind := PgBrowserMetadata.column_defaults
	if q.starts_with('select c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),')
		&& q.contains(' as qualified_sequences,')
		&& q.contains(' as ddl_collation from pg_catalog.pg_attribute a') {
		kind = .column_ddl
	} else if !q.starts_with("select c.relname, a.attname, case when not (a.attgenerated in ('s', 'v'))")
		|| !q.contains('|| pg_catalog.format_type(a.atttypid, a.atttypmod) from pg_catalog.pg_attribute a') {
		return none
	}
	if !q.ends_with('and a.attnum > 0 and not a.attisdropped') {
		return none
	}
	schema := pg_browser_literal(source, q, 'where n.nspname = ') or { return none }
	table := pg_browser_literal(source, q, ' and c.relname = ')
	return PgBrowserProbe{ kind: kind, schema: schema, table: table }
}

// Normalize token spacing while preserving the bytes of delimited names and
// string literals. Database identifier labels can contain spaces and quotes.
fn pg_browser_normalize(statement string) string {
	mut quote := u8(0)
	mut space := false
	mut result := []u8{cap: statement.len}
	for ch in statement.bytes() {
		if quote == 0 && ch.is_space() {
			space = result.len > 0
			continue
		}
		if space {
			result << ` `
			space = false
		}
		result << ch
		if quote != 0 {
			if ch == quote {
				quote = 0
			}
		} else if ch in [`'`, `"`] {
			quote = ch
		}
	}
	return result.bytestr().trim_right(';').trim_right(' ')
}

fn pg_browser_literal(source string, lower string, prefix string) ?string {
	begin := (lower.index(prefix) or { return none }) + prefix.len
	if begin >= source.len || source[begin] != `'` {
		return none
	}
	mut pos := begin + 1
	for pos < source.len {
		if source[pos] == `'` {
			if pos + 1 >= source.len || source[pos + 1] != `'` {
				return source[begin + 1..pos].replace("''", "'")
			}
			pos++
		}
		pos++
	}
	return none
}

fn (mut catalog PgBrowserCatalog) read(mut db vsql.Connection, probe PgBrowserProbe) !PgwireReply {
	db.pg_authorize_catalog_read()!
	result := catalog.project(mut db, probe)!
	db.pg_report_catalog_read(true)!
	return result
}

fn (mut catalog PgBrowserCatalog) project(mut db vsql.Connection, probe PgBrowserProbe) !PgwireReply {
	match probe.kind {
		.enum_labels {
			// The SQL engines have no user-defined enum types.
			return pg_browser_result(['nspname', 'typname', 'enumlabel'], [19, 19, 19], [])
		}
		.array_types {
			// Column storage has no PostgreSQL array column types.
			return pg_browser_result(['nspname', 'typname', 'typname', 'typtype'], [
				19,
				19,
				19,
				18,
			], [])
		}
		.schemas {
			mut names := db.catalog().schemas()!.map(pg_catalog_label(it.name))
				.filter(!it.starts_with('pg_') && it != 'information_schema')
			names.sort()
			return pg_browser_result(['schema_name'], [19], names.map([it]))
		}
		.foreign_keys {
			return pg_browser_foreign_keys(mut db, probe.schema)
		}
		else {
			if probe.schema !in catalog.columns {
				catalog.columns[probe.schema] = pg_browser_columns(mut db, probe.schema)!
			}
			mut columns := catalog.columns[probe.schema]
			if table := probe.table {
				columns = columns.filter(it.relation == table)
			}
			return pg_browser_column_result(probe, columns)
		}
	}
}

fn pg_browser_columns(mut db vsql.Connection, schema string) ![]PgBrowserColumn {
	mut catalog := db.catalog()
	mut tables := catalog.relation_catalog()!.filter(pg_catalog_label(it.table.name.schema_name) == schema)
	for view in catalog.visible_view_names() {
		if pg_catalog_label(view.schema_name) == schema {
			tables << vsql.CatalogRelation{
				table: vsql.Table{
					name:    view
					columns: db.describe_catalog_view(view)!
				}
			}
		}
	}
	tables.sort_with_compare(pg_browser_compare_relations)
	mut columns := []PgBrowserColumn{}
	for relation in tables {
		for column in relation.table.columns {
			name := column.name.sub_entity_name
			oid := pg_wire_oid(column.typ)
			type_name := pg_browser_type_name(oid, -1)!
			declared := pg_browser_type_name(oid, pg_relation_typmod(column.typ))!
			primary := name in relation.table.primary_key
			default_sql := relation.details.defaults[name] or { '' }
			columns << PgBrowserColumn{
				relation:    pg_catalog_label(relation.table.name.entity_name)
				name:        pg_catalog_label(name)
				type_name:   type_name
				declared:    declared
				udt:         pg_type_names[oid]
				not_null:    column.not_null || primary
				primary_key: primary
				default_sql: pg_browser_column_default(default_sql, oid, type_name)
			}
		}
	}
	return columns
}

fn pg_browser_type_name(oid int, modifier int) !string {
	return pg_format_catalog_type([vsql.new_bigint_value(oid), vsql.new_integer_value(modifier)])!.str()
}

fn pg_browser_compare_relations(left &vsql.CatalogRelation, right &vsql.CatalogRelation) int {
	return compare_strings(pg_catalog_label(left.table.name.entity_name),
		pg_catalog_label(right.table.name.entity_name))
}

fn pg_browser_column_default(source string, oid int, type_name string) ?string {
	if source == '' || source == 'NULL' {
		return none
	}
	if source.starts_with("'") && oid in [1042, 1043] {
		return '${source}::${type_name}'
	}
	return source
}

fn pg_browser_column_result(probe PgBrowserProbe, columns []PgBrowserColumn) PgwireReply {
	mut rows := [][]string{cap: columns.len}
	unknown := pg_dump_null
	match probe.kind {
		.columns {
			all_tables := probe.table == none
			for column in columns {
				mut row := if all_tables { [column.relation] } else { []string{} }
				row << [column.name, column.type_name, if column.not_null { 'NO' } else { 'YES' },
					unknown, unknown, unknown, column.udt,
					if column.primary_key { 'YES' } else { 'NO' }, '', '', 'pg_catalog', unknown,
					unknown, unknown]
				rows << row
			}
			mut fields := if all_tables { ['table_name'] } else { []string{} }
			mut types := if all_tables { [19] } else { []int{} }
			fields << ['column_name', 'data_type', 'is_nullable', 'column_default', 'collation_name',
				'column_comment', 'udt_name', 'is_pk', 'identity_kind', 'generated_kind', 'udt_schema',
				'generation_expression', 'declared_type', 'domain_name']
			types << [19, 1043, 1043, 25, 19, 25, 19, 25, 18, 18, 19, 25, 25, 19]
			return pg_browser_result(fields, types, rows)
		}
		.column_defaults {
			for column in columns {
				rows << [column.relation, column.name, column.default_sql or { unknown }, unknown,
					column.declared]
			}
			return pg_browser_result(['relname', 'attname', 'case', 'case', '?column?'],
				[19, 19, 25, 25, 25], rows)
		}
		else {
			for column in columns {
				rows << [column.relation, column.name, column.declared,
					column.default_sql or { unknown }, '', unknown, unknown, 'on', unknown]
			}
			return pg_browser_result(['relname', 'attname', 'format_type', 'pg_get_expr', 'attgenerated',
				'qualified_sequences', 'relative_sequences', 'current_setting', 'ddl_collation'],
				[19, 19, 25, 25, 25, 1009, 1009, 25, 25], rows)
		}
	}
}

fn pg_browser_foreign_keys(mut db vsql.Connection, schema string) !PgwireReply {
	mut catalog := db.catalog()
	mut relations := catalog.relation_catalog()!.filter(pg_catalog_label(it.table.name.schema_name) == schema)
	relations.sort_with_compare(pg_browser_compare_relations)
	mut rows := [][]string{}
	for relation in relations {
		mut constraints := relation.details.constraints.filter(it.kind == 'f')
		constraints.sort_with_compare(fn (left &vsql.CatalogConstraint, right &vsql.CatalogConstraint) int {
			return compare_strings(pg_catalog_label(left.name), pg_catalog_label(right.name))
		})
		for constraint in constraints {
			for i, column in constraint.columns {
				rows << [pg_catalog_label(relation.table.name.entity_name),
					pg_catalog_label(constraint.name), pg_catalog_label(column),
					pg_catalog_label(constraint.referenced_table.entity_name),
					pg_catalog_label(constraint.referenced_columns[i]),
					pg_catalog_label(constraint.referenced_table.schema_name),
					constraint.on_delete.replace('_', ' ').to_upper_ascii(),
					constraint.on_update.replace('_', ' ').to_upper_ascii()]
			}
		}
	}
	return pg_browser_result(['table_name', 'conname', 'attname', 'referenced_table',
		'referenced_column', 'referenced_schema', 'delete_rule', 'update_rule'],
		[19, 19, 19, 19, 19, 19, 25, 25], rows)
}

fn pg_browser_result(names []string, types []int, values [][]string) PgwireReply {
	mut fields := []PgwireField{cap: names.len}
	for i, name in names {
		oid := types[i]
		size := match oid {
			16, 18 { 1 }
			19 { 64 }
			26 { 4 }
			20 { 8 }
			else { -1 }
		}
		fields << PgwireField{ name: name, oid: oid, size: size }
	}
	rows := values.map(it.map(PgwireCell{
		is_null: it == pg_dump_null
		value:   if it == pg_dump_null { '' } else { it }
	}))
	return PgwireReply{ fields: fields, rows: rows, tag: 'SELECT ${rows.len}' }
}
