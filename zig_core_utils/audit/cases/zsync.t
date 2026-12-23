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
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 <&- >&- 2>&-; cat in1
