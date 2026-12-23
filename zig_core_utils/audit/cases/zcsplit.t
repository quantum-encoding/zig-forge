!setup
seq 1 20 > f; printf 'a\nSEC\nb\nc\nSEC\nd\n' > g
!end
$T f 5
$T f 5 10
$T f 5 '{2}'
$T f 5 '{*}'
$T g /SEC/
$T g /SEC/ '{*}'
$T g /SEC/ '{1}'
$T g /SEC/ '{5}'
$T g /SEC/+1
$T g /SEC/-1
$T g %SEC%
$T g %SEC% /SEC/
$T -s g /SEC/
$T -k g /SEC/ '{5}'
$T -z g 1 /SEC/
$T -f out g /SEC/
$T -n 3 g /SEC/
$T -b %03x g /SEC/
$T -b bogus g /SEC/
$T --suppress-matched g /SEC/ '{*}'
$T f 50
$T f 10 5
$T f 5 5
$T f 0
$T g /nomatch/
$T g /SEC
$T g bogus
$T f
$T
$T nofile 5
$T - 5 < f
$T --bogus f 5
$T g '/[/'
# arguments
$T f x5
$T f 5x
$T f +5
$T f ' 5'
$T f -5
$T f -- -5
$T f 99999999999999999999
$T f 5 '{'
$T f 5 '{}'
$T f 5 '{x}'
$T f 5 '{1x}'
$T f 5 '{-1}'
$T f 5 '{**}'
$T f 5 '{1'
$T f '{1}'
$T f 5 '{1}' '{1}'
$T g /SEC/x
$T g /SEC/+
$T g /SEC/+x
$T g /SEC/1
$T g /SEC/-0
$T g //
$T g '/a/b/'
$T g '%SEC'
$T g '/\(/'
$T g '/a\{1/'
$T g '/a**/'
$T -n x f 5
$T -n -1 f 5
$T -n 0 f 5; ls
$T -n 12 f 5; ls
$T -b '' f 5
$T -b '%' f 5
$T -b '%s' f 5
$T -b '%5' f 5
$T -b '%d%d' f 5
$T -b '%%' f 5
$T -b '%%%d' f 5; ls
$T -b 'a%dz' f 5; ls
$T -b '%i.%%' f 5; ls
$T -b '%04u' f 5; ls
$T -b '%-4do' f 5; ls
$T -b '%#x' f 5 '{2}'; ls
$T -b '%#u' f 5
$T -b "%'x" f 5
$T -b '%.3d' f 5; ls
$T -b '%5.3d' f 5; ls
$T -b '%+d' f 5; ls
$T -b '% d' f 5; ls
$T -b '%o' f 2 '{8}'; ls
$T -b '%X' f 2 '{8}' ; ls
$T -b '%ld' f 5
$T -b "$(printf '%%\001')" f 5
$T -f d/ f 5; ls d
$T -f nodir/ f 5
$T -f '' f 5; ls
$T --prefix=p --digits=3 --suffix-format=%02d --quiet f 5; ls
$T -q f 5; ls
$T --keep f 50; ls
# splitting by line number
$T f 1; ls
$T f 1 1
$T f 20; ls
$T f 21; ls
$T -k f 21; ls
$T f 3 '{3}'
$T f 3 '{9}'
$T -k f 3 '{9}'; ls
$T f 3 '{*}'
$T -z f 1; ls
$T --suppress-matched f 5 10; cat xx01
$T --suppress-matched f 20; ls
$T --suppress-matched f 21; ls
$T --suppress-matched f 5 '{2}'; cat xx02
$T --suppress-matched -z f 1 2 3; ls
$T e 1; ls
$T /dev/null 1; ls
$T -z /dev/null 1; ls
$T /dev/null 2; ls
# splitting by regular expression
$T f /5/ /5/; cat xx01
$T f 5 /5/; cat xx01
$T f 5 /1/; cat xx01
$T f /5/ 5; ls
$T f /5/ 6; cat xx01
$T f /5/ 3
$T f /5/ 10 /5/; cat xx02
$T f /5/2; cat xx01
$T f /5/+2 /7/; cat xx01
$T f /5/+2 /8/; cat xx01
$T f /5/-2 /5/; cat xx01
$T f /5/-2 /6/; cat xx01
$T f /5/-5
$T f /5/-4; ls
$T f /1/-1
$T f /20/+1; ls
$T f /20/+2; ls
$T -k f /20/+2; ls
$T f /5/ /3/
$T f /5/-3 /1/; cat xx01
$T f %5% %5%; cat xx00
$T f %5%-2; cat xx00
$T f %5%+2; cat xx00
$T f %nomatch%; ls
$T -k g /nomatch/; ls; cat xx00
$T f %5% '{*}'; ls
$T f /5/ '{0}'; ls
$T f /5/ '{1}'; ls
$T f /5/ '{2}'; ls
$T -k f /5/ '{2}'; ls
$T f /5/-1 '{*}'; cat xx01
$T f /5/+1 '{*}'; cat xx01
$T --suppress-matched f /5/; cat xx01
$T --suppress-matched f /5/ '{*}'; cat xx01
$T --suppress-matched f /5/+1; cat xx01
$T --suppress-matched f /5/-1; cat xx01
$T --suppress-matched f %5%; cat xx00
$T --suppress-matched -z g /SEC/ '{*}'; ls
$T g /^/ '{*}'
$T g /^/
$T g '/^$/'
$T g '/s\|S/' '{*}'
$T g '/[[:upper:]]\{3\}/' '{*}'
$T g '/\(S\)EC/' '{*}'
$T g '/a+/'
# input
printf 'a\nb' | $T - 2; od -c xx01
printf 'a\nb' | $T - /b/; od -c xx01
printf 'a\nb' | $T - 3; ls
printf '\0a\n\377\nb\n' | $T - /b/; od -c xx00
printf 'a\0b\nc\n' | $T - /b/; od -c xx00
seq 1 50000 | $T - 25000 | cat; md5sum xx*
seq 1 50000 | $T - /00$/ '{*}' | md5sum; cat xx* | md5sum; rm xx*
seq 1 50000 | $T - /49999/-49000; md5sum xx*
awk 'BEGIN{for(j=0;j<4;j++){for(i=0;i<20000;i++)printf "x";print j}}' | $T - 2 /2$/; md5sum xx*
$T d 5
$T d /5/
$T - 5 <&-
$T f 5 >&-; ls
$T f 5 > /dev/full; ls
$T f /5/ '{*}' > /dev/full; ls
# files that exist, or cannot be written
echo old old old old > xx00; $T f 2; cat xx00
echo old > xx01; chmod 444 xx01; $T f 5; ls; cat xx01
mkdir xx01; $T f 5; ls
mkdir xx01; $T -k f 5; ls
ln -s /dev/full xx01; $T f 5; ls
ln -s /dev/full xx01; seq 1 100000 | $T - 5; ls
ln -s /dev/full xx01; $T -k f 5; ls
echo keep > xx02; $T f 50; ls
cp f xx00; $T xx00 5; cat xx00
(sleep 5 | $T - 5 & p=$!; sleep 0.3; ls; kill $p; sleep 0.2; ls)
$T f /5/-2 3 /5/; cat xx02
$T f /5/-2 3 /4/; cat xx02
$T --suppress-matched f 5 /6/; cat xx01
$T --suppress-matched f 5 /5/; cat xx01
$T f 5 >&- 2>&-; cat xx00
seq 1 200000 | $T - /199999/-199000 /5$/ '{3}'; md5sum xx*
# standard streams closed: nothing meant for one may land in a file
seq 9 > in1; $T -f cs in1 5 <&-; cat cs00; echo; cat cs01
seq 9 > in1; $T -f cs in1 5 >&-; cat cs00; echo; cat cs01
seq 9 > in1; $T -f cs in1 5 2>&-; cat cs00; echo; cat cs01
seq 9 > in1; $T -f cs in1 5 <&- >&- 2>&-; cat cs00; echo; cat cs01
