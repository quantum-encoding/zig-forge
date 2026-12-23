!ref jq
!setup
printf '{"a":1,"b":[1,2,3],"c":{"d":"x"},"n":null,"t":true,"f":1.5}\n' > j; printf '[{"id":1,"v":"b"},{"id":2,"v":"a"},{"id":3,"v":"b"}]' > l
printf '{"z":"\\u00e9\\u4e2d\\ud83d\\ude00\\u007f","b":{"y":1,"x":2},"a":"q\\"\\\\\\n"}\n' > u; printf '[1,[],{"a":[null,true,"x"],"b":{}}]\n' > s; printf '{"a":1}\n[1,2\n' > bad; mkdir d lib
printf '# a program\n.a, # first\n(.b?|length?)\n' > p.jq; printf 'module {"name":"m","v":[1,"2"]};\nimport "d" as $d;\ndef g: 2; def f: g+1;\n' > lib/m.jq; echo '{"x":1} 2' > lib/d.json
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
# Options
$T -s . j
$T -sc . j l
$T -n '[inputs]' -c j l
$T -c input,. j j
$T -nc 'input,input' j l
$T -R . j
$T -Rs . j l
$T -Rnc '[inputs]' l
printf 'a\nb' | $T -R .
printf '' | $T -Rs .
printf 'a\n\nb\n' | $T -Rc '[.]'
$T -r '.c.d,.a' j
$T -j '.c.d,.a' j
$T --raw-output0 '.c.d,.a' j | od -c
$T -a . u
$T -ra . u
$T -Sc . u
$T -S . u
$T -C . j | cat -v
$T -Cc . l | cat -v
$T -C '[],{},[[]],[{}],{"a":[]}' j | cat -v
JQ_COLORS='0;31:0;32:0;33:0;34:0;35:0;36:0;37:1;31' $T -C . j | cat -v
JQ_COLORS=x $T -C . j | cat -v
NO_COLOR=1 $T . j
$T -M . j
$T --tab . j
$T --indent 0 . j
$T --indent 7 . l
$T --indent 8 . j
$T --indent x . j
$T --indent
$T --tab --indent 1 . j
$T -c --indent 3 . j
$T --stream -c . j l
$T --stream -c . s
$T -nc --stream '[inputs]' j
$T -c --stream 'select(length==2)|.[0]|=map(tostring)' j
$T -nc 'fromstream(inputs)' --stream l
$T -nc '[1|truncate_stream(inputs)]' --stream l
$T -sc --stream . l
$T --stream-errors -c . j
printf '[1,{"a":2' | $T -c --stream .
printf '[1,[2,3' | $T -c --stream .
printf '3 [] {} "x" [[]] [{}]' | $T -c --stream .
$T --seq -c . j | od -c | head
printf '\036[1]\036{"a":1}\n' | $T --seq -c . | od -c
$T --arg a 1 --arg b 2 -nc '[$a,$b,$ARGS.named]'
$T --arg a 1 --arg a 2 -nc '$a'
$T --argjson a '{"x":[1]}' -nc '$a.x'
$T --argjson a '{' -n 1
$T --argjson a '1 2' -n 1
$T --arg a
$T -n '$a'
$T --slurpfile a l -nc '$a'
$T --rawfile a l -nc '$a'
$T --slurpfile a nofile -n 1
$T --slurpfile a bad -n 1
$T -nc '$ARGS' --args a b
$T -nc '$ARGS' --jsonargs 1 '{"a":2}'
$T -nc '$ARGS' --jsonargs '{'
$T -nc --args '[$ARGS.positional[]|ascii_upcase]' a -- b
$T -f p.jq j
$T -f p.jq -c j l
$T --from-file p.jq j
$T -f nofile j
$T -e .a j
$T -e .n j
$T -e empty j
$T -e false j
$T -e '.a,.n' j
$T -e '.n,.a' j
$T -ne 'error("x")'
$T . nofile j
$T . j nofile
$T . bad j
$T . j bad j
$T .a d
$T -n 'input_filename'
$T 'input_filename,input_line_number' j l
$T
$T -n
$T --bogus .
$T -Z .
$T -h | head -c 0
$T -nr '"a","b"'
$T -L lib 'import "m" as m; m::f' j
$T -L lib 'include "m"; f,g' j
$T -L lib 'import "d" as $d; $d' -c j
$T 'import "zz" as z; 1' j
$T -Llib -n 'import "m" as m; m::nope'
$T -L lib -nc '"m"|modulemeta'
$T . > /dev/full < j
$T . j >&-
$T . <&-
# Input
for i in NaN Infinity -Infinity nan -nan nul tru +1 1. .5 '[1,]' '{"a":1,}' '[1 2]' '{"a" 1}' '{1:2}' '"a' '"\x"' '"\ud800"' '"\udc00x"' '"\ud83d\u0041"' '[' ']' '{"a"' '{,}' '1 2 [' '"\u12"' abc 1a "'a'" '{"a":}' '[1}' : '"a""b"' truefalse '[1][2]' - --1 1e '{"a":1 "b":2}' '"\u0000"' 0x10 '{"a":1,"a":2}' '[1,2' '{"a":1' '1,2' '[,1]' '{"a":1:2}' '[1:2]' '[true false]' '""' '"\/"' '1 true"a"[]' '{"b":1,"a":2,"b":3}'; do printf '%s' "$i" | $T -c .; echo "$i $?"; done
printf '"a\nb"' | $T .; printf '"\t"' | $T .; printf '\357\273\277[1]' | $T -c .; printf '"\377\303"' | $T . | od -c; printf '"\303\251\360\237\230\200"' | $T -c '.,length,utf8bytelength'
python3 -c 'print("[" * 256 + "]" * 256)' | $T -c . | md5sum; python3 -c 'print("[" * 257 + "]" * 257)' | $T -c .; python3 -c 'print("[" * 1000000)' | $T .; python3 -c 'print("{\"a\":" * 300)' | $T .
echo '1.0 1e3 1E3 1.50e2 100000000000000000000 0.1 1e1000 -1e1000 1e-5 1e-7 0.00001 0.0000001 1.000e-8 -0 -0.0 0e10 0.0 123456789012345678901234567890.5 1e17 1e400 5e-324 1e-400 00012 3.14159265358979323846264338327950288 1e+2 12e-1 0.10 100 1000000000000000 12345678901234567 0.000123 -0.5 1.5e300' | $T -c '.,.+0,-.,tojson,tostring,(.==1)'
echo '[100000000000000000001,100000000000000000000,1e1000,9007199254740993,9007199254740992,0.1,0.10,-3,-3.0]' | $T -c 'sort,unique,max,min,add,(.[0]==.[1]),(.[3]==.[4]),(.[3]+0==.[4]+0),(.[0]<.[1]),map(floor)'
seq 1 5000 | $T -c 'select(.%997==0)'; seq 1 100000 | $T -n 'reduce inputs as $x (0;.+$x)'; python3 -c 'import json;print(json.dumps({"k%d"%i:i for i in range(2000)}))' | $T -c 'to_entries|map(select(.value%500==0))|from_entries,(length)'
python3 -c 'import json;print(json.dumps({"k%d"%i:i for i in range(300)}))' | $T -c 'del(.[keys[]|select(test("1"))])|length,.k2,.k1,(keys|length),has("k11"),(.k11=5|.k11)'
# Programs
$T -nc '[range(10)]|.[3:7]=["x"]|.[-1]=null|del(.[0,2,4])'
$T -c 'to_entries,(.b|to_entries)' j
$T -c 'path(..)' j
$T -c '[paths(type=="number")]' j
$T -c 'tostream' j
$T -c 'del(.b[0],.b[2],.c),delpaths([["a"],["b",1]])' j
$T -nc 'path(limit(1;.a,.b)),path(first(.a,.b)),[paths],path(.a[1:][0]),path(getpath(["a","b"])),path(if .a then .b else .c end),path(.a//.b),path(select(.a==null))'
$T -nc '[.[]?,1]|.[0] as $x|def f($a;b): $a+b; f($x;2),([1,2]|map(f(.;.)))' 
$T -nc 'def fac: if .<2 then 1 else .*(.-1|fac) end; [range(8)|fac]'
$T -nc 'def f(x): x|x; 2|f(.*.)'
$T -nc 'def r(n): if n>0 then n,r(n-1) else empty end; [r(5)]'
$T -n 'def f: if .>=200000 then . else .+1|f end; 0|f'
$T -n '[limit(100000;repeat(1))]|length'
$T -n 'last(range(100000))'
$T -n 'reduce range(100000) as $i ([];.+[$i])|length'
$T -n '[recurse(if .<10000 then .+1 else empty end)]|length' 
$T -n 'reduce range(100000) as $i ("";.+"ab")|length'
$T -n 'reduce range(20000) as $i (1;[.])|tojson|length'
$T -nc '"x"*3,("ab"*2.7),("a,b,,c"/","),([1,2,2,3]-[2]),({} + {a:1}),(null+1),(1+null)'
$T -n '"x"*1e10'
$T -nc '[.]|tojson|fromjson'
$T -nr '@tsv "\(["a\tb",1,null,true])",@csv "\(["a\"b",1.5,null,false])",@sh "echo \("a b")",@html "<b>\("<&>")</b>",@uri "?q=\("a b&c")",@base64 "\("hi")",@json "\({a:"x"})"'
$T -nc '. as [$a,[$b],{c:$c,$d,"e":$e,("f"+"g"):$f}]|[$a,$b,$c,$d,$e,$f]'
$T -nc '[[1,[2],{"c":3,"d":4,"e":5,"fg":6}]|.[2] as {$c,$d,"e":$e,("f"+"g"):$f}|$c,$d,$e,$f]'
$T -nc '[[3]]|.[] as [$a] ?// $a|$a'
$T -nc '[[1,2],[3,4]]|.[] as [$a,$b]|{a:$a,$b}'
$T -nc 'label $out|foreach (1,2,3) as $i (0;.+$i;if .>2 then .,break $out else . end)'
$T -nc '[foreach range(5) as $i (0;.+$i;[$i,.])]'
$T -nc 'try (1,error("a"),2) catch .'
$T -nc '[.[]?|try error catch .]'
$T -nc 'try error("x") catch error("y")'
$T -nc '(try error("x"))|1'
$T -nc '[1,2]|try .a catch .,.[0]'
$T $'# comment\n.a # more\n' j
$T $'.a |\n .b' j
$T '.["a","c"]' -c j
$T '."a"' j
$T '.c."d"' j
$T '.c["d"]' j
$T '.c.["d"]' j
$T '.b.[0]' j
$T '..' -c j
$T '.. .a?' -c j
$T '{a,"c",$__loc__,"x\(1)":2,(.c.d):3,"b":.b[0]}' -c j
$T '{(1):2}' j
$T '{a:1 b:2}' j
$T '.a b' j
$T '.[' j
$T 'if 1 then 2' j
$T 'nosuch(1)' j
$T '$x' j
$T 'reduce . as $x' j
$T '"\(1' j
$T '"abc' j
$T '1 as $x' j
$T '}' j
$T '.a.' j
$T '%' j
$T '&' j
$T '' j
$T ' ' j
# Functions, messages and orders
$T -nc '"aab"|[gsub("a";"b","c")],[sub("(?<x>.)";"1","2")],[gsub("";"-")],[gsub("(?<x>a)";"<\(.x)>")]'
$T -nc '"aab"|gsub("a";1)'
$T -nc '"abAB"|[match("a";"gi")]'
$T -nc '"abc"|[match("";"g").offset]'
$T -nc '"xéyé"|[match("é";"g")|.offset,.length]'
$T -nc '"abc"|[match("(x)?(?<n>b)").captures]'
$T -nc '"a1b2"|[scan("[a-z]([0-9])")],[scan("[0-9]")],capture("(?<l>[a-z])(?<d>\\d)")'
$T -nc '"a b"|[splits(" ")],split(" +";null)'
$T -nc '"a\nb"|[match("^.";"g").string],[match(".$";"g").string],test("a.b"),test("a.b";"s")'
$T -nc '"abc"|test("(")'
$T -nc '1|test("a")'
$T -nc '"a"|test(1)'
$T -nc '"a"|test("a";"q")'
$T -nc '"a"|test(["A","i"])'
$T -nc '[{"name":"a","value":1},{"k":"b","v":2},{"key":null,"value":3},{"key":false},{"key":1}]|from_entries'
$T -nc '{"a":[1,{"b":2}]}|[tostream]'
$T -nc '[1,[2,3]]|[1|truncate_stream([[0],1],[[1,0],2],[[1,0]],[[1]])]'
$T -nc 'fromstream([[0],1],[[1],2],[[1]])'
$T -nc '0|todate,gmtime,(gmtime|mktime,todate),strftime("%A %d %B %Y %j %U %Z")'
$T -nc '1425599621.678|gmtime,todate'
$T -nc '"2015-03-05T23:51:47Z"|fromdate,strptime("%Y-%m-%dT%H:%M:%SZ"),(strptime("%Y-%m-%dT%H:%M:%SZ")|mktime)'
$T -nc '"x"|strptime("%Y")'
$T -nc '"Thu, 05 Mar 2015 23:51:47 +0100"|strptime("%a, %d %b %Y %H:%M:%S %z")'
$T -nc '"x"|mktime'
$T -nc '[1]|mktime'
$T -nc '"x"|strftime("%Y")'
$T -nc '[2024,1,31,0,0,0,0,0]|mktime,strftime("%F %a")'
$T -nc '"x"*-1,"x"*0,("x"*nan)'
$T -nc '[1,2,3]|.[1:]|=map(.*2)'
$T -nc '{}|.a.b.c=1|.d[2]=0'
$T -nc 'null|.[1:3]=[1]'
$T -nc '[1,2,3]|del(.[0,2]),del(.[-1]),del(.[1:]),del(.[5]),to_entries'
$T -nc '{"a":1}|del(.[0])'
$T -nc '[1]|del(.a)'
$T -nc '1|del(.a)'
$T -nc '{"a":1}|delpaths([["a","b"]])'
$T -nc '{"a":1,"b":2}|del(.a,.b)'
$T -nc '[3,1,2]|sort_by(-.),min_by(-.),max_by(-.),group_by(.%2),unique_by(.%2)'
$T -nc '{}|sort'
$T -nc '[[1,2],[3]]|add,flatten,transpose,combinations'
$T -nc '[1,[2,[3]]]|flatten(1),flatten(-1)'
$T -nc '"a,b, c"|split(", ")'
$T -nc '[1,null,"a",true]|join("-")'
$T -nc '[[1]]|join(",")'
$T -nc '[[]]|join(",")'
$T -nc '[1,2,3,1]|index(1),rindex(1),indices(1),indices([1,2]),index([])'
$T -nc '"abab"|index("b"),rindex("b"),indices("ab"),indices("")'
$T -nc 'null|index("a")'
$T -nc '1|index("a")'
$T -nc '"abc"|.[1:],.[:-1],.[5:],explode,(explode|implode),utf8bytelength,length,ascii_downcase,@json,tojson,tostring'
$T -nc 'true|length'
$T -nc 'null|length,not'
$T -nc '-5|length,abs,fabs'
$T -nc '{"a":[1,2]}|contains({a:[1]}),inside({a:[1,2,3]}),(["foobar"]|contains(["bar"]))'
$T -nc '1|contains("a")'
$T -nc '[limit(0;1,2)],[limit(-1;1,2)],[first(empty)],[nth(1;1,2,3)],nth(5;1)'
$T -nc '[1,2]|nth(-1)'
$T -nc '[1]|first,last,nth(0),([]|first,last)'
$T -nc '[range(5;0;-2)],[range(0;1;0.3)],[range(1;2;0)]|length'
$T -nc '[while(.<3;.+1)]'
$T -nc '0|[while(.<3;.+1)],until(.>3;.+1)'
$T -nc '1.5|frexp,modf,ldexp(.;2),scalb(.;1),scalbln(.;1),significand,logb,gamma,trunc,round,ceil,nearbyint'
$T -nc '[1,2]|IN(1),IN([1,2]),any,all,(.[]|IN(2,3))'
$T -nc 'INDEX({"id":1},{"id":2};.id)'
$T -nc '{"a":1}|has("b","a"),(try has(0) catch .)'
$T -nc '[1]|has(0,1,-1)'
$T -nc '{"a":[{"b":1},{"b":2}]}|pick(.a[1].b)'
$T -nc '[1,2]|debug|stderr'
$T -nc 'debug("x\(1)")'
$T -nc '"a"|ltrimstr("a"),rtrimstr("b"),startswith("a"),endswith(1)'
$T -nc '1|ltrimstr("a")'
$T -nc '"abc"|sub("(?<x>b)";"[\(.x)]";"g")'
$T -nc 'ltrimstr'
$T -nc 'try error({}) catch .,try error catch .,(try (1,error("x"),3) catch .)'
$T -nc '.a as [$x,{b:$y}]|1'
$T -nc '[1,{"b":2}] as [$x,{b:$y}]|$x,$y'
$T -nc '[[1,2]]|.[] as [$a] ?// $a|[$a]'
$T -nc '[3]|.[] as [$a] ?// $a|if ($a|type)=="number" then $a else error("no") end'
$T -nc '{"k":"a","a":5} as {k:$k,(.x,"a"):$v}|$v'
$T -nc '[.[]?]'
$T -nc '1|.[]?'
$T -nc '1|try .[] catch .'
$T -nc '{"a":1}|.["a","b"]'
$T -nc '"\u00e9"|@uri,@html,@json,@text,(@base64|.,@base64d)'
$T -nc '["x y",1,null]|@sh'
$T -nc '[{}]|@sh'
$T -nc '[{}]|@csv'
$T -nc '1|@csv'
$T -nc '"a b"|@sh "echo \(.)"'
$T -nc '"=="|@base64d'
$T -nc '"YWJj"|@base64d'
$T -nc '"YW"|@base64d'
$T -nc 'splits("a")'
$T -nc '{"a":1}|to_entries,with_entries(.value+=1),map_values(.+1),map_values(empty),(.[]+=1),keys,add,any,all'
$T -nc '[1,2]|map_values(empty)'
$T -nc '[[2,1],[1]]|walk(if type=="array" then sort else . end)'
$T -nc 'tojson,([1,{"a":nan}]|tojson),("[1,2"|fromjson)'
$T -nc '"nan"|fromjson'
$T -nc '"1 2"|fromjson'
$T -nc '""|fromjson'
$T -nc '" 12 "|tonumber,("0x1"|tonumber)'
$T -nc '[]|tonumber'
$T -nc '[1,2,3]|bsearch(2),bsearch(0),bsearch(5)'
$T -nc 'getpath(["a",0,"b"])'
$T -nc '{"a":1}|getpath(["a","b"])'
$T -nc '[splits("a","b")]'
$T -nc 'ascii(65)'
$T -nc '[65]|implode'
$T -nc '"a"|implode'
$T -nc '[-1]|implode'
$T -nc '[55296]|implode'
$T -nc 'halt'
$T -nc '"bye\n"|halt_error(0)'
$T -nc 'null|halt_error'
$T -nc 'label $f|1,break $f,2'
$T -nc 'break'
$T -nc '[label $a|label $b|1,break $a,2]'
$T -nc 'def f: def g: 3; g; f'
$T -nc 'def f(g;$x): g+$x+x; f(1;2)'
$T -nc '[recurse(if .<3 then .+1 else empty end)]'
$T -nc '2|[recurse(if .<3 then .+1 else empty end)],[recurse(.*.;.<100)]'
$T -nc 'getpath(1)'
$T -nc '[1,2]|getpath(["a"])'
$T -nc 'path(..)'
$T -nc '[[1]]|[path(..)]'
$T -nc 'try (label $out|error("x")) catch .'
$T -nc '1 as $x|[$x,$x+1]|.[1] as $x|$x'
$T -nc 'if empty then 1 else 2 end'
$T -nc '[if (true,false) then 1 else 2 end]'
$T -nc '[true,false|not]'
$T -nc '(true,false) and (true,false)'
$T -nc '(true,false) or (true,false)'
$T -nc '[1,null,2|.//3]'
$T -nc '[(false,null)//(3,4)]'
$T -nc 'first(range(10;0;-1))'
$T -nc 'error("a\u0000b")'
$T -nc '"x" as $x|"a\($x|ascii_upcase)b"'
$T -nc 'ltrimstr(1)'
$T -nc 'tojson|tojson'
$T -nc '[1,2,3]|IN(.[];2,3)'
$T -nc 'getpath(["a","b"])=5'
$T -nc 'to_entries'
$T -nc '[splits]'
$T -nc '@foo'
$T -nc '1 +'
$T -nc '{(1):2}'
$T -nc '{a:1}|.a as $x|{$x,"b":2,"c\(1)":3,@text "d":4,$__loc__}'
$T -nc '"abc"|[match("(x)?b";"g")]'
$T -nc '"ab"|[match("(a)|b";"g")]'
$T -nc '"ab"|capture("(?<n>x)?(?<m>a)")'
$T -nc '{a:1}|.[null]'
$T -nc 'null|.[null]'
$T -nc '[1]|.[null]'
$T -nc '{} + 1'
$T -nc '[] - 1'
$T -nc '{"a":nan}|.a<1'
$T -nc '[1,2,3]|.[1.2:2.5]'
$T -nc '"abc"|.[1.2:2.5]'
$T -nc '[1,2,3]|.["a"]?'
$T -nc '{(null):1}'
$T -nc '. as {a:$x} | $x'
$T -nc '"x"|.a?'
$T -nc 'try error("\(1)") catch .'
$T -nc '[.[]?]|length'
$T -nc 'null|.[]'
$T -nc '"a"|.[]'
$T -nc '{"b":1,"a":2}|keys,keys_unsorted,tojson,.[],(to_entries|map(.key))'
$T -nc '{"a":{"b":2}}|.a.b|=empty'
$T -nc '{"a":[1,2,3]}|.a[1:]|=map(.+1)'
$T -nc '[1,2,3]|.[1:][0]=9'
$T -nc '[1,2,3]|del(.[1:][0])'
$T -nc '{"a":1}|.a+=1,.a-=1,.a*=5,.a/=2,.a%=2,.b//=7'
$T -nc '[1,2]|.[]+=(10,20)'
$T -nc '{"a":[{"b":1}]}|[paths]'
$T -nc '{} | .a["b"].c'
$T -nc '{"a":{"b":1}}|to_entries[0].value.b'
$T -nc '[3,[1],"a",null,true,{"a":1},false]|sort'
$T -nc '[{"a":1,"b":2},{"a":1}]|sort,unique_by(.a),group_by(.b)'
$T -nc '[]|min,max,add'
$T -nc '1 as $x|2 as $y|[$x,$y,$__loc__.line]'
$T -nc '"\u0000\u001f\u007f\ud83d\ude00\\/"'
$T -nc '@json "x\([1,{"a":"b"}])y"'
$T -nc '[1,2,3,4]|.[1:3]|=[]'
$T -nc '[range(10)]|.[2:4]=["a"]|.[-2:]=[]'
$T -nc 'reduce range(5) as $i ([];.+[$i])|.[1:4]'
$T -nc '[1,[2]]|getpath([1,0]),getpath([5,0])'
$T -nc '{"a":1}|getpath(["b","c"])'
$T -nc 'ascii_downcase'
$T -nc '1|ascii_upcase'
$T -nc '[1]|join(",")'
$T -nc '["a"]|join(1)'
$T -nc '"a"|explode|.[0]|tojson'
$T -nc '1|tojson|fromjson'
$T -nc '"1e1000"|tonumber'
$T -nc '[1e500,-1e500]|tojson'
$T -nc '1e17,1e16,123456789012345678901,0.1,1.5e300,1e-7,100,1.10'
$T -nc '1e17+0,1e16+0,1e-7+0,0.1+0.2,3.0+0,1e15+0,123456789.123+0'
$T -nc '-0,0*-1,-(0)'
$T -nc '[.1,1.,1e3]'
$T -nc '10/3,1/3,2/3*3'
$T -nc '9007199254740993,9007199254740993+0,[9007199254740993]|tojson'
$T -nc '1000000000000000000000|.,.+0'
$T -nc '"2024-02-30"|strptime("%Y-%m-%d")'
$T -nc '"12/31/99"|strptime("%D")'
$T -nc '1700000000.5|strftime("%s %c")'
$T -nc '1700000000|strftime("%e|%I|%p|%y|%V|%G|%u|%w|%D|%T|%R|%r|%h")'
$T -nc '"10 Jan 2020"|strptime("%d %b %Y")|mktime'
$T -nc '[1,2]|todate'
$T -nc '"a"|todate'
$T -nc '1e20|todate'
$T -nc '-1|todate'
$T -nc '{"a":1} * {"a":{"b":2}}'
$T -nc '{"a":{"b":2}} * {"a":1}'
$T -nc '[[1,2],[3,4]]|combinations'
$T -nc '2|[combinations(2)]'
$T -nc '[0,1]|[combinations(2)]'
$T -nc 'splits'
$T -nc '[1,2,3]|any(.>2),all(.>0),any(empty;.)'
$T -nc '"abc"|test("B";"i"),test("b";"x"),[scan("(a)(b)?")]'
$T -nc '"test"|ltrimstr("te")|rtrimstr("t")'
$T -nc '[1,2]|tostream'
$T -nc 'ltrimstr("a")'
$T -nc '"x"|error(null)'
$T -nc 'try error(null) catch .'
$T -nc 'error(1;2)'
$T -nc 'getpath([])'
$T -nc 'env|type'
$T -nc '[splits("a";"b")]'
$T -nc '"a.b"|split(".")'
$T -nc '"aXbxc"|split("x";"i")'
$T -nc '"abc"|sub("b";"\(.)")'
$T -nc '"abc"|sub("(?<x>z)?b";"[\(.x)]")'
$T -nc '"a"|gsub("a";empty)'
$T -nc '"aa"|[gsub("a";"b","c")]'
$T -nc '"ab"|gsub("(?<x>.)";"\(.x)\(.x)")'
$T -nc '"é"|@uri'
$T -nc '"a+b c"|@uri'
