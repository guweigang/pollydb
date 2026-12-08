%%

create_index_statement:
  CREATE INDEX table_name ON table_name parenthesized_derived_column_list {
    $$.v = Stmt(CreateIndexStatement{$3.v as Identifier, $5.v as Identifier,
      $6.v as []Identifier})
  }

drop_index_statement:
  DROP INDEX table_name {
    $$.v = Stmt(DropIndexStatement{$3.v as Identifier})
  }

%%
