[nostderr] sleep 71.$PPID & $T -f "sleep 71.$PPID"; echo $?; sleep .2; kill -0 $! 2>/dev/null; echo $?
[nostderr] sleep 72.$PPID & $T -9 -f "sleep 72.$PPID"; echo $?; wait $!; echo $?
[nostderr] sleep 73.$PPID & $T -KILL -f "sleep 73.$PPID"; wait $!; echo $?
[nostderr] sleep 74.$PPID & $T --signal HUP -f "sleep 74.$PPID"; wait $!; echo $?
[nostderr] sleep 75.$PPID & $T -0 -f "sleep 75.$PPID"; echo $?; kill $!
$T nosuchproc
$T
$T --bogus
$T -BOGUS x
[nostderr] sleep 76.$PPID & $T -e -f "sleep 76.$PPID" | tr -d 0-9
