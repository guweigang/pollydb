module pollypg

import vsql

struct PgRelation {
	table   vsql.Table
	oid     i64
	details vsql.RelationDetails
	indexes []PgRelationIndex
}

struct PgRelationIndex {
	name           string
	oid            i64
	method         string
	columns        []string
	primary        bool
	constraint_oid i64
}

fn pg_relations(mut db vsql.Connection) ![]PgRelation {
	mut source := db.catalog()
	catalog := source.statement_relation_catalog()!
	mut relations := []PgRelation{cap: catalog.len}
	for entry in catalog {
		table := entry.table
		oid := pg_relation_oid(table.name)
		details := entry.details
		mut indexes := []PgRelationIndex{}
		if table.primary_key.len > 0 {
			name := table.primary_constraint_name()
			indexes << pg_relation_index(oid, name, 'btree', table.primary_key, true,
				pg_relation_constraint_oid(oid, name))
		}
		for constraint in details.constraints {
			if constraint.kind == 'u' {
				indexes << pg_relation_index(oid, constraint.name, 'btree', constraint.columns,
					false, pg_relation_constraint_oid(oid, constraint.name))
			}
		}
		for index in details.indexes {
			indexes << pg_relation_index(oid, index.name, index.method, index.columns, false, 0)
		}
		relations << PgRelation{ table: table, oid: oid, details: details, indexes: indexes }
	}
	return relations
}

struct PgCatalogObject {
	name vsql.Identifier
	oid  i64
	kind string
}

fn pg_view_and_sequence_objects(mut catalog vsql.CatalogConnection, schemas []string) ![]PgCatalogObject {
	mut objects := []PgCatalogObject{}
	for name in catalog.visible_view_names() {
		if name.schema_name in schemas {
			objects << PgCatalogObject{ name: name, oid: pg_catalog_oid('view', name.str()), kind: 'v' }
		}
	}
	for sequence in catalog.sequence_definitions()! {
		name := sequence.name
		if name.schema_name in schemas {
			objects << PgCatalogObject{ name: name, oid: pg_sequence_oid(name), kind: 'S' }
		}
	}
	return objects
}

fn pg_sequence_oid(name vsql.Identifier) i64 {
	return pg_catalog_oid('sequence', name.str())
}

fn pg_relation_oid(name vsql.Identifier) i64 {
	return pg_catalog_oid('relation', name.str())
}

fn pg_relation_constraint_oid(relation_oid i64, name string) i64 {
	return pg_catalog_oid('constraint', '${relation_oid}:${name}')
}

fn pg_relation_index(relation_oid i64, name string, method string, columns []string, primary bool, constraint_oid i64) PgRelationIndex {
	return PgRelationIndex{
		name:           pg_catalog_label(name)
		oid:            pg_catalog_oid('index', '${relation_oid}:${name}')
		method:         method
		columns:        columns
		primary:        primary
		constraint_oid: constraint_oid
	}
}

const pg_access_methods = {
	'heap':            i64(2)
	'btree':           i64(403)
	'gin':             i64(2742)
	'polly_fts':       i64(8100)
	'polly_embedding': i64(8101)
	'polly_selector':  i64(8102)
	'polly_json':      i64(8103)
	'pollytree':       i64(8104)
	'file':            i64(8105)
	'memory':          i64(8106)
}

