!ref jq
!setup
printf '{"a":1,"b":[1,2,3],"c":{"d":"x"},"n":null,"t":true,"f":1.5}\n' > j; printf '[{"id":1,"v":"b"},{"id":2,"v":"a"},{"id":3,"v":"b"}]' > l
!end
$T . j
$T -c . j
$T .a j
$T .c.d j
$T -r .c.d j
$T '.b[]' j
$T '.b[0]' j
$T '.b[-1]' j
$T '.b[1:]' j
$T '.b|length' j
$T keys j
$T 'map(.id)' l
$T '.[]|select(.v=="b")|.id' l
$T 'sort_by(.v)' -c l
$T 'group_by(.v)' -c l
$T '[.[]|.id]|add' l
$T '.a+1' j
$T '{x:.a,y:.b}' -c j
$T '.missing' j
$T '.a.b' j
$T -e .missing j
$T -n '1+2'
$T -s . -c j j
$T --arg x 5 '$x' -n
$T --argjson x 5 '$x+1' -n
$T 'to_entries' -c j
$T 'has("a")' j
$T 'type' j
$T '.[]|type' j
$T 'if .a==1 then "y" else "n" end' j
$T '.a as $x|$x*2' j
$T '"\(.a)-\(.c.d)"' j
$T 'del(.a)' -c j
$T '.a=5' -c j
$T '.a|=.+1' -c j
$T '..|numbers' j
$T 'bogus(' j
$T . nofile
echo '{bad' | $T .
echo '1 2 3' | $T .
echo '"\u00e9\n\ud83d\ude00"' | $T .
echo '"\u00e9"' | $T -a .
echo '1.0 1e3 100000000000000000000 0.1' | $T .
echo '[]' | $T .
echo '{}' | $T .
echo '[3,1,2]' | $T -c 'sort,min,max,reverse,unique'
echo '"a,b"' | $T -c 'split(",")'
echo '["a","b"]' | $T 'join("-")'
echo '"abc"' | $T 'test("b"),ltrimstr("a"),ascii_upcase'
echo '{"a":"<x>"}' | $T -r '@json,@text'
echo '["a b",1]' | $T -r '@csv,@tsv,@sh'
$T -S . j
$T --tab . j
$T --indent 1 . j
$T -j .a j
$T '.b|map(.>1)|any,all' j
$T 'try error("x") catch .' j
$T '.a//"d",.missing//"d"' j
$T 'range(3)' -n
$T 'reduce .b[] as $x (0;.+$x)' j
$T '[limit(2;.b[])]' -c j
$T 'def f(x):x*2;f(.a)' j
$T
$T --bogus . j
$T 'paths' -c j
$T 'with_entries(.value|=tostring)' -c j
$T 'tojson|fromjson|.a' j
: | $T .
