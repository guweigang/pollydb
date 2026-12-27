# PollyHub and PollyDB Studio

Both applications run in the existing `pollydb-local` Workbench project.
They share one vhttpd listener, database catalog, session cookie and transfer proxies.
Signing out ends the shared session. Each application checks the user's
current identity and role on every authenticated request.

| Entry | Application | Responsibilities |
| --- | --- | --- |
| `/`, `/api/*` | PollyHub | Public discovery, signup, dashboard, personal Forks, PR submission and database requests |
| `/admin`, `/admin/api/*` | PollyDB Studio | Administration, schema, storage, review, publishing and approvals |

`main.mjs` dispatches exact path prefixes and keeps the health probe and
internal PR bridge separate. Add application routes and access policies
in `pollyhub.mjs` or `studio.mjs`. `session.mjs` handles authentication.
`workspace.mjs` provides shared SQL, data, review and file operations.
The Hub enforces main read-only access even for signed-in administrators.
Use Studio for direct main writes. Account management, publishing and
database approvals require a system administrator.

`hub-pages.mjs` renders the collaboration pages. `publishing-page.mjs`
renders the Studio publishing and approvals page. The shared workspace
template builds separate clients and includes user and storage management
only in Studio.

Use the header language button to switch between Simplified Chinese (default) and English. The browser remembers this choice for Studio and the demo on the same host. Switching updates labels in place, including inside dialogs. Editor content, selections and undo history stay in the current tab. Only UI labels and known API messages are translated. Run `node examples/studio/locale.mjs` from the repository root to check both locales.

To repeat the browser checks with disposable data, set `CHROME` to a Chromium
executable and `STUDIO_APPS_BROWSER_TEST=examples/studio/apps-browser.cjs`
when running `python3 examples/studio/pr-integration.py`. The test covers
both workspaces, the user list, publishing settings and shared sign-out.

## Meta-managed deployments

Configure a secured pollyd with a dedicated POLLYTREE_META_DIR and a
persistent [studio] state_dir shared with Workbench. A fresh instance can
start with zero business databases. Connect Studio to postgres and open
/admin/instance as the system administrator. Create the first database there.

For local-only repositories, an operator can provision a complete trusted
repository at POLLYTREE_META_DIR/attachments/<name>. Choose **Attach existing**
in Studio or run the following statements on the postgres management database
as a system administrator. Each statement runs outside a transaction.

```sql
ATTACH DATABASE inventory;
DETACH DATABASE inventory;
ATTACH DATABASE inventory;
```

A detached database is hidden from connection catalogs. Reattachment uses
its existing location. Detachment does not evict in-flight jobs or release
background maintenance locks. Stop pollyd before moving any files.

To enroll a legacy local PollyTree repository in place, stop the instance,
back up Meta, the repository, config and Studio state, then use the same
POLLYTREE_META_DIR with the new pollyd. Pick one matching command below.
The optional S3 URI must identify the original dedicated object prefix.
Never assign a shared prefix to separate GC workers.

```sh
pollyd attach inventory /srv/inventory
pollyd attach inventory /srv/inventory s3://example-bucket/inventory
```

Compare the returned OID with the old pg_database row. Remove the migrated
[[databases]] blocks, blob_store.databases and the legacy prefix once all
local repositories have been enrolled. Keep the bucket, credentials,
endpoint, managed_prefix and GC settings. Remove studio.database when
unused by legacy webhooks. Restart pollyd, verify grants, data and object
reads. Configured webhook targets still use database names. Review them
and publication settings after a rename. The daemon rejects top-level TOML database mounts, even when
CLI arguments also specify databases. Offline operators can also use
`pollyd detach inventory` and `pollyd attach inventory`.

Set TEST_META_ATTACH=1 when running examples/studio/pr-integration.py to
exercise adoption, cold BLOB reads, attachment and restart.

## Discovery and account enrollment

Studio lists the databases visible on this listener from
`pg_catalog.pg_database`. With the Studio bridge enabled, pollyd discovers
created and attached repositories through Meta. Check them from
psql with `\l`, then use `\c name`, `\dt` and `\d table`.
The account's current grants determine which databases appear in the
dashboard. Studio lists only those the account can administer.

Use `/admin?db=name` or `/?db=name`. Each editor tab pins a database on
its requests and checks permissions again. The Studio picker opens a new
tab to preserve the current editor and transfers. System administrators
can create a private database with the + button. An explicit inaccessible
database fails closed. Reviews are stored separately for each database.
Configure the pollydb resource against the postgres management database.
Leave STUDIO_POOL_DATABASE unset with this configuration. Studio uses
STUDIO_PG_CLIENT for business connections. The db query parameter selects
the signup and publishing target. Authenticated PollyHub users get Reader
access in the web app to public projects with open registration. Native
clients require database grants. Anonymous reads follow the published tables.

The picker can switch in place when idle. Active transfers keep their tab.
Other open tabs under the same account can show progress. Control tasks
from their originating tab. SQL drafts live in session storage. History
and favorites use browser local storage scoped by account and database.
Avoid sensitive literals on shared computers. Older unscoped drafts are
not automatically imported.

Open /admin/instance as a system administrator for the catalog and grant
matrix. Managed databases can be renamed, archived, recycled and restored.
Recycling preserves the data and reserves the name. Detaching keeps the registered path, OID and grants. New databases can inherit the instance backend
or use local storage. Hybrid databases share instance credentials and can
override cache capacity, automatic GC, interval and quarantine duration.

Backups reside in STUDIO_STATE_DIR/database-backups/<64 lowercase hex digits>.
For export, copy the entire completed directory to secure storage. For import,
place a trusted complete directory there, reload the instance page and
choose a new database name. Backups include historical referenced blobs.
Plan for local disk space. Clones and imports start private with independent
permissions. Back up Meta, grants and Studio collaboration state separately.

Configure each additional PR webhook in pollyd TOML and restart pollyd.
Use a separate secret environment variable per destination. Delivery state
and recent attempts are kept under the private Studio state directory.

```toml
[[studio.webhooks]]
database = "example"
url = "https://hooks.example.org/polly"
secret_env = "EXAMPLE_WEBHOOK_SECRET"
```

File and BLOB control
requests follow the selected database. The fixed Workbench proxy routes
carry the destination in the signed query for other databases. The server
checks the database against its mounts and S3 allowlist. The initial
database retains its existing transfer URLs and upload checkpoints.

