module pollypg

import vsql

fn register_pg_sequences(mut db vsql.Connection) ! {
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_sequence (
		seqrelid BIGINT, seqtypid BIGINT, seqstart BIGINT, seqincrement BIGINT,
		seqmax BIGINT, seqmin BIGINT, seqcache BIGINT, seqcycle BOOLEAN)',
		fn [mut db] (mut rows vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			for sequence in catalog.sequence_definitions()! {
				rows.next_values([
					vsql.new_bigint_value(pg_sequence_oid(sequence.name)),
					vsql.new_bigint_value(20),
					vsql.new_bigint_value(sequence.start_value or { sequence.current_value }),
					vsql.new_bigint_value(sequence.increment_by),
					vsql.new_bigint_value(if sequence.has_max_value {
						sequence.max_value
					} else {
						max_i64
					}),
					vsql.new_bigint_value(if sequence.has_min_value {
						sequence.min_value
					} else {
						min_i64
					}),
					vsql.new_bigint_value(1),
					vsql.new_boolean_value(sequence.cycle),
				])
			}
			rows.done()
		})!
}
