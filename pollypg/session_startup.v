module pollypg

import vsql

enum PgStartupProbe {
	current_schema
	set_config_schema
	set_search_path
	database_version
	postgis_types
	enum_types
	vector_types
	disable_seqscan_sync
	timeout
}

const pg_startup_current_schema = 'select pg_catalog.current_schema()'
const pg_startup_database_version = "select pg_catalog.current_database(), pg_catalog.current_setting('server_version_num')"
const pg_startup_optional_catalogs = "select c.relname from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace where n.nspname = 'pg_catalog' and c.relname in ('pg_matviews', 'pg_foreign_table', 'pg_sequences')"
const pg_startup_postgis = "select t.oid, t.typname from pg_catalog.pg_type t join pg_catalog.pg_depend d on d.classid = 'pg_catalog.pg_type'::pg_catalog.regclass and d.objid = t.oid and d.deptype = 'e' and d.refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass join pg_catalog.pg_extension x on x.oid = d.refobjid where t.typtype = 'b' and t.typname in ('geometry', 'geography') and x.extname = 'postgis'"
const pg_startup_enum_types = "select t.oid::text, t.typarray::text, t.typname from pg_catalog.pg_type t where t.typtype = 'e'"
const pg_startup_vector_types = "select t.oid::text, t.typarray::text, t.typname from pg_catalog.pg_type t where t.typtype = 'b' and t.typname in ('vector', 'halfvec', 'sparsevec')"
const pg_startup_sync_scan = "select pg_catalog.set_config('synchronize_seqscans', 'off', false) where pg_catalog.pg_backend_pid() operator(pg_catalog.=) 0"
const pg_startup_set_config_prefix = "select pg_catalog.set_config('search_path', "
const pg_startup_set_schema_prefix = 'set search_path to '

struct PgStartupStatement {
	kind   PgStartupProbe
	schema string
}

fn pg_startup_statement(source string) ?PgStartupStatement {
	text := pg_browser_normalize(source)
	lower := text.to_lower_ascii()
	match lower {
		pg_startup_current_schema { return PgStartupStatement{ kind: .current_schema } }
		pg_startup_database_version { return PgStartupStatement{ kind: .database_version } }
		pg_startup_postgis { return PgStartupStatement{ kind: .postgis_types } }
		pg_startup_enum_types { return PgStartupStatement{ kind: .enum_types } }
		pg_startup_vector_types { return PgStartupStatement{ kind: .vector_types } }
		pg_startup_sync_scan { return PgStartupStatement{ kind: .disable_seqscan_sync } }
		'set statement_timeout = 60000' { return PgStartupStatement{ kind: .timeout } }
		else {}
	}
	if lower.starts_with(pg_startup_set_schema_prefix) {
		schema := pg_startup_quoted_schema(text[pg_startup_set_schema_prefix.len..]) or { return none }
		return PgStartupStatement{ kind: .set_search_path, schema: schema }
	}
	if lower.starts_with(pg_startup_set_config_prefix) {
		path := pg_browser_literal(text, lower, pg_startup_set_config_prefix) or { return none }
		schema := pg_startup_quoted_schema(path) or { return none }
		comparison := pg_startup_set_config_prefix + pg_startup_quote(path) +
			', false) where pg_catalog.current_schema() is distinct from ' + pg_startup_quote(schema)
		if lower == comparison.to_lower_ascii() {
			return PgStartupStatement{ kind: .set_config_schema, schema: schema }
		}
	}
	return none
}

fn pg_startup_quoted_schema(text string) ?string {
	if text.len < 2 || !text.starts_with('"') || !text.ends_with('"') {
		return none
	}
	body := text[1..text.len - 1]
	if body == '' || body.replace('""', '').contains('"') {
		return none
	}
	return body.replace('""', '"')
}

fn pg_startup_quote(text string) string {
	return "'" + text.replace("'", "''") + "'"
}

fn pg_startup_reply(mut db vsql.Connection, database string, statement PgStartupStatement) !PgwireReply {
	db.authorize_access(vsql.SqlAccess{ operation: 'query' })!
	current := pg_catalog_label(db.current_schema_name())
	match statement.kind {
		.current_schema {
			return pg_browser_result(['current_schema'], [19], [[current]])
		}
		.set_config_schema, .set_search_path {
			if statement.kind == .set_search_path || current != statement.schema {
				db.query('SET SCHEMA ' + pg_startup_quote(statement.schema))!
				if statement.kind == .set_config_schema {
					path := '"' + statement.schema.replace('"', '""') + '"'
					return pg_browser_result(['set_config'], [25], [[path]])
				}
			}
			if statement.kind == .set_search_path {
				return PgwireReply{ tag: 'SET' }
			}
			return pg_browser_result(['set_config'], [25], [])
		}
		.database_version {
			return pg_browser_result(['current_database', 'current_setting'], [19, 25],
				[[database, pg_server_version_num]])
		}
		.postgis_types {
			// The extension catalog has no PostgreSQL-managed PostGIS types.
			return pg_browser_result(['oid', 'typname'], [26, 19], [])
		}
		.enum_types, .vector_types {
			return pg_browser_result(['oid', 'typarray', 'typname'], [25, 25, 19], [])
		}
		.disable_seqscan_sync {
			// The probe's predicate compares the PostgreSQL backend PID with zero.
			return pg_browser_result(['set_config'], [25], [])
		}
		.timeout {
			// Acknowledge client initialization as pg_dump's SET already does.
			// PollyDB currently has no execution cancellation deadline.
			return PgwireReply{ tag: 'SET' }
		}
	}
}
