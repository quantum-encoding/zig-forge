!ref /usr/bin/time
$T true 2>&1 | wc -l
$T -p true
$T -p false
$T -f '%C %x' echo a
$T -f 'x%%y\tz\n' true
$T -f %e -o out true
$T -a -o out -f %x false; $T -a -o out -f %x true; cat out
$T nosuch
$T
$T -p sh -c 'exit 5'
$T -p sh -c 'kill -9 $$'
$T -q false
$T --bogus
$T -f '%M' true 2>&1 | awk '{print ($1>100)}'
$T -v true 2>&1 | wc -l
$T -f 'x%q%' true
$T -f 'a\qb\' true
$T -f '\\\\ %C' echo a 'b c'
$T -f '' true
$T -f '%D %K %p %t %X %W %s %r %k %Z' true
$T -f %E sleep 0.02 2>&1 | sed 's/[0-9]$//'
$T -f %e sleep 0.12 2>&1 | cut -c1-3
$T -f %E sleep 1.01 2>&1 | cut -c1-5
$T -f %P sleep 0.1
TIME='%x y' $T false
TIME= $T true
TIME='%x y' $T -p true
$T -f %x sh -c 'exit 200'
$T -f %x sh -c 'kill -TERM $$'; echo $?
$T -q -f %x sh -c 'kill -TERM $$'; echo $?
$T -o nodir/x true; echo $?
$T -o out -f %x sh -c 'echo hi; exit 2'; echo $?; cat out
echo old > out; $T -o out -f %x true; cat out
echo old > out; $T -a -o out -f %x true; cat out
$T /etc/passwd; echo $?
$T -f %x ''; echo $?
$T -f; echo $?
$T -x true; echo $?
$T -o /dev/full -f %x true; echo $?
$T -f %x echo hi > /dev/full; echo $?
$T -p -- echo -n x
$T true | wc -c
$T true 2>&1 | tr -d '0-9'
$T -v true 2>&1 | tr -d '0-9'
$T --portability true
$T --form=%x --quiet false
$T -f %U sh -c 'i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done' 2>&1 | awk '{print ($1>0.02)}'
# standard streams closed: nothing meant for one may land in a file. With >&- GNU time itself lets the output of the program into its file.
printf 'data\n' > in1; printf 'old\n' > out1; $T -f x -o o1 cat in1 <&-; cat o1 in1
