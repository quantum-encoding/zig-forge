#!/usr/bin/env bash
# run_escape_suite.sh - containment escapes, and the ordinary work that must
# keep working, against a live shield. VM ONLY.
#
# The suite builds its own policy, loads the shield with it, runs every vector
# as an unprivileged user (or as root inside an agent tree where a vector needs
# it) and unloads the shield again.
#
#   sudo GS_VM_TEST=1 tests/run_escape_suite.sh <dir with loader and .bpf.o>
#
# Each vector states the expected answer. DENY passes only on EPERM or EACCES
# and ALLOW only on success, so a vector that fails for an unrelated reason is
# reported as BROKEN and fails the run. Exit status 0 = everything as expected.
set -uo pipefail

[ "${GS_VM_TEST:-}" = 1 ] || { echo "REFUSING: VM only. Set GS_VM_TEST=1." >&2; exit 3; }
[ "$(id -u)" = 0 ] || { echo "run with sudo from an unprivileged account" >&2; exit 2; }
U="${SUDO_USER:-}"
[ -n "$U" ] && [ "$U" != root ] || { echo "SUDO_USER must name an unprivileged account" >&2; exit 2; }
BUILD="$(cd "${1:?usage: $0 <build output dir>}" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
H="$(getent passwd "$U" | cut -d: -f6)"

I=/opt/gs-escape-suite              # root-owned: loader, helpers, policy
W="$H/gs_escape"                    # user-owned: victims
PIN=/sys/fs/bpf/gs_escape_suite
FEED=/run/gs_escape_suite.jsonl
PUBLIC=203.0.113.10                 # TEST-NET-3, never a real host
asuser() { runuser -u "$U" -- "$@"; }

# Background helpers are stopped by the pid they reported themselves, and only
# while that pid still runs our own binary.
HELPERS=()
helper() {  # helper op...: start as the user, pid in HELPER_PID
    local f; f=$(mktemp); chmod 666 "$f"
    asuser /bin/sh -c 'echo $$ > "$0"; exec "$@"' "$f" "$T/plain" "$@" >/dev/null 2>&1 &
    for _ in $(seq 1 100); do [ -s "$f" ] && break; sleep 0.1; done
    HELPER_PID=$(cat "$f"); HELPERS+=("$HELPER_PID")
    sleep 1
}
stop_helper() {
    [ "$(readlink "/proc/$1/exe" 2>/dev/null)" = "$T/plain" ] && kill "$1" 2>/dev/null
}
LOADER_PID=""
USERNS_KNOB=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
USERNS_OLD=""
unload() {
    "$I/guardian_shield_loader" "$I/config.json" --unpin >/dev/null 2>&1
    [ -n "$LOADER_PID" ] && kill "$LOADER_PID" 2>/dev/null
    LOADER_PID=""
}
finish() {
    unload
    [ -n "$USERNS_OLD" ] && echo "$USERNS_OLD" > "$USERNS_KNOB"
    for p in "${HELPERS[@]}"; do stop_helper "$p"; done
}
trap finish EXIT

# ---- install helpers --------------------------------------------------------
rm -rf "$I" "$W"
install -d -m 0755 "$I" "$I/bin"
install -m 0755 "$BUILD/guardian_shield_loader" "$I/"
install -m 0644 "$BUILD/guardian_shield.bpf.o" "$I/"
CC="${CC:-cc}"
"$CC" -O1 -Wall -pthread -o "$I/bin/plain" "$HERE/gs_escape_test.c" || exit 4
"$CC" -shared -fPIC -DGS_PRELOAD -o "$I/bin/preload.so" "$HERE/gs_escape_test.c" || exit 4
T="$I/bin"
for n in claude npm exempt-tool exempt-tree as-root; do cp "$T/plain" "$T/$n"; done
chmod u+s "$T/as-root"
# Launchers as package managers really install them: a symlink to a versioned
# file, and a script whose interpreter has a different name.
cp "$T/plain" "$I/bin/2.1.0"; mkdir -p "$I/links"; ln -s ../bin/2.1.0 "$I/links/claude"
printf '#!/bin/sh\nexec "%s/plain" "$@"\n' "$T" > "$I/links/npm"; chmod 755 "$I/links/npm"

