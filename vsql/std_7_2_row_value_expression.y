%%

// ISO/IEC 9075-2:2016(E), 7.2, <row value expression>
//
// Specify a row value.

table_row_value_expression:
  row_value_constructor { $$.v = $1.v as RowValueConstructor }
| left_paren value_expression comma row_value_constructor_element_list right_paren {
    $$.v = RowValueConstructor(ExplicitRowValueConstructor(ExplicitRowValueConstructorRow{
      push_list($2.v as ValueExpression, $4.v as []ValueExpression)
    }))
  }

contextually_typed_row_value_expression:
  contextually_typed_row_value_constructor {
    $$.v = $1.v as ContextuallyTypedRowValueConstructor
  }

row_value_predicand:
  row_value_constructor_predicand {
    $$.v = $1.v as RowValueConstructorPredicand
  }
| row_value_constructor_predicand COLLATE identifier period DEFAULT {
    schema := new_schema_identifier(($3.v as IdentifierChain).identifier)!
    if schema.schema_name != 'PG_CATALOG' {
      return sqlstate_42601('only pg_catalog.default collation is supported here')
    }
    $$.v = $1.v as RowValueConstructorPredicand
  }

%%
