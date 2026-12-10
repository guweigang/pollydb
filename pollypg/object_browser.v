module pollypg

import vsql

enum PgObjectListingKind {
	routines
	triggers
	types
	extensions
}

struct PgObjectListing {
	kind         PgObjectListingKind
	schema       ?string
	routine_kind string
}

struct PgObjectCatalogIdentity {
	owner_oid i64
	lookup    ?PgCatalogRoleName
}

// TablePro's object browser uses PostgreSQL expressions such as ordered array
// aggregates and trigger bit masks. Lower those listing probes to the columns
// PollyDB actually exposes in its catalogs.
fn pg_object_listing_probe(statement string) ?PgObjectListing {
	text := pg_browser_normalize(statement)
	lower := text.to_lower_ascii()
	schema := pg_browser_literal(text, lower, ' n.nspname = ')
	if lower.starts_with('select p.oid::text as identity, p.proname as name, n.nspname as schema,')
		&& lower.contains('pg_catalog.pg_get_function_identity_arguments(p.oid)')
		&& lower.contains('from pg_catalog.pg_proc p join pg_catalog.pg_namespace n')
		&& lower.ends_with('order by p.proname, arguments') {
		routine_kind := if lower.contains("p.prokind = 'p'") {
			'p'
		} else if lower.contains("p.prokind = 'f'") {
			'f'
		} else {
			''
		}
		return PgObjectListing{ kind: .routines, schema: schema, routine_kind: routine_kind }
	}
	if lower.starts_with('select t.tgname as name, c.relname as table_name, n.nspname as schema,')
		&& lower.contains('pg_catalog.pg_get_triggerdef(t.oid) as definition')
		&& lower.contains('from pg_catalog.pg_trigger t join pg_catalog.pg_class c')
		&& lower.ends_with('order by c.relname, t.tgname') {
		return PgObjectListing{ kind: .triggers, schema: schema }
	}
	if lower.starts_with('select t.oid::text as identity, t.typname as name, n.nspname as schema,')
		&& lower.contains('from pg_catalog.pg_enum e')
		&& lower.contains('from pg_catalog.pg_type t join pg_catalog.pg_namespace n')
		&& lower.contains('where t.typtype in')
		&& lower.contains(' as spelling,') {
		return PgObjectListing{ kind: .types, schema: schema }
	}
	if lower.starts_with('select e.oid::pg_catalog.text, e.extname, n.nspname, e.extversion, e.extrelocatable,')
		&& lower.contains("pg_catalog.obj_description(e.oid, 'pg_extension')")
		&& lower.ends_with('from pg_catalog.pg_extension e join pg_catalog.pg_namespace n on n.oid = e.extnamespace order by e.extname') {
		return PgObjectListing{ kind: .extensions, schema: schema }
	}
	return none
}

fn pg_object_browser_listing(statement string) ?string {
	probe := pg_object_listing_probe(statement) or { return none }
	scope := if schema := probe.schema {
		'n.nspname = ' + pg_startup_quote(schema)
	} else {
		"n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'"
	}
	match probe.kind {
		.routines {
			kind := if probe.routine_kind == '' {
				"p.prokind IN ('f', 'p')"
			} else {
				"p.prokind = '${probe.routine_kind}'"
			}
			return "SELECT CAST(p.oid AS VARCHAR(4096)) AS \"identity\", p.proname AS \"name\", n.nspname AS \"schema\",
			'(' || p.polly_arguments || ')' AS \"arguments\", p.polly_result AS \"result\",
			l.lanname AS \"language\", p.prokind AS \"kind\", 'VOLATILE' AS \"volatility\",
			'INVOKER' AS \"security\", pg_catalog.pg_get_userbyid(p.proowner) AS \"owner\"
			FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
			JOIN pg_catalog.pg_language l ON l.oid = p.prolang
			WHERE (${scope}) AND ${kind} ORDER BY p.proname, \"arguments\""
		}
		.triggers {
			return "SELECT t.tgname AS name, c.relname AS table_name, n.nspname AS schema,
			CAST(NULL AS VARCHAR(4096)) AS timing, CAST(NULL AS VARCHAR(4096)) AS event,
			CAST(NULL AS VARCHAR(4096)) AS orientation, t.tgenabled <> 'D' AS enabled,
			CAST(NULL AS VARCHAR(4096)) AS definition, CAST(NULL AS VARCHAR(4096)) AS owner
			FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
			JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
			WHERE (${scope}) AND NOT t.tgisinternal ORDER BY c.relname, t.tgname"
		}
		.types {
			return "SELECT CAST(t.oid AS VARCHAR(4096)) AS \"identity\", t.typname AS name, n.nspname AS schema,
			t.typtype AS kind, CAST(NULL AS VARCHAR(4096)) AS owner, CAST(NULL AS VARCHAR(4096)) AS comment,
			CAST(NULL AS VARCHAR(4096)) AS enum_labels, CAST(NULL AS VARCHAR(4096)) AS field_names,
			CAST(NULL AS VARCHAR(4096)) AS field_types, CAST(NULL AS VARCHAR(4096)) AS field_collations,
			CAST(NULL AS VARCHAR(4096)) AS base_type, CAST(NULL AS VARCHAR(4096)) AS collation,
			CAST(t.typnotnull AS VARCHAR(4096)) AS not_null, t.typdefault AS default_value,
			CAST(NULL AS VARCHAR(4096)) AS constraint_names, CAST(NULL AS VARCHAR(4096)) AS constraint_definitions,
			CAST(NULL AS VARCHAR(4096)) AS range_subtype, CAST(NULL AS VARCHAR(4096)) AS range_canonical,
			CAST(NULL AS VARCHAR(4096)) AS range_subtype_diff, CAST(NULL AS VARCHAR(4096)) AS range_opclass,
			CAST(NULL AS VARCHAR(4096)) AS range_collation, CAST(NULL AS VARCHAR(4096)) AS range_multirange,
			CAST(NULL AS VARCHAR(4096)) AS spelling, CAST(NULL AS VARCHAR(4096)) AS constraint_validated
			FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
			WHERE (${scope}) AND t.typtype IN ('e', 'c', 'd', 'r') ORDER BY n.nspname, t.typname"
		}
		.extensions {
			return 'SELECT CAST(ext.oid AS VARCHAR(4096)) AS oid, ext.extname, n.nspname, ext.extversion,
			ext.extrelocatable, pg_catalog.pg_get_userbyid(ext.extowner) AS owner,
			CAST(NULL AS VARCHAR(4096)) AS comment
			FROM pg_catalog.pg_extension ext JOIN pg_catalog.pg_namespace n ON n.oid = ext.extnamespace
			ORDER BY ext.extname'
		}
	}
}

