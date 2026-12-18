# PollyDB Studio

Use the header language button to switch between Simplified Chinese (default) and English. The browser remembers this choice for Studio and the demo on the same host. Switching updates labels in place, including inside dialogs. Editor content, selections and undo history stay in the current tab. Only UI labels and known API messages are translated. Run `node examples/studio/locale.mjs` from the repository root to check both locales.

Workbench application using vhttpd 0.9.5 and the built-in vjsx node profile.
The database bridge uses setInterval while waiting for async results.
The script profile in this runtime lacks that timer.

In a local Workbench environment, configure a PostgreSQL resources named
`pollydb` and `playground` before installing `app.json`. Keep credentials in the environment.
The local test instance uses loopback port 15474 and database `studio`.
Use a dedicated socket path for each environment.

```toml
[resources.db.pollydb]
kind = "pgsql"
host = "127.0.0.1"
port = 15474
username = "${env.STUDIO_DB_USER}"
password = "${env.STUDIO_DB_PASSWORD}"
database = "studio"
pool_size = 2
options = {socket = "/tmp/pollydb-studio.sock", pool_name = "studio"}
```

## Local development

Open http://127.0.0.1:19874/ in the browser. The application is scoped to
the database of the Workbench resource. The browser lists user tables through
pg_catalog. Sorting and pagination are done on the server. The table browser uses a separate NULL indicator for each field.
In SQL Console, the vhttpd dbx adapter returns strings, including an empty
string for SQL NULL. Give duplicate output columns distinct aliases.

The SQL Console runs one SELECT as a derived table with a 200-row display
limit and a 12-second session timeout. It rejects comments and multiple
statements. Ctrl+Enter or Cmd+Enter runs the current query. The SQL filter
is a convenience for local development, not a database permission boundary.
Keep this listener local and use a restricted database account before sharing.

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

The admin editor uses CodeMirror 6 with the PostgreSQL dialect and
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

History shows up to 100 first-parent commits. Diff compares the selected
table by primary key between commits or branch heads using AS OF COMMIT.
Both versions must fit the current schema and have at most 2,000 rows each.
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

## Visitor sandbox and documents

Use a separate pollyd data directory, metadata directory, account and pool.
Initialize an empty repository with polly, register examples/studio/documents.yml
on main before loading data, then load sample.sql, documents.sql and nodes.sql in order
through the playground PG connection. Keep main as the shared seed.

```toml
[resources.db.playground]
kind = "pgsql"
host = "127.0.0.1"
port = 15476
username = "${env.PLAYGROUND_DB_USER}"
password = "${env.PLAYGROUND_DB_PASSWORD}"
database = "playground"
pool_size = 3
options = {socket = "/tmp/pollydb-playground.sock", pool_name = "playground"}
```

The component declares both listeners. For upgrades from single-listener
versions, back up the old installation and install the application afresh.
Workbench preserves only previously assigned listener addresses on update.

Open http://127.0.0.1:19876/ for the demo landing page. It allocates no branch.
Choose 跟着做一次 (/studio?guide=1) for the five-step walkthrough or 自由探索
(/studio) to browse directly. The guide prepares an edit of public.docs row 2.
The visitor must confirm the commit. History, Diff and the read-only snapshot
use the actual commit IDs. Exit the guide to keep exploring.

The countdown uses the four-hour deadline. At expiry the server rejects the
token, the browser clears the draft and guide and returns to the landing page.
An open workspace also requests removal of the expired branch. Manual 重置
requires confirmation, removes the branch and starts again from main.
 A four-hour bearer
token lives in sessionStorage. A duplicated tab can inherit the same session.
Use 重置 for a fresh branch. Remaining expired refs are removed lazily on session
creation, up to two at a time. Objects remain in storage. Keep secrets out of
the sandbox. SQL, branch administration, merge and DDL are disabled there.
This local setup still needs an authenticated gateway, rate limits and storage
management before public hosting. Never expose the management listener.

编辑 opens a row form with the table's columns in schema order. Existing
primary keys are read-only. Text fields can open a CodeMirror 6 Markdown or JSON editor in editing,
split or preview mode. JSON syntax errors block Apply in that editor. JSON
formatting and compaction change whitespace without number conversion.
Click a heading or JSON tree item to see the node SQL for the saved table
data. The JSON preview is bounded to 400 entries and 10 levels.
Markdown has a live preview and formatting toolbar. Press Ctrl/Command + B or I
there to format a selection. Apply the value to the field, then use the
stage or commit buttons to save. 阅读 opens a safe preview of headings, paragraphs,
lists, quotes, emphasis and code. HTML and links stay plain text. Apply the
source back to the form before staging or committing. Full-text search uses
POLLY_FTS on the visitor docs.body index and returns up to 50 rows. Other
tables, all-field mode and snapshots use a case-insensitive AND scan across
text columns. History → 快照 pins table reads, filters, search and exports to
one commit using the current catalog. Schema changes are not reconstructed.
返回最新 reloads the live branch.

Run node examples/studio/visitor.mjs to test isolation and snapshots.
It creates three visitor branches, writes to the first one and resets all three.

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
Keep the S3 upstream addresses in component.toml and objects.mjs in sync.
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
