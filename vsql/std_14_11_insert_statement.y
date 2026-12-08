%%

insert_statement:
  INSERT INTO insertion_target insert_columns_and_source insert_conflict_clause returning_clause {
    stmt := $4.v as InsertStatement
    $$.v = Stmt(InsertStatement{...stmt, table_name: $3.v as Identifier, conflict: ($5.v as InsertConflictClause).conflict, returning: ($6.v as ReturningClause).select_list})
  }

returning_clause:
  { $$.v = ReturningClause{} }
| RETURNING select_list { $$.v = ReturningClause{select_list: $2.v as SelectList} }

insertion_target:
  table_name { $$.v = $1.v as Identifier }

insert_columns_and_source:
  DEFAULT VALUES { $$.v = InsertStatement{defaults_only: true} }
| from_constructor { $$.v = $1.v as InsertStatement }
| left_paren insert_column_list right_paren insert_query_source {
    $$.v = InsertStatement{
      columns: $2.v as []Identifier
      query: $4.v as QueryExpression
    }
  }
| insert_query_source {
    $$.v = InsertStatement{query: $1.v as QueryExpression}
  }

insert_query_source:
  query_specification query_expression_suffix {
    $$.v = QueryExpression{
      ...($2.v as QueryExpression)
      body: SimpleTable($1.v as QuerySpecification)
    }
  }

from_constructor:
  left_paren insert_column_list right_paren
  contextually_typed_table_value_constructor {
    $$.v = InsertStatement{
      columns: $2.v as []Identifier
      values:  $4.v as []ContextuallyTypedRowValueConstructor
    }
  }
| contextually_typed_table_value_constructor {
    $$.v = InsertStatement{values: $1.v as []ContextuallyTypedRowValueConstructor}
  }

insert_column_list:
  column_name_list { $$.v = $1.v as []Identifier }

%%
