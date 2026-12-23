!setup
printf 'secret data here\n' > s; : > e; mkdir d; ln -s s sl; ln s h
!end
[nofs] $T -n 1 s; stat -c %s s; grep -c secret s
[nofs] $T -n 1 -z s; stat -c %s s; od -An -tx1 s | tr -d ' \n' | tr -s 0
$T -n 0 -z -x s
$T -n 0 -z s; stat -c %s s
[nofs] $T -n 1 -x s; stat -c %s s; grep -c secret s
[nofs] $T -u s
[nofs] $T -n 1 -u s
[nofs] $T --remove=unlink s
[nofs] $T --remove=wipe s
[nofs] $T --remove=wipesync s
[nofs] $T --remove=bogus s
[nofs] $T -n 1 -v s 2>&1 | head -3 | tr -d '0-9'
$T -zu sl
$T e
$T nofile
$T d
$T
$T -n x s
[nofs] $T -s 100 -n 1 s; stat -c %s s
$T -s 5 -n 0 -z -x s; od -c s
$T -s 1K -n 0 -z s; stat -c %s s
$T -s x s
[nofs] chmod 400 s; $T -n 1 s; stat -c %a s; grep -c secret s
[nofs] chmod 400 s; $T -n 1 -f s; stat -c %a s; grep -c secret s
$T --random-source=/dev/zero -n 1 s; stat -c %s s; od -An -tx1 s | tr -d ' \n' | tr -s 0
$T --random-source=nofile s
[nofs] $T -n 1 s nofile; echo $?; grep -c secret s
$T --bogus s
$T -n 0 -z - 1<>s; od -c s | head -2
$T -n 1 /dev/full
$T -n 1 /dev/null
mkfifo p; $T -n 1 p
[nofs] printf x > ./-n; $T -n 1 -- -n; stat -c %s ./-n
[nofs] head -c 9000000 /dev/zero | tr '\0' s > big; $T -n 1 big; stat -c %s big; tr -d -c s < big | wc -c | awk '{print ($1<60000)}'
$T -n 3 -u e
# standard streams closed: nothing meant for one may land in a file
printf 'data' > in1; $T -v -n 1 -z -x in1 <&-; od -c in1
printf 'data' > in1; $T -v -n 1 -z -x in1 >&-; od -c in1
printf 'data' > in1; $T -v -n 1 -z -x in1 2>&-; od -c in1
printf 'data' > in1; $T -v -n 1 -z -x in1 <&- >&- 2>&-; od -c in1
