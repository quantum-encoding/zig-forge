!setup
printf 'a b\nc "d e" f\n' > f; printf 'x\0y z\0' > z
!end
$T < f
$T echo < f
$T -n 1 echo < f
$T -n 2 < f
$T -L 1 < f
$T -0 -n 1 < z
$T -I {} echo '<{}>' < f
$T -I X echo XaX < f
$T -i echo '<{}>' < f
$T -d '\n' -n 1 < f
$T -d , -n 1 echo < f
$T -t echo < f
$T -r echo hi < /dev/null
$T echo hi < /dev/null
$T false < f
$T sh -c 'exit 255' < f
$T sh -c 'exit 3' < f
$T nosuch < f
$T /etc/passwd < f
$T sh -c 'kill -9 $$' < f
$T -a f echo
$T -P 4 -n 1 echo < f | sort
$T -E c echo < f
$T -s 10 echo < f
$T -s 5 echo < f
$T -x -s 10 -n 5 echo < f
printf "a 'b c\n" | $T
printf 'a\\ b c\n' | $T -n 1
printf "'a b' c\n" | $T -n1
printf '\n\n' | $T echo x
seq 1 100000 | $T | wc
seq 1 100000 | $T -n 1000 | wc -l
seq 1 100000 | $T echo | tr ' ' '\n' | md5sum
$T -n x < f
$T -n 0 < f
$T --bogus
echo in | $T sh -c 'cat; echo done'
printf 'a\0b\n' | $T
$T -p echo < f < /dev/null
seq 1 4 | $T -n1 sh -c 'exit $(($0==2))'; echo $?
seq 1 4 | $T -n1 sh -c 'echo $0; test $0 != 2 || exit 255'; echo $?
$T --max-args=1 echo < f
$T --show-limits < /dev/null 2>&1 | wc -l
