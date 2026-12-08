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

fn register_pg_catalog(mut db vsql.Connection) ! {
	db.register_virtual_schema('pg_catalog')!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_namespace (oid BIGINT, nspname VARCHAR(256))',
		fn [mut db] (mut table vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			for schema in catalog.schemas()! {
				table.next_values([
					vsql.new_bigint_value(pg_catalog_oid('schema', schema.name)),
					vsql.new_varchar_value(pg_catalog_label(schema.name)),
				])
			}
			table.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_class (oid BIGINT, relname VARCHAR(256), relnamespace BIGINT, relkind VARCHAR(1))',
		fn [mut db] (mut table vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			for schema in catalog.schemas()! {
				for relation in catalog.schema_tables(schema.name)! {
					table.next_values([
						vsql.new_bigint_value(pg_catalog_oid('relation', relation.name.str())),
						vsql.new_varchar_value(pg_catalog_label(relation.name.entity_name)),
						vsql.new_bigint_value(pg_catalog_oid('schema', schema.name)),
						vsql.new_varchar_value(if relation.is_virtual { 'v' } else { 'r' }),
					])
				}
			}
			table.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_attribute (attrelid BIGINT, attnum INTEGER, attname VARCHAR(256), atttypid BIGINT, attnotnull BOOLEAN, attisdropped BOOLEAN)',
		fn [mut db] (mut table vsql.VirtualTable) ! {
			mut catalog := db.catalog()
			for schema in catalog.schemas()! {
				for relation in catalog.schema_tables(schema.name)! {
					for index, column in relation.columns {
						table.next_values([
							vsql.new_bigint_value(pg_catalog_oid('relation', relation.name.str())),
							vsql.new_integer_value(index + 1),
							vsql.new_varchar_value(pg_catalog_label(column.name.sub_entity_name)),
							vsql.new_bigint_value(pg_type_oid(column.typ.typ)),
							vsql.new_boolean_value(column.not_null),
							vsql.new_boolean_value(false),
						])
					}
				}
			}
			table.done()
		})!
}
