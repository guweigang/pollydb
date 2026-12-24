%%

cast_primary:
  parenthesized_value_expression {
    $$.v = ValueExpressionPrimary($1.v as ParenthesizedValueExpression)
  }
| nonparenthesized_value_expression_primary {
    $$.v = ValueExpressionPrimary($1.v as NonparenthesizedValueExpressionPrimary)
  }
| cast_primary OPERATOR_DOUBLE_COLON cast_target {
    $$.v = ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(
      postfix_cast($1.v as ValueExpressionPrimary, $3.v as Type)))
  }
| parenthesized_boolean_value_expression OPERATOR_DOUBLE_COLON cast_target {
    expr := ValueExpression($1.v as BooleanValueExpression)
    $$.v = ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(
      CastSpecification{ast_ref(CastOperand(expr)), $3.v as Type}))
  }
| NULL OPERATOR_DOUBLE_COLON cast_target {
    $$.v = ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(
      CastSpecification{ast_ref(CastOperand(NullSpecification{})), $3.v as Type}))
  }

value_expression_primary:
  cast_primary {
    $$.v = $1.v as ValueExpressionPrimary
  }
| value_expression_primary OPERATOR_ARROW cast_primary {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '->', $3.v as ValueExpressionPrimary, false)
  }
| value_expression_primary OPERATOR_ARROW OPERATOR_MINUS unsigned_value_specification {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '->',
      ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary($4.v as ValueSpecification)), true)
  }
| value_expression_primary OPERATOR_DOUBLE_ARROW cast_primary {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '->>', $3.v as ValueExpressionPrimary, false)
  }
| value_expression_primary OPERATOR_DOUBLE_ARROW OPERATOR_MINUS unsigned_value_specification {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '->>',
      ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary($4.v as ValueSpecification)), true)
  }
| value_expression_primary OPERATOR_HASH_ARROW cast_primary {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '#>', $3.v as ValueExpressionPrimary, false)
  }
| value_expression_primary OPERATOR_HASH_MINUS cast_primary {
    $$.v = new_jsonb_op_expr($1.v as ValueExpressionPrimary, '#-', $3.v as ValueExpressionPrimary, false)
  }

parenthesized_value_expression:
  left_paren value_expression right_paren {
    $$.v = ParenthesizedValueExpression{ast_ref($2.v as ValueExpression)}
  }

nonparenthesized_value_expression_primary:
  unsigned_value_specification {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as ValueSpecification)
  }
| column_reference {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as Identifier)
  }
| set_function_specification {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as AggregateFunction)
  }
| routine_invocation {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as RoutineInvocation)
  }
| window_function {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as WindowFunction)
  }
| case_expression {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as CaseExpression)
  }
| cast_specification {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as CastSpecification)
  }
| next_value_expression {
    $$.v = NonparenthesizedValueExpressionPrimary($1.v as NextValueExpression)
  }
| subquery {
    $$.v = NonparenthesizedValueExpressionPrimary(ScalarSubquery{
      query: ast_ref((($1.v as TablePrimary).body) as QueryExpression)
    })
  }

%%
