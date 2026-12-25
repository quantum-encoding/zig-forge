#!/usr/bin/env bash
# 4000 handshakes with random keys, prologues and payloads: zig_noise and
# github.com/flynn/noise v1.1.0 must produce the same bytes.   run.sh <zig> <work-dir>
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"; mkdir -p "$2"; work="$(cd "$2" && pwd -P)"
"$1" build-exe -OReleaseSafe -femit-bin="$work/driver" --cache-dir "$work/cache" \
  --dep zig_noise -Mroot="$here/driver.zig" -Mzig_noise="$here/../../src/root.zig"
cp "$here/main.go.txt" "$work/main.go"; cd "$work"
[ -f go.mod ] || { go mod init against_flynn; go get github.com/flynn/noise@v1.1.0; }
go run . ./driver
