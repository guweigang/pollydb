# Benchmark Harness

For paired CI comparisons and deployed SQL Console acceptance, see the
[performance regression suite](../bench/regression/README.md).

`pollydb` now includes a repeatable benchmark executable at:

- `/Users/guweigang/Source/pollytree/cmd/bench/main.v`

## What It Measures

- `cdc_file_cid_10m` / `cdc_file_store_10m`
  Measure the default indexed chunk ingest path: FastCDC chunking plus native `xxHash3` chunk CIDs and immediate in-memory index maintenance.

- `cdc_file_cid_parallel_10m` / `cdc_file_store_parallel_10m`
  Measure the optional multi-worker ingest path. These scenarios are useful for experimentation, but they are not assumed to outperform the default path on every machine or payload shape.

- `cdc_file_store_deferred_index_10m`
  Measures the recommended high-throughput ingest path: FastCDC chunking plus native `xxHash3` chunk CIDs, `writev`-backed append writes on Darwin, and deferred in-memory index construction via `ChunkStore.open_high_throughput(...)`.

- `cdc_chunker_10m`
  Measures FastCDC-style chunking over a large payload and reports chunk reuse after a 1-byte head insert.

- `typed_point_lookup`
  Measures point reads through the typed table path.

- `typed_primary_key_scan`
  Measures forward scan cost over primary-key order.

- `typed_secondary_index_lookup`
  Measures exact-match secondary-index lookups on `email`.

- `typed_working_set_updates`
  Measures staged typed updates through `TypedWorkingSet`.

- `typed_branch_merge`
  Measures a non-conflicting typed branch merge into a working set.

- `codex_entries_write_rows_only`
  Measures synthetic Codex `entries` writes with no secondary indexes and no FTS.

- `codex_entries_write_secondary_indexes`
  Measures the same synthetic Codex `entries` writes with the default non-FTS index set.

- `codex_entries_write_fts`
  Measures the same synthetic Codex `entries` writes with the default non-FTS index set plus `content_text` FTS.

- `codex_entries_update_rows_only` / `codex_entries_update_secondary_indexes` / `codex_entries_update_fts`
  Measure update cost for synthetic Codex `entries` rows under the three schema profiles.

- `codex_entries_delete_rows_only` / `codex_entries_delete_secondary_indexes` / `codex_entries_delete_fts`
  Measure delete cost for synthetic Codex `entries` rows under the three schema profiles.

- `codex_entries_secondary_lookup_secondary_indexes` / `codex_entries_secondary_lookup_fts`
  Measure `session_id` secondary-index lookup latency on the indexed `entries` schema profiles.

- `codex_entries_fts_query_fts`
  Measures direct `content_text` FTS query latency on the FTS-enabled `entries` schema profile.

## Run

Default run:

```sh
v run ./cmd/bench
```

Larger run:

```sh
v run ./cmd/bench --rows 1000000 --batch-size 5000 --lookups 50000 --range-size 5000 --updates 50000 --merge-writes 20000
```

## Parameters

- `--rows`
  Typed dataset size.

- `--batch-size`
  Write batch size during dataset construction.

- `--lookups`
  Number of point reads and secondary-index reads.

- `--range-size`
  Number of rows collected during the primary-key scan benchmark.

- `--updates`
  Number of staged updates for the working-set benchmark.

- `--merge-writes`
  Number of writes applied on each side before the merge benchmark.

- `--chunk-bytes`
  Payload size for the CDC benchmark.

- `--chunk-buffer-kb`
  File buffer size for streaming CDC benchmarks.

- `--chunk-workers`
  Worker count for parallel CDC hashing and ingest scenarios.

- `--mode`
  `all`, `cdc`, `typed`, `aggregate`, `sync`, or `schema`.

## Output

The harness prints a markdown table with:

- scenario name
- elapsed milliseconds
- operations
- derived operations per second
- byte volume where relevant
- scenario-specific notes

## Current Throughput Guidance

- For raw chunking, `cdc_core_10m` and `cdc_file_10m` show the FastCDC upper bound.
- For stable chunk ID throughput, prefer the native `xxHash3` path.
- For production-like ingest, prefer `ChunkStore.open_high_throughput(...)` with `ChunkIngestConfig.high_throughput()`.
- Multi-worker CID hashing is still available, but the benchmark should decide whether it helps on a specific machine and payload.

## Recommended Validation Progression

Start with:

```sh
v run ./cmd/bench --rows 10000 --lookups 2000 --updates 2000 --merge-writes 1000
```

Then scale to:

```sh
v run ./cmd/bench --rows 100000
```

Then push toward:

```sh
v run ./cmd/bench --rows 1000000 --batch-size 5000
```

That progression will help distinguish:

- algorithmic issues
- memory pressure
- merge/index-maintenance cost
- chunk reuse behavior under large payloads

For Codex schema-cost benchmarking specifically:

```sh
v run ./cmd/bench/main.v --mode schema --rows 10000 --batch-size 1000
```

That mode keeps the workload fixed and only changes the `entries` schema profile:

- rows only
- rows + secondary indexes
- rows + secondary indexes + FTS

It now exercises five operation families against those profiles:

- write
- update
- delete
- secondary-index lookup
- FTS query

## Layering Rule

This harness is for generic storage-engine benchmarking. It should not be used to
answer workload-adapter questions such as "why is Codex import slow?" by itself.

For workload-specific benchmarking, keep the layers separate:

- storage engine microbenchmarks in `cmd/bench`
- schema-cost benchmarks for a declared table/index profile
- adapter benchmarks for source parsing/materialization
- end-to-end import benchmarks for the full product path

For the Codex import workload specifically, see
[docs/codex_import_benchmarking.md](/Users/guweigang/Source/pollytree/docs/codex_import_benchmarking.md:1).

## Incremental Tree updates

[tree_update_bench.v](../scripts/tree_update_bench.v) measures repeated in-memory updates
on a bulk-built tree. Its arguments are row count, rounds and keys per round.
Width 1 repeatedly replaces the middle key with `Tree.put`. A larger width updates
evenly spaced keys with `apply_mutations_no_duplicates`, including the default write
diff. Each key is 10 bytes and each value is 80 bytes. The timer excludes initial
construction and final reachability checks. The process peak RSS includes both.

```sh
v -o /tmp/tree-update scripts/tree_update_bench.v
/tmp/tree-update 50000 2000 1
/tmp/tree-update 50000 50 16
```

### Local comparison

