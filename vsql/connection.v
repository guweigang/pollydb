module vsql

import core
import time

pub const default_schema_name = 'PUBLIC'

// CatalogConnection holds the SQL state for a catalog.
@[heap]
pub struct CatalogConnection {
	catalog_name string
mut:
	storage                  &Storage = unsafe { nil }
	backend                  ?Backend
	backend_state            TransactionState
	transaction_writes       bool
	transaction_branch_write bool
	projecting_relations     bool
	statement_relations      ?[]CatalogRelation
	savepoints               []SqlSavepoint
	// virtual_tables can be created independent from the physical schema.
	virtual_tables  map[string]VirtualTable
	virtual_schemas map[string]bool
	builtin_views   map[string]ViewDefinition
}

// Connection executes SQL over a catalog opened with open_backend or open_memory.
@[heap]
pub struct Connection {
mut:
	catalogs            map[string]&CatalogConnection
	active_cursor       ?&QueryCursor
	explaining          bool
	parse_cache         &core.FifoCache[SqlParse] = &core.FifoCache[SqlParse]{ capacity: 128 }
	pg_inference        ?&PgTypeInference
	pg_sort_order       bool
	pg_identifiers      bool
	pg_read_only        bool
	pg_shared_snapshot  bool
	tx_isolation        TransactionIsolationLevel
	tx_has_executed     bool
	view_expansion      []string
	view_dependencies   ?&ViewDependencies
	scalar_scope        ?&ScalarQueryScope
	builtin_view_scope  bool
	common_tables       map[string]BoundCommonTable
	strict_column_scope bool
	committed_writes    i64
	// funcs are initialized when the connection opens.
	funcs []Func
	builtin_func_count int
	// cast_rules are use for CAST() (see cast.v)
	cast_rules map[string]CastFunc
	// unary_operators and binary_operators are for operators (see operators.v)
	unary_operators  map[string]UnaryOperatorFunc
	binary_operators map[string]BinaryOperatorFunc
	// current_schema is where to search for unqualified table names. It will
	// have an initial value of 'PUBLIC'.
	current_schema string
	// current_catalog is the default catalog for unqualified names.
	current_catalog         string
	catalog_display_name    string
	create_database_handler ?CreateDatabaseHandler
	mount_database_handler ?MountDatabaseHandler
	access_handler          ?SqlAccessHandler
	access_result_handler   ?SqlAccessResultHandler
	access_batch_result_handler ?SqlAccessBatchResultHandler
	access_audit_batch      ?&SqlAccessAuditBatch
	peer_access_handler     ?SqlPeerAccessHandler
	current_branch_provider ?SqlCurrentBranch
	pending_access          []SqlAccess
	security_handler        ?SecurityHandler
	commit_message_handler  ?CommitMessageHandler
	branch_change_handler   ?BranchChangeHandler
pub mut:
	// sql_clock returns the SQL wall time and its signed UTC offset in minutes.
	// V 0.5.3 can confuse a callback named now with time.now() in string interpolation.
	sql_clock fn () (time.Time, i16) @[required]
	// warnings are SQLSTATE errors that do not stop the execution. For example,
	// if a value must be truncated during a runtime CAST.
	//
	// Warnings are not ever reset, although only 100 of the most recent warnings
	// are retained. This is to be able to collect all warnings during some
	// arbitrary process defined by the application. Instead, you should call
	// clear_warnings() before starting a block of work.
	warnings []IError
}

// open_memory opens a standalone in-memory SQL catalog.
pub fn open_memory() !&Connection {
	mut conn := new_sql_connection(':memory:')!
	conn.add_memory_catalog(conn.current_catalog)!
	return conn
}

fn new_sql_connection(catalog_name string) !&Connection {
	mut conn := &Connection{
		current_catalog: catalog_name
		current_schema:  default_schema_name
		sql_clock:       local_sql_clock()
	}
	register_builtin_funcs(mut conn)!
	conn.builtin_func_count = conn.funcs.len
	register_operators(mut conn)
	return conn
}

