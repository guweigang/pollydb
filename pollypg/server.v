// Adapted from vsql, copyright 2021 Elliot Chance. See vsql/LICENSE.
module pollypg

import net
import sync
import vsql

pub type PgConnectionFactory = fn () !&vsql.Connection
pub type PgDatabaseFactory = fn (string) !&vsql.Connection
pub type PgDatabaseSessionClosed = fn (string, i64)

pub struct PgDatabaseRouter {
pub:
	names             []string
	open_database     PgDatabaseFactory @[required]
	on_session_closed ?PgDatabaseSessionClosed
}

pub type PgDatabaseSessionFactory = fn (string) !PgDatabaseSession
pub type PgPasswordVerifier = fn (string) !string
pub type PgAuthenticatedSessionFactory = fn (string, string) !PgDatabaseSession
pub type PgAuthenticationFailure = fn (string)

pub type PgDatabaseNames = fn () ![]string

pub struct PgDumpDatabaseGrant {
pub:
	name string
	role string
}

pub struct PgDumpDatabaseSettings {
pub:
	oid i64
	owner string
	grants []PgDumpDatabaseGrant
}

pub type PgDumpSettingsProvider = fn () !PgDumpDatabaseSettings

pub struct PgDatabaseSession {
pub:
	connection             &vsql.Connection @[required]
	names                  []string
	on_session_closed      ?PgDatabaseSessionClosed
	list_database_names    ?PgDatabaseNames
	list_catalog_databases ?PgCatalogDatabases
	list_catalog_roles     ?PgCatalogRoles
	lookup_catalog_role    ?PgCatalogRoleName
	list_dump_settings ?PgDumpSettingsProvider
}

pub struct PgServerOptions {
pub:
	port    int
	verbose bool
}

// serve_pg runs the PostgreSQL adapter on loopback. Each client
// receives its own SQL connection from open_connection.
pub fn serve_pg(options PgServerOptions, open_connection PgConnectionFactory) ! {
	mut listener := listen_pg(options.port)!
	defer {
		listener.close() or {}
	}
	serve_pg_listener(mut listener, open_connection, options.verbose)!
}

// listen_pg binds a loopback listener for the PostgreSQL adapter.
pub fn listen_pg(port int) !&net.TcpListener {
	return net.listen_tcp(.ip, '127.0.0.1:${port}')
}

// serve_pg_listener runs a single-database service on a caller-owned listener.
pub fn serve_pg_listener(mut listener net.TcpListener, open_connection PgConnectionFactory, verbose bool) ! {
	router := PgDatabaseRouter{
		open_database: fn [open_connection] (_ string) !&vsql.Connection {
			return open_connection()
		}
	}
	serve_pg_databases(mut listener, router, verbose)!
}

// serve_pg_databases routes each startup message to a database by name.
pub fn serve_pg_databases(mut listener net.TcpListener, router PgDatabaseRouter, verbose bool) ! {
	open_session := fn [router] (name string) !PgDatabaseSession {
		return PgDatabaseSession{
			connection:        router.open_database(name)!
			names:             router.names
			on_session_closed: router.on_session_closed
		}
	}
	serve_pg_sessions(mut listener, open_session, verbose)!
}

// serve_pg_sessions resolves the requested database when each client connects.
pub fn serve_pg_sessions(mut listener net.TcpListener, open_session PgDatabaseSessionFactory, verbose bool, gates ...&sync.RwMutex) ! {
	println('PostgreSQL listening on ${listener.addr()!}')
	serve_pgwire(mut listener, open_session, verbose, if gates.len > 0 { ?&sync.RwMutex(gates[0]) } else { none })!
}

pub fn serve_pg_authenticated(mut listener net.TcpListener, open_session PgAuthenticatedSessionFactory, verifier PgPasswordVerifier, audit_failure PgAuthenticationFailure, gates ...&sync.RwMutex) ! {
	println('PostgreSQL listening on ${listener.addr()!}')
	serve_pgwire_authenticated(mut listener, open_session, verifier, audit_failure, if gates.len > 0 { ?&sync.RwMutex(gates[0]) } else { none })!
}

fn pg_simple_query(statement string) string {
	normalized := pg_browser_normalize(statement)
	// V's db.pg opens pooled transactions with this spelling. PollyTree already
	// pins the transaction to a single snapshot and checks the head at commit.
	if normalized.trim_right(';').trim_space().to_lower_ascii() == 'begin transaction isolation level repeatable read' {
		return 'BEGIN'
	}
	prefix := 'select c.reltuples::bigint from pg_catalog.pg_class c '
	if normalized.to_lower_ascii().starts_with(prefix) {
		return 'SELECT CAST(c.reltuples AS BIGINT) AS reltuples FROM pg_catalog.pg_class c ' + normalized[prefix.len..]
	}
	if listing := pg_table_browser_listing(statement) {
		return listing
	}
	if listing := pg_object_browser_listing(statement) {
		return listing
	}
	if help := pg_catalog_help(statement) {
		return help
	}
	return pg_lower_table_description(statement)
}

fn configure_pg_database(mut db vsql.Connection, name string, session PgDatabaseSession) !PgObjectCatalogIdentity {
	db.use_pg_ordering()
	db.use_pg_identifiers()
	register_pg_functions(mut db)!
	register_pg_database_identity(mut db, name, session.names, session.list_database_names)!
	mut owner_oid := i64(0)
	if databases := session.list_catalog_databases {
		for entry in databases()! {
			if entry.name == name {
				owner_oid = entry.owner_oid
				break
			}
		}
	}
	register_pg_catalog(mut db, owner_oid)!
	register_cluster_catalog(mut db, session)!
	return PgObjectCatalogIdentity{ owner_oid: owner_oid, lookup: pg_catalog_role_lookup(session) }
}