On a secured named server set `databases = "*"` in `[s3_api]` to include
the listener's explicit and managed databases. An explicit array limits
this further. The Studio service account needs the relevant grants.
For hybrid storage, set `managed_prefix = "managed"` in `[blob_store]`.
Choose a dedicated namespace in the same bucket. New hybrid databases
use `managed/<immutable Meta ID>/`, each with its own cache limit,
migration checkpoint, quarantine and GC journal. The configured limit is
per prefix. Preserve these settings and the database mount records on
restart. With no managed prefix, new databases use local storage.

The system administrator opens Storage in the selected Studio tab.
The panel and action confirmations identify the database. Explicit mounts
sharing a legacy prefix still share that prefix's cache and GC.
To test both storage modes run `python3 examples/studio/pr-integration.py`
with and without `TEST_MINIO=/path/to/minio`. The optional MinIO test
uses a disposable data directory and requires curl with SigV4 support.

Run `make studio-pg` from the repository root with V and libpq installed.
Set `STUDIO_PG_CLIENT` to the absolute path of `build/studio-pg` for the
Workbench runtime. It uses the local postgres management passfile entry,
opens a libpq session per transaction and exchanges queries over pipes.
No additional network listener is needed.

Open `/` or
`/explore` without signing in. In the system administrator's account menu
open **Publishing & signup** (`/admin/community`). New and existing
databases default to private with signup by approval. Set
`STUDIO_PUBLICATION_DIR` to the absolute `publications` subdirectory of
the associated PollyDB Meta root. Keep it private to the two services.
Back up this directory alongside Meta and the Studio state directory.

Publish a project at `/{namespace}/{database}` by selecting Public and
choosing all tables or a selection. All tables automatically includes future tables. The namespace is a display label and does not change
ownership. Studio matches both the configured database name and OID and
checks each selected table's name, columns and primary key on every read. In selected mode, re-select
a table after a schema change. Anonymous users can read the selected
current main data and schema in pages of 25 rows. Text previews are limited
to 2,000 characters per cell. BLOB cells show length only. History
(messages and authors, up to 100 commits) and PR summaries (titles,
authors and status) have separate switches. Anonymous SQL, file access,
branch access and PR discussions are excluded. The daemon exposes only
published metadata on unauthenticated GET /repos/pollytree/{database}.
Switch back to private to stop new public reads.

Use `/signup` to choose a username and password. Approved applicants
sign in at `/login` within seven days of approval. The first successful
Studio login provisions the PollyDB account and grants Reader access.
Pending applications store a salted password verifier. Rejection and
provisioning discard it. Expired verifiers are discarded on the next
enrollment operation. Existing receipt links and invitations still use
their original activation links. Open signup creates the account and signs the user in at
submission. It requires a public project. Activation grants **Reader on the
entire database**, even on tables hidden from anonymous users. Review
that scope before enabling signup. Making a project private does not revoke
existing accounts or administrator-issued invitations. Use Users to remove
grants or disable accounts. Fork and PR switches control new Studio forks
and submissions, including the PR API. Existing branches remain intact.

The listener remains loopback-only. Anonymous access here means no login
on the local service. This configuration does not expose a public Internet
endpoint. The collaboration homepage is `/`. Signed-out visitors see public databases and signed-in users see their personal dashboard.
Run `python3 examples/studio/pr-integration.py` for the disposable
publication, enrollment and collaboration tests.

## Database requests

Signed-in contributors can request a new database on the dashboard.
Only the system administrator can approve or reject requests under
`/admin/community`. Approval creates an independent PollyTree database
and grants its applicant Admin on that database only. Select the new name in the dashboard, Studio or a PostgreSQL client. The named daemon needs the Studio bridge, an available postgres
management connection and persistent Studio state. Back up the Meta registry and the
`database-requests` directory together.
A grant failure after creation is flagged for manual review. A failed or
repeated create never grants permissions on an existing database.

## Personal dashboard

Contributor sign-in at `/login` opens `/`. The account menu
also opens it in a new tab. Create or reopen your Fork, inspect its last
eight commits, compare it with main, and filter your PRs by status.
The comparison uses the same 48-commit graph as Studio. Incomplete
history can leave counts unavailable. Forks use the existing identity-bound
branches in this database. The display name `username / database` does
not change branch IDs, permissions, or transfer and staging keys.
Use `/?fork=mine&view=graph` or `/?fork=mine&view=history`
for direct access. PR links select only requests visible to the current user.

## Collaborative Studio

Studio uses one loopback HTTP listener on port 19874 by default. Open
`/?view=data` to inspect the shared `main` branch or work on your own fork.
Open `/admin` to review applications, inspect table differences, select
a conflict policy, and merge. Both entries use existing PollyDB accounts.

Configure the `pollydb` PostgreSQL resource for the initial database. Use a
PollyDB database administrator as the server-side service account. Grant
guest accounts the database's READER role so their direct PostgreSQL
connections also remain read-only. Grant reviewers ADMIN explicitly.
In the admin workspace, administrators can edit main directly and merge
approved requests. Guest sessions can edit only their own fork. For the
same admin-only main policy on direct connections set `POLLYD_ADMIN_BRANCH=main`
in the authenticated pollyd service environment. Existing stricter branch
policies still apply. Set these in the vhttpd process environment:

| Variable | Value |
| --- | --- |
| `STUDIO_AUTH_DATABASE` | Optional legacy database name for default ordering and unscoped review state. |
| `STUDIO_LEGACY_OID` | Pin the original unscoped PR journal to its numeric database OID across renames. Overrides name matching. |
| `STUDIO_LOCAL_SYSADMIN` | Optional local bootstrap account for legacy databases without explicit grants. Requires a valid password and live superuser status on every session check. Leave unset for grant-only access. |
| `STUDIO_GRANT_DATABASE` | Registry name for the same database if its connection alias differs. Defaults to `STUDIO_AUTH_DATABASE`. Verify both names refer to the same data directory. |
| `STUDIO_DB_USER` | Name of the configured service account. Studio protects this account from changes in the user list. |
| `STUDIO_MANAGEMENT_PASSFILE` | Absolute path to the environment's private libpq credential file. Include entries covering the management, Hub and business databases served by this account. |
| `STUDIO_AUTH_PGHOST` | PostgreSQL host used by login, account management and the direct SQL bridge. Match `resources.db.pollydb.host`. Defaults to loopback for local development. |
| `STUDIO_AUTH_PGPORT` | Same local PostgreSQL port as the resource |
| `STUDIO_PSQL` | Absolute path to `psql`, or omit if it is on PATH |
| `STUDIO_STATE_DIR` | Private, persistent absolute directory for sessions and merge requests |

For example:

```toml
[resources.db.pollydb]
kind = "pgsql"
host = "127.0.0.1"
port = 15474
username = "studio_admin"
database = "postgres"
pool_size = 3
options = {socket = "/tmp/pollydb-studio.sock", pool_name = "studio"}
```

