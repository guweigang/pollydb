module pollypg

import strconv
import vsql

const pg_dump_null = '\x00'

// Serialize schema and sequence writes with the final publication of each
// table load. COPY input still runs in parallel. External writers can advance
// the branch, so retry conflicts from a fresh transaction.
fn (mut session PgwireSession) execute_restore_ddl(mut db vsql.Connection, mut query vsql.PreparedStmt) !PgwireReply {
	mut gate := session.restore_writes
	gate.@lock()
	defer { gate.unlock() }
	for _ in 0 .. 7 {
		return session.execute(mut db, mut query, {}, false) or {
			if err.code() in [40001, vsql.sqlstate_to_int('40001')] {
				continue
			}
			return err
		}
	}
	return session.execute(mut db, mut query, {}, false)
}

// pg_dump reads PostgreSQL's physical catalogs using constructs such as regclass
// casts, array unnesting and ACL functions. Adapt its catalog reads to the same
// live catalogs that serve psql, within the transaction opened by the client.
fn (mut session PgwireSession) dump_query(mut db vsql.Connection, statement string, query string, q string) !PgwireReply {
	if q == "select pg_catalog.set_config('search_path', '', false)" {
		session.dump_catalog = true
		db.pg_set_catalog_search_path()
		return dump_result('set_config', [['']])
	}
	if q.starts_with('select pg_catalog.setval(') {
		mut prepared, value := db.pg_prepare_restore_sequence_value(statement)!
		if session.dump_catalog && db.pg_transaction_status() == `I` {
			session.execute_restore_ddl(mut db, mut prepared)!
		} else {
			prepared.query({})!
		}
		return dump_result('setval', [[value.str()]])
	}
	if pg_dump_setting(q) {
		return PgwireReply{ tag: 'SET' }
	}
	if !session.dump_catalog {
		return PgwireReply{}
	}
	if q.starts_with('select ') || q.starts_with('with recursive ') {
		db.authorize_access(vsql.SqlAccess{ operation: 'query' })!
	}
	// pg_dump emits this when the built-in public schema has no comment.
	all_reply := session.dumpall_query(mut db, q)!
	if all_reply.fields.len > 0 {
		return all_reply
	}
	if q == "comment on schema public is ''" {
		return PgwireReply{ tag: 'COMMENT' }
	}
	if q == 'select pg_catalog.pg_is_in_recovery()' {
		return dump_result('pg_is_in_recovery', [['f']])
	}
	if q == 'select pg_catalog.current_schemas(false)' {
		return dump_result('current_schemas', [['{}']])
	}
	if q.starts_with('lock table ') {
		lock_query := q.trim_string_right(' nowait')
		if lock_query.ends_with(' in access share mode') {
			db.pg_check_dump_lock(query['lock table '.len..lock_query.len - ' in access share mode'.len])!
			return PgwireReply{ tag: 'LOCK TABLE' }
		}
	}
	if q.starts_with('select last_value, is_called from ') {
		if sequence := db.pg_sequence_state(statement.trim_space().trim_right(';')['select last_value, is_called from '.len..]) {
			return dump_result('last_value is_called', [[sequence.current_value.str(),
				if sequence.pending { 'f' } else { 't' }]])
		}
	}
	if q == "select seqrelid, format_type(seqtypid, null), seqstart, seqincrement, seqmax, seqmin, seqcache, seqcycle, null, 'f' from pg_catalog.pg_sequence order by seqrelid" {
		mut rows := [][]string{}
		for sequence in db.catalog().sequence_definitions()! {
			mut row := [pg_sequence_oid(sequence.name).str()]
			row << pg_dump_sequence_fields(sequence)!
			row << [pg_dump_null, 'f']
			rows << row
		}
		rows.sort(a[0].i64() < b[0].i64())
		return dump_result('seqrelid format_type seqstart seqincrement seqmax seqmin seqcache seqcycle last_value is_called', rows)
	}
	if q.starts_with('select format_type(seqtypid, null), seqstart, seqincrement, seqmax, seqmin, seqcache, seqcycle from pg_catalog.pg_sequence where seqrelid = ') {
		oid := q.all_after_last(' = ').all_before('::').trim("'").i64()
		fields := 'format_type seqstart seqincrement seqmax seqmin seqcache seqcycle'
		for sequence in db.catalog().sequence_definitions()! {
			if pg_sequence_oid(sequence.name) == oid {
				return dump_result(fields, [pg_dump_sequence_fields(sequence)!])
			}
		}
		return dump_result(fields, [])
	}
	if q.starts_with('select tableoid, oid, datname, datdba, pg_encoding_to_char(encoding) as encoding,')
		&& q.ends_with(' from pg_database where datname = current_database()') {
		return pg_dump_database(mut db, session.database)!
	}
	if q.starts_with('select n.tableoid, n.oid, n.nspname, n.nspowner, n.nspacl, acldefault(')
		&& q.ends_with(' from pg_namespace n') {
		mut result := db.query('SELECT oid, nspname, nspowner FROM pg_catalog.pg_namespace')!
		mut rows := [][]string{}
		for row in result {
			name := row.get_string('NSPNAME')!
			if name != 'pg_catalog' {
				rows << ['2615', row.get_string('OID')!, name, row.get_string('NSPOWNER')!,
					pg_dump_null, pg_dump_null]
			}
		}
		return dump_result('tableoid oid nspname nspowner nspacl acldefault', rows)
	}
	if q.starts_with('select c.tableoid, c.oid, c.relname, c.relnamespace, c.relkind, c.reltype,')
		&& q.contains(' from pg_class c left join pg_depend d on ') {
		return pg_dump_relations(mut db)!
	}
	if q.contains('as src(tbloid)') {
		details := pg_dump_relation_details(mut db, q)!
		if details.fields.len > 0 {
			return details
		}
	}
	if q.starts_with("select classid, objid, refclassid, refobjid, deptype from pg_depend where deptype != 'p'") {
		return pg_dump_dependencies(mut db)!
	}
	if q.starts_with('select pg_catalog.pg_get_viewdef(') && q.ends_with(' as viewdef') {
		return pg_dump_view(mut db, q)!
	}
	return pg_dump_empty_catalog(q) or { PgwireReply{} }
}