// Object-browser statements use the same live registrations as pg_proc. The
// other three catalogs have no user objects on the supported engines.
fn pg_read_object_listing(mut db vsql.Connection, probe PgObjectListing, identity PgObjectCatalogIdentity) !PgwireReply {
	db.pg_authorize_catalog_read()!
	reply := match probe.kind {
		.routines { pg_object_routine_listing(db, probe, identity)! }
		.triggers {
			pg_browser_result(['name', 'table_name', 'schema', 'timing', 'event', 'orientation',
				'enabled', 'definition', 'owner'], [19, 19, 19, 25, 25, 25, 16, 25, 19], [])
		}
		.types {
			pg_browser_result(['identity', 'name', 'schema', 'kind', 'owner', 'comment', 'enum_labels',
				'field_names', 'field_types', 'field_collations', 'base_type', 'collation', 'not_null',
				'default_value', 'constraint_names', 'constraint_definitions', 'range_subtype',
				'range_canonical', 'range_subtype_diff', 'range_opclass', 'range_collation',
				'range_multirange', 'spelling', 'constraint_validated'],
				[25, 19, 19, 25, 19, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25, 25,
					25, 25, 25, 25], [])
		}
		.extensions {
			pg_browser_result(['oid', 'extname', 'nspname', 'extversion', 'extrelocatable',
				'pg_get_userbyid', 'obj_description'], [25, 19, 19, 25, 16, 19, 25], [])
		}
	}
	db.pg_report_catalog_read(true)!
	return reply
}

fn pg_object_routine_listing(db &vsql.Connection, probe PgObjectListing, identity PgObjectCatalogIdentity) !PgwireReply {
	mut rows := [][]string{}
	if probe.routine_kind != 'p' {
		for item in pg_catalog_routines(db)! {
			schema := pg_catalog_label(item.routine.schema)
			if filter := probe.schema {
				if schema != filter {
					continue
				}
			} else if schema.starts_with('pg_') || schema == 'information_schema' {
				continue
			}
			if !item.routine.aggregate {
				rows << [item.oid.str(), pg_catalog_label(item.routine.name), schema,
					'(${item.arguments})', item.result, 'internal', 'f', 'VOLATILE', 'INVOKER']
			}
		}
	}
	if rows.len > 0 {
		mut owner := 'unknown (OID=${identity.owner_oid})'
		if lookup := identity.lookup {
			name, found := lookup(identity.owner_oid)!
			if found {
				owner = name
			}
		}
		for mut row in rows {
			row << owner
		}
		rows.sort_with_compare(fn (left &[]string, right &[]string) int {
			result := compare_strings((*left)[1], (*right)[1])
			return if result == 0 { compare_strings((*left)[3], (*right)[3]) } else { result }
		})
	}
	return pg_browser_result(['identity', 'name', 'schema', 'arguments', 'result', 'language',
		'kind', 'volatility', 'security', 'owner'],
		[25, 19, 19, 25, 25, 19, 18, 25, 25, 19], rows)
}
