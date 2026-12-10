module storage

// SQLView stores a logical relation definition and its direct dependencies.
// Table dependencies use native catalog names so their identity is stable.
pub struct SQLView {
pub:
	schema            string
	name              string
	definition_schema string
	query             string
	columns           []string
	projection_ids    []string
	table_names       []string
	view_keys         []string
	pg_identifiers    bool
}

pub fn sql_view_key(schema string, name string) string {
	return sequence_key(schema, name)
}

pub fn (session DatabaseSession) sql_view(schema string, name string) ?SQLView {
	return session.sql_views[sql_view_key(schema, name)] or { return none }
}

pub fn (session TransactionSession) sql_view(schema string, name string) ?SQLView {
	return session.sql_views[sql_view_key(schema, name)] or { return none }
}

// sql_view_definitions returns the views in this catalog snapshot.
pub fn (session DatabaseSession) sql_view_definitions() []SQLView {
	return session.sql_views.values()
}

pub fn (session TransactionSession) sql_view_definitions() []SQLView {
	return session.sql_views.values()
}

fn validate_sql_view_columns(view SQLView) ! {
	if view.schema == '' || view.name == '' || view.definition_schema == '' || view.query == ''
		|| view.columns.len == 0
		|| (view.projection_ids.len != 0 && view.projection_ids.len != view.columns.len) {
		return error('invalid SQL view definition: ${view.schema}.${view.name}')
	}
	mut names := map[string]bool{}
	for column in view.columns {
		if column == '' || column in names {
			return error('invalid or duplicate SQL view column: ${column}')
		}
		names[column] = true
	}
}

fn validate_sql_view_catalog(views map[string]SQLView, tables map[string]TypedTableSpec, schemas map[string]bool) ! {
	for key, view in views {
		validate_sql_view_columns(view)!
		if view.schema != default_sql_schema && view.schema !in schemas {
			return error('unknown SQL view schema: ${view.schema}')
		}
		for table_name in view.table_names {
			if table_name !in tables {
				return error('missing table dependency for SQL view ${view.name}: ${table_name}')
			}
		}
		for view_key in view.view_keys {
			if view_key == key || view_key !in views {
				return error('invalid view dependency for SQL view ${view.name}')
			}
		}
	}
}

pub fn (mut session TransactionSession) stage_sql_view(view SQLView) ! {
	session.stage_view_definition(view, false)!
}

pub fn (mut session TransactionSession) stage_replace_sql_view(view SQLView) ! {
	session.stage_view_definition(view, true)!
}

fn (mut session TransactionSession) stage_view_definition(view SQLView, replace bool) ! {
	validate_sql_view_columns(view)!
	if view.schema != default_sql_schema && view.schema !in session.sql_schemas {
		return error('unknown SQL view schema: ${view.schema}')
	}
	key := sql_view_key(view.schema, view.name)
	if !replace && key in session.sql_views {
		return error('view already exists: ${view.schema}.${view.name}')
	}
	for name in view.table_names {
		_ = session.table_spec(name)!
	}
	for dependent_key in view.view_keys {
		if dependent_key !in session.sql_views {
			return error('missing view dependency: ${dependent_key}')
		}
	}
	if replace {
		dependents := session.dependent_sql_views([key])
		if view.view_keys.any(it in dependents) {
			return sql_constraint_error('42P17', 'recursive view: ${view.schema}.${view.name}')
		}
	}
	session.sql_views[key] = view
	session.sql_views_dirty = true
}

fn (session TransactionSession) dependent_sql_views(roots []string) []string {
	mut selected := map[string]bool{}
	mut queue := roots.clone()
	for root in roots {
		selected[root] = true
	}
	for i := 0; i < queue.len; i++ {
		key := queue[i]
		for name, view in session.sql_views {
			if name !in selected && key in view.view_keys {
				selected[name] = true
				queue << name
			}
		}
	}
	return queue
}

pub fn (session TransactionSession) sql_view_dependents(schema string, name string) []SQLView {
	keys := session.dependent_sql_views([sql_view_key(schema, name)])
	return keys[1..].map(session.sql_views[it])
}

fn (session TransactionSession) views_for_dropped_schema(schema string, table_names []string) []string {
	mut roots := []string{}
	for key, view in session.sql_views {
		if view.schema == schema || view.table_names.any(it in table_names) {
			roots << key
		}
	}
	return session.dependent_sql_views(roots)
}

fn (mut session TransactionSession) remove_sql_views(keys []string) {
	if keys.len == 0 {
		return
	}
	for key in keys {
		session.sql_views.delete(key)
	}
	session.sql_views_dirty = true
}

fn (session TransactionSession) validate_view_table_drop(name string) ! {
	for _, view in session.sql_views {
		if name in view.table_names {
			return sql_constraint_error('2BP01', 'table ${name} is used by view ${view.schema}.${view.name}')
		}
	}
}

pub fn (mut session TransactionSession) stage_drop_sql_view(schema string, name string, cascade bool) ! {
	key := sql_view_key(schema, name)
	if key !in session.sql_views {
		return error('view does not exist: ${schema}.${name}')
	}
	keys := session.dependent_sql_views([key])
	if !cascade && keys.len > 1 {
		return error('view ${schema}.${name} has dependent views')
	}
	session.remove_sql_views(keys)
}
