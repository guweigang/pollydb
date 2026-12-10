%%

alter_table_constraint_statement:
  ALTER TABLE table_name ADD CONSTRAINT column_name table_key_constraint {
    $$.v = Stmt(AlterTableConstraintStatement{
      table: $3.v as Identifier
      add: TableConstraint{
        ...($7.v as TableConstraint)
        name: ($6.v as Identifier).sub_entity_name
      }
    })
  }
| ALTER TABLE table_name ADD table_key_constraint {
    $$.v = Stmt(AlterTableConstraintStatement{table: $3.v as Identifier, add: $5.v as TableConstraint})
  }
| ALTER TABLE table_name DROP CONSTRAINT column_name {
    $$.v = Stmt(AlterTableConstraintStatement{table: $3.v as Identifier,
      drop: ($6.v as Identifier).sub_entity_name})
  }
| ALTER TABLE table_name DROP CONSTRAINT column_name drop_behavior {
    $$.v = Stmt(AlterTableConstraintStatement{table: $3.v as Identifier,
      drop: ($6.v as Identifier).sub_entity_name, cascade: ($7.v as string) == 'CASCADE'})
  }

%%
