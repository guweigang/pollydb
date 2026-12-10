%%

drop_table_statement:
  DROP TABLE ddl_if_exists table_name {
    $$.v = Stmt(DropTableStatement{table_name: $4.v as Identifier, if_exists: $3.v as bool})
  }

%%
