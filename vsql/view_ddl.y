%%

create_view_statement:
  CREATE VIEW table_name AS query_expression {
    $$.v = Stmt(CreateViewStatement{name: $3.v as Identifier, query: $5.v as QueryExpression})
  }
| CREATE VIEW table_name parenthesized_derived_column_list AS query_expression {
    $$.v = Stmt(CreateViewStatement{name: $3.v as Identifier, columns: $4.v as []Identifier,
      query: $6.v as QueryExpression})
  }

drop_view_statement:
  DROP VIEW table_name {
    $$.v = Stmt(DropViewStatement{name: $3.v as Identifier})
  }
| DROP VIEW table_name drop_behavior {
    $$.v = Stmt(DropViewStatement{name: $3.v as Identifier, cascade: ($4.v as string) == 'CASCADE'})
  }

%%
