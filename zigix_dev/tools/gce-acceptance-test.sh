#!/usr/bin/env bash
#
# gce-acceptance-test.sh — full acceptance test for a running Zigix GCE VM.
#
# Captures, to an on-disk results directory:
#   1. full boot serial console log
#   2. parsed boot self-test results (CPUs, filesystem, loopback, gvnic queues)
#   3. HTTP battery (sequential / concurrent / post-burst / post-reap recovery)
#   4. sustained concurrent-load hammer
#   5. a machine-readable summary line + PASS/FAIL verdict
#
# Usage:
#   tools/gce-acceptance-test.sh <vm-name> <arch-label> [out-dir]
#     e.g. tools/gce-acceptance-test.sh zigix-test-arm arm64 test-results/gce
#
# Env: PROJECT ZONE (defaults from the runbook). Requires gcloud + curl; the
# VM must already be RUNNING and tagged so the :80 firewall rule applies.
#
set -u
PROJECT="${PROJECT:-YOUR_PROJECT_ID}"
ZONE="${ZONE:-europe-west4-a}"
GREP=/usr/bin/grep

VM="${1:?usage: gce-acceptance-test.sh <vm-name> <arch-label> [out-dir]}"
ARCH="${2:?arch label required (e.g. arm64 / x86_64)}"
OUT="${3:-test-results/gce}"
mkdir -p "$OUT"

BOOT_LOG="$OUT/${VM}-boot.log"
SUMMARY="$OUT/${VM}-summary.txt"

say() { printf '\n=== %s ===\n' "$*"; }

IP=$(gcloud compute instances describe "$VM" --project="$PROJECT" --zone="$ZONE" \
      --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null)
if [ -z "$IP" ]; then echo "FATAL: $VM has no external IP (running?)" >&2; exit 2; fi

# ---- 1. boot serial log ----
say "capturing boot serial log -> $BOOT_LOG"
gcloud compute instances get-serial-port-output "$VM" --project="$PROJECT" \
  --zone="$ZONE" --port=1 2>/dev/null > "$BOOT_LOG"
echo "  $(wc -l < "$BOOT_LOG") lines"

