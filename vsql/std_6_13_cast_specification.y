%%

cast_specification:
  CAST left_paren cast_operand AS cast_target right_paren {
	  $$.v = CastSpecification{ast_ref($3.v as CastOperand), $5.v as Type}
  }

cast_operand:
  value_expression { $$.v = CastOperand($1.v as ValueExpression) }
| implicitly_typed_value_specification {
    $$.v = CastOperand($1.v as NullSpecification)
  }

cast_target:
  data_type { $$.v = $1.v as Type }
| identifier { $$.v = pg_cast_type(($1.v as IdentifierChain).identifier)! }
| identifier period identifier {
    $$.v = pg_cast_type(($1.v as IdentifierChain).identifier + '.' +
      ($3.v as IdentifierChain).identifier)!
  }
| cast_target OPERATOR_LEFT_BRACKET OPERATOR_RIGHT_BRACKET {
    $$.v = pg_array_type($1.v as Type)!
  }

%%
