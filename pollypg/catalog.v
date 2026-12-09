module pollypg

import hash.crc32
import vsql

fn pg_catalog_oid(kind string, name string) i64 {
	return 16384 + i64(crc32.sum('${kind}:${name}'.bytes()) & u32(0x3fffffff))
}

fn pg_catalog_label(name string) string {
	if name == name.to_upper() {
		return name.to_lower()
	}
	return name
}

fn register_pg_catalog(mut db vsql.Connection, owner_oid i64) ! {
	db.register_virtual_schema('pg_catalog')!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_namespace (oid BIGINT, nspname VARCHAR(256), nspowner BIGINT)',
		fn [mut db, owner_oid] (mut table vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			for schema in catalog.schemas()! {
				table.next_values([
					vsql.new_bigint_value(pg_catalog_oid('schema', schema.name)),
					vsql.new_varchar_value(pg_catalog_label(schema.name)),
					vsql.new_bigint_value(owner_oid),
				])
			}
			table.done()
		})!
	register_pg_relations(mut db, owner_oid)!
}
