%%

query_expression:
  query_expression_body query_expression_suffix optional_locking_clause {
    $$.v = QueryExpression{
      ...($2.v as QueryExpression)
      body: $1.v as SimpleTable
      lock: $3.v as RowLockClause
    }
  }

| WITH common_table_expression_list query_expression_body query_expression_suffix optional_locking_clause {
    $$.v = QueryExpression{
      ...($4.v as QueryExpression)
      body: $3.v as SimpleTable
      common: $2.v as []CommonTableExpression
      lock: $5.v as RowLockClause
    }
  }

optional_locking_clause:
  { $$.v = RowLockClause{} }
| locking_clause { $$.v = $1.v as RowLockClause }

locking_clause:
  FOR_UPDATE locking_wait_option {
    $$.v = RowLockClause{mode: .update, wait: $2.v as RowLockWait}
  }
| FOR_NO_KEY_UPDATE locking_wait_option {
    $$.v = RowLockClause{mode: .no_key_update, wait: $2.v as RowLockWait}
  }
| FOR_SHARE locking_wait_option {
    $$.v = RowLockClause{mode: .share, wait: $2.v as RowLockWait}
  }
| FOR_KEY_SHARE locking_wait_option {
    $$.v = RowLockClause{mode: .key_share, wait: $2.v as RowLockWait}
  }

locking_wait_option:
  { $$.v = RowLockWait.wait }
| NOWAIT_CLAUSE { $$.v = RowLockWait.nowait }
| SKIP_LOCKED_CLAUSE { $$.v = RowLockWait.skip_locked }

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
| column_name AS left_paren insert_statement right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, write_stmt: $4.v as Stmt}
  }
| column_name parenthesized_derived_column_list AS left_paren insert_statement right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, aliases: $2.v as []Identifier,
      write_stmt: $5.v as Stmt}
  }
| column_name AS left_paren update_statement_searched right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, write_stmt: $4.v as Stmt}
  }
| column_name parenthesized_derived_column_list AS left_paren update_statement_searched right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, aliases: $2.v as []Identifier,
      write_stmt: $5.v as Stmt}
  }
| column_name AS left_paren delete_statement_searched right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, write_stmt: $4.v as Stmt}
  }
| column_name parenthesized_derived_column_list AS left_paren delete_statement_searched right_paren {
    $$.v = CommonTableExpression{name: $1.v as Identifier, aliases: $2.v as []Identifier,
      write_stmt: $5.v as Stmt}
  }

query_expression_suffix:
  { $$.v = QueryExpression{} }
| order_by_clause {
    $$.v = QueryExpression{order: $1.v as []SortSpecification}
  }
| result_offset_clause {
    $$.v = QueryExpression{offset: $1.v as ValueExpression}
  }
| order_by_clause result_offset_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      offset: $2.v as ValueExpression
    }
  }
| fetch_first_clause {
    $$.v = QueryExpression{fetch: $1.v as ValueExpression}
  }
| order_by_clause fetch_first_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      fetch: $2.v as ValueExpression
    }
  }
| result_offset_clause fetch_first_clause {
    $$.v = QueryExpression{
      offset: $1.v as ValueExpression
      fetch: $2.v as ValueExpression
    }
  }
| order_by_clause result_offset_clause fetch_first_clause {
    $$.v = QueryExpression{
      order: $1.v as []SortSpecification
      offset: $2.v as ValueExpression
      fetch: $3.v as ValueExpression
    }
  }
| limit_clause {
    $$.v = $1.v as QueryExpression
  }
| order_by_clause limit_clause {
    $$.v = QueryExpression{...($2.v as QueryExpression), order: $1.v as []SortSpecification}
  }

limit_clause:
  LIMIT limit_count { $$.v = QueryExpression{fetch: $2.v as ValueExpression} }
| LIMIT ALL { $$.v = QueryExpression{} }
| LIMIT limit_count result_offset_clause {
    $$.v = QueryExpression{fetch: $2.v as ValueExpression, offset: $3.v as ValueExpression}
  }
| LIMIT ALL result_offset_clause { $$.v = QueryExpression{offset: $3.v as ValueExpression} }
| result_offset_clause LIMIT limit_count {
    $$.v = QueryExpression{fetch: $3.v as ValueExpression, offset: $1.v as ValueExpression}
  }
| result_offset_clause LIMIT ALL { $$.v = QueryExpression{offset: $1.v as ValueExpression} }

limit_count:
  simple_value_specification {
    $$.v = ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary($1.v as ValueSpecification)))))
  }
| simple_value_specification OPERATOR_DOUBLE_COLON cast_target {
    primary := ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary($1.v as ValueSpecification))
    $$.v = ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(postfix_cast(primary, $3.v as Type))))))
  }
| NULL {
    $$.v = ValueExpression(CommonValueExpression(DatetimePrimary(ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(ValueSpecification(new_null_value(.is_bigint)))))))
  }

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
  fetch_first_row_count { $$.v = $1.v as ValueExpression }

offset_row_count:
  limit_count { $$.v = $1.v as ValueExpression }

fetch_first_row_count:
  limit_count { $$.v = $1.v as ValueExpression }

row_or_rows:
  ROW
| ROWS

%%
