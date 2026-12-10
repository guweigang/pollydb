%%

insert_statement:
  INSERT INTO insertion_target insert_columns_and_source insert_conflict_clause returning_clause {
    stmt := $4.v as InsertStatement
    $$.v = Stmt(InsertStatement{...stmt, table_name: $3.v as Identifier, conflict: ($5.v as InsertConflictClause).conflict, returning: ($6.v as ReturningClause).select_list})
  }

returning_clause:
  { $$.v = ReturningClause{} }
| RETURNING select_list { $$.v = ReturningClause{select_list: $2.v as SelectList} }
| PG_RETURNING select_list { $$.v = ReturningClause{select_list: $2.v as SelectList} }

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
  insert_query_body query_expression_suffix {
    $$.v = QueryExpression{
      ...($2.v as QueryExpression)
      body: $1.v as SimpleTable
    }
  }
| WITH common_table_expression_list query_expression_body query_expression_suffix {
    $$.v = QueryExpression{
      ...($4.v as QueryExpression)
      body: $3.v as SimpleTable
      common: $2.v as []CommonTableExpression
    }
  }

// Keep bare INSERT ... VALUES on the contextually typed path for DEFAULT and NULL.
insert_query_body:
  insert_query_term { $$.v = $1.v as SimpleTable }
| insert_query_body UNION set_quantifier query_term {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .union_rows, $3.v as bool)
  }
| insert_query_body EXCEPT set_quantifier query_term {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .except, $3.v as bool)
  }

insert_query_term:
  select_query_primary { $$.v = $1.v as SimpleTable }
| insert_query_term INTERSECT set_quantifier query_primary {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .intersect, $3.v as bool)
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
