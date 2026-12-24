#!/bin/bash
# Build all Zig libraries for Android (aarch64-linux-android).
# Usage: ./build-android-libs.sh                   # every library below
#        ./build-android-libs.sh quantum_crypto    # only the named ones (lib names, or
#                                                  # financial_engine / mempool_sniffer
#                                                  # for the native steps)
#
# Every archive is stamped (scripts/stamp-archive.sh) like the iOS, macOS and zsss
# ones: <lib>-source-id.txt and <lib>.a.sha256 beside it, so a consumer
# (quantum_vault's src-tauri/build.rs) can tell it is current and is the archive the
# stamp was written for. Until 2026-10-10 the Android archives were the only ones
# that carried no stamp (quantum_vault A4E49146).
#
# Mirror of build-ios-libs.sh — same lib set, same per-program directory
# layout, same `zig build-lib` invocation shape. Differences:
#
#   * Target: `aarch64-linux-android` (Zig 0.16 syntax) instead of
#     `aarch64-ios`. Zig bundles Bionic libc headers so we don't need
#     to thread the NDK sysroot through for static-lib output — the
#     NDK toolchain comes into play at link time, which the downstream
#     Tauri/cargo-ndk build handles.
#
#   * Output: per-program `<program>/zig-out/lib/android-arm64/` to
#     match what `src-tauri/build.rs`'s Android branch expects today.
#     (Could be moved to a central `programs/android-libs/android-arm64/`
#     to mirror the iOS central layout — see commit-message TODO.)
#
#   * NO Apple link check: Android uses lld, which never had ld64's
#     archive member alignment requirement.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# The Zig (scripts/zig-toolchain.sh): $ZIG, else the forge's patched install, else PATH;
# refused unless consumed archives may be built with it. Stamped as <lib>-toolchain.txt.
# shellcheck source=../scripts/zig-toolchain.sh
. "$SCRIPT_DIR/../scripts/zig-toolchain.sh"
forge_zig_require
SOURCE_ID="$SCRIPT_DIR/../scripts/zig-source-id.sh"
STAMP="$SCRIPT_DIR/../scripts/stamp-archive.sh"
# shellcheck source=../scripts/archives-aside.sh
. "$SCRIPT_DIR/../scripts/archives-aside.sh"

WANTED=("$@")
should_build() {
    [ ${#WANTED[@]} -eq 0 ] && return 0
    local w
    for w in "${WANTED[@]}"; do [ "$w" = "$1" ] && return 0; done
    return 1
}
ANDROID_TARGET="aarch64-linux-android"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

echo -e "${CYAN}=== Building Zig Libraries for Android ===${NC}"
echo -e "Zig: $ZIG ($ZIG_TOOLCHAIN_ID)"
echo -e "Target: $ANDROID_TARGET"
echo ""

SUCCESS=0
FAILED=0
SKIPPED=0
count() {
    case "$1" in
        0) SUCCESS=$((SUCCESS + 1)) ;;
        2) SKIPPED=$((SKIPPED + 1)) ;;
        *) FAILED=$((FAILED + 1)) ;;
    esac
}