On macOS arm64, V 0.5.3 03f4255, each cell reports the median of five fresh
processes per version. Both builds used the same workspace and default V flags.
The baseline used the tree implementation at `f2c46fe`. The two versions produced
identical final root CIDs for each workload. Both started with 958 nodes.

| Updates | Time before | Time after | Peak RSS before | Peak RSS after | Indexed nodes before → after | Reachable |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2,000 × 1 | 1,380 ms | 797 ms | 93.84 MiB | 45.72 MiB | 6,959 → 959 | 959 |
| 50 × 16 | 1,730 ms | 513 ms | 95.53 MiB | 45.66 MiB | 3,358 → 958 | 958 |

To repeat the comparison, compile the same driver in both source trees. Copy it
into `scripts/` in the baseline checkout first. Alternate the two executables,
reversing the order each round. On macOS, `os.wait4` reports peak RSS in bytes.
The following example accepts two executable paths and checks the root CIDs.

```python
import os
import statistics
import subprocess
import sys

for args in [('50000', '2000', '1'), ('50000', '50', '16')]:
    samples = {path: [] for path in sys.argv[1:]}
    roots = set()
    for trial in range(5):
        for path in list(samples)[::(-1) ** trial]:
            with subprocess.Popen([path, *args], stdout=subprocess.PIPE) as child:
                _, status, usage = os.wait4(child.pid, 0)
                child.returncode = os.waitstatus_to_exitcode(status)
                assert child.returncode == 0
                fields = dict(pair.split('=') for pair in child.stdout.read().decode().split())
                roots.add(fields['root'])
                samples[path].append((int(fields['us']) / 1000, usage.ru_maxrss / 2**20))
    assert len(roots) == 1
    for path, runs in samples.items():
        print(args, path, 'ms, MiB', [statistics.median(values) for values in zip(*runs)])
```

### Snapshot retention

`Tree.nodes` is now a read-only `TreeNodeIndex`. It keeps `.len` and `[cid]` lookups.
Use `.get(cid) or { ... }` for a missing CID and `for node in tree.nodes.values()`
for enumeration. The latter materializes a slice. Use `store.put_tree(tree)!` for
streaming persistence. An older snapshot keeps its own reachable paths alive
while referenced. These measurements keep only the latest tree and do not
measure on-disk garbage collection. At that revision bulk append rebuilt the internal levels,
and the default write diff walked both reachable trees.

## Merkle differences and right-edge append

The incremental update benchmark above records the earlier node-index change.
The current write path uses compact Merkle differences and reopens only the
last chunk at each level for a sorted append.

[tree_review_bench.v](../scripts/tree_review_bench.v) builds sorted rows with
10-byte keys and 80-byte values. It times repeated comparisons after changing
one middle value, then appends consecutive keys in separate calls. Construction,
row checks and the final canonical rebuild check are outside the timers.

| Initial rows | Operation, 100 calls | 7d41a52 | Current |
| ---: | --- | ---: | ---: |
| 10,000 | Difference | 45.28 ms | 10.15 ms |
| 10,000 | Append one record | 62.71 ms | 36.17 ms |
| 50,000 | Difference | 228.59 ms | 20.83 ms |
| 50,000 | Append one record | 222.83 ms | 45.89 ms |

These are medians of five fresh processes per version on macOS arm64 with
V 0.5.3 03f4255 and default compiler settings. Alternate which executable
runs first. The old write path requested a full difference. The new path
requests the same added and removed CIDs and reports shared subtree roots
instead of every descendant. The base and edited roots matched across both
versions, with three added and three removed nodes per comparison. The old
append path started a fresh leaf on every call, so its final root differs.

Copy the same driver to `scripts/` under the baseline checkout. Compile there
without the define, then compile in the updated checkout with the define.

```sh
v -o /tmp/tree-before scripts/tree_review_bench.v
v -d merkle_delta -o /tmp/tree-after scripts/tree_review_bench.v
for n in 10000 50000; do
    for run in 1 2 3 4 5; do
        if [ $((run % 2)) -eq 1 ]; then
            /tmp/tree-before "$n" 100
            /tmp/tree-after "$n" 100
        else
            /tmp/tree-after "$n" 100
            /tmp/tree-before "$n" 100
        fi
    done
done
```

## Delta persistence, MultiGet and filtered LIMIT

The baseline is `69beb44`. Both builds used V 0.5.3 03f4255 with `-prod` on
macOS arm64. Each cell shows **P50 / P95 in microseconds**, taking the median
of each percentile across three fresh processes per build. Each process ran
one warm-up and 21 timed iterations per operation.

| Rows | Operation | Baseline (µs) | Updated (µs) |
|---:|---|---:|---:|
| 10,000 | Diff and stage one update | 27 / 32 | 21 / 24 |
| 10,000 | 512 primary keys | 3,409 / 3,894 | 121 / 161 |
| 10,000 | Filtered LIMIT 10 | 28,659 / 35,765 | 236 / 268 |
| 100,000 | Diff and stage one update | 225 / 262 | 34 / 40 |
| 100,000 | 512 primary keys | 3,134 / 5,282 | 138 / 149 |
| 100,000 | Filtered LIMIT 10 | 322,917 / 843,636 | 222 / 234 |

- **Persistence** measures diff computation and staging nodes in an open
  persistent store, after building the next tree. It excludes tree loading,
  mutation, branch publication, fsync and checkpoint time. The baseline
  enumerates the full diff and tree. The new path checks the last complete
  root in this store and stages the added CIDs from the Merkle delta. A
  reopen or unmatched base falls back to full enumeration. Both versions
  produced identical final roots and journal byte counts at each scale and
  added three nodes per edit. The gain comes from less traversal.
- **MultiGet** reads a fixed permutation of the first 512 keys from a
  checkpointed store. Logical node reads per batch fell from 1,536 to 9
  at both scales. This workload has high leaf locality. Widely scattered
  keys will share fewer paths. The driver checks every returned key and value.
- **Filtered LIMIT** measures a page through the query API on a covering
  equality index. All rows share one bucket and every tenth row matches
  the residual predicate. The driver checks the ten keys and `has_more`.
  Two batches of 64 candidates supply 11 matches to the final pagination
  step. The baseline passes all rows to that step. With fewer matches the
  scan can exhaust the range. These timings exclude fixture creation.

Copy `scripts/index_io_bench.v` into the same location in a clean baseline
checkout. Compile the first executable there and the second in this checkout.

```sh
v -prod -o /tmp/pp-old scripts/index_io_bench.v
v -prod -d batch_io -o /tmp/pp-new scripts/index_io_bench.v
for n in 10000 100000; do
    for version in old new new old old new; do
        /tmp/pp-"$version" "$n" 21
    done
done
```

