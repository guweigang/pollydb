// Adapted from vsql, copyright 2021 Elliot Chance. See vsql/LICENSE.
module pollypg

import net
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
pub type PgDatabaseNames = fn () ![]string

pub struct PgDatabaseSession {
pub:
	connection          &vsql.Connection @[required]
	names               []string
	on_session_closed   ?PgDatabaseSessionClosed
	list_database_names ?PgDatabaseNames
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
pub fn serve_pg_sessions(mut listener net.TcpListener, open_session PgDatabaseSessionFactory, verbose bool) ! {
	println('PostgreSQL listening on ${listener.addr()!}')
	serve_pgwire(mut listener, open_session, verbose)!
}

// pg_simple_query supplies a source row for the adapter's SELECT without FROM.
fn pg_simple_query(query string) string {
	upper := query.to_upper()
	if upper.trim_space().starts_with('SELECT ') && !upper.contains('FROM') {
		return query.trim('; ') + ' FROM singlerow;'
	}
	return query
}

fn configure_pg_database(mut db vsql.Connection, name string, session PgDatabaseSession) ! {
	register_pg_functions(mut db)!
	register_pg_database_identity(mut db, name, session.names, session.list_database_names)!
	register_pg_catalog(mut db)!
}
