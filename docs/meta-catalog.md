# Meta and PostgreSQL catalogs

In its default mode, `pollyd` reads the global Meta registry, a private PollyTree
database under `POLLYTREE_META_DIR` or the platform's PollyTree configuration
directory. PostgreSQL and HTTP share the identities and grants in Meta.
`postgres` is the maintenance database clients connect to. The PostgreSQL
catalogs are built-in, read-only SQL views. The server supplies private
row sources that read Meta, apply session visibility, and expose masked role
passwords. The view definitions select and name the output columns. The
PostgreSQL adapter supplies the wire types.

## Tables and keys

| Table | Columns | Constraints |
| --- | --- | --- |
| `databases` | `id`, `engine`, `location`, `default_branch`, `state`, `created_at`, `pg_oid`, `owner_user_id`, `is_system` | PK `id`, unique `pg_oid`, owner FK to `pollyhub_users.user_id` |
| `database_names` | `id`, `name` | PK and FK `id` to `databases.id` |
| `database_heads`, `database_changes` | Existing branch-head and history columns | Existing PKs and FK on `database_id` |
| `pollyhub_users` | `user_id`, `pg_oid`, `user_name`, `login_enabled`, `is_sysadmin` | PK `user_id`, unique `pg_oid` and `user_name` |
| `pollyhub_passwords` | `user_id`, `scram_verifier` | PK and FK `user_id` |
| `pollyhub_memberships` | `database_id`, `user_id`, `role` | Composite PK and both FKs, role restricted to `reader`, `writer`, `admin` |
| `pollyhub_tokens` | `user_id`, `token_name`, `token_digest` (BYTEA), `expires_at` (TIMESTAMPTZ), `revoked` | Composite PK on user and token name, user FK, unique digest |
| `pollyhub_branch_policies` | `database_id`, `branch_name`, `write_mode` | Composite PK, database FK, mode restricted to `open`, `merge_only`, `read_only` |
| `pollyhub_migrations` | `database_id`, `imported_at` (nullable TIMESTAMPTZ) | PK and FK `database_id` |
| `pollyhub_audit` | `event_id`, `occurred_at_ns`, `user_id`, `actor_name`, `database_id`, `branch_name`, `operation`, `protocol`, `allowed` | PK `event_id`, nullable user and database FKs |

All user FKs target `pollyhub_users.user_id`. All database FKs target
`databases.id`. Audit actor names preserve the identity recorded at the time of
the event. Legacy imports with unknown import times have a null `imported_at`.

Stop the old daemon before starting a new one on the same Meta directory. The
first open of an older Meta upgrades the replaced tables and their rows in one
PollyTree commit. The upgrade preserves database, account, and audit event IDs
and assigns persistent OIDs in each catalog. Existing databases belong to
`polly.system`, a reserved role with login disabled. Authenticated SQL
`CREATE DATABASE` records the creator as owner. PollyHub grants determine
access independently of `datdba`.

## Wire fields

| `pg_catalog.pg_database` | PostgreSQL type | Source |
| --- | --- | --- |
| `oid` | `oid` | Persisted database OID |
| `datname` | `name` | Connection name |
| `datdba` | `oid` | Owner's persisted role OID |
| `encoding` | `int4` | `6` (UTF-8) |
| `datistemplate` | `bool` | `false` |
| `datallowconn` | `bool` | Whether the entry is open |
| `datconnlimit` | `int4` | `-1` (unlimited) |
| `datlocprovider` | `"char"` | `c` (libc-compatible catalog default) |
| `datcollate`, `datctype` | `text` | `C` |
| `daticulocale`, `daticurules` | `text` | `NULL` |
| `datacl` | `aclitem[]` | Explicit PollyHub database grants projected as `CONNECT`; the maintenance database also exposes public `CONNECT` |

`pg_database` lists databases visible to the current session. To resolve an
owner, join `pg_database.datdba` to `pg_roles.oid`. PostgreSQL's `psql`
can list visible databases with `\l` and roles with `\du`. The ACL column
shows PostgreSQL connection rights. The PollyHub grant commands and views
continue to report the application-level reader, writer, and administrator roles.

`pg_catalog.pg_roles` exposes the PostgreSQL column names and types.
`rolname` and `oid` come from the user row. `rolsuper`, `rolcreaterole` and
`rolcreatedb` reflect system administrator status. `rolcanlogin` requires both
an enabled login and a stored password verifier. `rolinherit`,
`rolreplication` and `rolbypassrls` are false, `rolconnlimit` is `-1`,
`rolpassword` is masked, and `rolvaliduntil` and `rolconfig` are typed nulls.
