#!/bin/bash
#
# zsss Test Harness
# Comprehensive tests for Shamir Secret Sharing, Steganography, and Event Tickets
#
# Usage: ./tests/run_tests.sh [--verbose] [--keep-temp]
#

# Don't exit on error - we want to continue testing
set +e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ZSSS="$PROJECT_DIR/zig-out/bin/zsss"
TEMP_DIR="/tmp/zsss_tests_$$"
# A folder of sample PNGs; setup() makes three when it is not given.
TEST_IMAGES_DIR="${TEST_IMAGES_DIR:-}"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Set when there are no sample PNGs and no python3 to make them: the steganography and
# ticket suites are skipped then.
SKIP_IMAGE_TESTS=false

# python-shamir-mnemonic, the SLIP-0039 reference implementation, drives the
# cross-implementation round-trip. Set when it is not importable.
SKIP_INTEROP_TESTS=false
PYTHON_BIN="${PYTHON_BIN:-python3}"

# What `ticket create` signs with
SIGNING="--key $TEMP_DIR/organizer.key --password-file $TEMP_DIR/key_password"

# Options
VERBOSE=false
KEEP_TEMP=false

# Parse arguments
for arg in "$@"; do
    case $arg in
        --verbose|-v)
            VERBOSE=true
            ;;
        --keep-temp|-k)
            KEEP_TEMP=true
            ;;
        --help|-h)
            echo "Usage: $0 [--verbose] [--keep-temp]"
            echo "  --verbose, -v    Show detailed output"
            echo "  --keep-temp, -k  Keep temporary files after tests"
            exit 0
            ;;
    esac
done

# Utility functions
log() {
    echo -e "${BLUE}[TEST]${NC} $1"
}

log_verbose() {
    if $VERBOSE; then
        echo -e "${BLUE}[INFO]${NC} $1"
    fi
}

pass() {
    ((TESTS_PASSED++))
    echo -e "${GREEN}[PASS]${NC} $1"
}

fail() {
    ((TESTS_FAILED++))
    echo -e "${RED}[FAIL]${NC} $1"
    if [ -n "$2" ]; then
        echo -e "${RED}       Error: $2${NC}"
    fi
}

skip() {
    ((TESTS_SKIPPED++))
    echo -e "${YELLOW}[SKIP]${NC} $1"
    if [ -n "$2" ]; then
        echo -e "${YELLOW}       Reason: $2${NC}"
    fi
}

cleanup() {
    if ! $KEEP_TEMP && [ -d "$TEMP_DIR" ]; then
        rm -rf "$TEMP_DIR"
    fi
}

trap cleanup EXIT