fn register_pg_relations(mut db vsql.Connection, owner_oid i64) ! {
	engine := db.catalog().storage_engine()
	table_method := pg_access_methods[engine] or { pg_access_methods['heap'] }
	table_storage := pg_relation_storage_description(engine, 'r')
	index_storage := pg_relation_storage_description(engine, 'i')
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_am (oid BIGINT, amname VARCHAR(64))',
		fn (mut rows vsql.VirtualTable) ! {
			for name, oid in pg_access_methods {
				rows.next_values([vsql.new_bigint_value(oid), vsql.new_varchar_value(name)])
			}
			rows.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_class (
		oid BIGINT, relname VARCHAR(256), relnamespace BIGINT, relkind VARCHAR(1),
		relowner BIGINT, relam BIGINT, relchecks INTEGER, relhasindex BOOLEAN, relhasrules BOOLEAN,
		relhastriggers BOOLEAN, relrowsecurity BOOLEAN, relforcerowsecurity BOOLEAN,
		relispartition BOOLEAN, reltablespace BIGINT, reloftype BIGINT, relpersistence VARCHAR(1),
		relreplident VARCHAR(1), reltoastrelid BIGINT, reloptions VARCHAR(4096),
		pollydb_storage VARCHAR(256), reltuples REAL)',
		fn [mut db, owner_oid, engine, table_method, table_storage, index_storage] (mut rows vsql.VirtualTable) ! {
			relations := pg_relations(mut db)!
			// psql asks for foreign-key details when this flag is set. PollyDB
			// enforces the relationships in storage, without user triggers.
			mut foreign_key_tables := map[i64]bool{}
			for relation in relations {
				for constraint in relation.details.constraints {
					if constraint.kind == 'f' {
						foreign_key_tables[relation.oid] = true
						foreign_key_tables[pg_relation_oid(constraint.referenced_table)] = true
					}
				}
			}
			for relation in relations {
				namespace := pg_catalog_oid('schema', relation.table.name.schema_name)
				checks := relation.details.constraints.filter(it.kind == 'c').len
				pg_class_row(mut rows, relation.oid, pg_catalog_label(relation.table.name.entity_name),
					namespace, owner_oid, if relation.table.is_virtual { 'v' } else { 'r' },
					table_method, checks, relation.indexes.len > 0, foreign_key_tables[relation.oid], table_storage)
				for index in relation.indexes {
					pg_class_row(mut rows, index.oid, index.name, namespace, owner_oid, 'i',
						pg_access_methods[index.method], 0, false, false, index_storage)
				}
			}
			mut catalog := db.catalog()
			schemas := catalog.schemas()!.map(it.name)
			for object in pg_view_and_sequence_objects(mut catalog, schemas)! {
				pg_class_row(mut rows, object.oid, pg_catalog_label(object.name.entity_name),
					pg_catalog_oid('schema', object.name.schema_name), owner_oid, object.kind,
					0, 0, false, false, pg_relation_storage_description(engine, object.kind))
			}
			rows.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_attribute (
		attrelid BIGINT, attnum INTEGER, attname VARCHAR(256), atttypid BIGINT,
		attnotnull BOOLEAN, attisdropped BOOLEAN, atttypmod INTEGER, atthasdef BOOLEAN,
		attidentity VARCHAR(1), attgenerated VARCHAR(1), attcollation BIGINT,
		attstorage VARCHAR(1), attcompression VARCHAR(1), attstattarget INTEGER)',
		fn [mut db] (mut rows vsql.VirtualTable) ! {
			for relation in pg_relations(mut db)! {
				for i, column in relation.table.columns {
					name := column.name.sub_entity_name
					pg_attribute_row(mut rows, relation.oid, i + 1, column,
						column.not_null || name in relation.table.primary_key,
						name in relation.details.defaults)
				}
				for index in relation.indexes {
					for i, name in index.columns {
						column := relation.table.column(name)!
						pg_attribute_row(mut rows, index.oid, i + 1, column,
							column.not_null || name in relation.table.primary_key, false)
					}
				}
			}
			for name in db.catalog().visible_view_names() {
				oid := pg_catalog_oid('view', name.str())
				for i, column in db.describe_catalog_view(name)! {
					pg_attribute_row(mut rows, oid, i + 1, column, false, false)
				}
			}
			rows.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_attrdef (adrelid BIGINT, adnum INTEGER, adbin VARCHAR(4096))',
		fn [mut db] (mut rows vsql.VirtualTable) ! {
			for relation in pg_relations(mut db)! {
				for i, column in relation.table.columns {
					if expression := relation.details.defaults[column.name.sub_entity_name] {
						rows.next_values([vsql.new_bigint_value(relation.oid),
							vsql.new_integer_value(i + 1), vsql.new_varchar_value(expression)])
					}
				}
			}
			rows.done()
		})!
	register_pg_relation_constraints(mut db)!
	register_pg_sequences(mut db)!
	register_pg_relation_functions(mut db)!
	register_empty_pg_relation_catalogs(mut db)!
}

fn pg_attribute_row(mut rows vsql.VirtualTable, oid i64, position int, column vsql.Column, not_null bool, has_default bool) {
	rows.next_values([
		vsql.new_bigint_value(oid),
		vsql.new_integer_value(position),
		vsql.new_varchar_value(pg_catalog_label(column.name.sub_entity_name)),
		vsql.new_bigint_value(pg_type_oid(column.typ.typ)),
		vsql.new_boolean_value(not_null),
		vsql.new_boolean_value(false),
		vsql.new_integer_value(pg_relation_typmod(column.typ)),
		vsql.new_boolean_value(has_default),
		vsql.new_varchar_value(''),
		vsql.new_varchar_value(''),
		vsql.new_bigint_value(0),
		// Stock psql only recognizes PostgreSQL's four attribute storage codes.
		// PollyDB has no per-column TOAST policy. Report actual storage separately.
		vsql.new_varchar_value('p'),
		vsql.new_null_value(.is_varchar),
		vsql.new_integer_value(-1),
	])
}

fn pg_relation_storage_description(engine string, kind string) string {
	if kind == 'v' {
		return 'pollydb_storage=computed from the view query; no stored rows'
	}
	if kind !in ['r', 'i'] {
		return ''
	}
	location := match engine {
		'pollytree' { 'content-addressed repository tree nodes' }
		'file' { 'tree node blobs in the SQLite .pollydb file' }
		'memory' { 'in-process tree nodes' }
		else { return '' }
	}
	payload := if kind == 'i' { 'index entries' } else { 'typed rows' }
	return 'pollydb_storage=${engine}: ${payload} in ${location}'
}

fn pg_class_row(mut rows vsql.VirtualTable, oid i64, name string, namespace i64, owner i64, kind string, method i64, checks int, has_index bool, has_fk bool, description string) {
	no := vsql.new_boolean_value(false)
	zero := vsql.new_bigint_value(0)
	rows.next_values([
		vsql.new_bigint_value(oid),
		vsql.new_varchar_value(name),
		vsql.new_bigint_value(namespace),
		vsql.new_varchar_value(kind),
		vsql.new_bigint_value(owner),
		vsql.new_bigint_value(method),
		vsql.new_integer_value(checks),
		vsql.new_boolean_value(has_index),
		no,
		vsql.new_boolean_value(has_fk),
		no,
		no,
		no,
		zero,
		zero,
		vsql.new_varchar_value('p'),
		vsql.new_varchar_value('d'),
		zero,
		vsql.new_null_value(.is_varchar),
		vsql.new_varchar_value(description),
		// Like an unanalyzed PostgreSQL table, there is no planner estimate.
		// Clients can use COUNT when they need an exact result.
		vsql.new_real_value(-1),
	])
}

fn pg_relation_typmod(typ vsql.Type) int {
	match typ.typ {
		.is_varchar, .is_character {
			return if typ.size > 0 { typ.size + 4 } else { -1 }
		}
		.is_decimal, .is_numeric {
			return if typ.size > 0 { ((typ.size << 16) | (int(typ.scale) & 2047)) + 4 } else { -1 }
		}
		.is_time_without_time_zone, .is_time_with_time_zone,
		.is_timestamp_without_time_zone, .is_timestamp_with_time_zone {
			return typ.size
		}
		else { return -1 }
	}
}

fn register_pg_relation_constraints(mut db vsql.Connection) ! {
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_index (
		indexrelid BIGINT, indrelid BIGINT, indisprimary BOOLEAN, indisunique BOOLEAN,
		indisclustered BOOLEAN, indisvalid BOOLEAN, indisreplident BOOLEAN, indnkeyatts INTEGER,
		indimmediate BOOLEAN, indnullsnotdistinct BOOLEAN, indpred VARCHAR(4096))',
		fn [mut db] (mut rows vsql.VirtualTable) ! {
			no := vsql.new_boolean_value(false)
			for relation in pg_relations(mut db)! {
				for index in relation.indexes {
					rows.next_values([vsql.new_bigint_value(index.oid),
						vsql.new_bigint_value(relation.oid), vsql.new_boolean_value(index.primary),
						vsql.new_boolean_value(index.constraint_oid != 0), no,
						vsql.new_boolean_value(true), no, vsql.new_integer_value(index.columns.len),
						vsql.new_boolean_value(true), no, vsql.new_null_value(.is_varchar)])
				}
			}
			rows.done()
		})!
	db.register_virtual_table('CREATE TABLE pg_catalog.pg_constraint (
		oid BIGINT, conname VARCHAR(256), contype VARCHAR(1), conrelid BIGINT, confrelid BIGINT,
		conindid BIGINT, conparentid BIGINT, condeferrable BOOLEAN, condeferred BOOLEAN, convalidated BOOLEAN)',
		fn [mut db] (mut rows vsql.VirtualTable) ! {
			for relation in pg_relations(mut db)! {
				for index in relation.indexes {
					if index.primary {
						pg_constraint_row(mut rows, index.constraint_oid, index.name, 'p', relation.oid,
							0, index.oid)
					}
				}
				for constraint in relation.details.constraints {
					oid := pg_relation_constraint_oid(relation.oid, constraint.name)
					mut index_oid := i64(0)
					for index in relation.indexes {
						if index.constraint_oid == oid {
							index_oid = index.oid
							break
						}
					}
					target := if constraint.kind == 'f' {
						pg_relation_oid(constraint.referenced_table)
					} else {
						i64(0)
					}
					pg_constraint_row(mut rows, oid, pg_catalog_label(constraint.name), constraint.kind,
						relation.oid, target, index_oid)
				}
			}
			rows.done()
		})!
}

