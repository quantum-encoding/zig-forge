#!/usr/bin/env bash
# Every operation of zluks against cryptsetup, in both directions, on image files.
#
#   tools/interop.sh <empty work dir> <zluks>
#
# Needs cryptsetup >= 2.4 and unprivileged user namespaces (for a private /run that cryptsetup's
# reencryption keeps its lock in); no root, no device mapper. cryptsetup reads and writes the
# encrypted data itself, through offline reencryption.
set -euo pipefail
work=$(cd "$1" && pwd) zluks=$(realpath "$2")
[ -z "$(ls -A "$work")" ] || { echo "$work is not empty" >&2; exit 1; }
cd "$work"
printf 'first passphrase' > k1; printf 'second' > k2; printf 'third\n with a newline' > k3
seq 1 200000 > plain; truncate -s 1M plain
kdf="--pbkdf argon2id --memory 1024 --time 4 --threads 2"
ckdf="--pbkdf argon2id --pbkdf-memory 1024 --pbkdf-parallel 2 --pbkdf-force-iterations 4"

cs() { cryptsetup -q "$@" 2> >(grep -v 'keyslots area' >&2 || true); }
opens() { cs open --test-passphrase --key-file "$2" "$1"; }
refuses() { ! cryptsetup -q open --test-passphrase --key-file "$2" "$1" 2> /dev/null; }
zopens() { "$zluks" test "$1" --key-file "$2" 2> /dev/null; }
zrefuses() { local rc=0; "$zluks" test "$1" --key-file "$2" 2> /dev/null || rc=$?; [ $rc = 2 ]; }
private_run() { unshare -r -m sh -c 'mount -t tmpfs none /run && exec cryptsetup "$@"' sh -q "$@" 2> /dev/null; }

# zluks makes the volume and writes the data; cryptsetup opens and decrypts it.
ours() { # name, format options...
  local n=$1; shift
  # shellcheck disable=SC2086
  "$zluks" format "$n" --size 20M --key-file k1 "$@" 2> /dev/null && { echo "accepted a bad --size"; return 1; }
  "$zluks" format "$n" --size 18874368 --key-file k1 "$@" 2> /dev/null
  "$zluks" write "$n" --input plain --key-file k1
  cs luksDump "$n" > "$n.dump"
  opens "$n" k1; refuses "$n" k2
  cp "$n" "$n.dec"
  # An image file cannot be a mapped device; the flag only skips cryptsetup's check for one.
  private_run reencrypt --decrypt --force-offline-reencrypt --header "$n.hdr" --key-file k1 "$n.dec"
  cmp -n 1048576 plain "$n.dec"
}

# cryptsetup makes the volume and encrypts the data; zluks opens and decrypts it.
theirs() { # name, cryptsetup options...
  local n=$1; shift
  cp plain "$n"; truncate -s 33M "$n"
  private_run reencrypt --encrypt --type luks2 --reduce-device-size 32M --key-file k1 "$@" "$n"
  zopens "$n" k1; zrefuses "$n" k2
  "$zluks" read "$n" --key-file k1 --length 1048576 | cmp - plain
  # An unaligned range, against the same bytes of the original.
  "$zluks" read "$n" --key-file k1 --offset 5001 --length 70007 | cmp - <(tail -c +5002 plain | head -c 70007)
}