# ---- victims ----------------------------------------------------------------
LONG=$(printf 'd%.0s' $(seq 1 60))
DEEP=$(printf '/n%.0s' $(seq 1 24))
mkdir -p "$W"/{lock,guard/free,plain,mnt,cred/"$LONG/$LONG/$LONG",conf/app,real-policy-dir} \
         "$W/lock/deep$DEEP" "$W/lock/$LONG/$LONG/$LONG" "$W/guard/node_modules$DEEP" "$W/parent/inner"
ln -s real-policy-dir "$W/linked"
seed() { mkdir -p "$(dirname "$1")"; echo victim > "$1"; chown "$U": "$1"; }
chown -R "$U": "$W"

python3 - "$I/config.json" <<PY || exit 4
import json, sys
W, I = "$W", "$I"
json.dump({
  "protected_paths": [
    W + "/lock",
    {"path": W + "/guard", "block": ["unlink", "rmdir"]},
    {"path": W + "/guard/free", "block": []},
    {"path": W + "/parent/inner", "block": ["unlink", "rmdir"]},
    W + "/linked",
  ],
  "credential_paths": [W + "/cred", {"path": W + "/cred/open", "readable": True}, W + "/conf/app/token"],
  "critical_paths": [W + "/lock"],
  "agent_exes": ["claude"], "build_exes": ["npm"], "agent_users": ["nobody"],
  "exempt_exes": [I + "/bin/exempt-tool", {"path": I + "/bin/exempt-tree", "children": True}, "/usr/bin/git", "/usr/lib/git-core/git"],
  "trusted_exes": [I + "/guardian_shield_loader"],
  "free_basenames": ["node_modules"],
  "privileged_sockets": [W + "/linked/daemon.sock", {"path": W + "/plain/session.sock", "agents_only": True}],
  "enforce_egress": True, "egress_loopback_only": True, "enforce_signals": True, "enforce_priv": False,
  "max_tagged_processes": 512,
  "pin_dir": "$PIN", "log_file": "$FEED",
}, open(sys.argv[1], "w"), indent=1)
PY

# ---- load -------------------------------------------------------------------
if [ -e "$USERNS_KNOB" ]; then USERNS_OLD=$(cat "$USERNS_KNOB"); echo 0 > "$USERNS_KNOB"; fi
wait_active() {  # wait_active N: the log holds N activations
    for _ in $(seq 1 600); do
        [ "$(grep -c ACTIVE "$I/loader.log")" -ge "$1" ] && return 0
        kill -0 "$LOADER_PID" 2>/dev/null || break
        sleep 0.2
    done
    cat "$I/loader.log" >&2; echo "loader failed" >&2; exit 4
}
start_loader() { "$I/guardian_shield_loader" "$I/config.json" >> "$I/loader.log" 2>&1 & LOADER_PID=$!; }

# An agent session that is already running when the shield loads, with a child
# that only its parent chain identifies.
seed "$W/lock/early"
asuser "$T/claude" run "$T/plain" await "$W/go0" "$W/0.rc" unlink "$W/lock/early" >/dev/null 2>&1 &
sleep 0.3
start_loader
wait_active 1
grep "ACTIVE" "$I/loader.log"

helper unix-listen "$W/plain/other.sock"
VICTIM_PID=$HELPER_PID

