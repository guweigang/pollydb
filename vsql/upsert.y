%%

insert_conflict_clause:
  { $$.v = InsertConflictClause{} }
| ON CONFLICT DO NOTHING {
    $$.v = InsertConflictClause{conflict: InsertConflict{}}
  }
| ON CONFLICT insert_conflict_target DO NOTHING {
    $$.v = InsertConflictClause{conflict: $3.v as InsertConflict}
  }
| ON CONFLICT insert_conflict_target DO UPDATE SET set_clause_list {
    $$.v = InsertConflictClause{conflict: InsertConflict{...($3.v as InsertConflict),
      do_update: true, assignments: $7.v as map[string]UpdateSource}}
  }
| ON CONFLICT insert_conflict_target DO UPDATE SET set_clause_list WHERE search_condition {
    $$.v = InsertConflictClause{conflict: InsertConflict{...($3.v as InsertConflict),
      do_update: true, assignments: $7.v as map[string]UpdateSource,
      condition: $9.v as BooleanValueExpression}}
  }

insert_conflict_target:
  parenthesized_derived_column_list { $$.v = InsertConflict{target: $1.v as []Identifier} }
| ON CONSTRAINT column_name { $$.v = InsertConflict{constraint_name: ($3.v as Identifier).sub_entity_name} }

%%