Start vhttpd through `scripts/with_studio_pool.sh` to pass the credential
file to the native PostgreSQL resources as `PGPASSFILE`. Keep the service
username and port aligned with the resource. Use the same file for libpq
clients and include a database wildcard for the service account when it
must access all Meta-managed databases. Use a state directory owned by the Studio process and excluded from source
control and deployment bundles. Keep it across restarts. Login delegates
password validation to the local PollyDB server through `psql`. Studio
stores opaque 30-minute sessions and checks the database role and active
account on each application request. The listener remains loopback-only.

Each guest gets one named server-side fork, created only on request from
`main`. Submitting a merge request records the current commit. Further
edits to the fork require a new submission. Reviewers must refresh if either
head changes. For conflicts, choose whether conflicting rows should use
`main` or the submitted version. Non-conflicting changes are still merged.

The previous 19876 listener and anonymous playground sessions are retired.
Existing playground content is left in its original database. Choose which
database should be shared and grant access to it explicitly before deploying.
Configure the existing `studio` S3 endpoint for file operations on this database.

## Merge request review

Open `/?fork=mine#review` with an existing fork, or select **Submit merge request**
on your branch. Only committed changes are compared. Enter a short title and
an optional description after reviewing the tables. The submitted source and
the current main head must still match the preview.

Open `/admin#review` on main. Select a pending request to review or use
**Compare branch** for a read-only comparison. Both sides show changes from
their common ancestor, not a prediction of the merged table. The table counts
use `POLLY_DIFF`. Details show 40 changes per page. Tables without primary
keys or with more than 2,000 rows in either snapshot show row keys and
operations only. Use the + beside a field or row key to start a discussion. Both
participants can reply, resolve and reopen threads. The activity panel records
the author, revision, decisions and timestamps. Discussion records are stored
under STUDIO_STATE_DIR outside database tables.

An author may withdraw a pending request or resubmit after changes are
requested. A new commit supersedes the prior request. Its discussion and
original comparison remain available in the history selector. Administrators
can request changes or reject with notes. To approve, select main or source
for every conflicting key. Approval records those choices against both heads.
Merge is a separate action. A moved main head requires fresh approval.
Rejected and withdrawn requests may be resubmitted from Current branch.
The server checks request versions and rejects competing updates.
Run `node examples/studio/reviews.mjs` to test review logic without live writes.

## User management

On `/admin`, open the account menu beside the logo and select **Users**.
Only the verified `STUDIO_LOCAL_SYSADMIN` account can open this panel.
Studio lists roles and grants on the business connection. Account creation,
password resets, grants and revocations use a separate authenticated
`postgres` connection on the configured private PostgreSQL endpoint
through psql 16 or later.
Use the same `STUDIO_DB_USER` as the Workbench resource, with system
administrator rights. Database admins and guest sessions cannot call this API.

In secured named mode, pollyd provides the management endpoint only to system
administrators. Do not mount a business database named `postgres` for this
deployment. Store the libpq password file outside the application bundle
with owner-only permissions (0600). For example,
`db.internal:15474:*:studio_admin:<service password>` covers the management
and dynamic business connections for that service account. Set
`STUDIO_MANAGEMENT_PASSFILE` to its absolute path.

Create a login with a 12–1024 byte password. Click **No access** on its row
to assign Reader, Writer or Database admin on this database. Choose **No access**
again to revoke its database grant. Readers and writers use the guest entry.
Writers can also write via direct PostgreSQL connections, subject to branch
policy. Database admins can access both entries. This panel never grants
system-wide administration.

The account list includes disabled users. Filter by Enabled or Disabled.
Disabling blocks new logins across databases and invalidates Studio sessions
on this instance. Re-enabling restores login with the existing grants.

Password resets apply across databases. Changes to passwords or roles through
this panel invalidate the affected account's Studio sessions on this instance.
System administrators and the configured service user are protected. Rotate
service credentials in the environment's password file and recycle existing
database connections after rotation.

### Workbench production environment

Set the application's `STUDIO_SETTINGS_FILE` variable to the absolute path
of a private JSON file whose `STUDIO_*` values are strings. This supplies
configuration to the vjsx app when Workbench starts it directly. Bind the
`transfer` credential to the target environment's PollyDB object service
credential group. Start the separate events process with the matching
settings in its environment. The native database resource uses the
runtime account's libpq credential source.

Create or update the Workbench HTTPS gateway for the production hostname and
route it to the Studio business listener with the original Host header.
Use the gateway's environment credential binding for the DNS provider if
using DNS-01. Keep the business listener, pollyd management endpoints, object
service and event upstream on loopback or the private network. Configure
`STUDIO_PUBLIC_ORIGIN` as the exact HTTPS origin accepted by Studio. Browser
writes and events use that origin, and sessions set the Secure cookie flag
there. The pollyd callbacks use the direct loopback listener.

In the target's vhttpd configuration bind `resources.db.pollydb` to the pollyd
PostgreSQL endpoint and `resources.db.pollyhub-internal` to the same endpoint
with database `pollyhub_internal`. Match the host, port and account in
`STUDIO_AUTH_PGHOST`, `STUDIO_AUTH_PGPORT` and `STUDIO_DB_USER` for the
login and maintenance clients. Provision `STUDIO_MANAGEMENT_PASSFILE` on
the target with mode 0600. Store DNS and service secrets in the target
environment, outside the application release artifact.

Set `STUDIO_S3_ORIGIN` to the internal pollyd object endpoint. Native Proxy
and Studio's control requests use this single origin, including its authority
for signing. Provision the matching `STUDIO_S3_ACCESS_KEY_ID` and
`STUDIO_S3_STUDIO_KEY` in the service environment. A separate Demo uses
`STUDIO_DEMO_S3_ORIGIN`, `STUDIO_DEMO_S3_ACCESS_KEY_ID` and
`STUDIO_S3_GUEST_KEY`. Configure any pollyd-to-S3 backend credentials in
pollyd's own target environment.

Set `STUDIO_EVENTS_ORIGIN` for the SSE Proxy and
`STUDIO_EVENTS_BIND_HOST` / `STUDIO_EVENTS_BIND_PORT` for the events process
when its bind address differs from the local default.
Set `STUDIO_PUBLIC_PG_HOST` and `STUDIO_PUBLIC_PG_PORT`, and
`STUDIO_PUBLIC_REPO_ORIGIN` for the endpoints clients can actually reach.
With `STUDIO_PUBLIC_ORIGIN` set, unconfigured direct endpoints are omitted
from the connection guide. The guide and share links contain no credentials.
Run `node examples/studio/users.mjs` for mock tests. Run
`node examples/studio/users-integration.mjs` with the built CLI and daemon
to exercise a temporary named database, including the password lifecycle,
grant changes and management access checks.

