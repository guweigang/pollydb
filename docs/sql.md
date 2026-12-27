# SQL on PollyDB

See [PollyHub authorization](authorization.md) for PostgreSQL login, HTTP tokens,
and shared permissions. See [Meta and PostgreSQL catalogs](meta-catalog.md) for
the registry schema and the `pg_database` and `pg_roles` fields.

`polly sql [root_dir] [branch] <sql>` runs vsql against the typed table catalog
and data on the selected PollyDB branch. Omit the SQL argument to read a script
from standard input. The command returns each statement's result in execution
order. With `--json`, each result includes column names and rows of display
strings or JSON nulls.

```sh
polly sql <<'SQL'
BEGIN;
CREATE TABLE notes (id BIGINT, body VARCHAR(200), PRIMARY KEY (id));
INSERT INTO notes VALUES (1, 'first note'), (2, 'second note');
UPDATE notes SET body = 'reviewed' WHERE id = 1;
COMMIT;
SELECT id, body FROM notes ORDER BY id;
SQL
```

A write outside an explicit transaction commits on its own. Statements in a
transaction read its staged changes. `ROLLBACK` and connection close discard
them. SQL and native branch writers share the repository's commit check. A
transaction based on an earlier branch head fails with `40001`. Roll back
that transaction and execute it again against the new head. A script stops at
its first error. Earlier autocommitted statements have already taken effect.

Use `pollysql.open(root_dir, default_branch, branch)` from V for an embedded
connection with `query`, `prepare`, and `query_script`.

## PostgreSQL protocol adapter

`pollyd` listens for PostgreSQL queries on `127.0.0.1:5432` and serves
the repository HTTP API on `127.0.0.1:19191`. With no database arguments,
it reads the global Meta registry whenever a PostgreSQL client connects or
a repository request arrives. `polly init` registers durable databases, so a
running daemon can serve a newly registered database without restarting.

```sh
make pollyd polly
build/polly init /path/to/projects
build/polly init --engine file /path/to/archive.pollydb
build/polly meta list
build/pollyd
```

Use the **Connection name** from `polly meta list` as `dbname`. A unique
repository directory or file name supplies the connection name, with
`.pollydb` removed from file names. If the name is ambiguous or contains
unsupported characters, Meta uses `db_` followed by the first 32 characters
of the database ID. Entries whose storage is missing have no connection name.
Names are case-sensitive.

```sh
psql 'host=127.0.0.1 port=5432 user=polly dbname=archive sslmode=disable'
```

`current_database()` and `CURRENT_CATALOG` report the selected name.
`pg_catalog.pg_database` lists databases visible to the current session.
`pg_catalog.pg_roles` lists PollyHub accounts and the reserved system role.
An unknown name fails during startup with SQLSTATE `3D000`. Committed
changes to durable databases are recorded in Meta when sessions close.

A running daemon in Meta mode exposes the built-in maintenance database
`postgres`, including when no user databases exist. Connect there and create
databases outside an explicit transaction:

```sql
CREATE DATABASE scratch ENGINE memory;
CREATE DATABASE archive ENGINE file;
CREATE DATABASE projects ENGINE pollytree;
```

Omitting `ENGINE` uses `pollytree`. Newly created databases are immediately
available by name and appear in `polly meta list`. SQL-created durable storage
lives under the Meta directory's `managed` subdirectory. Memory databases
share state across connections to this daemon and disappear when it exits.
Meta retains their name and lifecycle history. One daemon in Meta mode owns
this memory catalog at a time.

Use `--db NAME=ENGINE[:PATH]` to explicitly limit the databases served.
The single-database command forms remain available. Use `--pg-port` and
`--http-addr` to override the listener addresses.

The PostgreSQL listener uses Rust pgwire. It supports simple and extended
queries, named prepared statements, portals, and transaction pipelining.
Common PostgreSQL query syntax includes `LIMIT` and `OFFSET` with bound
integer parameters, and postfix casts such as `id::text` and `$1::bigint`.
PostgreSQL connections support sorting by output alias or column position.
Ascending order defaults to `NULLS LAST` and descending order to
`NULLS FIRST`. An explicit NULL placement takes precedence.
The wire adapter supports text and binary binds and results for
`date`, `time`, `timetz`, `timestamp`, and `timestamptz`.
`timetz` supports numeric UTC offsets with seconds and the end-of-day value
`24:00:00`. `date`, `timestamp`, and `timestamptz` support `infinity` and
`-infinity` in SQL, in bound parameters, and in stored columns.
`SAVEPOINT`, `ROLLBACK TO SAVEPOINT`, and `RELEASE SAVEPOINT` work inside an
explicit transaction. Rolling back to a savepoint preserves earlier writes
and permits further statements after a failure in the transaction.
On all three engines, `SELECT DISTINCT` removes duplicate output rows before
pagination. `UNION`, `INTERSECT`, and `EXCEPT` support `DISTINCT` and `ALL`.
`INTERSECT ALL` keeps the smaller duplicate count, and `EXCEPT ALL` subtracts
the right operand's count. NULLs are treated as equal for set membership.
`INTERSECT` binds more tightly than `UNION` and `EXCEPT`. An outer
`ORDER BY`, `LIMIT`, or `OFFSET` applies to the combined result. Use
parentheses to apply ordering or pagination within an operand.
Scalar subqueries can refer to the outer query. A scalar subquery returns
NULL for zero rows and reports SQLSTATE `21000` for more than one row.
Use unique output aliases in `DISTINCT` and set operations.
`CREATE OR REPLACE VIEW` runs transactionally. The replacement must preserve
existing column names, order, and types. It can append columns when dependent
views remain valid, and it does not change the columns exposed by existing
dependent wildcard views.
`psql` shows a capability message for `\df` and `\dp`. Use
`SELECT * FROM POLLY_GRANTS('dbname')` to inspect PollyHub permissions.
Through pollyd's PostgreSQL listener, use `COPY table [(columns)] FROM STDIN`
and `COPY table [(columns)] TO STDOUT` with PostgreSQL's default tab-delimited
text format. In `psql`, `\copy table FROM 'local.tsv'` and
`\copy table TO 'local.tsv'` read and write files on the client.
COPY FROM uses the same writer and branch permissions as INSERT. It commits
as a unit outside an explicit transaction and follows that transaction's
commit, rollback, and savepoint rules inside one. COPY TO requires reader
access.

