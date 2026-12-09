module pollypg

import vsql

// pg_dumpall discovers roles and databases through the same Meta projections
// as psql. PostgreSQL's role configuration dump carries PollyHub-specific
// privileges as named compatibility settings instead of projecting them as
// misleading PostgreSQL privilege bits.
fn (session PgwireSession) dumpall_query(mut db vsql.Connection, query string) !PgwireReply {
	if query.starts_with('select oid, rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb,')
		&& query.contains('as is_current_user from pg_authid ') {
		return pg_error('0A000', 'use pg_dumpall --no-role-passwords with PollyDB')
	}
	if query.starts_with('select oid, rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb,')
		&& query.contains('as is_current_user from pg_roles ') {
		provider := session.handle.list_catalog_roles or {
			return pg_error('0A000', 'the SQL listener has no registered role catalog')
		}
		mut rows := [][]string{}
		for role in provider()! {
			if role.name == 'polly.system' {
				continue
			}
			if role.name.starts_with('pg_') {
				return pg_error('0A000', 'pg_dumpall reserves the pg_ role prefix: ${role.name}')
			}
			admin := if role.sysadmin { 't' } else { 'f' }
			rows << [role.oid.str(), role.name, admin, 'f', admin, admin,
				if role.login_enabled { 't' } else { 'f' }, '-1', pg_dump_null, pg_dump_null, 'f',
				'f', pg_dump_null, if role.name == session.user { 't' } else { 'f' }]
		}
		return dump_result('oid rolname rolsuper rolinherit rolcreaterole rolcreatedb rolcanlogin rolconnlimit rolpassword rolvaliduntil rolreplication rolbypassrls rolcomment is_current_user',
			rows)
	}
	if query == "select datname from pg_database d where datallowconn and datconnlimit != -2 order by (datname <> 'template1'), datname" {
		mut databases := db.query('SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY datname')!
		mut rows := [][]string{}
		for row in databases {
			rows << [row.get_string('DATNAME')!]
		}
		return dump_result('datname', rows)
	}
	owner := query.starts_with('select unnest(setconfig) from pg_db_role_setting where setrole = 0 and setdatabase =')
	grants := query.starts_with('select rolname, unnest(setconfig) from pg_db_role_setting s, pg_roles r where setrole = r.oid and setdatabase =')
	if owner || grants {
		fields := if owner { 'unnest' } else { 'rolname unnest' }
		oid := query.all_after_last('setdatabase = ').all_before('::').trim("'").i64()
		if provider := session.handle.list_dump_settings {
			settings := provider()!
			if settings.oid != 0 && oid == settings.oid {
				if owner {
					return dump_result(fields, [['pollydb.owner=${settings.owner}']])
				}
				return dump_result(fields, settings.grants.map([it.name, 'pollydb.access=${it.role}']))
			}
		}
		return dump_result(fields, [])
	}
	return PgwireReply{}
}