## Local development

Run `GET /api/health` to check the Studio listener. Use `/?view=data` or
`/admin` for authenticated browser and API requests. The table browser
reads the selected branch and uses server-side sorting and pagination.
Historical snapshots remain read-only.

Prepare the locked frontend dependencies from the repository root with Node.js and npm:

```sh
node examples/studio/prepare-dependencies.mjs
```

In Workbench, **Build and preview** runs the Studio build from the project configuration.
**Preview only** uses the existing vendor modules. To build from the repository root:

```sh
node pollydb-studio/.desktop-build-frontend.mjs
```

The build calls the native esbuild executable and writes the browser vendor modules.
The deployed Studio continues to use the vjsx engine declared in its component configuration.

## SQL Console

Open `/admin?sql` or `/?sql` and sign in. Both consoles run one SELECT on
the selected live branch. The guest entry is limited to main and the signed-in
user's fork. The admin entry requires an ADMIN grant. Historical snapshots
remain read-only and do not expose this console. The server checks the session,
current grants and branch before executing a query in a read-only transaction.
Queries use the Studio service connection, so the console restricts sources
to the current database's user tables and allows only selected SQL functions.
System catalogs, branch/history functions, AS OF, writes, multiple statements,
comments and unsupported SQL syntax are rejected. Use unique result aliases.
The input limit is 16,000 characters. Results show at most 200 rows and the
dbx transaction timeout is 12 seconds. A SQL NULL appears as an empty string.

The editor uses CodeMirror 6 with the PostgreSQL dialect and
sql-formatter. Typing or Ctrl+Space shows keywords and catalog entries.
Tab accepts a suggestion. Shift+Alt+F formats the whole query as one
undoable edit without running it. The editor keeps custom SQL across table
changes and refreshes catalog completions when the branch changes.

The bundle includes dependency licenses and runs offline. To rebuild from
the repository root and run the browser check against the seeded local instance:

```sh
mkdir -p build/sqlvendor
cp examples/studio/sql-editor/package*.json build/sqlvendor/
npm ci --prefix "$PWD/build/sqlvendor" --ignore-scripts
node examples/studio/sql-editor/bundle.mjs
# After updating the Workbench installation
CHROME=/path/to/chromium PORT=19874 node examples/studio/sql-editor/browser.cjs
```

For a fresh scratch database, run examples/studio/sample.sql from the
repository once using psql. This creates products, customers and orders.
Run the sample-backed smoke test from the repository with Node 18+:

```sh
node examples/studio/smoke.mjs
```

GET /api/health checks current_database(). GET /api/catalog returns the
connected database and column metadata. GET /api/rows accepts schema, table,
offset, size (10, 25, 50), sort (zero-based field index) and dir (asc/desc).
POST /api/sql accepts JSON with a sql string and requires X-Studio: query.

## Editing and versions

Use a pollyd build with the db.pg repeatable-read BEGIN compatibility in
pollypg/server.v. The app leases one dbx transaction session per request.
It closes the empty initial SQL transaction, switches the physical connection
to the requested branch, starts a fresh snapshot and verifies the active branch.
Every table, console and history request selects its own branch.

Create a branch from the current head with ＋ 分支. Insert, edit or delete a
single row and supply a commit message, or stage it for a batch. Each
confirmed batch creates one repository commit. The editor uses catalog primary keys, keeps them immutable
on updates, binds field values, and rejects stale branch heads. Recheck History
before retrying a timed-out write. The SQL Console stays SELECT-only.

History shows up to 100 first-parent commits. Diff selects a changed table,
file list or schema. Row details use AS OF COMMIT and require a compatible
current schema. Tables over 2,000 rows or without primary keys show row keys
and operations. File comparison uses metadata for up to 2,000 files per snapshot.

Studio records the repository-wide catalog before and after each schema edit
in the DDL transaction. Back up STUDIO_STATE_DIR/schema-* alongside the database.
The commit message references the record by digest. Uncommitted records do
not appear in history. Single edits preserve rename information. Within a
first-parent range Studio compares the first recorded before-image to the
last recorded after-image. Two recorded branch tips can also be compared.
Earlier commits, external DDL, and missing records have no guaranteed historical
catalog. Studio cannot reconstruct those definitions from current pg_catalog.
Run node examples/studio/schema-integration.mjs with build/polly, build/pollyd,
build/studio-pg and psql to test with temporary data.
In Graph, pick Base and Compare to highlight unique commits (+ on Compare,
− on Base). Swap reverses the comparison without switching the active branch.
Table diff opens the current table at the two selected tips. Guests only see
main and their own fork. Counts are hidden when ancestry is incomplete.

Graph imports up to 48 reachable commits from the current and other branch
heads into Gitgraph.js. Gitgraph owns branch layout, paths and merge nodes.
Studio supplies a child-before-parent git2json history, displays all branch
labels alongside HEAD, and links to snapshots and first-parent Diff.
The diagram supports ordinary commits and two-parent merges. The bundled
MIT-licensed browser distribution needs no CDN. To rebuild and test it:

```sh
npm install --prefix "$PWD/build/graphvendor" --ignore-scripts --save-exact @gitgraph/js@1.4.0 @gitgraph/core@1.5.0
node examples/studio/bundle-graph.mjs
node examples/studio/graph.mjs
```

Merge targets the current branch. Preview checks the common base and
conflicts across the database. The table shortcut compares the source
against the base, not the final merged state. Choose SOURCE or TARGET for
all conflicting keys. Nonconflicting changes are combined. Both heads must
still match when confirming. History offers Revert on single-parent commits.
Revert records a new commit on the current branch across all affected tables.
No branch reset or deletion is performed.

The optional integration test below creates and retains a new sample branch.
Run against a disposable local sample instance.

```sh
node examples/studio/versions.mjs studio-test-$(date +%s)
```

Run the merge suite against an isolated Workbench preview with the sample
data. It creates three branches and leaves them for inspection.

```sh
STUDIO_PORT=19875 node examples/studio/merge.mjs
```

## Schema designer and staging

Use 管理 to create a schema, or ＋ 建表 to design a table. Set primary
key(s), required fields, types and text lengths. The structure tab also
supports adding, renaming and dropping columns and renaming the table.
Drop operations require the exact object name. Dropping a schema uses
RESTRICT. The designer supports lowercase ASCII identifiers up to 63
characters. Both preview and server use schema.mjs to build the SQL.
DDL executes separately and affects all branches. Review drafts on
other branches before applying DDL. Revert handles row changes only.

