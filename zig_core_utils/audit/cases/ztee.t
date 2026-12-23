!setup
printf 'x\ny' > f; mkdir d; echo old > o
!end
$T a < f
$T a b < f
$T -a o < f
$T o < f
$T < f
$T d < f
$T d a < f
$T nodir/a a < f
$T /dev/full a < f
$T a < f > /dev/full
$T -i a < f
$T --bogus
seq 1 200000 | $T a | md5sum; md5sum a; rm a
seq 1 200000 | $T a | head -1; rm a
seq 1 200000 | $T -p a | head -1; wc -l a; rm a
seq 1 20000 | $T --output-error=warn a | true; wc -l a; rm a
seq 1 200000 | $T --output-error=exit /dev/full a > /dev/null; rm a
$T --output-error=bogus
$T - < f
printf '\0\377' | $T a | od -c
$T -a new < f; $T -a new < f; cat new
$T a a < f; od -c a
$T -- -x < f; cat ./-x
$T a -a b < f
$T -ai o < f; cat o
$T -p o < f; cat o
$T --append --ignore-interrupts o < f; cat o
$T --output-error o < f; cat o
$T --output-error=w a < f
$T --output-error= a < f
$T --output-error=warn d a < f; cat a
$T --output-error=warn-nopipe d a < f; cat a
$T --output-error=exit d a < f; ls
$T --output-error=exit a d < f; ls
$T --output-error=exit-nopipe d a < f; ls
$T '' a < f; cat a
$T 'a b/c' a < f; cat a
$T a < /dev/null; ls -l a | wc -l
printf '' | $T o; wc -c o
chmod 444 o; $T o a < f; cat a
$T a < d
$T a <&-
$T a < f >&-; cat a
$T a < f > b; cmp a b
$T a < f >> o; cat o
head -c 3000000 /dev/zero | $T a b | md5sum; md5sum a b; rm a b
yes | head -c 1000000 | $T a > /dev/full; wc -c a; rm a
yes | head -c 1000000 | $T --output-error=exit a > /dev/full; rm a
yes | head -c 1000000 | $T /dev/full a | md5sum; wc -c a; rm a
yes | $T | head -1
yes | $T /dev/full | head -1
yes | $T --output-error=exit-nopipe | head -1
yes | $T -p 2>&1 | head -1
yes | $T --output-error=exit | head -1
yes | $T --output-error=warn | head -1
yes | head -c 1000000 | $T -p a | true; wc -c a; rm a
(yes | head -c 1000000 | $T --output-error=warn a; echo $? > rc) | true; cat rc; wc -c a; rm a
(yes | head -c 1000000 | $T -p a; echo $? > rc) | true; cat rc; wc -c a; rm a
(printf 'one\n'; sleep 0.3; printf 'two\n') | $T a
yes | $T >(head -1 > h) > /dev/null; sleep 0.2; cat h
yes | head -c 1000000 | $T -p >(true) | md5sum
$T a < f >&- 2>&-; cat a
# standard streams closed: nothing meant for one may land in a file
printf 'x\n' > in1; $T o1 o2 < in1 >&-; cat o1 o2
printf 'x\n' > in1; $T o1 o2 < in1 2>&-; cat o1 o2
printf 'x\n' > in1; $T o1 o2 < in1 >&- 2>&-; cat o1 o2
# a reader that goes away while no input comes
(echo a; sleep 5) | timeout 3 $T -p | head -1; echo ${PIPESTATUS[1]}
(echo a; sleep 5) | timeout 3 $T -p o | head -1; echo ${PIPESTATUS[1]}; cat o
(echo a; sleep 5) | timeout 3 $T --output-error=warn-nopipe >(head -1 >/dev/null) >(head -1 > /dev/null) | head -1; echo ${PIPESTATUS[1]}
(echo a; sleep 1; echo b) | $T -p o p | cat; cat o p
$T -p o < f; $T -p o < /dev/null; $T -p o <&-
$T -p o < f > /dev/null; cat o
