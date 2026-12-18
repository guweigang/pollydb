module storage

import vsql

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

fn compile_sql_check(table TableDef, constraint SQLConstraint) !vsql.RowProgram {
	if constraint.columns.len != constraint.check_aliases.len
		|| constraint.referenced_table != '' || constraint.referenced_columns.len != 0 {
		return error('invalid CHECK binding on ${table.name}')
	}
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
	return vsql.compile_check(constraint.check_expression, vsql.Table{
		name:    constraint.check_table
		columns: columns
	}, constraint.pg_identifiers)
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
		mut values := map[string]vsql.Value{}
		for i, column in columns {
			values[constraint.check_aliases[i]] = column.sql_scalar_value(row.get(column.name)!)!
		}
		if !program.accepts(values)! {
			return sql_constraint_error('23514', 'check constraint ${constraint.name} on ${table.name} rejected the row')
		}
	}
}
