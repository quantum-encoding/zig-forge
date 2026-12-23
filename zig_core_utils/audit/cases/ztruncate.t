!setup
printf '0123456789' > a; printf 'xyz' > r; mkdir d
!end
$T -s 5 a
$T -s 0 a
$T -s 20 a
$T -s 5 new
$T -c -s 5 new
$T -s +5 a
$T -s -3 a
$T -s -30 a
$T -s '<5' a
$T -s '<50' a
$T -s '>5' a
$T -s '>50' a
$T -s /4 a
$T -s %4 a
$T -s /0 a
$T -s 1K a
$T -s 1KB a
$T -s 1KiB a
$T -s 1M a
$T -s 1b a
$T -s 1G a; stat -c %s a; $T -s 0 a
[huge] $T -s 5T a; stat -c %s a; $T -s 0 a
$T -r r a
$T -r r -s +5 a
$T -r r -s 5 a
$T -r nofile a
$T -o -s 1 a
$T -o a
$T a
$T
$T -s 5
$T -s x a
$T -s 5x a
$T -s '' a
$T -s 99999999999999999999 a
$T -s 5 d
$T -s 5 nodir/x
$T -s 5 a r new
$T -s 5 nodir/x a
$T --size=3 a
$T --size 3 a
$T --reference=r a
$T --bogus
chmod 444 a; $T -s 1 a
mkfifo p; $T -s 1 p
$T -s ' 5' a
$T -s 5 -- a
$T -s 1 /dev/null
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -s 2 in1 <&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T -s 2 in1 >&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T -s 2 in1 2>&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T -s 2 in1 <&- >&- 2>&-; cat in1
