%%

start_transaction_statement:
  START TRANSACTION { $$.v = Stmt(StartTransactionStatement{}) }
| BEGIN { $$.v = Stmt(StartTransactionStatement{}) }
| BEGIN TRANSACTION { $$.v = Stmt(StartTransactionStatement{}) }

%%
