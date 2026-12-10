%%

merge_statement:
  MERGE INTO table_name merge_target_alias USING merge_source ON search_condition
  merge_when_list returning_clause {
    $$.v = Stmt(MergeStatement{
      target: $3.v as Identifier
      alias: $4.v as Identifier
      source: $6.v as TablePrimary
      condition: $8.v as BooleanValueExpression
      clauses: $9.v as []MergeClause
      returning: ($10.v as ReturningClause).select_list
    })
  }

merge_target_alias:
  { $$.v = Identifier{} }
| correlation_name { $$.v = $1.v as Identifier }
| AS correlation_name { $$.v = $2.v as Identifier }

merge_source:
  table_primary { $$.v = $1.v as TablePrimary }
| table_or_query_name correlation_or_recognition {
    $$.v = TablePrimary{body: $1.v as Identifier, correlation: $2.v as Correlation}
  }

merge_when_list:
  merge_when_clause { $$.v = [$1.v as MergeClause] }
| merge_when_list merge_when_clause {
    $$.v = append_list($1.v as []MergeClause, $2.v as MergeClause)
  }

merge_when_clause:
  WHEN MATCHED merge_when_filter THEN merge_existing_action {
    $$.v = MergeClause{...($5.v as MergeClause),
      condition: ($3.v as MergeClause).condition, kind: .matched}
  }
| WHEN NOT MATCHED merge_when_filter THEN merge_insert_action {
    $$.v = MergeClause{...($6.v as MergeClause),
      condition: ($4.v as MergeClause).condition, kind: .missing_target}
  }
| WHEN NOT MATCHED BY TARGET merge_when_filter THEN merge_insert_action {
    $$.v = MergeClause{...($8.v as MergeClause),
      condition: ($6.v as MergeClause).condition, kind: .missing_target}
  }
| WHEN NOT MATCHED BY SOURCE merge_when_filter THEN merge_existing_action {
    $$.v = MergeClause{...($8.v as MergeClause),
      condition: ($6.v as MergeClause).condition, kind: .missing_source}
  }

merge_when_filter:
  { $$.v = MergeClause{} }
| AND search_condition { $$.v = MergeClause{condition: $2.v as BooleanValueExpression} }

merge_existing_action:
  UPDATE SET set_clause_list {
    $$.v = MergeClause{action: .update, assignments: $3.v as map[string]UpdateSource}
  }
| DELETE { $$.v = MergeClause{action: .delete} }
| DO NOTHING { $$.v = MergeClause{action: .nothing} }

merge_insert_action:
  INSERT VALUES left_paren contextually_typed_row_value_constructor_element_list right_paren {
    $$.v = MergeClause{action: .insert, values: $4.v as []ContextuallyTypedRowValueConstructorElement}
  }
| INSERT parenthesized_derived_column_list VALUES left_paren
  contextually_typed_row_value_constructor_element_list right_paren {
    $$.v = MergeClause{action: .insert, columns: $2.v as []Identifier,
      values: $5.v as []ContextuallyTypedRowValueConstructorElement}
  }
| DO NOTHING { $$.v = MergeClause{action: .nothing} }

%%