Select rows on one page to update chosen fields or stage deletions.
Single-row changes can also be staged. The grid shows committed data
and highlights pending rows. 暂存区 displays original and proposed
values, supports individual removal and discarding the entire batch,
and accepts a single message. The current tab's sessionStorage holds
up to 50 operations per database and branch, including changed data.
A reload retains drafts, closing the tab normally clears them.
The server checks the expected branch head, runs all edits sequentially
in one transaction and issues COMMIT MESSAGE once. After a stale head,
review and restage against the latest rows. After any ambiguous network
failure check History before retrying.

Only on a disposable Studio preview listening on port 19875, run
`node examples/studio/staging.mjs`. The test modifies the shared
catalog and inserts a sample customer. It covers SQL preview validation,
schema/table lifecycle, atomic cross-table writes, rollback and stale heads.

## Indexes, filtering and file transfer

The 索引 tab lists ordered columns via pg_catalog. Create ordinary single
or composite indexes in column order. Schema changes are shared and the
new index is backfilled on the selected branch. To drop an ordinary index,
confirm its exact name. Primary and unique indexes are protected.

高级筛选 combines up to 10 rules using AND or OR. Values are parameters,
column names come from the selected table, and text containment and prefix
use literal POSITION. POST /api/rows uses the same paging and sorting query
parameters as GET and accepts a JSON body like the following, with
X-Studio: query. GET still lists unfiltered rows.

```json
{"filter":{"mode":"AND","rules":[{"column":"name","op":"contains","value":"耳机"},{"column":"price","op":">=","value":"1000"}]}}
```

导出 downloads all matching rows, the current page, or the checked rows.
It uses committed values and preserves sort order. The browser assembles
all pages in memory and cancels if the observed branch head changes.
JSON uses strings and null to preserve database values. CSV is UTF-8 with
a BOM. Unquoted \N represents NULL. CSV exports quote text and prefix
formula-like values and leading apostrophes with an apostrophe. The
Studio importer reverses that escape for quoted fields. Prefer JSON for
lossless exchange with other programs.

导入 accepts UTF-8 CSV with exact column headers or a JSON array of flat
objects, up to 2 MiB. Use strings for large integers and precise decimals.
Select the first data row for each batch. The preview stages at most the
remaining capacity of the 50-row draft. Only inserts are supported. Existing
keys are checked by the database at commit time. Errors roll back the batch.

Run `node examples/studio/transfer.mjs` locally for file format checks.
Run `node examples/studio/index-filter.mjs` only on a disposable preview
on port 19875 with the original products sample. It creates and drops an
ordinary index and verifies protected primary keys and filtering.

## Guest documents and snapshots

Guest users can inspect table history and snapshots from main or their own
fork. Create a fork before editing rows or files. The Markdown and JSON
editors and the Node Explorer can be used on shared data when the database
has the relevant tables and indexes.

The old anonymous visitor fixtures in `examples/studio` apply to the retired
playground setup.

## Node Explorer

Build pollyd with the node SQL functions in pollysql/nodes.v for both pools.
On a fresh playground, apply examples/studio/nodes.sql once after documents.sql.
The script adds shipments and a fourth Markdown note in two commits. Existing
visitor branches retain their own contents. Use a new session for these examples.

- /studio?nodes=markdown opens docs.body. MARKDOWN_VALUES returns distinct
  matches in document order. MARKDOWN_METRIC returns counts.
- /studio?nodes=json opens shipments.payload. POLLY_JSON_NODE accepts dotted
  object keys and zero-based array indices such as items.0.sku. An empty path
  returns the root. Values are JSON text, including literal null. Missing paths
  and invalid input give SQL NULL. The picker samples five rows, up to 80 paths.
- Pick delivery.status and compare with the previous commit to see order 101.
  History snapshots can also open Node Explorer. Diff compares by primary key
  across at most 1,000 rows per side. Normal queries display up to 100 rows.
  Filters are parameterized substring searches over serialized results, or exact
  counts. The JSON demo uses VARCHAR and does not require a JSON path index.

Run node examples/studio/nodes.mjs against the local guest listener for an
integration test. The test allocates and removes its own visitor branch.

## File Explorer

Use the sidebar 文件库 or /studio?files on the guest listener. The vjsx server
signs loopback S3 calls using SigV4. Never put these secrets in app.json, the
component, client code, or a browser URL. Start each authenticated pollyd
with its existing meta directory, HTTP and PG ports, and database mount.
Add this section to the guest daemon configuration (docs/pollytree_s3_api.md).

```toml
[s3_api]
addr = "127.0.0.1:19276"
region = "us-east-1"
access_key_id = "studio-playground"
secret_env = "STUDIO_S3_GUEST_KEY"
user = "playground"
databases = ["playground"]
```

For the management daemon use port 19274, access_key_id studio-studio,
secret_env STUDIO_S3_STUDIO_KEY and database studio. Use a PollyHub user
authorized for that database. Supply a different random secret to each
daemon and both secrets to the Workbench vhttpd process environment.
Set the shared `STUDIO_S3_ORIGIN` for both the Proxy and Studio.
The proxy replaces Host with the configured upstream for SigV4. Upgrade
pollyd and the Studio component together. Reload old browser tabs before
resuming saved tasks.

Each explicit file publication, deletion or restore creates its own commit.
Commit or discard staged rows first. File listing and reads use immutable
commit paths. Guests can only access snapshots from their session history.
Single-object writes and multipart initiation check the current head. Final
writes use If-None-Match or If-Match on the key, so unrelated commits do not
block a resumed upload.
The lazily loaded SVAR React Filemanager uses a local React root, Chinese
locale and bundled Lucide icons. Its list and cards display one storage
page at a time. Search and sorting apply to that page. Select one file for
version actions, or double-click to open. Prefixes are virtual folders,
so navigation loads a new page and there is no client-only rename, move
or copy. Upload and resume continue to use the Studio multipart protocol.

Latest UTF-8 .md, .markdown and .json files up to 256 KiB can be edited
with the shared editor. 提交文件 creates a separate commit, checking the
branch head and ETag. Snapshots and historical versions remain read-only.
Rebuild the file manager after the editor build installs esbuild:

```sh
mkdir -p build/filesvendor
cp examples/studio/file-manager/package*.json build/filesvendor/
npm ci --prefix "$PWD/build/filesvendor" --ignore-scripts
node examples/studio/file-manager/bundle.mjs
```

Run `CHROME=/path/to/chromium PORT=19876 node examples/studio/documents.cjs`
against a seeded local visitor demo to verify both editors, staging, file
history, file commits and snapshot isolation on a new temporary branch.