## Node search and cursor positioning

Each value is the median elapsed time in microseconds for 2,000 operations
over five process runs on macOS arm64 with V 0.5.3 03f4255, default flags.
Each pair shows `e563454` followed by the adaptive search implementation.

| Rows | Tree.get | Byte store lookup | One-row ordered scan |
|---:|---:|---:|---:|
| 4 | 8,251 → 4,233 | 4,053 → 4,098 | 5,759 → 5,903 |
| 16 | 21,415 → 5,766 | 9,244 → 6,127 | 11,291 → 7,322 |
| 128 | 142,300 → 8,311 | 57,824 → 8,636 | 60,520 → 9,859 |
| 10,000 | 350,396 → 15,183 | 137,421 → 15,871 | 172,782 → 17,422 |

The driver probes fixed-width keys with a stride of 137, checks every
result and alternates direction on ordered scans. The byte store is
memory-backed to isolate traversal and decoding. Tiny nodes retain linear
search through four entries. Four-row byte lookups and scans were slightly
slower in this run. Larger nodes use binary search on serialized keys.
Point reads copy just the matching record and ordered scans decode sibling
CIDs on demand. Scan item counts exclude keys skipped during positioning.

Copy `scripts/node_search_bench.v` to the baseline checkout. Build the first
binary there and the second in the updated checkout.

```sh
v -o /tmp/ps-before scripts/node_search_bench.v
v -o /tmp/ps-after scripts/node_search_bench.v
for version in before after after before before after after before before after; do
    /tmp/ps-"$version"
done
```

## Projected index reads with residual filters

The baseline is `7f78593`. The fixture has 2,000 messages with 4 KiB bodies.
All share a topic, and one in four is live. A narrow index on topic stores
only id and status. Both queries return 100 ids and check the continuation
flag. The filtered query also requires live status. The updated path decodes
topic from the index key, uses status for filtering, and removes both before
returning the page.

| Query | Baseline P50 / P95 (µs) | Updated P50 / P95 (µs) |
|---|---:|---:|
| Topic equality | 1,420 / 1,585 | 759 / 819 |
| Topic equality and status filter | 7,628 / 10,478 | 4,165 / 5,759 |

Values are medians of the per-process percentiles over three processes
per build, with one warm-up and 21 timed calls each. Both builds used V
0.5.3 03f4255 on macOS arm64 with default compiler settings. Copy the driver
to the baseline checkout and compile the first binary there. Compile the
second binary in the updated checkout.

```sh
v -o /tmp/pc-before scripts/covering_bench.v
v -o /tmp/pc-after scripts/covering_bench.v
for version in before after after before before after; do
    /tmp/pc-"$version"
done
```

## Writes outside indexed columns

The fixture has 1,000 rows and eight projected indexes on separate attributes.
Each index includes the id. Each iteration changes a different row's body
from one byte to seven bytes. The driver validates the final tree against
a fresh build of all rows and indexes. Both versions produced the same root.

| Single in-memory typed put | P50 (µs) | P95 (µs) |
|---|---:|---:|
| Baseline `4a862ff` | 2,832 | 3,213 |
| Skip unaffected index mutations | 537 | 717 |

Each value is the median percentile across three processes on macOS arm64,
V 0.5.3 03f4255 with default flags. Each process makes one warm-up call
and 100 timed puts. The timing excludes persistence. Copy the driver into
the baseline checkout and build the first binary there. Build the second
in the updated checkout.

```sh
v -o /tmp/pd-before scripts/index_dependency_bench.v
v -o /tmp/pd-after scripts/index_dependency_bench.v
for version in before after after before before after; do
    /tmp/pd-"$version"
done
```

## Exact changed rows across snapshots

One value changes at the midpoint of a sorted table. Each iteration verifies
the sole changed primary key after the timer stops. The table shows P50 / P95
in microseconds, taking the median of each percentile across three processes
per build with one warm-up and 21 timed iterations each. Both binaries used
the default V build on macOS arm64.

| Rows | 7b11d5a (µs) | Shared-subtree pruning (µs) |
|---:|---:|---:|
| 10,000 | 24,946 / 25,887 | 380 / 387 |
| 100,000 | 245,098 / 253,583 | 310 / 313 |

The timer covers only changed-row detection. It excludes tree construction,
index cleanup, persistence and branch publication. The two streams visit
nonshared nodes and compare leaf entries in key order. Work depends on the
affected chunks and can approach a full scan when snapshots share few nodes.

Copy `storage/changed_rows_test.v` into the baseline checkout and run this
command in each checkout to select only the benchmark.

```sh
VTEST_ONLY_FN=test_exact_changes_benchmark POLLY_BENCH_CHANGED_ROWS=1 v storage/changed_rows_test.v
```

## Sparse index cleanup

The benchmark changes one row in a table with a projected covering index
and a composite index. The covered value changes in place and the composite
key moves. Both methods start from the same tree with stale index entries.
Each iteration checks the resulting root CID against the scan implementation
from `aebeec7`, retained as the fallback. The timer includes key derivation,
entry checks and tree edits. It excludes finding changed rows, checking
commit metadata, persistence and branch publication.

| Table rows | Scan P50 (µs) | Targeted P50 (µs) | Speedup |
|---:|---:|---:|---:|
| 1,000 | 26,355 | 6,544 | 4.03× |
| 10,000 | 314,735 | 15,601 | 20.17× |

Results are medians of three process P50s on macOS arm64 with a default V
build. Each process ran one warm-up and eleven timed iterations per method.
Run the comparison with the following command.

```sh
POLLY_BENCH_INDEX_CLEANUP=1 v storage/index_cleanup_test.v
```

The targeted path uses the original and final row for each changed primary
key. It skips entries already updated by typed writes. Batches above 1,024
changed rows, untrusted working sets, missing required SQL index proofs,
and unreadable old external documents retain scan-based cleanup.

## Index execution profiles

For a limited ordinary index scan, read `timings.index_scan` from
`query_page_profiled` or `query_page_profiled_in_transaction`. Check
`measured` before interpreting zero counts. Unbounded queries, full table
scans and specialized selector, JSON and FTS paths do not provide this
batch profile.

| Field | Meaning |
|---|---|
| `batches` | Nonempty batches returned by the cursor |
| `candidate_rows` | Index entries materialized, including final batch read-ahead |
| `base_rows` | Logical primary row lookups, including those grouped by MultiGet |
| `anchor_skips` | Materialized candidates discarded by the pagination anchor |
| `evaluated_rows` | Candidates checked after the anchor, stopping at the extra match |
| `matched_rows` | Matches including the lookahead row used for pagination |
| `stopped_at_limit` | An extra match established that another page exists |

