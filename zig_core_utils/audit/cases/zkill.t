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
