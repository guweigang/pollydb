#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
POLLYD_BIN="${POLLYD_BIN:-$ROOT_DIR/build/pollyd}"
POLLY_BIN="${POLLY_BIN:-$ROOT_DIR/build/polly}"
SCHEMA_FILE="${SCHEMA_FILE:-/Users/guweigang/Source/vhttpd/examples/vxcloud/schema-vxcloud-pgsql.sql}"
TX_PER_ROUND="${TX_PER_ROUND:-500}"
ROUNDS="${ROUNDS:-2}"
CONCURRENCY="${CONCURRENCY:-8}"
IDLE_WAIT_SEC="${IDLE_WAIT_SEC:-14}"

[[ -x "$POLLYD_BIN" ]] || { echo "Missing pollyd binary: $POLLYD_BIN" >&2; exit 1; }
[[ -f "$SCHEMA_FILE" ]] || { echo "Missing schema file: $SCHEMA_FILE" >&2; exit 1; }

find_pg() {
  local name=$1
  if command -v "$name" >/dev/null 2>&1; then command -v "$name"
  elif [[ -x "/Applications/Postgres.app/Contents/Versions/latest/bin/$name" ]]; then
    printf '%s\n' "/Applications/Postgres.app/Contents/Versions/latest/bin/$name"
  else echo "Missing PostgreSQL tool: $name" >&2; return 1; fi
}

PSQL_BIN="$(find_pg psql)"

WORK_DIR="$(mktemp -d /tmp/pollyd-mem-bench.XXXXXX)"
POLLYD_PID=""