`selectivity()` returns matched rows divided by evaluated rows, or `none`
when no rows were evaluated. This sample describes only the scanned prefix.
Subtract evaluated rows and anchor skips from candidates to measure unused
read-ahead. A physical range seek can exclude rows before materialization.
`fetch_scan_items` can include a boundary check. The existing `fetched_rows`
counts the rows retained for final pagination on this path. Filter time now
includes predicate evaluation inside the batch loop and the page reuses
those matches.

On the 10,000-row filtered LIMIT 10 fixture, two batches materialized 128
covering entries with zero primary lookups. The executor checked 101 rows
and found 11 matches. It returned ten rows and left 27 candidates unchecked.

| Revision | P50 (µs) | P95 (µs) |
|---|---:|---:|
| `81e2dea` | 1,010 | 1,404 |
| Batch profile and single-pass filtering | 964 | 1,265 |

These are medians of three process percentiles on macOS arm64 with default
V builds, one warm-up and 51 timed pages per process. P95 varied across
runs. The comparison includes both the counters and removal of repeated
filtering. Build the baseline at `81e2dea` and the candidate here.

```sh
v -d batch_io -o /tmp/io-before scripts/index_io_bench.v
v -d batch_io -d profile_io -o /tmp/io-profile scripts/index_io_bench.v
/tmp/io-before 10000 51
/tmp/io-profile 10000 51
```

## Snapshot-aware index selection

`query.preview_plan_with_costs(session, mut db, request)` reads the same
snapshot as execution. The transaction preview uses the working tree.
Schema-only previews still use the static scores. Inspect
`plan.index_choice.ranges` and `plan.index_choice.selected` for the physical
ranges considered and the winning position. A position of -1 means the
static plan was retained.

With two or more eligible predicates, the planner compares the preferred
ordinary index for each predicate. It counts entries using subtree counts
and the two boundary paths, then adds one unit per expected primary row
lookup. The previous score breaks ties. The estimate covers the whole
candidate range before residual filtering and LIMIT. It is a relative work
estimate, not a latency prediction. Variable-width bounds can include extra
candidates because a value prefix can sort after a longer value in the
physical encoding. The executor rechecks predicates and uses physical keys
to resume a page. A continuation token pins the driving predicate, even
when a different index becomes cheaper.

Explicit manual anchors, ordered requests, field selectors and queries
without competing eligible indexes keep their previous planning rules.
Each database handle caches up to 256 counts, keyed by physical root CID
and binary range endpoints. Endpoints over 1 KiB combined bypass the cache.
Transactions count directly against their immutable working tree.

The fixture has 10,000 rows in one region. A covering region index competes
with a non-covering tag index. The rare tag occurs only on the last 20
rows. Both queries request ten results and check the continuation flag
and every returned primary key. Copy `scripts/index_cost_bench.v` into
the baseline checkout and build one binary per revision.

```sh
v -o /tmp/index-cost scripts/index_cost_bench.v
/tmp/index-cost
```

On macOS arm64 with default V builds, the table shows the median of three
fresh processes per revision. Each process times the first page separately
and then repeats that page 21 times. The common case follows the rare case,
so its first query can reuse the region count. All times are microseconds.

| Tag | Revision | Index | Candidates | Base rows | First | P50 | P95 |
|---|---|---|---:|---:|---:|---:|---:|
| Rare | `d351ce3` | region | 10,000 | 0 | 65,198 | 63,701 | 67,367 |
| Rare | Cost-based | tag | 20 | 20 | 549 | 332 | 362 |
| Common | `d351ce3` | region | 64 | 0 | 393 | 372 | 459 |
| Common | Cost-based | region | 64 | 0 | 529 | 422 | 458 |

The rare case is deliberately skewed, with all matches at the end of the
original scan. The common case retains the original access path and pays
50 µs more at P50 for the extra planning work on this fixture.

## Reusing immutable nodes across snapshots

Each open persistent node store shares a FIFO of serialized nodes across
its byte readers. It holds at most 1,024 entries and 2 MiB of CIDs plus
payloads. Map and queue overhead and live scan frames are additional.
Pending journal data takes precedence and bypasses the cache. Only successful
file reads populate it. Separate store opens start empty. Public byte reads
and query results own their buffers. Internal tree traversals use immutable
views and can finish even after an entry is evicted.

`PersistentNodeStore.read_cache_stats()` reports hits, misses, evictions,
entry count, accounted bytes and both limits. Full tree loads through
`NodeStore.get` bypass this byte cache. The commit store also retains one
decoded persisted commit up to 64 KiB serialized, keyed by CID. Readers
resolve the current branch head on each checkout.

The fixture alternates 16 roots over 10,000 keys, changing only the last
record between roots. It measures a fixed key followed by scattered keys
in the unchanged portion of the tree. Each group warms up for 100 lookups
and times 2,000 more. The cost-planning fixture repeats the two LIMIT 10
queries from the previous section. Validation and fixture creation are
outside both timers.

Copy `scripts/snapshot_cache_bench.v` to the baseline checkout at `50580e0`
and omit `-d cache_stats` there. Compile both programs per revision.

```sh
v -d cache_stats -o /tmp/snapshot-cache scripts/snapshot_cache_bench.v
v -o /tmp/index-cost scripts/index_cost_bench.v
/tmp/snapshot-cache
/tmp/index-cost
```

Each pair is P50 / P95 in microseconds. Results use the medians of
three process percentiles per revision on macOS arm64, default V builds.

| Workload | `50580e0` | Updated |
|---|---:|---:|
| Fixed key across roots | 12.042 / 14.666 | 5.791 / 6.125 |
| Scattered keys across roots | 11.417 / 12.375 | 5.667 / 6.666 |
| Repeated rare tag page | 345 / 386 | 293 / 332 |
| Repeated common tag page | 454 / 483 | 409 / 452 |

The node fixture recorded 8,270 hits and 130 misses, including warm-up.
All 130 entries fit in 1,047,568 accounted bytes and no eviction occurred.
This measures a working set that fits in the cache. The planner now defers
static fallback construction and builds bounds only for competing ranges
under consideration. The repeated page timings include both optimizations.
Median first-page time for the rare tag rose from 554 to 568 µs, while the
first common tag page fell from 567 to 498 µs.

### SQL composite index scans with FETCH FIRST

