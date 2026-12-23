$T | md5sum
$T -b
$T -c
$T -p | wc -l
SHELL=/bin/csh $T
SHELL= $T
printf 'TERM *\nDIR 01;31\n.gz 32\n*.x 33\n' > f; $T -b f
printf 'DIR\n' > f; $T -b f
printf 'BOGUS 1\n' > f; $T -b f
printf 'TERM nomatch\nDIR 1\n' > f; TERM=xterm $T -b f
$T nofile
$T -b -p
$T --bogus
$T -b - < /dev/null
$T a b
$T --print-ls-colors | head -3
