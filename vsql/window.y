%%

window_function:
  ROW_NUMBER left_paren right_paren OVER window_specification {
    $$.v = WindowFunction{kind: 'ROW_NUMBER', spec: $5.v as WindowSpecification}
  }
| RANK left_paren right_paren OVER window_specification {
    $$.v = WindowFunction{kind: 'RANK', spec: $5.v as WindowSpecification}
  }
| DENSE_RANK left_paren right_paren OVER window_specification {
    $$.v = WindowFunction{kind: 'DENSE_RANK', spec: $5.v as WindowSpecification}
  }

window_specification:
  left_paren optional_window_partition optional_window_order right_paren {
    $$.v = WindowSpecification{
      partition: $2.v as []ValueExpression
      order: $3.v as []SortSpecification
    }
  }

optional_window_partition:
  { $$.v = []ValueExpression{} }
| PARTITION BY window_partitions { $$.v = $3.v as []ValueExpression }

window_partitions:
  value_expression { $$.v = [$1.v as ValueExpression] }
| window_partitions comma value_expression {
    $$.v = append_list($1.v as []ValueExpression, $3.v as ValueExpression)
  }

optional_window_order:
  { $$.v = []SortSpecification{} }
| ORDER BY sort_specification_list { $$.v = $3.v as []SortSpecification }

%%