Compile with `v -o /tmp/composite-scan scripts/composite_scan_bench.v` and run
`/tmp/composite-scan`. Copy the same driver into baseline `1834b4b` to compare.
The fixture creates 4,096 rows with two areas, 256 rows per distinct pair
and an index on `(area, number)`. Each SELECT requests eight IDs without
ORDER BY. The driver checks the count and ID range and times SQL execution
through result consumption, excluding setup. Each process warms up three
times per query and records 31 samples. These are median P50 / P95 times
in microseconds from three alternating runs per version on macOS arm64
using the default V build.

| Predicate | `1834b4b` | Composite cursor |
|---|---:|---:|
| `area=1` | 13,697 / 22,902 | 1,824 / 2,005 |
| `area=1 AND number>=15 AND number<16` | 50,889 / 60,519 | 1,899 / 2,162 |
| `area=1 AND number=15` | 3,711 / 4,184 | 1,846 / 1,958 |
| `area=1 AND number>15` | 61,336 / 66,173 | 898 / 1,082 |

The fixture places the matching area late in primary key order. Empty
ranges benefit especially because the baseline checks every row. Full
equality already used the index and previously materialized 256 rows.
At the time of this measurement the cursor requested 64 candidates per
batch, even for a request for eight rows. The first-batch benchmark below
measures the subsequent fix. These results cover warm integer
literal queries and do not measure sorting or cold-cache workloads.

### ORDER BY on a composite index suffix

Run `v -o /tmp/ordered-scan scripts/ordered_scan_bench.v` and execute
`/tmp/ordered-scan`. Copy the driver into `70b8cc0` for the baseline.
The fixture contains 256 rows and an index on `(area, number)`. The
predicate `area=1` matches 128 distinct numbers. Each query returns eight
IDs and the driver checks their exact order. The last query restricts
numbers to [32, 96) and skips four rows. Setup and three warm-ups are
excluded. Times cover SQL execution and result consumption. Each cell
shows the median P50 / P95 in microseconds over three alternating
processes per version, with 21 samples per process on macOS arm64
using the default V build.

| Query | `70b8cc0` | Ordered cursor |
|---|---:|---:|
| Ascending, NULLS FIRST | 106,690 / 185,296 | 2,383 / 3,576 |
| Descending, NULLS LAST | 6,887 / 8,007 | 2,881 / 3,721 |
| Descending range with OFFSET | 4,392 / 7,722 | 3,221 / 4,251 |

Both versions use the composite index. The baseline receives ascending
rows and sorts them by linked-list insertion. Ascending order repeatedly
walks the list while descending order inserts at the head, which explains
the large difference between the two baseline times. The ordered cursor
can stream in either direction and stops when SQL has enough matches.
Mixed directions on varying keys and incompatible NULL placement still
require sorting.

### SQL Top-N without a matching index

Build `v -o /tmp/top-n scripts/top_n_bench.v` and run `/tmp/top-n`. Copy
the driver into baseline `7535448` for comparison. Each process inserts
128 rows with a unique score given by `(id * 37) % 128`. No secondary
index is present. The driver verifies all returned IDs in order against
an independent permutation. Each cell gives the median P50 / P95 in
microseconds over three alternating runs per version on macOS arm64
using the default V build. Each run times SQL execution and consumption
of the results for 21 samples after three warm-ups per query.

| Sort and window | `7535448` | Heap |
|---|---:|---:|
| Score ascending, first 8 | 46,218 / 50,660 | 2,619 / 3,122 |
| Score descending, skip 16 and take 8 | 44,494 / 57,763 | 2,718 / 3,711 |
| Score ascending, all rows | 44,283 / 63,194 | 3,618 / 4,474 |
| ID descending, first 8 | 32,257 / 55,190 | 2,810 / 4,053 |

The executor compiles sort expressions once and evaluates each key once
per candidate. A max-heap retains at most OFFSET + FETCH rows for a
bounded query. The direct backend path feeds filtered rows to the heap
without first collecting all matches. Each query still inspects every
candidate. Unbounded sorting retains all rows. The regression test checks
retained row counts and stable peer order across twelve window sizes.
These timings do not measure peak process memory.

### First batch size for limited composite index scans

Use the updated `scripts/ordered_scan_bench.v` in both trees, compiling
with `v -o /tmp/ordered-scan scripts/ordered_scan_bench.v`. This uses the
same 256-row fixture and timing procedure as the ORDER BY comparison
above. All queries filter on area 1. Times are median P50 / P95 in
microseconds from three alternating runs per version on macOS arm64.
The driver checks exact result IDs. The separate backend probe in
`pollysql/batch_hint_test.v` checks actual first-batch candidate counts.

| Query | `40df28e` | FETCH-aware first batch |
|---|---:|---:|
| Ascending, take 1 | 2,626 / 4,108 | 1,389 / 3,968 |
| Ascending, take 8 | 2,575 / 3,896 | 1,472 / 2,537 |
| Descending, take 8 | 2,848 / 3,826 | 1,478 / 2,677 |
| Descending range, skip 4 and take 8 | 3,002 / 3,918 | 1,751 / 2,862 |
| Ascending, reject 90 candidates and take 1 | 5,669 / 8,102 | 5,542 / 7,466 |

The SQL pipeline passes the evaluated OFFSET plus FETCH to the index
cursor only when it consumes that LIMIT directly. The first batch remains
capped at 64. In the last case the cursor needs seven batches of increasing
size to find the first match. Its median latency changed little and the
extra seeks may cost more on other workloads. An explicit sort still
needs every candidate and receives no batch hint.

### Prepared integer predicates on SQL indexes

Compile with `v -o /tmp/bound-index scripts/bound_index_bench.v` and run
`/tmp/bound-index`. Copy the same driver into baseline `5e9d02a`. Each run
creates 512 rows with indexes on `code` and `(area, number)`. The driver
prepares each statement once, changes the integer bindings for every
execution and checks the exact IDs in result order. It measures execution
through row consumption, excluding preparation and setup. Each cell is
the median P50 / P95 in microseconds over three alternating processes per
version on macOS arm64 using the default V build. Each process takes 31
samples after three warm-ups per statement.

| Bound predicate | `5e9d02a` | Updated |
|---|---:|---:|
| Code equality | 15,261 / 21,589 | 1,162 / 2,309 |
| Area and number equality | 14,930 / 18,819 | 1,221 / 2,640 |
| Area equality, lower bound on number, ascending first 4 | 15,746 / 21,820 | 1,451 / 3,735 |

