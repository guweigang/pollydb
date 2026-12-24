module storage

import core
import strings
import sync
import vsql

@[heap]
struct SqlCheckProgramCache {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	entries core.FifoCache[vsql.RowProgram] = core.FifoCache[vsql.RowProgram]{
		capacity: 128
	}
}

const sql_check_program_cache = &SqlCheckProgramCache{}

pub fn sql_check_cache_len() int {
	mut cache := sql_check_program_cache
	mut mu := cache.mutex
	mu.@lock()
	defer { mu.unlock() }
	return cache.entries.len()
}

fn sql_check_cache_key(table TableDef, constraint SQLConstraint) !string {
	mut sb := strings.new_builder(128)
	sb.write_string(table.name)
	sb.write_u8(0)
	sb.write_string(constraint.check_table.str())
	sb.write_u8(0)
	sb.write_u8(if constraint.pg_identifiers { u8(`1`) } else { u8(`0`) })
	sb.write_u8(0)
	sb.write_string(constraint.check_expression)
	sb.write_u8(0)
	for i, field in constraint.columns {
		col := table.column(field)!
		sb.write_string(col.name)
		sb.write_u8(`:`)
		sb.write_string(constraint.check_aliases[i])
		sb.write_u8(`:`)
		sb.write_string(int(col.typ).str())
		sb.write_u8(`:`)
		sb.write_u8(if col.nullable { u8(`1`) } else { u8(`0`) })
		sb.write_u8(`:`)
		sb.write_string(col.integer_bits.str())
		sb.write_u8(`:`)
		sb.write_string(col.character_width.str())
		sb.write_u8(`:`)
		sb.write_u8(if col.fixed_characters { u8(`1`) } else { u8(`0`) })
		sb.write_u8(`:`)
		sb.write_string(int(col.sql_temporal_kind).str())
		sb.write_u8(`:`)
		sb.write_string(col.sql_temporal_precision.str())
		sb.write_u8(`:`)
		sb.write_string(int(col.sql_fixed_kind).str())
		sb.write_u8(`:`)
		sb.write_string(col.sql_fixed_precision.str())
		sb.write_u8(`:`)
		sb.write_string(col.sql_fixed_scale.str())
		sb.write_u8(`;`)
	}
	return sb.str()
}

pub fn new_sql_check(table TableDef, name string, expression string, aliases []string, qualifier vsql.Identifier, pg_identifiers ...bool) !SQLConstraint {
	columns := table.columns.map(it.name)
	initial := SQLConstraint{
		name:             name
		columns:          columns
		check_expression: expression
		check_aliases:    aliases
		check_table:      qualifier
		pg_identifiers:   pg_identifiers.len > 0 && pg_identifiers[0]
	}
	program := compile_sql_check(table, initial)!
	references := program.column_names()
	mut bound := []string{cap: references.len}
	for alias in references {
		column := table.columns[aliases.index(alias)]
		if column.typ == .blob_ {
			return sql_constraint_error('0A000', 'CHECK cannot read BLOB content')
		}
		if column.typ == .markdown_ {
			return sql_constraint_error('0A000', 'CHECK cannot read Markdown content')
		}
		bound << column.name
	}
	return SQLConstraint{
		...initial
		columns:       bound
		check_aliases: references
	}
}

@[heap]
struct SqlCheckCompileBox {
mut:
	program ?vsql.RowProgram
	err     ?IError
}

fn compile_sql_check(table TableDef, constraint SQLConstraint) !vsql.RowProgram {
	if constraint.columns.len != constraint.check_aliases.len
		|| constraint.referenced_table != '' || constraint.referenced_columns.len != 0 {
		return error('invalid CHECK binding on ${table.name}')
	}
	cache_key := sql_check_cache_key(table, constraint)!
	mut cache := sql_check_program_cache
	mut mu := cache.mutex
	mu.@lock()
	if cached := cache.entries.get(cache_key) {
		mu.unlock()
		return cached
	}
	mu.unlock()

	mut columns := []vsql.Column{cap: constraint.columns.len}
	for i, field in constraint.columns {
		column := table.column(field)!
		columns << vsql.Column{
			name:     vsql.Identifier{
				...constraint.check_table
				sub_entity_name: constraint.check_aliases[i]
			}
			typ:      column.sql_type()
			not_null: !column.nullable
		}
	}
	mut box := &SqlCheckCompileBox{}
	core.without_closure_tracking(fn [constraint, columns, mut box] () {
		box.program = vsql.compile_check(constraint.check_expression, vsql.Table{
			name:    constraint.check_table
			columns: columns
		}, constraint.pg_identifiers) or {
			box.err = err
			return
		}
	})
	if err := box.err {
		return err
	}
	program := box.program or { return error('failed to compile CHECK constraint ${constraint.name}') }
	mu.@lock()
	cache.entries.put(cache_key, program)
	mu.unlock()
	return program
}

fn validate_sql_check_row(program vsql.RowProgram, table TableDef, constraint SQLConstraint, columns []ColumnDef, row TypedRowData) ! {
	mut values := map[string]vsql.Value{}
	for i, column in columns {
		values[constraint.check_aliases[i]] = column.sql_scalar_value(row.get(column.name)!)!
	}
	if !program.accepts(values)! {
		return sql_constraint_error('23514', 'check constraint ${constraint.name} on ${table.name} rejected the row')
	}
}

fn validate_sql_check_keys(view TableView, table TableDef, constraint SQLConstraint, keys [][]u8) ! {
	program := compile_sql_check(table, constraint)!
	if view.tree.root.cid == '' || keys.len == 0 {
		return
	}
	columns := constraint.columns.map(table.column(it)!)
	codec := TypedRowCodec.new(table)
	for key in keys {
		item := view.get(key) or { continue }
		row := codec.decode(item.value)!
		validate_sql_check_row(program, table, constraint, columns, row)!
	}
}

fn validate_sql_check_rows(view TableView, table TableDef, constraint SQLConstraint) ! {
	program := compile_sql_check(table, constraint)!
	if view.tree.root.cid == '' {
		return
	}
	columns := constraint.columns.map(table.column(it)!)
	codec := TypedRowCodec.new(table)
	mut cursor := view.raw_cursor([]u8{}, 0)!
	for {
		item := cursor.next() or {
			if err.msg() == 'iterator exhausted' {
				break
			}
			return err
		}
		row := codec.decode(item.value)!
		validate_sql_check_row(program, table, constraint, columns, row)!
	}
}