fn pg_constraint_row(mut rows vsql.VirtualTable, oid i64, name string, kind string, relation_oid i64, target_oid i64, index_oid i64) {
	rows.next_values([vsql.new_bigint_value(oid), vsql.new_varchar_value(name),
		vsql.new_varchar_value(kind), vsql.new_bigint_value(relation_oid),
		vsql.new_bigint_value(target_oid), vsql.new_bigint_value(index_oid), vsql.new_bigint_value(0),
		vsql.new_boolean_value(false), vsql.new_boolean_value(false), vsql.new_boolean_value(true)])
}

fn pg_identifier(name string) string {
	label := pg_catalog_label(name)
	if label != '' && label[0] !in [`0`, `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]
		&& label.bytes().all((it >= `a` && it <= `z`) || (it >= `0` && it <= `9`) || it == `_`) {
		return label
	}
	return '"' + label.replace('"', '""') + '"'
}

fn pg_relation_label(name vsql.Identifier, current_schema string) string {
	if name.schema_name == current_schema {
		return pg_identifier(name.entity_name)
	}
	return '${pg_identifier(name.schema_name)}.${pg_identifier(name.entity_name)}'
}

fn pg_constraint_definition(relation PgRelation, oid i64, current_schema string) ?string {
	for index in relation.indexes {
		if index.primary && index.constraint_oid == oid {
			return 'PRIMARY KEY (' + index.columns.map(pg_identifier(it)).join(', ') + ')'
		}
	}
	for constraint in relation.details.constraints {
		if pg_relation_constraint_oid(relation.oid, constraint.name) != oid {
			continue
		}
		columns := constraint.columns.map(pg_identifier(it)).join(', ')
		match constraint.kind {
			'u' { return 'UNIQUE (${columns})' }
			'c' { return 'CHECK (${constraint.check_expression})' }
			else {
				table := pg_relation_label(constraint.referenced_table, current_schema)
				target := constraint.referenced_columns.map(pg_identifier(it)).join(', ')
				mut definition := 'FOREIGN KEY (${columns}) REFERENCES ${table}(${target})'
				if constraint.on_update != 'no_action' {
					definition += ' ON UPDATE ' + constraint.on_update.replace('_', ' ').to_upper()
				}
				if constraint.on_delete != 'no_action' {
					definition += ' ON DELETE ' + constraint.on_delete.replace('_', ' ').to_upper()
				}
				return definition
			}
		}
	}
	return none
}

// These PostgreSQL catalogs represent features that PollyDB has no objects for.
fn register_empty_pg_relation_catalogs(mut db vsql.Connection) ! {
	for definition in [
		'pg_policy (polname VARCHAR(63), polpermissive BOOLEAN, polroles VARCHAR(255), polqual VARCHAR(255), polwithcheck VARCHAR(255), polcmd VARCHAR(1), polrelid BIGINT)',
		'pg_statistic_ext (oid BIGINT, stxrelid BIGINT, stxnamespace BIGINT, stxname VARCHAR(63), stxkind VARCHAR(32), stxstattarget INTEGER)',
		'pg_publication (oid BIGINT, pubname VARCHAR(63), puballtables BOOLEAN)',
		'pg_trigger (oid BIGINT, tgname VARCHAR(63), tgenabled VARCHAR(1), tgisinternal BOOLEAN, tgrelid BIGINT, tgparentid BIGINT)',
		'pg_inherits (inhparent BIGINT, inhrelid BIGINT, inhseqno INTEGER, inhdetachpending BOOLEAN)',
		'pg_depend (classid BIGINT, objid BIGINT, refclassid BIGINT, refobjid BIGINT, refobjsubid INTEGER, deptype VARCHAR(1))',
		'pg_rewrite (oid BIGINT, rulename VARCHAR(63), ev_class BIGINT)',
	] {
		db.register_virtual_table('CREATE TABLE pg_catalog.${definition}',
			fn (mut rows vsql.VirtualTable) ! {
				rows.done()
			})!
	}
}
