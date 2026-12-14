#!/usr/bin/env bash
#
# gce-http-battery.sh — HTTP load battery against a Zigix GCE test VM.
#
# Usage: tools/gce-http-battery.sh <ip> [label]
#
# Phases: sequential 30, concurrent 5x8, post-burst 10 (immediate),
# post-reap 10 (after 30s — TCP reaper horizon is 15s max), then a
# serial-console panic check if gcloud + VM name are available via
# TEST_VM/ZONE env.
#
set -u
IP="${1:?usage: gce-http-battery.sh <ip> [label]}"
LABEL="${2:-zigix}"
URL="http://$IP/www/index.html"

# One whole line per probe: see the note in gce-acceptance-test.sh.
probe() { timeout 6 curl -s "$URL" -o /dev/null -w '%{http_code}\n' 2>/dev/null || echo F; }
ok200() { [ "$(probe | head -1)" = 200 ]; }

seq_ok=0
for _ in $(seq 1 30); do ok200 && seq_ok=$((seq_ok+1)); done
echo "$LABEL sequential: $seq_ok/30"

conc_ok=0
for _ in 1 2 3 4 5; do
  R=$(for _ in $(seq 1 8); do probe & done; wait)
  n=$(printf '%s\n' "$R" | /usr/bin/grep -c '^200$')
  conc_ok=$((conc_ok+n))
  sleep 2
done
echo "$LABEL concurrent: $conc_ok/40"

post_ok=0
for _ in $(seq 1 10); do ok200 && post_ok=$((post_ok+1)); done
echo "$LABEL post-burst: $post_ok/10"

sleep 30
reap_ok=0
for _ in $(seq 1 10); do ok200 && reap_ok=$((reap_ok+1)); done
echo "$LABEL post-reap(30s): $reap_ok/10"

if [ -n "${TEST_VM:-}" ]; then
  ZONE="${ZONE:-europe-west4-a}"
  panics=$(gcloud compute instances get-serial-port-output "$TEST_VM" --zone="$ZONE" --port=1 2>/dev/null \
    | /usr/bin/grep -cE "PANIC|FATAL|DEADLOCK")
  echo "$LABEL serial panic/fatal/deadlock lines: $panics"
fi