fn pg_dump_sequence_fields(sequence vsql.Sequence) ![]string {
	ascending := sequence.increment_by > 0
	if sequence.cycle && ((ascending && !sequence.has_min_value)
		|| (!ascending && !sequence.has_max_value)) {
		return pg_error('0A000', 'pg_dump cannot preserve the wrap value of sequence ${sequence.name} without an explicit cycle bound')
	}
	return ['bigint', (sequence.start_value or { sequence.current_value }).str(),
		sequence.increment_by.str(),
		(if sequence.has_max_value { sequence.max_value } else { max_i64 }).str(),
		(if sequence.has_min_value { sequence.min_value } else { min_i64 }).str(),
		'1', if sequence.cycle { 't' } else { 'f' }]
}

fn pg_dump_setting(q string) bool {
	return q in [
		'set default_transaction_read_only = off',
		'set datestyle = iso',
		'set intervalstyle = postgres',
		'set extra_float_digits to 3',
		'set synchronize_seqscans to off',
		'set statement_timeout = 0',
		'set lock_timeout = 0',
		'set idle_in_transaction_session_timeout = 0',
		'set transaction_timeout = 0',
		'set row_security = off',
		"set client_encoding = 'utf8'",
		"set client_encoding to 'utf8'",
		'set standard_conforming_strings = on',
		'set check_function_bodies = false',
		'set xmloption = content',
		'set client_min_messages = warning',
		"set default_tablespace = ''",
		'set default_table_access_method = heap',
	]
}

fn dump_result(names string, rows [][]string) PgwireReply {
	fields := names.split(' ').map(PgwireField{ name: it, oid: 25, size: -1 })
	mut cells := [][]PgwireCell{cap: rows.len}
	for row in rows {
		cells << row.map(PgwireCell{
			is_null: it == pg_dump_null
			value:   if it == pg_dump_null {
				''
			} else {
				it
			}
		})
	}
	return PgwireReply{ fields: fields, rows: cells, tag: 'SELECT ${rows.len}' }
}

