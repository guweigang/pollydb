%%

schema_definition:
  CREATE SCHEMA ddl_if_not_exists schema_name_clause {
    $$.v = Stmt(SchemaDefinition{schema_name: $4.v as Identifier, if_not_exists: $3.v as bool})
  }

ddl_if_not_exists:
  { $$.v = false }
| IF_NOT_EXISTS { $$.v = true }

ddl_if_exists:
  { $$.v = false }
| IF_EXISTS { $$.v = true }

schema_name_clause:
  schema_name { $$.v = $1.v as Identifier }

%%
