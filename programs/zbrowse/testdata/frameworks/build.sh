#!/bin/bash
# build.sh [name…]: build the applications here again into their dist/, with the versions their
# lock files name. Needs node 22.17 or later and the network; the tests need neither.
set -euo pipefail
cd "$(dirname "$0")"
work=${ZBROWSE_FIXTURES:-$HOME/.cache/zbrowse-fixtures}
[ $# -gt 0 ] || set -- react svelte react-ssr sveltekit
for name; do
  mkdir -p "$work/$name"
  rsync -a --delete --exclude node_modules --exclude dist "$name/" "$work/$name/"
  (cd "$work/$name" && npm ci --ignore-scripts --no-audit --no-fund && npm run build)
  rsync -a --delete "$work/$name/dist/" "$name/dist/"
done
