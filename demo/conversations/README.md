# Conversation archive

Run from the repository root with a CLI built from this checkout:

```sh
v -o build/polly cmd/polly
node demo/conversations/server.mjs --check
node demo/conversations/server.mjs
```

Or set POLLY_BIN to the path of another current build. Open
http://127.0.0.1:4387 (PORT overrides 4387). Each process has its own
temporary PollyTree repository, removed on normal exit. No pollyd,
third-party accounts, network imports or model credentials are needed.

Select #3 and compare its original quote to #1 today. Reply to #1, then
edit #1 again. Your new reply should still cite the version you just read.
The server rejects stale writes instead of silently changing the quote.
The transport example is a single local writer, not a multi-user service.
Only the seeded local identity can edit its messages. The 100-commit
history window is intentional; reply_ref stores the SQL REF value and
DEREF reads the quoted version. reply_to is only the conversation edge.
See [database contract](../../docs/versioned_rows_and_conversations.md).
