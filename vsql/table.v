// table.v is the definition of a table (columns names and types).

module vsql

// A column definition.
pub struct Column {
pub:
	// name resolves to the actual canonical location. If you only need the column
	// name itself, you can use name.sub_entity_name.
	name Identifier
	// typ of the column contains more specifics like size and precision.
	typ Type
	// not_null will be true if ``NOT NULL`` was specified on the column.
	not_null bool
}

// str returns the column definition like:
//
//   "foo" INT
//   BAR DOUBLE PRECISION NOT NULL
pub fn (c Column) str() string {
	mut f := '${c.name} ${c.typ}'
	if c.not_null {
		f += ' NOT NULL'
	}

	return f
}

type Columns = []Column

fn (c Columns) str() string {
	mut s := []string{}
	for col in c {
		s << col.str()
	}

	return s.join(', ')
}

// Represents the structure of a table.
pub struct Table {
mut:
	// The tid is the transaction ID that created this table.
	tid int
pub mut:
	// The name of the table including the schema.
	name Identifier
	// The column definitions for the table.
	columns Columns
	// If the table has a PRIMARY KEY defined the column (or columns) will be
	// defined here in order.
	primary_key     []string
	primary_key_name string
	constraints     []TableConstraint
	column_defaults map[string]ColumnDefault
	// Virtual tables are supplied by their provider.
	is_virtual bool
}

// Convenience method for returning the ordered list of column names.
pub fn (t Table) column_names() []string {
	mut names := []string{}
	for col in t.columns {
		names << col.name.sub_entity_name
	}

	return names
}

// primary_constraint_name returns the generated catalog name for the table's primary key.
pub fn (t Table) primary_constraint_name() string {
	if t.primary_key_name != '' { return t.primary_key_name }
	name := t.name.entity_name
	label := if name == name.to_upper() { name.to_lower() } else { name }
	return label + '_pkey'
}

// Find a column by name, or return a SQLSTATE 42703 error.
pub fn (t Table) column(name string) !Column {
	for col in t.columns {
		if name == col.name.sub_entity_name {
			return col
		}
	}

	return sqlstate_42703(name) // column does not exist
}

fn (t Table) bytes() []u8 {
	mut b := new_empty_bytes()

	b.write_identifier(t.name)

	b.write_u8(u8(t.primary_key.len))
	for s in t.primary_key {
		b.write_string1(s)
	}

	for col in t.columns {
		b.write_string1(col.name.sub_entity_name)
		b.write_u8(col.typ.number())
		b.write_bool(col.not_null)
		b.write_i32(col.typ.size)
		b.write_i16(col.typ.scale)
	}

	return b.bytes()
}

// Returns the CREATE TABLE statement, including the ';'.
pub fn (t Table) str() string {
	mut s := 'CREATE TABLE ${t.name} ('
	mut cols := []string{}

	for col in t.columns {
		cols << '  ${col}'
	}

	return s + '\n' + cols.join(',\n') + '\n);'
}

// A TableOperation requires that up to rows in the table be read. The number of
// rows read may be limited and/or an offset (rows to skip) provided.
struct TableOperation {
	table_name Identifier
	// table_is_subplan is true if the table_name should be executed from the
	// subplans instead of a real table.
	table_is_subplan    bool
	table               Table
	params              map[string]Value
	equality            ?ScanEquality
	equalities          []ScanEquality
	ranges              []ScanRange
	scan_columns        []string
	scan_order          []ScanOrder
	ordered_plan        ?OrderedScanChoice
	selector            ?ScanSelector
	scan_note           string
	view_source_columns []string
mut:
	scan_limit int
	batch_hint int
	conn       &Connection
	subplans   map[string]Plan
}

fn (o TableOperation) str() string {
	base := 'TABLE ${o.table_name} (${o.pretty_columns()})'
	return if o.scan_note == '' { base } else { '${base} ${o.scan_note}' }
}

// We could just render `o.table.columns`. However, it makes the output extra
// verbose, so we only show the column names.
fn (o TableOperation) pretty_columns() Columns {
	mut cols := []Column{}
	for c in o.table.columns {
		cols << Column{Identifier{
			sub_entity_name: c.name.sub_entity_name
		}, c.typ, c.not_null}
	}

	return cols
}

fn (o TableOperation) columns() Columns {
	return o.table.columns
}

fn (o TableOperation) has_backend_cursor() bool {
	if o.table_is_subplan {
		return false
	}
	catalog := o.conn.catalogs[o.table_name.catalog_name] or { return false }
	return catalog.backend != none
}

fn (mut o TableOperation) open_backend_cursor() !ScanCursor {
	mut catalog := o.conn.catalogs[o.table_name.catalog_name] or {
		return error('unknown catalog: ${o.table_name.catalog_name}')
	}
	if mut backend := catalog.backend {
		return backend.open_scan(o.table, ScanRequest{ columns: o.scan_columns, equality: o.equality, equalities: o.equalities, ranges: o.ranges, order: o.scan_order, ordered_plan: o.ordered_plan, batch_hint: o.batch_hint, selector: o.selector, limit: o.scan_limit })
	}
	return error('table has no external storage backend')
}

fn (stored BackendRow) sql_row(table Table) !Row {
	return stored.scan_row(table, [])
}

fn (stored BackendRow) scan_row(table Table, columns []string) !Row {
	mut data := map[string]Value{}
	for col in table.columns {
		if columns.len > 0 && col.name.sub_entity_name !in columns { continue }
		data[col.name.id()] = stored.values[col.name.sub_entity_name] or {
			return error('storage backend omitted column ${col.name}')
		}
	}
	return Row{stored.key, 0, data}
}

fn (mut o TableOperation) execute(_ []Row) ![]Row {
	mut rows := []Row{}

	if o.table_is_subplan {
		mut subplan := o.subplans[o.table_name.id()] or { return error('missing subplan: ${o.table_name}') }
		for row in subplan.execute([]Row{})! {
			mut data := map[string]Value{}
			if o.view_source_columns.len > 0 {
				for i, label in o.view_source_columns {
					data[o.table.columns[i].name.id()] = row.get(label)!
				}
			} else {
				for k, v in row.data {
					data['${o.table_name}.${k}'] = v
				}
			}

			rows << new_row(data)
		}
	} else {
		mut catalog := o.conn.catalogs[o.table_name.catalog_name] or {
			return error('unknown catalog: ${o.table_name.catalog_name}')
		}
		if catalog.backend != none {
			mut cursor := o.open_backend_cursor()!
			for {
				stored, found := cursor.next()!
				if !found {
					break
				}
				rows << stored.scan_row(o.table, o.scan_columns)!
			}
		} else {
			rows = catalog.storage.read_rows(o.table_name)!
		}
	}

	return rows
}
