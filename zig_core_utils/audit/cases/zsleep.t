$T 0
$T .1
$T 0.1s
$T 0 0 0
$T
$T x
$T 1x
$T -1
$T --bogus
$T 0m 0h 0d
timeout .3 $T inf; echo $?
timeout .3 $T 1d; echo $?
$T ''
$T 1e-3
$T 0x0
$T 1e-400
$T 0.1 x 1y
$T " 0"
$T +0
$T 0.0e5
$T .
$T 1ss
$T 0.1ms
$T nan
$T 0x1p-4
$T -- 0
$T -- -1
timeout .3 $T 1e400; echo $?
timeout .3 $T 99999999999999999999999; echo $?
timeout .3 $T infinity 1; echo $?
timeout .3 $T .1 .1 .5; echo $?
s=$(date +%s%N); $T .25 .25; e=$(date +%s%N); echo $(( (e-s)/500000000 ))
[nostderr] $T 5 & sleep .1; kill -STOP $!; kill -CONT $!; sleep .1; kill -0 $! && echo alive; kill $!; wait $!; echo $?
