module pollysql

import storage
import vsql

fn (backend PollyBackend) index_owners(name vsql.Identifier) ![]storage.TypedTableSpec {
	specs, public_names := sql_table_specs(backend.tx)!
	mut owners := []storage.TypedTableSpec{}
	for spec in specs {
		if sql_table_name(spec, public_names).schema_name == name.schema_name
			&& name.entity_name in spec.index_names() {
			owners << spec
		}
	}
	return owners
}

fn (mut backend PollyBackend) create_index(table vsql.Table, name vsql.Identifier, columns []vsql.Column) ! {
	if backend.index_owners(name)!.len > 0 {
		return error_with_code('index already exists: ${name}', vsql.sqlstate_to_int('42710'))
	}
	spec := backend.spec(table)!
	native := native_constraint_columns(spec, columns.map(it.name.sub_entity_name))!
	backend.tx.stage_create_sql_index(spec.name(), name.entity_name, native,
		storage.ChunkConfig.default())!
}

fn (mut backend PollyBackend) drop_index(name vsql.Identifier) ! {
	owners := backend.index_owners(name)!
	if owners.len == 0 {
		return error_with_code('index does not exist: ${name}', vsql.sqlstate_to_int('42704'))
	}
	if owners.len > 1 {
		return error_with_code('multiple native tables own index ${name}', vsql.sqlstate_to_int('42710'))
	}
	spec := owners[0]
	for index in spec.indexes {
		if index.name == name.entity_name && (index.is_fts() || index.is_embedding() || index.is_field_selector()) {
			return error_with_code('index is managed by a native PollyDB capability: ${name}',
				vsql.sqlstate_to_int('2BP01'))
		}
	}
	backend.tx.stage_drop_sql_index(spec.name(), name.entity_name, storage.ChunkConfig.default())!
}