Server-side COPY filenames and programs, query sources, CSV, binary COPY,
and COPY over the extended query protocol report SQLSTATE `0A000`.
PostgreSQL extension commands also report `0A000`.
For a plain PostgreSQL dump of ordinary tables, use `pg_dump --no-owner
--no-privileges` and restore the resulting SQL into an empty PollyDB database
with `psql`. Create the destination database with the engine you want before
running the restore.

```sh
pg_dump --no-owner --no-privileges --dbname "$SOURCE_DSN" --file backup.sql
psql -X -v ON_ERROR_STOP=1 --dbname "$TARGET_DSN" --file backup.sql
```

For a custom archive, use `pg_dump -Fc` and restore directly into an empty
PollyDB database with `pg_restore --dbname`. Create the destination database
with the desired engine first.

```sh
pg_dump -Fc --no-privileges --dbname "$SOURCE_DSN" --file backup.dump
pg_restore --exit-on-error --no-owner --no-privileges --dbname "$TARGET_DSN" backup.dump
```

Run `pg_restore --list backup.dump` to inspect the archive contents.
For parallel direct restore, use `pg_restore -j 4` with the same options:

```sh
pg_restore -j 4 --exit-on-error --no-owner --no-privileges --dbname "$TARGET_DSN" backup.dump
```

Parallel restore loads newly created tables in separate transactions. The
archive records dependencies so indexes and post-data constraints wait for
their table data, and a foreign key waits for the referenced key. The restore
preserves independent table loads when their commits overlap.

For parallel export, use a directory archive:

```sh
pg_dump -Fd -j 4 --no-privileges --dbname "$SOURCE_DSN" --file backup.dir
pg_restore -j 4 --exit-on-error --no-owner --no-privileges --dbname "$TARGET_DSN" backup.dir
```

The leader exports its read-only transaction snapshot. Each worker imports
that snapshot, so all workers read the same table data and schema even when a
writer commits during the export. The dump uses the sequence values captured
by the leader. Snapshot identifiers are scoped to the database and branch
and can be imported while the exporting transaction is active.

The dump includes table rows, column definitions and defaults, primary keys,
unique, check and foreign-key constraints, ordinary B-tree indexes, and
sequence definitions and counters. Views included in the dump need
schema-qualified relation references. The `--no-owner` and `--no-privileges`
options leave ownership and grants under PollyHub management. The tested
clients are PostgreSQL 17.12 and 18.7.
Cycling sequences need an explicit minimum when ascending or an explicit
maximum when descending to preserve their wrap value in this format.
Specialized PollyDB indexes, repository history, and the global Meta database
are outside this backup format.

### Whole-instance logical backup

Connect to the `postgres` management database as a system administrator on
each instance. Start the destination with a fresh data directory and its own
bootstrap administrator before restoring.

```sh
pg_dumpall --no-owner --no-privileges --no-role-passwords --dbname "$SOURCE_DSN" --file instance.sql
psql -X -v ON_ERROR_STOP=1 --dbname "$TARGET_DSN" --file instance.sql
```

The generated SQL recreates the user databases with their original engines.
It restores roles, their administrator and login settings, database owners,
and PollyHub database grants from Meta. Reserved `pollydb_*` tablespace names
encode the engine in `CREATE DATABASE`. Database and role settings carry
PollyHub ownership and grant levels. Restore the generated SQL directly into
PollyDB to apply those settings.

Provision role passwords after restore before those roles can log in. The
logical backup excludes password verifiers, HTTP tokens, Meta audit history,
and PollyTree repository history.

### Native instance backup

In Meta mode, run the backup command locally as the operating-system user
that runs the source `pollyd`. Supply the archive passphrase in
`POLLY_BACKUP_PASSPHRASE` on both machines. Use a private Meta directory and
restore parent directory accessible only to the service account.

```sh
POLLYTREE_META_DIR=/srv/polly/source-meta polly backup create instance.pollybackup
polly backup restore instance.pollybackup --meta-dir /srv/polly/restored-meta
POLLYTREE_META_DIR=/srv/polly/restored-meta pollyd --pg-port 5432 --http-addr 127.0.0.1:8080
```

The source daemon pauses PostgreSQL and HTTP operations during capture. It
drains the durable audit queue into Meta, locks the registered storage
publishers, and takes one snapshot of the committed instance under the Meta
lock. Active transactions can continue after capture.
Pause any out-of-daemon writes, such as direct filesystem maintenance, while
the backup is running. The daemon stages the snapshot in its private Meta
directory. The client encrypts the archive with AES-256-GCM and a passphrase
key derived by PBKDF2-HMAC-SHA256.

The archive contains Meta, the complete registered local PollyTree
repositories, single-file databases, and the live memory databases. A restore
validates the archive in a staging directory before publishing a new Meta
directory. Registered paths are relocated and identities, OIDs, grants,
audit events, branch policies, and commit IDs are preserved. Start the
destination without running `auth-bootstrap`. Existing passwords and valid
HTTP tokens work against the restored Meta. A token retains the expiry and
revocation state it had at the snapshot. A memory snapshot is loaded on the
first start of the destination; those databases are process-local again
afterward. Supply listener settings and service configuration at deployment.

The loopback listener does not verify credentials and runs without TLS.
With `psql`, use `\dt` to list tables and `\d table_name` to show their
columns, exact types, defaults, keys, and indexes. Use `\dn`, `\dv`, `\di`,
and `\ds` to list schemas, views, indexes, and sequences. These commands read the
active engine's catalog on `pollytree`, `file`, and `memory`. The adapter
projects database ownership from Meta for display. It derives primary-key
index names because the engine records primary-key columns without a separate
index name.

