!setup
echo a > a; mkdir -p d x/y/z x/w; echo > x/w/f; ln -s d dl
!end
$T d
$T x
$T -p x/y/z
$T --ignore-fail-on-non-empty x
$T -p --ignore-fail-on-non-empty x/y/z
$T -v d
$T -pv x/y/z
$T a
$T nofile
$T dl
$T dl/
$T d/
$T
$T d nofile x/y/z
$T .
$T d/.
$T --bogus
$T ''
$T -p d/
$T --parents d
