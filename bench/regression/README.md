# PollyDB storage regression suite

The in-memory fixture has 8,192 deterministic key/value pairs. Each round
checks 30,000 point reads, 2,000 ordered 32-row scans and 300 independent
single-key replacements against the original immutable tree, verifying both
versions. This covers storage operations without a running daemon or network.
It does not measure disk durability or SQL parsing.

Use the V and vmarkdown pins from .github/workflows/build.yml. Set
VMARKDOWN_DIR to a git checkout containing the revision if it is outside
~/.vmodules/vmarkdown. Linux CI installs the dependencies via setup-linux.sh.

## Run from the repository root

Use Python 3.10+, git, tar, cc and the pinned V checkout on PATH. The V
binary must report the pinned revision and its tracked vlib and cmd/v
must be clean. The runner uses temporary dependency snapshots, clears
VFLAGS and records revisions, flags, compiler and harness digest.

```sh
python3 -B -m unittest discover -s bench/regression
python3 -B bench/regression/run.py --base HEAD --rounds 5 --out /tmp/performance.json
```

HEAD compares committed source with your working tree. For committed changes
use HEAD^ or another compatible revision. Omit --base for a standalone sample.
The same candidate harness and dependency versions build both sides with
-prod, -nocache and bundled Boehm. A change to a dependency pin is therefore
not isolated by this comparison. Do not compare different harnesses or hosts.

Each case starts a fresh process per round and revision. Order alternates.
A 10% warm-up precedes timed operations including result checks. Percentiles
use nearest rank. Compare medians of per-round measurements, never a pooled
percentile. CPU is process CPU per operation. Peak RSS includes setup.
GC counts and times cover the interval between Boehm post-stop and pre-restart
events during measurement. They exclude the time to stop and resume threads.

## CI

Pull requests compare against their target SHA, mainline pushes against
the previous tip, manual runs against HEAD^. Five rounds on one Ubuntu
runner produce a job summary and a 30-day JSON artifact including individual
rounds. A correctness, build or measurement error fails the job.

Warnings fire for P95 or CPU/op increases over 25%, P99 over 35%, peak RSS
over both 25% and 2 MiB, cumulative GC time over both 50% and 1 ms, or
throughput loss over 20%. Reproduce alerts on an idle host. Select strict
on manual dispatch or add --strict to a local comparison for exit code 2
after the report is saved. Comparisons require at least three rounds.

## PollyHub acceptance

With the original pollydb-local running at http://127.0.0.1:19874, inject
POLLYHUB_USER and POLLYHUB_PASSWORD through the environment for an account
with Studio login and SELECT access to studio/main public.orders.

```sh
python3 -B bench/regression/pollyhub.py --out /tmp/pollyhub.json
```

The probe logs in, checks a four-row, four-column fixture, then exercises
the SQL Console endpoint with the same ordered SELECT. It runs two warm-up
batches and 54 measured batches per concurrency (3 and 6). Each request
opens a connection. Latencies include transport, SQL P95 uses available
server timing headers, and successful requests/s includes 110 ms batch
spacing. Latency percentiles include only correct responses. Changed results,
transport failures, HTTP errors or failed logout fail acceptance. Normal
session and audit activity occurs. No fixture edits are made.

Production is a separate manual master-only workflow targeting
https://hub.pollydb.com. Configure the pollyhub-acceptance environment with
the two named secrets and restrict deployment to master. Use a dedicated
least-privileged account. Ordinary CI never contacts PollyHub. Only aggregate
metrics are uploaded. This tests the deployed stack independently of the
checkout and does not apply microbenchmark thresholds to network latency.
