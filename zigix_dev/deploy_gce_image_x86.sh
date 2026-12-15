#!/bin/bash
# Build, package, and deploy Zigix as a native GCE custom image (x86_64).
#
# Mirrors deploy_gce_image.sh (aarch64): GPT disk with FAT32 ESP + ext4 root.
# ESP layout: /EFI/BOOT/BOOTX64.EFI + /zigix/zigix (see bootloader_x86).
#
# Usage:
#   ./deploy_gce_image_x86.sh              # Full: build + package + upload + create image
#   ./deploy_gce_image_x86.sh build        # Build kernel + bootloader + disk image
#   ./deploy_gce_image_x86.sh package      # Create tar.gz from existing disk.raw
#   ./deploy_gce_image_x86.sh upload       # Upload to GCS + create image
#   ./deploy_gce_image_x86.sh test-qemu    # Boot disk.raw locally in QEMU + OVMF
#
# Environment:
#   BUCKET    — GCS bucket for image upload (default: YOUR_BUCKET)
#   IMAGE     — GCE image name (default: zigix-x86-YYYYMMDD-HHMMSS)
#   ZONE      — GCE zone (default: europe-west4-a)

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

PROJECT="${PROJECT:-YOUR_PROJECT_ID}"
BUCKET="${BUCKET:-YOUR_BUCKET}"
IMAGE="${IMAGE:-zigix-x86-$(date +%Y%m%d-%H%M%S)}"
ZONE="${ZONE:-europe-west4-a}"

KERNEL=zig-out/bin/zigix
BOOTLOADER=bootloader_x86/zig-out/bin/BOOTX64.efi
EXT4_IMG=ext4-x86.img
DISK_RAW=disk.raw
TARBALL=zigix-x86.tar.gz

ACTION="${1:-full}"

build_all() {
    echo "========================================"
    echo "  Zigix GCE Image Builder (x86_64)"
    echo "========================================"
    echo ""

    # Step 1: Build kernel (x86_64 is the default arch)
    echo "[1/5] Building x86_64 kernel..."
    zig build
    echo "       Kernel: $(ls -lh $KERNEL | awk '{print $5}')"

    # Step 2: Build UEFI bootloader
    echo "[2/5] Building UEFI bootloader (BOOTX64.efi)..."
    (cd bootloader_x86 && zig build)
    echo "       Bootloader: $(ls -lh $BOOTLOADER | awk '{print $5}')"

    # Step 3: Build userspace (plain zig build — unsuffixed x86 binaries)
    echo "[3/5] Building userspace..."
    EXTRA_DIR=$(mktemp -d)
    # Guardian-shield-safe cleanup: rename into scratch instead of rm -rf
    trap 'mv "$EXTRA_DIR" "${TMPDIR:-/tmp}/zigix-x86-extra-old.$$" 2>/dev/null || true' EXIT

    for prog in zsh zinit zlogin zping zcurl zgrep zhttpd zyes zconform; do
        src="$SCRIPT_DIR/userspace/$prog"
        (cd "$src" && zig build) || { echo "ERROR: userspace/$prog failed to build" >&2; exit 1; }
        cp "$src/zig-out/bin/$prog" "$EXTRA_DIR/$prog"
    done
    # Prebuilt binaries from outside this tree (ZIGIX_EXTRA_BINS=<dir>): each
    # file lands in /bin under its own name.
    if [ -n "${ZIGIX_EXTRA_BINS:-}" ]; then
        [ -d "$ZIGIX_EXTRA_BINS" ] || { echo "ERROR: ZIGIX_EXTRA_BINS=$ZIGIX_EXTRA_BINS is not a directory" >&2; exit 1; }
        for f in "$ZIGIX_EXTRA_BINS"/*; do
            [ -f "$f" ] && cp "$f" "$EXTRA_DIR/$(basename "$f")"
        done
    fi
    echo "       $(ls "$EXTRA_DIR" 2>/dev/null | wc -l | tr -d ' ') binaries"

    echo "[4/5] Creating ext4 root filesystem..."
    SHELL_BIN="$EXTRA_DIR/zsh"
    if [ -f "$SHELL_BIN" ]; then
        python3 make_ext4_img.py "$EXT4_IMG" "$SHELL_BIN" "$EXTRA_DIR"
    else
        python3 make_ext4_img.py "$EXT4_IMG"
    fi
    echo "       Root FS: $(ls -lh $EXT4_IMG | awk '{print $5}')"

    # Step 4: Create GPT disk image
    echo "[5/5] Creating GPT disk image..."
    python3 make_gce_disk.py "$DISK_RAW" "$BOOTLOADER" "$KERNEL" "$EXT4_IMG" --arch=x86_64
    echo "       Disk: $(ls -lh $DISK_RAW | awk '{print $5}')"
}

package_image() {
    echo "=== Packaging disk image ==="
    if [ ! -f "$DISK_RAW" ]; then
        echo "ERROR: $DISK_RAW not found. Run 'build' first."
        exit 1
    fi
    tar -czf "$TARBALL" "$DISK_RAW"
    echo "    Archive: $(ls -lh $TARBALL | awk '{print $5}')"
}

upload_image() {
    echo "=== Uploading to GCS ==="
    echo "  Uploading $TARBALL..."
    gcloud storage cp "$TARBALL" "gs://$BUCKET/$IMAGE.tar.gz" --project="$PROJECT"

    echo "  Creating GCE image: $IMAGE..."
    gcloud compute images create "$IMAGE" \
        --project="$PROJECT" \
        --source-uri="gs://$BUCKET/$IMAGE.tar.gz" \
        --guest-os-features=UEFI_COMPATIBLE,GVNIC \
        --architecture=X86_64 \
        --description="Zigix x86_64 bare-metal OS ($(date +%Y-%m-%d))"

    echo ""
    echo "    Image created: $IMAGE"
}

test_qemu_uefi() {
    echo "=== Testing UEFI boot locally (QEMU + OVMF) ==="
    if [ ! -f "$DISK_RAW" ]; then
        echo "ERROR: $DISK_RAW not found. Run 'build' first."
        exit 1
    fi

    UEFI_FW=""
    for fw in /usr/share/edk2/x64/OVMF.4m.fd /usr/share/OVMF/OVMF.fd \
              /usr/share/edk2/ovmf/OVMF.fd /usr/share/qemu/OVMF.fd; do
        [ -f "$fw" ] && UEFI_FW="$fw" && break
    done
    if [ -z "$UEFI_FW" ]; then
        echo "ERROR: OVMF firmware not found (install edk2-ovmf)"
        exit 1
    fi
    echo "  Firmware: $UEFI_FW"
    echo "  Press Ctrl-A X to exit QEMU"
    echo ""

    qemu-system-x86_64 \
        -cpu Haswell \
        -m 2G \
        -smp 2 \
        -bios "$UEFI_FW" \
        -drive file="$DISK_RAW",format=raw,if=virtio \
        -serial mon:stdio \
        -display none \
        -no-reboot
}

case "$ACTION" in
    full)
        build_all
        package_image
        upload_image
        ;;
    build)
        build_all
        ;;
    package)
        package_image
        ;;
    upload)
        package_image
        upload_image
        ;;
    test-qemu)
        test_qemu_uefi
        ;;
    *)
        echo "Zigix GCE Image Deploy (x86_64)"
        echo ""
        echo "Usage: $0 [full|build|package|upload|test-qemu]"
        echo ""
        echo "Environment:"
        echo "  BUCKET=$BUCKET"
        echo "  IMAGE=$IMAGE"
        echo "  ZONE=$ZONE"
        exit 1
        ;;
esac
