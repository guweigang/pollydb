%%

delete_statement_searched:
  DELETE FROM target_table returning_clause {
    $$.v = Stmt(DeleteStatementSearched{$3.v as Identifier, none, ($4.v as ReturningClause).select_list})
  }
| DELETE FROM target_table WHERE search_condition returning_clause {
    $$.v = Stmt(DeleteStatementSearched{
      $3.v as Identifier
      $5.v as BooleanValueExpression
      ($6.v as ReturningClause).select_list
    })
  }

%%
