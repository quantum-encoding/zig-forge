#!/usr/bin/env bash
#
# gce-image-test.sh — build a Zigix disk image, create a GCE custom image from
# it, boot a test instance, and stream its serial console.
#
# Run from the repo root on a workstation that is `gcloud auth login`'d as an
# owner of $PROJECT. See docs/BUILD_TEST_RUNBOOK.md for the full explanation.
#
# Usage:
#   tools/gce-image-test.sh --local         # build here, no build VM
#   ARCH=x86_64 tools/gce-image-test.sh --local
#   tools/gce-image-test.sh                 # build on $BUILD_VM (aarch64 host)
#   tools/gce-image-test.sh --no-boot       # build + create image only
#   tools/gce-image-test.sh --serial-only   # just re-read the current test VM serial
#
# Config via env (defaults are the known-good values from the runbook):
#   ARCH PROJECT ZONE BUILD_VM TEST_VM BUCKET REMOTE_DIR MACHINE_TYPE
#   BOOT_DISK_SIZE TAGS
#
# Both arches write ./disk.raw, so never run two --local builds in one checkout
# at the same time.
#
# Multi-agent convention (see BUILD_TEST_RUNBOOK.md): the build machine is
# SHARED — every agent must set its own REMOTE_DIR and TEST_VM so parallel
# runs don't clobber each other:
#   REMOTE_DIR=zigix-<agent> TEST_VM=zigix-test-<agent> tools/gce-image-test.sh
#
set -euo pipefail

ARCH="${ARCH:-aarch64}"
case "$ARCH" in
  aarch64) DEPLOY=deploy_gce_image.sh;     IMG_PREFIX=zigix-arm64; GCE_ARCH=ARM64;  DEFAULT_MACHINE=c4a-standard-1 ;;
  x86_64)  DEPLOY=deploy_gce_image_x86.sh; IMG_PREFIX=zigix-x86;   GCE_ARCH=X86_64; DEFAULT_MACHINE=c4d-standard-2 ;;
  *) echo "unknown ARCH: $ARCH (aarch64 or x86_64)" >&2; exit 2 ;;
esac

PROJECT="${PROJECT:-YOUR_PROJECT_ID}"
ZONE="${ZONE:-europe-west4-a}"
BUILD_VM="${BUILD_VM:-zigix-axion}"
TEST_VM="${TEST_VM:-zigix-test}"
BUCKET="${BUCKET:-YOUR_BUCKET}"
REMOTE_DIR="${REMOTE_DIR:-zigix}"        # per-agent build dir on the VM ($HOME/$REMOTE_DIR)
MACHINE_TYPE="${MACHINE_TYPE:-$DEFAULT_MACHINE}"
BOOT_DISK_SIZE="${BOOT_DISK_SIZE:-100GB}"
TAGS="${TAGS:-zigix-test}"               # the tcp:80 firewall rule targets this tag
# The random suffix keeps two runs started in the same second apart.
IMG="$IMG_PREFIX-$(date +%Y%m%d-%H%M%S)-$(printf '%04x' $RANDOM)"

DO_BOOT=1
SERIAL_ONLY=0
LOCAL=0
for a in "$@"; do
  case "$a" in
    --no-boot)     DO_BOOT=0 ;;
    --serial-only) SERIAL_ONLY=1 ;;
    --local)       LOCAL=1 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

ssh_vm() { gcloud compute ssh "$BUILD_VM" --project="$PROJECT" --zone="$ZONE" --quiet --command="$1"; }
say()    { printf '\n=== %s ===\n' "$*"; }

if [ "$SERIAL_ONLY" = 1 ]; then
  say "serial console: $TEST_VM"
  gcloud compute instances get-serial-port-output "$TEST_VM" \
    --project="$PROJECT" --zone="$ZONE" --port=1
  exit 0
fi

TARBALL="$(mktemp -d)/$IMG.tar.gz"

