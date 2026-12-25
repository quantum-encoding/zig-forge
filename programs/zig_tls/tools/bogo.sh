#!/usr/bin/env bash
# Run BoringSSL's TLS test runner (BoGo) against zig_tls.
#
#   tools/bogo.sh <work-dir> [runner flags, e.g. -test 'Resume-Server*']
#
# <work-dir> is outside the repository: BoringSSL (about 10 MB, test directories only), the Go
# module cache and the results go there. Needs git, go and the forge's Zig ($ZIG, or
# ~/.local/zig-0.17.0-p2/zig). Exits non-zero if any test fails.
set -euo pipefail

COMMIT=9ad24e37bd811266de61a78e96e79b115c74ce1a
URL=https://boringssl.googlesource.com/boringssl
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mkdir -p "${1:?usage: tools/bogo.sh <work-dir> [runner flags]}" && cd "$1" && pwd -P)"
shift
ZIG="${ZIG:-$HOME/.local/zig-0.17.0-p2/zig}"

if [ ! -d "$WORK/boringssl/.git" ]; then
  git init -q "$WORK/boringssl"
  git -C "$WORK/boringssl" remote add origin "$URL"
  git -C "$WORK/boringssl" sparse-checkout set ssl/test util
fi
# Git checks the content against the commit id, so the pin is the integrity check.
if [ "$(git -C "$WORK/boringssl" rev-parse -q --verify HEAD || true)" != "$COMMIT" ]; then
  git -C "$WORK/boringssl" fetch -q --depth 1 --filter=blob:none origin "$COMMIT"
  git -C "$WORK/boringssl" checkout -q --detach "$COMMIT"
fi
export GOPATH="$WORK/gopath" GOCACHE="$WORK/gocache" GOFLAGS=-p=4
if [ ! -x "$WORK/runner-$COMMIT" ]; then
  (cd "$WORK/boringssl/ssl/test/runner" && go test -c -o "$WORK/runner-$COMMIT" .)
fi

(cd "$HERE" && "$ZIG" build bogo-shim -j4)
cd "$WORK/boringssl/ssl/test/runner"
status=0
"$WORK/runner-$COMMIT" -shim-path "$HERE/zig-out/bin/zig-tls-bogo-shim" -shim-config "$HERE/tools/bogo_config.json" \
  -allow-unimplemented -num-workers "${BOGO_WORKERS:-8}" -pipe "$@" > "$WORK/bogo.log" 2>&1 || status=$?
grep -E '^FAILED' "$WORK/bogo.log" || true
for r in PASSED FAILED UNIMPLEMENTED; do
  printf '%s %s\n' "$r" "$(grep -c "^$r" "$WORK/bogo.log" || true)"
done
echo "details: $WORK/bogo.log"
exit "$status"