The baseline scans all rows for these bound predicates. The updated
planner uses the same index paths as integer literals and can stream
the ordered range. This measures warm reads with typed parameters.
NULL, untyped wire values and parameters requiring type conversion
remain subject to normal SQL evaluation.

### Single-column integer index ranges and ordered scans

Run `v -o /tmp/integer-scan scripts/integer_scan_bench.v` followed by
`/tmp/integer-scan`. Use the same driver on `8d4c90c`. The fixture inserts
512 rows with scores given by `(id * 37) % 512` and creates one index
on the nullable score column. Each query runs three warm-ups and 31
timed iterations. The timer covers prepared execution and consumption
of every result. The driver checks exact scores and order. Each cell
shows median P50 / P95 in microseconds from five alternating processes
per version on macOS arm64 using the default V build.

| Query | `8d4c90c` | Updated |
|---|---:|---:|
| Score equals 401 | 1,117 / 2,314 | 1,185 / 1,672 |
| Scores strictly between 400 and 405, ascending | 11,023 / 13,244 | 1,680 / 2,873 |
| Scores 20 through 400 descending, skip 2 and take 4 | 12,194 / 15,331 | 1,979 / 3,488 |
| Highest score, NULLS LAST | 10,028 / 12,863 | 1,301 / 2,585 |
| Scores above 511, no matches | 9,605 / 12,786 | 1,137 / 2,241 |

The baseline already uses the index for equality. Its P50 increased by
68 µs with the shared scan planner and batched cursor. The other queries
previously scanned the table. The new path seeks to both range boundaries
and streams results in index order. A full ordered scan of a nullable
column also checks row and index counts because native writes may omit
nullable fields. The warm fixture benefits from cached counts. Partial
indexes and incompatible NULL placement retain a fallback path.

### Avoiding duplicate SQL scan planning

This reruns `scripts/integer_scan_bench.v` from the preceding section
against the version before the range scan change, the initial range
implementation and the updated planner. Each row uses the same 512-row
fixture, three warm-ups and 31 timed queries per process. Cells report
median P50 / P95 in microseconds across seven alternating runs per
version on macOS arm64 with the default V build.

| Query | `8d4c90c` | `aaa4097` | Updated |
|---|---:|---:|---:|
| Score equals 401 | 1,309 / 2,059 | 1,331 / 2,744 | 1,154 / 1,888 |
| Four scores ascending | 11,992 / 16,226 | 1,776 / 2,985 | 1,672 / 2,972 |
| Descending range with OFFSET | 13,008 / 18,514 | 2,285 / 4,215 | 2,120 / 3,482 |
| Highest score | 11,146 / 14,562 | 1,414 / 2,760 | 1,240 / 2,325 |
| Empty range | 9,824 / 12,980 | 1,123 / 1,875 | 1,072 / 1,825 |

Ordinary execution skips the index description used for EXPLAIN.
When an index supplies ORDER BY, a read-only cursor can reuse the choice
from its own execution on the same table and commit. Writable transactions
still recheck availability. The equality latency difference between the
two older versions was smaller in this run than in the earlier five-run
comparison. Compare versions within the same run.

### Competing SQL integer indexes

Build `v -o /tmp/sql-index-cost scripts/sql_index_cost_bench.v` and run
`/tmp/sql-index-cost`. Copy the driver to `3ec4ff2` to run the baseline.
The fixture has 512 rows and three indexes on `(area, score)`, `score` and
`code`. Area 1 and code 2 each occur 511 times. Area 2 and code 1 each
occur once. All scores are distinct. Each query is prepared once, runs
three warm-ups and then records 31 executions including row consumption.
The driver verifies the returned IDs outside the timed region. Each cell
reports median P50 / P95 in microseconds from five alternating runs per
version on macOS arm64 using the default V build.

| Predicate | `3ec4ff2` | Range costing |
|---|---:|---:|
| `area=1 AND code=1` | 24,627 / 30,085 | 1,490 / 2,137 |
| `area=2 AND code=2` | 1,232 / 1,814 | 1,584 / 2,736 |
| `code=2 AND score>=510` | 23,479 / 26,908 | 1,523 / 2,928 |
| `area=1 AND code=0` | 24,806 / 30,054 | 1,384 / 2,383 |
| `score=511` | 1,220 / 1,827 | 1,216 / 1,856 |

With multiple eligible indexes, SQL counts the physical ranges at the
statement snapshot or in the staged transaction. One unit is charged
per entry and one per expected primary lookup. EXPLAIN shows the chosen
range's entry and lookup estimates before residual filtering and LIMIT.
The second query already had a selective composite prefix, so the extra
planning cost increased its P50 by 352 µs. The last query has just one
eligible index and bypasses range counting. These measurements use warm
reads and skewed keys. Ordered scans compare only order-compatible paths.

### SQL projection through covering indexes

Run `v -o /tmp/sql-projection scripts/sql_projection_bench.v` and then
`/tmp/sql-projection`. For the baseline, copy the same driver to `405a4d5`.
The fixture uses 512 rows with a 2 KiB text column. The index key carries
`score` and its projected payload stores only `id`. Each prepared query
checks the returned IDs. The full-row control also checks text length.
The table shows the median of five alternating baseline and patched runs
on macOS arm64, in microseconds. Each run discards three warmups and
measures 31 executions including result consumption.

| Query over score >= 11 | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| Select id, 512 rows | 19,480 | 11,424 | 21,917 | 13,342 |
| Select id, descending score, first 8 | 1,380 | 1,251 | 1,514 | 1,335 |
| Select id, recheck flag = 1, 256 matches | 19,642 | 18,673 | 21,895 | 20,477 |
| Select all columns, 512 rows | 23,859 | 23,154 | 28,793 | 25,322 |

The first two queries can read the result and recheck the predicate from
the index alone. The flag predicate still requires primary reads, though
it can skip conversion of the text column. The full-row control follows
the original path and small differences can reflect run-to-run variation.
The optimization applies to single-table index scans with direct column
references and fully recognized integer comparisons. Complex expressions
and unrecognized predicates keep the full row.

### SQL reads from ordinary fixed-width index keys

Run `v -cc tcc -o /tmp/sql-projection scripts/sql_projection_bench.v` and
`/tmp/sql-projection --key-only`. Copy that driver to baseline `046cedf`
for comparison. The flag uses the same 512 rows and 2 KiB text field
as above, with an ordinary index on score and no stored columns. The
driver checks every result. Numbers in microseconds are medians of five
alternating runs on macOS arm64 with three warmups and 31 samples per case.

