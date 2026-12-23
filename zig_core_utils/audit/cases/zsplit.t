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
