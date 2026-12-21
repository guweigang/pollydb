#!/bin/sh
# Start one read pool owned by the vhttpd process. Keep the original PID.
set -eu
: "${STUDIO_PG_CLIENT:?missing Studio bridge}"
: "${STUDIO_AUTH_PGPORT:?missing PostgreSQL port}"
: "${STUDIO_DB_USER:?missing service user}"
: "${STUDIO_MANAGEMENT_PASSFILE:?missing management passfile}"
[ "$#" -gt 0 ] || exit 2
pool_dir="$(mktemp -d "${STUDIO_SOCKET_DIR:-/tmp}/polly-pg.XXXXXXXX")"
export STUDIO_PG_SOCKET="$pool_dir/read.sock"
PGCONNECT_TIMEOUT=4 "$STUDIO_PG_CLIENT" --serve </dev/null &
pool_pid=$!
n=0
while [ ! -S "$STUDIO_PG_SOCKET" ]; do
  if ! kill -0 "$pool_pid" 2>/dev/null || [ "$n" -ge 60 ]; then
    echo "Studio read pool unavailable, using dedicated connections" >&2
    unset STUDIO_PG_SOCKET
    break
  fi
  n=$((n+1))
  sleep .05
done
exec "$@"
