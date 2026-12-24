module vsql

pub enum ColumnDefaultKind {
	none
	null_value
	literal
	current_date
	current_time
	current_timestamp
	local_time
	local_timestamp
}

pub struct ColumnDefault {
pub:
	kind      ColumnDefaultKind
	precision int
	value     Value
}

fn clock_column_default(value DatetimeValueFunction) !ColumnDefault {
	clock := match value {
		CurrentDate { ColumnDefault{ kind: .current_date } }
		CurrentTime { ColumnDefault{ kind: .current_time, precision: value.prec } }
		CurrentTimestamp { ColumnDefault{ kind: .current_timestamp, precision: value.prec } }
		LocalTime { ColumnDefault{ kind: .local_time, precision: value.prec } }
		LocalTimestamp { ColumnDefault{ kind: .local_timestamp, precision: value.prec } }
	}
	if clock.precision < 0 || clock.precision > 6 {
		return sqlstate_42601('DEFAULT datetime precision must be between 0 and 6')
	}
	return clock
}

fn cast_column_default_literal(value Value, target Type) !Value {
	mut conn := &Connection{ sql_clock: default_now }
	return cast(mut conn, 'for DEFAULT', value, target)
}

fn (value ColumnDefault) coerce(column Column, mut conn Connection) !ColumnDefault {
	if value.kind != .literal {
		return value
	}
	return ColumnDefault{
		...value
		value: cast(mut conn, 'for DEFAULT on column ${column.name.sub_entity_name}', value.value,
			column.typ)!
	}
}

struct DefaultSpecification {}

fn (_ DefaultSpecification) pstr(_ map[string]Value) string {
	return 'DEFAULT'
}

fn (_ DefaultSpecification) compile(mut c Compiler) !CompileResult {
	typ := c.null_type or { return sqlstate_42601('DEFAULT requires a target column') }
	value := c.default_value or { new_null_value(typ.typ) }
	return value.compile(mut c)
}

fn (catalog CatalogConnection) write_defaults(table Table, conn &Connection) !map[string]Value {
	if backend := catalog.backend {
		clock, offset := conn.sql_clock()
		return backend.write_defaults(table, clock, offset)
	}
	return map[string]Value{}
}
