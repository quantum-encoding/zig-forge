!setup
printf 'hello world\n' > f; : > e; mkdir d; head -c 1000000 /dev/urandom | tr -dc a-z | head -c 0 > z; seq 1 100000 > b
!end
$T f
$T f e b
$T -r f
$T -s f
$T -s f e b
$T --sysv b
$T < f
$T -s < b
$T - < f
$T nofile f
$T d
$T --bogus
