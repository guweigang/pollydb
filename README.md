# PollyTree

![PollyDB brand](assets/pollydb_brand.png)

PollyTree is the home of `pollydb`, a versioned typed database and query engine for structured rows, large text fields, and markdown-backed content.

PollyDB is a project by [BullSoft (布尔软件)](https://www.bullsoft.org).

## What is here

- `storage/`: the `pollydb` storage engine, typed schema layer, query layer, and tree/chunk infrastructure
- `agentview/`: a terminal browser for Codex-style session archives, used as a real-world testbed for query and search performance
- `cmd/polly/`: CLI entry points for database operations
- `cmd/pollyd/`: PostgreSQL listener and PollyLink HTTP API
- `cmd/pollyapp/`: PollyDB desktop app for managing instances
- `vsql/` and `pollysql/`: SQL engine and PollyDB storage adapter
- `cmd/agentview_cli/`: CLI entry points for archive import, indexing, benchmarking, and browsing
- `docs/`: design notes, performance roadmaps, and query-layer planning

## Build and test

Install V and place the [vmarkdown checkout](https://github.com/guweigang/vmarkdown)
at `$VMODULES/vmarkdown` or `~/.vmodules/vmarkdown` when `VMODULES` is unset.
The native SQLite3 and xxHash dependencies and the optional USearch library are
described in [thirdparty/README.md](thirdparty/README.md). SQLite3 must support FTS5.

PollyDB ships three components: `polly` (CLI), `pollyd` (server), and
PollyDB App (desktop instance manager, built as `pollyapp`). The headless
release archives contain only the CLI and server; desktop packaging is separate.

```sh
make build                        # build polly, pollyd, and pollyapp into build/
make headless                     # build only polly and pollyd (no desktop dependencies)
make pollyapp-macos                # package build/PollyDB.app
make pollyapp-windows              # package the portable Windows desktop ZIP
make test V_ARGS='-d usearch'      # run the CI test selection with USearch
```

The desktop build also needs [V UI](https://github.com/vlang/ui) at
`$VMODULES/ui` (or `~/.vmodules/ui`) and its platform dependencies. The CLI,
server, and full test suite require Rust and Cargo for the PostgreSQL listener.
Without Make, use `v run scripts/build.v <target> [V flags]`. On Windows use
`clang-cl` with the MSVC SDK and add `thirdparty/native/bin` to `PATH` before
running executables or tests.

AgentView and AI PR are examples, not release components. Build them explicitly
with `make agentview` or `make ai_pr_demo`; they go in `build/demos/`.
`make clean-demos` removes their generated binaries (including the old paths in
`build/`) without touching databases, product binaries, or demo source.

### Release packages

Push a new stable `vX.Y.Z` tag from the intended master commit to GitHub.
For example, to release v0.2.2 when ready:

```sh
git tag -a v0.2.2 -m "PollyDB v0.2.2"
git push github v0.2.2
```

**Publish PollyDB tag** runs the test suite and the full packaging matrix.
The release tag supplies the version compiled into `pollyd` and the desktop
app. Each package must report the expected version after extraction.
The workflow creates a draft with generated release notes, verifies the
eight archives and `SHA256SUMS` against GitHub's digests, then publishes
and calls the mirror workflow. A retry can resume an unchanged draft.
Conflicting files stop publication. Tags such as `v0.2.1-rc1` do not publish.

For a rehearsal, run **Publish PollyDB tag** manually on master. Manual runs
use the source version from `v.mod` and stop after archive validation.
For a single platform, run **CI** with `scope=release-binaries` and choose
a `release_platform`. The full matrix covers Linux x86_64 and ARM64, macOS
Intel and Apple silicon, and Windows x86_64.

- `pollydb-<tag>-<platform>-<arch>.tar.gz` (ZIP on Windows): `polly` and
  `pollyd` only, plus their runtime libraries and notices.
- `pollydb-desktop-<tag>-macos-{arm64,x86_64}.zip`: `PollyDB.app` with its
  matching local `polly` and `pollyd` bundled inside.
- `pollydb-desktop-<tag>-windows-x86_64.zip`: portable `PollyDB.exe` with
  its matching local `polly.exe`, `pollyd.exe`, and runtime DLLs.

Desktop ZIPs are extracted and smoke-tested before upload. The macOS gate also
checks that every non-system dynamic library resolves inside the app, then
uses `psql` to write and read a row through the extracted `pollyd`.
For local release packaging, put `psql` on `PATH` or set `PSQL` to its path.
Tags predating the desktop app still produce headless archives. No package includes AgentView or
other demos. The workflow uploads separate Actions artifacts by default; turn
on `publish_release_assets` to attach them to an existing GitHub Release after
all selected builds pass. Existing release assets are not overwritten.
macOS packages are ad-hoc signed, not notarized; Windows packages are not signed.

### Release mirrors

The publishing job generates `SHA256SUMS` when all eight archives are present.
Publishing a stable GitHub release or completing the release packaging workflow
on master starts **Verify release mirrors**. It proceeds only for the latest
stable release with all packages and checksums. If you upload files manually
after publication, run **Verify release mirrors** on master to retry.

GitHub uses the repository secret `CNB_TRIGGER_TOKEN` (restricted to
`bullsoft/pollydb` with `repo-cnb-trigger:rw`) to start the CNB build and wait
for its build number to report success. CNB uses its temporary pipeline token
to mirror the tag, fast-forward main and upload missing files. Conflicting
tags, divergent history and mismatched attachments stop the sync.

GitHub then downloads the public CNB files and verifies the SHA-256 digests
before advancing `website/release.txt` on master. Both language pages
read this file, with embedded release links as a fallback. The site uses
[CNB](https://cnb.cool/bullsoft/pollydb) and
[GitHub](https://github.com/guweigang/pollydb/releases) for the same binaries.
Run `python3 -m unittest discover -s scripts -p 'test_*.py'` for offline tests or
`python3 scripts/release_sync.py verify` for a full download check.

To exercise the same packaging checks on a branch before tagging, run the
workflow on that branch with `release_tag` blank and `publish_release_assets`
off. The archive names use the version from `v.mod`; no tag or release is created.

## Project focus

PollyTree is currently centered on three themes:

- versioned typed storage for application data
- efficient query execution over large local archives
- markdown-aware storage with a general FTS index path for large text and markdown fields

## Recommended entry points

If you are orienting to the current PollyDB surface, start here:

- SQL queries and transactions: [docs/sql.md](docs/sql.md)
- typed YAML DDL: [docs/typed_ddl_yaml.md](/Users/guweigang/Source/pollytree/docs/typed_ddl_yaml.md)
- schema and storage API: [docs/storage_api.md](/Users/guweigang/Source/pollytree/docs/storage_api.md)
- S3 storage, S3-compatible API, and Polly-Link replication: [S3 guide](docs/pollytree_s3.md#首版交付范围)
- general FTS usage: [docs/general_fts_usage.md](/Users/guweigang/Source/pollytree/docs/general_fts_usage.md)
- planner/query capability introspection: [docs/query_planner_introspection.md](/Users/guweigang/Source/pollytree/docs/query_planner_introspection.md)
- memory reflector roadmap: [docs/memory_reflector_roadmap.md](/Users/guweigang/Source/pollytree/docs/memory_reflector_roadmap.md)
- memory schema capabilities: [docs/memory_schema_capabilities.md](/Users/guweigang/Source/pollytree/docs/memory_schema_capabilities.md)
- cross-platform build retrospective: [docs/cross_platform_build_retrospective.md](docs/cross_platform_build_retrospective.md)
- CLI-first walkthrough: [docs/tutorial.md](/Users/guweigang/Source/pollytree/docs/tutorial.md)

The current recommended query model is:

- ordinary filters and pagination go through `query_page(...)` / `query-rows`
- lexical retrieval goes through schema-declared general FTS indexes and `QueryRequest.general_fts`
- Markdown selectors remain the preferred model for structural questions such as headings, links, and code-language extraction

In short:

- selectors answer structural queries
- general FTS answers lexical retrieval queries

## YAML DDL

PollyDB now has a usable YAML DDL layer for schema declaration and schema
tooling. In the current phase, it supports:

- typed tables, columns, and indexes
- aggregate projections
- memory capabilities
- schema validate / describe / preview / plan / register flows
- machine-readable `--json` output on the main schema commands

Typical commands:

```bash
polly validate-schema ./agentview/codex_schema.yml
polly describe-schema ./agentview/codex_schema.yml
polly preview-schema-update ./agentview/codex_schema.yml
polly plan-schema-update ./agentview/codex_schema.yml
polly register-schema ./agentview/codex_schema.yml
```

This is the current schema control plane for PollyDB. It is ready for use for
declared typed schema, but it is not yet a full migration/versioning system.

## AgentView Demo

`agentview` imports local AI session archives into `pollydb`, builds search indexes, and provides a terminal UI for:

- session lists
- transcript browsing
- indexed search

Typical commands:

```bash
make agentview
build/demos/agentview sync-codex
build/demos/agentview index-search
build/demos/agentview browse
```

`agentview` is also the first real consumer of PollyDB's general FTS path. Its
current search stack uses a schema-declared FTS index on `entries.content_text`
and executes search through the unified PollyDB query path rather than an
application-specific search projection.

## Status

The repository is actively exploring:

- stronger query execution primitives such as covering scans, ordered scans, reverse scans, and top-N access
- split-backed working representations for typed tables
- better search architecture for large text fields and session archives
