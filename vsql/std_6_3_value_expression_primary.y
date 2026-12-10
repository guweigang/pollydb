%%

value_expression_primary:
  parenthesized_value_expression {
    $$.v = ValueExpressionPrimary($1.v as ParenthesizedValueExpression)
  }
| nonparenthesized_value_expression_primary {
    $$.v = ValueExpressionPrimary($1.v as NonparenthesizedValueExpressionPrimary)
  }
| value_expression_primary OPERATOR_DOUBLE_COLON cast_target {
    $$.v = ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(
      postfix_cast($1.v as ValueExpressionPrimary, $3.v as Type)))
  }
| NULL OPERATOR_DOUBLE_COLON cast_target {
    $$.v = ValueExpressionPrimary(NonparenthesizedValueExpressionPrimary(
      CastSpecification{ast_ref(CastOperand(NullSpecification{})), $3.v as Type}))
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
