#!/usr/bin/env bash
# Plays the Zig Device against wireguard-go's device package under Go's virtual clock
# (testing/synctest, Go 1.25 or later), and three components against wireguard-go's own.
#   run.sh <zig> <wireguard-go checkout> <work-dir> [seed]      RUNS=n: worlds or steps per test
# Changes the checkout: adds a test file, and turns off one finalizer that a bubble cannot run.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"; programs="$(cd "$here/../../.." && pwd -P)"
zig="$1"; go_tree="$(cd "$2" && pwd -P)"; mkdir -p "$3"; work="$(cd "$3" && pwd -P)"; export SEED="${4:-1}"
"$zig" build-exe -OReleaseSafe -femit-bin="$work/driver" --cache-dir "$work/cache" \
  --dep zig_wireguard -Mroot="$here/driver.zig" \
  --dep zig_noise -Mzig_wireguard="$programs/zig_wireguard/src/root.zig" -Mzig_noise="$programs/zig_noise/src/root.zig"
sed -i 's/^\(\s*\)runtime.SetFinalizer(/\1_ = runtime.NumCPU; func(any, any) {}(/' "$go_tree/device/channels.go"
cp "$here/audit_test.go.txt" "$go_tree/device/audit_test.go"
cd "$go_tree"; go test -c -o "$work/audit.test" ./device
cd device; export DRIVER="$work/driver"; pids=()
for t in Timers Hostile TwinResponder ReplayWindow AllowedIPs RateLimiter; do
  "$work/audit.test" -test.timeout 0 -test.run "^TestAudit$t\$" & pids+=($!)
done
bad=0; for p in "${pids[@]}"; do wait "$p" || bad=1; done; exit $bad