# Build a single lib for android-arm64.
#
# Output goes to `<program>/zig-out/lib/android-arm64/lib<name>.a` to
# match `src-tauri/build.rs`'s expected path on Android. If we ever
# move to a central layout (like iOS's `programs/ios-libs/`), update
# both this script's OUTPUT_DIR and the build.rs lib_path helper.
build_lib() {
    local lib_name=$1
    local dir=$2
    local source=$3
    local full_dir="$SCRIPT_DIR/$dir"
    local output_dir="$full_dir/zig-out/lib/android-arm64"

    # A library that talks to servers keeps its safety checks.
    local mode=ReleaseSmall
    [ "$lib_name" = http_sentinel ] && mode=ReleaseSafe

    # `dir` may need modules its build.zig would supply: "name=path from programs/".
    local root_args=("$full_dir/$source")
    if [ -n "${4:-}" ]; then
        root_args=(--dep "${4%%=*}" "-Mroot=$full_dir/$source" "-M${4%%=*}=$SCRIPT_DIR/${4#*=}")
    fi

    if [ ! -d "$full_dir" ]; then
        echo -e "${YELLOW}  Skipping $lib_name - directory not found: $dir${NC}"
        return 1
    fi

    if [ ! -f "$full_dir/$source" ]; then
        echo -e "${YELLOW}  Skipping $lib_name - source not found: $source${NC}"
        return 1
    fi

    should_build "$lib_name" || return 2
    mkdir -p "$output_dir"

    echo -e "${CYAN}Building $lib_name...${NC}"

    # The identity is taken BEFORE building: a source edited mid-build then leaves a
    # stamp that reads stale, never one that claims a newer source than the archive.
    local id
    id="$("$SOURCE_ID" "$full_dir")"
    echo -e "  → Android arm64 ($ANDROID_TARGET)"

    # Use ReleaseSmall + strip — same rationale as the iOS build:
    # avoid linking `std.debug` machinery that pulls platform-specific
    # APIs we don't need on Android either.
    # `-fPIC` is REQUIRED for libs that get linked into Tauri's
    # Android cdylib output. Without it, ld.lld rejects R_AARCH64_ABS64
    # and TLS local-exec relocations with "recompile with -fPIC" /
    # "cannot be used with -shared". The libs in this list don't all
    # use TLS today, but adding `-fPIC` universally protects against
    # the next TLS-using lib landing in this list and silently
    # breaking the Android build.
    archives_aside "$output_dir/lib${lib_name}.a" || return 1
    if "$ZIG" build-lib \
        -target $ANDROID_TARGET \
        "-O$mode" \
        --name "$lib_name" \
        -static \
        -lc \
        -fstrip \
        -fPIC \
        "${root_args[@]}" \
        -femit-bin="$output_dir/lib${lib_name}.a" \
        2>&1; then
        "$STAMP" "$output_dir/lib${lib_name}.a" "$id" "$ZIG_TOOLCHAIN_ID" || {
            echo -e "${RED}  ✗ stamping $output_dir/lib${lib_name}.a failed${NC}"
            archives_restore
            return 1
        }
        archives_settle
        echo -e "${GREEN}  ✓ Android arm64 (stamped)${NC}"
        return 0
    else
        archives_restore
        echo -e "${RED}  ✗ Android arm64 failed${NC}"
        return 1
    fi
}

# Build each library — same list as build-ios-libs.sh.
# Format: build_lib "lib_name" "directory" "source_file"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "quantum_crypto" "simd_crypto_ffi" "src/ffi-grok.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "http_sentinel" "http_sentinel_ffi" "src/ffi.zig" "zig_inflate=zig_inflate/src/lib.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "electrum_ffi" "electrum_ffi" "src/ffi.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "market_data_core" "market_data_parser" "src/market_data_core.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "lockfree_core" "lockfree_queue" "src/lockfree_core.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "async_core" "async_scheduler" "src/async_core.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "memory_pool_core" "memory_pool" "src/memory_pool_core.zig" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
build_lib "financial_core" "financial_engine" "src/financial_core.zig" && count 0 || count $?

# zigpdf's root imports zig_docx, zig_legend and ml_dsa as modules that only
# its build.zig wires up, so the bare `zig build-lib` line above cannot build
# it ("no module named 'zig_docx' available within module 'ffi'" since the
# DOCX bridge landed) and its android-arm64 directory stayed empty while
# src-tauri/build.rs links static=zigpdf there under the default
# pdf_generation feature. Its own `zig build android` step (ReleaseFast,
# -lc, PIC, stripped) installs libzigpdf.a under zig-out/lib/android-arm64
# and is run below with the other native steps.

