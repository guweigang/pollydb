module vsql

struct Compiler {
	tables            map[string]Table
	unqualified_table string
	params            map[string]Value @[required]
mut:
	conn &Connection @[required]
	// context is used to describe the indetifier environment. For example, in an
	// UPDATE statement we know the table we're operating on and so any
	// identifiers have to be reoslved against that instead of just searching all
	// tables.
	context Identifier
	// Untyped NULLs should be treated as this type.
	null_type        ?Type
	default_value    ?Value
	check_expression bool
	aggregates       map[string]AggregateFunction
	windows          map[string]WindowFunction
	check_columns    map[string]bool
}

type CompiledFn = fn (mut conn Connection, data Row, params map[string]Value) !Value

struct CompileResult {
	run            CompiledFn @[required]
	typ            Type       @[required]
	contains_agg   bool       @[required]
	parameter_name string
	pg_unknown_text ?string
}

fn (c CompileResult) with_agg(contains_agg bool) CompileResult {
	return CompileResult{
		...c
		contains_agg: contains_agg
	}
}

// Recursive syntax tree edges are references so their V sum types have a finite size.
fn ast_ref[T](value T) &T {
	node := value
	return &node
}
