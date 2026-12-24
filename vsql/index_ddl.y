%%

create_index_statement:
  CREATE INDEX ddl_if_not_exists table_name ON table_name optional_index_method left_paren index_column_list right_paren {
    $$.v = Stmt(CreateIndexStatement{name: $4.v as Identifier, table: $6.v as Identifier,
      method: $7.v as string, columns: $9.v as []Identifier, if_not_exists: $3.v as bool})
  }

optional_index_method:
  { $$.v = '' }
| USING identifier { $$.v = ($2.v as IdentifierChain).identifier }

index_column_list:
  index_column_element { $$.v = [$1.v as Identifier] }
| index_column_list comma index_column_element {
    $$.v = append_list($1.v as []Identifier, $3.v as Identifier)
  }

index_column_element:
  column_name index_column_order index_column_nulls {
    $$.v = $1.v as Identifier
  }

index_column_order:
  { $$.v = '' }
| ASC { $$.v = 'ASC' }
| DESC { $$.v = 'DESC' }

index_column_nulls:
  { $$.v = '' }
| NULLS FIRST { $$.v = 'FIRST' }
| NULLS LAST { $$.v = 'LAST' }

drop_index_statement:
  DROP INDEX ddl_if_exists table_name {
    $$.v = Stmt(DropIndexStatement{name: $4.v as Identifier, if_exists: $3.v as bool})
  }

%%
