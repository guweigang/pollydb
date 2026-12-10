module pollypg

import vsql

pub struct PgCatalogDatabase {
pub:
	oid            i64
	name           string
	owner_oid      i64
	allowconn      bool
	connect_roles  []string
	public_connect bool
}

pub struct PgCatalogRole {
pub:
	oid       i64
	name      string
	can_login bool
	login_enabled bool
	sysadmin  bool
}

pub type PgCatalogDatabases = fn () ![]PgCatalogDatabase
pub type PgCatalogRoles = fn () ![]PgCatalogRole
pub type PgCatalogRoleName = fn (i64) !(string, bool)

const pg_database_query = "
	SELECT database_oid AS oid,
	       connection_name AS datname,
	       owner_oid AS datdba,
	       CAST(6 AS INTEGER) AS encoding,
	       FALSE AS datistemplate,
	       allow_connection AS datallowconn,
	       CAST(-1 AS INTEGER) AS datconnlimit,
	       'c' AS datlocprovider,
	       'C' AS datcollate,
	       'C' AS datctype,
	       CAST(NULL AS VARCHAR(255)) AS daticulocale,
	       CAST(NULL AS VARCHAR(255)) AS daticurules,
	       access_list AS datacl
	FROM pg_catalog.polly_database_source"

const pg_roles_query = '
	SELECT role_name AS rolname,
	       is_sysadmin AS rolsuper,
	       FALSE AS rolinherit,
	       is_sysadmin AS rolcreaterole,
	       is_sysadmin AS rolcreatedb,
	       can_login AS rolcanlogin,
	       FALSE AS rolreplication,
	       CAST(-1 AS INTEGER) AS rolconnlimit,
	       password_mask AS rolpassword,
	       CAST(NULL AS TIMESTAMP WITH TIME ZONE) AS rolvaliduntil,
	       FALSE AS rolbypassrls,
	       CAST(NULL AS VARCHAR(255)) AS rolconfig,
	       role_oid AS oid
	FROM pg_catalog.polly_role_source'

fn register_cluster_catalog(mut db vsql.Connection, session PgDatabaseSession) ! {
	if databases := session.list_catalog_databases {
		register_catalog_database_functions(mut db)!
		db.register_private_virtual_table('CREATE TABLE pg_catalog.polly_database_source
			(database_oid BIGINT, connection_name VARCHAR(63), owner_oid BIGINT, allow_connection BOOLEAN, access_list VARCHAR(255))',
			fn [databases] (mut table vsql.VirtualTable) ! {
				for item in databases()! {
					table.next_values([
						vsql.new_bigint_value(item.oid),
						vsql.new_varchar_value(item.name),
						vsql.new_bigint_value(item.owner_oid),
						vsql.new_boolean_value(item.allowconn),
						vsql.new_varchar_value(pg_database_acl(item)),
					])
				}
				table.done()
			})!
		types := {
			'oid':            26
			'datname':        19
			'datdba':         26
			'encoding':       23
			'datistemplate':  16
			'datallowconn':   16
			'datconnlimit':   23
			'datlocprovider': 18
			'datcollate':     25
			'datctype':       25
			'daticulocale':   25
			'daticurules':    25
			'datacl':         1034
		}
		for name in ['pg_catalog.pg_database', 'pg_database'] {
			db.register_builtin_view(name, pg_database_query, types)!
		}
	}
	if roles := session.list_catalog_roles {
		lookup := pg_catalog_role_lookup(session) or { return }
		register_catalog_role_function(mut db, lookup)!
		db.register_private_virtual_table('CREATE TABLE pg_catalog.polly_role_source
			(role_oid BIGINT, role_name VARCHAR(63), is_sysadmin BOOLEAN, can_login BOOLEAN, password_mask VARCHAR(8))',
			fn [roles] (mut table vsql.VirtualTable) ! {
				for item in roles()! {
					table.next_values([
						vsql.new_bigint_value(item.oid),
						vsql.new_varchar_value(item.name),
						vsql.new_boolean_value(item.sysadmin),
						vsql.new_boolean_value(item.can_login),
						vsql.new_varchar_value('********'),
					])
				}
				table.done()
			})!
		types := {
			'rolname':        19
			'rolsuper':       16
			'rolinherit':     16
			'rolcreaterole':  16
			'rolcreatedb':    16
			'rolcanlogin':    16
			'rolreplication': 16
			'rolconnlimit':   23
			'rolpassword':    25
			'rolvaliduntil':  1184
			'rolbypassrls':   16
			'rolconfig':      1009
			'oid':            26
		}
		for name in ['pg_catalog.pg_roles', 'pg_roles'] {
			db.register_builtin_view(name, pg_roles_query, types)!
		}
	}
}


fn pg_catalog_role_lookup(session PgDatabaseSession) ?PgCatalogRoleName {
	if lookup := session.lookup_catalog_role {
		return lookup
	}
	roles := session.list_catalog_roles or { return none }
	return fn [roles] (oid i64) !(string, bool) {
		for role in roles()! {
			if role.oid == oid {
				return role.name, true
			}
		}
		return '', false
	}
}
