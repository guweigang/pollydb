module storage

import time
import vsql

struct SQLHistoricalField {
	present bool
	data    []u8
}

struct SQLHistoricalInput {
	slot     int
	alias    string
	column   ColumnDef
	fallback []u8
}

struct SQLHistoricalCast {
	inputs       []SQLHistoricalInput
	expression   string
	qualifier    vsql.Identifier
	clock_unix   i64
	clock_offset i16
	pg_identifiers bool
}

fn (conversion SQLHistoricalCast) compile_expression() !vsql.RowProgram {
	columns := conversion.inputs.map(vsql.Column{
		name:     vsql.Identifier{ ...conversion.qualifier, sub_entity_name: it.alias }
		typ:      it.column.sql_type()
		not_null: !it.column.nullable
	})
	return vsql.compile_row_expression(conversion.expression, vsql.Table{
		name:    conversion.qualifier
		columns: columns
	}, conversion.pg_identifiers)
}

fn (codec TypedRowCodec) sql_historical_value(slot int, column ColumnDef, fallback []u8, fields []SQLHistoricalField) !ColumnValue {
	if slot < fields.len {
		return if fields[slot].present {
			TypedValueEncoder.decode_value(fields[slot].data, column.typ)!
		} else {
			ColumnValue(NullValue{})
		}
	}
	if conversion := codec.table.sql_layout.casts[slot.str()] {
		clock := time.unix(conversion.clock_unix)
		next := if conversion.expression == '' {
			input := conversion.inputs[0]
			old := codec.sql_historical_value(input.slot, input.column, input.fallback, fields)!
			cast_sql_column_value(old, input.column, column, clock, conversion.clock_offset)!
		} else {
			program := codec.sql_history_programs[slot.str()] or { conversion.compile_expression()! }
			mut args := map[string]vsql.Value{}
			for input in conversion.inputs {
				value := codec.sql_historical_value(input.slot, input.column, input.fallback, fields)!
				args[input.alias] = input.column.sql_scalar_value(value)!
			}
			value := program.evaluate_at(args, clock, conversion.clock_offset)!
			store_sql_cast_value(value, column, clock, conversion.clock_offset)!
		}
		TypedValueEncoder.validate(column, next)!
		return next
	}
	if fallback.len > 0 {
		return TypedValueEncoder.decode_value(fallback, column.typ)
	}
	return NullValue{}
}

fn cast_sql_column_value(value ColumnValue, source ColumnDef, target ColumnDef, clock time.Time, offset i16) !ColumnValue {
	return store_sql_cast_value(source.sql_scalar_value(value)!, target, clock, offset)
}

fn store_sql_cast_value(value vsql.Value, target ColumnDef, clock time.Time, offset i16) !ColumnValue {
	new := vsql.cast_schema_value(value, target.sql_type(), clock, offset)!
	if new.is_null {
		return NullValue{}
	}
	if target.sql_fixed_kind != .none {
		return new.as_fixed_point(target.sql_type())!.fixed_point_text()
	}
	if target.sql_temporal_kind != .none {
		return new.temporal_text()
	}
	return match target.typ {
		.bool_ { ColumnValue(new.bool_value() == .is_true) }
		.i64_ { ColumnValue(new.int_value()) }
		.f32_, .f64_ {
			ColumnValue(TypedValueEncoder.normalize_float(new.f64_value(), target.typ)!)
		}
		.string_ { ColumnValue(new.string_value()) }
		else { sql_constraint_error('0A000', 'unsupported target column type ${target.typ}') }
	}
}

fn sql_cast_column_default(old ColumnDef, target ColumnDef, clock time.Time, offset i16) !ColumnDef {
	if old.sql_default.kind == .literal {
		value := TypedValueEncoder.decode_value(old.sql_default.encoded, old.typ)!
		converted := cast_sql_column_value(value, old, target, clock, offset)!
		return target.with_sql_literal_default(converted)
	}
	return target.with_sql_default(old.sql_default)
}

pub fn (mut session TransactionSession) stage_sql_set_type(database PersistentDatabase, name string, column ColumnDef, aliases []string, qualifier vsql.Identifier, expression string, clock time.Time, offset i16, pg_identifiers bool) ! {
	spec := session.table_spec(name)!
	old := spec.table.column(column.name)!
	session.validate_view_table_drop(name)!
	guard_sql_column_change(database, spec, old, true)!
	if column.typ == .blob_ || old.typ in [.blob_, .markdown_, .enum_] || old.default_current_timestamp || old.auto_update_current_timestamp {
		return sql_constraint_error('0A000', 'column ${old.name} has a native storage or timestamp policy')
	}
	for index in spec.indexes {
		if index.indexes_column(old.name) || old.name in index.stored_columns || index.stores_full_row() {
			return sql_constraint_error('2BP01', 'column ${old.name} is used by index ${index.name}')
		}
	}
	if old.name in spec.table.primary_key && column.sql_type().typ !in [.is_bigint, .is_integer,
		.is_smallint, .is_boolean, .is_character, .is_varchar] {
		return sql_constraint_error('42804', 'type ${column.sql_type()} is unsupported for a primary key')
	}
	target := sql_cast_column_default(old, column, clock, offset)!
	layout := sql_alter_layout(spec.table, aliases)
	old_slot := layout.row.slots.index(old.name)
	mut slots := layout.row.slots.clone()
	slots[old_slot] = ''
	slots << old.name
	mut casts := layout.row.casts.clone()
	mut inputs := []SQLHistoricalInput{}
	for i, input in spec.table.columns {
		if expression == '' && input.name != old.name {
			continue
		}
		inputs << SQLHistoricalInput{
			slot:     layout.row.slots.index(input.name)
			alias:    aliases[i]
			column:   input
			fallback: layout.row.missing[input.name]
		}
	}
	change := SQLHistoricalCast{
		inputs:       inputs
		expression:   expression
		qualifier:    qualifier
		clock_unix:   clock.local_unix()
		clock_offset: offset
		pg_identifiers: pg_identifiers
	}
	if expression == '' {
		casts[(slots.len - 1).str()] = change
	} else {
		program := change.compile_expression()!
		references := program.column_names()
		bound := inputs.filter(it.alias in references)
		if bound.any(it.column.typ == .blob_) {
			return sql_constraint_error('0A000', 'USING cannot read BLOB content')
		}
		if bound.any(it.column.typ == .markdown_) {
			return sql_constraint_error('0A000', 'USING cannot read Markdown content')
		}
		casts[(slots.len - 1).str()] = SQLHistoricalCast{ ...change, inputs: bound }
	}
	mut missing := layout.row.missing.clone()
	missing.delete(old.name)
	table := TableDef{
		...spec.table
		columns: spec.table.columns.map(if it.name == old.name { target } else { it })
	}.with_sql_layout(SQLTableLayout{
		row:     SQLRowLayout{ minimum: layout.row.minimum, slots: slots, missing: missing, casts: casts }
		aliases: layout.aliases
	})!
	next := TypedTableSpec.new(table, spec.indexes)!
	mut specs := session.working_set.tx.specs.clone()
	specs[name] = next
	validate_sql_constraint_catalog(session.sql_table_constraints, specs)!
	tree := session.working_set.tx.current_tree()
	validate_layout_tree(tree, table)!
	validate_sql_constraint_tree(tree, specs, session.sql_table_constraints)!
	session.replace_staged_table_spec(next, tree)!
}