Use `\d view_name`, `\d index_name`, or `\d sequence_name` for object details.
View column types come from planning the saved query against the active
catalog. Index details show the ordered key columns, their types, and the
index method and table. Sequence details show the configured start, bounds,
increment, and cycle setting. The cache size is one. The sequence catalog
preserves the start separately from its runtime counter and restart value.
Older catalogs supply the sequence's last saved initial value when they lack
a separate start field.

`\d+` extends these descriptions. For a view, `pg_get_viewdef` returns the
saved query text from the active catalog, including its original aliases,
quoting, and comments. Stock `psql` uses a fixed set of labels in its `Storage`
column. PollyDB uses `plain` there to indicate the absence of a per-column
TOAST policy. `Options` shows the actual storage: repository tree nodes for
`pollytree`, tree node blobs in the SQLite `.pollydb` file for `file`, and
in-process tree nodes for `memory`. Views report that their rows are computed.
The same descriptions are available as `pg_catalog.pg_class.pollydb_storage`.

The PostgreSQL relation catalogs include `pg_namespace`, `pg_class`,
`pg_attribute`, `pg_attrdef`, `pg_constraint`, and `pg_index`. The
adapter translates PostgreSQL-specific table-description queries to
equivalent queries on these catalogs. Embedders can start the listener through
`pollypg.serve_pg`.

The SQL planner resolves parameter types from casts, column comparisons,
and direct INSERT values. Text and binary formats cover booleans, integers,
floating-point and character types, and finite NUMERIC values. The NUMERIC
bridge preserves decimal digits and scale.

### PostgreSQL comparison

The comparison script requires Python 3 and PostgreSQL with `initdb`,
`postgres`, and libpq 14 or later. It launches both servers in temporary
directories, creates one database per PollyDB engine, and compares the
responses using the same libpq client.

```sh
make pollyd
python3 scripts/pgwire_compare.py --pg-config /path/to/pg_config
```

