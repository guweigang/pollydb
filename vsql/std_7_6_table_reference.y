%%

table_reference:
  table_factor { $$.v = TableReference($1.v as TablePrimary) }
| joined_table { $$.v = TableReference($1.v as QualifiedJoin) }

qualified_join:
  table_reference JOIN table_reference join_specification {
    $$.v = QualifiedJoin{
      ast_ref($1.v as TableReference)
      'INNER'
      ast_ref($3.v as TableReference)
      $4.v as BooleanValueExpression
    }
  }
| table_reference join_type JOIN table_reference join_specification {
    $$.v = QualifiedJoin{
      ast_ref($1.v as TableReference)
      $2.v as string
      ast_ref($4.v as TableReference)
      $5.v as BooleanValueExpression
    }
  }
| table_reference CROSS JOIN table_factor {
    $$.v = QualifiedJoin{left_table: ast_ref($1.v as TableReference), join_type: 'CROSS',
      right_table: ast_ref(TableReference($4.v as TablePrimary))}
  }

table_factor:
  table_primary { $$.v = $1.v as TablePrimary }

table_primary:
  table_or_query_name { 
    $$.v = TablePrimary{
      body: $1.v as Identifier
    }
  }
| table_or_query_name correlation_or_recognition {
    $$.v = TablePrimary{body: $1.v as Identifier, correlation: $2.v as Correlation}
  }
| table_or_query_name AS OF COMMIT simple_value_specification {
    $$.v = TablePrimary{body: SnapshotTableReference{table: $1.v as Identifier,
      commit: $5.v as ValueSpecification}}
  }
| table_or_query_name AS OF COMMIT simple_value_specification correlation_or_recognition {
    $$.v = TablePrimary{body: SnapshotTableReference{table: $1.v as Identifier,
      commit: $5.v as ValueSpecification}, correlation: $6.v as Correlation}
  }
| polly_table_invocation {
    $$.v = TablePrimary{body: $1.v as RoutineInvocation}
  }
| polly_table_invocation correlation_or_recognition {
    $$.v = TablePrimary{body: $1.v as RoutineInvocation, correlation: $2.v as Correlation}
  }
| derived_table { $$.v = $1.v as TablePrimary }
| derived_table correlation_or_recognition {
    $$.v = TablePrimary{
      body:        ($1.v as TablePrimary).body
      correlation: $2.v as Correlation
    }
  }

polly_table_invocation:
  POLLY_FTS left_paren value_expression comma value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_FTS', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression, $9.v as ValueExpression]}
  }
| POLLY_BRANCHES left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_BRANCHES', []ValueExpression{}}
  }
| POLLY_CROSS_MERGE_PREVIEW left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_CROSS_MERGE_PREVIEW', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| POLLY_MERGE_PREVIEW left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_MERGE_PREVIEW', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| POLLY_MERGE_CONFLICTS left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_MERGE_CONFLICTS', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| POLLY_TAGS left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_TAGS', []ValueExpression{}}
  }
| POLLY_REMOTES left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_REMOTES', []ValueExpression{}}
  }
| POLLY_REPOSITORY_STATUS left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_REPOSITORY_STATUS', []ValueExpression{}}
  }
| POLLY_REPOSITORY_CATALOG left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_REPOSITORY_CATALOG', []ValueExpression{}}
  }
| POLLY_GRANTS left_paren value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_GRANTS', [$3.v as ValueExpression]}
  }
| POLLY_TOKENS left_paren right_paren {
    $$.v = RoutineInvocation{'POLLY_TOKENS', []ValueExpression{}}
  }
| POLLY_AUDIT_LOG left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_AUDIT_LOG', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| POLLY_COMMIT left_paren value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_COMMIT', [$3.v as ValueExpression]}
  }
| POLLY_LOG left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_LOG', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| DEREF left_paren value_expression right_paren {
    $$.v = RoutineInvocation{'DEREF', [$3.v as ValueExpression]}
  }
| POLLY_HISTORY left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_HISTORY', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| POLLY_ROW_AT left_paren value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_ROW_AT', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression]}
  }
| POLLY_HISTORY left_paren value_expression comma value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_HISTORY', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression, $9.v as ValueExpression]}
  }
| POLLY_DESCENDANTS left_paren value_expression comma value_expression comma value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_DESCENDANTS', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression, $9.v as ValueExpression, $11.v as ValueExpression]}
  }
| POLLY_DIFF left_paren value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_DIFF', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression]}
  }
| POLLY_VECTOR left_paren value_expression comma value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_VECTOR', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression, $9.v as ValueExpression]}
  }
| POLLY_HYBRID left_paren value_expression comma value_expression comma value_expression comma value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'POLLY_HYBRID', [$3.v as ValueExpression, $5.v as ValueExpression,
      $7.v as ValueExpression, $9.v as ValueExpression, $11.v as ValueExpression]}
  }


correlation_or_recognition:
  correlation_name {
    $$.v = Correlation{
      name: $1.v as Identifier
    }
  }
| AS correlation_name {
    $$.v = Correlation{
      name: $2.v as Identifier
    }
  }
| correlation_name parenthesized_derived_column_list {
    $$.v = Correlation{
      name:    $1.v as Identifier
      columns: $2.v as []Identifier
    }
  }
| AS correlation_name parenthesized_derived_column_list {
    $$.v = Correlation{
      name:    $2.v as Identifier
      columns: $3.v as []Identifier
    }
  }

derived_table:
  table_subquery { $$.v = $1.v as TablePrimary }

table_or_query_name:
  table_name { $$.v = $1.v as Identifier }

derived_column_list:
  column_name_list { $$.v = $1.v as []Identifier }

column_name_list:
  column_name { $$.v = [$1.v as Identifier] }
| column_name_list comma column_name {
    $$.v = append_list($1.v as []Identifier, $3.v as Identifier)
  }

parenthesized_derived_column_list:
  left_paren derived_column_list right_paren { $$.v = $2.v }

%%
