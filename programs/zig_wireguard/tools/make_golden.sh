#!/usr/bin/env bash
# Records vectors/wireguard-go.json from a wireguard-go checkout (fresh keys each time).
#   tools/make_golden.sh <wireguard-go checkout> <out.json>
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
out="$(realpath -m "$2")"
cp "$here/golden_wireguard_go_test.go.txt" "$1/device/golden_test.go"
cd "$1"
GOLDEN_OUT="$out" go test ./device -run '^TestGolden$' -count=1
