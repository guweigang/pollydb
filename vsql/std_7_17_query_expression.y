%%

query_expression:
  query_expression_body query_expression_suffix {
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

common_table_expression_list:
  common_table_expression { $$.v = [$1.v as CommonTableExpression] }
| common_table_expression_list comma common_table_expression {
    $$.v = append_list($1.v as []CommonTableExpression, $3.v as CommonTableExpression)
  }

common_table_expression:
  column_name AS left_paren query_expression right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier,
      query: ast_ref($4.v as QueryExpression)}
  }
| column_name parenthesized_derived_column_list AS left_paren query_expression right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, aliases: $2.v as []Identifier,
      query: ast_ref($5.v as QueryExpression)}
  }

query_expression_suffix:
  { $$.v = QueryExpression{} }
| order_by_clause {
    $$.v = QueryExpression{order: $1.v as []SortSpecification}
  }
| result_offset_clause {
    $$.v = QueryExpression{offset: $1.v as ValueSpecification}
  }
| order_by_clause result_offset_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      offset: $2.v as ValueSpecification
    }
  }
| fetch_first_clause {
    $$.v = QueryExpression{fetch: $1.v as ValueSpecification}
  }
| order_by_clause fetch_first_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      fetch: $2.v as ValueSpecification
    }
  }
| result_offset_clause fetch_first_clause {
    $$.v = QueryExpression{
      offset: $1.v as ValueSpecification
      fetch: $2.v as ValueSpecification
    }
  }
| order_by_clause result_offset_clause fetch_first_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      offset: $2.v as ValueSpecification
      fetch: $3.v as ValueSpecification
    }
  }
| limit_clause {
    $$.v = $1.v as QueryExpression
  }
| order_by_clause limit_clause {
    $$.v = QueryExpression{...($2.v as QueryExpression), order: $1.v as []SortSpecification}
  }

limit_clause:
  LIMIT limit_count { $$.v = QueryExpression{fetch: $2.v as ValueSpecification} }
| LIMIT ALL { $$.v = QueryExpression{} }
| LIMIT limit_count result_offset_clause {
    $$.v = QueryExpression{fetch: $2.v as ValueSpecification, offset: $3.v as ValueSpecification}
  }
| LIMIT ALL result_offset_clause { $$.v = QueryExpression{offset: $3.v as ValueSpecification} }
| result_offset_clause LIMIT limit_count {
    $$.v = QueryExpression{fetch: $3.v as ValueSpecification, offset: $1.v as ValueSpecification}
  }
| result_offset_clause LIMIT ALL { $$.v = QueryExpression{offset: $1.v as ValueSpecification} }

limit_count:
  simple_value_specification { $$.v = $1.v as ValueSpecification }
| NULL { $$.v = ValueSpecification(new_null_value(.is_bigint)) }

query_expression_body:
  query_term { $$.v = $1.v as SimpleTable }
| query_expression_body UNION set_quantifier query_term {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .union_rows, $3.v as bool)
  }
| query_expression_body EXCEPT set_quantifier query_term {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .except, $3.v as bool)
  }

query_term:
  query_primary { $$.v = $1.v as SimpleTable }
| query_term INTERSECT set_quantifier query_primary {
    $$.v = set_query($1.v as SimpleTable, $4.v as SimpleTable, .intersect, $3.v as bool)
  }

set_quantifier:
  { $$.v = false }
| DISTINCT { $$.v = false }
| ALL { $$.v = true }

query_primary:
  select_query_primary { $$.v = $1.v as SimpleTable }
| table_value_constructor { $$.v = $1.v as SimpleTable }

select_query_primary:
  query_specification { $$.v = SimpleTable($1.v as QuerySpecification) }
| subquery {
    $$.v = SimpleTable(ParenthesizedQuery{query: ast_ref(($1.v as TablePrimary).body as QueryExpression)})
  }

order_by_clause:
  ORDER BY sort_specification_list { $$.v = $3.v }

result_offset_clause:
  OFFSET offset_row_count row_or_rows { $$.v = $2.v }
| OFFSET offset_row_count { $$.v = $2.v }

fetch_first_clause:
  FETCH FIRST fetch_first_quantity row_or_rows ONLY { $$.v = $3.v }

fetch_first_quantity:
  fetch_first_row_count { $$.v = $1.v as ValueSpecification }

offset_row_count:
  limit_count { $$.v = $1.v as ValueSpecification }

fetch_first_row_count:
  simple_value_specification { $$.v = $1.v as ValueSpecification }

row_or_rows:
  ROW
| ROWS

%%
