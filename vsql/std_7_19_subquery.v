module vsql

// ISO/IEC 9075-2:2016(E), 7.19, <subquery>
//
// Specify a scalar value, a row, or a table derived from a <query expression>.

type TablePrimaryBody = Identifier | QueryExpression | RoutineInvocation | SnapshotTableReference

struct ScalarSubquery {
	query &QueryExpression
}

@[heap]
struct ScalarQueryScope {
	tables map[string]Table
	parent ?&ScalarQueryScope
mut:
	row Row
}

fn (scope &ScalarQueryScope) compile_column(name Identifier, conn &Connection) !CompileResult {
	column := name.scoped_column(scope.tables, conn) or {
		if err.code() == sqlstate_to_int('42703') && !name.qualifies_local_table(scope.tables) {
			if parent := scope.parent {
				return parent.compile_column(name, conn)
			}
		}
		return err
	}
	key := column.name.id()
	return CompileResult{
		typ:          column.typ
		contains_agg: false
		run:          fn [scope, key] (mut _ Connection, _ Row, _ map[string]Value) !Value {
			return scope.row.get(key)
		}
	}
}

fn (e ScalarSubquery) pstr(_ map[string]Value) string {
	return '(scalar subquery)'
}

fn compile_subquery(query &QueryExpression, mut c Compiler) !(Plan, &ScalarQueryScope) {
	if c.check_expression {
		return error_with_code('subqueries are not supported in CHECK constraints', sqlstate_to_int('0A000'))
	}
	mut scope := &ScalarQueryScope{ tables: c.tables, parent: c.conn.scalar_scope }
	original := *c.conn
	mut scoped := &Connection{ ...original, strict_column_scope: true, scalar_scope: scope }
	if mut dependencies := scoped.view_dependencies {
		mut common := map[string]bool{}
		for name in scoped.common_tables.keys() {
			common[name] = true
		}
		collect_view_query_scope(*query, scoped, common, mut dependencies.references)!
	}
	plan := create_query_expression_plan(*query, c.params, mut scoped, Correlation{})!
	plan.validate_view_query()!
	return plan, scope
}

fn (e ScalarSubquery) compile(mut c Compiler) !CompileResult {
	mut plan, mut scope := compile_subquery(e.query, mut c)!
	columns := plan.columns()
	if columns.len != 1 {
		return sqlstate_42601('scalar subquery must return exactly one column')
	}
	column := columns[0]
	return CompileResult{
		typ:          column.typ
		contains_agg: false
		run:          fn [mut scope, mut plan, column] (mut _ Connection, row Row, _ map[string]Value) !Value {
			scope.row = row
			results := plan.execute([]Row{})!
			if results.len > 1 {
				return error_with_code('more than one row returned by a scalar subquery',
					sqlstate_to_int('21000'))
			}
			if results.len == 0 {
				return new_null_value(column.typ.typ)
			}
			return results[0].get(column.name.sub_entity_name)
		}
	}
}