// set_catalog_display_name changes the name reported by CURRENT_CATALOG.
pub fn (mut conn Connection) set_catalog_display_name(name string) {
	conn.catalog_display_name = name
}

// set_time_zone sets the connection clock to an IANA time zone or Local.
pub fn (mut conn Connection) set_time_zone(name string) ! {
	location := time.load_location(name)!
	old_clock := conn.sql_clock
	conn.sql_clock = sql_clock_for_location(location)
	core.destroy_closure(voidptr(old_clock))
}

// add_memory_catalog creates a catalog in a standalone in-memory connection.
pub fn (mut conn Connection) add_memory_catalog(catalog_name string) ! {
	if current := conn.catalogs[conn.current_catalog] {
		if current.backend != none {
			return error('cannot add an in-memory catalog to a hosted SQL connection')
		}
	}
	if catalog_name in conn.catalogs {
		return error('catalog already exists: ${catalog_name}')
	}
	mut storage := new_storage(new_btree(new_memory_pager(), 4096))
	storage.create_schema(default_schema_name)!
	conn.catalogs[catalog_name] = &CatalogConnection{
		catalog_name: catalog_name
		storage:      storage
	}
	conn.current_catalog = catalog_name
	return
}

// prepare returns a precompiled statement that can be executed multiple times
// with different provided parameters.
pub fn (mut conn Connection) prepare(sql_stmt string) !PreparedStmt {
	return conn.prepare_with_identifiers(sql_stmt, conn.pg_identifiers)
}

fn (mut conn Connection) prepare_with_identifiers(sql_stmt string, pg_identifiers bool) !PreparedStmt {
	prepared, _ := conn.prepare_cached(sql_stmt, false, pg_identifiers)!
	return prepared
}

fn (mut conn Connection) prepare_tokens(input []Token, source string, pg_identifiers bool) !PreparedStmt {
	t := start_timer()
	mut tokens := input

	// EXPLAIN is super helpful, but not part of the SQL standard so we only
	// treat it as a prefix that is trimmed off before parsing.
	mut explain := false
	if tokens.len == 0 {
		return sqlstate_42601('empty SQL statement')
	}
	if tokens[0].sym.v is IdentifierChain {
		if tokens[0].sym.v.identifier.to_upper() == 'EXPLAIN' {
			explain = true
			tokens = tokens[1..].clone()
		}
	}
	if tokens.len == 0 {
		return sqlstate_42601('missing statement after EXPLAIN')
	}

	if tokens.len > 0 && tokens[0].token == token_truncate {
		stmt := parse_truncate_table(if pg_identifiers { pg_identifier_tokens(tokens)! } else { tokens })!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}
	if tokens.len > 0 && tokens[0].token == token_copy {
		return error_with_code('COPY streaming requires the PostgreSQL simple query protocol', sqlstate_to_int('0A000'))
	}
	primary_key := parse_pg_primary_key(if pg_identifiers && tokens[0].token == token_alter {
		pg_identifier_tokens(tokens)!
	} else {
		tokens
	})!
	if primary_key.add != none {
		return PreparedStmt{primary_key, map[string]Value{}, explain, &conn, t.elapsed()}
	}
	savepoint := parse_savepoint_statement(tokens)!
	if savepoint.name != '' {
		return PreparedStmt{savepoint, map[string]Value{}, explain, &conn, t.elapsed()}
	}
	if feature := unsupported_pg_object_ddl(tokens) {
		return error_with_code('PostgreSQL ${feature} are not supported by PollyDB',
			sqlstate_to_int('0A000'))
	}

	if tokens.len >= 3 && ((tokens[0].token in [token_create, token_alter] && security_keyword(tokens[1], 'ROLE'))
		|| (tokens[0].token == token_alter && security_keyword(tokens[1], 'DATABASE'))) {
		stmt := parse_pg_instance_security(tokens)!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}
	if is_security_statement(tokens) {
		stmt := parse_security_statement(tokens)!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}

	if tokens.len >= 2 && (database_keyword(tokens[0],'ATTACH') || database_keyword(tokens[0],'DETACH')) && database_keyword(tokens[1],'DATABASE') {
		if tokens.len != 3 { return sqlstate_42601('expected a single database name') }
		stmt := parse_create_database(tokens[2..])!
		action := if database_keyword(tokens[0],'ATTACH') { 'attach' } else { 'detach' }
		return PreparedStmt{CreateDatabaseStatement{...stmt, action:action},map[string]Value{},explain,&conn,t.elapsed()}
	}
	if tokens.len >= 2 && tokens[0].token == token_create && database_keyword(tokens[1], 'DATABASE') {
		stmt := parse_create_database(tokens[2..])!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}

	if tokens.len >= 2 && (tokens[0].token in [token_create, token_merge, token_alter, token_drop]
		|| database_keyword(tokens[0], 'SWITCH')) && database_keyword(tokens[1], 'BRANCH') {
		stmt := parse_branch_statement(tokens[2..], tokens[0].token)!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}

	if tokens.len >= 2 && tokens[0].token == token_commit && database_keyword(tokens[1], 'MESSAGE') {
		message, end := parse_branch_commit(tokens, 2)!
		if end != tokens.len {
			return sqlstate_42601('expected COMMIT MESSAGE followed by one string')
		}
		return PreparedStmt{CommitStatement{ message: message }, map[string]Value{}, explain, &conn, t.elapsed()}
	}

	if is_repository_statement(tokens) {
		stmt := parse_repository_statement(tokens)!
		return PreparedStmt{stmt, map[string]Value{}, explain, &conn, t.elapsed()}
	}

	mut lexer := Lexer{if pg_identifiers { pg_identifier_tokens(tokens)! } else { tokens }, 0}
	mut parser := yy_new_parser()
	parser.parse(mut lexer)!

	mut stmt := (parser as YYParserImpl).lval.v as Stmt
	if mut stmt is CreateViewStatement {
		stmt.source = view_definition_source(tokens, source)!
	}
	if mut stmt is AlterTableShapeStatement && stmt.has_using {
		chars := source.trim(';').runes()
		for token in tokens {
			if token.token == token_using {
				stmt.using_expression = chars[token.end..tokens.last().end].string().trim_space()
				break
			}
		}
	}
	elapsed_parse := t.elapsed()

	return PreparedStmt{stmt, map[string]Value{}, explain, &conn, elapsed_parse}
}

