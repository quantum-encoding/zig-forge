!ref sync
!setup
echo a > a; mkdir d
!end
$T
$T a
$T -d a
$T -f a
$T d
$T nofile
$T a nofile
$T -d
$T -d -f a
$T --bogus
mkfifo p; $T p
