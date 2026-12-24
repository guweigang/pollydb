%%

comparison_predicate:
  row_value_predicand comparison_predicate_part_2 {
    comp := $2.v as ComparisonPredicatePart2
    $$.v = ComparisonPredicate{
      $1.v as RowValueConstructorPredicand
      comp.op
      comp.expr
    }
  }

comparison_predicate_part_2:
  comp_op row_value_predicand {
    $$.v = ComparisonPredicatePart2{
      $1.v as string
      $2.v as RowValueConstructorPredicand
    }
  }
| null_safe_comp_op row_value_predicand {
    $$.v = ComparisonPredicatePart2{$1.v as string, $2.v as RowValueConstructorPredicand}
  }
| null_safe_comp_op NULL {
    literal := NonparenthesizedValueExpressionPrimary(ValueSpecification(new_null_value(.is_varchar)))
    $$.v = ComparisonPredicatePart2{$1.v as string, RowValueConstructorPredicand(BooleanPredicand(literal))}
  }

null_safe_comp_op:
  IS_DISTINCT_FROM { $$.v = "IS DISTINCT FROM" }
| IS_NOT_DISTINCT_FROM { $$.v = "IS NOT DISTINCT FROM" }

comp_op:
  equals_operator { $$.v = $1.v as string }
| not_equals_operator { $$.v = $1.v as string }
| OPERATOR_REGEX { $$.v = "~" }
| OPERATOR_NOT_REGEX { $$.v = "!~" }
| OPERATOR_QUESTION { $$.v = "?" }
| OPERATOR left_paren identifier period OPERATOR_REGEX right_paren {
    schema := new_schema_identifier(($3.v as IdentifierChain).identifier)!
    if schema.schema_name != 'PG_CATALOG' {
      return sqlstate_42601('unknown regex operator schema')
    }
    $$.v = "~"
  }
| OPERATOR left_paren identifier period OPERATOR_NOT_REGEX right_paren {
    schema := new_schema_identifier(($3.v as IdentifierChain).identifier)!
    if schema.schema_name != 'PG_CATALOG' {
      return sqlstate_42601('unknown regex operator schema')
    }
    $$.v = "!~"
  }
| less_than_operator { $$.v = $1.v as string }
| greater_than_operator { $$.v = $1.v as string }
| less_than_or_equals_operator { $$.v = $1.v as string }
| greater_than_or_equals_operator { $$.v = $1.v as string }

%%
