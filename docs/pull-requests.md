# Studio pull requests

PollyDB serves GitHub-style pull request paths over the authenticated repository
HTTP listener. Studio owns the review journal, discussion, approvals and conflict
decisions. Each pull uses its existing Studio ID, not a GitHub issue number.

## Configure a local Studio

Enable this optional integration for one named PollyTree database per daemon.
Use the same private state directory and OS account as the Studio runtime.
Paths are relative to the daemon configuration file. The Studio listener must
be reachable on loopback. No inbound access to the Studio port is needed by
the CLI.

```toml
[studio]
database = "studio"
state_dir = "pollydb-local/.runtime/studio-state"
port = 19874
```

Use a dedicated state directory for each database. The daemon and Studio
share a private `pr-tickets` directory (0700 on Unix). Each request uses a
random, single-use handle with a 20-second lifetime. Studio verifies the
database, user identity, login status and grants. Bearer tokens stay with
pollyd. Keep the state directory on a trusted local volume with atomic rename.

## CLI

In a direct authenticated psql session for the business database, run
`CREATE TOKEN my_pr UNTIL '<future UTC timestamp>'`. The value is shown
once. Supply it through `POLLYHUB_TOKEN` using your secret manager. Revoke
with `REVOKE TOKEN my_pr`. The token acts with the user's current grants,
including on other databases, and is not restricted to pull requests.

```sh
export POLLY_REPO=http://127.0.0.1:19174/repos/pollytree/studio
polly pr list
polly pr list --state all --json
polly pr create --title 'Adjust prices' --body 'Review the seasonal prices'
polly pr diff "$ID"
polly pr diff "$ID" --table public.products --side source --page 1
polly pr merge "$ID"
```

All commands accept `--repo URL` and `--json`. Use HTTPS outside loopback.
IDs can be shortened to a unique prefix of at least eight characters.
Commit changes to your own fork in Studio before creating a request.
Optional `--head` and `--sha` assert the fork and source commit.
Readers and writers can see only their own requests. Admins can see all.
A duplicate request for the same fork commit returns 409. Use `reopen` for
a rejected or withdrawn revision if both tips are still current.

### Reviews and discussion

```sh
polly pr view "$ID"
polly pr comments "$ID"
polly pr reviews "$ID"
polly pr comment "$ID" --table public.products --key '[1]' --field price --body 'Check the unit price'
polly pr reply "$ID" --thread "$THREAD" --body 'Price includes tax'
polly pr resolve "$ID" --thread "$THREAD"
polly pr reopen-thread "$ID" --thread "$THREAD"
```

Copy the exact `key` string from `diff --table` and use the same 1-based
`--page` and `--side`. Omit `--field` to comment on the whole row. Thread
IDs are available in `comments`. Use `--version` on discussion and review
commands to require a specific revision, especially for automated approvals.

| Actor | Command | Result |
| --- | --- | --- |
| Admin | `polly pr request-changes "$ID" --body 'Explain the discount'` | Send back for changes |
| Author | `polly pr resubmit "$ID"` | Return to pending after requested changes |
| Admin | `polly pr reject "$ID" --body 'Incorrect price'` | Close as rejected |
| Author | `polly pr withdraw "$ID"` | Close as withdrawn |
| Author | `polly pr reopen "$ID"` | Reopen a withdrawn or rejected request |
| Admin | `polly pr approve "$ID" --version "$VERSION" --choices choices.json` | Approve a reviewed revision |

`close` withdraws your own request or rejects another user's request as an
admin with `--body`. For conflicts, map every `conflict_rows[].ROW_KEY_HEX`
from `view --json` to `SOURCE` or `TARGET` in the JSON file. Omit `--choices`
when there are no conflicts. Example with two illustrative keys:

```json
{"ab":"SOURCE","cd":"TARGET"}
```


Approve the current revision in Studio or the CLI after choosing a side for each
conflict. Only admins can merge. The CLI retrieves the current approved
revision, then submits its version and both commit IDs for validation. A
change to either branch or the review invalidates a stale merge request.
After an ambiguous network failure, refresh the request before retrying.

