#!/usr/bin/env bash
# Make the volumes in src/testdata with cryptsetup: it writes the header, the key slot and,
# through offline reencryption, the encrypted data. No root and no device mapper: the
# user namespace only gives cryptsetup a private /run for its lock files.
#
#   tools/make_fixtures.sh <empty work dir> <output dir>
#
# Salts and keys are random, so a rerun gives different files that the same tests accept
# (update the hashes in src/testdata/SOURCES.md).
set -euo pipefail
work=$1 out=$2
cd "$work"
[ -z "$(ls -A)" ] || { echo "$work is not empty" >&2; exit 1; }
printf 'correct horse' > pass
make() { # name, end of key slot 0, cryptsetup options...
  local name=$1 slot_end=$2; shift 2
  seq 1 100000 > "$name"
  truncate -s 16384 "$name"
  truncate -s 2M "$name"
  unshare -r -m sh -c 'mount -t tmpfs none /run && exec cryptsetup "$@"' sh \
    reencrypt --encrypt -q --type luks2 --reduce-device-size 1M --luks2-metadata-size 16k \
    --luks2-keyslots-size 256k --key-file pass "$@" "$name"
  truncate -s $((524288 + 16384)) "$name"
  # Reencryption leaves its (random) work area behind; nothing refers to it.
  dd if=/dev/zero of="$name" bs=4096 conv=notrunc status=none \
    seek=$((slot_end / 4096)) count=$(((524288 - slot_end) / 4096))
  gzip -9nc "$name" > "$out/$name.gz"
}
make argon2id-aes256-4096.luks2 290816 --key-size 512 --sector-size 4096 --hash sha256 \
  --pbkdf argon2id --pbkdf-memory 1024 --pbkdf-parallel 2 --pbkdf-force-iterations 4
make pbkdf2-aes128-512.luks2 163840 --key-size 256 --sector-size 512 --hash sha512 \
  --pbkdf pbkdf2 --pbkdf-force-iterations 1000
sha256sum "$out"/*.gz