# Setup
setup() {
    log "Setting up test environment..."

    # Create temp directory
    mkdir -p "$TEMP_DIR"
    mkdir -p "$TEMP_DIR/shares"

    # Build project with the forge's Zig ($ZIG, else the patched install, else PATH zig)
    log_verbose "Building zsss..."
    # shellcheck source=../../../scripts/zig-toolchain.sh
    . "$PROJECT_DIR/../../scripts/zig-toolchain.sh"
    forge_zig_require
    cd "$PROJECT_DIR"
    # Debug makes Argon2id, once per password, more than ten times slower.
    if ! "$ZIG" build -Doptimize=ReleaseSafe 2>/dev/null; then
        echo -e "${RED}Build failed!${NC}"
        exit 1
    fi

    # Verify binary exists
    if [ ! -x "$ZSSS" ]; then
        echo -e "${RED}zsss binary not found at $ZSSS${NC}"
        exit 1
    fi

    if [ -z "$TEST_IMAGES_DIR" ]; then
        TEST_IMAGES_DIR="$TEMP_DIR/images"
        mkdir -p "$TEST_IMAGES_DIR"
        "$PYTHON_BIN" - "$TEST_IMAGES_DIR" <<'PY' || true
import random, struct, sys, zlib
chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
for n, colour, samples in (900, 2, 3), (1024, 6, 4), (1300, 2, 3):
    noise = random.Random(n)
    rows = b"".join(b"\0" + noise.randbytes(n * samples) for _ in range(n))
    with open(f"{sys.argv[1]}/{n}.png", "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, colour, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(rows, 1)) + chunk(b"IEND", b""))
PY
    fi

    # The organizer's key the ticket tests sign with
    echo "key password" > "$TEMP_DIR/key_password"
    if ! $ZSSS ticket keygen -o "$TEMP_DIR/organizer" --password-file "$TEMP_DIR/key_password" 2>/dev/null; then
        echo -e "${RED}ticket keygen failed${NC}"
        exit 1
    fi

    # Select test images (pick 3 different sizes)
    TEST_IMAGE_1=$(find "$TEST_IMAGES_DIR" -name "*.png" | head -1)
    TEST_IMAGE_2=$(find "$TEST_IMAGES_DIR" -name "*.png" | head -2 | tail -1)
    TEST_IMAGE_3=$(find "$TEST_IMAGES_DIR" -name "*.png" | head -3 | tail -1)

    if [ -z "$TEST_IMAGE_1" ]; then
        SKIP_IMAGE_TESTS=true
        echo -e "${YELLOW}No test images in $TEST_IMAGES_DIR - steganography and ticket tests will be skipped${NC}"
    else
        log_verbose "Using test images:"
        log_verbose "  1: $TEST_IMAGE_1"
        log_verbose "  2: $TEST_IMAGE_2"
        log_verbose "  3: $TEST_IMAGE_3"
    fi

    if ! "$PYTHON_BIN" -c "import shamir_mnemonic" 2>/dev/null; then
        SKIP_INTEROP_TESTS=true
        echo -e "${YELLOW}python-shamir-mnemonic not importable by $PYTHON_BIN - SLIP-39 interop will be skipped${NC}"
        echo -e "${YELLOW}  install with: pip install shamir-mnemonic  (or set PYTHON_BIN to a venv python)${NC}"
    fi

    echo ""
}

# =============================================================================
# Shamir Secret Sharing Tests
# =============================================================================

test_sss_basic_split_combine() {
    ((TESTS_RUN++))
    local test_name="SSS: Basic split and combine"

    local secret="This is a test secret for Shamir splitting"
    local secret_file="$TEMP_DIR/secret.txt"
    local shares_dir="$TEMP_DIR/shares_basic"
    local recovered_file="$TEMP_DIR/recovered.txt"

    # Create secret file
    echo -n "$secret" > "$secret_file"
    mkdir -p "$shares_dir"

    # Split
    if ! $ZSSS split -t 3 -n 5 -i "$secret_file" -o "$shares_dir" 2>/dev/null; then
        fail "$test_name" "Split failed"
        return
    fi

    # Get share files
    local share1=$(ls "$shares_dir"/*.sss 2>/dev/null | head -1)
    local share2=$(ls "$shares_dir"/*.sss 2>/dev/null | head -2 | tail -1)
    local share3=$(ls "$shares_dir"/*.sss 2>/dev/null | head -3 | tail -1)

    if [ -z "$share1" ] || [ -z "$share2" ] || [ -z "$share3" ]; then
        fail "$test_name" "Share files not created"
        return
    fi

    # Combine
    if ! $ZSSS combine -s "$share1" -s "$share2" -s "$share3" -o "$recovered_file" 2>/dev/null; then
        fail "$test_name" "Combine failed"
        return
    fi

    # Verify
    local recovered=$(cat "$recovered_file")
    if [ "$recovered" = "$secret" ]; then
        pass "$test_name"
    else
        fail "$test_name" "Recovered secret doesn't match"
    fi
}

# Shares written by zig-forge ae46b99a in the version-1 format (src/testdata/v1-native-share-*.sss)
# are refused with their own message, by combine and by verify, never as a parse or CRC error.
test_sss_v1_shares_refused() {
    ((TESTS_RUN++))
    local test_name="SSS: version-1 shares are refused as an old format"
    local v1_dir="$PROJECT_DIR/src/testdata"
    local out rc verify_out verify_rc
    out=$($ZSSS combine -s "$v1_dir/v1-native-share-1.sss" -s "$v1_dir/v1-native-share-3.sss" -o "$TEMP_DIR/v1-recovered.bin" 2>&1)
    rc=$?
    verify_out=$($ZSSS verify -s "$v1_dir/v1-native-share-2.sss" 2>&1)
    verify_rc=$?
    if [ $rc -ne 0 ] && [ ! -e "$TEMP_DIR/v1-recovered.bin" ] && echo "$out" | grep -q "OLD FORMAT" \
        && [ $verify_rc -ne 0 ] && echo "$verify_out" | grep -q "OLD FORMAT"; then
        pass "$test_name"
    else
        fail "$test_name" "combine rc=$rc: $out / verify rc=$verify_rc: $verify_out"
    fi
}

test_sss_verify_shares() {
    ((TESTS_RUN++))
    local test_name="SSS: Verify share integrity"

    local secret_file="$TEMP_DIR/verify_secret.txt"
    local shares_dir="$TEMP_DIR/shares_verify"

    echo "Secret for verification" > "$secret_file"
    mkdir -p "$shares_dir"

    # Split
    $ZSSS split -t 2 -n 3 -i "$secret_file" -o "$shares_dir" 2>&1 | grep -v "libwarden"

    # Verify each share
    local all_valid=true
    for share in "$shares_dir"/*.sss; do
        local output=$($ZSSS verify -s "$share" 2>&1)
        if ! echo "$output" | grep -q "VALID"; then
            all_valid=false
            log_verbose "Share $share output: $output"
        fi
    done

    if $all_valid; then
        pass "$test_name"
    else
        fail "$test_name" "Some shares failed verification"
    fi
}

test_sss_large_secret() {
    ((TESTS_RUN++))
    local test_name="SSS: Large secret (1KB)"

    local shares_dir="$TEMP_DIR/shares_large"
    mkdir -p "$shares_dir"

    # Generate 1KB of random data using head (dd is blocked by warden)
    head -c 1024 /dev/urandom > "$TEMP_DIR/large_secret.bin"

    # Split
    if ! $ZSSS split -t 2 -n 3 -i "$TEMP_DIR/large_secret.bin" -o "$shares_dir" 2>&1 | grep -v "libwarden"; then
        fail "$test_name" "Split failed"
        return
    fi

    # Combine
    local share1=$(ls "$shares_dir"/*.sss | head -1)
    local share2=$(ls "$shares_dir"/*.sss | head -2 | tail -1)

    if ! $ZSSS combine -s "$share1" -s "$share2" -o "$TEMP_DIR/large_recovered.bin" 2>&1 | grep -v "libwarden"; then
        fail "$test_name" "Combine failed"
        return
    fi

    # Compare
    if cmp -s "$TEMP_DIR/large_secret.bin" "$TEMP_DIR/large_recovered.bin"; then
        pass "$test_name"
    else
        fail "$test_name" "Recovered data doesn't match"
    fi
}

# =============================================================================
# SLIP-0039 Tests
# =============================================================================
#
# The mnemonic path is a different scheme from the binary shares above: the
# master secret is Feistel-encrypted under the passphrase before splitting, so
# these tests exercise the whole encrypt/split/encode/decode/recover pipeline.

# A 32-byte master secret (256-bit, an even byte length, as SLIP-39 requires).
slip39_make_secret() {
    head -c 32 /dev/urandom > "$1"
}

test_slip39_single_group_roundtrip() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: 3-of-5 single group round-trip with passphrase"

    local secret_file="$TEMP_DIR/slip39_secret.bin"
    local shares_dir="$TEMP_DIR/slip39_3of5"
    local recovered="$TEMP_DIR/slip39_recovered.bin"
    slip39_make_secret "$secret_file"
    mkdir -p "$shares_dir"

    if ! $ZSSS split --slip39 -t 3 -n 5 -i "$secret_file" -o "$shares_dir" \
            --passphrase "TREZOR" >/dev/null 2>&1; then
        fail "$test_name" "Split failed"
        return
    fi

    local count=$(ls "$shares_dir"/*.slip39 2>/dev/null | wc -l | tr -d ' ')
    if [ "$count" != "5" ]; then
        fail "$test_name" "Expected 5 mnemonic files, got $count"
        return
    fi

    # Every share must be 20 or 33 words (128-bit / 256-bit security).
    for share in "$shares_dir"/*.slip39; do
        local words=$(wc -w < "$share" | tr -d ' ')
        if [ "$words" != "33" ]; then
            fail "$test_name" "Expected a 33-word mnemonic for a 256-bit secret, got $words"
            return
        fi
    done

    local s1=$(ls "$shares_dir"/*.slip39 | head -1)
    local s3=$(ls "$shares_dir"/*.slip39 | head -3 | tail -1)
    local s5=$(ls "$shares_dir"/*.slip39 | head -5 | tail -1)

    # Format is detected from the files: no --slip39 needed on combine.
    if ! $ZSSS combine -s "$s1" -s "$s3" -s "$s5" -o "$recovered" \
            --passphrase "TREZOR" >/dev/null 2>&1; then
        fail "$test_name" "Combine failed"
        return
    fi

    if cmp -s "$secret_file" "$recovered"; then
        pass "$test_name"
    else
        fail "$test_name" "Recovered master secret doesn't match"
    fi
}

test_slip39_below_threshold_rejected() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: below-threshold share set is rejected"

    local shares_dir="$TEMP_DIR/slip39_3of5"
    local s1=$(ls "$shares_dir"/*.slip39 | head -1)
    local s2=$(ls "$shares_dir"/*.slip39 | head -2 | tail -1)

    if $ZSSS combine -s "$s1" -s "$s2" -o "$TEMP_DIR/slip39_bad.bin" \
            --passphrase "TREZOR" >/dev/null 2>&1; then
        fail "$test_name" "Two of three shares were accepted"
    else
        pass "$test_name"
    fi
}

test_slip39_wrong_passphrase_differs() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: wrong passphrase yields a different secret, not an error"

    local shares_dir="$TEMP_DIR/slip39_3of5"
    local out="$TEMP_DIR/slip39_wrongpass.bin"
    local s1=$(ls "$shares_dir"/*.slip39 | head -1)
    local s3=$(ls "$shares_dir"/*.slip39 | head -3 | tail -1)
    local s5=$(ls "$shares_dir"/*.slip39 | head -5 | tail -1)

    # Specified behaviour: there is no passphrase check (plausible deniability).
    if ! $ZSSS combine -s "$s1" -s "$s3" -s "$s5" -o "$out" \
            --passphrase "NOT-TREZOR" >/dev/null 2>&1; then
        fail "$test_name" "A wrong passphrase errored instead of returning another secret"
        return
    fi

    if cmp -s "$TEMP_DIR/slip39_secret.bin" "$out"; then
        fail "$test_name" "A wrong passphrase recovered the real secret"
    else
        pass "$test_name"
    fi
}

test_slip39_corrupt_word_rejected() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: corrupted word fails the RS1024 checksum"

    local shares_dir="$TEMP_DIR/slip39_3of5"
    local s1=$(ls "$shares_dir"/*.slip39 | head -1)
    local s3=$(ls "$shares_dir"/*.slip39 | head -3 | tail -1)
    local s5=$(ls "$shares_dir"/*.slip39 | head -5 | tail -1)
    local tampered="$TEMP_DIR/slip39_tampered.slip39"

    # Replace the final (checksum) word with a different valid wordlist entry.
    awk '{ $NF = ($NF == "zero" ? "academic" : "zero"); print }' "$s1" > "$tampered"

    if $ZSSS combine --slip39 -s "$tampered" -s "$s3" -s "$s5" \
            -o "$TEMP_DIR/slip39_bad2.bin" >/dev/null 2>&1; then
        fail "$test_name" "A mnemonic with a broken checksum was accepted"
    else
        pass "$test_name"
    fi
}

test_slip39_multi_group_roundtrip() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: 2-of-3 groups with independent member thresholds"

    local secret_file="$TEMP_DIR/slip39_mg_secret.bin"
    local shares_dir="$TEMP_DIR/slip39_multigroup"
    local recovered="$TEMP_DIR/slip39_mg_recovered.bin"
    slip39_make_secret "$secret_file"
    mkdir -p "$shares_dir"

    if ! $ZSSS split --groups "1of1,3of5,2of3" --group-threshold 2 \
            -i "$secret_file" -o "$shares_dir" >/dev/null 2>&1; then
        fail "$test_name" "Split failed"
        return
    fi

    # 1 + 5 + 3 = 9 member shares.
    local count=$(ls "$shares_dir"/*.slip39 2>/dev/null | wc -l | tr -d ' ')
    if [ "$count" != "9" ]; then
        fail "$test_name" "Expected 9 mnemonic files, got $count"
        return
    fi

    # Group 1's single share plus two of group 3's three shares.
    local g1=$(ls "$shares_dir"/share-g1-*.slip39 | head -1)
    local g3a=$(ls "$shares_dir"/share-g3-*.slip39 | head -1)
    local g3b=$(ls "$shares_dir"/share-g3-*.slip39 | head -2 | tail -1)

    if ! $ZSSS combine -s "$g1" -s "$g3a" -s "$g3b" -o "$recovered" >/dev/null 2>&1; then
        fail "$test_name" "Combine across groups failed"
        return
    fi

    if ! cmp -s "$secret_file" "$recovered"; then
        fail "$test_name" "Recovered master secret doesn't match"
        return
    fi

    # One group alone is below the group threshold and must be rejected.
    local g2a=$(ls "$shares_dir"/share-g2-*.slip39 | head -1)
    local g2b=$(ls "$shares_dir"/share-g2-*.slip39 | head -2 | tail -1)
    local g2c=$(ls "$shares_dir"/share-g2-*.slip39 | head -3 | tail -1)
    if $ZSSS combine -s "$g2a" -s "$g2b" -s "$g2c" -o "$TEMP_DIR/slip39_mg_bad.bin" >/dev/null 2>&1; then
        fail "$test_name" "A single group satisfied a group threshold of 2"
        return
    fi

    pass "$test_name"
}

test_slip39_verify_mnemonic() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: verify reports mnemonics as valid"

    local shares_dir="$TEMP_DIR/slip39_3of5"
    local all_valid=true
    for share in "$shares_dir"/*.slip39; do
        if ! $ZSSS verify -s "$share" 2>&1 | grep -q "VALID (SLIP-39)"; then
            all_valid=false
            log_verbose "verify output for $share: $($ZSSS verify -s "$share" 2>&1)"
        fi
    done

    if $all_valid; then
        pass "$test_name"
    else
        fail "$test_name" "Some mnemonics did not verify"
    fi
}

test_slip39_rejects_short_secret() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: master secret below 128 bits is rejected"

    local secret_file="$TEMP_DIR/slip39_short.bin"
    head -c 8 /dev/urandom > "$secret_file"
    mkdir -p "$TEMP_DIR/slip39_short_shares"

    if $ZSSS split --slip39 -t 2 -n 3 -i "$secret_file" \
            -o "$TEMP_DIR/slip39_short_shares" >/dev/null 2>&1; then
        fail "$test_name" "An 8-byte master secret was accepted"
    else
        pass "$test_name"
    fi
}

test_slip39_interop_reference_impl() {
    ((TESTS_RUN++))
    local test_name="SLIP-39: cross-implementation round-trip vs python-shamir-mnemonic"

    if $SKIP_INTEROP_TESTS; then
        ((TESTS_RUN--))
        skip "$test_name" "python-shamir-mnemonic not installed"
        return
    fi

    local output
    output=$("$PYTHON_BIN" "$SCRIPT_DIR/slip39_interop.py" "$ZSSS" 2>&1)
    if [ $? -eq 0 ]; then
        pass "$test_name ($(echo "$output" | tail -1))"
    else
        fail "$test_name" "$(echo "$output" | grep FAIL | head -5)"
    fi
}

# =============================================================================
# Steganography Tests
# =============================================================================

test_stego_basic_embed_extract() {
    ((TESTS_RUN++))
    local test_name="Stego: Basic embed and extract"

    local secret="Hidden message in image"
    local secret_file="$TEMP_DIR/stego_secret.txt"
    local output_image="$TEMP_DIR/stego_output.png"
    local extracted_file="$TEMP_DIR/stego_extracted.txt"

    echo -n "$secret" > "$secret_file"

    # Embed
    if ! $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$secret_file" -o "$output_image" 2>/dev/null; then
        fail "$test_name" "Embed failed"
        return
    fi

    # Verify output exists
    if [ ! -f "$output_image" ]; then
        fail "$test_name" "Output image not created"
        return
    fi

    # Extract
    if ! $ZSSS stego extract --image "$output_image" -o "$extracted_file" 2>/dev/null; then
        fail "$test_name" "Extract failed"
        return
    fi

    # Verify
    local extracted=$(cat "$extracted_file")
    if [ "$extracted" = "$secret" ]; then
        pass "$test_name"
    else
        fail "$test_name" "Extracted data doesn't match (got: '$extracted')"
    fi
}

test_stego_with_password() {
    ((TESTS_RUN++))
    local test_name="Stego: Embed/extract with password"

    local secret="Password protected secret"
    local password="MySecretPass123"
    local secret_file="$TEMP_DIR/stego_pass_secret.txt"
    local output_image="$TEMP_DIR/stego_pass_output.png"
    local extracted_file="$TEMP_DIR/stego_pass_extracted.txt"

    echo -n "$secret" > "$secret_file"

    # Embed with password
    if ! $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$secret_file" -o "$output_image" -p "$password" 2>/dev/null; then
        fail "$test_name" "Embed with password failed"
        return
    fi

    # Extract with correct password
    if ! $ZSSS stego extract --image "$output_image" -o "$extracted_file" -p "$password" 2>/dev/null; then
        fail "$test_name" "Extract with password failed"
        return
    fi

    local extracted=$(cat "$extracted_file")
    if [ "$extracted" = "$secret" ]; then
        pass "$test_name"
    else
        fail "$test_name" "Extracted data doesn't match"
    fi
}

test_stego_wrong_password() {
    ((TESTS_RUN++))
    local test_name="Stego: Wrong password fails"

    local secret="This should be protected"
    local password="CorrectPassword"
    local wrong_password="WrongPassword"
    local secret_file="$TEMP_DIR/stego_wrong_secret.txt"
    local output_image="$TEMP_DIR/stego_wrong_pass.png"

    echo -n "$secret" > "$secret_file"

    # Embed with password
    $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$secret_file" -o "$output_image" -p "$password" 2>/dev/null

    # Try to extract with wrong password (should fail)
    if $ZSSS stego extract --image "$output_image" -o "$TEMP_DIR/wrong_out.txt" -p "$wrong_password" 2>/dev/null; then
        fail "$test_name" "Should have failed with wrong password"
    else
        pass "$test_name"
    fi
}

test_stego_multi_layer() {
    ((TESTS_RUN++))
    local test_name="Stego: Multi-layer embedding"

    local secret1="Layer 0 data"
    local secret2="Layer 1 data"
    local secret3="Layer 255 data"
    local pass1="pass_layer_0"
    local pass2="pass_layer_1"
    local pass3="pass_layer_255"
    local image="$TEMP_DIR/stego_multi.png"

    # Create secret files
    echo -n "$secret1" > "$TEMP_DIR/layer0.txt"
    echo -n "$secret2" > "$TEMP_DIR/layer1.txt"
    echo -n "$secret3" > "$TEMP_DIR/layer255.txt"

    # Embed in layer 0
    $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$TEMP_DIR/layer0.txt" -o "$image.0" -p "$pass1" -l 0 2>/dev/null

    # Embed in layer 1
    $ZSSS stego embed --image "$image.0" -i "$TEMP_DIR/layer1.txt" -o "$image.1" -p "$pass2" -l 1 --add 2>/dev/null

    # Embed in layer 255
    $ZSSS stego embed --image "$image.1" -i "$TEMP_DIR/layer255.txt" -o "$image" -p "$pass3" -l 255 --add 2>/dev/null

    # Extract each layer
    $ZSSS stego extract --image "$image" -o "$TEMP_DIR/ext0.txt" -p "$pass1" -l 0 2>/dev/null || true
    $ZSSS stego extract --image "$image" -o "$TEMP_DIR/ext1.txt" -p "$pass2" -l 1 2>/dev/null || true
    $ZSSS stego extract --image "$image" -o "$TEMP_DIR/ext255.txt" -p "$pass3" -l 255 2>/dev/null || true

    local ext1=$(cat "$TEMP_DIR/ext0.txt" 2>/dev/null || echo "")
    local ext2=$(cat "$TEMP_DIR/ext1.txt" 2>/dev/null || echo "")
    local ext3=$(cat "$TEMP_DIR/ext255.txt" 2>/dev/null || echo "")

    if [ "$ext1" = "$secret1" ] && [ "$ext2" = "$secret2" ] && [ "$ext3" = "$secret3" ]; then
        pass "$test_name"
    else
        fail "$test_name" "One or more layers failed extraction"
        log_verbose "Layer 0: expected '$secret1', got '$ext1'"
        log_verbose "Layer 1: expected '$secret2', got '$ext2'"
        log_verbose "Layer 255: expected '$secret3', got '$ext3'"
    fi
}

# tests/stego_v2.py reads and writes version 2 from the written format alone.
test_stego_independent() {
    ((TESTS_RUN++))
    local test_name="Stego: an independent implementation reads and writes the same format"
    if ! "$PYTHON_BIN" -c "from cryptography.hazmat.primitives.kdf.argon2 import Argon2id" 2>/dev/null; then
        ((TESTS_RUN--))
        skip "$test_name" "$PYTHON_BIN has no 'cryptography' 45 or later"
        return
    fi
    local other="$SCRIPT_DIR/stego_v2.py" t="$TEMP_DIR/ind" layer
    echo -n "across implementations" > "$t.txt"
    for layer in "" 200; do
        $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$t.txt" -p "pä ss" ${layer:+-l $layer} -o "$t$layer.png" 2>/dev/null
        if [ "$("$PYTHON_BIN" "$other" read "$t$layer.png" "pä ss" $layer 2>&1)" != "across implementations" ]; then
            fail "$test_name" "zsss's picture is not read (layer: ${layer:-none})"
            return
        fi
        "$PYTHON_BIN" "$other" write "$TEST_IMAGE_1" "$t$layer-b.png" "pä ss" "back again" $layer
        $ZSSS stego extract --image "$t$layer-b.png" -p "pä ss" ${layer:+-l $layer} -o "$t$layer-b.txt" 2>/dev/null
        if [ "$(cat "$t$layer-b.txt" 2>/dev/null)" != "back again" ]; then
            fail "$test_name" "zsss does not read the other's picture (layer: ${layer:-none})"
            return
        fi
    done
    pass "$test_name"
}

# =============================================================================
# Event Ticket Tests
# =============================================================================

test_ticket_capacity() {
    ((TESTS_RUN++))
    local test_name="Ticket: Check image capacity"

    local output=$($ZSSS ticket capacity --image "$TEST_IMAGE_1" 2>&1)

    if echo "$output" | grep -q "256 tickets of up to [0-9]* bytes each"; then
        pass "$test_name"
    else
        fail "$test_name" "Capacity output not found"
        log_verbose "Output: $output"
    fi
}

test_ticket_create_single() {
    ((TESTS_RUN++))
    local test_name="Ticket: Create single ticket"

    local output_base="$TEMP_DIR/single_ticket"

    if ! $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_1" \
        --event "TEST-EVENT-001" \
        -c 1 \
        --tier "General" \
        -o "$output_base" 2>/dev/null; then
        fail "$test_name" "Create failed"
        return
    fi

    # Verify files created
    if [ -f "${output_base}.png" ] && [ -f "${output_base}_passwords.txt" ]; then
        # Verify password file has 1 entry
        local count=$(wc -l < "${output_base}_passwords.txt")
        if [ "$count" -eq 1 ]; then
            pass "$test_name"
        else
            fail "$test_name" "Expected 1 password, got $count"
        fi
    else
        fail "$test_name" "Output files not created"
    fi
}

test_ticket_create_batch() {
    ((TESTS_RUN++))
    local test_name="Ticket: Create batch of 10 tickets"

    local output_base="$TEMP_DIR/batch_tickets"

    if ! $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_2" \
        --event "CONCERT-2026" \
        -c 10 \
        --tier "VIP" \
        --seat-prefix "A-" \
        -o "$output_base" 2>/dev/null; then
        fail "$test_name" "Create failed"
        return
    fi

    # Verify password file has 10 entries
    if [ -f "${output_base}_passwords.txt" ]; then
        local count=$(wc -l < "${output_base}_passwords.txt")
        if [ "$count" -eq 10 ]; then
            pass "$test_name"
        else
            fail "$test_name" "Expected 10 passwords, got $count"
        fi
    else
        fail "$test_name" "Password file not created"
    fi
}

test_ticket_verify_valid() {
    ((TESTS_RUN++))
    local test_name="Ticket: Verify valid ticket"

    local output_base="$TEMP_DIR/verify_test"

    # Create a ticket
    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_1" \
        --event "VERIFY-TEST" \
        -c 1 \
        --tier "Premium" \
        --seat-prefix "B-" \
        -o "$output_base" 2>&1 | grep -v "libwarden"

    # Get the password (format: "Ticket   1 | ID: ... | Password: ... | Seat: B-1")
    local password=$(cat "${output_base}_passwords.txt" 2>/dev/null | head -1 | sed 's/.*Password: \([^ ]*\).*/\1/')

    log_verbose "Testing with password: $password"

    # Verify ticket
    local output=$($ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "$password" 2>&1)

    if echo "$output" | grep -q "^VALID TICKET"; then
        if echo "$output" | grep -q "Event: VERIFY-TEST" && \
           echo "$output" | grep -q "Tier: Premium" && \
           echo "$output" | grep -q "Seat: B-1"; then
            pass "$test_name"
        else
            fail "$test_name" "Ticket data incorrect"
            log_verbose "Output: $output"
        fi
    else
        fail "$test_name" "Ticket not valid"
        log_verbose "Output: $output"
        log_verbose "Password: $password"
    fi
}

test_ticket_verify_invalid() {
    ((TESTS_RUN++))
    local test_name="Ticket: Invalid password rejected"

    local output_base="$TEMP_DIR/invalid_test"

    # Create a ticket
    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_1" \
        --event "INVALID-TEST" \
        -c 1 \
        -o "$output_base" 2>/dev/null

    # Try with wrong password
    if $ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "WRONG_PASSWORD" 2>/dev/null; then
        fail "$test_name" "Should have rejected invalid password"
    else
        pass "$test_name"
    fi
}

test_ticket_info() {
    ((TESTS_RUN++))
    local test_name="Ticket: Get detailed info"

    local output_base="$TEMP_DIR/info_test"

    # Create a ticket
    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_1" \
        --event "INFO-TEST-2026" \
        -c 1 \
        --tier "Diamond" \
        --seat-prefix "VIP-" \
        -o "$output_base" 2>&1 | grep -v "libwarden"

    # Get the password
    local password=$(cat "${output_base}_passwords.txt" 2>/dev/null | head -1 | sed 's/.*Password: \([^ ]*\).*/\1/')

    # Get ticket info
    local output=$($ZSSS ticket info --image "${output_base}.png" -p "$password" 2>&1)

    if echo "$output" | grep -q "Event: INFO-TEST-2026" && \
       echo "$output" | grep -q "Ticket ID:" && \
       echo "$output" | grep -q "NOT CHECKED"; then
        pass "$test_name"
    else
        fail "$test_name" "Info output incomplete"
        log_verbose "Output: $output"
        log_verbose "Password: $password"
    fi
}

test_ticket_multi_layer_independence() {
    ((TESTS_RUN++))
    local test_name="Ticket: Multi-layer independence"

    local output_base="$TEMP_DIR/multi_layer"

    # Create 5 tickets
    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_3" \
        --event "MULTI-LAYER-TEST" \
        -c 5 \
        --tier "Test" \
        --seat-prefix "S-" \
        -o "$output_base" 2>&1 | grep -v "libwarden"

    # Verify each ticket independently
    local all_valid=true
    local line_num=0
    while IFS= read -r line; do
        ((line_num++)) || true
        local password=$(echo "$line" | sed 's/.*Password: \([^ ]*\).*/\1/')

        local output=$($ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "$password" 2>&1)

        if ! echo "$output" | grep -q "^VALID TICKET"; then
            all_valid=false
            log_verbose "Failed for line $line_num with password $password"
            log_verbose "Output: $output"
        fi
    done < "${output_base}_passwords.txt"

    if $all_valid; then
        pass "$test_name"
    else
        fail "$test_name" "Some tickets failed verification"
    fi
}

test_ticket_large_batch() {
    ((TESTS_RUN++))
    local test_name="Ticket: Large batch (50 tickets)"

    local output_base="$TEMP_DIR/large_batch"

    # Create 50 tickets
    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_2" \
        --event "LARGE-BATCH-2026" \
        -c 50 \
        --tier "General" \
        -o "$output_base" 2>&1 | grep -v "libwarden"

    if [ ! -f "${output_base}_passwords.txt" ]; then
        fail "$test_name" "Create failed - no password file"
        return
    fi

    # Verify count
    local count=$(wc -l < "${output_base}_passwords.txt")
    if [ "$count" -eq 50 ]; then
        # Spot check first, middle, and last tickets
        local pass1=$(sed -n '1p' "${output_base}_passwords.txt" | sed 's/.*Password: \([^ ]*\).*/\1/')
        local pass25=$(sed -n '25p' "${output_base}_passwords.txt" | sed 's/.*Password: \([^ ]*\).*/\1/')
        local pass50=$(sed -n '50p' "${output_base}_passwords.txt" | sed 's/.*Password: \([^ ]*\).*/\1/')

        local v1=$($ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "$pass1" 2>&1)
        local v25=$($ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "$pass25" 2>&1)
        local v50=$($ZSSS ticket verify --organizer "$TEMP_DIR/organizer.pub" --image "${output_base}.png" -p "$pass50" 2>&1)

        if echo "$v1" | grep -q "^VALID TICKET" && \
           echo "$v25" | grep -q "^VALID TICKET" && \
           echo "$v50" | grep -q "^VALID TICKET"; then
            pass "$test_name"
        else
            fail "$test_name" "Some spot checks failed"
            log_verbose "Ticket 1 (pass=$pass1): $v1"
            log_verbose "Ticket 25 (pass=$pass25): $v25"
            log_verbose "Ticket 50 (pass=$pass50): $v50"
        fi
    else
        fail "$test_name" "Expected 50 tickets, got $count"
    fi
}

# =============================================================================
# Integration Tests
# =============================================================================

test_integration_sss_in_stego() {
    ((TESTS_RUN++))
    local test_name="Integration: SSS shares in stego image"

    local secret="Super secret data to split and hide"
    local secret_file="$TEMP_DIR/int_secret.txt"
    local shares_dir="$TEMP_DIR/int_shares"
    local image_out="$TEMP_DIR/int_stego.png"

    echo -n "$secret" > "$secret_file"
    mkdir -p "$shares_dir"

    # Split secret
    $ZSSS split -t 2 -n 3 -i "$secret_file" -o "$shares_dir" 2>/dev/null

    # Get first share
    local share1=$(ls "$shares_dir"/*.sss | head -1)

    # Hide share in image
    $ZSSS stego embed --image "$TEST_IMAGE_1" -i "$share1" -o "$image_out" -p "integration_test" 2>/dev/null

    # Extract share
    $ZSSS stego extract --image "$image_out" -o "$TEMP_DIR/int_extracted.sss" -p "integration_test" 2>/dev/null

    # Verify extracted share matches original
    if cmp -s "$share1" "$TEMP_DIR/int_extracted.sss"; then
        pass "$test_name"
    else
        fail "$test_name" "Extracted share doesn't match original"
    fi
}

test_integration_different_images() {
    ((TESTS_RUN++))
    local test_name="Integration: Same data in different images"

    local secret="Testing across images"
    local secret_file="$TEMP_DIR/multi_secret.txt"
    local pass="same_password"

    echo -n "$secret" > "$secret_file"

    # Embed in multiple images
    for i in 1 2 3; do
        local src_image=$(find "$TEST_IMAGES_DIR" -name "*.png" | head -$i | tail -1)
        $ZSSS stego embed --image "$src_image" -i "$secret_file" -o "$TEMP_DIR/multi_img_$i.png" -p "$pass" 2>/dev/null
    done

    # Verify all extract correctly
    local all_match=true
    for i in 1 2 3; do
        $ZSSS stego extract --image "$TEMP_DIR/multi_img_$i.png" -o "$TEMP_DIR/multi_ext_$i.txt" -p "$pass" 2>/dev/null || true
        local extracted=$(cat "$TEMP_DIR/multi_ext_$i.txt" 2>/dev/null || echo "")
        if [ "$extracted" != "$secret" ]; then
            all_match=false
            log_verbose "Image $i failed: expected '$secret', got '$extracted'"
        fi
    done

    if $all_match; then
        pass "$test_name"
    else
        fail "$test_name" "Not all images extracted correctly"
    fi
}

# =============================================================================
# Error Handling Tests
# =============================================================================

test_error_invalid_image() {
    ((TESTS_RUN++))
    local test_name="Error: Invalid image file"

    echo "not a png" > "$TEMP_DIR/fake.png"
    echo "test" > "$TEMP_DIR/test_data.txt"

    if $ZSSS stego embed --image "$TEMP_DIR/fake.png" -i "$TEMP_DIR/test_data.txt" -o "$TEMP_DIR/out.png" 2>/dev/null; then
        fail "$test_name" "Should have failed with invalid PNG"
    else
        pass "$test_name"
    fi
}

test_error_missing_file() {
    ((TESTS_RUN++))
    local test_name="Error: Missing input file"

    if $ZSSS stego extract --image "/nonexistent/file.png" -o "$TEMP_DIR/out.txt" 2>/dev/null; then
        fail "$test_name" "Should have failed with missing file"
    else
        pass "$test_name"
    fi
}

test_error_empty_secret() {
    ((TESTS_RUN++))
    local test_name="Error: Empty secret"

    touch "$TEMP_DIR/empty.txt"
    mkdir -p "$TEMP_DIR/empty_shares"

    if $ZSSS split -t 2 -n 3 -i "$TEMP_DIR/empty.txt" -o "$TEMP_DIR/empty_shares" 2>/dev/null; then
        fail "$test_name" "Should have failed with empty secret"
    else
        pass "$test_name"
    fi
}

# =============================================================================
# Performance Tests
# =============================================================================

test_perf_ticket_creation_time() {
    ((TESTS_RUN++))
    local test_name="Perf: Ticket creation time (100 tickets)"

    local start=$SECONDS

    $ZSSS ticket create $SIGNING \
        --image "$TEST_IMAGE_2" \
        --event "PERF-TEST" \
        -c 100 \
        -o "$TEMP_DIR/perf_tickets" 2>/dev/null

    local duration=$((SECONDS - start))

    if [ ! -f "$TEMP_DIR/perf_tickets.png" ]; then
        fail "$test_name" "Create failed"
    elif [ "$duration" -lt 60 ]; then
        pass "$test_name (${duration}s)"
    else
        fail "$test_name" "Took too long: ${duration}s"
    fi
}

# =============================================================================
# Main Test Runner
# =============================================================================

run_all_tests() {
    echo ""
    echo -e "${YELLOW}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${YELLOW}║             zsss Test Harness                                ║${NC}"
    echo -e "${YELLOW}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    setup

    # SSS Tests
    echo -e "${YELLOW}━━━ Shamir Secret Sharing Tests ━━━${NC}"
    test_sss_basic_split_combine
    test_sss_verify_shares
    test_sss_v1_shares_refused
    test_sss_large_secret
    echo ""

    # SLIP-0039 Tests
    echo -e "${YELLOW}━━━ SLIP-0039 Tests ━━━${NC}"
    test_slip39_single_group_roundtrip
    test_slip39_below_threshold_rejected
    test_slip39_wrong_passphrase_differs
    test_slip39_corrupt_word_rejected
    test_slip39_multi_group_roundtrip
    test_slip39_verify_mnemonic
    test_slip39_rejects_short_secret
    test_slip39_interop_reference_impl
    echo ""

    # Steganography Tests
    echo -e "${YELLOW}━━━ Steganography Tests ━━━${NC}"
    if $SKIP_IMAGE_TESTS; then
        skip "Steganography suite" "no sample PNGs available"
    else
        test_stego_basic_embed_extract
        test_stego_with_password
        test_stego_wrong_password
        test_stego_multi_layer
        test_stego_independent
    fi
    echo ""

    # Ticket Tests
    echo -e "${YELLOW}━━━ Event Ticket Tests ━━━${NC}"
    if $SKIP_IMAGE_TESTS; then
        skip "Event ticket suite" "no sample PNGs available"
    else
        test_ticket_capacity
        test_ticket_create_single
        test_ticket_create_batch
        test_ticket_verify_valid
        test_ticket_verify_invalid
        test_ticket_info
        test_ticket_multi_layer_independence
        test_ticket_large_batch
    fi
    echo ""

    # Integration Tests
    echo -e "${YELLOW}━━━ Integration Tests ━━━${NC}"
    if $SKIP_IMAGE_TESTS; then
        skip "Integration suite" "no sample PNGs available"
    else
        test_integration_sss_in_stego
        test_integration_different_images
    fi
    echo ""

    # Error Handling Tests
    echo -e "${YELLOW}━━━ Error Handling Tests ━━━${NC}"
    if $SKIP_IMAGE_TESTS; then
        skip "test_error_invalid_image" "no sample PNGs available"
    else
        test_error_invalid_image
    fi
    test_error_missing_file
    test_error_empty_secret
    echo ""

    # Performance Tests
    echo -e "${YELLOW}━━━ Performance Tests ━━━${NC}"
    if $SKIP_IMAGE_TESTS; then
        skip "test_perf_ticket_creation_time" "no sample PNGs available"
    else
        test_perf_ticket_creation_time
    fi
    echo ""

    # Summary
    echo -e "${YELLOW}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${YELLOW}║                       Test Summary                           ║${NC}"
    echo -e "${YELLOW}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  Tests Run:    ${TESTS_RUN}"
    echo -e "  ${GREEN}Passed:       ${TESTS_PASSED}${NC}"
    echo -e "  ${RED}Failed:       ${TESTS_FAILED}${NC}"
    echo -e "  ${YELLOW}Skipped:      ${TESTS_SKIPPED}${NC}"
    echo ""

    if [ $TESTS_FAILED -eq 0 ]; then
        echo -e "${GREEN}All tests passed!${NC}"
        exit 0
    else
        echo -e "${RED}Some tests failed.${NC}"
        exit 1
    fi
}

# Run tests
run_all_tests
