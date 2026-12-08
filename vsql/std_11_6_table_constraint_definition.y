%%

// ISO/IEC 9075-2:2016(E), 11.6, <table constraint definition>

table_constraint_definition:
  unique_constraint_definition {
    $$.v = TableElement($1.v as UniqueConstraintDefinition)
  }
| table_key_constraint { $$.v = TableElement($1.v as TableConstraint) }
| CONSTRAINT column_name table_key_constraint {
    $$.v = TableElement(TableConstraint{...($3.v as TableConstraint),
      name: ($2.v as Identifier).sub_entity_name})
  }

table_key_constraint:
  UNIQUE parenthesized_derived_column_list {
    $$.v = TableConstraint{columns: ($2.v as []Identifier).map(it.sub_entity_name)}
  }
| check_constraint
| FOREIGN KEY parenthesized_derived_column_list references_clause {
    $$.v = TableConstraint{...($4.v as TableConstraint),
      columns: ($3.v as []Identifier).map(it.sub_entity_name)}
  }

check_constraint:
  CHECK OPERATOR_LEFT_PAREN search_condition OPERATOR_RIGHT_PAREN {
    $$.v = TableConstraint{check_expression: $1.v as string}
  }

references_clause:
  REFERENCES table_name referential_actions {
    $$.v = TableConstraint{...($3.v as TableConstraint), referenced_table: $2.v as Identifier}
  }
| REFERENCES table_name parenthesized_derived_column_list referential_actions {
    $$.v = TableConstraint{...($4.v as TableConstraint), referenced_table: $2.v as Identifier,
      referenced_columns: ($3.v as []Identifier).map(it.sub_entity_name)}
  }

referential_actions:
  { $$.v = TableConstraint{} }
| referential_on_delete { $$.v = $1.v as TableConstraint }
| referential_on_update { $$.v = $1.v as TableConstraint }
| referential_on_delete referential_on_update {
    $$.v = TableConstraint{on_delete: ($1.v as TableConstraint).on_delete,
      on_update: ($2.v as TableConstraint).on_update}
  }
| referential_on_update referential_on_delete {
    $$.v = TableConstraint{on_delete: ($2.v as TableConstraint).on_delete,
      on_update: ($1.v as TableConstraint).on_update}
  }

referential_on_delete:
  ON DELETE referential_action {
    $$.v = TableConstraint{on_delete: referential_action($3.v as string)}
  }

referential_on_update:
  ON UPDATE referential_action {
    $$.v = TableConstraint{on_update: referential_action($3.v as string)}
  }

referential_action:
  NO ACTION { $$.v = 'NO ACTION' }
| RESTRICT { $$.v = 'RESTRICT' }
| CASCADE { $$.v = 'CASCADE' }
| SET NULL { $$.v = 'SET NULL' }
| SET DEFAULT { $$.v = 'SET DEFAULT' }

%%
