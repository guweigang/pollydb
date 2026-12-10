module pollypg

import vsql

struct PgTableListing {
	filter      string
	schema      ?string
	owners      bool
	with_schema bool
	temporary   bool
}

const pg_temp_table_listing = "select c.relname as table_name, case c.relkind when 'p' then 'partitioned table' when 'v' then 'view' else 'base table' end as table_type, pg_catalog.obj_description(c.oid, 'pg_class') as table_comment, case when c.relkind = 'p' then (select pg_catalog.count(*) from pg_catalog.pg_inherits ci where ci.inhparent = c.oid) end as partition_count, n.nspname as schema_name from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace where c.relnamespace = pg_catalog.pg_my_temp_schema() and c.relkind in ('r', 'p', 'v') order by c.relname"

// Map the desktop table-listing probe to the same live catalogs that serve
// psql. There are no PostgreSQL temporary or partitioned relations, object
// grants, or sequence ownership dependencies to include in this listing.
fn pg_table_listing_probe(statement string) ?PgTableListing {
	normalized := pg_browser_normalize(statement)
	lower := normalized.to_lower_ascii()
	if lower == pg_temp_table_listing {
		return PgTableListing{ with_schema: true, temporary: true }
	}
	from := 'from (select rc.oid, rc.relname, rc.relkind, rc.relowner, n.oid as nspoid, n.nspname from pg_catalog.pg_class rc join pg_catalog.pg_namespace n on n.oid = rc.relnamespace where '
	if !lower.starts_with('select c.relname as table_name,')
		|| !lower.contains(' as partition_count')
		|| !lower.contains('where c.nspoid <> pg_catalog.pg_my_temp_schema()')
		|| !lower.contains('pg_catalog.has_table_privilege(c.oid,')
		|| !lower.contains(from)
		|| !lower.ends_with('order by table_name') && !lower.ends_with('order by schema_name, table_name') {
		return none
	}
	begin := lower.index(from) or { return none }
	scope_start := begin + from.len
	scope_end := lower.index_after(' and rc.relkind in', scope_start) or { return none }
	scope := normalized[scope_start..scope_end]
	filter := if scope.to_lower().starts_with('n.nspname in ( select schema_name from information_schema.schemata ') {
		"n.nspname <> 'pg_catalog' AND n.nspname <> 'information_schema'"
	} else if scope.to_lower().starts_with('n.nspname = ') || scope.to_lower().starts_with('n.nspname in (') {
		scope
	} else {
		return none
	}
	schema := pg_browser_literal(normalized, lower, from + 'n.nspname = ')
	return PgTableListing{
		filter:      filter
		schema:      if name := schema {
			if scope == 'n.nspname = ' + pg_startup_quote(name) { ?string(name) } else { none }
		} else {
			none
		}
		owners:      lower.contains(' as owned_by_table') && lower.contains(' as owned_by_column')
		with_schema: lower.ends_with('order by schema_name, table_name')
	}
}

fn pg_table_browser_listing(statement string) ?string {
	probe := pg_table_listing_probe(statement) or { return none }
	if probe.temporary {
		return none
	}

	mut projection := "c.relname AS table_name, CASE c.relkind WHEN 'v' THEN 'VIEW'
		WHEN 'S' THEN 'SEQUENCE' ELSE 'BASE TABLE' END AS table_type,
		CAST(NULL AS VARCHAR(1024)) AS table_comment, CAST(NULL AS BIGINT) AS partition_count"
	if probe.owners {
		projection += ', CAST(NULL AS VARCHAR(256)) AS owned_by_table, CAST(NULL AS VARCHAR(256)) AS owned_by_column'
	}
	if probe.with_schema {
		projection += ', n.nspname AS schema_name'
	}
	kinds := if probe.owners { "'r','v','S'" } else { "'r','v'" }
	order := if probe.with_schema { 'n.nspname, c.relname' } else { 'c.relname' }
	return 'SELECT ${projection} FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n
		ON c.relnamespace = n.oid WHERE (${probe.filter}) AND c.relkind IN (${kinds}) ORDER BY ${order}'
}

fn pg_direct_table_listing(statement string) ?PgTableListing {
	probe := pg_table_listing_probe(statement) or { return none }
	if probe.temporary || probe.schema != none {
		return probe
	}
	return none
}

fn pg_read_table_listing(mut db vsql.Connection, probe PgTableListing) !PgwireReply {
	db.pg_authorize_catalog_read()!
	mut rows := [][]string{}
	if schema := probe.schema {
		rows = pg_project_table_listing(mut db, probe, schema) or {
			db.pg_report_catalog_read(false)!
			return err
		}
	}
	db.pg_report_catalog_read(true)!
	mut names := ['table_name', 'table_type', 'table_comment', 'partition_count']
	mut types := [19, 25, 25, 20]
	if probe.owners {
		names << ['owned_by_table', 'owned_by_column']
		types << [19, 19]
	}
	if probe.with_schema {
		names << 'schema_name'
		types << 19
	}
	return pg_browser_result(names, types, rows)
}

fn pg_project_table_listing(mut db vsql.Connection, probe PgTableListing, schema string) ![][]string {
	mut catalog := db.catalog()
	schemas := catalog.schemas()!.map(it.name).filter(pg_catalog_label(it) == schema)
	mut rows := [][]string{}
	for table in catalog.catalog_tables()! {
		if table.name.schema_name in schemas {
			kind := if table.is_virtual { 'VIEW' } else { 'BASE TABLE' }
			rows << pg_table_listing_row(probe, table.name, kind, schema)
		}
	}
	for name in catalog.visible_view_names() {
		if name.schema_name in schemas {
			rows << pg_table_listing_row(probe, name, 'VIEW', schema)
		}
	}
	if probe.owners {
		for sequence in catalog.sequence_definitions()! {
			if sequence.name.schema_name in schemas {
				rows << pg_table_listing_row(probe, sequence.name, 'SEQUENCE', schema)
			}
		}
	}
	rows.sort_with_compare(fn (left &[]string, right &[]string) int {
		return compare_strings((*left)[0], (*right)[0])
	})
	return rows
}

fn pg_table_listing_row(probe PgTableListing, name vsql.Identifier, kind string, schema string) []string {
	mut row := [pg_catalog_label(name.entity_name), kind, pg_dump_null, pg_dump_null]
	if probe.owners {
		row << [pg_dump_null, pg_dump_null]
	}
	if probe.with_schema {
		row << schema
	}
	return row
}
