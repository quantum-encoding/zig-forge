#!/bin/bash
# Usage: gnu_parity.sh PROGRAM. Results written out here, so that this runs without a
# jq to compare with; the comparison is in ../audit/cases/zjq.t. The small working
# folder stays in the system's temporary folder.
case $1 in /*) Z=$1 ;; *) Z=$PWD/$1 ;; esac
D=$(mktemp -d); cd "$D" || exit 1; fails=0; n=0
is() { n=$((n + 1)); [ "$2" = "$3" ] || { echo "FAIL: $1: expected [$2], got [$3]"; fails=$((fails + 1)); }; }
# Program, input, result with a space after each value.
j() { is "$1" "$3" "$(printf '%s' "$2" | "$Z" -c "$1" 2>&1 | tr '\n' ' ' | sed 's/ $//')"; }

j . '{"b":1,"a":[1.0,1e3,100000000000000000001]}' '{"b":1,"a":[1.0,1E+3,100000000000000000001]}'
j '.+0' '1.0 1e17 1e-5 0.1 1e1000' '1 1e+17 1e-05 0.1 1.7976931348623157e+308'
j '.[0]==.[1]' '[9007199254740993,9007199254740992]' false
j '[.[]|numbers]|add' '[1,"a",2,null]' 3
j '.a.b|=.+1' '{"a":{"b":1}}' '{"a":{"b":2}}'
j '.[]+=(10,20)' '[1,2]' '[11,12] [21,22]'
j '(.[]|select(.>=2))|=empty' '[1,5,3,0,7]' '[1,0]'
j 'del(.[1,3],.[-1])' '[0,1,2,3,4]' '[0,2]'
j '.[1:3]=["x"]' '[0,1,2,3]' '[0,"x",3]'
j '[paths]' '{"a":[1]}' '[["a"],["a",0]]'
j '[limit(3;repeat(1))]' null '[1,1,1]'
j 'path(limit(1;.a,.b))' null '["a"]'
j 'reduce .[] as [$i,$j] (0;.+$i*$j)' '[[1,2],[3,4]]' 14
j '[foreach .[] as $x (0;.+$x;[$x,.])]' '[1,2]' '[[1,1],[2,3]]'
j '.[] as [$a] ?// $a|[$a]' '[[1],2]' '[1] [2]'
j 'label $f|.[]|if .>1 then .,break $f else . end' '[1,2,3]' '1 2'
j 'try error({a:1}) catch .a' null 1
j '[.[]|try if .>1 then error("x") else . end catch "c"]' '[1,2]' '[1,"c"]'
j 'def f(g;$x): g+$x; f(.a;2)' '{"a":1}' 3
j 'def f: if .>=300000 then . else .+1|f end; f' 0 300000
j 'group_by(.a)|map(length)' '[{"a":1},{"a":2},{"a":1}]' '[2,1]'
j 'sort' '[{"a":1},[1],"b",2,true,null,false]' '[null,false,true,2,"b",[1],{"a":1}]'
j 'to_entries,with_entries(.value+=1)' '{"a":1}' '[{"key":"a","value":1}] {"a":2}'
j '[match("(?<x>a)|b";"g")|.offset]' '"éab"' '[1,2]'
j 'gsub("(?<c>[aeiou])";"<\(.c)>")' '"hello"' '"h<e>ll<o>"'
j '[scan("\\d+")],test("^x"),[splits(", *")]' '"1, 22"' '["1","22"] false ["1","22"]'
j 'capture("(?<y>\\d{4})-(?<m>\\d+)")' '"on 2024-05"' '{"y":"2024","m":"05"}'
j 'test("a(?=b)"),test("(?<!a)b"),test("(a)\\1"),test("A";"i")' '"ab"' 'true false false true'
j '@csv,@tsv,@sh' '["a\"b",1,null]' '"\"a\"\"b\",1," "a\"b\t1\t" "'"'a\\\"b'"' 1 null"'
j '@uri,@html,@base64,(@base64|@base64d)' '"é<&>"' '"%C3%A9%3C%26%3E" "é&lt;&amp;&gt;" "w6k8Jj4=" "é<&>"'
j 'todate,(gmtime|mktime),strftime("%A %j")' 1425599621 '"2015-03-05T23:53:41Z" 1425599621 "Thursday 064"'
j 'fromdate' '"2015-03-05T23:51:47Z"' 1425599507
j '[tostream]|fromstream(.[])' '{"a":[1,{"b":2}]}' '{"a":[1,{"b":2}]}'
j 'length,utf8bytelength,explode' '"é😀"' '2 6 [233,128512]'
j . '"\ud83d\ude00\u0000\/"' '"😀\u0000/"'
is "nothing is lost of a stream" "50000" "$(seq 1 50000 | "$Z" . | uniq | wc -l | tr -d ' ')"
is "inputs" 500500 "$(seq 1 1000 | "$Z" -n 'reduce inputs as $x (0;.+$x)')"
is "--stream" '[[0],1] [[1,"a"],2] [[1,"a"]] [[1]]' "$(echo '[1,{"a":2}]' | "$Z" -c --stream . | tr '\n' ' ' | sed 's/ $//')"
is "a value across files" '[1,2]' "$(printf '[1,' > a; printf '2]' > b; "$Z" -c . a b)"
is "variables" '["1",2,{"positional":["x"],"named":{"a":"1","b":2}}]' "$("$Z" -nc --arg a 1 --argjson b 2 '[$a,$b,$ARGS]' --args x)"
is "sorted keys, indented" "$(printf '{\n  "a": 1,\n  "b": []\n}')" "$(echo '{"b":[],"a":1}' | "$Z" -S .)"
mkdir lib; echo 'def f: "from m"; def g: f;' > lib/m.jq; is "modules" '"from m"' "$("$Z" -L lib -n 'import "m" as m; m::g')"
bad() { printf '%s' "$2" | "$Z" "$1" > /dev/null 2>&1; local rc=$?; is "status of $1 with $(printf '%.20s' "$2")" "$3" $rc; }
bad . '[1,2' 5; bad . '{"a" 1}' 5; bad . 'tru' 5; bad '.a' '[1]' 5; bad '.a |' 1 3; bad 'nosuch' 1 3
bad . "$(printf '[%.0s' $(seq 1 100000))" 5
"$Z" . nofile > /dev/null 2>&1; is "a missing file" 2 $?
echo null | "$Z" -e . > /dev/null; is "-e with null" 1 $?
is "deep values from a program" true "$("$Z" -n 'reduce range(100000) as $i (null;[.])|.==.')"
echo "$((n - fails))/$n tests passed"
exit $((fails > 0))