# ---- 2. parse boot self-tests ----
# CPU count: aarch64 logs "[boot] N CPUs online"; x86 logs one "[smp] AP n online"
# per secondary — count those + 1 BSP.
cpus=$($GREP -oE '\[boot\] [0-9]+ CPUs online' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+' | head -1)
if [ -z "${cpus:-}" ]; then
  aps=$($GREP -c '\[smp\] AP [0-9]* online' "$BOOT_LOG")
  [ "$aps" -gt 0 ] && cpus=$((aps + 1))
fi
fs=$($GREP -oE '\[fs-test\] Results: [0-9]+/[0-9]+ passed' "$BOOT_LOG" | tail -1)
ext4=$($GREP -oE '\[ext4-test\] RESULTS: [0-9]+/[0-9]+ ALL PASS' "$BOOT_LOG" | tail -1)
# loopback: PASS / FAIL / (absent = not run)
if $GREP -q '\[loopback-test\] PASS' "$BOOT_LOG"; then loop=PASS
elif $GREP -q '\[loopback-test\] FAIL' "$BOOT_LOG"; then loop=FAIL
else loop=N/A; fi
# fpu-test: PASS / FAIL / (absent = image predates the test)
if $GREP -q '\[fpu-test\] PASS' "$BOOT_LOG"; then fpu=PASS
elif $GREP -q '\[fpu-test\] FAIL' "$BOOT_LOG"; then fpu=FAIL
else fpu=N/A; fi
fpu_detail=$($GREP -oE '\[fpu-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
# poll-test: PASS / FAIL / (absent = image predates the test)
if $GREP -q '\[poll-test\] PASS' "$BOOT_LOG"; then poll=PASS
elif $GREP -q '\[poll-test\] FAIL' "$BOOT_LOG"; then poll=FAIL
else poll=N/A; fi
poll_detail=$($GREP -oE '\[poll-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
# sentinel-test (http_sentinel's demo client): PASS / FAIL / (absent = not on the image)
if $GREP -q '\[sentinel-test\] PASS' "$BOOT_LOG"; then sentinel=PASS
elif $GREP -q '\[sentinel-test\] FAIL' "$BOOT_LOG"; then sentinel=FAIL
else sentinel=N/A; fi
# cow-test, uaccess-test: PASS / FAIL / (absent = image predates the test)
if $GREP -q '\[cow-test\] PASS' "$BOOT_LOG"; then cow=PASS
elif $GREP -q '\[cow-test\] FAIL' "$BOOT_LOG"; then cow=FAIL
else cow=N/A; fi
cow_detail=$($GREP -oE '\[cow-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
if $GREP -q '\[uaccess-test\] PASS' "$BOOT_LOG"; then uaccess=PASS
elif $GREP -q '\[uaccess-test\] FAIL' "$BOOT_LOG"; then uaccess=FAIL
else uaccess=N/A; fi
uaccess_detail=$($GREP -oE '\[uaccess-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
# nonblock-test, excl-test, sigkill-test, tty-test: PASS / FAIL / (absent = image predates the test)
for t in nonblock excl sigkill tty; do
  if $GREP -q "\[$t-test\] PASS" "$BOOT_LOG"; then v=PASS
  elif $GREP -q "\[$t-test\] FAIL" "$BOOT_LOG"; then v=FAIL
  else v=N/A; fi
  d=$($GREP -oE "\[$t-test\] Results: [0-9]+/[0-9]+" "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
  eval "${t}=\$v; ${t}_detail=\$d"
done
# Self-tests of programs from outside this tree (zig_db, zig_agent), run by
# zinit when the image carries them. Reported, not gated.
for t in zigdb zigagent; do
  if $GREP -q "\[$t-test\] PASS" "$BOOT_LOG"; then v=PASS
  elif $GREP -q "\[$t-test\] FAIL" "$BOOT_LOG"; then v=FAIL
  else v="not on image"; fi
  eval "${t}=\$v"
done
# zconform: system calls compared with what Linux answers. Reported, not gated.
conform=$($GREP -oE '\[conform-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
# kspace-test: the aarch64 kernel checks its own address-space layout at boot
# (kernel in the upper half, nothing of it in a process's half). x86_64 has no
# such test: N/A there.
if $GREP -q '\[kspace-test\] Results: [0-9]*/[0-9]* ALL PASS' "$BOOT_LOG"; then kspace=PASS
elif $GREP -q '\[kspace-test\] Results:' "$BOOT_LOG"; then kspace=FAIL
else kspace=N/A; fi
kspace_detail=$($GREP -oE '\[kspace-test\] Results: [0-9]+/[0-9]+' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+/[0-9]+')
# Fetches from the internet by hostname, plain and over TLS. Reported, not
# gated: they depend on the VM's route out and on a remote site.
if $GREP -q '\[sentinel-ext\] PASS' "$BOOT_LOG"; then ext_http=PASS
elif $GREP -q '\[sentinel-ext\] FAIL' "$BOOT_LOG"; then ext_http=FAIL
else ext_http=N/A; fi
if $GREP -q '\[sentinel-tls\] PASS' "$BOOT_LOG"; then ext_https=PASS
elif $GREP -q '\[sentinel-tls\] FAIL' "$BOOT_LOG"; then ext_https=FAIL
else ext_https=N/A; fi
# CPUs the fpu-test workers reported running on (absent = no getcpu / old image)
spread=$($GREP -oE '\[smp-spread\] user code ran on [0-9]+ CPUs' "$BOOT_LOG" | tail -1 | $GREP -oE '[0-9]+')
txq=$($GREP -c 'TX queue [0-9]* created' "$BOOT_LOG")
rxq=$($GREP -c 'RX queue [0-9]* created' "$BOOT_LOG")
login=$($GREP -c '^login:' "$BOOT_LOG")
faults=$($GREP -cE 'PANIC|Synchronous Exception|Recursive exception|DEADLOCK|KERNEL FAULT' "$BOOT_LOG")

# ---- 3. HTTP battery ----
# One whole line per probe, written by curl in one piece. Concurrent probes
# share a pipe: a status and its newline written separately interleave with
# the others' ("200200"), and the line count then under-reports successes.
probe() { timeout 6 curl -s "http://$IP/www/index.html" -o /dev/null -w '%{http_code}\n' 2>/dev/null || echo F; }
ok200() { [ "$(probe | head -1)" = 200 ]; }

say "HTTP battery against $IP"
seq_ok=0; for _ in $(seq 1 30); do ok200 && seq_ok=$((seq_ok+1)); done
conc_ok=0
for _ in 1 2 3 4 5; do
  R=$(for _ in $(seq 1 8); do probe & done; wait)
  conc_ok=$((conc_ok + $(printf '%s\n' "$R" | $GREP -c '^200$')))
  sleep 2
done
post_ok=0; for _ in $(seq 1 10); do ok200 && post_ok=$((post_ok+1)); done
sleep 30   # past the TCP reaper horizon (15s max)
reap_ok=0; for _ in $(seq 1 10); do ok200 && reap_ok=$((reap_ok+1)); done

# ---- 4. sustained hammer (90s, 4-way concurrent) ----
say "90s sustained load"
END=$((SECONDS+90)); ham_ok=0; ham_tot=0
while [ $SECONDS -lt $END ]; do
  R=$(for _ in 1 2 3 4; do probe & done; wait)
  ham_ok=$((ham_ok + $(printf '%s\n' "$R" | $GREP -c '^200$'))); ham_tot=$((ham_tot+4))
done

# faults again after load
gcloud compute instances get-serial-port-output "$VM" --project="$PROJECT" \
  --zone="$ZONE" --port=1 2>/dev/null > "$BOOT_LOG"
faults_after=$($GREP -cE 'PANIC|Synchronous Exception|Recursive exception|DEADLOCK|KERNEL FAULT' "$BOOT_LOG")

# ---- 5. verdict ----
verdict=PASS
[ "${login:-0}" -ge 1 ] || verdict=FAIL
[ "$seq_ok" -ge 28 ] || verdict=FAIL
[ "$conc_ok" -ge 36 ] || verdict=FAIL
[ $((ham_ok * 100)) -ge $((ham_tot * 95)) ] || verdict=FAIL
[ "$post_ok" -ge 8 ] || verdict=FAIL
[ "$reap_ok" -ge 8 ] || verdict=FAIL
[ "$faults_after" -eq 0 ] || verdict=FAIL
[ "$fpu" != FAIL ] || verdict=FAIL
[ "$poll" != FAIL ] || verdict=FAIL
[ "$sentinel" != FAIL ] || verdict=FAIL
[ "$cow" != FAIL ] || verdict=FAIL
[ "$uaccess" != FAIL ] || verdict=FAIL
[ "$nonblock" != FAIL ] || verdict=FAIL
[ "$excl" != FAIL ] || verdict=FAIL
[ "$sigkill" != FAIL ] || verdict=FAIL
[ "$tty" != FAIL ] || verdict=FAIL
[ "$kspace" != FAIL ] || verdict=FAIL
# With more than one CPU online, user code has to have run on more than one.
if [ -n "${spread:-}" ] && [ "${cpus:-1}" -gt 1 ] && [ "$spread" -lt 2 ]; then verdict=FAIL; fi

{
  echo "Zigix GCE acceptance — $VM ($ARCH) @ $IP"
  echo "date(utc-ish): captured this session"
  echo "--- boot self-tests ---"
  echo "CPUs online     : ${cpus:-?}"
  echo "filesystem      : ${fs:-MISSING}"
  echo "ext4 tests      : ${ext4:-MISSING}"
  echo "loopback TCP    : ${loop}"
  echo "SIMD state      : ${fpu} ${fpu_detail:-}"
  echo "user code on    : ${spread:-N/A} CPUs"
  echo "poll + sockets  : ${poll} ${poll_detail:-}"
  echo "memory after fork: ${cow} ${cow_detail:-}"
  echo "refused pointers: ${uaccess} ${uaccess_detail:-}"
  echo "O_NONBLOCK      : ${nonblock} ${nonblock_detail:-}"
  echo "O_EXCL          : ${excl} ${excl_detail:-}"
  echo "SIGKILL waiters : ${sigkill} ${sigkill_detail:-}"
  echo "console as a tty: ${tty} ${tty_detail:-}"
  echo "kernel half    : ${kspace} ${kspace_detail:-}"
  echo "zig_db / zig_agent self-tests (not gated): ${zigdb} / ${zigagent}"
  echo "syscalls as Linux answers (not gated): ${conform:-not on image}"
  echo "http_sentinel   : ${sentinel}"
  echo "internet (not gated): http by name ${ext_http}, https ${ext_https}"
  echo "gvnic queues    : TX=$txq RX=$rxq (multi-queue if >1 each)"
  echo "reached login:  : $([ "${login:-0}" -ge 1 ] && echo yes || echo NO)"
  echo "boot faults     : ${faults:-?}"
  echo "--- HTTP battery ---"
  echo "sequential      : $seq_ok/30"
  echo "concurrent 5x8  : $conc_ok/40"
  echo "post-burst      : $post_ok/10"
  echo "post-reap(30s)  : $reap_ok/10"
  echo "90s hammer      : $ham_ok/$ham_tot"
  echo "faults after load: $faults_after"
  echo "--- VERDICT: $verdict ---"
} | tee "$SUMMARY"

echo
echo "saved: $BOOT_LOG"
echo "saved: $SUMMARY"
[ "$verdict" = PASS ]
