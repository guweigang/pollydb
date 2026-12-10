%%

create_index_statement:
  CREATE INDEX ddl_if_not_exists table_name ON table_name parenthesized_derived_column_list {
    $$.v = Stmt(CreateIndexStatement{name: $4.v as Identifier, table: $6.v as Identifier,
      columns: $7.v as []Identifier, if_not_exists: $3.v as bool})
  }

drop_index_statement:
  DROP INDEX ddl_if_exists table_name {
    $$.v = Stmt(DropIndexStatement{name: $4.v as Identifier, if_exists: $3.v as bool})
  }

%%
