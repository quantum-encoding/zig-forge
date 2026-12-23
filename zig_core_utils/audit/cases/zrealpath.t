!setup
echo a > a; mkdir -p d/s; ln -s a sl; ln -s nowhere dang; ln -s loop loop; ln -s d dl
!end
$T a
$T sl
$T dang
$T -e dang
$T -e a nofile
$T nodir/x
$T -m nodir/x
$T -s sl
$T -s dl/../a
$T -L dl/../a
$T -P dl/../a
$T loop
$T --relative-to=d a
$T --relative-to=/ a
$T --relative-to=d/s /etc/passwd
$T --relative-base=. a /etc
$T --relative-base=d --relative-to=d/s d a
$T --relative-to=nodir a
$T -z a | od -c | tail -1
$T -q nodir/x
$T
$T ''
$T .
$T /
$T //
$T a/
$T a/x
$T --bogus
$T a sl d