fn unsupported_pg_object_ddl(tokens []Token) ?string {
	if tokens.len < 3 || tokens[0].token !in [token_create, token_alter, token_drop] {
		return none
	}
	position := if tokens.len > 4 && tokens[0].token == token_create
		&& tokens[1].token == token_or && tokens[2].token == token_replace { 3 } else { 1 }
	for keyword, feature in {
		'PROCEDURE': 'stored procedures'
		'FUNCTION':  'SQL-defined functions'
		'TRIGGER':   'triggers'
		'TYPE':      'user-defined types'
		'DOMAIN':    'domains'
		'EXTENSION': 'extensions'
	} {
		if security_keyword(tokens[position], keyword) {
			return feature
		}
	}
	return none
}

// query executes a statement. If there is a result set it will be returned.
pub fn (mut conn Connection) query(sql_stmt string) !Result {
	conn.require_idle_cursor()!
	mut catalog := conn.catalog()

	if catalog.backend == none && catalog.storage.transaction_state == .aborted {
		return sqlstate_25p02()
	}

	mut prepared := conn.prepare(sql_stmt) or {
		conn.transaction_aborted()
		return err
	}

	return prepared.query(map[string]Value{})
}

// query_script executes semicolon-delimited statements on this connection.
pub fn (mut conn Connection) query_script(script string) ![]Result {
	conn.require_idle_cursor()!
	mut results := []Result{}
	for tokens in conn.script_statements(script)! {
		mut prepared := conn.prepare_tokens(tokens, script, conn.pg_identifiers) or {
			conn.transaction_aborted()
			return err
		}
		results << prepared.query(map[string]Value{})!
	}
	return results
}

