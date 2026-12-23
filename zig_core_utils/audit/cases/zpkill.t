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

# Limited twice: to children of the case's own shell and to a made-up name. Run as
# zkill.t says. Never add an empty or a general pattern: procps would obey it.
!setup
cp /bin/sleep zcuslp
!end
[nostderr] ./zcuslp 81 & sleep .1; $T -P $$ -x zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -HUP -P $$ zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -P $$ -SIGKILL zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -P $$ zcuslp -9; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T --signal INT -P $$ zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T --signal 10 -P $$ zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & ./zcuslp 81 & sleep .1; $T -c -P $$ zcuslp; echo $?; wait; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -e -P $$ zcuslp | tr -d 0-9; wait $!; echo $?
[nostderr] ./zcuslp 81 & a=$!; sleep .1; ./zcuslp 82 & sleep .1; $T -n -P $$ zcuslp; wait $!; echo $?; kill -0 $a && echo alive; kill $a
[nostderr] ./zcuslp 81 & a=$!; sleep .1; ./zcuslp 82 & sleep .1; $T -o -P $$ zcuslp; wait $a; echo $?; kill -0 $! && echo alive; kill $!
[nostderr] ./zcuslp 81 & sleep .1; $T -0 -P $$ zcuslp; echo $?; kill -0 $! && echo alive; kill $!
[nostderr,nofs] ./zcuslp 81 & echo $! > p; sleep .1; $T -F p zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -q 5 -P $$ zcuslp; echo $?; wait $!; echo $?
[nostderr] ./zcuslp 81 & sleep .1; $T -H -P $$ zcuslp; echo $?; kill -0 $! && echo alive; kill $!
$T -P $$ zcunone
$T -c -P $$ zcunone
$T -P 999999999 zcunone
$T zcunone b
$T -v zcunone
$T --signal BOGUS zcunone
$T -F nofile zcunone
$T -L zcunone
$T -u nosuch zcunone
$T 'zcu['