The Studio UI opens previews up to 1 MiB, renders UTF-8 up to 256 KiB,
and uses line diffs for up to 1,800 lines combined. Larger text is displayed
side by side where possible. Raster images are previewed with blob URLs.
Do not upload sensitive files. Reset removes the branch, not retained blobs.

File history compares ETag and modification time across up to 100 recent
first-parent commits in pages. Identical rewrites in one second may coalesce.
Use 按路径查历史 for deleted files. Folder names are derived from key prefixes.
Paths with spaces use a local prefix scan to account for vjsx URL encoding.
For such names an exact lookup is limited to 1,000 matching prefix entries.

After nodes.sql, optionally run node examples/studio/seed-files.mjs once with
the guest S3 environment to create sample files on playground main.
Run node examples/studio/files.mjs to exercise two disposable visitor branches.

### Large uploads and resume

Use 文件库 → 上传文件 or 替换. Uppy Core and Dashboard load from the
local vhttpd listener when the dialog opens. Drag or select multiple files
for one target directory (empty means root). A single file can specify a
full key. Replacement and resumption always target one fixed key.
The PollyDB uploader uses p-queue with three request slots per dialog.
The Studio and guest component engines each use three vjsx threads.
After 上传, close the dashboard. Completed uploads appear in 文件库 with
a Commit 提交 button per file. Only that action publishes the object. The
checkpoint survives a reload, so completed uploads need no file re-selection.
Retry targets failed transfers. Pause waits for the current request.
Use 取消任务 to remove the checkpoint and abort the pending upload.

To rebuild after installing esbuild per the editor instructions:

```sh
mkdir -p build/uploadvendor
cp examples/studio/uploads/package*.json build/uploadvendor/
npm ci --prefix "$PWD/build/uploadvendor" --ignore-scripts
node examples/studio/uploads/bundle.mjs
# After updating the Workbench installation, with a free local guest slot
CHROME=/path/to/chromium PORT=19876 node examples/studio/uploads/browser.cjs
```

All dashboard transfers use native pollyd S3
multipart uploads in 5 MiB slices (last part may be shorter), up to 5 GiB.
The upload routes match PUT /studio/_parts and PUT /playground/_parts
respectively to their native vhttpd proxy engines, before the VJSX catch-all.
Allow binary requests of at least 5 MiB. POST /api/files takes at most
128 KiB of control JSON. The previous base64 put and part operations are
disabled. The dashboard, BLOB fields, inline edits and restores share this
binary upload path.

For each part, signPart validates the session proof, branch, destination
and part number, then returns a same-origin path and SigV4 headers. The
signature covers the expected byte count and SHA-256. The browser sends
the Blob with PUT and records the ETag. No signing secret, guest branch
or filename appears in the PUT URL. Keep authorization headers out of logs.
ListParts, completion, abort and database commits stay on the control path.
A secure browser context (HTTPS or loopback) is required for Web Crypto.
The browser hashes the file one slice at a time and sends slices sequentially.
The progress indicator distinguishes hashing, sending, confirmation and readiness for publication.
Pause stops after the current request. File publication requires Commit.
BLOB completion only seals the data until the row is committed.

The local checkpoint stores the path, session reference, part hashes and
receipts, never the file content. Management checkpoints use localStorage
per database and branch. Guest checkpoints use sessionStorage in the same
tab and expire with the guest branch. On reload, choose 继续上传 and select
the original file. All SHA-256 hashes must match before any part is sent.
Studio checks ListParts and skips confirmed parts with matching sizes and
ETags. An unacknowledged part can be sent again under the same part number.
A lost completion response can be retried with the same manifest.

Use 取消任务 to abort and remove the checkpoint. pollyd expires open sessions
after 24 hours by default. Guest sessions are shorter (4 hours). Changing
branches or opening a read-only snapshot does not move unfinished uploads.
### Downloads and transfer center

Open 传输中心 beside the table refresh control. Uploads can be resumed
from their original field or file destination. Close the center to return
to the current Uppy dashboard. A completed BLOB upload still needs a row
commit. File publication has its own Commit action.

The browser requests download metadata from /api/files or /api/blob. Only
the authorized version is signed. GET and HEAD use the native vhttpd proxy
on /studio/_download or /playground/_download. The two listener routes must
precede the VJSX catch-all. Preserve query strings, Range and If-Range. Do
not log signed URLs. Links expire in five minutes and act as bearer grants
until then. The worker renews them during transfer.

The dedicated worker writes 4 MiB ranges to the origin private file system
(OPFS), checking commit, ETag, Content-Range and byte count. Close the panel
to continue in the background. Reload the same tab and select 继续下载 to
resume from the stored length. The tab keeps task metadata and never saves
signed URLs. Completed tasks support 另存为. Remove tasks to release local
space. On a later visit Studio sweeps abandoned temporary files older than
a day. Browser storage quota applies. 浏览器下载 delegates saving and progress
to the browser when OPFS is unavailable or space is insufficient.

Regression tests: node examples/studio/download.mjs on a guest listener,
and CHROME=/path/to/chromium PORT=19875 node examples/studio/download-browser.cjs
on the isolated preview after the BLOB browser test creates an 11 MiB row.

Run node examples/studio/multipart.mjs with both local services running. It
uses disposable visitor branches and checks content hashes, partial uploads,
isolation, completion replay, replacement, cancellation and ranged reads.

### Data grid

The table data tab uses Tabulator 6.3.1 (editing, resizing, frozen columns,
range selection and clipboard) and Papa Parse 5.5.3 (quoted TSV). Both ship
locally with their licenses in grid-vendor.mjs. To regenerate from the repo root:

```sh
mkdir -p build/gridvendor
npm install --prefix "$PWD/build/gridvendor" --ignore-scripts --save-exact tabulator-tables@6.3.1 papaparse@5.5.3
node examples/studio/bundle-grid.mjs
```

Double-click a cell to edit. Enter confirms single-line edits, Shift+Enter
confirms multiline edits and Escape cancels. Drag a range and use Ctrl/Cmd+C.
Paste from the upper left cell with Ctrl/Cmd+V. Paste only updates existing
rows on this page. Keys and snapshots are read-only. A failed validation rejects
the whole paste. The current branch's staging area holds up to 50 rows and
commit remains explicit. Use the row editor for explicit NULL / empty string
choices. Clipboard TSV uses \N for NULL and doubles an initial backslash.
Formula-like text receives a protective apostrophe when copied to a spreadsheet.
Widths and left freeze boundaries are per browser, database and table schema.
Freezing pauses if a narrower viewport would hide all scrollable fields.

Run the isolated browser regression against the local seeded studio database with
`CHROME=/path/to/chromium PORT=19874 node examples/studio/grid.cjs` (Node 22+).
The test stages changes in a fresh profile without publishing them.