fn (mut conn Connection) script_statements(script string) ![][]Token {
	tokens, _ := tokenize_sql(script, false, conn.pg_identifiers) or {
		conn.transaction_aborted()
		return err
	}
	mut start := 0
	mut statements := [][]Token{}
	for end := 0; end <= tokens.len; end++ {
		if end < tokens.len && tokens[end].token != token_operator_semicolon {
			continue
		}
		if end > start {
			statements << tokens[start..end]
		}
		start = end + 1
	}
	return statements
}

// close discards pending work on the connection and releases session-scoped closures.
pub fn (mut conn Connection) close() {
	if mut cursor := conn.active_cursor {
		cursor.close()
	}
	conn.reset_transaction_state()
	for _, mut catalog in conn.catalogs {
		if mut backend := catalog.backend {
			backend.rollback()
			catalog.backend_state = .not_active
		} else if catalog.storage.transaction_state != .not_active {
			catalog.rollback_storage_transaction() or {}
		}
		for _, vt in catalog.virtual_tables {
			core.destroy_closure(voidptr(vt.data))
		}
		catalog.virtual_tables.clear()
	}
	for i := conn.builtin_func_count; i < conn.funcs.len; i++ {
		core.destroy_closure(voidptr(conn.funcs[i].func))
	}
	if conn.builtin_func_count < conn.funcs.len {
		conn.funcs.trim(conn.builtin_func_count)
	}
	old_clock := conn.sql_clock
	conn.sql_clock = default_now
	core.destroy_closure(voidptr(old_clock))
	if h := conn.create_database_handler {
		core.destroy_closure(voidptr(h))
		conn.create_database_handler = none
	}
	if h := conn.mount_database_handler {
		core.destroy_closure(voidptr(h))
		conn.mount_database_handler = none
	}
	if h := conn.access_handler {
		core.destroy_closure(voidptr(h))
		conn.access_handler = none
	}
	if h := conn.access_result_handler {
		core.destroy_closure(voidptr(h))
		conn.access_result_handler = none
	}
	if h := conn.access_batch_result_handler {
		core.destroy_closure(voidptr(h))
		conn.access_batch_result_handler = none
	}
	if h := conn.peer_access_handler {
		core.destroy_closure(voidptr(h))
		conn.peer_access_handler = none
	}
	if h := conn.current_branch_provider {
		core.destroy_closure(voidptr(h))
		conn.current_branch_provider = none
	}
	if h := conn.security_handler {
		core.destroy_closure(voidptr(h))
		conn.security_handler = none
	}
	if h := conn.commit_message_handler {
		core.destroy_closure(voidptr(h))
		conn.commit_message_handler = none
	}
	if h := conn.branch_change_handler {
		core.destroy_closure(voidptr(h))
		conn.branch_change_handler = none
	}
	conn.parse_cache = &core.FifoCache[SqlParse]{ capacity: 128 }
}

fn (mut conn Connection) transaction_aborted() {
	for _, mut catalog in conn.catalogs {
		if catalog.backend == none {
			catalog.storage.transaction_aborted()
		} else if catalog.backend_state == .active {
			catalog.backend_state = .aborted
		}
	}
}

fn (mut conn Connection) register_func(func Func) ! {
	conn.funcs << func
}

pub fn (mut conn Connection) catalog() &CatalogConnection {
	return conn.catalogs[conn.current_catalog] or {
		panic('unknown catalog: ${conn.current_catalog}')
	}
}

fn (conn Connection) find_function(func_name string, arg_types []Type) !Func {
	for f in conn.funcs {
		if func_name != f.name || arg_types.len != f.arg_types.len {
			continue
		}

		mut found := true
		for i, t in arg_types {
			mut real_arg_type := t

			// TODO(elliotchance); For now, we just consider all CHARACTER types as
			//  CHARACTER VARYING.
			if t.typ == .is_character {
				real_arg_type = Type{ typ: SQLType.is_varchar, size: t.scale, scale: 0, not_null: false }
			}

			// Only compare the SQLType so that the precision/scale/null isn't
			// part of the comparison.
			if real_arg_type.typ != f.arg_types[i].typ {
				found = false
				break
			}
		}

		if found {
			return f
		}
	}

	if arg_types.len == 1 && func_name in ['TO_JSONB', 'PG_CATALOG.TO_JSONB'] {
		return Func{
			name:        func_name
			arg_types:   [arg_types[0]]
			is_agg:      false
			func:        func_to_jsonb
			return_type: pg_jsonb_type
		}
	}

	if arg_types.len == 1 {
		if aggregate := builtin_aggregate_for_type(func_name, arg_types[0]) {
			return aggregate
		}
	}

	return sqlstate_42883('function does not exist: ${func_name}(${arg_types.map(it.str()).join(', ')})')
}

