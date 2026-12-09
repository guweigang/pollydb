%%

create_view_statement:
  create_view_prefix table_name AS query_expression {
    $$.v = Stmt(CreateViewStatement{name: $2.v as Identifier, query: $4.v as QueryExpression,
      replace: $1.v as bool})
  }
| create_view_prefix table_name parenthesized_derived_column_list AS query_expression {
    $$.v = Stmt(CreateViewStatement{name: $2.v as Identifier, columns: $3.v as []Identifier,
      query: $5.v as QueryExpression, replace: $1.v as bool})
  }

create_view_prefix:
  CREATE VIEW { $$.v = false }
| CREATE OR REPLACE VIEW { $$.v = true }

drop_view_statement:
  DROP VIEW table_name {
    $$.v = Stmt(DropViewStatement{name: $3.v as Identifier})
  }
| DROP VIEW table_name drop_behavior {
    $$.v = Stmt(DropViewStatement{name: $3.v as Identifier, cascade: ($4.v as string) == 'CASCADE'})
  }

%%
