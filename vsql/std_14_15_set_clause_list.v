module vsql

// ISO/IEC 9075-2:2016(E), 14.15, <set clause list>
//
// Specify a list of updates.

type UpdateSource = DefaultSpecification | NullSpecification | ValueExpression

fn (e UpdateSource) pstr(params map[string]Value) string {
	return match e {
		ValueExpression, NullSpecification, DefaultSpecification {
			e.pstr(params)
		}
	}
}

fn (e UpdateSource) compile(mut c Compiler) !CompileResult {
	match e {
		ValueExpression, NullSpecification, DefaultSpecification {
			return e.compile(mut c)!
		}
	}
}

fn merge_update_assignments(head map[string]UpdateSource, tail map[string]UpdateSource) !map[string]UpdateSource {
	mut assignments := head.clone()
	for name, value in tail {
		if name in assignments {
			return sqlstate_42601('duplicate assignment to column ${name}')
		}
		assignments[name] = value
	}
	return assignments
}
