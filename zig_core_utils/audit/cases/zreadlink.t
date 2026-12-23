!setup
echo a > a; mkdir -p d/s; ln -s a sl; ln -s sl s2; ln -s nowhere dang; ln -s loop loop; ln -s d dl; ln -s /etc ab
!end
$T sl
$T a
$T nofile
$T -v a
$T -v nofile
$T sl s2
$T -n sl
$T -n sl s2
$T -z sl | od -c
$T -f s2
$T -f a
$T -f dang
$T -f nodir/x
$T -f nofile
$T -e dang
$T -e s2
$T -m nodir/x/y
$T -m nodir/../x
$T -f loop
$T -f dl/s/../s
$T -f dl/../a
$T -f ab/passwd
$T -f /
$T -f .
$T -f a/
$T -f a/x
$T -f d/
$T
$T --bogus
$T -q nofile
$T -s nofile
$T ''
$T -f ''
$T -f sl > /dev/full
