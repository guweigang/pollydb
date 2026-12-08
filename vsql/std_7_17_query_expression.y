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

query_expression_body:
  query_term { $$.v = $1.v as SimpleTable }

query_term:
  query_primary { $$.v = $1.v as SimpleTable }

query_primary:
  simple_table { $$.v = $1.v as SimpleTable }

simple_table:
  query_specification { $$.v = SimpleTable($1.v as QuerySpecification) }
| table_value_constructor { $$.v = $1.v as SimpleTable }

order_by_clause:
  ORDER BY sort_specification_list { $$.v = $3.v }

result_offset_clause:
  OFFSET offset_row_count row_or_rows { $$.v = $2.v }

fetch_first_clause:
  FETCH FIRST fetch_first_quantity row_or_rows ONLY { $$.v = $3.v }

fetch_first_quantity:
  fetch_first_row_count { $$.v = $1.v as ValueSpecification }

offset_row_count:
  simple_value_specification { $$.v = $1.v as ValueSpecification }

fetch_first_row_count:
  simple_value_specification { $$.v = $1.v as ValueSpecification }

row_or_rows:
  ROW
| ROWS

%%