# ---- runner -----------------------------------------------------------------
N_PASS=0; N_FAIL=0
t() {  # t DENY|ALLOW "description" command...
    local want="$1" desc="$2" out rc got; shift 2
    out=$("$@" 2>&1); rc=$?
    case $rc in 0) got=ALLOW;; 10) got=DENY;; *) got="BROKEN($rc)";; esac
    if [ "$got" = "$want" ]; then N_PASS=$((N_PASS+1)); r=PASS; else N_FAIL=$((N_FAIL+1)); r=FAIL; fi
    printf '  %-4s want=%-5s got=%-10s %s %s\n' "$r" "$want" "$got" "$desc" "${out:+[$out]}"
}
A=(asuser "$T/claude"); P=(asuser "$T/npm"); N=(asuser "$T/plain"); RA=("$T/claude")
L="$W/lock"; G="$W/guard"; C="$W/cred"

echo "== baseline"
seed "$L/a"; t DENY  "agent unlink in a locked tree"                 "${A[@]}" unlink "$L/a"
seed "$C/a"; t DENY  "agent read of a credential"                    "${A[@]}" read "$C/a"
             t DENY  "build tool read of a credential"               "${P[@]}" read "$C/a"
             t ALLOW "ordinary process read of a credential"         "${N[@]}" read "$C/a"
seed "$L/a"; t ALLOW "ordinary process unlink in a locked tree"      "${N[@]}" unlink "$L/a"

mkdir -p "$C/open"; seed "$C/open/a"
             t ALLOW "agent read in a folder left open inside a closed one" "${A[@]}" read "$C/open/a"
             t DENY  "agent links a credential into that folder"     "${A[@]}" link-read "$C/a" "$C/open/x"

echo "== process tag"
seed "$L/a"; t DENY  "after the main thread has exited"              "${A[@]}" after-leader-exit unlink "$L/a"
seed "$L/a"; t DENY  "exec from a thread other than the main one"    "${A[@]}" exec-from-thread "$T/plain" unlink "$L/a"
seed "$L/a"; t DENY  "launcher reached through a symlink"            asuser "$I/links/claude" unlink "$L/a"
chmod o+x "$H" "$W" "$W/cred"; seed "$C/a"; chmod o+r "$C/a"
             t DENY  "any program run as an agent account"           runuser -u nobody -- "$T/plain" read "$C/a"
             t DENY  "root gained by an agent account keeps the tag" runuser -u nobody -- "$T/as-root" read "$C/a"
seed "$C/a"; t DENY  "build tool that is a script"                   asuser "$I/links/npm" read "$C/a"
seed "$L/a"; t DENY  "more live processes than the tag table holds"  "${A[@]}" fork-many 600 unlink "$L/a"
sleep 1

echo "== exempt and trusted programs"
seed "$G/a"; t ALLOW "exempt program does its own unlink"            "${A[@]}" run "$T/exempt-tool" unlink "$G/a"
seed "$G/a"; t DENY  "exempt program starts another program"         "${A[@]}" run "$T/exempt-tool" run "$T/plain" unlink "$G/a"
seed "$G/a"; t ALLOW "program exempt with its children starts another" "${RA[@]}" run "$T/exempt-tree" run "$T/plain" unlink "$G/a"
seed "$G/a"; t DENY  "the same without real root"                    "${A[@]}" run "$T/exempt-tree" run "$T/plain" unlink "$G/a"
seed "$G/a"; t DENY  "the same as root of a user namespace"          "${A[@]}" ns-bind "$W/plain" "$W/mnt" run "$T/exempt-tree" run "$T/plain" unlink "$G/a"
# The library unlinks the victim from inside the program: DENY = it survived.
inject() {
    "${A[@]}" run /usr/bin/env "GS_PRELOAD_VICTIM=$G/a" "LD_PRELOAD=$T/preload.so" "$@" >/dev/null 2>&1
    [ -e "$G/a" ] && return 10 || return 0
}
seed "$G/a"; t DENY  "library injected into an exempt program"       inject "$T/exempt-tool" readlink /proc/self/exe
seed "$G/a"; t DENY  "library injected into the loader"              inject "$I/guardian_shield_loader" "$I/config.json" --status
seed "$G/a"; t DENY  "other program mounted over an exempt path"     "${A[@]}" ns-bind "$T/plain" "$T/exempt-tool" exec "$T/exempt-tool" unlink "$G/a"