## BLOB cells

Build pollyd with SQL BLOB, POLLY_BLOB_SHA256 and POLLY_BLOB_HEX support.
In the visual table designer, add a BLOB column to a table with a primary
key. Click its size in the grid for a verified preview or download. Replace
the file in the full row editor, then stage it or commit it with other fields.
NULL and an empty file are distinct. The original filename and content type
are not stored by BLOB. Use separate columns for durable metadata.

The full row editor shares the file manager's Uppy dashboard, chunking,
progress and retry queue. Reopen the same branch, table, row and field to
resume with the original file. Inserts use one checkpoint per table and
field. Both upload modes accept up to 5 GiB (1,024 parts of 5 MiB).
Use a pollyd build with BIGINT BLOB lengths, range offsets and asynchronous
verification. Above 128 MiB the dashboard polls the same part list until
verification finishes. Keep the original file for resuming after a reload.
The signed multipart completion seals the parts without creating a visible
file or commit. Stage the row to save its ticket and metadata in this tab
or commit directly. The ticket expires with the multipart session. After
expiry select the file again. Closing the row editor without staging discards
the field edit. Only local PollyTree repositories support sealed uploads.
Keep the S3 API configured for both Studio and guest databases. Small previews use the native download route.
The 32 MiB limit applies to in-memory previews, not downloads. Larger
supported media use browser seeking and range requests.
Image, audio and video formats are identified by their signatures. Other
content is displayed as plain text or hex. HTML and SVG are never executed.
The history inspector groups adjacent equal digests in the latest 100 commits
for the same key. CSV/JSON exports contain summaries, not binary backups.

For a local demo database with no blob_assets table, load the sample once
while the guest daemon is stopped. It includes the PollyDB logo, two versions
of release.txt, an empty file and a NULL field.

```sh
node examples/studio/seed-blobs.mjs | build/blob-polly sql build/guest-data
```

Open /studio?blobs in a new guest session. For browser regression tests use
a disposable preview on port 19875 with assets(id INTEGER PRIMARY KEY,
name VARCHAR(120), payload BLOB) and a nonempty first row. The test changes
the first row and commits it.

```sh
CHROME=/path/to/chromium PORT=19875 node examples/studio/blob.cjs
```

## Storage management

Open **Storage** below Files on the management listener. The page reads
`GET /api/storage` every 15 seconds while open and every 3 seconds during active work. It shows local originals,
migration progress by verified block count and bytes, read cache usage,
GC quarantine and recent deletion attempts. Times use the browser's local
time zone. The quarantine date is the earliest possible eligibility,
subject to another reference scan. Both lists page in groups of 25.

The VJSX handler signs a read-only request to `GET /studio/_storage`
using the existing Studio S3 API account. The account needs database admin
permission, or system admin for a shared Blob Store prefix. Guest requests
to the Studio status route return 404. Keep the management listener private.
The management page also accepts same-origin `POST /api/storage` with the
Studio request header. It forwards an allowlisted action using the same
server-side signing account. These operations do not edit TOML.

- **Start migration** queues a copy of local originals for this database.
  It works with automatic migration disabled and leaves originals in place.
  **Pause** stops after the current batch. **Resume** continues at the saved
  checkpoint. Pending requests and pauses survive daemon restarts.
- **Clear cache** asks for confirmation, then removes only content-addressed
  files from the active read cache. Other databases using the same cache may
  need to fetch their data again.
- **Run GC** requires a non-empty dedicated prefix and
  `[blob_store.gc] exclusive_prefix = true`. It can run with scheduling
  disabled. Each confirmed action requests one pass, sharing the automatic
  worker's reference checks, grace period, quarantine and batch limit.
  The last GC outcome is for the current daemon session. Only enable
  exclusive ownership when all databases sharing the prefix are covered
  and no other process or host writes to it.

Local-only databases cannot use these S3 controls.

Migration and local originals refer to the selected repository. Cache usage
covers the configured backend namespace. The first repository of each
configured group stores its quarantine and the last 200 deletion attempts
under the Blob Store job directory. An unconfirmed attempt may have been
interrupted or lost its response. Records pre-dating this version are not
reconstructed. A local-only database has no S3 migration or cache metrics.
See [Blob Store configuration](../docs/pollytree_s3_api.md).

Run `CHROME=/path/to/chromium PORT=19874 node examples/studio/storage.cjs`
to check navigation and live translation on a seeded local preview.

## Pull request API and CLI

See [Studio pull requests](../docs/pull-requests.md) to configure pollyd and use
the CLI for row discussions, reviews, conflict decisions and merges with this
Studio review journal. The same guide covers optional signed webhook delivery.

### PollyHub project pages

Open /owner/database from Explore. Public readers see the configured main
tables and the root README.md. History, fork metadata and PR summaries have
independent publication switches. Publishing fork metadata reveals usernames,
timestamps and counts, never a grant to read a fork. Signed-in readers with
database access may open main and their own fork. Administrators can inspect
other branches. README writes require the current branch head and conditional
object write. Only database administrators can write main. A legacy description
is offered as initial content until README.md exists. Relative attachments use
the signed-in file API. Markdown HTML and external images are disabled.

Fork creation times live in STUDIO_STATE_DIR/forks-* and start with this
version. Old forks show an unknown creation date. Divergence uses both parents
with a 512-node budget. Incomplete ancestry is reported as unknown. Overview
shows up to 100 commits and checks up to 12 recent transitions per table
(48 across the page) for the latest row change. Missing values mean no change
was verified in that window. Signed-in file counts are capped at 1000+.
Run node examples/studio/project.mjs for access and rendering tests.

### Stars, upstream sync, connection guides and sharing

Star records live under STUDIO_STATE_DIR/stars-* and use database and account
OIDs. Only the count is public. The dashboard filters favorites by current
access. Upstream sync uses the authenticated account's fork as the sole target,
checks main and fork heads at merge time and requires an explicit side for
every conflicting key. Review any open PR after syncing its source branch.

Local connection examples default to the login host and port.
`STUDIO_REPO_PORT` selects the local PollyDB HTTP port (19174 by default).
Production uses the public endpoint settings above. Share links retain normal
access checks and encode the selected branch, table, view and page. A commit
link resolves the full ID within the branch's most recent 10,000 first-parent
commits. It shows the commit record, not archived row contents.

### Native scoped transactions (Unix)

