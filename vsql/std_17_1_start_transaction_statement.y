%%

start_transaction_statement:
  transaction_start { $$.v = Stmt(StartTransactionStatement{start_keyword: $1.v as bool}) }
| transaction_start transaction_mode_list {
    modes := $2.v as TransactionModes
    $$.v = Stmt(StartTransactionStatement{
      start_keyword: $1.v as bool
      read_only: modes.read_only or { false }
      isolation: modes.isolation
      deferrable: modes.deferrable
    })
  }

set_transaction_statement:
  SET TRANSACTION transaction_mode_list {
    $$.v = Stmt(SetTransactionStatement{modes: $3.v as TransactionModes})
  }
| SET LOCAL TRANSACTION transaction_mode_list {
    $$.v = Stmt(SetTransactionStatement{modes: $4.v as TransactionModes})
  }

show_variable_statement:
  SHOW identifier {
    $$.v = Stmt(ShowVariableStatement{name: ($2.v as IdentifierChain).identifier})
  }

transaction_mode_list:
  transaction_mode { $$.v = $1.v as TransactionModes }
| transaction_mode_list comma transaction_mode {
    $$.v = merge_transaction_modes($1.v as TransactionModes, $3.v as TransactionModes)
  }
| transaction_mode_list transaction_mode {
    $$.v = merge_transaction_modes($1.v as TransactionModes, $2.v as TransactionModes)
  }

transaction_mode:
  ISOLATION LEVEL isolation_level {
    $$.v = TransactionModes{isolation: $3.v as TransactionIsolationLevel}
  }
| READ WRITE { $$.v = TransactionModes{read_only: false} }
| READ ONLY { $$.v = TransactionModes{read_only: true} }
| DEFERRABLE { $$.v = TransactionModes{deferrable: true} }
| NOT DEFERRABLE { $$.v = TransactionModes{deferrable: false} }

isolation_level:
  SERIALIZABLE { $$.v = TransactionIsolationLevel.serializable }
| REPEATABLE READ { $$.v = TransactionIsolationLevel.repeatable_read }
| READ COMMITTED { $$.v = TransactionIsolationLevel.read_committed }
| READ UNCOMMITTED { $$.v = TransactionIsolationLevel.read_uncommitted }

transaction_start:
  START TRANSACTION { $$.v = true }
| BEGIN { $$.v = false }
| BEGIN TRANSACTION { $$.v = false }
| BEGIN WORK { $$.v = false }

%%