// A custom archive carries a database entry even when pg_restore will use an
// existing destination. Use the same Meta-backed view that serves psql.
fn pg_dump_database(mut db vsql.Connection, database string) !PgwireReply {
	engine := db.catalog().storage_engine()
	tablespace := if database != 'postgres' && engine in ['pollytree', 'file', 'memory'] {
		'pollydb_${engine}'
	} else {
		'pg_default'
	}
	mut databases := db.query('SELECT oid, datname, datdba, pg_catalog.pg_encoding_to_char(encoding) AS encoding, datcollate, datctype, datacl, datistemplate, datconnlimit, datlocprovider, daticulocale, daticurules FROM pg_catalog.pg_database WHERE datname = current_database()')!
	mut rows := [][]string{}
	for row in databases {
		locale := row.get('DATICULOCALE')!
		rules := row.get('DATICURULES')!
		rows << ['1262', row.get_string('OID')!, row.get_string('DATNAME')!, row.get_string('DATDBA')!,
			row.get_string('ENCODING')!, row.get_string('DATCOLLATE')!, row.get_string('DATCTYPE')!,
			'0', row.get_string('DATACL')!, pg_dump_null, dump_bool(row.get('DATISTEMPLATE')!),
			row.get_string('DATCONNLIMIT')!, '0', row.get_string('DATLOCPROVIDER')!,
			if locale.is_null { pg_dump_null } else { locale.str() }, pg_dump_null,
			if rules.is_null { pg_dump_null } else { rules.str() }, tablespace, pg_dump_null]
	}
	return dump_result('tableoid oid datname datdba encoding datcollate datctype datfrozenxid datacl acldefault datistemplate datconnlimit datminmxid datlocprovider datlocale datcollversion daticurules tablespace description', rows)
}

fn pg_dump_relations(mut db vsql.Connection) !PgwireReply {
	builtins := db.catalog().listed_builtin_views().map(pg_catalog_oid('view', it.str()).str())
	mut catalog_rows := db.query('SELECT oid, relname, relnamespace, relkind, relowner, relchecks, relhasindex, relhastriggers FROM pg_catalog.pg_class ORDER BY oid')!
	mut rows := [][]string{}
	for row in catalog_rows {
		kind := row.get_string('RELKIND')!
		namespace := row.get_string('RELNAMESPACE')!
		if kind !in ['r', 'S', 'v'] || namespace == pg_catalog_oid('schema', 'PG_CATALOG').str()
			|| row.get_string('OID')! in builtins {
			continue
		}
		rows << ['1259', row.get_string('OID')!, row.get_string('RELNAME')!, namespace, kind, '0',
			row.get_string('RELOWNER')!, row.get_string('RELCHECKS')!,
			dump_bool(row.get('RELHASINDEX')!), if kind == 'v' { 't' } else { 'f' }, '0',
			dump_bool(row.get('RELHASTRIGGERS')!), 'p', '0', pg_dump_null, pg_dump_null, '0', '0',
			'0', '0', '0', pg_dump_null, '0', '0', pg_dump_null, 'f', 't', 'd', 'f', 'f', '0',
			'0', pg_dump_null, pg_dump_null, if kind == 'r' { 'heap' } else { pg_dump_null }, 'f',
			'f', '-1', '0', '0']
	}
	return dump_result('tableoid oid relname relnamespace relkind reltype relowner relchecks relhasindex relhasrules relpages relhastriggers relpersistence reloftype relacl acldefault foreignserver relfrozenxid tfrozenxid toid toastpages toast_reloptions owning_tab owning_col reltablespace relhasoids relispopulated relreplident relrowsecurity relforcerowsecurity relminmxid tminmxid reloptions checkoption amname is_identity_sequence ispartition reltuples relallvisible relallfrozen', rows)
}

fn dump_bool(value vsql.Value) string {
	return if value.str().to_lower() == 'true' { 't' } else { 'f' }
}

