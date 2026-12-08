%%

update_statement_searched:
  UPDATE target_table SET set_clause_list returning_clause {
	  $$.v = Stmt(UpdateStatementSearched{$2.v as Identifier,
      $4.v as map[string]UpdateSource, none, ($5.v as ReturningClause).select_list})
  }
| UPDATE target_table SET set_clause_list WHERE search_condition returning_clause {
    $$.v = Stmt(UpdateStatementSearched{$2.v as Identifier,
      $4.v as map[string]UpdateSource, $6.v as BooleanValueExpression, ($7.v as ReturningClause).select_list})
  }

%%