The script compares inferred parameter OIDs, binary field metadata and bytes,
and pipeline behavior. It checks write visibility before and after Sync,
commit and rollback, errors during Parse and Execute, and recovery when further
queries are already queued. See the [libpq pipeline reference](https://www.postgresql.org/docs/17/libpq-pipeline-mode.html).

## Repository REST API

### Compare two branches or commits

Use `polly compare ./mydb main...feature/pricing` for an offline repository.
For a running database, use the daemon's repository URL and a read-authorized
`POLLYHUB_TOKEN` (HTTPS or loopback). Append `--json` to either command.

```sh
polly remote compare http://127.0.0.1:19174/repos/pollytree/studio main...feature/pricing
```

`GET /repos/pollytree/{database}/compare/{base}...{head}` accepts branch
names or full commit IDs. The result contains `base_commit`, `head_commit`,
`merge_base_commit`, `status` (identical, ahead, behind or diverged),
`ahead_by`, `behind_by`, `total_commits` and the commits reachable only
from head, parents before children. Shared ancestors count once. This
compares history, not row data or file patches. Use Studio for table diffs.
Totals cover all pages. REST defaults to page 1 and 30 entries, with
`per_page` up to 100. The CLI displays the first 100. Use fixed IDs for
stable pagination. Unknown refs or unrelated histories return 404. Invalid
pagination or more than 50,000 reachable commits returns 422.

### Repository resources

The default PollyTree daemon serves GitHub REST resource paths under
`/repos/pollytree/{repo}`. Repository names come from the hosted directory
names. The root repository uses the name of its directory in single-database mode.
With Meta discovery or explicit named databases, the repository resource uses its PostgreSQL connection name.

| Method | Path under `/repos/pollytree/{repo}` |
| --- | --- |
| GET | Repository resource path |
| GET | `/branches`, `/branches/{branch}` |
| GET | `/commits`, `/commits/{ref}`, `/git/commits/{sha}` |
| GET | `/compare/{base}...{head}` |
| GET | `/git/ref/heads/{branch}` |
| POST | `/git/refs` |
| PATCH | `/git/refs/heads/{branch}` |

The `sha` fields carry PollyTree content IDs. Git object transport and
Git SHA-1 interoperability are outside this API. Creating and updating branch
refs uses PollyHub repository authorization and branch protection. A ref update
requires a fast forward unless the request supplies `force: true` and branch
policy allows the update.

## Database REST API

[PostgREST](https://docs.postgrest.org/en/stable/references/api.html) is the
target for database REST. The upstream server still needs additional
PostgreSQL catalog coverage, role authorization, transaction-scoped settings,
and support for its generated SQL. Acceptance requires running upstream
PostgREST against `pollyd` and verifying schema discovery and table CRUD.
See the [PostgREST schema cache](https://docs.postgrest.org/en/stable/references/schema_cache.html)
and [transaction settings](https://docs.postgrest.org/en/stable/references/transactions.html).

## Storage engines

| Engine | Create | Open | Storage |
| --- | --- | --- | --- |
| `pollytree` (default) | `polly init --engine pollytree <directory>` | `polly sql <directory> [branch]` | A durable PollyTree repository with branches and commit history |
| `file` | `polly init --engine file app.pollydb` | `polly sql --engine file app.pollydb` | A durable, standalone PollyDB file |
| `memory` | `polly sql --engine memory` | Use the connection in the running process | An in-memory catalog, branch state, and rows |

`polly sql --engine memory` creates an empty database for one invocation.
Supply the entire script as an argument or through standard input.
`polly init --engine memory` accepts the same script. The rows and catalog
are released when the process exits.

```sh
polly sql --engine memory --json <<'SQL'
CREATE TABLE counts (id BIGINT PRIMARY KEY, n BIGINT DEFAULT 0);
INSERT INTO counts (id) VALUES (1);
SELECT id,n FROM counts;
SQL
```

In V, `pollysql.create_database(root_dir, pollysql.CreateOptions{ engine: .memory })`
opens a fresh memory database. Use `storage.MemoryDatabase.new('main')` and
`pollysql.open_memory(mut database, 'main')` to share a database among
connections in one process. All three engines share the SQL backend for
ordinary DDL and DML, including views, `ALTER TABLE`, constraints, upsert,
and `MERGE`. The [engine parity script](../pollysql/testdata/engine_parity.sql)
runs with `polly sql --engine <engine> --json` against a fresh database for
each engine. Commit history and repository search extensions require
`pollytree`.

A `.pollydb` file stores the catalog, typed rows, indexes, and sequence
counters together. A write may temporarily create a rollback journal beside
it.

## Global Meta database

The CLI creates a local PollyTree system database for the current user.
`polly meta path` prints its location. Set `POLLYTREE_META_DIR` to use another
location. The database itself has a catalog and commit history, and you can
query it with `polly sql "$(polly meta path)"`.

`polly init` and `polly sql` register user databases by engine and location.
`polly meta list --json` returns database IDs, connection names, locations, default branches,
and memory database lifecycle state. Use `polly meta history <database_id>`
to view the recorded changes.

In the `postgres` database, PollyHub system administrators can browse the
read-only `public.polly_meta_*` views from TablePro's Views section or with
`\dv public.polly_meta_*` in psql. The views cover databases, registered
names, branch heads, change history, roles, memberships, branch policies,
token status, and audit events. They read the current Meta records and omit
storage paths, password verifiers, and token digests.

For `pollytree` databases, Meta imports each branch's first-parent commit
history, with commit IDs, author, and message. Asking for history also
imports changes written through native commands. For `file` and `memory`,
Meta records committed SQL write counts by invocation. Rolled-back writes
are omitted. The registry records a memory database's creation and normal
close while the database itself remains process-local.

## Supported SQL statements

The [PostgreSQL subset contract](pgsql_subset.md) records compatibility
priorities, differential test coverage, and remaining gaps.

The PostgreSQL object catalog lists registered scalar functions and supported
base types. The custom-type list contains only user-defined types. Stored
procedures, user triggers, custom types, and extensions have empty listings
while those object kinds are unavailable. SQL that attempts to create them,
including SQL-defined function bodies, receives SQLSTATE `0A000`.

### DDL

| Statement | Supported syntax |
| --- | --- |
| `CREATE SCHEMA` | Named schemas and optional `IF NOT EXISTS`. |
| `DROP SCHEMA` | Accepts `IF EXISTS`. `RESTRICT` is the default, and `CASCADE` removes contained objects. `PUBLIC` is permanent. |
| `CREATE TABLE` | Accepts `IF NOT EXISTS`, column types, `DEFAULT`, `NOT NULL`, `UNIQUE`, `CHECK`, and `REFERENCES` on columns. Supports table-level composite primary, unique, and foreign keys. |
| `DROP TABLE` | Drop by table name, optionally with `IF EXISTS`. Protected native dependencies can block the drop. |
| `ALTER TABLE` | `ADD COLUMN`, `DROP COLUMN`, `RENAME COLUMN`, table `RENAME TO`, `ALTER COLUMN SET/DROP NOT NULL`, `ALTER COLUMN SET/DROP DEFAULT`, and `ALTER COLUMN TYPE`. Supports adding `UNIQUE`, `CHECK`, and foreign keys and dropping named constraints. |
| `CREATE VIEW` | `CREATE VIEW name [(column, ...)] AS query` creates a read-only view. Query output labels must be distinct. |
| `DROP VIEW` | Removes a view. `RESTRICT` is the default and `CASCADE` removes dependent views. |
| `CREATE INDEX` | `CREATE INDEX [IF NOT EXISTS] name ON table (column, ...)` creates an ordinary index and backfills the selected branch, including staged rows. A composite index can accelerate a conjunction of integer equalities that binds every key column. |
| `DROP INDEX` | Accepts `IF EXISTS` and uses the current schema or a schema-qualified index name. PollyDB protects indexes used by native search capabilities. |
| `CREATE SEQUENCE` | `START WITH`, `INCREMENT BY`, `MINVALUE` / `NO MINVALUE`, `MAXVALUE` / `NO MAXVALUE`, `CYCLE` / `NO CYCLE` |
| `ALTER SEQUENCE` | `RESTART` / `RESTART WITH` and changes to increment, bounds, and cycling |
| `DROP SEQUENCE` | Drop by sequence name |

Native search indexes and storage options are configured through PollyDB YAML DDL.
`ALTER COLUMN column TYPE type` and `ALTER COLUMN column SET DATA TYPE type`
cast existing values to the new type. An optional `USING expression` computes
the value from the row before the type change. PollyDB validates the conversion
on every branch before publishing the catalog change. Dependent views, indexes,
and native capabilities can block conversion. An incompatible default must be
dropped before changing the type.

A `CHECK` expression can read the columns of its own row. SQL accepts rows
where the condition is true or unknown and rejects false with `23514`.
`ALTER TABLE ... ADD CONSTRAINT ... CHECK` also validates existing rows.

Foreign keys support `ON UPDATE` and `ON DELETE` with `NO ACTION`,
`RESTRICT`, `CASCADE`, `SET NULL`, and `SET DEFAULT`. Actions can follow
references through several tables on the selected branch. If any resulting
row violates a constraint, the entire SQL statement fails.

Column defaults accept literals, `NULL`, `CURRENT_DATE`, `CURRENT_TIME`,
`CURRENT_TIMESTAMP`, `LOCALTIME`, and `LOCALTIMESTAMP`. SQL writes use the
default for omitted insert columns and where the statement specifies `DEFAULT`.
An explicit `NULL` stays null if the column allows it. Adding a column with
a default records that value for existing rows. Later changes to the default
affect subsequent writes and preserve existing values.

SQL connections use the system time zone by default. V callers can select an
IANA time zone with `conn.set_time_zone('Pacific/Chatham')!`. The clock uses
the offset in effect at the current instant, including daylight saving time.
SQL time and timestamp values with offsets accept `-14:00` through `+14:00`.
On macOS and Linux, a CLI invocation can select a zone through `TZ`.

```sh
TZ=Pacific/Chatham polly sql --engine memory 'VALUES CURRENT_TIMESTAMP(6)'
```

### Data changes

| Statement | Supported syntax |
| --- | --- |
| `INSERT INTO ... VALUES` | Single-row and multi-row inserts with an optional target column list. Values can use expressions, parameters, `NULL`, `DEFAULT`, and `NEXT VALUE FOR`. |
| `INSERT INTO ... DEFAULT VALUES` | Insert a single row using column defaults. |
| `INSERT INTO ... SELECT` | Insert rows from a query in the current transaction. Maps source expressions to target columns by position and supports filters, ordering, pagination, and set operations in the source query. |
| `INSERT ... ON CONFLICT` | Applies to `VALUES` and `SELECT` inserts. Supports `DO NOTHING` and `DO UPDATE SET ...` with an optional `WHERE`. Use key columns or `ON CONSTRAINT name` with a named unique constraint or the catalog's generated primary-key name. |
| `UPDATE ... SET` | One or more column assignments, including `SET column = DEFAULT`, with an optional `WHERE`. Omitting it updates every row. |
| `DELETE FROM` | Optional `WHERE`. Omitting it deletes every row. |
| `MERGE INTO ... USING ... ON` | Merge a table, view, or parenthesized query into a target table. Supports conditional `WHEN MATCHED`, `WHEN NOT MATCHED [BY TARGET]`, and `WHEN NOT MATCHED BY SOURCE` clauses. |

Append `RETURNING *` or a comma-separated list of expressions to `INSERT`,
`UPDATE`, `DELETE`, or `MERGE`. Inserts and updates return the resulting target values.
Deletes return the values from before removal. A statement that matches no
rows returns an empty result with the requested columns.

In `ON CONFLICT DO UPDATE`, `excluded.column` refers to the proposed insert and
an unqualified column refers to the current target row. `RETURNING` includes
rows that were inserted or updated. A statement that tries to update the same
row twice fails with `21000`.

In `MERGE`, the first applicable `WHEN` clause determines the action.
Matched and source-missing rows support `UPDATE` and `DELETE`. Target-missing
rows support `INSERT`. Write actions can use column defaults. Any clause can use `DO NOTHING`. The statement uses
the target and source as they appeared before its own changes and fails with
`21000` if two actions would modify the same target row.

### Queries and transactions

`SELECT` supports `WHERE`, inner and left/right/full outer joins with `ON`,
`CROSS JOIN`, derived
tables, aliases, nonrecursive `WITH` expressions, `GROUP BY`, `HAVING`,
`COUNT`, `SUM`, `AVG`, `MIN`, `MAX`, and `ORDER BY`. Ranking functions
`ROW_NUMBER()`, `RANK()`, and `DENSE_RANK()` support `OVER` with
`PARTITION BY` and `ORDER BY`.
`EXISTS`, `NOT EXISTS`, `IN (SELECT …)`, and `NOT IN (SELECT …)` accept
correlated subqueries. `IN` requires one result column and preserves SQL's
unknown result when there is no match and a comparison involves NULL.
Paginate with `OFFSET ... ROWS` and `FETCH FIRST ... ROWS ONLY`. For grouped and
paginated queries against another schema, set it as the current schema with
`SET SCHEMA` so unqualified column names resolve there.

`BEGIN` (or `START TRANSACTION`), `COMMIT`, and `ROLLBACK` apply to SQL DDL and
data changes. Each write outside an explicit transaction commits on its own.

## Binary objects on PollyTree

```sql
CREATE TABLE assets (id INTEGER PRIMARY KEY, payload BLOB);
INSERT INTO assets VALUES (1, X'504B0304'), (2, X''), (3, NULL);
SELECT id, OCTET_LENGTH(payload) AS bytes FROM assets ORDER BY id;
UPDATE assets SET payload = X'00FF' WHERE id = 1;
```

The query returns lengths 4, 0 and NULL. Assignments also accept even-length
hexadecimal strings with an optional `\x` prefix. PostgreSQL clients see
`bytea` (OID 17) and can bind binary parameters. Text results use `\x`
followed by lowercase hex. V callers can bind `vsql.new_blob_value(data)`
and read `value.blob_bytes()!` after checking `value.is_null`.

Each non-null field stores a 45-byte versioned reference with the byte length
and SHA-256 of a block or manifest. The native `db.blob_store()` API provides
`put`, `get`, `read_range` (end exclusive) and `plan_range` for streaming.
SQL splits values over 8 MiB into blocks. Identical blocks share storage with
S3 objects in `.pollydb/object-blobs/`. SQL rows and S3 keys have independent
names and permissions. Existing native `bytes` columns remain inline.

Back up the entire repository including `object-blobs`. Branches and history
retain their own references. Rollbacks, overwrites and deletes can leave
unreferenced blocks on disk. Multipart staging cleanup leaves published
blocks intact. Use a BLOB-aware binary to open a catalog with BLOB columns.

For local PollyTree repositories, finish a signed S3 multipart upload with
the additional query parameter `polly-blob=stage`. For long transfers use
`polly-blob=verify` and repeat the same signed completion with fresh
request signatures while HTTP 202 is returned. The final XML response contains
`Ticket`, `Size` and `Digest` (SHA-256). This seals the selected parts without
publishing a key or advancing the branch. Treat the ticket as a secret and
bind it as a parameter on the same database and branch.

```sql
UPDATE assets SET payload = POLLY_BLOB_UPLOAD(CAST($1 AS VARCHAR(96))) WHERE id = 1;
```

The ticket remains usable for transaction retries until the upload expires.
The committed row survives staging cleanup. Length and range queries read
metadata and requested blocks. Sealed uploads also cache the full SHA-256.
Selecting the entire value still materializes its bytes. Use
`POLLY_BLOB_HEX(payload, CAST(4294967296 AS BIGINT), CAST(131072 AS INTEGER))`
for a bounded read of up to 128 KiB at the 4 GiB offset. The BLOB overload
of `OCTET_LENGTH` returns BIGINT. Offsets accept INTEGER or BIGINT. The
multipart limit is 5 GiB (5,368,709,120 bytes).

BLOB columns require the PollyTree engine and cannot serve as
primary or index keys. Literal defaults, CHECK expressions over BLOB content
and ALTER COLUMN TYPE conversions involving BLOB are unsupported.

## Markdown and search

For character projections, `markdown_selector(body, 'heading_text:2')`
returns the first matching heading, or NULL when there is no match.
`markdown_metric(body, 'headings')` returns a count. Simple equality and
prefix predicates can use a matching native Markdown index when it covers
the pinned snapshot. SQL rechecks each candidate against its original condition.
Declare the index in YAML with `kind: field_selector`, `plugin: markdown`,
`selector: heading_text:2`, and `value_type: string`. For a metric such as
`headings`, use `value_type: i64`.

With a native FTS index declared in the catalog, use an explicit search limit.

```sql
SELECT docs.id, search.score, search.snippet
FROM POLLY_FTS('docs', 'body_fts', 'roadmap release', 20) AS search
JOIN docs ON docs.id = search.key_id;
```

`POLLY_FTS` matches all terms and returns `ROW_KEY_HEX`, `SCORE`, `SNIPPET`,
and the source primary key under `KEY_<column>` labels. Higher scores rank first.
`EXPLAIN` reports `FTS INDEX` when the sidecar covers the pinned commit and
`FTS SNAPSHOT SCAN` otherwise. Rebuild with `polly rebuild-indexes` to record
coverage for a published branch head. A query in an explicit SQL transaction
searches its staged rows.

`POLLY_VECTOR('docs', 'body', '[0.2,0.8]', 20)` searches stored vectors with
the same dimension as the supplied JSON vector and returns cosine scores,
target IDs, anchors, snippets, and source keys.
`POLLY_HYBRID('docs', 'body_fts', 'roadmap release', '[0.2,0.8]', 20)`
combines the two ranked candidate lists by source row. Both use the published
PollyTree snapshot in an autocommitted query. Generate embeddings through the
native ingestion workflow before querying them.

## Repository history in SQL

These reads use the current PollyTree table catalog and historical committed rows.

```sql
SELECT commit_cid, message FROM POLLY_LOG('main', 10);
SELECT id, body FROM docs AS OF COMMIT :commit_id;
SELECT row_key_hex, operation FROM POLLY_DIFF('docs', :before_id, :after_id);
```

`POLLY_LOG` follows the branch's first-parent history. `POLLY_DIFF` reports
row inserts, updates, and deletes by physical key.

For a single integer or character primary key, construct a versioned
reference directly from a table identifier, logical key and full commit ID:

```sql
CREATE TABLE pins (id BIGINT PRIMARY KEY, target VARCHAR(512));
INSERT INTO pins VALUES (1, REF(messages, 1001, :commit_cid));
SELECT target FROM pins WHERE id = 1;
-- Bind the returned value as :target in subsequent statements.
SELECT * FROM DEREF(:target);
SELECT * FROM DEREF(REF(messages, 1001, :commit_cid));
SELECT * FROM POLLY_HISTORY(:target, 100);
```

REF validates the row in that snapshot. Treat the result as opaque text,
not an authorization token or a foreign key. Allocate enough space for
twice the byte length of the qualified name and physical key plus 70.
DEREF is a table function: it accepts a literal, a parameter or inline REF,
not a correlated column. History starts at the referenced commit.

Use the returned physical key from POLLY_DIFF to address one row without scanning the table:

```sql
SELECT * FROM POLLY_ROW_AT('docs', :row_key_hex, :commit_id);
SELECT operation, commit_cid FROM POLLY_HISTORY('docs', :row_key_hex, :commit_id, 100);
SELECT node_id, depth FROM POLLY_DESCENDANTS('folders', 'parent_id', 42, :commit_id, 8);
```

History examines up to 1,000 first-parent commits (not changes). Descendants
uses logical IDs, returned as strings, and scans up to 50,000 rows at a
maximum depth of 64. References do not prevent pruning. See the
[snapshot and traversal contract](versioned_rows_and_conversations.md).

## PollyTree branches in SQL

Use the same statements in `polly sql` and through a PostgreSQL connection to
`pollyd`. Branch commands and queries require the `pollytree` engine. The branch
list includes the connection's current branch and each branch's committed head.

```sql
SELECT branch_name, head_commit, is_current FROM POLLY_BRANCHES();
CREATE BRANCH review FROM main;
SELECT target_commit, source_commit, base_commit, conflict_count, changed_keys
FROM POLLY_MERGE_PREVIEW('main', 'review');
```

`CREATE BRANCH` starts at the source branch's current commit. Double-quote names
such as `"feature/report"` in branch commands and pass them as string values to
the preview. The preview takes the target branch first. In the merge, bind
`$1` to its `source_commit` and `$2` to its `target_commit`.

```sql
MERGE BRANCH review INTO main EXPECT SOURCE $1 TARGET $2;
```

Use PostgreSQL driver parameters for `$1` and `$2`, or paste the full
single-quoted commit IDs into the statement in `polly sql`. Both IDs are
required. If either head changes before publication, the merge returns
SQLSTATE `40001`. Run the preview again before retrying. Conflicts return
`23000` and leave both branches intact. A successful merge advances the target
branch and records both distinct commits as parents.

Use `SWITCH BRANCH` to change the branch of the current SQL connection.
Subsequent reads and writes use that branch. Send the switch as a standalone
statement outside a transaction. The example uses PostgreSQL driver parameters for commit IDs.

```sql
CREATE BRANCH review_from_history FROM COMMIT $1;
SWITCH BRANCH review_from_history;
ALTER BRANCH review_from_history RENAME TO review_v2;
ALTER BRANCH review_v2 RESET TO COMMIT $1 EXPECT $2;
SWITCH BRANCH main;
DROP BRANCH review_v2;
```

For `RESET`, bind the destination commit first and the expected current head
second. Use `EXPECT NULL` when the branch has no commits. A stale expected head returns `40001`. Renaming the current branch
moves the SQL connection to its new name. The repository's default branch is
protected from rename and drop. Switch away from the current branch before
dropping it.

```sql
SELECT row_key_hex, table_name, base_row, target_row, source_row,
       target_commit, source_commit
FROM POLLY_MERGE_CONFLICTS('main', 'review');

MERGE BRANCH review INTO main EXPECT SOURCE $1 TARGET $2
  ON CONFLICT USE SOURCE;
```

`ON CONFLICT USE SOURCE` takes the source value for each conflicting key.
`ON CONFLICT USE TARGET` keeps the target value for each conflicting key.
Both merge the nonconflicting changes and check the same two expected heads.

For individual choices use `ON CONFLICT USE PER_KEY $3`. Bind a comma-separated
list such as `ab01:SOURCE,ab02:TARGET` using the full `ROW_KEY_HEX` values
from `POLLY_MERGE_CONFLICTS`. Each key must occur exactly once. The engine
validates the complete set and both heads before publishing one merge commit.

A branch write publishes on commit. An explicit transaction may contain one
branch write and read-only queries. `ROLLBACK` discards the branch change.
Governed repositories require the authenticated repository API for branch writes.

## PollyTree repository operations in SQL

Group changes with `BEGIN` and `COMMIT MESSAGE 'description'` to give their
repository commit a message. `COMMIT` uses the default message. Inspect an
individual commit with `SELECT * FROM POLLY_COMMIT($1)`, which includes the
ordered parent IDs as a JSON array in `parent_cids`.

```sql
AMEND COMMIT EXPECT $1 MESSAGE 'corrected description';
REVERT COMMIT $1 EXPECT $2;
CHERRY PICK COMMIT $1 EXPECT $2;
REBASE BRANCH review ONTO main EXPECT SOURCE $1 TARGET $2;

CREATE TAG release_1 FROM COMMIT $1;
SELECT * FROM POLLY_TAGS();
CREATE BRANCH maintenance FROM TAG release_1;
DROP TAG release_1;
```

`AMEND` replaces the current branch head with a commit that keeps the same
snapshot and parents. `REVERT` and `CHERRY PICK` add a new commit to the
current branch. The second parameter is the expected current head. They
operate on single-parent commits and initial commits. `REBASE` replays a
linear sequence of commits and checks both original heads before publication.
Replay uses the current repository-wide SQL catalog and the data snapshots
stored in commits. Issue schema changes as SQL DDL. A stale head returns `40001`. Conflicts return `23000` without moving a
branch.

Register a database known to Meta or a PollyLink HTTP endpoint as a remote.
`BRANCH` after the remote name selects the peer branch. It defaults to the
local branch name. For an authenticated HTTP remote, pass the token with
`WITH TOKEN $1`. Remote definitions store the endpoint and repository name.

```sql
CREATE REMOTE replica TO DATABASE archive;
CREATE REMOTE origin TO URL 'https://polly.example' REPOSITORY projects;
SELECT * FROM POLLY_REMOTES();
PUSH BRANCH main TO replica;
PULL BRANCH review FROM origin BRANCH main WITH TOKEN $1;
DROP REMOTE origin;
```

Database remotes use fast-forward synchronization and transfer a source
catalog into a fresh destination. They reject incompatible existing
catalogs. PollyLink remotes use the PollyLink sync endpoint and transfer branch history.
To prepare an empty SQL
catalog on a PollyLink peer, query `POLLY_REPOSITORY_CATALOG()` on the source
and pass its `catalog_base64` to `IMPORT REPOSITORY CATALOG $1` on the
destination. Catalog transfer with SQL sequences requires migrating the
sequence state separately.

```sql
SELECT * FROM POLLY_REPOSITORY_STATUS();
CHECKPOINT REPOSITORY FULL;
CHECKPOINT REPOSITORY DATA ONLY;
REFRESH REPOSITORY INDEXES;
REBUILD REPOSITORY INDEXES;
```

Repository-changing commands take effect at commit. Run them in their own
write transaction. Repository governance is enforced by the authenticated
PollyLink API.

## Types and storage behavior

The SQL catalog exposes existing native typed tables in `PUBLIC`. It
preserves `BOOLEAN`, `SMALLINT`, `INTEGER`, `BIGINT`, `CHAR(n)`, and
`VARCHAR(n)` declarations. It also supports `REAL` and `DOUBLE PRECISION`
(`FLOAT`). Native schemas call these `f32` and `f64`. `REAL` rounds to
single precision. Both floating-point types reject NaN and infinities and
can be indexed through native DDL. Character widths count Unicode code points.
`DECIMAL(p,s)` and `NUMERIC(p,s)` store exact fixed-point values. SQL
assignments truncate excess fractional digits toward zero and reject values
outside the declared precision. The CLI keeps the declared scale, including
trailing zeros. Native reads and writes use decimal text with exactly `s`
fractional digits. Native string indexes still sort those values as text.
The `column_sql_fixed_v1` catalog extension stores the type, precision, and
scale. Native YAML DDL declares these columns with `type: string`,
`sql_fixed_kind`, `sql_fixed_precision`, and `sql_fixed_scale`.

For exact numeric columns, `SUM`, `AVG`, `MIN`, and `MAX` use exact
arithmetic and skip `NULL` inputs. `SUM` retains the input scale and can
return more digits than a single stored value. `AVG` adds 16 fractional
digits to the input scale, up to the type limit, and truncates toward zero
at the result scale. Without `GROUP BY`, an empty input produces one row
with `NULL` for these aggregates and zero for `COUNT`.

SQL columns also support `DATE`, `TIME`, and `TIMESTAMP`, including the
`WITH TIME ZONE` variants. They retain their declared precision up to six
fractional digits. Zoned values preserve the supplied numeric offset and
SQL compares them after applying that offset. vsql accepts offsets smaller
than 12 hours in either direction.

Native APIs store SQL date and time values as validated text. Use
`YYYY-MM-DD` for dates, `hh:mm:ss` for times, and a space between date and
time for timestamps. Include the declared number of fractional digits and
append `±hh:mm` for zoned values. Native string indexes order this text
lexicographically. The type and precision are kept in the
`column_sql_temporal_v1` catalog extension. Native YAML DDL uses
`type: string`, `sql_temporal_kind`, and `sql_temporal_precision` to declare
these columns.

SQL pads fixed-width character assignments with spaces. Native writes to
fixed-width columns require the padded value. SQL and native writes both
enforce the stored integer and character bounds. Native integer and string
columns with no width constraint appear as `BIGINT` and unbounded `VARCHAR`.
Native enums, JSON, RFC 3339 datetime columns and Markdown read as character
values, and binary values use hexadecimal strings.

CREATE TABLE requires a primary key. Inside an explicit
transaction the new table is visible to that transaction immediately. COMMIT
publishes the repository-wide table definition together with the selected
branch's data. ROLLBACK discards both. A concurrent catalog change can also
cause a `40001` conflict. SQL index DDL publishes its catalog change together
with the index data on the selected branch. When another branch lacks a complete
index, SQL uses a table scan. Repositories with a pending transactional DDL record require
a PollyDB binary that understands checkpoint journal version 3. Catalogs with
column widths also require support for the `column_widths_v1` extension.

Structural changes are transactional and use the repository-wide catalog.
Rows in existing commits retain their physical layout. An added nullable
column reads as NULL in older rows, and reusing a dropped column name allocates
a new slot. Table `RENAME TO` changes the SQL name and retains the native
catalog name and physical keys. Views keep the columns bound by their original
wildcard projection. Table or column renames and column drops require removing
dependent views first. `DROP COLUMN ... CASCADE` can remove dependent constraints
and ordinary indexes. PollyDB protects primary key columns and columns used
by native capabilities. `SET NOT NULL` checks all branch heads before the change
is published. Historical snapshots still expose the NULL values stored before
that change. The catalog records physical column slots in
`sql_table_layouts_v1`.

`UNIQUE` and foreign keys accept one or more columns. A foreign key must
reference a primary or unique key. It uses the referenced table's primary key
if the referenced column list is omitted. A composite key containing NULL
does not participate in the unique or foreign-key check. SQL foreign-key
actions run before the statement publishes any changes.

PollyDB validates constraints after each SQL write statement and before
publishing native writes. Adding a constraint checks the proposed data and
all other branch heads before publishing the repository-wide catalog change.
Constraint definitions use the `sql_constraints_v1` catalog extension.

`DROP TABLE` removes the table from the repository-wide catalog at commit.
Until then, only the issuing transaction sees the drop. Existing commits
retain their data. Recreating the same table name assigns a fresh storage
identifier, so rows and indexes from older branches stay separate. PollyDB
rejects drops of tables with search sidecars, aggregate projections, or
memory capabilities. Repositories with SQL-created or dropped tables require
support for the `table_storage_ids_v1` or `retired_table_names_v1` catalog
extensions.

`CREATE SCHEMA` and `DROP SCHEMA` participate in the same transactions.
Use qualified names such as `SALES.ITEMS`, or use `SET SCHEMA 'SALES'` to
resolve unqualified names in that schema for the connection. `RESTRICT`
requires an empty schema. `CASCADE` drops its tables and sequences together and fails
if any table has a protected native dependency. `PUBLIC` is the permanent
schema for native tables. The native catalog lists SQL tables in other
schemas under qualified names, with a suffix if a native name is already
in use. SQL schema and table names require the `sql_schemas_v1` and
`sql_table_names_v1` catalog extensions when present.

Views execute their query against the branch snapshot or transaction that reads
them. Unqualified relation names in a view use the schema selected when the
view was created. A view cannot accept host parameters or allocate sequence
values. `DROP TABLE` checks dependent views, and `DROP SCHEMA ... CASCADE`
also removes dependent views in other schemas. View definitions are stored in
the `sql_views_v1` catalog extension and participate in commit and rollback.

`CREATE SEQUENCE`, `ALTER SEQUENCE`, and `DROP SEQUENCE` are transactional.
Sequence definitions and counters are repository-wide. `NEXT VALUE FOR`
returns a `BIGINT`. Values issued by an existing sequence remain consumed on
rollback. Values from a sequence created or altered in the current transaction
become durable with that definition on commit. If a concurrent connection
advances a sequence before its alteration commits, the alteration returns
`40001`. The repository stores sequence definitions in the `sql_sequences_v1`
catalog extension and keeps independent counters in `.pollydb/sequence-counters`.

Autocommitted SQL queries read a pinned branch snapshot through a storage
cursor. The cursor loads the active leaf path and advances as the query asks
for more rows. A simple equality predicate on an indexed i64 column can use
an index cursor when the branch snapshot records that the index covers all its
rows. Queries fall back to a table scan for snapshots without this record.
Rebuilding the index records completeness in the new branch head. For single-table
plans without sorting or grouping, vsql evaluates the predicate and row window as it reads. `OFFSET` counts matching
rows, and `FETCH` stops scanning once enough matches have been emitted.
Prepared parameters work in both clauses. Explicit transactions scan their
working sets so queries see staged writes.

Use `connection.query_cursor(sql)` or `prepared.query_cursor(params)` to
consume a result one row at a time with `cursor.next()`. It returns a row and
a boolean, and reports errors encountered while reading. Exhaust or close a
streaming cursor before running another statement on that connection. A
concurrent statement on the same connection returns `55000`. Exhaustion,
explicit close, and read errors release an autocommit snapshot. Closing a
cursor inside an explicit transaction leaves that transaction open.

Plans that need complete input, such as sorting and grouping, use a buffered
cursor result. The existing `query` and `query_script` methods return
buffered `Result` values. The CLI's `--json` path encodes one row at a time
into a temporary file and prints the complete JSON document after the script
succeeds. The aligned text table uses buffered results.
