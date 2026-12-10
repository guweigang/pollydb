%%

alter_table_shape_statement:
  ALTER TABLE table_name ADD alter_optional_column column_definition {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .add_column,
      declaration: ($6.v as TableElement) as ColumnDeclaration})
  }
| ALTER TABLE table_name DROP alter_optional_column column_name {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .drop_column,
      column: $6.v as Identifier})
  }
| ALTER TABLE table_name DROP alter_optional_column column_name drop_behavior {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .drop_column,
      column: $6.v as Identifier, cascade: ($7.v as string) == 'CASCADE'})
  }
| ALTER TABLE table_name RENAME TO column_name {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .rename_table,
      new_name: $6.v as Identifier})
  }
| ALTER TABLE table_name RENAME COLUMN column_name TO column_name {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .rename_column,
      column: $6.v as Identifier, new_name: $8.v as Identifier})
  }
| ALTER TABLE table_name ALTER alter_optional_column column_name SET NOT NULL {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .set_not_null,
      column: $6.v as Identifier})
  }
| ALTER TABLE table_name ALTER alter_optional_column column_name DROP NOT NULL {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .drop_not_null,
      column: $6.v as Identifier})
  }

| ALTER TABLE table_name ALTER alter_optional_column column_name SET DEFAULT column_default {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .set_default,
      column: $6.v as Identifier, default_value: $9.v as ColumnDefault})
  }
| ALTER TABLE table_name ALTER alter_optional_column column_name DROP DEFAULT {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .set_default,
      column: $6.v as Identifier})
  }

| ALTER TABLE table_name ALTER alter_optional_column column_name TYPE data_type optional_type_using {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .set_type,
      column: $6.v as Identifier, new_type: $8.v as Type, has_using: $9.v as bool})
  }
| ALTER TABLE table_name ALTER alter_optional_column column_name SET DATA TYPE data_type optional_type_using {
    $$.v = Stmt(AlterTableShapeStatement{table: $3.v as Identifier, kind: .set_type,
      column: $6.v as Identifier, new_type: $10.v as Type, has_using: $11.v as bool})
  }

optional_type_using:
  { $$.v = false }
| USING value_expression { $$.v = true }

alter_optional_column:
  {}
| COLUMN

%%
