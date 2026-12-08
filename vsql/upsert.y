%%

insert_conflict_clause:
  { $$.v = InsertConflictClause{} }
| ON CONFLICT DO NOTHING {
    $$.v = InsertConflictClause{conflict: InsertConflict{}}
  }
| ON CONFLICT parenthesized_derived_column_list DO NOTHING {
    $$.v = InsertConflictClause{conflict: InsertConflict{target: $3.v as []Identifier}}
  }
| ON CONFLICT parenthesized_derived_column_list DO UPDATE SET set_clause_list {
    $$.v = InsertConflictClause{conflict: InsertConflict{target: $3.v as []Identifier,
      do_update: true, assignments: $7.v as map[string]UpdateSource}}
  }
| ON CONFLICT parenthesized_derived_column_list DO UPDATE SET set_clause_list WHERE search_condition {
    $$.v = InsertConflictClause{conflict: InsertConflict{target: $3.v as []Identifier,
      do_update: true, assignments: $7.v as map[string]UpdateSource,
      condition: $9.v as BooleanValueExpression}}
  }

%%