cleanup() {
  if [[ -n "$POLLYD_PID" ]]; then
    kill -TERM "$POLLYD_PID" 2>/dev/null || true
    wait "$POLLYD_PID" 2>/dev/null || true
  fi
  rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$WORK_DIR/meta" "$WORK_DIR/repo"
if [[ -x "$POLLY_BIN" ]]; then
  "$POLLY_BIN" init "$WORK_DIR/repo" >/dev/null
else
  echo "Missing polly binary: $POLLY_BIN" >&2
  exit 1
fi

PG_PORT=$((55200 + $$ % 2000))
HTTP_PORT=$((19400 + $$ % 400))

POLLYTREE_META_DIR="$WORK_DIR/meta" \
POLLYD_GC_IDLE_SECONDS=6 \
"$POLLYD_BIN" --trust-local --pg-port "$PG_PORT" --http-addr "127.0.0.1:$HTTP_PORT" "$WORK_DIR/repo" \
  >"$WORK_DIR/pollyd.log" 2>&1 &
POLLYD_PID=$!

ready=0
for _ in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:$HTTP_PORT/debug/memory" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.2
done
if (( ! ready )); then
  echo "pollyd failed to start:" >&2
  cat "$WORK_DIR/pollyd.log" >&2
  exit 1
fi

sample_mem() {
  local label=$1
  echo ""
  echo "=== $label ==="
  if [[ "$(uname -s)" == "Darwin" ]]; then
    footprint -p "$POLLYD_PID" | grep -E 'Footprint:|Untagged|Stack|TOTAL|phys_footprint'
    vmmap --summary "$POLLYD_PID" | grep -E 'Stack|Untagged|TOTAL' | head -n 5
  elif [[ -r "/proc/$POLLYD_PID/status" ]]; then
    grep -E '^(VmHWM|VmRSS|RssAnon|Threads):' "/proc/$POLLYD_PID/status"
    printf 'VMA count: %s\n' "$(wc -l < "/proc/$POLLYD_PID/maps")"
  fi
  printf 'debug/memory: %s\n' "$(curl -fsS "http://127.0.0.1:$HTTP_PORT/debug/memory")"
}

sleep 1
sample_mem "STAGE 0: EMPTY STARTUP"

"$PSQL_BIN" -h 127.0.0.1 -p "$PG_PORT" -U polly -d postgres -v ON_ERROR_STOP=1 \
  -f "$SCHEMA_FILE" >/dev/null
sample_mem "STAGE 1: AFTER VXCLOUD SCHEMA (13 TABLES)"

# Seed base control-plane rows for FK/CTE/ON CONFLICT workload
"$PSQL_BIN" -h 127.0.0.1 -p "$PG_PORT" -U polly -d postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
INSERT INTO wcp_users (user_id, email, display_name, password_salt, password_hash, role, status, created_ms)
VALUES ('u1', 'bench@example.com', 'Bench', 'salt', 'hash', 'developer', 'active', 1)
ON CONFLICT (user_id) DO NOTHING;
INSERT INTO wcp_projects (project_id, owner_user_id, name, description, created_ms)
VALUES ('p1', 'u1', 'proj', 'bench', 1)
ON CONFLICT (project_id) DO NOTHING;
INSERT INTO wcp_envs (env_id, project_id, name, config_json, created_ms, updated_ms)
VALUES ('e1', 'p1', 'prod', '{"tier":"bench"}'::jsonb, 1, 1)
ON CONFLICT (env_id) DO NOTHING;
SQL

run_worker() {
  local round=$1
  local wid=$2
  local count=$3
  python3 - "$round" "$wid" "$count" <<'PY' | "$PSQL_BIN" -h 127.0.0.1 -p "$PG_PORT" -U polly -d postgres -q >/dev/null 2>&1
import sys
r = int(sys.argv[1])
w = int(sys.argv[2])
n = int(sys.argv[3])
for i in range(n):
    doc_id = f"r{r}_w{w}_d{i % 20}"
    seq = r * 10000 + i
    if i % 4 == 0:
        # Read-only point lookup + JSONB query (concurrent across all 8 connections)
        print(f"SELECT doc_id, body->>'_id', body->'seq' FROM wcf_documents WHERE app_id='p1' AND env_id='e1' AND collection_name='items' AND doc_id='{doc_id}';")
        continue
    if i % 3 == 0:
        print("BEGIN ISOLATION LEVEL SERIALIZABLE;")
    else:
        print("BEGIN;")
    print(f"""INSERT INTO wcf_documents(app_id, env_id, collection_name, doc_id, body)
VALUES ('p1', 'e1', 'items', '{doc_id}', '{{"_id":"{doc_id}","seq":{seq},"worker":{w}}}'::jsonb)
ON CONFLICT (app_id, env_id, collection_name, doc_id)
DO UPDATE SET body = EXCLUDED.body
RETURNING doc_id, xmax;""")
    print(f"SELECT body FROM wcf_documents WHERE app_id='p1' AND env_id='e1' AND collection_name='items' AND doc_id='{doc_id}' FOR UPDATE;")
    print(f"""WITH updated AS (
  UPDATE wcf_documents
  SET body = jsonb_set(body, '{{seq}}', '{seq + 1}'::jsonb)
  WHERE app_id='p1' AND env_id='e1' AND collection_name='items' AND doc_id='{doc_id}'
  RETURNING doc_id
) SELECT doc_id FROM updated;""")
    print("COMMIT;")
    print("ROLLBACK;")
PY
}

per_worker=$(( (TX_PER_ROUND + CONCURRENCY - 1) / CONCURRENCY ))
for round in $(seq 1 "$ROUNDS"); do
  pids=()
  for wid in $(seq 1 "$CONCURRENCY"); do
    run_worker "$round" "$wid" "$per_worker" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid"
  done
  sample_mem "STAGE 2.$round: AFTER ROUND $round (${TX_PER_ROUND} SHORT TX x ${CONCURRENCY} WORKERS)"
done

echo ""
echo "Waiting ${IDLE_WAIT_SEC}s idle for background GC unmap..."
sleep "$IDLE_WAIT_SEC"
sample_mem "STAGE 3: AFTER ${IDLE_WAIT_SEC}s IDLE"