// register_function will register a function that can be used in SQL
// expressions.
pub fn (mut conn Connection) register_function(prototype string, func fn ([]Value) !Value) ! {
	// TODO(elliotchance): A rather crude way to decode the prototype...
	parts := prototype.replace('(', '|').replace(')', '|').split('|')
	function_name := new_function_identifier(parts[0].trim_space())!.id()
	raw_args := parts[1].split(',')
	mut arg_types := []Type{}
	for arg in raw_args {
		if arg.trim_space() != '' {
			arg_types << new_type(arg.trim_space().to_upper(), 0, 0)
		}
	}

	return_type := new_type(parts[2].trim_space().to_upper(), 0, 0)
	conn.register_func(Func{function_name, arg_types, false, func, return_type})!
}

// register_virtual_schema makes a connection-local schema available to virtual tables.
pub fn (mut conn Connection) register_virtual_schema(schema_name string) ! {
	name := new_schema_identifier(schema_name)!
	mut catalog := conn.catalog()
	catalog.virtual_schemas[name.schema_name] = true
}

// register_virtual_table will register a function that can provide data at
// runtime to a virtual table.
pub fn (mut conn Connection) register_virtual_table(create_table string, data VirtualTableProviderFn) ! {
	conn.register_virtual_source(create_table, data, false)!
}

// register_private_virtual_table exposes a source only to built-in view definitions.
pub fn (mut conn Connection) register_private_virtual_table(create_table string, data VirtualTableProviderFn) ! {
	conn.register_virtual_source(create_table, data, true)!
}

fn (mut conn Connection) register_virtual_source(create_table string, data VirtualTableProviderFn, private bool) ! {
	mut tokens := tokenize(create_table)!
	mut lexer := Lexer{tokens, 0}
	mut parser := yy_new_parser()
	parser.parse(mut lexer)!
	stmt := (parser as YYParserImpl).lval.v as Stmt

	if stmt is TableDefinition {
		table_name := conn.resolve_schema_identifier(stmt.table_name)!
		mut catalog := conn.catalogs[table_name.catalog_name] or {
			return sqlstate_3d000(table_name.catalog_name)
		}
		catalog.virtual_tables[table_name.storage_id()] = VirtualTable{
			create_table_sql:  create_table
			create_table_stmt: stmt
			data:              data
			private:           private
		}

		return
	}

	return error('must provide a CREATE TABLE statement')
}

// schemas returns the schemas in this catalog (database).
pub fn (mut conn CatalogConnection) schemas() ![]Schema {
	if backend := conn.backend {
		return backend.schema_names()!.map(Schema{ name: it })
	}

	mut schemas := []Schema{}
	for _, schema in conn.storage.schemas {
		schemas << schema
	}

	return schemas
}

// schema_tables returns tables for the provided schema. If the schema does not
// exist and empty list will be returned.
pub fn (mut conn CatalogConnection) sequences(schema string) ![]Sequence {
	if backend := conn.backend {
		return backend.sequences(schema)
	}

	mut sequences := []Sequence{}
	for _, sequence in conn.storage.sequences()! {
		if sequence.name.schema_name == schema {
			sequences << sequence
		}
	}

	return sequences
}

// schema_tables returns tables for the provided schema. If the schema does not
// exist and empty list will be returned.
pub fn (mut conn CatalogConnection) schema_tables(schema string) ![]Table {
	if backend := conn.backend {
		return backend.tables()!.filter(it.name.schema_name == schema)
	}
	mut tables := []Table{}
	for _, table in conn.storage.tables {
		if table.name.schema_name == schema {
			tables << table
		}
	}

	return tables
}

