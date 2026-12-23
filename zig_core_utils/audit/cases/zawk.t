!ref gawk
!setup
printf 'a 1 x\nb 2 y\nc 3 z\n' > f; printf 'k:v\nm:n\n' > c; printf '{print $2}\n' > p; mkdir d
!end
$T '{print}' f
$T '{print $1,$3}' f
$T '{print $NF}' f
$T 'NR==2' f
$T '/b/' f
$T '$2>1' f
$T 'BEGIN{print 1+2*3, 7%3, 2^10, 2**3, 7/2}'
$T 'END{print NR}' f
$T -F: '{print $2}' c
$T -F: -v OFS=- '{print $1,$2}' c
$T -v x=5 'BEGIN{print x}'
$T '{s+=$2}END{print s, s/NR}' f
$T '{a[$1]=$2}END{for(k in a)print k,a[k]}' f | sort
$T 'BEGIN{printf "%d %s %.2f %5s|%-5s|%c%c\n", 3.9, "x", 1.005, "a", "b", 65, "hello"}'
$T 'BEGIN{print length("hello"), substr("hello",2,3), index("hello","l")}'
$T 'BEGIN{n=split("a:b:c",a,":");print n,a[1],a[3]}'
$T '{gsub(/[a-z]/,"X");print}' f
$T '{sub(/a/,"[&]");print}' f
$T 'BEGIN{print toupper("abc") tolower("DEF")}'
$T 'BEGIN{if(match("foobar","o+"))print RSTART,RLENGTH}'
$T 'BEGIN{while(i<3)print i++}'
$T 'BEGIN{for(i=0;i<3;i++){if(i==1)continue;print i}}'
$T 'BEGIN{do{i++}while(i<5);print i}'
$T 'function f(x){return x*2}BEGIN{print f(4)}'
$T 'function f(n){return n<2?n:f(n-1)+f(n-2)}BEGIN{print f(20)}'
$T 'BEGIN{exit 3}'
$T '{exit 4}END{print "e"}' f
$T -f p f
$T '{$2="Q";print}' f
$T '{$5="Q";print NF;print}' f
$T '{NF=2;print}' f
$T 'BEGIN{print substr("hello",0),substr("hello",-1,3),substr("hello",2,100)}'
$T 'BEGIN{print 1e6,1000000,0.1,1/3,1e20,123456789012}'
$T 'BEGIN{print 1==1.0,"a"<"b","10"<"9",10<9}'
echo '10 9' | $T '{print ($1<$2)}'
$T 'BEGIN{"echo hi"|getline x;print x}'
$T 'BEGIN{while((getline l<"f")>0)print "L",l}'
$T '{print > "out"}' f
$T '{print >> "out"}' f
$T '{print | "sort -r"}' f
$T 'BEGIN{system("echo s");print "t"}'
$T 'BEGIN{print ENVIRON["TZ"]}'
$T 'BEGIN{print ARGC,ARGV[1]}' x
$T '{print FILENAME,FNR,NR}' f c
$T 'NR==1,NR==2' f
$T '!seen[$1]++' f f
$T 'BEGIN{delete a[1];a[1];print (1 in a),(2 in a)}'
$T 'BEGIN{a["x","y"]=1;for(k in a){split(k,p,SUBSEP);print p[1],p[2]}}'
$T 'BEGIN{RS=""}{print NR": "$1}' f
$T 'BEGIN{RS=":"}{print}' c
$T 'BEGIN{print -3%2, int(-3.7), int("3x")}'
$T 'BEGIN{print sin(0),cos(0),exp(0),log(1),sqrt(16),atan2(0,1)}'
$T 'BEGIN{x["a"]=1;print length(x)}'
$T '{next;print "no"}END{print "done"}' f
$T 'BEGIN{getline;print "got",$0}' f
$T
$T '{print' f
$T 'BEGIN{print 1/0}'
$T '{print}' nofile
$T '{print}' nofile f
$T 'BEGIN{printf "%s %s\n","a"}'
$T 'BEGIN{print "a" "b" 1 2}'
$T 'BEGIN{print 1 " " -1}'
$T 'BEGIN{print !0,!1,!"",!"a"}'
$T 'BEGIN{x=1;x+=2;x*=3;x^=2;print x,x++,++x,x--}'
$T 'BEGIN{print "a\tb\\\"\/"}'
$T '$1~/^[ab]$/' f
$T '$1!~"a"' f
$T 'BEGIN{print gensub(/(a)(b)/,"\\2\\1","g","abab")}'
$T 'BEGIN{print strftime("%Y",0,1)}'
$T 'BEGIN{printf "%x %o %e %g %i %%\n",255,8,1.5,0.0001,7}'
$T 'BEGIN{CONVFMT="%.2g";a=3.14159;b=a"";print b}'
$T 'BEGIN{OFMT="%.2f";print 3.14159}'
$T -F '[ :]' '{print $2}' c
$T -F '\t' '{print $1}' f
$T --bogus 'BEGIN{}'
$T 'x=1' f
$T '{print $1}' OFS=- f
$T '{ print $(NF-1) }' f
$T '{print $-1}' f
$T 'BEGIN { print length() }' < f
$T 'BEGIN{print substr("hello",2)}#c'
seq 1 300000 | $T '{s+=$1}END{print s}'
$T '{print}' f > /dev/full
seq 1 1000000 | $T '{print}' | head -1
$T 'BEGIN{printf "no newline"}'
$T 'BEGIN{while(1){if(++i>5)break};print i;nextfile}' 
$T 'BEGIN{switch(3){case 3:print "three";break;default:print "d"}}'
$T 'BEGIN{a[3];a[1];a[2];n=asorti(a,b);for(i=1;i<=n;i++)print b[i]}'
# Values: text, numbers and input that looks like either.
$T 'BEGIN{print 1e300*1e300, -1e300*1e300, log(-1), int("0x1A"), "3x"+1, ".5"+0, "+5"+0, "1e2x"+0}'
$T 'BEGIN{print 0.1+0.2, 1e15, 1e16, 1e17, 123456789.123, 1e-5, 100000, 1000000.5, 2^53, 2^53+1, -0}'
$T 'BEGIN{print length(12345), length(1/3), 1/3 "", 017, 1e3 "", 1.0 "", 3.0*2}'
printf '10\n9\nabc\n1e1\n 10 \n+10\n0x10\n\n.\n-\n010\n' | $T '{print ($1==10), ($1<9), ($0=="10"), !$1, $1+0}'
printf '10 10.0 abc\n' | $T '{print $1==$2, $1=="10.0", $2==10, $3>5, $4=="", $4==0, $1$2==$1$2}'
$T 'BEGIN{x; print x=="", x==0, length(x), !x, x+0, x ""}'
$T 'BEGIN{print 1<2, 2<1, "a"<1, "2"<"10", 2<10, "a"=="a", "A"<"a"}'
$T 'BEGIN{print -2^2, 2^3^2, 2^-1, !1+1, 1-1-1, 2*3%4, -3%2, 7%-3, 2**3, 10/4*2}'
$T 'BEGIN{print 1+1 " " 2+2, 1 " " -1, 2 * 3 "x"}'
$T 'BEGIN{a="x"; a=a a; a=a a; print a, length(a); b=a; b=b "y"; print a, b}'
$T 'BEGIN{i=5; print i++ + ++i, i, i-- - --i, i; print -i, +i, !i}'
$T 'BEGIN{x=5; x+=2; x-=1; x*=3; x/=2; x%=5; x^=2; x**=2; print x}'
$T 'BEGIN{print 1?2:3, 0?2:3, 1?0?4:5:6; x = 1 ? "a" : "b"; print x}'
$T 'BEGIN{print 1&&0, 1||0, 0||0, 1&&"a", ""||0; if (!(3 in a)) print "no"; print length(a)}'
$T 'BEGIN{a = b = 3; print a, b; print (a = 4) + 1, a; $0 = "x y"; print $1, NF; $3 = "z"; print; print NF}'
$T 'BEGIN{print substr("hello",-1), substr("hello",1.9,1), substr("hello",2,-1) "|", substr("",1,1) "|", substr("hello",6) "|", substr(12345,2,3)}'
$T 'BEGIN{print index("abc",""), index("","a"), index("abcabc","ca"), index("a.b",".")}'
[utf8] $T 'BEGIN{print toupper("aé1"), tolower("ÀB"), length("éà"), substr("éàü",2,1), index("éàü","ü"); printf "%5s|%-5s|%.1s|%c\n","é","é","éà","éà"}'
$T 'BEGIN{print and(12,10), or(12,10), xor(12,10), lshift(1,4), rshift(256,4), compl(0), strtonum("0x1F"), strtonum("017"), strtonum("12abc"), strtonum(9)}'
$T 'BEGIN{print int(3.9), int(-3.9), int("4abc"), sqrt(2), exp(1), log(10), sin(1), cos(1), atan2(1,2), exp(0)}'
$T 'BEGIN{srand(1); a=rand(); srand(1); b=rand(); print a==b, a>=0&&a<1, srand(5), srand()}'
$T 'BEGIN{print typeof(x), typeof(1), typeof("a"), typeof(a[1]), typeof(a), isarray(a), typeof(/x/)}'
# printf.
$T 'BEGIN{printf "%d %i %5d|%-5d|%05d|%+d|% d|%.3d|%x|%X|%#x|%#o|%o\n", 42.9, -42.9, 42, 42, 42, 42, 42, 7, 255, 255, 255, 8, 8}'
$T 'BEGIN{printf "%s|%10s|%-10s|%.2s|%10.2s|%c|%c|%c\n", "abc", "abc", "abc", "abc", "abc", "abc", 65, ""}'
$T 'BEGIN{printf "%f %.2f %10.3f|%-10.1f|%e %.3E %g %G %g %g %#g\n", 3.14159, 2.5, 3.14159, 2.25, 12345.678, 0.00012, 1e10, 1e-10, 100000, 1000000, 1}'
$T 'BEGIN{printf "%*d|%-*d|%.*f\n", 5, 42, 5, 42, 2, 3.14159}'
$T 'BEGIN{printf "%d %d %d\n", "0x11", 1e18, 2^63; printf "%d\n", -2^63; printf "%x %u\n", -1, -1}'
$T 'BEGIN{printf "%d %s %5.1f|%x\n", "inf", 1e400, -1e400, "+nan"}'
$T 'BEGIN{printf "%2$s %1$s\n", "a", "b"; printf("%s-%s\n", "a", "b"); print sprintf("%03d", 7)}'
$T 'BEGIN{OFMT="%.2f"; CONVFMT="%.3f"; x=3.14159; print x, x ""; print 5, 5 "", 1e20; a[x]=1; for (k in a) print k}'
# Fields and records.
printf '  a  b\tc  \n' | $T '{print NF; print $1 "|" $NF; $1=$1; print; NF=2; print; $5="e"; print; print NF}'
printf 'a:b::c\n' | $T -F: '{print NF, $3 "|", $4; $2=""; print; OFS="-"; $1=$1; print}'
printf 'a1b22c\n' | $T -F'[0-9]+' '{print $1,$2,$3,NF}'
printf 'a.b.c\n' | $T -F. '{print $2, NF}'
printf 'a|b|c\n' | $T -F'|' '{print $2, NF}'
printf 'atbtc\n' | $T -Ft '{print NF}'
printf 'a\\b\n' | $T -F'\\' '{print $2}'
printf 'abc\n' | $T 'BEGIN{FS=""}{for(i=NF;i>0;i--)printf "%s",$i;print ""}'
printf 'a b\nc:d\n' | $T '{FS=":"; print $1}'
printf 'a b\nc:d\n' | $T 'BEGIN{FS=":"}{FS=" "; print $1}'
printf ' a b \n' | $T -F '[ ]' '{print NF}'
printf 'a,b;c\n' | $T 'BEGIN{FS="[,;]"; OFS="+"}{$1=$1}1'
printf 'one\n\n\ntwo a\nthree\n\n' | $T 'BEGIN{RS=""}{print NR": "$0" ["NF"] "$2}'
printf 'one b\ntwo:c\n\nx:y\n' | $T 'BEGIN{RS="";FS=":"}{print NF; for(i=1;i<=NF;i++)print i, $i}'
printf 'a1b22c' | $T 'BEGIN{RS="[0-9]+"}{print NR, $0, RT}'
printf 'aXXbXXc\n' | $T 'BEGIN{RS="XX"}{print NR, $0}END{print length(RT)}'
printf 'a;b;c' | $T -v RS=';' '{printf "%s,", $0}END{print NR}'
printf 'a\nb' | $T -v ORS='|' 1
printf 'a b c\n' | $T '{NF=5; print; $0="x y"; print NF, $2; NF=1; print $0}' OFS=-
printf 'a b c\n' | $T '{$7="g"; print NF; print $0; $(NF+2)=1; print NF}'
printf 'abcdefgh\n' | $T 'BEGIN{FIELDWIDTHS="2 3 1"}{print $1,$2,$3,NF}'
printf 'a,"b,c",d\n' | $T 'BEGIN{FPAT="([^,]+)|(\"[^\"]+\")"}{print $2, NF}'
printf 'x y z\n' | $T '{print $NF, $(NF-1), $(1+1), $NF-1; NF--; print; $1++; print}'
printf '1 2\n3 4\n' | $T '{$1+=10; $2*=2} 1; END{print $0, NF, NR}'
seq 10 | $T 'NR==3,NR==5{print;next} /9/,/zz/{print "r" $0}'
seq 10 | $T '/2/,/2/; $1==4,0{n++} END{print n}'
$T 'NR==FNR{a[$1]=$2;next} $1 in a{print $1, a[$1], $3}' f f
$T '{print FILENAME ":" FNR ":" NR; nextfile}' f c
$T 'FNR==1{print FILENAME, x}' x=1 f x=2 c x=3
$T 'END{print x, NR}' f x=9
$T 'BEGIN{ARGV[1]=""; ARGV[2]="c"; ARGC=3}{print}' f zz
$T 'BEGINFILE{print "B", FILENAME} ENDFILE{print "E", FNR}' f c
# Arrays.
$T 'BEGIN{a[1];a["x"];a[1,2]=3; print length(a), (1,2) in a, (1 SUBSEP 2) in a, "y" in a; delete a[1]; print length(a); delete a; print length(a)}'
$T 'BEGIN{for(i=0;i<1000;i++)a[i]=i*i; for(k in a)s+=a[k]; print s; for(k in a)if(k%2)delete a[k]; print length(a); for(i=0;i<1000;i+=2)if(a[i]!=i*i)print "bad"}'
$T 'BEGIN{n=split("a b  c",a); print n, a[3]; n=split("",a); print n, length(a); n=split("abc",a,""); print n, a[2]; n=split("a1b2c",a,/[0-9]/,s); print n, a[3], s[1], s[2]}'
$T 'BEGIN{n=split(":a:",a,":"); print n, "[" a[1] "]"; n=split("a.b",a,"."); print n; n=split(" a ",a," "); print n, a[1]; print split("10 9",z)>0, z[1]>z[2]}'
$T 'BEGIN{a["b"]=2;a["a"]=3;a["c"]=1; n=asort(a,b); print n,b[1],b[2],b[3]; n=asorti(a,c); print c[1],c[2],c[3]; PROCINFO["sorted_in"]="@val_num_desc"; for(k in a)print k,a[k]}'
$T 'BEGIN{PROCINFO["sorted_in"]="@ind_num_asc"; for(i=12;i>0;i-=3)a[i]=i; for(k in a)printf "%s ",k; print ""; PROCINFO["sorted_in"]="@ind_str_asc"; for(k in a)printf "%s ",k; print ""}'
$T 'BEGIN{a["z"]="10";a["y"]=9;a["x"]="abc";a["w"]=-1; n=asort(a); for(i=1;i<=n;i++)print i,a[i]}'
$T 'function f(a,k){delete a[k]; a["n"]=1} BEGIN{x["q"]; f(x,"q"); for(k in x)print k}'
# Functions, control flow.
$T 'function g(n,  l,i){for(i=0;i<n;i++)l[i]=i; return length(l)} BEGIN{print g(3), g(5), g(0)}'
$T 'function f(a){a[1]=5} BEGIN{f(z); print z[1], length(z)}'
$T 'function f(x){x=9; return} BEGIN{y=1; r=f(y); print y, "[" r "]"}'
$T 'function fact(n){return n<=1?1:n*fact(n-1)} BEGIN{print fact(10), fact(20), fact(25)}'
$T 'function r(n){if(n==0)return 0; return 1+r(n-1)} BEGIN{print r(2000)}'
$T 'function f(n){while(1){for(;;){if(n++>5)return n}}} BEGIN{print f(1)}'
$T 'function f(){next} {f(); print "no"} END{print NR}' f
$T 'function f(){exit 3} BEGIN{f(); print "no"} END{print "end"}'
$T 'BEGIN{exit 1} END{exit}' ; echo $?
$T 'BEGIN{exit 1} END{exit 5}' ; echo $?
$T 'BEGIN{while(i<10){i++; if(i==3)continue; if(i==6)break; printf "%d ",i} print ""; do printf "%d ",i--; while(i>3); print i}'
$T 'BEGIN{if(1)if(0)print "a";else print "b"; if(n);else print "x"; for(;;)if(++n>4)break; print n}'
$T 'BEGIN{switch(3){case 1:print 1;break;case 3:print 3;case /4/:print "fall";break;default:print "d"} switch("abc"){case /b/:print "re"} switch("3"){case 3:print "num";break;default:print "not"}}'
$T '/a/{print "1"}/b/{print "2"};$2==3' f
# Patterns.
$T 'BEGIN{print "a.b"~/a\.b/, "axb"~/a\.b/, "a/b"~/a\/b/, "a+b"~"a\\+b", "ab"~"a.", "AB"~/ab/, "\n"~/\n/}'
$T 'BEGIN{print "foo bar"~/\<bar\>/, "foobar"~/\ybar/, "a_1"~/^\w+$/, "]"~/[]]/, "a]"~/[\]]/, "-"~/[a\-z]/, "b"~/[a\-z]/, "\\"~/[\\]/, "/"~/[/]/, "t"~/[\t]/}'
$T 'BEGIN{print match("xxabcxx",/abc/), RSTART, RLENGTH; print match("abc",/z/), RSTART, RLENGTH; print match("abc",/$/), RSTART, RLENGTH; match("foo123bar",/([a-z]+)([0-9]+)/,m); print m[0],m[1],m[2],m[1,"start"],m[2,"length"]}'
$T 'BEGIN{s="aaa"; print gsub(/a/,"b&b",s), s; s="abc"; gsub(//,"-",s); print s; s="abc"; gsub(/x*/,"-",s); print s; s="hello"; gsub(/l/,"\\&",s); print s; s="hello"; gsub(/l/,"\\\\&",s); print s}'
$T 'BEGIN{s="a b c"; sub(/ /,"",s); print s; sub("b","X",s); print s; sub(/^/,">",s); print s; gsub(/$/,"<",s); print s; print sub(/zz/,"y",s), s}'
$T '{print gsub(/[0-9]/,"#"), $0, NF, $2}' f
$T '{gsub(/a/,"b",$1); print; sub(/x/,"y",$3); print $3 "|" $0}' f
$T 'BEGIN{print gensub(/a/,"x",2,"aaa"), gensub(/a/,"x","g","aaa"), gensub(/(.)(.)/,"\\2\\1",1,"abcd"), gensub(/b/,"[&]","g","abc"), gensub(/b/,"[\\0]","G","abc"), gensub(/z/,"y",1,"abc")}'
$T 'BEGIN{IGNORECASE=1; print "ABC"~/b/, "ABC"=="abc", index("ABC","b"); s="aAa"; print gsub(/A/,"x",s); n=split("aXbxc",p,"x"); print n}'
$T 'BEGIN{$0="a/b/c"; n=split($0,p,"/"); print n; print /b/ ? "y" : "n", !/z/, /a/ && /c/}'
# Input and output.
$T 'BEGIN{while(("echo a; echo b" | getline x)>0)print "got",x; print close("echo a; echo b"), close("nothing")}'
$T 'BEGIN{"echo one two" | getline; print $2, NF, NR}'
$T 'NR==1{getline; print "now",$0,NR} NR==2{getline x; print "x",x,$0,NR}' f
$T 'BEGIN{print (getline l < "nofile"), (getline < "f"), $0; getline l < "f"; print l; close("f"); getline l < "f"; print l}'
$T 'BEGIN{print "b\na" | "sort"; close("sort"); print "after"}'
$T 'BEGIN{print 1 > "out1"; print 2 > "out1"; close("out1"); while((getline x < "out1")>0)print x; print 3 >> "out1"; close("out1"); system("cat out1; exit 3")}'
$T 'BEGIN{r=system("exit 3"); print r; r=system(""); print r}'
$T '{print $1, $2 > "out3"}' f; cat out3
$T 'BEGIN{print "to sh" | "cat; exit 4"; print close("cat; exit 4")}'
printf 'function f(x){return x*2}\n' > lib; $T -f lib -e 'BEGIN{print f(4)}'
$T -v 'a=1\t2' -v b=3 'BEGIN{print a; print b+1, b<10, b=="3"}'
$T -v 1x=2 'BEGIN{}'
$T '{print}' d
$T 'BEGIN{print strftime("%Y-%m-%d %H:%M:%S",86400,1), mktime("2001 02 03 04 05 06"), mktime("bad"), mktime("2001 14 1 0 0 0")}'
# Mistakes in programs.
$T 'BEGIN{print 1'
$T 'BEGIN{print (1}'
$T 'BEGIN{x = }'
$T 'BEGIN{f(1)}'
$T 'function f(a,a){}'
$T 'BEGIN{break}'
$T 'BEGIN{return 1}'
$T 'BEGIN{print "abc}'
$T 'BEGIN{print /abc}'
$T 'BEGIN{print "a"~/(/}'
$T '@'
$T 'BEGIN{a[1]=1; print a}'
$T 'BEGIN{substr("a")}'
# Larger runs.
seq 1 100000 | $T '{a[$1%1000]+=$1} END{for(k in a)print k,a[k]}' | sort -n | md5sum
seq 1 100000 | $T '{s=s $1} END{print length(s)}'
seq 1 50000 | $T '{$2=$1*2; $3="x"; t+=$2; if($0 ~ /9 .*8 x$/)n++} END{print t, n, $0}'
$T 'BEGIN{for(i=0;i<200000;i++)s=sprintf("%s%d",substr(s,1,20),i%10); print s; for(i=0;i<30000;i++)a[i]=i ""; n=asort(a); print n, a[1], a[n]}'