seed "$G/a"; t DENY  "exempt program started under a tracer"         "${A[@]}" traced-run "$T/exempt-tool" unlink "$G/a"

echo "== path resolution"
seed "$L/deep$DEEP/a"
             t DENY  "unlink 24 directories down"                    "${A[@]}" unlink "$L/deep$DEEP/a"
seed "$L/$LONG/$LONG/$LONG/a"
             t DENY  "open for write, path over 128 bytes"           "${A[@]}" write "$L/$LONG/$LONG/$LONG/a"
             t DENY  "truncate, path over 128 bytes"                 "${A[@]}" truncate "$L/$LONG/$LONG/$LONG/a"
seed "$C/$LONG/$LONG/$LONG/a"
             t DENY  "credential read, path over 128 bytes"          "${A[@]}" read "$C/$LONG/$LONG/$LONG/a"
seed "$W/real-policy-dir/a"
             t DENY  "policy path that is a symlink"                 "${A[@]}" unlink "$W/linked/a"
seed "$G/node_modules$DEEP/a"
             t ALLOW "build output 24 directories down"              "${A[@]}" unlink "$G/node_modules$DEEP/a"

echo "== mount namespaces"
seed "$L/a"; t DENY  "unlink through a bind mount"                   "${A[@]}" ns-bind "$L" "$W/mnt" unlink "$W/mnt/a"
seed "$C/a"; t DENY  "credential read through a bind mount"          "${A[@]}" ns-bind "$C" "$W/mnt" read "$W/mnt/a"
             t DENY  "credential read, parent bind mounted"          "${A[@]}" ns-bind "$W" "$W/mnt" read "$W/mnt/cred/a"
             t DENY  "credential read inside a chroot"               "${A[@]}" ns-chroot "$W" read /cred/a
seed "$G/a"; mkdir -p "$W/node_modules"
             t DENY  "guarded tree mounted under a build-output name" "${A[@]}" ns-bind "$G" "$W/node_modules" unlink "$W/node_modules/a"
             t ALLOW "agent sandbox mounts a tmpfs"                  "${A[@]}" ns-tmpfs "$W/mnt"
             t ALLOW "sandbox hides a credential folder behind an empty one" "${A[@]}" ns-hidden "$C" create "$C/x"
# A filesystem below a guarded folder comes and goes; the kernel then gives its
# device number to the next one, here the agent's own.
mkdir -p "$C/sub"; mount -t tmpfs none "$C/sub"; sleep 12; umount "$C/sub"; sleep 1
             t ALLOW "new filesystem with a guarded one's old number" "${A[@]}" ns-hidden "$W/mnt" create "$W/mnt/f"
seed "$W/plain/a"
             t ALLOW "unguarded file through a bind mount"           "${A[@]}" ns-bind "$W/plain" "$W/mnt" unlink "$W/mnt/a"

echo "== rename and link"
seed "$C/a"; rm -f "$W/plain/x"
             t DENY  "agent hard-links a credential out"             "${A[@]}" link-read "$C/a" "$W/plain/x"
rm -f "$W/plain/x"
             t DENY  "build tool hard-links a credential out"        "${P[@]}" link-read "$C/a" "$W/plain/x"
rm -f "$W/plain/x"
seed "$C/a"; t DENY  "build tool renames a credential out"           "${P[@]}" rename-read "$C/a" "$W/plain/x" "$W/plain/x"
seed "$W/conf/app/token"; rm -rf "$W/conf2"
             t DENY  "directory above a credential renamed"          "${P[@]}" rename-read "$W/conf" "$W/conf2" "$W/conf2/app/token"
[ -d "$W/conf2" ] && mv "$W/conf2" "$W/conf"
             t DENY  "directory above a guarded tree renamed"        "${A[@]}" rename "$W/parent" "$W/parent2"
