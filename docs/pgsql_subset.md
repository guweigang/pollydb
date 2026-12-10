# PostgreSQL subset for vsql

The compatibility contract covers PostgreSQL syntax, data types, and observable behavior on PollyTree, file, and memory. vsql owns SQL parsing, name and type resolution, planning, and transaction semantics. The PostgreSQL adapter owns the protocol and client catalog projections. Each storage engine implements the vsql backend contract.

## Scope and priority

| Priority | Area | Target behavior |
| --- | --- | --- |
| P0 | Core DDL | Schemas, quoted identifiers, tables, defaults, typical column changes, primary and foreign keys, unique and check constraints. Compare stored rows and error SQLSTATEs. |
| P0 | Core DML | INSERT, SELECT, UPDATE, DELETE, RETURNING, ordinary ON CONFLICT, common expressions, NULL semantics, and affected-row counts. |
| P0 | Parameters | Infer undeclared parameters in read predicates, write targets, conflict actions, and write predicates. Honor types explicitly declared by a client. Compare parameter OIDs, results, and the phase at which an error appears. |
| P0 | Transactions | Explicit read-write and read-only transactions, commit and rollback, transactional DDL, savepoints, aborted-transaction recovery, and visibility to another connection. Reject writes in a read-only transaction. |
| P1 | Migration SQL | Idempotent CREATE and DROP statements commonly emitted by migrations, schema search paths, generated keys, and conventional view and index DDL. |
| P1 | Extended DML and transaction options | UPDATE FROM, DELETE USING, INSERT SELECT parameter coercion, and transaction options whose isolation guarantees can be verified across engines. |
| P2 | Outside the initial subset | User-defined types and routines, triggers, PostgreSQL extensions, and physical replication. Metadata listing should succeed with no rows for unavailable objects. |

The following command runs the audit against an installed PostgreSQL and all three PollyDB engines.

```sh
python3 scripts/pgsql_subset.py --pollyd build/pollyd --pg-config pg_config
```

The audit reports every mismatching case, including statements, returned rows, SQLSTATEs, command tags, and bind types. Separate fixtures prevent one failure from aborting the rest of the run. The existing `scripts/pgwire_compare.py` also checks binary parameters and results, pipelines, COPY, and visibility before commit.

## Differential results

The initial 27-case run against PostgreSQL 17.12 matched 8 cases across all
three engines. The run after these fixes also checks visibility after another
connection commits. It matches 22 of 28 cases on all three engines. Every P0
case in the audit passes.

The fixes cover PostgreSQL unknown string literals in comparisons, NULL-safe
comparisons, common numeric types in COALESCE, affected-row counts for
unchanged UPDATEs, and qualified column references. They also cover bind
inference for UPSERT and direct INSERT SELECT projections, prepare-time
rejection of incompatible explicitly typed binds, and detection of
unresolved parameters in IS NULL. Transaction coverage now includes BEGIN
READ ONLY, its write guard, savepoint names, and transaction command tags.
Conditional table, schema, and index DDL is handled by the parser and catalog.

| Order | Remaining gap | Evidence and dependency |
| --- | --- | --- |
| 1 | PostgreSQL READ COMMITTED and isolation settings | In a two-connection test PostgreSQL reads the newly committed value on the next statement. PollyDB reads its existing transaction snapshot on every engine. Work includes statement snapshots, write conflicts, and representing transaction-local isolation settings accurately. |
| 2 | PostgreSQL search_path | SET search_path and multi-schema name resolution still differ. Work includes default, local, and rollback behavior and catalog precedence. |
| 3 | Identity columns and generated keys | Standard identity DDL is not yet available. Generated sequence lifecycle, defaults, and rollback behavior need to agree across engines. |
| 4 | UPDATE FROM and DELETE USING | The common joined write forms still fail to parse. Planning must cover aliases, target-row identity, duplicate matches, and RETURNING. |
| 5 | User-defined ENUM | Outside the initial subset. CREATE TYPE explicitly returns SQLSTATE 0A000. |

The Linux PostgreSQL CI job runs this audit with `--check`. A difference
outside the named backlog fails CI. Use `--strict` to require all audited
cases to match, including cases in the backlog.
