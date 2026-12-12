module storage

pub const default_sql_schema = 'PUBLIC'

struct CatalogMetadata {
mut:
	multipart_receipts    map[string]S3MultipartReceipt
	retired_table_names   map[string]bool
	sql_schemas           map[string]bool
	sql_sequences         map[string]SQLSequence
	sql_views             map[string]SQLView
	sql_table_constraints map[string][]SQLConstraint
}

fn (table TableDef) with_sql_name(schema string, entity string) TableDef {
	return TableDef{
		...table
		sql_schema: schema
		sql_entity: entity
	}
}

pub fn (table TableDef) sql_name() (string, string) {
	return table.sql_schema, table.sql_entity
}

fn sql_schema_names(schemas map[string]bool) []string {
	mut names := schemas.keys()
	names << default_sql_schema
	names.sort()
	return names
}

pub fn (database PersistentDatabase) sql_schema_names() []string {
	return sql_schema_names(database.catalog_metadata.sql_schemas)
}

pub fn (session TransactionSession) sql_schema_names() []string {
	return sql_schema_names(session.sql_schemas)
}

pub fn (mut session TransactionSession) stage_sql_table(spec TypedTableSpec, schema string, entity string) ! {
	if schema != default_sql_schema && schema !in session.sql_schemas {
		return error('unknown SQL schema: ${schema}')
	}
	if entity == '' {
		return error('SQL table name cannot be empty')
	}
	if sql_view_key(schema, entity) in session.sql_views
		|| session.working_set.specs.any(it.table.sql_schema == schema && it.table.sql_entity == entity) {
		return error('duplicate SQL table ${schema}.${entity}')
	}
	session.stage_table(TypedTableSpec{
		...spec
		table: spec.table.with_sql_name(schema, entity)
	})!
}

fn validate_sql_table_names(catalog map[string]TypedTableSpec, schemas map[string]bool) ! {
	mut seen := map[string]bool{}
	for name, spec in catalog {
		schema, entity := spec.table.sql_name()
		if entity == '' {
			continue
		}
		if schema != default_sql_schema && schema !in schemas {
			return error('unknown SQL schema for table: ${name}')
		}
		key := '${schema.len}:${schema}${entity}'
		if key in seen {
			return error('duplicate SQL table name: ${schema}.${entity}')
		}
		seen[key] = true
	}
}

pub fn (mut session TransactionSession) stage_sql_schema(name string) ! {
	if name == '' || name == default_sql_schema || name in session.sql_schemas {
		return error('invalid or duplicate SQL schema: ${name}')
	}
	session.sql_schemas[name] = true
	session.sql_schemas_dirty = true
}

pub fn (mut session TransactionSession) stage_drop_sql_schema(database PersistentDatabase, name string, cascade bool) ! {
	if name == default_sql_schema {
		return error('the default SQL schema is required by the native catalog')
	}
	if name !in session.sql_schemas {
		return error('unknown SQL schema: ${name}')
	}
	tables := session.working_set.specs.filter(it.table.sql_schema == name)
	sequences := session.sql_sequences.values().filter(it.schema == name)
	views := session.views_for_dropped_schema(name, tables.map(it.name()))
	if !cascade && (tables.len > 0 || sequences.len > 0 || views.len > 0) {
		return error('SQL schema contains objects: ${name}')
	}
	for spec in tables {
		database.validate_table_drop(spec)!
	}
	for spec in tables {
		session.remove_staged_table(spec.name())
	}
	for sequence in sequences {
		session.stage_drop_sql_sequence(sequence.schema, sequence.name)!
	}
	session.remove_sql_views(views)
	session.remove_sql_constraints_referencing(tables.map(it.name()))
	session.sql_schemas.delete(name)
	session.sql_schemas_dirty = true
}
