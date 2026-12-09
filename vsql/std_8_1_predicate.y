%%

predicate:
  comparison_predicate { $$.v = Predicate($1.v as ComparisonPredicate) }
| between_predicate { $$.v = Predicate($1.v as BetweenPredicate) }
| like_predicate { $$.v = Predicate($1.v as CharacterLikePredicate) }
| similar_predicate { $$.v = Predicate($1.v as SimilarPredicate) }
| null_predicate { $$.v = Predicate($1.v as NullPredicate) }
| in_predicate { $$.v = Predicate($1.v as InPredicate) }
| EXISTS subquery {
    $$.v = Predicate(ExistsPredicate{query: ast_ref(($2.v as TablePrimary).body as QueryExpression)})
  }

in_predicate:
  row_value_predicand IN left_paren value_expression_list right_paren {
    $$.v = InPredicate{value: $1.v as RowValueConstructorPredicand, items: $4.v as []ValueExpression}
  }
| row_value_predicand NOT IN left_paren value_expression_list right_paren {
    $$.v = InPredicate{value: $1.v as RowValueConstructorPredicand, items: $5.v as []ValueExpression, negated: true}
  }
| row_value_predicand IN subquery {
    $$.v = InPredicate{value: $1.v as RowValueConstructorPredicand,
      query: ast_ref(($3.v as TablePrimary).body as QueryExpression)}
  }
| row_value_predicand NOT IN subquery {
    $$.v = InPredicate{value: $1.v as RowValueConstructorPredicand,
      query: ast_ref(($4.v as TablePrimary).body as QueryExpression), negated: true}
  }
| null_specification IN subquery {
    $$.v = InPredicate{value: untyped_membership_null(),
      query: ast_ref(($3.v as TablePrimary).body as QueryExpression)}
  }
| null_specification NOT IN subquery {
    $$.v = InPredicate{value: untyped_membership_null(),
      query: ast_ref(($4.v as TablePrimary).body as QueryExpression), negated: true}
  }

%%
