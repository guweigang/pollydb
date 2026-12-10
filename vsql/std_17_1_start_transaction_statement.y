%%

start_transaction_statement:
  transaction_start { $$.v = Stmt(StartTransactionStatement{start_keyword: $1.v as bool}) }
| transaction_start READ WRITE { $$.v = Stmt(StartTransactionStatement{start_keyword: $1.v as bool}) }
| transaction_start READ ONLY { $$.v = Stmt(StartTransactionStatement{start_keyword: $1.v as bool, read_only: true}) }

transaction_start:
  START TRANSACTION { $$.v = true }
| BEGIN { $$.v = false }
| BEGIN TRANSACTION { $$.v = false }
| BEGIN WORK { $$.v = false }

%%
