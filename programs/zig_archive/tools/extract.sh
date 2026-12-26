#!/usr/bin/env bash
# Whether zarchive makes the same files as GNU tar, bsdtar, cpio and unzip do, and these the same
# from archives of zarchive. usage: extract.sh ZARCHIVE WORKDIR     WORKDIR has to be new
set -uo pipefail
z=$(realpath "$1"); here=$(cd "$(dirname "$0")/.." && pwd); mkdir "$2" && cd "$2" || exit 1
# Some programs take the umask off what the archive says, others do not.
fail=0; n=0; umask 0; log=$PWD/log
# Kind, mode without setuid and the like, links, seconds, name and target; and the contents.
tree() { (cd "$1" && find . -mindepth 1 \( -type d -printf '%y %m - - %P\n' -o -type l -printf '%y - - - %P %l\n' -o -printf '%y %m %n %Ts %P\n' \) | sed -E 's/^(. )[0-9]([0-9]{3} )/\1\2/' | LC_ALL=C sort; find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum); }
same() { n=$((n + 1)); diff <(tree "$2") <(tree "$3") > d || { echo "DIFFERS: $1"; head -6 d | cut -c1-200; fail=1; }; }
try() { "${@:2}" 2> "$log" || { echo "FAILS: $1"; head -3 "$log"; fail=1; }; }
for f in "$here"/vectors/made/*; do
  b=$(basename "$f"); mkdir "$b" "$b.other"
  case $b in
    expected.txt | joined.cpio | cpython-zstd.zip | gnu-v7.tar) continue ;;
    *.tar) "${TAR:-tar}" -C "$b.other" -xf "$f" 2> "$log" ;;
    *.cpio) (cd "$b.other" && cpio -idm --quiet < "$f" 2> "$log") ;;
    *.zip) unzip -q "$f" -d "$b.other" 2> "$log" ;;
  esac
  # Only the superuser makes devices, and cpio makes pipes.
  find "$b.other" \( -type p -o -type c -o -type b \) -delete
  try "$b" "$z" extract -C "$b" --skip-special --any-links "$f" 2> /dev/null
  # unzip takes the time of MS-DOS here, which is rounded.
  [ "$b" = 7zip.zip ] && find "$b" "$b.other" -type f -exec touch -d @0 {} +
  same "$b" "$b" "$b.other"
done
# A tree with something of everything, there and back.
mkdir -p from/t/ro from/t/empty; (cd from/t && seq 100000 > numbers && : > nothing && echo x > ro/x && ln -s ../numbers ro/l && printf 'a\n' > $'line\nbreak' && echo > größe && truncate -s 300000 zeros && chmod 750 numbers && touch -d @1000000001 numbers && chmod 555 ro)
for e in tar tar.gz tgz tar.zst cpio cpio.gz cpio.zst zip; do
  (cd from && try "create $e" "$z" create "../t.$e" t); try "test $e" "$z" test "t.$e" > /dev/null
  mkdir "back.$e" "by.$e"; try "extract $e" "$z" extract -C "back.$e" "t.$e"; same "back from $e" from "back.$e"
  case $e in
    tar*|tgz) "${TAR:-tar}" -C "by.$e" -xf "t.$e" ;;
    cpio) (cd "by.$e" && cpio -idm --quiet < ../t.cpio) ;;
    cpio.gz) (cd "by.$e" && gzip -dc ../t.cpio.gz | cpio -idm --quiet) ;;
    cpio.zst) (cd "by.$e" && zstd -qdc ../t.cpio.zst | cpio -idm --quiet) ;;
    # unzip would put another character in the place of the line feed.
    zip) bsdtar -C "by.$e" -xf t.zip ;;
  esac
  same "others from $e" from "by.$e"
done
xz -k t.tar; mkdir back.xz; try "extract xz" "$z" extract -C back.xz t.tar.xz; same "back from xz" from back.xz
for f in t.tar.gz t.tar.zst t.tar.xz; do
  head -c -3 "$f" > cut; "$z" test cut > "$log" 2>&1 && { echo "TAKES a cut $f"; fail=1; }
  (cat "$f"; echo more) > cut; "$z" test cut > "$log" 2>&1 && { echo "TAKES more behind $f"; fail=1; }
done
# Files on another file system that have the archive's inode number go into it all the same.
got=$(unshare -Urm bash -c 'mkdir one two && mount -t tmpfs x one && mount -t tmpfs x two && touch two/{1..40} && "$1" create one/a.tar two && "$1" list one/a.tar | grep -c /[0-9]' _ "$z")
[ "$got" = 40 ] || { echo "MISSES files of another file system: $got of 40"; fail=1; }
echo "$n comparisons"; [ $fail = 0 ] && echo "all the same"; exit $fail
