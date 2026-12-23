$T -i
$T -i A=1 B=2
$T -i A=1 $T
$T | sort
$T A=5 sh -c 'echo $A'
$T -u HOME sh -c 'echo ${HOME-unset}'
$T -u HOME -u TZ | sort
$T --unset=HOME | grep -c HOME
$T nosuchcmd
$T /etc/passwd
$T /
$T ./nofile
$T false
$T sh -c 'exit 7'
$T sh -c 'kill -9 $$'
$T -0 -i A=1 B=2 | od -c
$T -C / pwd
$T -C nodir pwd
$T --chdir=/tmp pwd
$T -S 'echo a b'
$T -S 'A=1 sh -c "echo \$A"'
$T -S 'echo "a  b" c\_d'
$T -S 'echo ${HOME}'
$T -S 'echo "unterminated'
$T -i sh -c 'echo $PATH' | wc -l
$T PATH=/nonexistent ls
$T -v echo hi
$T A
$T =x
$T -u
$T -u A=B
$T -u ''
$T - A=1
$T -- echo x
$T --bogus
$T -i -0 cat
$T A=1 A=2 sh -c 'echo $A'
printf '#!%s -S echo hi\n' $T > s; chmod +x s; ./s there; rm s
printf 'echo noshebang $1\n' > s; chmod +x s; $T ./s x
$T --ignore-signal=PIPE sh -c 'trap | cat; echo ok'
$T --default-signal echo ok
$T -a zz sh -c 'echo $0'
$T echo -n x
$T > /dev/full
# standard streams closed: nothing meant for one may land in a file
printf 'q1\n' > in1; $T tee q2 < in1 >&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 < in1 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 <&- >&- 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T tee q2 <&-; cat q1 q2 2>/dev/null
