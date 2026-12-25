#!/usr/bin/env bash
# Run the whole sqllogictest corpus (all 622 scripts) and add up the counts.
#   git clone https://github.com/gregrahn/sqllogictest && git -C sqllogictest checkout c93ac416
#   zig build slt-tool && tools/slt.sh zig-out/bin/zig-sql-slt sqllogictest/test RESULT_DIR [JOBS]
set -euo pipefail
runner=$(realpath "$1") corpus=$(realpath "$2") out=$3 jobs=${4:-4}
mkdir -p "$out"
: > "$out/results.txt"
cd "$corpus"
export runner out
one() {
  local text
  text=$(timeout 1800 "$runner" "$1" 2>&1) || true
  # One line per script even when the runner was stopped: a script that dies is not lost.
  printf '%s %s\n' "$1" "$(grep '^TOTAL' <<<"$text" || echo "DIED")" | tee -a "$out/results.txt"
  if ! grep -q ' failed 0 ' <<<"$text"; then printf '%s\n' "$text" > "$out/$(tr / _ <<<"$1").log"; fi
}
export -f one
find . -name '*.test' | sort | xargs -P "$jobs" -I{} bash -c 'one "$1"' _ {}
awk '/DIED/ {died++} {scripts++; for (i = 1; i < NF; i++) { if ($i == "passed") p += $(i+1); if ($i == "failed") f += $(i+1); if ($i == "skipped") s += $(i+1) } }
  END { printf "scripts %d died %d passed %d failed %d skipped %d\n", scripts, died, p, f, s }' "$out/results.txt" | tee "$out/summary.txt"
