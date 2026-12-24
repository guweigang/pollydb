module pollypg

import vsql

fn register_pg_relation_functions(mut db vsql.Connection) ! {
	for schema in ['', 'PG_CATALOG.'] {
		db.register_function('${schema}pg_table_is_visible(bigint) boolean', fn [mut db] (args []vsql.Value) !vsql.Value {
			if args[0].is_null {
				return vsql.new_null_value(.is_boolean)
			}
			oid := args[0].int_value()
			current_schema := db.current_schema_name()
			for relation in pg_relations(mut db)! {
				if relation.table.name.schema_name == current_schema
					&& (relation.oid == oid || relation.indexes.any(it.oid == oid)) {
					return vsql.new_boolean_value(true)
				}
			}
			mut catalog := db.catalog()
			objects := pg_view_and_sequence_objects(mut catalog, [current_schema])!
			return vsql.new_boolean_value(objects.any(it.oid == oid))
		})!
		db.register_function('${schema}pg_get_viewdef(bigint,boolean) varchar',
			fn [mut db] (args []vsql.Value) !vsql.Value {
				if !args[0].is_null && !args[1].is_null {
					catalog := db.catalog()
					oid := args[0].int_value()
					for name in catalog.visible_view_names() {
						if pg_catalog_oid('view', name.str()) == oid {
							if view := catalog.catalog_view_definition(name) {
								return vsql.new_varchar_value(view.query)
							}
						}
					}
				}
				return vsql.new_null_value(.is_varchar)
			})!
		// PollyDB currently has no persisted PostgreSQL object comments.
		for prototype in ['col_description(bigint,integer)', 'obj_description(bigint)',
			'obj_description(bigint,varchar)', 'shobj_description(bigint,varchar)'] {
			db.register_function('${schema}${prototype} text', fn (_ []vsql.Value) !vsql.Value {
				return vsql.new_null_value(.is_varchar)
			})!
		}
		db.register_function('${schema}format_type(bigint,integer) varchar', pg_format_catalog_type)!
		db.register_function('${schema}pg_get_expr(varchar,bigint,boolean) varchar', pg_catalog_expression)!
		db.register_function('${schema}pg_get_expr(varchar,bigint) varchar', pg_catalog_expression)!
		db.register_function('${schema}pg_get_constraintdef(bigint,boolean) varchar',
			fn [mut db] (args []vsql.Value) !vsql.Value {
				if !args[0].is_null {
					current_schema := db.current_schema_name()
					for relation in pg_relations(mut db)! {
						if description := pg_constraint_definition(relation, args[0].int_value(), current_schema) {
							return vsql.new_varchar_value(description)
						}
					}
				}
				return vsql.new_null_value(.is_varchar)
			})!
		for dim in ['smallint', 'integer'] {
			db.register_function('${schema}pg_get_indexdef(bigint,${dim},boolean) varchar',
				fn [mut db] (args []vsql.Value) !vsql.Value {
					if !args[0].is_null {
						for relation in pg_relations(mut db)! {
							for index in relation.indexes {
								if index.oid == args[0].int_value() {
									return vsql.new_varchar_value(pg_index_definition(relation, index, args[1].int_value()))
								}
							}
						}
					}
					return vsql.new_null_value(.is_varchar)
				})!
		}
	}
	// Used when lowering PostgreSQL's regclass cast in catalog descriptions.
	db.register_function('pg_catalog.polly_regclass_name(bigint) varchar',
		fn [mut db] (args []vsql.Value) !vsql.Value {
			if !args[0].is_null {
				current_schema := db.current_schema_name()
				for relation in pg_relations(mut db)! {
					if relation.oid == args[0].int_value() {
						return vsql.new_varchar_value(pg_relation_label(relation.table.name, current_schema))
					}
				}
			}
			return vsql.new_null_value(.is_varchar)
		})!
}

fn pg_catalog_expression(args []vsql.Value) !vsql.Value {
	return args[0]
}

fn pg_index_definition(relation PgRelation, index PgRelationIndex, position i64) string {
	columns := index.columns.map(pg_identifier(it))
	if position > 0 {
		return columns[int(position - 1)] or { '' }
	}
	unique := if index.constraint_oid != 0 { ' UNIQUE' } else { '' }
	name := pg_identifier(index.name)
	table := pg_relation_label(relation.table.name, '')
	return 'CREATE${unique} INDEX ${name} ON ${table} USING ${index.method} (${columns.join(', ')})'
}

fn pg_format_catalog_type(args []vsql.Value) !vsql.Value {
	if args[0].is_null {
		return vsql.new_null_value(.is_varchar)
	}
	modifier := if args[1].is_null { -1 } else { int(args[1].int_value()) }
	name := match args[0].int_value() {
		16 { 'boolean' }
		20 { 'bigint' }
		21 { 'smallint' }
		23 { 'integer' }
		25 { 'text' }
		26 { 'oid' }
		1009 { 'text[]' }
		3802 { 'jsonb' }
		700 { 'real' }
		701 { 'double precision' }
		1042, 1043 {
			base := if args[0].int_value() == 1042 { 'character' } else { 'character varying' }
			if modifier >= 4 { '${base}(${modifier - 4})' } else { base }
		}
		1082 { 'date' }
		1083, 1114, 1184, 1266 {
			oid := args[0].int_value()
			base := if oid in [1083, 1266] { 'time' } else { 'timestamp' }
			size := if modifier >= 0 { '(${modifier})' } else { '' }
			zone := if oid in [1184, 1266] { 'with' } else { 'without' }
			'${base}${size} ${zone} time zone'
		}
		1700 {
			if modifier >= 4 {
				bits := modifier - 4
				precision := bits >> 16
				scale := ((bits & 2047) ^ 1024) - 1024
				'numeric(${precision},${scale})'
			} else {
				'numeric'
			}
		}
		else { '???' }
	}
	return vsql.new_varchar_value(name)
}