## REST

Send `Authorization: Bearer <token>`. All paths below are relative to
`/repos/pollytree/{database}`. JSON request bodies use UTF-8.

| Method | Path | Result |
| --- | --- | --- |
| GET | `/pulls?state=open` | Array of visible requests, filtered by open (default), closed or all |
| POST | `/pulls` | Create with title, optional body, head, sha and base (main only). Returns 201 |
| GET | `/pulls/{id}` | Current version, status, head and base refs, conflict count |
| GET | `/pulls/{id}/files` | Table counts on source and target relative to the common ancestor |
| GET | `/pulls/{id}/files?table=public.products&side=target&page=1` | Changes in pages of 40 with a more flag. Large or keyless tables may return keys only |
| GET | `/pulls/{id}/comments` | Threads with row anchors and replies |
| POST | `/pulls/{id}/comments` | comment, reply, resolve or reopen a thread |
| GET | `/pulls/{id}/reviews` | Review and discussion events in journal order |
| POST | `/pulls/{id}/reviews` | approve, request-changes, reject, withdraw, close, resubmit or reopen |
| PUT | `/pulls/{id}/merge` | Requires sha, base_sha and version from the approved revision. Returns the merged request |

For both POST endpoints, include `event`, `sha` (head.sha), `base_sha`
(base.sha) and numeric `version` from GET. Include `body` for a comment,
reply, rejection or change request. Row comments take `table`, `key`,
optional `field`, `side` and `page`. Other thread actions require `thread`.
Approval takes a `choices` object as above. GET by ID also supplies
`conflict_rows`, `threads`, `events` and the current approval.

The list uses the last saved preview. Fetch a single request for a live preview.
Closed requests use the saved plan. This is a database-specific API, with
table changes instead of file patches. A disabled bridge returns 404,
a missing runtime returns 503, and an unapproved or stale merge returns 409.

Run `python3 examples/studio/pr-integration.py` with built binaries, psql 16+
and the Workbench runtime. Set VHTTPD_BIN, TEST_POLLY or TEST_POLLYD to
override their paths. The test uses disposable data and random loopback ports.

## Optional signed webhooks

Add these keys to the existing `[studio]` section, set the named environment
variable on pollyd to a random secret of at least 32 bytes, and restart the
daemon. Leave both keys absent to disable delivery. One endpoint is supported
per Studio configuration. Use HTTPS outside loopback. Redirects are disabled.

```toml
webhook_url = "https://ci.example.org/pollydb/events"
webhook_secret_env = "POLLY_STUDIO_WEBHOOK_KEY"
```

The receiver gets a JSON POST with `delivery`, `database` and `payload`.
Verify `X-Hub-Signature-256` as `sha256=` followed by lowercase hex HMAC-SHA256
of the raw request body. Deduplicate by `X-GitHub-Delivery` and acknowledge
with HTTP 2xx. `X-GitHub-Event` matches `payload.event`.

| Event | Payload |
| --- | --- |
| create, delete, push | Branch name, before and after commit IDs |
| pull_request | pending, withdrawn, resubmit or merged |
| pull_request_review | approved, rejected or changes |
| pull_request_review_comment | comment, reply, resolve or reopen |

PR payloads include the action, sender, branch, pull_id, version, event time
in milliseconds and thread ID when applicable. Read text and row data through
the authenticated API. No bearer token is sent to the receiver.

On first enablement existing history becomes the baseline. The worker checks
published heads and review journals about once a second. Several commits
between checks can produce a single push. A transient branch created and
deleted between checks can be missed. Use Compare for the commit range.
Review entries are queued individually in journal order. Delivery is at least
once for queued events. The queue and cursor are stored in
`state_dir/webhooks` per database and destination. Failed deliveries block
later events and retry with exponential backoff up to 60 seconds. Monitor
disk space during prolonged outages. Changing the URL starts a separate queue.
