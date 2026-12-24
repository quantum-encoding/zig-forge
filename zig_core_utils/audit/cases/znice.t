$T
$T $T
$T -n 5 $T
$T -5 $T
$T --5 $T
$T -n 100 $T
$T -n -1 echo x
$T -n x echo
$T -n 5
$T nosuchcmd
$T /etc/passwd
$T false
$T sh -c 'exit 9'
$T --adjustment=3 $T
$T --bogus
[root] $T -n -5 $T
$T -n 3 $T -n 4 $T
$T echo -n x
$T -n5 $T
$T -n +5 $T
$T -+5 $T
$T -n " 5" $T
$T -n 5x $T
$T -n "" $T
$T -n 99999999999999999999 $T
$T -n -99999999999999999999 $T 2>&1
$T -5
$T -n 1 -n 2 $T
$T -n 1 -3 $T
$T -3 -n 1 $T
$T -5 -- $T
$T -- $T
$T --
$T -n 5 -- echo -n x
$T -5x $T
$T -x
$T --adj 3 $T
$T --adjustment $T
$T -n 0 $T
$T "" x
$T ./f
$T .
$T > /dev/full
$T -n -1 echo x 2>&-
[root] $T -n -100 $T
[root] $T --5 $T
[root] $T -n -5 $T -n 10 $T
$T sh -c "kill -9 \$\$"; echo $?
PATH= $T ls
printf "echo script\n" > s; chmod +x s; $T ./s
# standard streams closed: nothing meant for one may land in a file
printf 'q1\n' > in1; $T tee q2 < in1 >&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 < in1 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 <&- >&- 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 <&-; cat q1 q2 2>/dev/null
a=$(printf %0256d 0); $T $a; echo $?; $T ${a#0}; echo $?; $T ./$a; echo $?