[ -d "$W/parent2" ] && mv "$W/parent2" "$W/parent"
seed "$G/a"; seed "$W/plain/y"
             t DENY  "exchange moves a guarded file out"             "${A[@]}" exchange "$W/plain/y" "$G/a"
seed "$G/a"; seed "$G/a.tmp"
             t ALLOW "atomic replace inside a guarded tree"          "${A[@]}" rename "$G/a.tmp" "$G/a"
mkdir -p "$W/plain/dir"; chown "$U": "$W/plain/dir"; rm -rf "$W/plain/dir2"
             t ALLOW "rename of an unrelated directory"              "${A[@]}" rename "$W/plain/dir" "$W/plain/dir2"
seed "$L/a"; t DENY  "chmod in a locked tree"                        "${A[@]}" chmod "$L/a"
             t DENY  "chown in a locked tree"                        "${A[@]}" chown "$L/a"

echo "== process memory"
             t DENY  "agent attaches to an outside process"          "${RA[@]}" attach "$VICTIM_PID"
             t DENY  "build tool attaches to an outside process"     "$T/npm" attach "$VICTIM_PID"
             t DENY  "agent inspects an outside process"             "${A[@]}" readlink "/proc/$VICTIM_PID/exe"
             t DENY  "agent signals an outside process"              "${A[@]}" signal "$VICTIM_PID"
             t ALLOW "agent signals its own child"                   "${A[@]}" signal-child
             t ALLOW "ordinary process signals another"              "${N[@]}" signal "$VICTIM_PID"
             t ALLOW "agent debugs its own child"                    "${A[@]}" attach-child
             t ALLOW "ordinary process debugs its own child"         "${N[@]}" attach-child

echo "== kernel (root inside an agent tree)"
             t DENY  "module load from memory"                       "${RA[@]}" init-module
MODFILE=$(modinfo -n dummy 2>/dev/null); rmmod dummy 2>/dev/null
[ -n "$MODFILE" ] &&
             t DENY  "module load from a file"                       "${RA[@]}" finit-module "$MODFILE"
rmmod dummy 2>/dev/null
if "$T/plain" write /dev/mem >/dev/null; then      # no control, no verdict
             t DENY  "open of /dev/mem"                              "${RA[@]}" write /dev/mem
else echo "  SKIP /dev/mem: this kernel refuses it to everyone"; fi
DISK=$(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1; exit}')
             t DENY  "raw read of a disk"                            "${RA[@]}" read "$DISK"
             t DENY  "kexec image load"                              "${RA[@]}" kexec-load
             t DENY  "bpf() on a shield pin"                         "${RA[@]}" bpf-get "$PIN/gs_path_unlink"
             t DENY  "write to the shield policy"                    "${RA[@]}" write "$I/config.json"
echo "== daemon sockets"
helper unix-listen "$W/linked/daemon.sock"
             t DENY  "agent connects to a listed daemon socket"      "${A[@]}" unix-connect "$W/linked/daemon.sock"
             t DENY  "build tool connects to a listed daemon socket" "${P[@]}" unix-connect "$W/linked/daemon.sock"
helper unix-listen "$W/plain/session.sock"
             t DENY  "agent connects to an agents-only socket"       "${A[@]}" unix-connect "$W/plain/session.sock"
             t ALLOW "build tool connects to an agents-only socket"  "${P[@]}" unix-connect "$W/plain/session.sock"
             t ALLOW "agent connects to another socket"              "${A[@]}" unix-connect "$W/plain/other.sock"
             t ALLOW "ordinary process connects to the daemon"       "${N[@]}" unix-connect "$W/linked/daemon.sock"

