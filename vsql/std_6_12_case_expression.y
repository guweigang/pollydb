%%

case_expression:
  case_abbreviation { $$.v = $1.v as CaseExpression }
| CASE case_arms case_else END {
    $$.v = CaseExpression(CaseWhen{
      arms: $2.v as []CaseArm
      otherwise: ast_ref($3.v as CastOperand)
    })
  }
| CASE value_expression case_arms case_else END {
    $$.v = CaseExpression(CaseWhen{
      operand: ast_ref($2.v as ValueExpression)
      arms: $3.v as []CaseArm
      otherwise: ast_ref($4.v as CastOperand)
    })
  }

case_arms:
  case_arm { $$.v = [$1.v as CaseArm] }
| case_arms case_arm { $$.v = append_list($1.v as []CaseArm, $2.v as CaseArm) }

case_arm:
  WHEN value_expression THEN case_result {
    $$.v = CaseArm{$2.v as ValueExpression, $4.v as CastOperand}
  }

case_else:
  { $$.v = CastOperand(NullSpecification{}) }
| ELSE case_result { $$.v = $2.v as CastOperand }

case_result:
  value_expression { $$.v = CastOperand($1.v as ValueExpression) }
| NULL { $$.v = CastOperand(NullSpecification{}) }

case_abbreviation:
  NULLIF left_paren value_expression comma value_expression right_paren {
    $$.v = CaseExpression(CaseExpressionNullIf{
      ast_ref($3.v as ValueExpression)
      ast_ref($5.v as ValueExpression)
    })
  }
| COALESCE left_paren value_expression_list right_paren {
    $$.v = CaseExpression(CaseExpressionCoalesce{$3.v as []ValueExpression})
  }

// These are non-standard, just to simplify standard rules:

value_expression_list:
  value_expression { $$.v = [$1.v as ValueExpression] }
| value_expression_list comma value_expression {
    $$.v = append_list($1.v as []ValueExpression, $3.v as ValueExpression)
  }

%%
