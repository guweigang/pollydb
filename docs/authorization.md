# PollyHub authorization

PostgreSQL uses SCRAM-SHA-256 passwords. HTTP uses bearer tokens. Both credentials
identify the same Meta user. PollyHub applies the same authorization rules to both
protocols using the stable Meta database ID. Meta stores password verifiers and
token hashes. It records the outcome of protected operations with the user,
database, branch, and protocol.

Anonymous GET requests to `/repos/pollytree/{database}` can read public
project metadata. A private repository returns the same 404 response as
a missing repository. A request with an invalid bearer token returns 401,
as does an anonymous request for protected resources such as branch refs.

Connect to the `postgres` management database for account, token, and database
grant statements. Connect to the target PollyTree database for branch policy
statements. Bind credentials as parameters.

```sql
CREATE USER alice WITH PASSWORD $1;
ALTER USER alice WITH PASSWORD $1;
ALTER USER alice NOLOGIN;
ALTER USER alice LOGIN;

GRANT WRITER ON DATABASE projects TO alice;
REVOKE WRITER ON DATABASE projects FROM alice;

GRANT SYSADMIN TO alice;
REVOKE SYSADMIN FROM alice;

CREATE TOKEN ci UNTIL '2027-01-31T00:00:00Z';
REVOKE TOKEN ci;

ALTER BRANCH main SET WRITE_MODE = 'merge_only';

SELECT * FROM POLLY_GRANTS('projects');
SELECT * FROM POLLY_TOKENS();
SELECT * FROM POLLY_AUDIT_LOG('projects', 50);
```

Each database grants one role per user. Granting a role replaces the existing role.
Users with a live database grant can issue and revoke their own HTTP tokens
through that database connection without access to the postgres management
database. See [Studio pull requests](pull-requests.md) for CLI examples.
Users can change their own password and
list their own memberships and token metadata. The token value is returned once.
`NOLOGIN` also disables the account's HTTP tokens. A database administrator can
manage memberships of existing users in that database and read its audit log.
The final system administrator must remain able to log in.

The daemon appends authorization audit events to a local durable queue before
returning a successful response. A worker batches those events into Meta and
replays pending events by ID at startup. Audit queries and instance backups
include events accepted before their snapshot. Keep the `.audit-spool`
directory with the running instance's Meta directory so the daemon can
recover pending events after a restart.

| Operation | READER | WRITER | ADMIN | SYSADMIN |
| --- | --- | --- | --- | --- |
| Connect, query data and history, preview merges | Yes | Yes | Yes | Yes |
| DML, create branches and tags, merge, revert, cherry-pick | | Yes | Yes | Yes |
| DDL, rename or drop branches and tags | | | Yes | Yes |
| Reset, amend, rebase | | | Yes | Yes |
| Configure remotes, push or pull, checkpoint and maintain indexes | | | Yes | Yes |
| Manage database memberships and branch policy, view audit | | | Yes | Yes |
| Create databases and manage global accounts and administrators | | | | Yes |

The default branch mode is `open`. In `merge_only` mode the branch head can move
only through a merge with verified source and target heads. This covers PG writes
and HTTP pushes. `read_only` freezes the head. The modes apply to administrators
as well. Database access is checked on each protected operation. Write privileges
and branch policy are checked again at commit. Bootstrap the first system
administrator locally before opening either protocol to clients.

```sh
pollyd auth-bootstrap admin < password-file
pollyd --pg-port 5432 --http-addr 127.0.0.1:19191
```

Use a password of at least 12 bytes. Token expiration uses RFC 3339. Tokens are
issued by the authenticated user. For test fixtures with a fresh Meta database,
`--trust-local` permits loopback connections before bootstrap. Once accounts
exist, the daemon requires authentication.

For a registered repository with legacy `.pollyhub/governance.json` settings,
run `pollyd auth-import DATABASE`. Imported legacy administrators become
administrators of that database. Imported tokens expire after 30 days. A system
administrator can assign a PostgreSQL password to an imported user. Passwords
and existing Meta branch protections retain their current settings.

A database's HTTP routes use `/repos/pollytree/DATABASE`. PollyLink sync endpoints
are also available under `/repos/pollytree/DATABASE/v1/sync/`. The GitHub-style
`POST /repos/pollytree/DATABASE/merges` takes `base`, `head`, `expected_target`
and `expected_source` and uses the same checked merge as SQL. Put the bearer
token in the `Authorization` header. Place a TLS endpoint in front of HTTP
when serving clients outside the local host.