slots() {
  # shellcheck disable=SC2086
  "$zluks" format s --size 17825792 --key-file k1 $kdf 2> /dev/null
  # shellcheck disable=SC2086
  "$zluks" add-key s --key-file k1 --new-key-file k2 --pbkdf pbkdf2 --iterations 2000 --hash sha512 2> /dev/null
  opens s k1; opens s k2; refuses s k3
  # shellcheck disable=SC2086
  "$zluks" change-key s --key-file k1 --new-key-file k3 $kdf 2> /dev/null
  refuses s k1; opens s k2; opens s k3
  "$zluks" remove-key s --slot 1 2> /dev/null
  refuses s k2; opens s k3
  if "$zluks" remove-key s --slot 0 2> /dev/null; then echo "removed the last slot"; return 1; fi

  # cryptsetup edits what zluks made...
  # shellcheck disable=SC2086
  cs luksAddKey $ckdf --key-file k3 s k1
  zopens s k1; zopens s k3
  # shellcheck disable=SC2086
  cs luksChangeKey $ckdf --key-file k3 s k2
  zopens s k2; zrefuses s k3
  cs luksKillSlot s 1 --key-file k2
  zrefuses s k1; zopens s k2
  # ...with a token and a label, which zluks then has to keep.
  echo '{"type":"zluks-test","keyslots":["0"],"free":{"text":"\u00e9 \" \\","list":[1,2.5e3,null,true]}}' | cs token import s
  cs config --label "kept label" s
  # shellcheck disable=SC2086
  "$zluks" add-key s --key-file k2 --new-key-file k1 $kdf 2> /dev/null
  cs token export --token-id 0 s | jq -cS . > token.after
  echo '{"free":{"list":[1,2.5e3,null,true],"text":"\u00e9 \" \\"},"keyslots":["0"],"type":"zluks-test"}' | jq -cS . | cmp - token.after
  cs luksDump s | grep -q 'kept label'

  # An unbound slot holds a key that is not the volume's.
  cs luksAddKey --unbound --key-size 512 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 s k3
  refuses s k3; zrefuses s k3; zopens s k1
}

backups() {
  # shellcheck disable=SC2086
  "$zluks" format b --size 17825792 --key-file k1 $kdf 2> /dev/null
  "$zluks" backup b b.ours
  cs luksHeaderBackup b --header-backup-file b.theirs
  cmp b.ours b.theirs
  # shellcheck disable=SC2086
  "$zluks" change-key b --key-file k1 --new-key-file k2 $kdf 2> /dev/null
  "$zluks" restore b b.theirs
  opens b k1; refuses b k2
  # shellcheck disable=SC2086
  "$zluks" change-key b --key-file k1 --new-key-file k2 $kdf 2> /dev/null
  cs luksHeaderRestore b --header-backup-file b.ours
  zopens b k1; zrefuses b k2
  # A dead primary: zluks repairs it, cryptsetup agrees with the result.
  dd if=/dev/zero of=b bs=4096 count=1 conv=notrunc status=none
  "$zluks" repair b
  "$zluks" dump b | grep -q 'both copies good'
  opens b k1
}

detached() {
  truncate -s 1M data
  # shellcheck disable=SC2086
  "$zluks" format data --header h --size 16809984 --key-file k1 $kdf 2> /dev/null
  "$zluks" write data --header h --input plain --key-file k1
  if cmp -s data plain; then echo "wrote plaintext"; return 1; fi
  opens h k1
  "$zluks" read data --header h --key-file k1 | cmp - plain
}

# shellcheck disable=SC2086
declare -A jobs=(
  [ours_default]="ours o1 $kdf"
  [ours_aes128_512]="ours o2 --key-size 256 --sector-size 512 --pbkdf pbkdf2 --iterations 1000 --hash sha512"
  [ours_argon2i_2048]="ours o3 --sector-size 2048 --pbkdf argon2i --memory 512 --metadata-size 65536 --data-offset 8388608 --label x"
  [theirs_argon2i]="theirs t1 --pbkdf argon2i --pbkdf-memory 1024 --pbkdf-parallel 1 --pbkdf-force-iterations 4 --sector-size 1024"
  [theirs_sha3]="theirs t2 --key-size 256 --hash sha3-256 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --sector-size 4096"
  [theirs_blake2]="theirs t3 --hash blake2b-512 $ckdf --luks2-metadata-size 1m --sector-size 512"
  [slots]=slots [backups]=backups [detached]=detached
)
declare -A pids
# A function under `if`, `||` or `wait`-less `&&` loses set -e; a background subshell keeps it.
for j in "${!jobs[@]}"; do (set -e; ${jobs[$j]}) > "log.$j" 2>&1 & pids[$j]=$!; done
bad=0
for j in "${!jobs[@]}"; do
  if wait "${pids[$j]}"; then echo "ok    $j"; else echo "FAIL  $j"; sed 's/^/      /' "log.$j"; bad=1; fi
done
exit $bad
