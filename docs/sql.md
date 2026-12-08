# SQL on PollyDB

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
`pg_catalog.pg_database` lists the databases visible when a session connects.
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
The loopback listener does not verify credentials and runs without TLS.
The `pg_catalog.pg_namespace`, `pg_catalog.pg_class`, and
`pg_catalog.pg_attribute` views expose basic schema, relation, and column
metadata. Embedders can start the listener through `pollypg.serve_pg`.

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

The default PollyTree daemon serves GitHub REST resource paths under
`/repos/pollytree/{repo}`. Repository names come from the hosted directory
names. The root repository uses the name of its directory in single-database mode.
With Meta discovery or explicit named databases, the repository resource uses its PostgreSQL connection name.

| Method | Path under `/repos/pollytree/{repo}` |
| --- | --- |
| GET | Repository resource path |
| GET | `/branches`, `/branches/{branch}` |
| GET | `/commits`, `/commits/{ref}`, `/git/commits/{sha}` |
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

For `pollytree` databases, Meta imports each branch's first-parent commit
history, with commit IDs, author, and message. Asking for history also
imports changes written through native commands. For `file` and `memory`,
Meta records committed SQL write counts by invocation. Rolled-back writes
are omitted. The registry records a memory database's creation and normal
close while the database itself remains process-local.

## Supported SQL statements

### DDL

| Statement | Supported syntax |
| --- | --- |
| `CREATE SCHEMA` | Named schemas |
| `DROP SCHEMA` | Requires `RESTRICT` or `CASCADE`. `PUBLIC` is permanent. |
| `CREATE TABLE` | Column types, `DEFAULT`, `NOT NULL`, `UNIQUE`, `CHECK`, and `REFERENCES` on columns. Supports table-level composite primary, unique, and foreign keys. A primary key is required. |
| `DROP TABLE` | Drop by table name. Protected native dependencies can block the drop. |
| `ALTER TABLE` | `ADD COLUMN`, `DROP COLUMN`, `RENAME COLUMN`, table `RENAME TO`, `ALTER COLUMN SET/DROP NOT NULL`, `ALTER COLUMN SET/DROP DEFAULT`, and `ALTER COLUMN TYPE`. Supports adding `UNIQUE`, `CHECK`, and foreign keys and dropping named constraints. |
| `CREATE VIEW` | `CREATE VIEW name [(column, ...)] AS query` creates a read-only view. Query output labels must be distinct. |
| `DROP VIEW` | Removes a view. `RESTRICT` is the default and `CASCADE` removes dependent views. |
| `CREATE INDEX` | `CREATE INDEX name ON table (column, ...)` creates an ordinary index and backfills the selected branch, including staged rows. A composite index can accelerate a conjunction of integer equalities that binds every key column. |
| `DROP INDEX` | Drop by index name in the current schema, or use a schema-qualified name. PollyDB protects indexes used by native search capabilities. |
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
| `INSERT INTO ... SELECT` | Insert rows from a query in the current transaction. Maps source expressions to target columns by position and supports the source query's filters, ordering and row window. |
| `INSERT ... ON CONFLICT` | Applies to `VALUES` and `SELECT` inserts. Supports `DO NOTHING` and `DO UPDATE SET ...` with an optional `WHERE`. An explicit conflict target names the columns of a primary or unique key. |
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

`SELECT` supports `WHERE`, inner and left/right outer joins with `ON`, derived
tables, aliases, nonrecursive `WITH` expressions, `GROUP BY`, `HAVING`,
`COUNT`, `SUM`, `AVG`, `MIN`, `MAX`, and `ORDER BY`. Ranking functions
`ROW_NUMBER()`, `RANK()`, and `DENSE_RANK()` support `OVER` with
`PARTITION BY` and `ORDER BY`.
Paginate with `OFFSET ... ROWS` and `FETCH FIRST ... ROWS ONLY`. For grouped and
paginated queries against another schema, set it as the current schema with
`SET SCHEMA` so unqualified column names resolve there.

`BEGIN` (or `START TRANSACTION`), `COMMIT`, and `ROLLBACK` apply to SQL DDL and
data changes. Each write outside an explicit transaction commits on its own.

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