if [ "$LOCAL" = 1 ]; then
  # 1-4. Build kernel + disk image on this machine. Zig cross-compiles both
  # arches and the image builders are plain Python, so no build VM is involved.
  say "1/6 build $ARCH kernel + disk image locally ($(zig version))"
  bash "$DEPLOY" build

  # GCE documents GNU tar format for image tarballs. bsdtar (macOS) defaults to
  # pax and would add AppleDouble entries beside disk.raw.
  say "4/6 pack disk.raw"
  if tar --version 2>/dev/null | command grep -q bsdtar; then
    COPYFILE_DISABLE=1 tar --format=gnutar --no-xattrs -czf "$TARBALL" disk.raw
  else
    tar --format=oldgnu -Sczf "$TARBALL" disk.raw
  fi
  ls -lh "$TARBALL" | awk '{print "tarball: " $5}'
else
  # 1. Sync source (no artifacts) to the build machine.
  say "1/6 sync source -> $BUILD_VM:~/$REMOTE_DIR"
  tar czf - --exclude=.git --exclude=.zig-cache --exclude=zig-out \
            --exclude='*.raw' --exclude='*.img' --exclude='*.iso' --exclude='*.tar.gz' . \
    | ssh_vm "rm -rf ~/$REMOTE_DIR && mkdir -p ~/$REMOTE_DIR && tar xzf - -C ~/$REMOTE_DIR"

  # 2-3. Build kernel + disk image, then compress.
  say "2/6 build kernel + disk image on $BUILD_VM"
  ssh_vm "cd ~/$REMOTE_DIR && bash $DEPLOY build && tar -czf zigix-image.tar.gz disk.raw && ls -lh zigix-image.tar.gz | awk '{print \$5}'"

  # 4. Pull the tarball back.
  say "4/6 pull image tarball"
  gcloud compute scp "$BUILD_VM:~/$REMOTE_DIR/zigix-image.tar.gz" "$TARBALL" \
    --project="$PROJECT" --zone="$ZONE" --quiet
fi

# 5. Upload + create the GCE image (owner creds on the workstation).
say "5/6 upload + create image $IMG"
gcloud storage cp "$TARBALL" "gs://$BUCKET/$IMG.tar.gz" --project="$PROJECT"
gcloud compute images create "$IMG" --project="$PROJECT" \
  --source-uri="gs://$BUCKET/$IMG.tar.gz" \
  --guest-os-features=UEFI_COMPATIBLE,GVNIC --architecture="$GCE_ARCH" \
  --description="Zigix $ARCH test image $IMG"
rm -f "$TARBALL"

if [ "$DO_BOOT" = 0 ]; then
  echo "Image $IMG created. Skipping boot (--no-boot)."
  exit 0
fi

# 6. Replace the test instance and stream serial.
say "6/6 (re)create $TEST_VM ($MACHINE_TYPE) from $IMG"
gcloud compute instances delete "$TEST_VM" --project="$PROJECT" --zone="$ZONE" --quiet 2>/dev/null || true
until ! gcloud compute instances describe "$TEST_VM" --project="$PROJECT" --zone="$ZONE" \
        --format='value(name)' >/dev/null 2>&1; do sleep 3; done

gcloud compute instances create "$TEST_VM" --project="$PROJECT" --zone="$ZONE" \
  --machine-type="$MACHINE_TYPE" --image="$IMG" \
  --boot-disk-size="$BOOT_DISK_SIZE" --boot-disk-type=hyperdisk-balanced \
  --network-interface=nic-type=GVNIC,stack-type=IPV4_ONLY,subnet=default \
  --no-shielded-secure-boot --no-shielded-vtpm --no-shielded-integrity-monitoring \
  --maintenance-policy=TERMINATE --no-restart-on-failure \
  --metadata=serial-port-enable=TRUE --labels=purpose=zigix-test --tags="$TAGS"

say "waiting for boot (serial console)"
for _ in $(seq 1 30); do
  if gcloud compute instances get-serial-port-output "$TEST_VM" \
       --project="$PROJECT" --zone="$ZONE" --port=1 2>/dev/null | command grep -q 'login:'; then
    break
  fi
  sleep 4
done
gcloud compute instances get-serial-port-output "$TEST_VM" \
  --project="$PROJECT" --zone="$ZONE" --port=1

cat <<EOF

Done. Image: $IMG   Test VM: $TEST_VM
Re-read serial:  tools/gce-image-test.sh --serial-only
Interactive:     gcloud compute connect-to-serial-port $TEST_VM --zone=$ZONE
EOF
