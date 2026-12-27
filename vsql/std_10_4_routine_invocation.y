%%

routine_invocation:
  routine_name sql_argument_list {
    $$.v = RoutineInvocation{($1.v as Identifier).id(), $2.v as []ValueExpression}
  }
| REF left_paren table_name comma value_expression comma value_expression right_paren {
    $$.v = reference_call($3.v as Identifier, $5.v as ValueExpression, $7.v as ValueExpression)
  }
| MARKDOWN_SELECTOR left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'MARKDOWN_SELECTOR', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }
| MARKDOWN_METRIC left_paren value_expression comma value_expression right_paren {
    $$.v = RoutineInvocation{'MARKDOWN_METRIC', [$3.v as ValueExpression, $5.v as ValueExpression]}
  }

routine_name:
  basic_identifier_chain {
    $$.v = new_function_identifier(($1.v as IdentifierChain).identifier)!
  }

sql_argument_list:
  left_paren right_paren { $$.v = []ValueExpression{} }
| left_paren sql_arguments right_paren { $$.v = $2.v as []ValueExpression }

sql_arguments:
  sql_argument { $$.v = [$1.v as ValueExpression] }
| sql_arguments comma sql_argument {
    $$.v = append_list($1.v as []ValueExpression, $3.v as ValueExpression)
  }

sql_argument:
  value_expression { $$.v = $1.v as ValueExpression }

%%
