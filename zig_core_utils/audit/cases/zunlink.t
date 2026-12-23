!setup
echo a > a; echo b > b; mkdir d; ln -s d dl
!end
$T a
$T a b
$T
$T d
$T dl
$T nofile
$T a/
$T --bogus
$T -- a
