$T 5 true
$T 5 false
$T .2 sleep 5
$T 0.2s sleep 5
$T -s KILL .2 sleep 5
$T -s 9 .2 sleep 5
$T --preserve-status .2 sleep 5
$T --preserve-status -s INT .2 sleep 5
$T -k .2 .2 sh -c 'trap "" TERM; sleep 3'
$T -k .2 .2 bash -c 'trap "" TERM; while :; do sleep .1; done'
$T -v .2 sleep 5
$T 0 true
$T 1m true
$T 1h true
$T 1d true
$T 5x true
$T x true
$T -1 true
$T
$T 5
$T 5 nosuchcmd
$T 5 /etc/passwd
$T -s BOGUS 5 true
$T --foreground .2 sleep 5
$T --bogus 5 true
$T 5 sh -c 'exit 42'
$T 5 sh -c 'kill -TERM $$'
$T 5 sh -c 'kill -KILL $$'
$T .2 bash -c 'trap "exit 3" TERM; while :; do sleep .05; done'
$T 1e1 true
$T 99999999999999999999 true
$T .3 sh -c 'sleep 88.$PPID & sleep 5'; sleep .1; ps ax -o args | grep -c '[s]leep 88'
echo in | $T 5 cat
$T 5 -- echo x
$T 5 echo -n x
$T -p .2 sleep 5
$T inf true
# standard streams closed: nothing meant for one may land in a file
printf 'q1\n' > in1; $T 5 tee q2 < in1 >&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T 5 tee q2 < in1 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T 5 tee q2 <&- >&- 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T 5 tee q2 <&-; cat q1 q2 2>/dev/null
