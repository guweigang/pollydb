module pollysql

import storage
import vsql

fn (backend PollyBackend) storage_engine() string {
	if local := backend.local {
		return if local.is_file_backed() { 'file' } else { 'memory' }
	}
	return 'pollytree'
}

fn (backend PollyBackend) relation_catalog() ![]vsql.CatalogRelation {
	catalog := if backend.read_only { TypedCatalog(backend.db) } else { TypedCatalog(backend.tx) }
	specs, public_names := sql_table_specs(catalog)!
	mut names := map[string]vsql.Identifier{}
	mut aliases := map[string]map[string]string{}
	for item in specs {
		names[item.name()] = sql_table_name(item, public_names)
		aliases[item.name()] = relation_column_aliases(item)
	}
	tables := sql_tables_from_specs(specs, public_names)
	mut relations := []vsql.CatalogRelation{cap: specs.len}
	for i, spec in specs {
		table := tables[i]
		details := backend.relation_details(table, spec, names, aliases)!
		relations << vsql.CatalogRelation{ table: table, details: details }
	}
	return relations
}

fn (backend PollyBackend) view_names() []vsql.Identifier {
	views := if backend.read_only {
		backend.read_session.sql_view_definitions()
	} else {
		backend.tx.sql_view_definitions()
	}
	return views.map(vsql.Identifier{
		catalog_name: 'POLLYDB'
		schema_name:  it.schema
		entity_name:  it.name
	})
}

fn (backend PollyBackend) sequence_definitions() []vsql.Sequence {
	definitions := if backend.read_only {
		backend.read_session.sql_sequence_definitions()
	} else {
		backend.tx.sql_sequence_definitions()
	}
	return definitions.map(sql_sequence(it))
}

fn (backend PollyBackend) relation_details(table vsql.Table, spec storage.TypedTableSpec, names map[string]vsql.Identifier, aliases map[string]map[string]string) !vsql.RelationDetails {
	columns := aliases[spec.name()]

	mut indexes := []vsql.CatalogIndex{cap: spec.indexes.len}
	for index in spec.indexes {
		method := if index.is_fts() {
			'polly_fts'
		} else if index.is_embedding() {
			'polly_embedding'
		} else if index.is_field_selector() {
			'polly_selector'
		} else if index.json_field != '' {
			'polly_json'
		} else if index.key_columns.len == 0 && (spec.table.column(index.column) or { storage.ColumnDef{} }).typ == .json_ {
			'gin'
		} else {
			'btree'
		}
		keys := if index.key_columns.len == 0 { [index.column] } else { index.key_columns }
		indexes << vsql.CatalogIndex{ name: index.name, method: method, columns: keys.map(columns[it]) }
	}

	native_constraints := if backend.read_only {
		backend.read_session.sql_constraints(spec.name())
	} else {
		backend.tx.sql_constraints(spec.name())
	}
	mut constraints := []vsql.CatalogConstraint{cap: native_constraints.len}
	for constraint in native_constraints {
		referenced := aliases[constraint.referenced_table]
		constraints << vsql.CatalogConstraint{
			name:               constraint.name
			kind:               if constraint.referenced_table != '' {
				'f'
			} else if constraint.is_unique() {
				'u'
			} else {
				'c'
			}
			columns:            constraint.columns.map(columns[it])
			referenced_table:   names[constraint.referenced_table]
			referenced_columns: constraint.referenced_columns.map(referenced[it])
			on_update:          constraint.on_update.str()
			on_delete:          constraint.on_delete.str()
			check_expression:   constraint.check_expression
		}
	}
	mut defaults := map[string]string{}
	for i, column in spec.table.columns {
		expression := relation_default(column)!
		if expression != '' {
			defaults[table.columns[i].name.sub_entity_name] = expression
		}
	}
	return vsql.RelationDetails{ indexes: indexes, constraints: constraints, defaults: defaults }
}

fn relation_column_aliases(spec storage.TypedTableSpec) map[string]string {
	names := sql_column_names(spec)
	mut columns := map[string]string{}
	for i, column in spec.table.columns {
		columns[column.name] = names[i]
	}
	return columns
}

fn relation_default(column storage.ColumnDef) !string {
	default := column.sql_default
	match default.kind {
		.none {
			if column.default_current_timestamp || column.auto_update_current_timestamp {
				return 'CURRENT_TIMESTAMP'
			}
			return ''
		}
		.null_value { return 'NULL' }
		.literal {
			native := storage.TypedValueEncoder.decode_value(default.encoded, column.typ)!
			value := column.sql_scalar_value(native)!
			if value.typ.uses_string() || column.sql_temporal_kind != .none || value.typ.typ == .is_jsonb {
				suffix := if value.typ.typ == .is_jsonb { '::jsonb' } else { '' }
				return "'" + value.str().replace("'", "''") + "'" + suffix
			}
			return value.str()
		}
		.current_date { return 'CURRENT_DATE' }
		else {
			keyword := match default.kind {
				.local_time { 'LOCALTIME' }
				.local_timestamp { 'LOCALTIMESTAMP' }
				else { default.kind.str().to_upper() }
			}
			return if default.precision > 0 { '${keyword}(${default.precision})' } else { keyword }
		}
	}
}