# =============================================================================
# Programs with their own `zig build android` step.
#
# financial_engine and mempool_sniffer each define an `android` step
# in their `build.zig` that produces multiple artifacts in
# `zig-out/lib/android-arm64/`. We invoke those native steps rather
# than hand-rolling the build flags here, because:
#
#   * financial_engine's android step produces THREE libs in one shot:
#     libfinancial_core.a, libfinancial_engine.a, libcoinbase_fix.a.
#     `libfinancial_engine` and `libcoinbase_fix` are Android-only
#     (downstream `src-tauri/build.rs` links them on Android but not
#     iOS/macOS — they require ZMQ/mbedTLS which the build.zig stubs
#     out under the android target).
#
#   * mempool_sniffer's android step produces libmempool_sniffer_core.a
#     and uses the poll backend (io_uring isn't available on Android).
#
# The native steps overwrite our build_lib's libfinancial_core.a
# above with their own version; same name, equivalent contents,
# Android-specific build flags applied.
# =============================================================================

native_android_step() {
    local dir=$1
    local full_dir="$SCRIPT_DIR/$dir"

    if [ ! -d "$full_dir" ]; then
        echo -e "${YELLOW}  Skipping native android step in $dir — directory not found${NC}"
        return 1
    fi

    should_build "$dir" || return 2
    echo -e "${CYAN}Native zig build android in $dir...${NC}"
    local id archive stamped=0
    id="$("$SOURCE_ID" "$full_dir")"
    archives_aside "$full_dir"/zig-out/lib/android-arm64/*.a || return 1
    if (cd "$full_dir" && "$ZIG" build android) 2>&1; then
        for archive in "$full_dir"/zig-out/lib/android-arm64/*.a; do
            [ -e "$archive" ] || continue
            "$STAMP" "$archive" "$id" "$ZIG_TOOLCHAIN_ID" || { echo -e "${RED}  ✗ stamping $archive failed${NC}"; archives_restore; return 1; }
            stamped=$((stamped + 1))
        done
        if [ "$stamped" -eq 0 ]; then
            archives_restore
            echo -e "${RED}  ✗ $dir android step wrote no archive${NC}"
            return 1
        fi
        archives_settle
        echo -e "${GREEN}  ✓ $dir android step (stamped)${NC}"
        return 0
    else
        archives_restore
        echo -e "${RED}  ✗ $dir android step failed${NC}"
        return 1
    fi
}

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
native_android_step "financial_engine" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
native_android_step "mempool_sniffer" && count 0 || count $?

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
native_android_step "zig_pdf_generator" && count 0 || count $?

# zsss lives under zig_core_utils/, not programs/, and is not built here:
# scripts/build-zsss.sh builds and stamps its Android static archives
# (all four ABIs, with Zig alone) and shared libraries (with the NDK's
# Bionic libc, found through ANDROID_NDK_HOME) next to its Apple, Linux
# and Windows ones, in zig_core_utils/zsss/zig-out/lib/libzsss-<abi>-android.{a,so}.
# quantum_vault vendors each as src-tauri/libs/android-<abi>/libzsss.{a,so}
# with its stamp (the path src-tauri/build.rs uses for zsss
# specifically, separate from the other Zig FFI libs).
#
# signal_broadcast is gated on the `zig-ffi` Cargo feature which
# isn't in the default feature set — not built here. Enable that
# feature when ZMQ dependencies are wired up Android-side.

echo ""
echo -e "${CYAN}=== Build Summary ===${NC}"
echo -e "${GREEN}Succeeded: $SUCCESS${NC}"
echo -e "${RED}Failed: $FAILED${NC}"
echo -e "Skipped (not named): $SKIPPED"
echo ""
echo -e "Libraries output to per-program:"
echo -e "  ${CYAN}<program>/zig-out/lib/android-arm64/lib<name>.a${NC}"
echo ""

# Quick listing — find all .a files we just emitted.
echo -e "${CYAN}Built libraries:${NC}"
find "$SCRIPT_DIR" -path "*/zig-out/lib/android-arm64/*.a" 2>/dev/null | sort | while read p; do
    echo "  $(ls -lh "$p" | awk '{print $5}')  $p"
done

# A library that failed to build or stamp fails the script, so a caller cannot carry
# on against the archive it left behind.
[ "$FAILED" -eq 0 ] || exit 1
