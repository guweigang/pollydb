# Versioned rows and relationship traversal

## Database contract (PollyTree)

All calls read committed snapshots using the current catalog, like AS OF COMMIT.
They have no knowledge of users, topics, text or chat protocols.

* REF(table_identifier, logical_key, commit_cid): resolve a single integer
  or string PK at a commit and return a storable reference. Check the
  conventional address first, then scan the PK projection if needed.
  DEREF(token) resolves the typed row. POLLY_HISTORY(token, budget) follows
  first parents from the captured version. See [examples](sql.md).
* POLLY_ROW_AT(table, row_key_hex, commit_cid): the typed row or zero rows.
  The reference is this triple; store it in ordinary columns. Use physical
  keys as returned by POLLY_DIFF, not a hash of SQL values. For a table
  created with one SQL BIGINT key, 42 normally has address '3432' (UTF-8
  decimal bytes). Native writers and later-added keys can differ. Use a
  bounded tree seek, not a full table scan. Errors are not missing rows.
* POLLY_HISTORY(table, row_key_hex, commit_cid, budget): newest first,
  compare each snapshot with its first parent, at most budget commits
  (1..1000) plus one baseline. Return commit_cid, parent_cid, operation,
  committed_at only for INSERT, UPDATE and DELETE. Reuse ROW_AT for payloads.
  This is a window of commits, not a requested count of changes. For older
  windows start at the first parent of the oldest inspected commit.
* POLLY_DESCENDANTS(table, parent_column, root, commit_cid, depth):
  single integer or string primary key and matching nullable parent column.
  Return node_id and depth (1..64), breadth first, excluding root, once
  per node even with cycles. Missing root gives no rows. Build adjacency
  once per call, reject above 50,000 rows. Not a recursive SQL dialect.

References do not pin storage or bypass retention. Keep reachable commits and
stable table identities for the required lifetime. Reusing keys or replacing
a table is not identity preservation. Never substitute HEAD for missing history.
Future work: planner pushdown for ordinary AS OF filters, indexed traversal,
history pagination and retention policies. Benchmark before high-rate ingestion.

## Acceptance

Test a non-chat hierarchy: insertion, unchanged commits, update, deletion,
branch isolation, missing rows, cycles, depth, invalid input. Verify a
reference still resolves after an edit, without copying previous payloads.

## Application boundary

Build a separate local conversation explorer, not a release binary. One workspace,
actors (human/bot), channels, conversations, explicit threads, topics linked
many-to-many to conversations, messages with a primary reply and observed
snapshot. A discussion fork is not a repository branch. Batch imports may
share commits. Never infer the version a remote participant saw from import
time. Unknown references remain unknown. Multiple secondary quotes, provider
identity mapping, live connectors, permissions and deletion policy are later work.

First vertical slice: browse sample mail and chat under a common topic,
follow a side thread, reply to a visible version, edit the original, inspect
its history and compare the quote with today's text. Use real PollyTree
reads and writes, no model and no external accounts. Keep demo data isolated.
