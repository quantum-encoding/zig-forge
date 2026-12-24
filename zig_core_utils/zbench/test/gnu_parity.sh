#!/bin/bash
# Usage: gnu_parity.sh PROGRAM. Checks what zbench runs, measures, writes and returns.
# There is no GNU tool like it; the figures are checked with Python. Its small working
# folder stays in the system's temporary folder.
case $1 in /*) Z=$1 ;; *) Z=$PWD/$1 ;; esac
D=$(mktemp -d); cd "$D" || exit 1; fails=0; n=0
is() { n=$((n + 1)); [ "$2" = "$3" ] || { echo "FAIL: $1: expected [$2], got [$3]"; fails=$((fails + 1)); }; }
field() { python3 -I -c 'import json,sys
r = json.load(open(sys.argv[1]))["results"]
print(eval(sys.argv[2], {"r": r, "statistics": __import__("statistics")}))' "$1" "$2"; }

"$Z" -w 2 -r 3 'echo x >> log' > /dev/null; is "success" 0 $?
is "warm-up and measured runs" 5 "$(wc -l < log | tr -d ' ')"
"$Z" -w 1 -r 2 -p 'echo p >> order' -c 'echo c >> order' 'echo r >> order' > /dev/null
is "prepare, run and cleanup in order" "p r c p r c p r c" "$(tr '\n' ' ' < order | sed 's/ $//')"
"$Z" -w 0 -r 2 false > /dev/null 2>&1; is "a failure is reported" 1 $?
"$Z" -i -w 0 -r 2 false > /dev/null 2>&1; is "unless ignored" 0 $?
"$Z" -w 0 -r 1 -p false true > /dev/null 2>&1; is "a failing prepare command stops it" 1 $?
for bad in 0 -1 x '' 1x 99999999999999999999; do "$Z" -r "$bad" true > /dev/null 2>&1; is "$bad runs are refused" 1 $?; done

"$Z" -w 0 -r 4 'sleep 0.02' -n 'na"me\' 'sleep 0.06; exit 0' --export-json=r.json --export-markdown=r.md > shown
is "all runs are kept" "[4, 4]" "$(field r.json '[len(x["times"]) for x in r]')"
is "names survive in JSON" 'na"me\' "$(field r.json 'r[1]["command"]')"
is "the mean is right" True "$(field r.json 'all(abs(statistics.mean(x["times"]) - x["mean"]) < 1e-9 for x in r)')"
is "the median is right" True "$(field r.json 'all(abs(statistics.median(x["times"]) - x["median"]) < 1e-9 for x in r)')"
is "the deviation is right" True "$(field r.json 'all(abs(statistics.stdev(x["times"]) - x["stddev"]) < 1e-9 for x in r)')"
is "times are plausible" True "$(field r.json 'r[0]["min"] >= 0.02 and r[1]["min"] >= 0.06')"
is "a table line for each command" 4 "$(wc -l < r.md | tr -d ' ')"
is "the comparison names the fastest" 1 "$(grep -c '^sleep 0.02$' <(grep -B1 'is the fastest' shown))"
"$Z" -w 0 -r 1 "echo $(head -c 100000 /dev/zero | tr '\0' x)" > /dev/null 2>&1; is "a long command" 0 $?
"$Z" -w 0 -r 1 "$(printf 'true \377\001')" --export-json=u.json > /dev/null; is "odd bytes make valid JSON" 1 "$(field u.json 'len(r)')"

echo old > keep; "$Z" -w 0 -r 1 false --export-json=keep > /dev/null 2>&1; is "failed runs leave the old results" old "$(cat keep)"
"$Z" -w 0 -r 1 'echo ran > never' --export-json=/nodir/x > /dev/null 2>&1; is "a file that cannot be written" 1 $?
is "is noticed before anything runs" no "$([ -e never ] && echo yes || echo no)"
is "commands get no input" "" "$(echo data | "$Z" -w 0 -r 1 --show-output cat | grep data)"
echo "$((n - fails))/$n tests passed"
exit $((fails > 0))
