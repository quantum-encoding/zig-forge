!ref /usr/bin/kill
[nostderr] sleep 50 & $T $!; wait $!; echo $?
[nostderr] sleep 50 & $T -9 $!; wait $!; echo $?
[nostderr] sleep 50 & $T -KILL $!; wait $!; echo $?
[nostderr] sleep 50 & $T -SIGKILL $!; wait $!; echo $?
[nostderr] sleep 50 & $T -s HUP $!; wait $!; echo $?
[nostderr] sleep 50 & $T -s SIGHUP $!; wait $!; echo $?
[nostderr] sleep 50 & $T -s 1 $!; wait $!; echo $?
[nostderr] sleep 50 & $T -n 1 $!; wait $!; echo $?
[nostderr] sleep 50 & $T -0 $!; echo $?; kill $!
$T -l 9
$T -l KILL
$T -l 137
$T -l | wc -w
$T 1
$T 999999999
$T x
$T
$T -9
$T -BOGUS 1
$T --bogus
[nostderr] sleep 50 & a=$!; sleep 50 & $T $a $!; wait $a; echo $?; wait $!; echo $?
$T -s

# Run zkill, zpgrep and zpkill in a PID namespace of their own:
#   sudo unshare --pid --fork --mount-proc --kill-child python3 audit/parity.py ...
# No case may signal a process it did not start; 999999999 is no pid. Never add a
# negative number without a signal before it: procps 4.0.4 reads "-123" as pid -1.
$T -l
$T -L
$T -l 0
$T -l 1
$T -l 31
$T -l 32
$T -l 64
$T -l 129
$T -l kill
$T -l SIGKILL
$T -l CLD
$T -l BOGUS
$T -l ''
$T -l9
$T --list=9
$T --list 9
$T --table
$T -l > /dev/full
$T -s BOGUS 999999999
$T -q x 999999999
$T -9 999999999
$T -kill 999999999
$T -stop 999999999
$T -quit 999999999
$T 999999999 -9
$T 999999999 999999998
$T 1x
$T ''
$T -- 999999999
$T -9 --
[nostderr] for s in HUP INT QUIT ILL TRAP ABRT BUS FPE KILL USR1 SEGV USR2 PIPE ALRM TERM STKFLT XCPU XFSZ VTALRM PROF POLL PWR SYS IO IOT; do sleep 50 & $T -$s $!; wait $!; echo $s $?; done
[nostderr] for s in RTMIN RTMIN+1 34 35 64; do sleep 50 & $T -$s $!; wait $!; echo $s $?; done
[nostderr] for s in term SIGterm 15; do sleep 50 & $T -s $s $!; wait $!; echo $s $?; done
[nostderr] sleep 50 & $T --signal=INT $!; wait $!; echo $?
[nostderr] sleep 50 & $T $! -9; wait $!; echo $?
[nostderr] sleep 50 & $T 999999999 $!; echo $?; wait $!; echo $?
[nostderr] sleep 50 & $T $! 999999999; echo $?; wait $!; echo $?
[nostderr] set -m; sleep 50 & set +m; $T -TERM -- -$!; echo $?; wait $!; echo $?
[nostderr] bash -c 'trap "echo got; exit 3" USR1; echo r > r; while :; do sleep .05; done' & while ! [ -s r ]; do sleep .05; done; $T -USR1 $!; wait $!; echo $?
[nostderr] sleep 50 & $T -STOP $!; sleep .2; cut -d' ' -f3 /proc/$!/stat; $T -CONT $!; sleep .2; cut -d' ' -f3 /proc/$!/stat; $T $!; wait $!; echo $?
[nostderr] sleep 50 & $T -q 7 -TERM $!; wait $!; echo $?
[nostderr,nofs] python3 -c 'import signal,os;signal.pthread_sigmask(signal.SIG_BLOCK,[34]);print(os.getpid(),file=open("p","w"),flush=True);i=signal.sigtimedwait([34],5);print(i.si_signo,i.si_code)' & while ! [ -s p ]; do sleep .05; done; $T -q 7 -34 $(cat p); wait
