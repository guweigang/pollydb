#!/bin/sh
# Start the local SSE upstream with the vhttpd process as owner.
set -eu
: "${STUDIO_PG_CLIENT:?missing Studio bridge}"
: "${STUDIO_AUTH_PGPORT:?missing PostgreSQL port}"
: "${STUDIO_DB_USER:?missing service user}"
: "${STUDIO_MANAGEMENT_PASSFILE:?missing management passfile}"
export PGPASSFILE="$STUDIO_MANAGEMENT_PASSFILE"
export STUDIO_AUTH_PGHOST="${STUDIO_AUTH_PGHOST:-127.0.0.1}"
[ "$#" -gt 0 ] || exit 2
if [ -f apps/pollydb-studio/live-server.mjs ]; then
  STUDIO_HUB_LOCK_DIR="$(mktemp -d "${STUDIO_SOCKET_DIR:-/tmp}/pollyhub-runtime.XXXXXXXX")"
  export STUDIO_HUB_LOCK_DIR
  node apps/pollydb-studio/live-server.mjs </dev/null &
fi
exec "$@"