| Query over score >= 11 | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| Select score, 512 rows | 13,888 | 7,852 | 15,621 | 9,248 |
| Select score, descending score, first 8 | 1,284 | 1,179 | 1,407 | 1,322 |
| Select score, recheck flag = 1, 256 matches | 16,078 | 16,252 | 17,255 | 18,362 |
| Select id, 512 rows | 16,067 | 15,953 | 17,379 | 17,574 |

Decoding the key eliminated primary reads for the first two queries.
The latter two still need primary data. The flag recheck was 1.1% slower
at P50 and 6.4% slower at P95 in these runs. The storage fast path accepts
ordinary fixed-width boolean, integer and floating-point keys including
NULL. The SQL benchmark exercises integer scans. Variable-width, composite
and derived keys do not qualify for this shortcut.

### SQL reads from composite index keys

Build with `v -cc tcc -o /tmp/sql-projection scripts/sql_projection_bench.v`
and run `/tmp/sql-projection --composite`. Copy the same driver to baseline
`40d8dfd`. This mode uses an ordinary index on `(flag, score)` and the
same 512 rows with 2 KiB text. The equality prefix selects 256 rows.
Each query checks all returned values. The figures below are medians of
five alternating runs on macOS arm64, in microseconds, with three warmups
and 31 samples per query per run.

| Query over flag = 1 AND score >= 11 | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| Select score | 10,911 | 7,462 | 13,794 | 9,316 |
| Select score, descending score, first 8 | 1,568 | 1,347 | 2,010 | 1,990 |
| Select score, recheck id < 256 | 12,453 | 12,345 | 14,422 | 14,881 |
| Select id | 12,417 | 12,492 | 14,946 | 14,795 |

The first two queries can recheck both predicates and return the score
from the tuple alone. The other two still read primary rows. Their P50
changed by less than 1% in either direction and the id recheck increased
P95 by 3.2%. Composite fields have independent terminators and a hex
encoding, so embedded binary delimiters do not affect decoding. Native
indexes can also combine tuple fields with stored payload columns.

### Projection during SQL table scans

Build `v -cc tcc -o /tmp/sql-projection scripts/sql_projection_bench.v`.
Run with `--table` for snapshot reads and `--table --transaction` for an
open transaction. Copy the same driver to baseline `9a5009c`. Both modes
use 512 rows with 2 KiB text and no secondary indexes. Padded physical
keys preserve numeric order. The driver verifies IDs and the full-row
control checks text length. Numbers are P50 / P95 in microseconds, taking
the median of five alternating runs on macOS arm64 with three warmups
and 31 timed executions per query per run.

| Query | Snapshot before | Snapshot after | Transaction before | Transaction after |
| --- | ---: | ---: | ---: | ---: |
| Select id without a predicate | 15,013 / 17,993 | 8,626 / 10,600 | 15,039 / 17,258 | 8,494 / 10,539 |
| Select id where score >= 11 | 14,489 / 16,074 | 11,678 / 13,275 | 14,276 / 16,113 | 11,806 / 13,970 |
| Same, descending score, first 8 | 14,255 / 16,218 | 12,029 / 14,085 | 14,166 / 16,108 | 11,496 / 13,669 |
| Same predicate plus flag = 1 | 15,378 / 17,045 | 14,616 / 15,912 | 15,682 / 19,307 | 13,769 / 15,692 |
| Select all where score >= 11 | 20,076 / 22,754 | 20,173 / 22,808 | 19,959 / 24,240 | 19,637 / 23,597 |

Table scans still visit the same rows and load their encoded leaf data.
The cursor resolves the requested fields once, skips copies of unused
text and binary data, and converts fewer values to SQL. Stored Markdown
and BLOB references and fixed-point and temporal conversions retain their
checks. Predicates and sort keys increase the number of required fields.
The full-row control changed by +0.5% and -1.6% at P50 respectively.

### SQL primary-key checks during INSERT and ON CONFLICT

Build `v -cc tcc -o /tmp/sql-primary scripts/sql_primary_write_bench.v` and
run `/tmp/sql-primary`. Copy the same driver to baseline `d89051c`. A fresh
database starts with 1,024 integer primary keys at their SQL physical
addresses and a 512-byte text column. Each case runs 34 prepared statements
in the same explicit transaction and checks RETURNING results. The first
three statements per case are excluded from steady-state percentiles.
The transaction is rolled back. Timings exclude commit and durable I/O.

| Statement | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| INSERT new key | 9,304 | 1,589 | 29,587 | 23,026 |
| ON CONFLICT DO NOTHING, existing key | 7,043 | 549 | 8,649 | 610 |
| ON CONFLICT DO NOTHING, new key | 16,495 | 1,749 | 37,532 | 21,873 |

Values are microseconds, taking the median of five alternating runs on
macOS arm64. The first INSERT in each run includes the initial full scan
and took a median 11,042 µs before and 7,774 µs after. Subsequent inserts
reuse the verified key mapping only while the table definition and tree
root match. The connection remembers one table and root, with no row map.
Inserts at fresh logical keys extend the proof. A changed root or schema
requires verification again. Native rows with opaque addresses fall back
to ownership maps and may require a second scan after a mismatch.
Secondary unique constraints and normalized conflict targets keep token
checks. These results measure primary-key checks on canonical tables.

### Repeated SQL integer primary-key reads

Build with `v -cc tcc -o /tmp/sql-primary-read scripts/sql_primary_read_bench.v`
and run `/tmp/sql-primary-read`. For comparison, copy the same driver to
baseline `240337f`. The fixture uses 512 rows with 512-byte text, an
integer primary key stored at its SQL address, and no secondary indexes.
Each mode opens a fresh connection and prepares a parameterized lookup.
Hits vary the key and check the returned quantity. Misses check for an
empty result. These are median P50 / P95 values in microseconds from five
alternating runs on macOS arm64, with three warmups and 31 samples per case.

| Mode | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| Snapshot hit | 10,101 | 1,011 | 13,633 | 1,533 |
| Snapshot miss | 9,754 | 983 | 13,266 | 1,702 |
| Transaction hit | 9,231 | 514 | 12,822 | 835 |
| Transaction miss | 8,884 | 435 | 11,238 | 705 |

The first hit still scans the table to verify physical addresses. Median
first-hit time went from 12,521 to 12,368 µs on snapshots and from 9,551 to
10,729 µs in transactions (+12.3%). A completed scan can verify all integer
components of a primary key for the current root and table definition.
A partial scan or an opaque address cannot establish that mapping. On a
subsequent eligible query, EXPLAIN shows `PRIMARY KEY LOOKUP` and SQL still
checks the predicate. Existing secondary index plans take precedence.