// resolve_identifier returns a new identifier that would represent the
// canonical (fully qualified) form.
fn (conn Connection) resolve_identifier(identifier Identifier) Identifier {
	return Identifier{
		custom_id:       identifier.custom_id
		custom_typ:      identifier.custom_typ
		catalog_name:    if identifier.catalog_name == ''
			&& !identifier.entity_name.starts_with('$') {
			conn.current_catalog
		} else {
			identifier.catalog_name
		}
		schema_name:     if identifier.schema_name == '' && !identifier.entity_name.starts_with('$') {
			conn.current_schema
		} else {
			identifier.schema_name
		}
		entity_name:     identifier.entity_name
		sub_entity_name: identifier.sub_entity_name
	}
}

// resolve_catalog_identifier returns the fully qualified and validates it.
fn (conn Connection) resolve_catalog_identifier(identifier Identifier) !Identifier {
	ident := conn.resolve_identifier(identifier)

	if ident.catalog_name !in conn.catalogs {
		return sqlstate_3d000(ident.catalog_name) // catalog does not exist
	}

	return ident
}

// resolve_schema_identifier returns the fully qualified and validates it.
fn (mut conn Connection) resolve_schema_identifier(identifier Identifier) !Identifier {
	ident := conn.resolve_catalog_identifier(identifier)!

	catalog := conn.catalogs[ident.catalog_name] or { return sqlstate_3d000(ident.catalog_name) }
	return Identifier{ ...ident, schema_name: conn.resolve_existing_schema(catalog, ident.schema_name)! }
}

fn (conn &Connection) resolve_existing_schema(catalog CatalogConnection, name string) !string {
	if catalog.has_schema(name)! {
		return name
	}
	previous := conn.pg_previous_identifier(name)
	if previous != name && catalog.has_schema(previous)! {
		return previous
	}
	return sqlstate_3f000(name)
}

fn (conn &Connection) pg_catalog_relation_name(catalog CatalogConnection, name Identifier) !Identifier {
	previous := conn.pg_previous_identifier(name.entity_name)
	if previous == name.entity_name {
		return name
	}
	if _ := catalog.virtual_table(name.storage_id(), conn.builtin_view_scope) {
		return name
	}
	if _ := catalog.lookup_view(name) {
		return name
	}
	catalog.lookup_table(name) or {
		if err.code() == sqlstate_to_int('42P01') {
			alias := Identifier{ ...name, entity_name: previous }
			if _ := catalog.lookup_view(alias) {
				return alias
			}
			if _ := catalog.lookup_table(alias) {
				return alias
			}
			return name
		}
		return err
	}
	return name
}

// resolve_table_identifier returns a new identifer that would represent the
// canonical (fully qualified) form of the provided identifier or an error.
fn (mut conn Connection) resolve_table_identifier(identifier Identifier, allow_virtual bool) !Identifier {
	resolved := conn.resolve_schema_identifier(identifier)!
	mut catalog := conn.catalogs[resolved.catalog_name] or {
		return error('unknown catalog: ${resolved.catalog_name}')
	}
	ident := conn.pg_catalog_relation_name(catalog, resolved)!
	id := ident.storage_id()

	if allow_virtual {
		if _ := catalog.virtual_table(id, conn.builtin_view_scope) {
			return ident
		}
	}
	if id in catalog.builtin_views {
		return error_with_code('system view is read-only: ${ident}', sqlstate_to_int('0A000'))
	}

	catalog.lookup_table(ident)!
	return ident
}

// clear_warnings removes all the existing warnings associated with this
// connection. Warnings are not ever reset, although only 100 of the most recent
// warnings are retained.
//
// This is to be able to collect all warnings during some arbitrary process
// defined by the application. Instead, you should call clear_warnings() before
// starting a block of work.
pub fn (mut conn Connection) clear_warnings() {
	conn.warnings = []IError{}
}

fn (mut conn Connection) add_warning(warning IError) {
	conn.warnings << warning
	if conn.warnings.len > 100 {
		conn.warnings = conn.warnings[conn.warnings.len - 100..]
	}
}