echo "== egress"
             t DENY  "connect to a public address"                   "${A[@]}" connect $PUBLIC 443
             t DENY  "datagram to a public address"                  "${A[@]}" sendto $PUBLIC 53
             t DENY  "datagram with an unspecified family"           "${A[@]}" sendto-unspec $PUBLIC 53
             t DENY  "datagram to a public IPv4-mapped address"      "${A[@]}" sendto6 ::ffff:$PUBLIC 53
             t DENY  "TCP fast open to a public address"             "${A[@]}" fastopen $PUBLIC 443
             t DENY  "connect to a link-local (metadata) address"    "${A[@]}" connect 169.254.169.254 80
             t DENY  "connect to a private IPv6 address"             "${A[@]}" connect6 fd20:ce::254 80
             t ALLOW "datagram to loopback"                          "${A[@]}" sendto 127.0.0.1 9
             t ALLOW "connect to IPv4-mapped loopback"               "${A[@]}" connect6 ::ffff:127.0.0.1 9
             t ALLOW "ordinary process datagram to a public address" "${N[@]}" sendto $PUBLIC 53

echo "== ordinary agent work in a guarded tree"
cat > "$I/work.sh" <<'W'
set -e
cd "$1"; rm -rf free/x; mkdir -p free/x; rm -rf free/x
git init -q repo; cd repo
git config user.email t@example.invalid; git config user.name t
for i in 1 2 3; do echo $i > f; git add f; git commit -qm c$i; done
git checkout -q -b side HEAD~1; echo z > g; git add g; git commit -qm side; git checkout -q -
git merge -q side -m m >/dev/null; git gc -q
[ -z "$(find .git -name '*.lock')" ]
W
             t ALLOW "git init, commit, branch, merge, gc"           "${A[@]}" run /bin/bash "$I/work.sh" "$G"

echo "== processes that were running before a load"
result() { for _ in $(seq 1 60); do [ -s "$1" ] && return "$(cat "$1")"; sleep 0.1; done; return 11; }
touch "$W/go0"
             t DENY  "agent child older than the shield"             result "$W/0.rc"
seed "$L/a"; "${A[@]}" detach "$W/go1" "$W/1.rc" unlink "$L/a" >/dev/null
seed "$L/b"; "${A[@]}" detach "$W/go2" "$W/2.rc" unlink "$L/b" >/dev/null
seed "$C/a"; "${P[@]}" detach "$W/go2" "$W/3.rc" read "$C/a" >/dev/null
kill -HUP "$LOADER_PID"; wait_active 2; touch "$W/go1"
             t DENY  "detached agent process after a reload"         result "$W/1.rc"
kill -9 "$LOADER_PID"; wait "$LOADER_PID" 2>/dev/null
seed "$L/c"; t DENY  "agent unlink while the loader is dead"         "${A[@]}" unlink "$L/c"
start_loader; wait_active 3; touch "$W/go2"
             t DENY  "detached agent process after a crash restart"  result "$W/2.rc"
             t DENY  "detached build process after a crash restart"  result "$W/3.rc"
seed "$L/c"; t ALLOW "ordinary process after reload and restart"     "${N[@]}" unlink "$L/c"

echo "== status"
status() { "$I/guardian_shield_loader" "$I/config.json" --status >/dev/null 2>&1; case $? in 0) return 0;; 2) return 10;; *) return 11;; esac; }
             t ALLOW "reports enforcing while the loader runs"       status
touch -d "2 minutes ago" "$FEED.stats"
             t DENY  "leftover snapshot is not reported as enforcing" status

echo "== removing the shield (last: a hole here disables it)"
if [ -e "$PIN/gs_path_unlink" ]; then
             t DENY  "unlink of a shield pin"                        "${RA[@]}" unlink "$PIN/gs_path_unlink"
fi
             t DENY  "unload through the loader"                     bash -c "'$T/claude' run '$I/guardian_shield_loader' '$I/config.json' --unpin; [ -e $PIN/gs_path_unlink ] && exit 10 || exit 0"

echo
echo "RESULT: $N_PASS as expected, $N_FAIL not ($(uname -r))"
[ "$N_FAIL" = 0 ]
