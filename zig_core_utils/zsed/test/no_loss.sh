#!/bin/bash
# no_loss.sh TOOL: files that zsed -i must not lose. Works in a new folder under
# $TMPDIR and leaves it there.
set -u
T=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1"); W=$(mktemp -d "${TMPDIR:-/tmp}/zsed-loss-XXXXXX") || exit 1; cd "$W" || exit 1
bad=0
is() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got [$2], want [$3]"; bad=$((bad+1)); fi; }
# The script reads a pipe at its first line, which holds the edit until it is fed.
edit() { "$T" "$@" -e '1R gate' -e 's/old/edited/' f 2> err & pid=$!; exec 9> gate; }
go() { echo x >&9; exec 9>&-; wait $pid; }
for way in replaced changed; do for i in -i -i.bak; do
  mkdir "$way$i"; cd "$way$i"; mkfifo gate; yes old | head -n 200000 > f; edit $i; sleep 0.5
  if [ $way = replaced ]; then echo NEW > n; mv n f; else echo NEW >> f; fi
  go; is "$way, $i: an error" $? 4; is "$way, $i: the new version stays" "$(tail -n 1 f)" NEW
  is "$way, $i: the edited one, too" "$(cat sed?????? | grep -c edited)" 200000; is "$way, $i: no backup" "$(ls | grep -c bak)" 0; cd ..
done; done
mkdir t; cd t; mkfifo gate; echo old > f; edit -i; sleep 0.5; kill -TERM $pid; exec 9>&-; wait $pid; is "ended by a signal" "$? $(cat f) $(ls | grep -c sed)" "143 old 0"; cd ..
mkdir u; cd u; echo old > f; ln -s f l; "$T" -i.bak s/old/new/ f; is "plain edit" "$? $(cat f f.bak | tr '\n' ' ')" "0 new old "
"$T" -i --follow-symlinks s/new/newer/ l; is "through a link" "$? $(cat f) $([ -L l ] && echo link)" "0 newer link"
"$T" -i s/newer/last/ l; is "in place of a link" "$? $(cat f l | tr '\n' ' ')" "0 newer last "
cp f g; ln g g.bak; "$T" -i.bak s/newer/other/ g; is "a backup name that is the same file" "$? $(cat g g.bak | tr '\n' ' ')" "0 other newer "
is "no names left" "$(ls | grep -c '^sed')" 0
if [ "$(uname)" = Darwin ]; then
  # $CI, if set, can be on a FAT or exFAT disk, where macOS deletes "._f" with "f".
  for i in -i -i.bak; do D=$(mktemp -d "${CI:-$PWD}/be-XXXXXX"); echo old > "$D/own"; echo "somebody's" > "$D/._own"; echo old > "$D/two"; echo "somebody's" > "$D/._two.bak"; echo old > "$D/two.bak"
    "$T" $i s/old/new/ "$D/own" 2>/dev/null; "$T" $i s/old/new/ "$D/two" 2>/dev/null; is "a file beside it, $i" "$(cat "$D/._own" "$D/._two.bak" | tr '\n' ' ')$(ls "$D" | grep -c '^sed')" "somebody's somebody's 0"; done
  echo old > nd; chmod +a 'everyone deny delete' nd; "$T" -i.bak s/old/new/ nd 2>/dev/null; is "a file that may not be deleted" "$? $(cat nd) $(ls | grep -c '^sed') $([ -e nd.bak ] && echo backup)" "4 old 0 "; chmod -N nd
  mkdir nf; echo old > nf/f; chmod +a 'everyone deny delete_child' nf; for i in -i -i.bak; do "$T" $i s/old/new/ nf/f 2>/dev/null; is "a folder nothing may be deleted from, $i" "$? $(cat nf/f) $(ls nf | wc -l | tr -d ' ')" "4 old 1"; done; chmod -N nf
  xattr -w user.note text f; xattr -wx com.apple.ResourceFork 5253 f; "$T" -i s/newer/x/ f; is "attributes" "$? $(xattr -p user.note f) $(xattr -px com.apple.ResourceFork f | tr -d ' ')" "0 text 5253"
elif python3 -c 'import os; os.setxattr("f","user.note",b"text")' 2>/dev/null; then
  "$T" -i s/newer/x/ f; is "attributes" "$? $(python3 -c 'import os; print(os.getxattr("f","user.note").decode())')" "0 text"
else echo "SKIP attributes"; fi
echo "$bad failed; files in $W"; [ $bad = 0 ]