Enable `scoped_reads = "true"` and `scoped_writes = "true"` in the options of
the local vhttpd DB resource. Set `STUDIO_SCOPED_READ_SOCKET` and
`STUDIO_SCOPED_WRITE_SOCKET` to its Unix socket path. Its directory must be
owned by the runtime account with mode 0700. vhttpd chooses a pool by
PostgreSQL database name and PollyDB catalog OID. The leased connection
selects the branch before BEGIN and stays with the transaction through commit
or rollback. The gateway rolls back abandoned transactions at their deadline.
A named PollyDB commit sends its message with the final commit operation.

Reads and writes without the corresponding gateway use dedicated PostgreSQL
connections. Cross-database transfer and account commands use their existing
management connections. The maintenance resource stays attached to
`postgres`. Run the launch wrapper with Node.js for the loopback SSE upstream.

### PollyHub namespace routes

User profiles resolve live Meta roles by OID. Disabled accounts do not have a
public page. Group records and optional user profile fields live in the Meta
`namespaces` directory beside `publications`. The built-in `pollytree` group
preserves the existing database URLs. User and group names are checked
case-insensitively at Studio account creation, signup and group creation.
Only system administrators create groups in Studio publishing settings.
The namespace on a publication does not grant database permissions.

- `/<owner>/` shows a personal or group page. A missing trailing slash redirects.
- `/<owner>/<database>` shows the overview. Subpages include `data`, `schema`,
  `commits[/<sha>]`, `branches`, `forks`, `pulls[/<number>]` and `settings`.
- Non-default branches use `?ref=`. Table and page are query parameters.
  Old tab links normalize to these paths in the browser.
- Public activity observes publication visibility, history, PR and fork flags.
  The activity grid samples the latest 100 visible events. Stars are private
  to the account.

### Organization membership and ownership

Visit `/<group>/#members` when signed in. New groups start with their creator
as owner. A system administrator can add the first owner to an existing group.
Only members and the system administrator can see the roster. Roles use login
OIDs and the last active owner cannot be removed or demoted through this UI.

- Members can view the roster.
- Admins can also edit the profile and add or remove ordinary members.
- Owners can also assign roles and transfer a visible database between
  namespaces they control. The system administrator can transfer to another
  active user or registered organization from Studio publishing settings.

Transfers require the full old slug, database OID and publication version.
The publication stores actor, time and former owners for redirects. Old paths
still require access to the current project. SQL ownership, grants, the actual
database name, branches and PRs stay unchanged.

### Independent forks and upstream reviews

On a signed-in project page, choose **Fork database** to copy the upstream
main history, tables and files into a uniquely named private database.
The creating account gets database admin access. Its own main is writable
in Studio. Owners of legacy personal branches with unique commits or open
reviews can preview a one-time migration from their personal dashboard.
Migration retains the source branch and preserves open review numbers and discussions.

**Open upstream PR** copies a snapshot to a dedicated upstream review
branch before showing the table summary. Upstream admins can read this
history even if the dialog is closed. Open cross-database PRs follow the source main. Subsequent commits are
shared automatically while the PR is open. The daemon signals published
main changes through a one-time local ticket. Startup and review requests
also reconcile missed updates. Meta audit writes are excluded.

Each update keeps the PR ID, number and discussion. Source or target
changes invalidate approvals and conflict choices. Comments on changed
rows remain visible as outdated. The previous snapshots remain available
to upstream administrators. Closing or merging stops tracking. A new
preview for the same open pair links back to its PR.

The local Meta remote protocol requires compatible catalogs and does not
migrate sequence state. Use a pollyd build with local sidecar synchronization
for file and SQL BLOB support. A failed copy can leave a private managed
database requiring administrator attention. Check the catalog before retrying.
Run `node examples/studio/database-forks.mjs` with a newly built daemon,
CLI, studio-pg and psql for an isolated end-to-end test.

### Live review and project pages

Build the Workbench server with `make build` or `make prod` in vhttpd.
Both targets verify embedded assets. For the original pollydb-local layout,
run `python3 -B ../../scripts/studio_local_sockets.py` from
`build/pollydb-local` before launching the server. This local preflight
checks the runtime PID and only removes owned, refused Unix sockets at the
four known resource paths. A live listener or unexpected file stops startup.

Run the original Workbench environment via `scripts/with_studio_pool.sh`
with Node.js on PATH. The wrapper starts the loopback notification upstream on
127.0.0.1:19783 with the existing Studio bridge configuration. The native
vhttpd Proxy serves `GET /studio/_events?mode=revision&db=<database>` on port 19874.
The upstream exits with vhttpd. Set the allowed origin and proxy port
together if changing the listener. No npm dependencies are needed at runtime.

Commit notifications and review saves update opaque revision files under
`STUDIO_STATE_DIR/live`. Visible pages check the opaque revision with short
requests every five to six seconds, then use their authenticated endpoints
to read fresh data when the revision changes. Hidden tabs pause checks.
Legacy EventSource clients receive a single revision and reconnect.

A new head preserves the selected table, side and scroll position. An
unfinished note, comment or conflict choice pauses replacement. Viewing
the new version retains draft text and old choices as a read-only reference.
No conflict choice or comment is submitted against another commit implicitly.
Run `node examples/studio/live-review.mjs` with jsdom installed for the
review and browser reconnection tests.


### PollyHub data in PollyDB

For the local Workbench installation, `pollyhub_internal` is a private
PollyDB database owned by `studio_admin`. Its `hub_records` table stores Hub
records such as repository settings, organizations, Fork relationships,
review journals, Issues, subscriptions and notification read state.
PollyDB's Meta catalog continues to manage database identities and grants.

With the Workbench app and its events process stopped, load the same
`STUDIO_*` settings used to launch the app and run
`node scripts/migrate_hub_state.mjs` from the repository root. The migration
checks ownership and grants, copies and compares the records, then writes
the database name and OID to `hub-storage.json` in `STUDIO_STATE_DIR`.
Set `STUDIO_REQUIRE_HUB_DATABASE=1` in the launcher after activation. A missing
marker will then stop Hub requests from using the old files. The old JSON files
are preserved for backup. Restart the Workbench app after activation.


The Workbench environment can bind a `memory` cache resource to the Studio
listener. Set `STUDIO_OVERVIEW_CACHE_SOCKET` to its Unix socket path and use a
current `studio-pg` client. Overview statistics use a five-minute TTL and are
recomputed if the cache is unavailable. Authorization, the branch head, and
the selected schema are checked before reuse.

For Hub reads, bind a native `pgsql` resource to `pollyhub_internal` and point
`STUDIO_HUB_DB_SOCKET` to the resource's DB gateway socket. Limit the socket
directory to the Workbench account. vhttpd 0.9.6 binds DB resources per
listener, so the local environment attaches the private pool to a loopback
listener whose HTTP handler returns 404. Hub record writes use the scoped write gateway when enabled. Login sessions
remain in PollyDB.
