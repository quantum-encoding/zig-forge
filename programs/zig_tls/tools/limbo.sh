#!/usr/bin/env bash
# Run x509-limbo's certificate chains (BetterTLS's among them) through zig_tls's `trust`.
#
#   tools/limbo.sh <work-dir>
#
# The file (40 MB) goes to <work-dir>, outside the repository. Cases judged otherwise on purpose
# are in tools/limbo_exceptions.txt; exits non-zero if any other differs.
set -euo pipefail
COMMIT=815c1fbd1e84768bfb7d4b830f358a3e234a0901
SHA256=5251fb2c621b3d3e46fb2ed618ee4a93097751479eb2d234306d487d99fac540
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mkdir -p "${1:?usage: tools/limbo.sh <work-dir>}" && cd "$1" && pwd -P)"
ZIG="${ZIG:-$HOME/.local/zig-0.17.0-p2/zig}"
sum() { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; }
[ -f "$WORK/limbo.json" ] || curl -sSfL -o "$WORK/limbo.json" "https://raw.githubusercontent.com/C2SP/x509-limbo/$COMMIT/limbo.json"
[ "$(sum "$WORK/limbo.json" | cut -d' ' -f1)" = "$SHA256" ] || { echo "limbo.json is not the pinned one" >&2; exit 1; }
(cd "$HERE" && "$ZIG" build limbo -Doptimize=ReleaseSafe --prefix "$WORK/out")
# The cases without a time of their own are for the time the file was made.
"$WORK/out/bin/zig-tls-limbo" "$WORK/limbo.json" "$(date -u +%s)" "$HERE/tools/limbo_exceptions.txt"
