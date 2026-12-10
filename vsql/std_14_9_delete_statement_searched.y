%%

delete_statement_searched:
  DELETE FROM target_table returning_clause {
    $$.v = Stmt(DeleteStatementSearched{table_name: $3.v as Identifier, returning: ($4.v as ReturningClause).select_list})
  }
| DELETE FROM target_table WHERE search_condition returning_clause {
    $$.v = Stmt(DeleteStatementSearched{
      table_name: $3.v as Identifier
      where: $5.v as BooleanValueExpression
      returning: ($6.v as ReturningClause).select_list
    })
  }

%%
