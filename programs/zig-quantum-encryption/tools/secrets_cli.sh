#!/usr/bin/env bash
# The secrets program from outside, on Linux: secrets_cli.sh BIN DIR (a new directory)
set -u
bin=$1 d=$2 bad=0
mkdir -p "$d" && cd "$d" || exit 2
export SECRETS_DIR=$d/v SECRETS_PASSPHRASE=pass
want() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "WRONG: $1: $3"; bad=1; fi; }
sum() { cksum < "$SECRETS_DIR/vault.qvlt"; }

"$bin" set A 1 2>/dev/null; "$bin" set B "it's" 2>/dev/null
want "two values" "A=1,B=it's," "$("$bin" export | tr '\n' ,)"
want "shell form" "it's" "$(eval "$("$bin" env)"; echo "$B")"
want "mode" 600 "$(stat -c %a v/vault.qvlt 2>/dev/null || stat -f %Lp v/vault.qvlt)"
want "nothing left over" "vault.qvlt vault.qvlt.lock" "$(ls v | xargs)"

printf 'C=3\n\n# no\nnonsense\nexport D="4"\n' | "$bin" import 2>err
want "import goes on behind an empty line" "3 4" "$("$bin" get C) $("$bin" get D)"
want "import names what it skipped" 1 "$(grep -c 'Skipped 1 ' err)"

was=$(sum)
(printf 'E=5\nF='; head -c 70000 /dev/zero | tr '\0' x; echo) | "$bin" import 2>/dev/null
want "a line that is too long" "1 $was" "$? $(sum)"
head -c 65537 /dev/zero | tr '\0' x | "$bin" set G 2>/dev/null
want "a value that is too long" "1 $was" "$? $(sum)"
head -c 65536 /dev/zero | tr '\0' x | "$bin" set G 2>/dev/null
want "the longest value" 65536 "$("$bin" get G | wc -c | xargs)"
"$bin" delete G 2>/dev/null

printf 'a\001b\033' | "$bin" set J 2>/dev/null
want "JSON" "$(printf 'a\001b\033' | od -c)" "$("$bin" env --json | python3 -I -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["J"])' | od -c)"
"$bin" get A x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x >/dev/null
want "many arguments" 0 $?

# Without a terminal to ask at, the secrets that are piped in are not the passphrase.
was=$(sum)
for x in import "set N"; do
  printf 'export S=1\nT=2\n' | env -u SECRETS_PASSPHRASE SECRETS_DIR="$d/n" setsid "$bin" $x 2>/dev/null
  want "no passphrase from the input of $x" "1 no" "$? $([ -e n/vault.qvlt ] && echo yes || echo no)"
done
want "a passphrase from the input of get" 1 "$(echo pass | env -u SECRETS_PASSPHRASE setsid "$bin" get A 2>/dev/null)"

# What cannot be opened is not an empty vault.
if [ "$(id -u)" != 0 ]; then
  was=$(sum); chmod 200 v/vault.qvlt
  "$bin" set H 6 2>/dev/null; rc=$?; chmod 600 v/vault.qvlt
  want "an unreadable vault stays" "1 $was" "$rc $(sum)"
  chmod 500 v; "$bin" set H 6 2>/dev/null; rc=$?; chmod 700 v
  want "a full or read-only disk" "1 $was" "$rc $(sum)"
fi
if [ -e /dev/full ]; then "$bin" get A > /dev/full 2>/dev/null; want "output that does not fit" 1 $?; fi
mkdir w; mv v/vault.qvlt w/real; ln -s ../w/real v/vault.qvlt; "$bin" set K 7 2>/dev/null
want "a link stays" "yes 7" "$([ -L v/vault.qvlt ] && echo yes) $("$bin" get K)"
SECRETS_DIR=/$(head -c 5000 /dev/zero | tr '\0' x) "$bin" list 2>/dev/null
want "a path that is too long" 1 $?
for i in 1 2 3 4 5 6 7 8; do "$bin" set "P$i" x 2>/dev/null & done; wait
want "eight at a time" 8 "$("$bin" list | grep -c '^P')"

# As much as fits.
export SECRETS_DIR=$d/big
for i in $(seq 63); do printf 'V%s=' "$i"; head -c 65536 /dev/zero | tr '\0' x; echo; done | "$bin" import 2>/dev/null
# Behind the last of them: L with its lengths, 7 bytes, and the value.
head -c $((4 * 1024 * 1024 + 49 - $(wc -c < big/vault.qvlt) - 7)) /dev/zero | tr '\0' x | "$bin" set L 2>/dev/null
want "a vault filled to the last byte" 64 "$("$bin" list 2>/dev/null | wc -l | xargs)"
want "its size" $((4 * 1024 * 1024 + 49)) "$(wc -c < big/vault.qvlt | xargs)"
exit $bad
