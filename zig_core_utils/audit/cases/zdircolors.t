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
# What a file may hold.
printf 'DIR 01;31 # note\n  LINK\t1;2  \n\n#x\n.a-b 4\n*x 5\n' > f; $T -b f; $T -c f; $T --print-ls-colors f
printf "DIR 1'2\n.x'y 3\n.a:b=c 4\n.q\\\\:r 5\n.s^:t 6\n" > f; $T -b f; $T -c f
printf 'TERM a\nTERM b\nDIR 1\nTERM c\nLINK 2\nTERM b\nFIFO 3\n' > f; for t in a b c d ''; do TERM=$t $T -b f; done
printf 'TERM x*\nCOLORTERM ?*\nDIR 1\n' > f; TERM=q $T -b f; TERM=q COLORTERM=1 $T -b f; TERM=xx $T -b f
printf 'TERM\nDIR 1\n' > f; $T -b f
printf 'BOGUS 1\nTERM dumb\nBOGUS 2\nDIR 4\n' > f; TERM=dumb $T -b f; TERM=x $T -b f
printf 'color 1\noptions 2\nEIGHTBIT 3\nnorm 4\nDoor 5\n' > f; $T -b f
printf 'DIR 1' > f; $T -b f; $T -b - < f
printf 'DIR 1\r\nLINK 2\r\n' > f; $T -b f
TERM=dumb COLORTERM= $T -b
TERM= COLORTERM= $T -b
TERM=xterm-256color $T -b | md5sum
$T --print-ls-colors | md5sum
$T -p | grep -v '^#' | grep -v '^$' | awk '{print $1,$2}' | md5sum
$T -p > f; $T -b f | md5sum
$T -p f
$T -p x y
$T -b -c
$T --print-ls-colors -b
$T --print-ls-colors -p
$T --sh | head -c 11
$T --c-shell | head -c 16
SHELL=/bin/tcsh $T | head -c 6
SHELL=/bin/mycsh $T | head -c 6
SHELL=/bin/bash $T | head -c 6
env -u SHELL $T
$T -b nofile
$T -b .
$T -b > /dev/full
