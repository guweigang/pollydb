module pollypg

fn test_v_pg_repeatable_read_start() {
	assert pg_simple_query('BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ') == 'BEGIN'
	assert pg_simple_query('begin transaction isolation level repeatable read;') == 'BEGIN'
	assert pg_simple_query('BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE') != 'BEGIN'
	assert pg_simple_query('BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ; SELECT 1') != 'BEGIN'
}
