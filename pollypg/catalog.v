module pollypg

import hash.crc32
import vsql

fn pg_catalog_oid(kind string, name string) i64 {
	return 16384 + i64(crc32.sum('${kind}:${name}'.bytes()) & u32(0x3fffffff))
}

fn pg_catalog_label(name string) string {
	return vsql.pg_identifier_label(name)
}

fn register_pg_catalog(mut db vsql.Connection, owner_oid i64) ! {
	db.register_virtual_schema('pg_catalog')!
	for schema in ['', 'pg_catalog.'] {
		db.register_function('${schema}pg_my_temp_schema() oid', fn (_ []vsql.Value) !vsql.Value {
			// PollyDB sessions have no temporary relation namespace.
			return vsql.Value{ ...vsql.new_bigint_value(0), typ: vsql.Type{typ: .is_bigint, pg_oid: 26} }
		})!
		for typ in ['oid', 'integer', 'smallint'] {
			db.register_function('${schema}pg_is_other_temp_schema(${typ}) boolean',
				fn (args []vsql.Value) !vsql.Value {
					return if args[0].is_null {
						vsql.new_null_value(.is_boolean)
					} else {
						vsql.new_boolean_value(false)
					}
				})!
		}
	}
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_namespace (oid BIGINT, nspname VARCHAR(256), nspowner BIGINT)',
		fn [mut db, owner_oid] (mut table vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			mut names := catalog.schemas()!.map(it.name)
			if 'PG_CATALOG' !in names {
				names << 'PG_CATALOG'
			}
			for name in names {
				table.next_values([
					vsql.new_bigint_value(pg_catalog_oid('schema', name)),
					vsql.new_varchar_value(pg_catalog_label(name)),
					vsql.new_bigint_value(owner_oid),
				])
			}
			table.done()
		})!
	register_pg_relations(mut db, owner_oid)!
	register_pg_object_catalogs(mut db, owner_oid)!
}