fn pg_dump_relation_details(mut db vsql.Connection, query string) !PgwireReply {
	marker := "from unnest('{"
	if !query.contains(marker) {
		return PgwireReply{}
	}
	list := query.all_after(marker).all_before("}'::pg_catalog.oid[]) as src(tbloid)")
	mut oids := map[i64]bool{}
	for raw in list.split(',').filter(it != '') {
		oid := strconv.parse_int(raw, 10, 64) or { return PgwireReply{} }
		oids[oid] = true
	}
	if query.starts_with('select a.attrelid, a.attnum, a.attname,') {
		return pg_dump_attributes(mut db, oids)!
	}
	if query.starts_with('select t.tableoid, t.oid, i.indrelid, t.relname as indexname,') {
		return pg_dump_indexes(mut db, oids)!
	}
	if query.starts_with('select t.tgrelid, t.tgname, pg_catalog.pg_get_triggerdef(') {
		return dump_result('tgrelid tgname tgdef tgenabled tableoid oid tgispartition', [])
	}
	if query.starts_with('select a.tableoid, a.oid, adrelid, adnum,') {
		mut rows := [][]string{}
		for relation in pg_dump_relations_by_oid(mut db)! {
			if relation.oid !in oids { continue }
			for i, column in relation.table.columns {
				if expression := relation.details.defaults[column.name.sub_entity_name] {
					oid := pg_catalog_oid('default', '${relation.oid}:${i + 1}')
					rows << ['2604', oid.str(), relation.oid.str(), (i + 1).str(), expression]
				}
			}
		}
		return dump_result('tableoid oid adrelid adnum adsrc', rows)
	}
	check := query.starts_with('select c.tableoid, c.oid, conrelid, conname, pg_catalog.pg_get_constraintdef(')
	foreign := query.starts_with('select c.tableoid, c.oid, conrelid, conname, confrelid, conindid,')
	if !check && !foreign {
		return PgwireReply{}
	}
	mut rows := [][]string{}
	for relation in pg_dump_relations_by_oid(mut db)! {
		if relation.oid !in oids { continue }
		for constraint in relation.details.constraints {
			if constraint.kind != (if check { 'c' } else { 'f' }) { continue }
			oid := pg_relation_constraint_oid(relation.oid, constraint.name)
			definition := pg_constraint_definition(relation, oid, '') or { continue }
			mut record := ['2606', oid.str(), relation.oid.str(), pg_catalog_label(constraint.name)]
			if check {
				record << [definition, 't', 't']
			} else {
				record << [pg_relation_oid(constraint.referenced_table).str(), '0', definition]
			}
			rows << record
		}
	}
	return dump_result(if check {
		'tableoid oid conrelid conname consrc conislocal convalidated'
	} else {
		'tableoid oid conrelid conname confrelid conindid condef'
	}, rows)
}

fn pg_dump_attributes(mut db vsql.Connection, oids map[i64]bool) !PgwireReply {
	mut result := db.query('SELECT attrelid, attnum, attname, atttypid, atttypmod, attnotnull, atthasdef FROM pg_catalog.pg_attribute ORDER BY attrelid, attnum')!
	mut rows := [][]string{}
	for row in result {
		oid := row.get('ATTRELID')!.int_value()
		if oid !in oids { continue }
		type_oid := row.get('ATTTYPID')!
		size := row.get('ATTTYPMOD')!
		type_name := pg_format_catalog_type([type_oid, size])!.str()
		not_null := dump_bool(row.get('ATTNOTNULL')!)
		rows << [oid.str(), row.get_string('ATTNUM')!, row.get_string('ATTNAME')!, '-1', 'p', 'p',
			not_null, dump_bool(row.get('ATTHASDEF')!), 'f', '-1', 'i',
			't', type_name, '', pg_dump_null, '0', '', pg_dump_null, '', pg_dump_null, '',
			if not_null == 't' { '' } else { pg_dump_null }, pg_dump_null, pg_dump_null, 'f', not_null]
	}
	return dump_result('attrelid attnum attname attstattarget attstorage typstorage attnotnull atthasdef attisdropped attlen attalign attislocal atttypname attoptions attversion attcollation attfdwoptions attcompression attidentity attmissingval attgenerated notnull_name notnull_comment notnull_invalidoid notnull_noinherit notnull_islocal', rows)
}

fn pg_dump_relations_by_oid(mut db vsql.Connection) ![]PgRelation {
	mut relations := pg_relations(mut db)!
	relations.sort(a.oid < b.oid)
	return relations
}

