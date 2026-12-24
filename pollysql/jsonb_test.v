module pollysql

import storage
import vsql

fn test_jsonb_column_check_gin_and_operators() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut conn := open_memory(mut database, 'main')!
	defer { conn.close() }
	conn.use_pg_identifiers()
	conn.use_pg_ordering()

	conn.query_script("
		CREATE TABLE IF NOT EXISTS wcf_documents (
			app_id VARCHAR(128) NOT NULL,
			env_id VARCHAR(128) NOT NULL,
			collection_name VARCHAR(128) NOT NULL,
			doc_id VARCHAR(128) NOT NULL,
			body JSONB NOT NULL CHECK (jsonb_typeof(body) = 'object'),
			note TEXT NOT NULL DEFAULT '',
			cfg JSONB NOT NULL DEFAULT '{}'::jsonb,
			PRIMARY KEY (app_id, env_id, collection_name, doc_id),
			CHECK (body ? '_id' AND jsonb_typeof(body->'_id') = 'string' AND body->>'_id' = doc_id)
		);
		CREATE INDEX IF NOT EXISTS wcf_documents_body_idx ON wcf_documents USING GIN (body);
		CREATE INDEX IF NOT EXISTS wcf_documents_order_idx ON wcf_documents (app_id, doc_id DESC);
	")!

	// Valid document insert.
	conn.query("INSERT INTO wcf_documents (app_id, env_id, collection_name, doc_id, body) VALUES ('a1', 'e1', 'todos', 'd1', '{\"_id\":\"d1\",\"title\":\"hello\",\"visits\":1,\"nested\":{\"flag\":true,\"tags\":[\"x\",\"y\"]}}'::jsonb)")!

	// Invalid JSON fails with 22P02.
	mut bad_json := false
	conn.query("SELECT '{bad}'::jsonb") or {
		assert err.code() == vsql.sqlstate_to_int('22P02'), err.msg()
		bad_json = true
		vsql.Result{}
	}
	assert bad_json

	// CHECK constraint rejects non-object JSONB or mismatched _id.
	mut bad_check := false
	conn.query("INSERT INTO wcf_documents (app_id, env_id, collection_name, doc_id, body) VALUES ('a1', 'e1', 'todos', 'd2', '[1,2]'::jsonb)") or {
		assert err.code() == vsql.sqlstate_to_int('23514'), err.msg()
		bad_check = true
		vsql.Result{}
	}
	assert bad_check

	bad_check = false
	conn.query("INSERT INTO wcf_documents (app_id, env_id, collection_name, doc_id, body) VALUES ('a1', 'e1', 'todos', 'd2', '{\"_id\":\"other\"}'::jsonb)") or {
		assert err.code() == vsql.sqlstate_to_int('23514'), err.msg()
		bad_check = true
		vsql.Result{}
	}
	assert bad_check

	// Operators: ->, ->>, #>, #-, ?, comparisons, jsonb_typeof, jsonb_set, to_jsonb.
	mut rows := conn.query("SELECT body->>'title' AS t, jsonb_typeof(body->'visits') AS vt, (body #> '{nested,flag}'::text[]) = 'true'::jsonb AS fg, body->'nested'->'tags'->>-1 AS last_tag, body ? '_id' AS has_id, body ? 'missing' AS has_missing FROM wcf_documents WHERE doc_id = 'd1'")!
	row := rows.next() or { panic('missing doc row') }
	assert row.get_string('T')! == 'hello'
	assert row.get_string('VT')! == 'number'
	assert row.get_bool('FG')! == .is_true
	assert row.get_string('LAST_TAG')! == 'y'
	assert row.get_bool('HAS_ID')! == .is_true
	assert row.get_bool('HAS_MISSING')! == .is_false

	// Atomic numeric increment with jsonb_set + to_jsonb + COALESCE + ::text::numeric.
	conn.query("UPDATE wcf_documents SET body = jsonb_set(body, '{visits}'::text[], to_jsonb((COALESCE(body #> '{visits}'::text[], '0'::jsonb)::text)::numeric + 5::numeric), true) WHERE doc_id = 'd1'")!
	rows = conn.query("SELECT body->>'visits' AS v FROM wcf_documents WHERE doc_id = 'd1'")!
	assert (rows.next() or { panic('missing visits') }).get_string('V')! == '6'

	// Delete nested key with #-.
	conn.query("UPDATE wcf_documents SET body = (body #- '{nested,flag}'::text[]) WHERE doc_id = 'd1'")!
	rows = conn.query("SELECT (body #> '{nested,flag}'::text[]) IS NULL AS gone FROM wcf_documents WHERE doc_id = 'd1'")!
	assert (rows.next() or { panic('missing gone') }).get_bool('GONE')! == .is_true

	// LIMIT $1::integer OFFSET $2::integer.
	mut prep, _ := conn.prepare_pg("SELECT body::text AS document FROM wcf_documents WHERE (body #> $1::text[]) = $2::jsonb ORDER BY (body #> $3::text[]) ASC, doc_id ASC LIMIT $4::integer OFFSET $5::integer")!
	rows = prep.query(vsql.pg_parameters([
		vsql.new_varchar_value('{title}'),
		vsql.new_varchar_value('"hello"'),
		vsql.new_varchar_value('{visits}'),
		vsql.new_varchar_value('10'),
		vsql.new_varchar_value('0'),
	]))!
	doc_row := rows.next() or { panic('missing prepared jsonb query row') }
	assert doc_row.get_string('DOCUMENT')!.contains('"_id": "d1"')
}

