%%

drop_schema_statement:
  DROP SCHEMA ddl_if_exists schema_name drop_behavior {
    $$.v = Stmt(DropSchemaStatement{schema_name: $4.v as Identifier, behavior: $5.v as string, if_exists: $3.v as bool})
  }

drop_behavior:
  { $$.v = "RESTRICT" }
| CASCADE { $$.v = $1.v as string }
| RESTRICT { $$.v = $1.v as string }

%%
