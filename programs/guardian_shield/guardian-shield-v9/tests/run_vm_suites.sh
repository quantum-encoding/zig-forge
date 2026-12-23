#!/usr/bin/env bash
# run_vm_suites.sh - load the shield with the policy each older suite expects
# and run it: bypass, supply-chain and attacker simulation. VM ONLY.
#
#   sudo GS_VM_TEST=1 tests/run_vm_suites.sh <dir with loader and .bpf.o>
#
# Run from an unprivileged account through sudo. Exit status 0 = all passed.
set -uo pipefail
[ "${GS_VM_TEST:-}" = 1 ] || { echo "REFUSING: VM only. Set GS_VM_TEST=1." >&2; exit 3; }
U="${SUDO_USER:-}"
[ "$(id -u)" = 0 ] && [ -n "$U" ] && [ "$U" != root ] || { echo "run with sudo from an unprivileged account" >&2; exit 2; }
BUILD="$(cd "${1:?usage: $0 <build output dir>}" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
H="$(getent passwd "$U" | cut -d: -f6)"
I=/opt/gs-vm-suites
PIN=/sys/fs/bpf/gs_vm_suites
LOADER="$I/guardian_shield_loader"
LOADER_PID=""

rm -rf "$I"; install -d -m 0755 "$I"
install -m 0755 "$BUILD/guardian_shield_loader" "$BUILD/gs_bypass_test" "$I/"
install -m 0644 "$BUILD/guardian_shield.bpf.o" "$I/"

unload() {
    [ -f "$I/config.json" ] && "$LOADER" "$I/config.json" --unpin >/dev/null 2>&1
    [ -n "$LOADER_PID" ] && kill "$LOADER_PID" 2>/dev/null
    LOADER_PID=""
}
trap unload EXIT

load() {  # load '<json policy>'
    printf '%s' "$1" | jq --arg pin "$PIN" --arg l "$LOADER" \
        '. + {pin_dir:$pin, log_file:"/run/gs_vm_suites.jsonl", trusted_exes:[$l], agent_exes:["claude"]}' > "$I/config.json"
    rm -f /run/gs_vm_suites.jsonl.stats
    "$LOADER" "$I/config.json" > "$I/loader.log" 2>&1 &
    LOADER_PID=$!
    # The status snapshot is what the bypass suite checks first.
    for _ in $(seq 1 400); do
        [ -s /run/gs_vm_suites.jsonl.stats ] && return 0
        kill -0 "$LOADER_PID" 2>/dev/null || break
        sleep 0.3
    done
    cat "$I/loader.log" >&2; echo "loader did not come up" >&2; exit 4
}

RC=0
report() { if [ "$2" = 0 ]; then echo "##### $1: PASS"; else echo "##### $1: FAIL (rc=$2)"; RC=1; fi; }

echo "##### bypass suite"
load "$(jq -n --arg p "$H/gs_test_protected" '{protected_paths:[$p]}')"
runuser -u "$U" -- env HOME="$H" GS_LOADER="$LOADER" GS_CONFIG="$I/config.json" GS_BYPASS_BIN="$I/gs_bypass_test" \
    bash "$HERE/run_bypass_suite.sh" "$H/gs_test_protected" "$H/gs_test_scratch"
report "bypass suite" $?
unload

echo "##### supply-chain simulation"
runuser -u "$U" -- env HOME="$H" GS_VM_TEST=1 bash "$HERE/supplychain_sim.sh" --setup
load "$(jq -n --arg h "$H" '{credential_paths:[$h+"/.ssh",$h+"/.aws",$h+"/.config/gh",$h+"/.git-credentials"],
    build_exes:["npm","pnpm","yarn"], enforce_egress:true}')"
runuser -u "$U" -- env HOME="$H" GS_VM_TEST=1 bash "$HERE/supplychain_sim.sh" --attack
report "supply-chain simulation" $?
unload

echo "##### attacker simulation (hardening mode)"
export GS_PIN_DIR="$PIN" GS_SHIELD_DIR="$I" GS_SSH_DIR="$H/.ssh" GS_CLAUDE_DIR="$H/.claude"
bash "$HERE/attacker_sim.sh" --setup
load "$(jq -n --arg h "$H" --arg pin "$PIN" --arg i "$I" '{hardening_mode:true,
    critical_paths:[$pin,$i,$h+"/.ssh",$h+"/.claude","/etc/sudoers.d","/boot"]}')"
runuser -u "$U" -- env HOME="$H" GS_VM_TEST=1 GS_PIN_DIR="$PIN" GS_SHIELD_DIR="$I" GS_SSH_DIR="$H/.ssh" GS_CLAUDE_DIR="$H/.claude" \
    bash "$HERE/attacker_sim.sh" --attack
report "attacker simulation" $?
unload
exit $RC
