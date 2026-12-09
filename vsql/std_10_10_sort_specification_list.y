%%

sort_specification_list:
  sort_specification { $$.v = [$1.v as SortSpecification] }
| sort_specification_list comma sort_specification {
    $$.v = append_list($1.v as []SortSpecification, $3.v as SortSpecification)
  }

sort_specification:
  sort_key sort_null_order {
    $$.v = SortSpecification{expr: $1.v as ValueExpression, is_asc: true, null_order: $2.v as NullOrder}
  }
| sort_key ordering_specification sort_null_order {
    $$.v = SortSpecification{expr: $1.v as ValueExpression, is_asc: $2.v as bool, null_order: $3.v as NullOrder}
  }

sort_null_order:
  { $$.v = NullOrder.default_order }
| NULLS FIRST { $$.v = NullOrder.first }
| NULLS LAST { $$.v = NullOrder.last }

sort_key:
  value_expression { $$.v = $1.v as ValueExpression }

ordering_specification:
  ASC { $$.v = true }
| DESC { $$.v = false }

%%
