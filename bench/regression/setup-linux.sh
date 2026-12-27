#!/usr/bin/env bash
# Linux CI only. Reuse the locked revisions in the product build.
set -euo pipefail
: "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}" "${GITHUB_ENV:?}"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends build-essential libgc-dev libsqlite3-dev libxxhash-dev libssl-dev zlib1g-dev
lock() {
    local rev
    rev=$(sed -nE "s/^  $1: ([0-9a-f]{40})$/\\1/p" .github/workflows/build.yml)
    [[ $rev =~ ^[0-9a-f]{40}$ ]] || exit 1
    echo "$rev"
}
checkout() {
    [[ $3 =~ ^[0-9a-f]{40}$ ]] || exit 1
    git init -q "$1"
    git -C "$1" fetch -q --depth=1 "https://github.com/$2.git" "$3"
    git -C "$1" checkout -q --detach FETCH_HEAD
    test "$(git -C "$1" rev-parse HEAD)" = "$3"
}
root=$(mktemp -d "$RUNNER_TEMP/polly-perf.XXXXXXXX")
checkout "$root/v" guweigang/vlang "$(lock V_REF)"
checkout "$root/v/vc" vlang/vc "$(lock VC_REVISION)"
checkout "$root/vmarkdown" guweigang/vmarkdown "$(lock RELEASE_VMARKDOWN_REVISION)"
cd "$root/v"
cc -std=gnu11 -w -o v1 vc/v.c -lm -lpthread -ldl
./v1 -no-parallel -cc cc -gc boehm -d use_bundled_libgc -o v2 cmd/v
./v2 -cc cc -gc boehm -d use_bundled_libgc -o v cmd/v
./v version
echo "$root/v" >> "$GITHUB_PATH"
echo "VMARKDOWN_DIR=$root/vmarkdown" >> "$GITHUB_ENV"
