#!/bin/sh
# Rebuild every scenario's inputs and record its goldens.
#   record_all.sh RUST_AGENT FFI_DRIVER AGENT_LAUNCHER [SCENARIO ...]
# Needs port 8000 free for the adk_* scenarios (the launcher's `splash` provider).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
agent=$1 ffi=$2 launcher=$3
shift 3
python3 -I "$here/build_scenarios.py" "$@" >/dev/null
if [ $# -eq 0 ]; then
  set -- $(cd "$here/../scenarios" && ls)
fi
for s in "$@"; do
  python3 -I "$here/run_scenario.py" "$here/../scenarios/$s" --binary "$agent" \
    --ffi-driver "$ffi" --launcher "$launcher"
done