fn test_writable_cte_and_upsert_returning_xmax() ! {
	mut database := storage.MemoryDatabase.new('main')!
	mut conn := open_memory(mut database, 'main')!
	defer { conn.close() }
	conn.use_pg_identifiers()
	conn.use_pg_ordering()

	conn.query("
		CREATE TABLE wcf_documents (
			app_id VARCHAR(128) NOT NULL,
			env_id VARCHAR(128) NOT NULL,
			collection_name VARCHAR(128) NOT NULL,
			doc_id VARCHAR(128) NOT NULL,
			body JSONB NOT NULL,
			PRIMARY KEY (app_id, env_id, collection_name, doc_id)
		)
	")!

	// 1. ON CONFLICT DO UPDATE RETURNING (xmax = 0)::text AS created
	mut upsert_stmt, _ := conn.prepare_pg("INSERT INTO wcf_documents (app_id, env_id, collection_name, doc_id, body) VALUES ($1,$2,$3,$4,$5::jsonb) ON CONFLICT (app_id, env_id, collection_name, doc_id) DO UPDATE SET body = EXCLUDED.body RETURNING (xmax = 0)::text AS created")!
	// First call: insert -> created = 'true'
	mut rows := upsert_stmt.query(vsql.pg_parameters([
		vsql.new_varchar_value('a1'),
		vsql.new_varchar_value('e1'),
		vsql.new_varchar_value('todos'),
		vsql.new_varchar_value('d1'),
		vsql.new_varchar_value('{"_id":"d1","count":1}'),
	]))!
	assert (rows.next() or { panic('missing insert returning') }).get_string('CREATED')! == 'true'

	// Second call: conflict update -> created = 'false'
	rows = upsert_stmt.query(vsql.pg_parameters([
		vsql.new_varchar_value('a1'),
		vsql.new_varchar_value('e1'),
		vsql.new_varchar_value('todos'),
		vsql.new_varchar_value('d1'),
		vsql.new_varchar_value('{"_id":"d1","count":2}'),
	]))!
	assert (rows.next() or { panic('missing update returning') }).get_string('CREATED')! == 'false'

	// 2. Writable CTE UPDATE ... RETURNING 1 + describe_query must not execute write.
	mut upd_cte, _ := conn.prepare_pg("WITH changed AS (UPDATE wcf_documents SET body = jsonb_set(body, $1::text[], $2::jsonb, true) WHERE app_id = $3 AND doc_id = $4 RETURNING 1) SELECT count(*)::text AS affected FROM changed")!
	desc_cols := upd_cte.describe_query(vsql.pg_parameters([
		vsql.new_null_value(.is_varchar),
		vsql.new_null_value(.is_varchar),
		vsql.new_null_value(.is_varchar),
		vsql.new_null_value(.is_varchar),
	]))!
	assert desc_cols.len == 1
	// Confirm describe_query did not mutate row.
	rows = conn.query("SELECT body->>'count' AS c FROM wcf_documents WHERE doc_id = 'd1'")!
	assert (rows.next() or { panic('missing row') }).get_string('C')! == '2'

	// Execute writable CTE UPDATE.
	rows = upd_cte.query(vsql.pg_parameters([
		vsql.new_varchar_value('{count}'),
		vsql.new_varchar_value('99'),
		vsql.new_varchar_value('a1'),
		vsql.new_varchar_value('d1'),
	]))!
	assert (rows.next() or { panic('missing affected') }).get_string('AFFECTED')! == '1'
	rows = conn.query("SELECT body->>'count' AS c FROM wcf_documents WHERE doc_id = 'd1'")!
	assert (rows.next() or { panic('missing updated row') }).get_string('C')! == '99'

	// 3. Writable CTE DELETE ... RETURNING 1.
	rows = conn.query("WITH changed AS (DELETE FROM wcf_documents WHERE doc_id = 'd1' RETURNING 1) SELECT count(*)::text AS affected FROM changed")!
	assert (rows.next() or { panic('missing delete affected') }).get_string('AFFECTED')! == '1'
	rows = conn.query('SELECT count(*)::text AS n FROM wcf_documents')!
	assert (rows.next() or { panic('missing final count') }).get_string('N')! == '0'
}
