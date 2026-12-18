# PollyTree

![PollyDB brand](assets/pollydb_brand.png)

PollyTree is the home of `pollydb`, a versioned typed database and query engine for structured rows, large text fields, and markdown-backed content.

PollyDB is a project by [BullSoft (布尔软件)](https://www.bullsoft.org).

## What is here

- `storage/`: the `pollydb` storage engine, typed schema layer, query layer, and tree/chunk infrastructure
- `agentview/`: a terminal browser for Codex-style session archives, used as a real-world testbed for query and search performance
- `cmd/polly/`: CLI entry points for database operations
- `cmd/pollyd/`: PostgreSQL listener and PollyLink HTTP API
- `vsql/` and `pollysql/`: SQL engine and PollyDB storage adapter
- `cmd/agentview_cli/`: CLI entry points for archive import, indexing, benchmarking, and browsing
- `docs/`: design notes, performance roadmaps, and query-layer planning

## Build and test

Install V and place the [vmarkdown checkout](https://github.com/guweigang/vmarkdown)
at `$VMODULES/vmarkdown` or `~/.vmodules/vmarkdown` when `VMODULES` is unset.
The native SQLite3 and xxHash dependencies and the optional USearch library are
described in [thirdparty/README.md](thirdparty/README.md). SQLite3 must support FTS5.

```sh
make                                      # build polly, pollyd, and AgentView
make pollyd                               # build the server
make ai_pr_demo                            # build the AI PR demo
make test                                 # run the CI test selection
make build V_ARGS='-prod -d usearch'       # build with USearch
make test V_ARGS='-d usearch'              # test with USearch, as in CI
```

Binaries go to `build/`. The `pollyd` build and the full test suite require
Rust and Cargo to build the PostgreSQL listener. For a build without Make, run
`v run scripts/build.v build` or `v run scripts/build.v test`. On Windows,
use `clang-cl` with the MSVC SDK and libraries. Run
`v -cc clang-cl run scripts/build.v build` and add `thirdparty/native/bin` to
`PATH` before running executables or tests.
Flags after the target are forwarded to the V commands that build or test PollyTree.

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

## AgentView

`agentview` imports local AI session archives into `pollydb`, builds search indexes, and provides a terminal UI for:

- session lists
- transcript browsing
- indexed search

Typical commands:

```bash
agentview sync-codex
agentview index-search
agentview browse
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
