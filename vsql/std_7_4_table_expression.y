%%

table_expression:
  from_clause optional_where_clause optional_group_by_clause optional_having_clause {
    $$.v = TableExpression{
      from_clause: ast_ref($1.v as TableReference)
      where_clause: if $2.v is BooleanValueExpression { $2.v as BooleanValueExpression } else { none }
      group_clause: $3.v as []Identifier
      having_clause: if $4.v is BooleanValueExpression { $4.v as BooleanValueExpression } else { none }
    }
  }
| optional_where_clause optional_group_by_clause optional_having_clause {
    $$.v = TableExpression{
      where_clause: if $1.v is BooleanValueExpression { $1.v as BooleanValueExpression } else { none }
      group_clause: $2.v as []Identifier
      having_clause: if $3.v is BooleanValueExpression { $3.v as BooleanValueExpression } else { none }
    }
  }

optional_where_clause:
  { $$.v = false }
| where_clause

optional_group_by_clause:
  { $$.v = []Identifier{} }
| group_by_clause

optional_having_clause:
  { $$.v = false }
| HAVING search_condition { $$.v = $2.v as BooleanValueExpression }

%%
