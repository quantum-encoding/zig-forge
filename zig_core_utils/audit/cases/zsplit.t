!setup
seq 1 30 > f; printf 'nonl' > g; mkdir d; : > e
!end
$T f
$T -l 10 f
$T -10 f
$T -l 10 f pre
$T -b 20 f
$T -b 1K f
$T -C 20 f
$T -n 3 f
$T -n l/3 f
$T -n r/3 f
$T -n 2/3 f
$T -n l/2/3 f
$T -n r/2/3 f
$T -n 100 g
$T -e -n 100 g
$T -d -l 10 f
$T -x -l 1 f
$T --numeric-suffixes=5 -l 10 f
$T --hex-suffixes=9 -l 5 f
$T -a 3 -l 10 f
$T -a 1 -l 1 f
$T -a 0 -l 1 f
$T --additional-suffix=.txt -l 10 f
$T --additional-suffix=a/b -l 10 f
$T --verbose -l 10 f
$T --filter='cat > $FILE.z' -l 10 f
$T --filter='exit 3' -l 10 f
$T -t 1 -l 3 f
$T -t '\0' -l 1 f
$T -l 0 f
$T -l x f
$T -b 0 f
$T -n 0 f
$T -l 1 -b 1 f
$T nofile
$T d
$T e
$T - < f
$T -l 10 - pre < f
seq 1 5 | $T -l 2
$T -n 3 < f
cat f | $T -n 3
$T --bogus
$T -l 1 f nodir/x
seq 1 700 > big; $T -l 1 big; ls | wc -l; rm x*
cp f xaa; $T -l 100 xaa
$T -u -n r/2 f
$T a b c
# numbers
$T -l 1x f
$T -b x f
$T -b '' f
$T -b 0 f
$T -C 0 f
$T -C x f
$T -0 f
$T -n x f
$T -n 1/0 f
$T -n 4/3 f
$T -n 0/3 f
$T -n l/x f
$T -n l/x/3 f
$T -n 1x/3 f
$T -n r/0/3 f
$T -n b/3 f
$T -n '' f
$T -n ' 3' f
$T -a x f
$T -a -1 f
$T -b 1b f; ls
$T -b 99999999999999999999 f
$T -l 99999999999999999999 f
$T -b 1Y f
$T -1 -2 f; ls
$T -12 -3 f; ls
$T -1x f; ls
$T -l5 -3 f
$T -5 -l 3 f
$T -l 1 -l 2 f
$T -b 1 -C 1 f
$T -t ab f
$T -t '' f
$T -t a -t b f
$T -t a -t a f
$T -n 2 --filter=cat -n 1/2 f
$T -n 1/2 --filter=cat f
# suffixes
$T --numeric-suffixes=x f
$T --hex-suffixes=g f
$T --numeric-suffixes=007 -a 1 -l 10 f; ls
$T --numeric-suffixes=99 -l 20 f; ls
$T --numeric-suffixes=99 -a 1 -l 10 f
$T --numeric-suffixes=100 -l 10 f; ls
$T --numeric-suffixes=98 -a 3 -n 5 f; ls
$T --numeric-suffixes=1 -n 100 f; ls | wc -l; ls | tail -3
$T --numeric-suffixes=95 -n 10 f; ls | tail -3
$T --numeric-suffixes= -l 10 f; ls
$T --hex-suffixes=fe -l 15 f; ls
$T --hex-suffixes=fe -l 5 f; ls
$T -n 100 -a 1 f
$T -n 27 f; ls | tail -2
$T -n 677 f; ls | tail -2
$T -a 1 -d -l 2 f; ls
$T -a 5 -l 10 f; ls
seq 1 700 > big; $T -l 1 big; ls | sort | tail -30 | head -3; ls | sed -n '640,655p'; rm x*
seq 1 100 > big; $T -d -l 1 big; ls | sort | sed -n '88,100p'; rm x*
seq 1 260 > big; $T -x -l 1 big; ls | sort | tail -5; rm x*
$T --additional-suffix= -l 10 f; ls
$T --additional-suffix=/ -l 10 f
$T --additional-suffix='.a b' --verbose -l 10 f
$T -l 10 f ''; ls
$T -l 10 f d/; ls d
# by bytes
printf '' | $T -b 5; ls
printf 'abcde' | $T -b 5; ls
printf 'abcdef' | $T -b 5; ls
printf 'abcde' | $T -b 1; ls
seq 1 100000 > big; $T -b 100000 big; md5sum x*; rm x* big
seq 1 100000 > big; cat big | $T -b 131073; md5sum x*; rm x* big
# by records
printf 'a\nb\nc' | $T -l 1; ls
printf 'a\nb\nc' | $T -l 2; ls
printf 'a\0b\0c' | $T -l 2 -t '\0'; ls
printf 'a:b:c:d' | $T -t : -l 2; ls
seq 1 100000 | $T -l 30000; md5sum x*; rm x*
awk 'BEGIN{for(j=0;j<4;j++){for(i=0;i<150000;i++)printf "x";print j}}' | $T -l 3; md5sum x*; rm x*
# by bytes of records
printf 'aaaa\nbb\nc\nddddddddddd\ne\n' | $T -C 5; head -c 99 x*
printf 'aaaa\nbb\nc\nddddddddddd\ne\n' | $T -C 6; head -c 99 x*
printf 'aaaa\nbb\nc\nddddddddddd\ne\n' | $T -C 7; head -c 99 x*
printf 'aaaa\nbb\nc\nddddddddddd\ne\n' | $T -C 1; ls | wc -l
printf 'aaaa\nbb\nc\nddddddddddd\ne' | $T -C 8; head -c 99 x*
printf 'a\nbbbbbbbbbbbbbbbbb' | $T -C 5; head -c 99 x*
printf 'a\nbbb' | $T -C 5; head -c 99 x*
seq 1 100000 | $T -C 100000; md5sum x*; rm x*
awk 'BEGIN{for(j=0;j<9;j++){for(i=0;i<j*30000;i++)printf "x";print j}}' | $T -C 100000; md5sum x*; rm x*
awk 'BEGIN{for(j=0;j<9;j++){for(i=0;i<j*30000;i++)printf "x";print j}}' | $T -C 300000; md5sum x*; rm x*
# into a number of files
$T -n 1 f; ls
$T -n 7 f; wc -c x*
$T -n l/7 f; wc -c x*
$T -n r/7 f; wc -c x*
$T -n l/50 f; wc -c x*
$T -e -n l/50 f; wc -c x*
$T -n r/50 f; wc -c x*
$T -e -n r/50 f; wc -c x*
$T -n 3 e; ls
$T -n l/3 e; ls
$T -n r/3 e; ls
$T -e -n 3 e; ls
$T -n l/4 g; wc -c x*
$T -n 9 g; wc -c x*
printf 'aaaaaaaaaaaaaaaaaaaa\nb\nc\nd\n' > h; $T -n l/6 h; head -c 99 x*
printf 'a\nb\nc\ndddddddddddddddddddd' > h; $T -n l/6 h; head -c 99 x*
printf 'a\nb\nc\nd\n' > h; $T -n l/4 h; head -c 99 x*
for i in 1 2 3 4 5 6; do printf 'aaaaaaaaaaaaaaaaaaaa\nb\nc\nd\n' > h; $T -n l/$i/6 h; echo "[$i]"; done
for i in 1 2 3 4 5 6 7; do $T -n $i/7 f; echo "[$i]"; done
for i in 1 2 3 4 5 6 7; do $T -n r/$i/7 f; echo "[$i]"; done
$T -n 3/3 g
$T -n 9/9 g
cat f | $T -n l/3; wc -c x*
cat f | $T -n 2/3
cat f | $T -n l/2/3
seq 1 100000 | $T -n 5; md5sum x*; rm x*
seq 1 100000 | $T -n l/5; md5sum x*; rm x*
seq 1 100000 | $T -n r/5; md5sum x*; rm x*
seq 1 100000 | $T -n l/3/5 | md5sum
seq 1 100000 | $T -n r/3/5 | md5sum
seq 1 100000 | $T -n 3/5 | md5sum
(read a; $T -n 3) < f; wc -c x*
(read a; $T -n l/2/3) < f
seq 1 4000 | $T -a 4 -n r/2000; cat x* | md5sum; ls | wc -l; rm x*
$T -n l/3 d
$T -n 1/3 f > /dev/full
seq 1 100000 | $T -n l/3/5 > /dev/full
seq 1 100000 | $T -n r/3/5 > /dev/full
# filters
$T --filter='wc -c; echo $FILE' -n 3 f
$T --filter='wc -c; echo $FILE' -n l/3 f
$T --filter='cat > $FILE.r' -n r/3 f; head -3 *.r
$T --filter='kill -9 $$' -l 10 f
$T --filter='exit 3' -n r/3 f
$T --filter='head -n 1' -l 10 f
seq 1 100000 | $T --filter='head -n 1' -l 30000
seq 1 100000 | $T --filter='head -n 1; exit 0' -n r/3 | sort
$T --verbose --filter='cat >/dev/null' -l 10 f
SHELL=/nosuch $T --filter='cat' -l 10 f
$T --filter= -l 10 f
$T --filter='cat > /dev/full' -l 30 f
# files that exist or cannot be written
echo old old old old > xaa; $T -l 30 f; cat xaa
echo old > xaa; chmod 444 xaa; $T -l 10 f; ls
mkdir xab; $T -l 10 f; ls
cp f xaa; $T -l 10 xaa; cmp f xaa
cp f xab; $T -l 10 xab; cmp f xab; ls
cp f xaa; $T -l 10 < xaa; cmp f xaa
ln -s /dev/full xab; $T -l 10 f; ls
ln -s /dev/full xab; seq 1 100000 | $T -b 200000; ls
ln -s f xaa; $T -l 10 f; wc -l f
$T -l 10 'no file'
$T -l 10 <&-
$T -l 10 f >&-; cat xaa
$T --verbose -l 10 f >&-; cat xaa
umask 077; $T -l 10 f; ls -l xaa | cut -c1-10
printf '\0\377\n\0' | $T -l 1; od -c xaa; od -c xab
$T -l 10 --verbose f <&- >&- 2>&-; cat xaa
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -l 1 --verbose in1 sp <&-; cat spaa
printf 'data\n' > in1; printf 'old\n' > out1; $T -l 1 --verbose in1 sp >&-; cat spaa
printf 'data\n' > in1; printf 'old\n' > out1; $T -l 1 --verbose in1 sp 2>&-; cat spaa
printf 'data\n' > in1; printf 'old\n' > out1; $T -l 1 --verbose in1 sp <&- >&- 2>&-; cat spaa