fn pg_dump_indexes(mut db vsql.Connection, oids map[i64]bool) !PgwireReply {
	mut rows := [][]string{}
	for relation in pg_dump_relations_by_oid(mut db)! {
		if relation.oid !in oids { continue }
		for index in relation.indexes {
			if index.method != 'btree' {
				return pg_error('0A000', 'pg_dump does not support PollyDB index method ${index.method}')
			}
			has_constraint := index.constraint_oid != 0
			mut numbers := []string{}
			for name in index.columns {
				for i, column in relation.table.columns {
					if column.name.sub_entity_name == name { numbers << (i + 1).str() }
				}
			}
			count := numbers.len.str()
			definition := pg_constraint_definition(relation, index.constraint_oid, '') or { pg_dump_null }
			rows << ['1259', index.oid.str(), relation.oid.str(), index.name,
				pg_index_definition(relation, index, 0), numbers.join(' '), 'f', if index.primary {
					'p'
				} else if has_constraint {
					'u'
				} else {
					pg_dump_null
				}, if has_constraint { index.name } else { pg_dump_null }, 'f', 'f',
				if has_constraint { '2606' } else { '0' }, index.constraint_oid.str(), definition,
				pg_dump_null, pg_dump_null, 'f', '0', count, count, pg_dump_null, pg_dump_null,
				'f', '0', '-1', '0', '0', pg_dump_null, pg_dump_null]
		}
	}
	return dump_result('tableoid oid indrelid indexname indexdef indkey indisclustered contype conname condeferrable condeferred contableoid conoid condef tablespace indreloptions indisreplident parentidx indnkeyatts indnatts indstatcols indstatvals indnullsnotdistinct relpages reltuples relallvisible relallfrozen indattnames conperiod', rows)
}

fn pg_dump_view(mut db vsql.Connection, query string) !PgwireReply {
	raw := query.all_after('pg_get_viewdef(').all_before(')').all_before(',').all_before('::').trim("'")
	oid := strconv.parse_int(raw, 10, 64) or { return PgwireReply{} }
	catalog := db.catalog()
	for name in catalog.view_names() {
		if pg_catalog_oid('view', name.str()) == oid {
			if view := catalog.catalog_view_definition(name) {
				mut prepared := db.prepare(view.query)!
				prepared.describe_query({}) or {
					return pg_error('0A000', 'pg_dump requires schema-qualified relation references in view ${name}')
				}
				return dump_result(if query.ends_with(' as viewdef') {
					'viewdef'
				} else {
					'pg_get_viewdef'
				},
					[[view.query.trim_right(';') + ';']])
			}
		}
	}
	return PgwireReply{}
}

fn pg_dump_dependencies(mut db vsql.Connection) !PgwireReply {
	mut rows := [][]string{}
	catalog := db.catalog()
	views := catalog.view_names()
	for name in views {
		view := catalog.catalog_view_definition(name) or { continue }
		oid := pg_catalog_oid('view', name.str()).str()
		for reference in db.pg_dump_view_references(view)! {
			target := if views.any(it.str() == reference.str()) {
				pg_catalog_oid('view', reference.str())
			} else {
				pg_relation_oid(reference)
			}
			rows << ['1259', oid, '1259', target.str(), 'n']
		}
	}
	relations := pg_relations(mut db)!
	mut by_oid := map[i64]PgRelation{}
	for relation in relations {
		by_oid[relation.oid] = relation
	}
	for relation in relations {
		owner := relation.oid.str()
		for index in relation.indexes {
			rows << ['1259', index.oid.str(), '1259', owner, 'a']
			if index.constraint_oid != 0 {
				rows << ['2606', index.constraint_oid.str(), '1259', owner, 'a']
			}
		}
		for constraint in relation.details.constraints {
			if constraint.kind != 'f' {
				continue
			}
			oid := pg_relation_constraint_oid(relation.oid, constraint.name).str()
			rows << ['2606', oid, '1259', owner, 'a']
			referenced_oid := pg_relation_oid(constraint.referenced_table)
			if referenced_oid != relation.oid {
				rows << ['2606', oid, '1259', referenced_oid.str(), 'n']
			}
			referenced := by_oid[referenced_oid] or { continue }
			keys := constraint.referenced_columns.sorted()
			for index in referenced.indexes {
				if index.constraint_oid != 0 && index.columns.sorted() == keys {
					rows << ['2606', oid, '2606', index.constraint_oid.str(), 'n']
					break
				}
			}
		}
	}
	return dump_result('classid objid refclassid refobjid deptype', rows)
}

fn pg_dump_sql_body(statement string) string {
	mut query := statement.trim_space()
	for {
		if query.starts_with('--') {
			end := query.index('\n') or { return '' }
			query = query[end + 1..].trim_space()
		} else if query.starts_with('/*') && query.contains('*/') {
			query = query.all_after('*/').trim_space()
		} else {
			return query
		}
	}
	return query
}
