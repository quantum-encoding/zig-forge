#!/bin/bash
# Build every utility for this machine, with bounds checks (ReleaseSafe).
# Usage: [ZIG=path/to/zig] ./build-all.sh [--parallel N]
#    or: [ZIG=path/to/zig] ./build-all.sh --arch x86_64|aarch64 --out DIR [-j N]
# The second form builds the static Linux programs named in ship.txt into DIR/bin,
# with DIR/MANIFEST and DIR/SHA256SUMS; see dist.py.
# Exits with an error, and says why, when any utility fails to build.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

for arg in "$@"; do
    case "$arg" in --arch|--arch=*) exec python3 "$SCRIPT_DIR/dist.py" "$@" ;; esac
done

PARALLEL=4
if [[ "$1" == "--parallel" ]] && [[ -n "$2" ]]; then
    PARALLEL=$2
fi

# All utilities
utilities=()
for f in z*/build.zig; do utilities+=("${f%%/*}"); done

failed=()
total=${#utilities[@]}

echo "Building $total utilities with $PARALLEL parallel jobs..."
echo ""

build_util() {
    local util=$1
    if [[ -d "$util" ]]; then
        local log
        if log=$(cd "$util" && "$ZIG" build -Doptimize=ReleaseSafe 2>&1); then
            echo "  [OK] $util"
            return 0
        else
            echo "  [FAIL] $util: $(grep -m1 'error:' <<<"$log")"
            return 1
        fi
    fi
    return 1
}

export -f build_util
export ZIG="${ZIG:-zig}"

# Build in parallel, showing each result as it comes. Counting this run's results
# rather than files keeps an old program from hiding a failed build.
results=$(printf '%s\n' "${utilities[@]}" | xargs -P "$PARALLEL" -I {} bash -c 'build_util "$@"' _ {} | tee /dev/stderr || true)
success=$(grep -c '^  \[OK\]' <<<"$results" || true)
while read -r _ util _; do failed+=("${util%:}"); done < <(grep '^  \[FAIL\]' <<<"$results" || true)

echo ""
echo "========================================="
echo "Build complete: $success/$total succeeded"
if [[ ${#failed[@]} -gt 0 ]]; then
    echo "Failed: ${failed[*]}"
fi
echo "========================================="

# Calculate total size
total_size=$(du -ch */zig-out/bin/* 2>/dev/null | tail -1 | cut -f1)
echo "Total binary size: $total_size"

[[ $success -eq $total ]]
