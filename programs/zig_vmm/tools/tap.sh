#!/usr/bin/env bash
# Make the TAP devices the checks use, for this user: zvmm0 (tools/check_linux.py's net
# scenario) and zvmm1 (with it, one each for the two guests of tools/check_zigix.py).
set -euo pipefail
for i in 0 1; do
  [ -e /sys/class/net/zvmm$i ] && continue
  sudo ip tuntap add zvmm$i mode tap user "$(id -un)"
  sudo ip link set zvmm$i up
done
ip -o addr show dev zvmm0 | grep -q 10.77.0.1/24 || sudo ip addr add 10.77.0.1/24 dev zvmm0
