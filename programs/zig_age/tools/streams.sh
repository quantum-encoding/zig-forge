#!/bin/sh
# What the tools write to files that the shell opened goes after what is there:
# streams.sh ZAGE ZAGE_KEYGEN DIR. DIR has to exist.
set -u
zage=$(realpath "$1") keygen=$(realpath "$2")
cd "$3" || exit 1
failed=0

# The lines of a file have to begin like the arguments, one for each.
lines() {
    file=$1; shift
    if [ "$(wc -l < "$file")" -ne $# ]; then echo "$file: not $# lines"; cat "$file"; failed=1; return; fi
    n=0
    for want; do
        n=$((n + 1))
        case $(sed -n "${n}p" "$file") in "$want"*) ;; *) echo "$file: line $n is not: $want"; cat "$file"; failed=1; return ;; esac
    done
}

"$zage" -d -a nofile 2> new
echo earlier > old
"$zage" -d -a nofile 2>> old
{ echo earlier; "$zage" -d -a nofile; echo later; } > group 2>&1
lines new 'zage: error: ' 'zage: hint: '
lines old earlier 'zage: error: ' 'zage: hint: '
lines group earlier 'zage: error: ' 'zage: hint: ' later

echo earlier > keys
"$keygen" -pq=false >> keys 2>&1
"$keygen" -pq=false > key 2> public
grep -q '^earlier$' keys && [ "$(grep -c '^AGE-SECRET-KEY-1' keys)" -eq 1 ] && grep -q '^Public key: age1' keys || { echo 'keys: something is missing'; failed=1; }
to=$(sed -n 's/^Public key: //p' public)

echo one > input
echo earlier > plain
"$zage" -a -r "$to" input 2> warnings | "$zage" -d -i key >> plain 2>> warnings
lines plain earlier one
echo earlier > sealed
"$zage" -a -r "$to" input >> sealed 2>> warnings
[ "$(sed -n 1p sealed)" = earlier ] && [ "$(sed 1d sealed | "$zage" -d -i key 2>> warnings)" = one ] || { echo 'sealed: not readable after the first line'; failed=1; }
exit $failed