### Reusing verified primary keys across transaction writes

Run `v -cc tcc run scripts/sql_primary_write_bench.v` with the same driver on
`dddbc25` and the patched tree. On macOS arm64 (V 0.5.3, 03f4255), each
process seeded 1,024 rows with 512-byte bodies, then ran the cases below in
order in one transaction and rolled it back. The last three cases update,
replace and delete the same 34 existing IDs in sequence. Each prepared
statement includes RETURNING and result consumption. Values are medians of
five alternating before/after runs, in µs, with three warmups and 31 timed
calls per case.

| Operation | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| INSERT | 2,037 | 1,909 | 25,797 | 26,079 |
| Conflict, do nothing | 637 | 646 | 1,141 | 1,056 |
| UPSERT insert | 2,266 | 2,165 | 31,734 | 27,771 |
| UPDATE non-key column | 63,558 | 40,803 | 90,323 | 49,918 |
| UPSERT update | 9,996 | 2,644 | 16,345 | 4,276 |
| DELETE | 27,734 | 2,221 | 40,148 | 4,770 |

Median cold first INSERT rose from 9,686 to 11,609 µs (one sample per
process, outside the table). This still requires initial verification.
Tail latency varied substantially, with one patched UPDATE run reaching
241,059 µs at P95. The UPDATE shrinks the original wide body while UPSERT
rewrites a short body, so compare versions within each row. These numbers
exclude commit and durability costs.

A verified mapping can follow a successful non-key update or deletion.
Explicit key moves, mixed insert batches, automatic key timestamps and
foreign key actions capable of rewriting the table's primary key require
revalidation when the root changes.

### Resuming leaf chunking during incremental edits

The same SQL primary write driver and measurement procedure as above,
rerun against `1b6c8df` and the patched tree. These are paired baselines
from a separate session. Times are in µs.

| Operation | Before P50 | After P50 | Before P95 | After P95 |
| --- | ---: | ---: | ---: | ---: |
| INSERT | 1,655 | 1,635 | 23,770 | 17,974 |
| Conflict, do nothing | 552 | 574 | 851 | 777 |
| UPSERT insert | 1,778 | 1,758 | 23,601 | 16,995 |
| UPDATE non-key column | 32,649 | 15,780 | 38,438 | 19,726 |
| UPSERT update | 1,901 | 1,850 | 3,003 | 2,870 |
| DELETE | 1,718 | 1,630 | 3,305 | 3,056 |

Median first INSERT went from 9,259 to 7,746 µs. The conflict control
does no writes and its P50 rose by 22 µs. Small differences here should
be treated as noise. The largest gain was on UPDATE (2.07×), where
shrinking a repeated 512-byte body can shift cuts across dozens of leaves.
The editor now follows the next leaf from the existing path and resumes
the open chunk's hash and byte count. It still processes all affected
leaves until boundaries align. Workloads with short propagation have
less opportunity to benefit.

### MultiGet with scattered primary keys

Use the updated `scripts/index_io_bench.v` on both `20d94f4` and the new
tree. Compile both with `v -prod -d batch_io -o /tmp/lookup scripts/index_io_bench.v`
and run `/tmp/lookup 20000 201 lookup-only`, varying the row count as below.
This mode still stages the edits but skips the SQL-like query fixture.
The driver counts node reads separately so the timed path can use the
persistent store's immutable byte views directly. Earlier measurements
included a counting wrapper that copied each node.

Each batch reads 512 keys in permuted order. Local keys occupy the first
512 rows. Scattered keys use a stride of floor(rows / 512), skipping the
edited row. Results below are medians across five alternating runs on
macOS arm64, V 0.5.3 03f4255. Each process warmed up once and measured
201 batches per pattern. Times are P50 / P95 in µs.

| Rows | Pattern | Node reads per batch, both | Before | After |
| ---: | --- | ---: | ---: | ---: |
| 10,000 | Local | 9 | 167 / 261 | 167 / 261 |
| 10,000 | Scattered | 121 | 465 / 677 | 355 / 510 |
| 20,000 | Local | 9 | 184 / 278 | 184 / 273 |
| 20,000 | Scattered | 245 | 699 / 1,027 | 400 / 709 |
| 100,000 | Local | 9 | 204 / 281 | 169 / 225 |
| 100,000 | Scattered | 524 | 4,584 / 9,176 | 3,981 / 9,051 |

Each visited node independently uses binary search at up to one lookup
per 16 entries and a forward scan otherwise. The threshold is a heuristic.
Local batches mostly exercise the same dense scan, so their timing changes
should be interpreted cautiously. The largest scattered working set exceeds
the default 2 MiB cache and its P95 changed little. This optimization
reduces comparisons, leaving node I/O unchanged.

### V2 secondary index key framing

Compare `2e9be60` and V2 with the same
[driver](../scripts/index_encoding_bench.v) in each checkout. Compile with
`v -prod -o /tmp/v1 scripts/index_encoding_bench.v` on the baseline and
use `/tmp/v2` on the new checkout. The following order balances warm-up
and run-order effects.

```sh
for i in 1 2 3 4 5 6 7 8; do
    /tmp/v1 && /tmp/v2 && /tmp/v2 && /tmp/v1 || exit 1
done
```

On macOS arm64, V 0.5.3 03f4255, each process created an empty database
and wrote 10,000 rows with a covering string index and a plain integer
index in one commit. Each read case used three warmups and 101 timed calls.
The table gives medians across 16 fresh processes per version. Read times
include opening the reader and fetching the results. The driver verifies
the exact primary keys outside the timed region.

| Measurement | V1 | V2 | Change |
| --- | ---: | ---: | ---: |
| 20,000 physical secondary keys, bytes | 680,000 | 770,296 | +13.3% |
| Batch write including commit, ms | 89.42 | 90.65 | +1.4% |
| 64-row string range P50 / P95, µs | 43.5 / 47 | 45 / 50 | +3.4% / +6.4% |
| Integer equality P50 / P95, µs | 6 / 7 | 6 / 7 | unchanged |

Key bytes exclude values, node metadata and journal records. Both versions
can represent this fixture without collisions. V2 adds a namespace byte,
a second terminator byte and one extra byte for each zero in a logical
index value. The small positive integers here have many leading zero bytes
in their sortable encoding. The space cost depends on the value distribution.
These measurements exclude legacy reconstruction. A V1 snapshot reader
rebuilds its requested index from rows, and the first write on a legacy
branch can also incur a full index rebuild. Small latency differences
should be treated as workload-specific.
