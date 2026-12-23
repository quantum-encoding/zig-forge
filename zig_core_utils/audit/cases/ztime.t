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
