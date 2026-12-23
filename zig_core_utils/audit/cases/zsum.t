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
$T e
$T < e
$T -s < e
$T -r < f
$T - - < f
$T -rs f
$T -sr f
$T f gone b
$T -s f > /dev/full
$T f > /dev/full
$T -s d
$T -x
$T --sysv=1 f
$T -z f
$T -- f
printf x > 'a\b'; printf x > "$(printf 'n\nl')"; $T a* n*; $T -s a* n*
for i in 1 2 511 512 513 1023 1024 1025 65535 65536 65537 131071 131072 131073; do seq 1 40000 | head -c $i | $T; seq 1 40000 | head -c $i | $T -s; done
head -c 3000000 /dev/zero | tr '\0' '\377' | $T -s; head -c 3000000 /dev/zero | tr '\0' '\377' | $T
head -c 30000000 /dev/zero | tr '\0' '\377' | $T -s
$T <&-
