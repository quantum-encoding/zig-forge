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
