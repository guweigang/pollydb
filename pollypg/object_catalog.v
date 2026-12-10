module pollypg

import vsql

const pg_type_names = {
	16:   'bool'
	20:   'int8'
	21:   'int2'
	23:   'int4'
	25:   'text'
	26:   'oid'
	700:  'float4'
	701:  'float8'
	1042: 'bpchar'
	1043: 'varchar'
	1082: 'date'
	1083: 'time'
	1114: 'timestamp'
	1184: 'timestamptz'
	1266: 'timetz'
	1700: 'numeric'
}

struct PgRoutine {
	oid       i64
	routine   vsql.CatalogRoutine
	arguments string
	result    string
}

fn pg_catalog_routines(db &vsql.Connection) ![]PgRoutine {
	mut rows := []PgRoutine{}
	for routine in db.catalog_routines() {
		mut arguments := []string{cap: routine.args.len}
		for arg in routine.args {
			arguments << pg_routine_type(arg)!
		}
		signature := arguments.join(', ')
		rows << PgRoutine{
			oid:       pg_catalog_oid('routine', '${routine.schema}.${routine.name}(${signature})')
			routine:   routine
			arguments: signature
			result:    pg_routine_type(routine.result)!
		}
	}
	return rows
}

fn pg_routine_type(typ vsql.Type) !string {
	return pg_format_catalog_type([vsql.new_bigint_value(pg_wire_oid(typ)), vsql.new_integer_value(-1)])!.str()
}

fn register_pg_object_catalogs(mut db vsql.Connection, owner_oid i64) ! {
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_proc
		(oid BIGINT, proname VARCHAR(63), pronamespace BIGINT, proowner BIGINT, prolang BIGINT,
		 prokind VARCHAR(1), provolatile VARCHAR(1), prosecdef BOOLEAN, polly_arguments VARCHAR(4096), polly_result VARCHAR(4096))',
		fn [mut db, owner_oid] (mut table vsql.VirtualTable) ! {
			for item in pg_catalog_routines(db)! {
				table.next_values([vsql.new_bigint_value(item.oid),
					vsql.new_varchar_value(pg_catalog_label(item.routine.name)),
					vsql.new_bigint_value(pg_catalog_oid('schema', item.routine.schema)),
					vsql.new_bigint_value(owner_oid), vsql.new_bigint_value(12),
					vsql.new_varchar_value(if item.routine.aggregate { 'a' } else { 'f' }),
					vsql.new_varchar_value('v'), vsql.new_boolean_value(false),
					vsql.new_varchar_value(item.arguments), vsql.new_varchar_value(item.result)])
			}
			table.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_language (oid BIGINT, lanname VARCHAR(63))',
		fn (mut table vsql.VirtualTable) ! {
			table.next_values([vsql.new_bigint_value(12), vsql.new_varchar_value('internal')])
			table.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_type
		(oid BIGINT, typname VARCHAR(63), typnamespace BIGINT, typowner BIGINT, typtype VARCHAR(1),
		 typrelid BIGINT, typbasetype BIGINT, typtypmod INTEGER, typcollation BIGINT, typnotnull BOOLEAN, typdefault VARCHAR(4096))',
		fn [owner_oid] (mut table vsql.VirtualTable) ! {
			for oid, name in pg_type_names {
				table.next_values([vsql.new_bigint_value(oid), vsql.new_varchar_value(name),
					vsql.new_bigint_value(pg_catalog_oid('schema', 'PG_CATALOG')),
					vsql.new_bigint_value(owner_oid), vsql.new_varchar_value('b'),
					vsql.new_bigint_value(0), vsql.new_bigint_value(0), vsql.new_integer_value(-1),
					vsql.new_bigint_value(0), vsql.new_boolean_value(false),
					vsql.new_null_value(.is_varchar)])
			}
			table.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_extension
		(oid BIGINT, extname VARCHAR(63), extnamespace BIGINT, extversion VARCHAR(4096), extrelocatable BOOLEAN, extowner BIGINT)',
		fn (mut table vsql.VirtualTable) ! { table.done() })!
	for name in ['pg_get_function_arguments', 'pg_get_function_identity_arguments', 'pg_get_function_result'] {
		db.register_function('pg_catalog.${name}(bigint) varchar', fn [db, name] (args []vsql.Value) !vsql.Value {
			if !args[0].is_null {
				oid := args[0].int_value()
				for row in pg_catalog_routines(db)! {
					if row.oid == oid {
						return vsql.new_varchar_value(if name == 'pg_get_function_result' {
							row.result
						} else {
							row.arguments
						})
					}
				}
			}
			return vsql.new_null_value(.is_varchar)
		})!
	}
	for name in ['pg_catalog.pg_get_functiondef', 'pg_get_functiondef'] {
		db.register_function('${name}(oid) text', fn [db] (args []vsql.Value) !vsql.Value {
			if !args[0].is_null {
				oid := args[0].int_value()
				for row in pg_catalog_routines(db)! {
					if row.oid == oid {
						schema := pg_identifier(row.routine.schema)
						routine := pg_identifier(row.routine.name)
						return vsql.new_varchar_value('-- Native PollyDB function. No SQL source is available.\n-- ${schema}.${routine}(${row.arguments})\n-- Returns ${row.result}.')
					}
				}
			}
			return vsql.new_null_value(.is_varchar)
		})!
	}
	db.register_function('pg_catalog.pg_function_is_visible(bigint) boolean', fn [db] (args []vsql.Value) !vsql.Value {
		if args[0].is_null {
			return vsql.new_null_value(.is_boolean)
		}
		oid := args[0].int_value()
		schema := db.current_schema_name()
		return vsql.new_boolean_value(pg_catalog_routines(db)!.any(it.oid == oid
			&& it.routine.schema in [schema, 'PG_CATALOG']))
	})!
}
