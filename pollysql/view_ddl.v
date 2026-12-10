module pollysql

import storage
import vsql

fn (backend PollyBackend) lookup_view(name vsql.Identifier) ?vsql.ViewDefinition {
	view := if backend.read_only {
		backend.read_session.sql_view(name.schema_name, name.entity_name) or { return none }
	} else {
		backend.tx.sql_view(name.schema_name, name.entity_name) or { return none }
	}
	return vsql.ViewDefinition{
		name:              name
		definition_schema: view.definition_schema
		query:             view.query
		columns:           view.columns
		projection_ids:    view.projection_ids
		pg_identifiers:    view.pg_identifiers
	}
}

fn (mut backend PollyBackend) create_view(definition vsql.ViewDefinition) ! {
	backend.tx.stage_sql_view(backend.storage_view(definition)!)!
}

fn (mut backend PollyBackend) replace_view(definition vsql.ViewDefinition) ! {
	backend.tx.stage_replace_sql_view(backend.storage_view(definition)!)!
}

fn (mut backend PollyBackend) view_dependents(name vsql.Identifier) []vsql.Identifier {
	return backend.tx.sql_view_dependents(name.schema_name, name.entity_name).map(vsql.Identifier{
		catalog_name: name.catalog_name
		schema_name:  it.schema
		entity_name:  it.name
	})
}

fn (backend PollyBackend) storage_view(definition vsql.ViewDefinition) !storage.SQLView {
	mut table_names := []string{}
	mut view_keys := []string{}
	for reference in definition.references {
		if _ := backend.tx.sql_view(reference.schema_name, reference.entity_name) {
			view_keys << storage.sql_view_key(reference.schema_name, reference.entity_name)
		} else {
			spec := backend.spec(vsql.Table{ name: reference })!
			table_names << spec.name()
		}
	}
	return storage.SQLView{
		schema:            definition.name.schema_name
		name:              definition.name.entity_name
		definition_schema: definition.definition_schema
		query:             definition.query
		columns:           definition.columns
		projection_ids:    definition.projection_ids
		table_names:       table_names
		view_keys:         view_keys
		pg_identifiers:    definition.pg_identifiers
	}
}

fn (mut backend PollyBackend) drop_view(name vsql.Identifier, cascade bool) ! {
	if _ := backend.tx.sql_view(name.schema_name, name.entity_name) {
		backend.tx.stage_drop_sql_view(name.schema_name, name.entity_name, cascade) or {
			return error_with_code(err.msg(), vsql.sqlstate_to_int('2BP01'))
		}
		return
	}
	return error_with_code('view does not exist: ${name}', vsql.sqlstate_to_int('42P01'))
}
