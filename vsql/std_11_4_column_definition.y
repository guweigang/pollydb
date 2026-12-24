%%

// ISO/IEC 9075-2:2016(E), 11.4, <column definition>

column_definition:
  column_name data_type_or_domain_name column_modifiers {
    $$.v = TableElement(ColumnDeclaration{
      column: Column{$1.v as Identifier, $2.v as Type, false}
      modifiers: $3.v as []ColumnModifier
    })
  }

data_type_or_domain_name:
  data_type { $$.v = $1.v as Type }
| identifier { $$.v = pg_cast_type(($1.v as IdentifierChain).identifier)! }
| data_type_or_domain_name OPERATOR_LEFT_BRACKET OPERATOR_RIGHT_BRACKET {
    $$.v = pg_array_type($1.v as Type)!
  }

column_modifiers:
  { $$.v = []ColumnModifier{} }
| column_modifiers column_modifier {
    $$.v = append_list($1.v as []ColumnModifier, $2.v as ColumnModifier)
  }

column_modifier:
  NOT NULL { $$.v = ColumnModifier{not_null: true} }
| PRIMARY KEY { $$.v = ColumnModifier{primary: true} }
| DEFAULT column_default { $$.v = ColumnModifier{default_value: $2.v as ColumnDefault} }
| column_key_constraint {
    $$.v = ColumnModifier{constraint: $1.v as TableConstraint}
  }
| CONSTRAINT column_name column_key_constraint {
    $$.v = ColumnModifier{constraint: TableConstraint{...($3.v as TableConstraint),
      name: ($2.v as Identifier).sub_entity_name}}
  }

column_default:
  literal { $$.v = ColumnDefault{kind: .literal, value: $1.v as Value} }
| literal OPERATOR_DOUBLE_COLON cast_target {
    $$.v = ColumnDefault{kind: .literal, value: cast_column_default_literal($1.v as Value, $3.v as Type)!}
  }
| NULL { $$.v = ColumnDefault{kind: .null_value} }
| NULL OPERATOR_DOUBLE_COLON cast_target { $$.v = ColumnDefault{kind: .null_value} }
| datetime_value_function { $$.v = clock_column_default($1.v as DatetimeValueFunction)! }

column_key_constraint:
  UNIQUE { $$.v = TableConstraint{} }
| references_clause { $$.v = $1.v as TableConstraint }
| check_constraint

%%
