module vsql

// ISO/IEC 9075-2:2016(E), 4.26, SQL-schemas

// Represents a schema.
pub struct Schema {
	// The tid is the transaction ID that created this table.
	tid int
pub:
	// The name of the schema is case-sensitive.
	name string
}

fn (s Schema) bytes() []u8 {
	mut b := new_empty_bytes()
	b.write_string1(s.name)

	return b.bytes()
}

// Returns the CREATE SCHEMA statement for this schema, including the ';'.
fn (s Schema) str() string {
	return 'CREATE SCHEMA ${s.name};'
}
